// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! JPEG decoding against libjpeg's output for images of our own
//! (`test/fixtures/jpeg`, decision 0028).

const std = @import("std");
const testing = std.testing;
const jpeg = @import("jpeg.zig");
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const image = @import("image.zig");
const pages = @import("pages.zig");
const buildFile = @import("interp_tests.zig").buildFile;

/// Within what two IDCTs and two colour conversions may differ.
fn expectLike(comptime name: []const u8, ncomp: u8) !void {
    const reference = @embedFile("jpeg/" ++ name ++ ".raw");
    const got = try jpeg.decode(testing.allocator, @embedFile("jpeg/" ++ name ++ ".jpg"), .{});
    defer testing.allocator.free(got.samples);
    try testing.expectEqual(37, got.width);
    try testing.expectEqual(29, got.height);
    try testing.expectEqual(ncomp, got.ncomp);
    try testing.expect(!got.truncated);
    try testing.expectEqual(reference.len, got.samples.len);
    var worst: u32 = 0;
    var sum: u64 = 0;
    for (reference, got.samples) |a, b| {
        // PIL gives CMYK as it means it, which is the complement of what the
        // file of an Adobe encoder holds.
        const want = if (ncomp == 4) 255 - a else a;
        const d = @abs(@as(i32, want) - b);
        worst = @max(worst, d);
        sum += d;
    }
    if (worst > 3 or sum * 2 > reference.len) {
        std.debug.print("{s}: worst {d}, mean {d}\n", .{ name, worst, @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(reference.len)) });
        return error.UnlikeLibjpeg;
    }
}

test "jpeg: sequential images come out as libjpeg's do" {
    try expectLike("gray", 1);
    try expectLike("s444", 3);
    try expectLike("s422", 3);
    try expectLike("s420", 3);
    try expectLike("cmyk", 4);
    try expectLike("restart", 3);
}

test "jpeg: progressive images come out as libjpeg's do" {
    try expectLike("progressive", 3);
    try expectLike("progressive_gray", 1);
    try expectLike("progressive_restart", 3);
    try expectLike("progressive_flat", 3);
}

/// An 8 by 8 gray image with one-code tables made by hand. `dc_codes` is how
/// many codes of one bit the DC table claims, and `ac` the AC table's one value.
fn handMade(a: Allocator, dc_codes: u8, ac: u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{
        "\xff\xd8",
        "\xff\xdb\x00\x43\x00",
        &@as([64]u8, @splat(1)),
        "\xff\xc0\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00",
        // DC: `dc_codes` values of 0, each with a code of one bit.
        &.{ 0xff, 0xc4, 0, 19 + dc_codes, 0x00, dc_codes },
        &@as([15]u8, @splat(0)),
        @as([]const u8, "\x00\x00\x00")[0..dc_codes],
        "\xff\xc4\x00\x14\x10\x01",
        &@as([15]u8, @splat(0)),
        &.{ac},
        "\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00",
        "\x00\x00",
        "\xff\xd9",
    });
}

/// The same image, progressive: each scan is the first and last coefficient of
/// its band and the bit positions (`Ss`, `Se`, `Ah` and `Al`).
fn handMadeProgressive(a: Allocator, ac: u8, scans: []const [3]u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const sequential = try handMade(a, 1, ac);
    // Up to the scan, with the frame marked progressive.
    const sos = std.mem.indexOf(u8, sequential, "\xff\xda").?;
    try out.appendSlice(a, sequential[0..sos]);
    out.items[std.mem.indexOf(u8, out.items, "\xff\xc0").? + 1] = 0xC2;
    for (scans) |s| {
        try out.appendSlice(a, "\xff\xda\x00\x08\x01\x01\x00");
        try out.appendSlice(a, &s);
        try out.appendSlice(a, "\x00\x00");
    }
    try out.appendSlice(a, "\xff\xd9");
    return out.items;
}

fn stream(a: Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

test "jpeg: images and soft masks are decoded, or handed on when asked or when they cannot be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gray = @embedFile("jpeg/gray.jpg");
    const size = "/Width 37 /Height 29 /BitsPerComponent 8 /Filter /DCTDecode";
    var doc = try Document.open(testing.allocator, try buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 99 99] /Thumb 4 0 R >>",
        try stream(a, size ++ " /ColorSpace /DeviceRGB /SMask 5 0 R", @embedFile("jpeg/s444.jpg")),
        try stream(a, size ++ " /ColorSpace /DeviceGray", gray),
    }), .{});
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    const img = (try image.thumbnail(&doc, pages.page(&doc, list, 0).?)).?;

    const px = (try image.decode(&doc, a, img)).pixels;
    try testing.expectEqual(null, px.pending_mask);
    // The first pixel of the reference, and the mask's as its alpha.
    const rgb = @embedFile("jpeg/s444.raw")[0..3];
    for (rgb, px.rgba[0..3]) |want, got| try testing.expect(@abs(@as(i32, want) - got) <= 3);
    try testing.expect(@abs(@as(i32, @embedFile("jpeg/gray.raw")[0]) - px.rgba[3]) <= 3);

    const kept = try image.decodeWith(&doc, a, img, .{ .jpeg = false });
    try testing.expectEqualStrings("DCTDecode", kept.codec.name);

    // Four components where the colour space has three.
    var odd = img;
    odd.stream.data = @embedFile("jpeg/cmyk.jpg");
    try testing.expectEqualStrings("DCTDecode", (try image.decode(&doc, a, odd)).codec.name);
}

fn decodeOnly(gpa: Allocator, data: []const u8) !void {
    const got = try jpeg.decode(gpa, data, .{});
    gpa.free(got.samples);
}

test "jpeg: what is refused, and what is cut short" {
    const whole = @embedFile("jpeg/s420.jpg");
    try testing.expectError(error.TooLarge, jpeg.decode(testing.allocator, whole, .{ .max_pixels = 37 * 29 - 1 }));
    try testing.expectError(error.BadData, jpeg.decode(testing.allocator, "jpeg", .{}));
    try testing.expectError(error.BadData, jpeg.decode(testing.allocator, whole[0..100], .{}));
    // Twelve bits, and arithmetic coding.
    var other: [whole.len]u8 = whole.*;
    const frame = std.mem.indexOf(u8, whole, "\xff\xc0").?;
    other[frame + 4] = 12;
    try testing.expectError(error.Unsupported, jpeg.decode(testing.allocator, &other, .{}));
    other = whole.*;
    other[frame + 1] = 0xC9;
    try testing.expectError(error.Unsupported, jpeg.decode(testing.allocator, &other, .{}));

    const cut = try jpeg.decode(testing.allocator, whole[0 .. whole.len - 200], .{});
    defer testing.allocator.free(cut.samples);
    try testing.expect(cut.truncated);
    // Short of data although the end marker is there.
    const ended = try std.mem.concat(testing.allocator, u8, &.{ whole[0 .. whole.len - 200], "\xff\xd9" });
    defer testing.allocator.free(ended);
    const short = try jpeg.decode(testing.allocator, ended, .{});
    defer testing.allocator.free(short.samples);
    try testing.expect(short.truncated);
    try testing.checkAllAllocationFailures(testing.allocator, decodeOnly, .{@as([]const u8, whole)});
}

test "jpeg: tables and runs that cannot be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The hand-made image itself: one code, an end of block, a flat gray.
    const flat = try jpeg.decode(a, try handMade(a, 1, 0x00), .{});
    try testing.expectEqualSlices(u8, &@as([64]u8, @splat(128)), flat.samples);
    // Three codes of one bit.
    try testing.expectError(error.BadData, jpeg.decode(a, try handMade(a, 3, 0x00), .{}));
    // Fifteen zeros and a coefficient, again and again, past the 64th: the
    // scan is damaged there.
    try testing.expect((try jpeg.decode(a, try handMade(a, 1, 0xF1), .{})).truncated);
}

test "jpeg: progressive scans that cannot be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dc = [3]u8{ 0, 0, 0 };
    const first = [3]u8{ 1, 5, 0x01 };
    const refine = [3]u8{ 1, 5, 0x10 };
    const Case = struct { ac: u8, scans: []const [3]u8, damaged: bool };
    for ([_]Case{
        .{ .ac = 0x00, .scans = &.{ dc, first, refine }, .damaged = false },
        // A coefficient beyond the band, in a first scan and in a later one.
        .{ .ac = 0xF1, .scans = &.{ dc, first }, .damaged = true },
        .{ .ac = 0xF1, .scans = &.{ dc, refine }, .damaged = true },
        // A later scan can only make coefficients of size one.
        .{ .ac = 0x02, .scans = &.{ dc, refine }, .damaged = true },
    }) |case| {
        const got = try jpeg.decode(a, try handMadeProgressive(a, case.ac, case.scans), .{});
        try testing.expectEqual(case.damaged, got.truncated);
    }
    // DC with AC, a band backwards or past the end, and bits out of order.
    for ([_][3]u8{ .{ 0, 5, 0 }, .{ 6, 5, 0 }, .{ 1, 64, 0 }, .{ 1, 5, 0x30 } }) |bad| {
        try testing.expectError(error.BadData, jpeg.decode(a, try handMadeProgressive(a, 0x00, &.{bad}), .{}));
    }
    var scans: [jpeg.max_scans + 1][3]u8 = @splat(.{ 0, 0, 0x10 });
    scans[0] = dc;
    try testing.expect(!(try jpeg.decode(a, try handMadeProgressive(a, 0x00, scans[0..jpeg.max_scans]), .{})).truncated);
    try testing.expect((try jpeg.decode(a, try handMadeProgressive(a, 0x00, &scans), .{})).truncated);
}

test "jpeg: whether three components are colours already" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = @embedFile("jpeg/s444.jpg");
    const plain = try jpeg.decode(a, whole, .{});
    // The file says JFIF, but the caller's `/ColorTransform` comes first.
    const raw = try jpeg.decode(a, whole, .{ .color_transform = false });
    try testing.expect(!std.mem.eql(u8, plain.samples, raw.samples));
    // An Adobe marker comes before both.
    inline for (.{ .{ "\x01", false, plain }, .{ "\x00", true, raw } }) |case| {
        const marked = try std.mem.concat(a, u8, &.{ whole[0..2], "\xff\xee\x00\x0eAdobe\x00\x64\x00\x00\x00\x00" ++ case[0], whole[2..] });
        const got = try jpeg.decode(a, marked, .{ .color_transform = case[1] });
        try testing.expectEqualSlices(u8, case[2].samples, got.samples);
    }
}

test "jpeg: damaged data" {
    // A fixed seed. Errors are fine; a crash or a leak is not.
    var prng: std.Random.DefaultPrng = .init(0x0028);
    const random = prng.random();
    const files = [_][]const u8{ @embedFile("jpeg/s420.jpg"), @embedFile("jpeg/restart.jpg"), @embedFile("jpeg/cmyk.jpg"), @embedFile("jpeg/progressive.jpg"), @embedFile("jpeg/progressive_restart.jpg"), @embedFile("jpeg/progressive_flat.jpg") };
    var buffer: [4096]u8 = undefined;
    for (0..4000) |round| {
        const good = files[round % files.len];
        const data = buffer[0..good.len];
        @memcpy(data, good);
        for (0..random.intRangeAtMost(usize, 1, 8)) |_| data[random.uintLessThan(usize, data.len)] = random.int(u8);
        const len = if (random.boolean()) data.len else random.uintLessThan(usize, data.len);
        // A damaged size must not make the test slow.
        const got = jpeg.decode(testing.allocator, data[0..len], .{ .max_pixels = 1 << 16 }) catch continue;
        testing.allocator.free(got.samples);
    }
}
