// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! ICC profiles and calibrated colour (ICC.1; ISO 32000-1 8.6.5; decision
//! 0022). The profiles are built here.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const icc = pdf.icc;
const color = pdf.color;
const display = pdf.display;
const it = @import("interp_tests.zig");

const List = std.ArrayList(u8);
const Tag = struct { *const [4]u8, []const u8 };

fn put(l: *List, a: Allocator, comptime T: type, v: T) !void {
    var b: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .big);
    try l.appendSlice(a, &b);
}

fn fixed(l: *List, a: Allocator, v: f64) !void {
    try put(l, a, i32, @intFromFloat(@round(v * 65536)));
}

/// A profile: a header, the tag table and the tags' data.
fn profile(a: Allocator, data: *const [4]u8, pcs: *const [4]u8, tags: []const Tag) ![]u8 {
    var out: List = .empty;
    try out.appendNTimes(a, 0, 128);
    @memcpy(out.items[12..16], "mntr");
    @memcpy(out.items[16..20], data);
    @memcpy(out.items[20..24], pcs);
    @memcpy(out.items[36..40], "acsp");
    try put(&out, a, u32, @intCast(tags.len));
    var at: usize = 132 + 12 * tags.len;
    for (tags) |t| {
        try out.appendSlice(a, t[0]);
        try put(&out, a, u32, @intCast(at));
        try put(&out, a, u32, @intCast(t[1].len));
        at += std.mem.alignForward(usize, t[1].len, 4);
    }
    for (tags) |t| {
        try out.appendSlice(a, t[1]);
        try out.appendNTimes(a, 0, std.mem.alignForward(usize, t[1].len, 4) - t[1].len);
    }
    std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len), .big);
    return out.items;
}

fn curv(a: Allocator, entries: []const u16) ![]u8 {
    var l: List = .empty;
    try l.appendSlice(a, "curv\x00\x00\x00\x00");
    try put(&l, a, u32, @intCast(entries.len));
    for (entries) |e| try put(&l, a, u16, e);
    return l.items;
}

fn para(a: Allocator, kind: u16, params: []const f64) ![]u8 {
    var l: List = .empty;
    try l.appendSlice(a, "para\x00\x00\x00\x00");
    try put(&l, a, u16, kind);
    try put(&l, a, u16, 0);
    for (params) |p| try fixed(&l, a, p);
    return l.items;
}

fn xyz(a: Allocator, v: [3]f64) ![]u8 {
    var l: List = .empty;
    try l.appendSlice(a, "XYZ \x00\x00\x00\x00");
    for (v) |x| try fixed(&l, a, x);
    return l.items;
}

/// sRGB written as a profile: it should change nothing.
fn srgb(a: Allocator) ![]u8 {
    const curve = try para(a, 3, &.{ 2.4, 1.0 / 1.055, 0.055 / 1.055, 1.0 / 12.92, 0.04045 });
    return profile(a, "RGB ", "XYZ ", &.{
        .{ "rXYZ", try xyz(a, .{ 0.4361, 0.2225, 0.0139 }) },
        .{ "gXYZ", try xyz(a, .{ 0.3851, 0.7169, 0.0971 }) },
        .{ "bXYZ", try xyz(a, .{ 0.1431, 0.0606, 0.7142 }) },
        .{ "rTRC", curve },
        .{ "gTRC", curve },
        .{ "bTRC", curve },
    });
}

fn expectRgb(got: color.Rgb, r: f32, g: f32, b: f32, tolerance: f32) !void {
    try testing.expectApproxEqAbs(r, got.r, tolerance);
    try testing.expectApproxEqAbs(g, got.g, tolerance);
    try testing.expectApproxEqAbs(b, got.b, tolerance);
}

/// The sRGB value of a linear one (IEC 61966-2-1).
fn encoded(linear: f64) f32 {
    return @floatCast(if (linear <= 0.0031308) 12.92 * linear else 1.055 * std.math.pow(f64, linear, 1.0 / 2.4) - 0.055);
}

test "a curve and matrix profile of sRGB changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = try icc.parse(try srgb(arena.allocator()));
    try testing.expectEqual(icc.Data.rgb, p.data);
    for ([_][3]f64{ .{ 0, 0, 0 }, .{ 1, 1, 1 }, .{ 0.5, 0.25, 0.75 }, .{ 1, 0, 0 }, .{ 0.02, 0.03, 0.9 } }) |c| {
        try expectRgb(p.toRgb(.relative, &c), @floatCast(c[0]), @floatCast(c[1]), @floatCast(c[2]), 0.004);
    }
}

test "curves of every kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A gray profile gives the curve's value as luminance.
    for ([_]struct { []const u8, f64, f64 }{
        .{ try curv(a, &.{}), 0.3, 0.3 },
        .{ try curv(a, &.{0x0200}), 0.5, 0.25 },
        .{ try curv(a, &.{ 0, 65535, 65535 }), 0.25, 0.5 },
        .{ try curv(a, &.{ 0, 65535, 65535 }), 0.75, 1 },
        .{ try para(a, 0, &.{2}), 0.5, 0.25 },
        .{ try para(a, 1, &.{ 1, 2, -0.5 }), 0.5, 0.5 },
        .{ try para(a, 1, &.{ 1, 2, -0.5 }), 0.1, 0 },
        .{ try para(a, 2, &.{ 1, 2, -0.5, 0.25 }), 0.5, 0.75 },
        .{ try para(a, 2, &.{ 1, 2, -0.5, 0.25 }), 0.1, 0.25 },
        .{ try para(a, 3, &.{ 2, 1, 0, 0.5, 0.5 }), 0.6, 0.36 },
        .{ try para(a, 3, &.{ 2, 1, 0, 0.5, 0.5 }), 0.4, 0.2 },
        .{ try para(a, 4, &.{ 2, 1, 0, 0.5, 0.5, 0.25, 0.125 }), 0.6, 0.61 },
        .{ try para(a, 4, &.{ 2, 1, 0, 0.5, 0.5, 0.25, 0.125 }), 0.4, 0.325 },
        // Clipped to 0..1 (10.18).
        .{ try para(a, 2, &.{ 1, 4, 0, 0 }), 0.5, 1 },
    }) |case| {
        const p = try icc.parse(try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", case[0] }}));
        const want = encoded(case[2]);
        // The absolute intent: the curve alone, without moving the black.
        try expectRgb(p.toRgb(.absolute, &.{case[1]}), want, want, want, 0.002);
    }
    // With a Lab connection space the curve gives L*.
    const lab = try icc.parse(try profile(a, "GRAY", "Lab ", &.{.{ "kTRC", try curv(a, &.{}) }}));
    const mid = lab.toRgb(.relative, &.{0.5});
    try expectRgb(mid, encoded(0.1842), encoded(0.1842), encoded(0.1842), 0.003);
}

/// An `mft1` or `mft2` tag from `n` inputs with a grid of 2, whose corner `i`
/// (the first input the highest bit) has the Lab value `corner(i)`.
fn mft(a: Allocator, wide: bool, n: u8, corners: []const [3]u16) ![]u8 {
    var l: List = .empty;
    try l.appendSlice(a, if (wide) "mft2\x00\x00\x00\x00" else "mft1\x00\x00\x00\x00");
    try l.appendSlice(a, &.{ n, 3, 2, 0 });
    for (0..9) |i| try fixed(&l, a, if (i % 4 == 0) 1 else 0);
    if (wide) {
        try put(&l, a, u16, 2);
        try put(&l, a, u16, 2);
        for (0..n) |_| {
            try put(&l, a, u16, 0);
            try put(&l, a, u16, 65535);
        }
        for (corners) |c| for (c) |v| try put(&l, a, u16, v);
        for (0..3) |_| {
            try put(&l, a, u16, 0);
            try put(&l, a, u16, 65535);
        }
    } else {
        for (0..n) |_| for (0..256) |i| try l.append(a, @intCast(i));
        for (corners) |c| for (c) |v| try l.append(a, @intCast(v));
        for (0..3) |_| for (0..256) |i| try l.append(a, @intCast(i));
    }
    return l.items;
}

test "table profiles: the grid, its order, and the two Lab encodings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Black ink alone, or all: black. Nothing: white. Only the corner reached
    // by the last input is a mid gray, which pins the order of the grid.
    var corners: [16][3]u16 = undefined;
    for (&corners) |*c| c.* = .{ 0, 128, 128 };
    corners[0] = .{ 255, 128, 128 };
    corners[1] = .{ 128, 128, 128 };
    const narrow = try icc.parse(try profile(a, "CMYK", "Lab ", &.{.{ "A2B0", try mft(a, false, 4, &corners) }}));
    try expectRgb(narrow.toRgb(.relative, &.{ 0, 0, 0, 0 }), 1, 1, 1, 0.01);
    try expectRgb(narrow.toRgb(.relative, &.{ 1, 0, 0, 0 }), 0, 0, 0, 0.01);
    const gray_of_half = narrow.toRgb(.relative, &.{ 0, 0, 0, 1 });
    try testing.expect(gray_of_half.r > 0.4 and gray_of_half.r < 0.55);
    // Halfway to a corner is halfway in L*.
    try expectRgb(narrow.toRgb(.relative, &.{ 0.5, 0, 0, 0 }), gray_of_half.r, gray_of_half.g, gray_of_half.b, 0.01);

    // The 16-bit table's own encoding has L* 100 at FF00 and a* 0 at 8000.
    var wide_corners: [8][3]u16 = @splat(.{ 0, 0x8000, 0x8000 });
    wide_corners[7] = .{ 0xFF00, 0x8000, 0x8000 };
    const wide = try icc.parse(try profile(a, "RGB ", "Lab ", &.{.{ "A2B0", try mft(a, true, 3, &wide_corners) }}));
    try expectRgb(wide.toRgb(.relative, &.{ 1, 1, 1 }), 1, 1, 1, 0.002);
    try expectRgb(wide.toRgb(.relative, &.{ 0, 0, 0 }), 0, 0, 0, 0.002);
}

test "the table of the rendering intent, or the first one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const white: [8][3]u16 = @splat(.{ 255, 128, 128 });
    const black: [8][3]u16 = @splat(.{ 0, 128, 128 });
    const p = try icc.parse(try profile(a, "RGB ", "Lab ", &.{
        .{ "A2B0", try mft(a, false, 3, &black) },
        .{ "A2B1", try mft(a, false, 3, &white) },
    }));
    const in = [3]f64{ 0.5, 0.5, 0.5 };
    try testing.expect(p.toRgb(.relative, &in).r > 0.99);
    try testing.expect(p.toRgb(.absolute, &in).r > 0.99);
    try testing.expect(p.toRgb(.perceptual, &in).r < 0.01);
    try testing.expect(p.toRgb(.saturation, &in).r < 0.01);
    try testing.expectEqual(icc.Intent.relative, icc.Intent.fromName("Nonsense"));
    try testing.expectEqual(icc.Intent.saturation, icc.Intent.fromName("Saturation"));
}

/// An `mAB ` tag of three inputs: curves, matrix and, with `clut`, a grid of 2.
fn mab(a: Allocator, in_curve: []const u8, clut: bool, matrix: [12]f64, out_curve: []const u8) ![]u8 {
    var body: List = .empty;
    var offsets: [5]u32 = @splat(0); // B, matrix, M, grid, A
    const three = struct {
        fn f(l: *List, al: Allocator, c: []const u8) !u32 {
            const at: u32 = @intCast(32 + l.items.len);
            for (0..3) |_| {
                try l.appendSlice(al, c);
                try l.appendNTimes(al, 0, std.mem.alignForward(usize, c.len, 4) - c.len);
            }
            return at;
        }
    }.f;
    offsets[0] = try three(&body, a, out_curve);
    offsets[1] = @intCast(32 + body.items.len);
    for (matrix) |m| try fixed(&body, a, m);
    offsets[2] = try three(&body, a, try curv(a, &.{}));
    if (clut) {
        offsets[3] = @intCast(32 + body.items.len);
        try body.appendSlice(a, &.{ 2, 2, 2 });
        try body.appendNTimes(a, 0, 13);
        try body.appendSlice(a, &.{ 2, 0, 0, 0 });
        for (0..8) |i| for (0..3) |j| try put(&body, a, u16, if ((i >> @intCast(2 - j)) & 1 == 1) 65535 else 0);
        offsets[4] = try three(&body, a, in_curve);
    }
    var l: List = .empty;
    try l.appendSlice(a, "mAB \x00\x00\x00\x00\x03\x03\x00\x00");
    for (offsets) |o| try put(&l, a, u32, o);
    try l.appendSlice(a, body.items);
    return l.items;
}

test "an mAB table runs its parts in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The matrix sends the first component to X, Y and Z alike as the white
    // point, in the encoding of XYZ (1.0 is 32768).
    const half = 32768.0 / 65535.0;
    const matrix = [12]f64{ 0.9642 * half, 0, 0, 1 * half, 0, 0, 0.8249 * half, 0, 0, 0, 0, 0 };
    for ([_]bool{ false, true }) |clut| {
        const tag = try mab(a, try curv(a, &.{}), clut, matrix, try curv(a, &.{}));
        const p = try icc.parse(try profile(a, "RGB ", "XYZ ", &.{.{ "A2B0", tag }}));
        const want = encoded(0.5);
        try expectRgb(p.toRgb(.relative, &.{ 0.5, 0.9, 0.1 }), want, want, want, 0.003);
    }
    // The A curves come first: squared before the grid.
    const tag = try mab(a, try curv(a, &.{0x0200}), true, matrix, try curv(a, &.{}));
    const p = try icc.parse(try profile(a, "RGB ", "XYZ ", &.{.{ "A2B0", tag }}));
    try expectRgb(p.toRgb(.relative, &.{ 0.5, 0, 0 }), encoded(0.25), encoded(0.25), encoded(0.25), 0.003);
}

/// A table from the connection space to four inks, giving `inks` everywhere:
/// `mft2`, or `mBA ` with `v4`.
fn toInks(a: Allocator, v4: bool, inks: [4]u16) ![]u8 {
    var l: List = .empty;
    if (!v4) {
        try l.appendSlice(a, "mft2\x00\x00\x00\x00\x03\x04\x02\x00");
        for (0..9) |i| try fixed(&l, a, if (i % 4 == 0) 1 else 0);
        try put(&l, a, u16, 2);
        try put(&l, a, u16, 2);
        for (0..3) |_| {
            try put(&l, a, u16, 0);
            try put(&l, a, u16, 65535);
        }
        for (0..8) |_| for (inks) |v| try put(&l, a, u16, v);
        for (0..4) |_| {
            try put(&l, a, u16, 0);
            try put(&l, a, u16, 65535);
        }
        return l.items;
    }
    // B curves at 32, the grid at 68; no matrix, M or A curves.
    try l.appendSlice(a, "mBA \x00\x00\x00\x00\x03\x04\x00\x00");
    for ([_]u32{ 32, 0, 0, 68, 0 }) |o| try put(&l, a, u32, o);
    for (0..3) |_| try l.appendSlice(a, try curv(a, &.{}));
    try l.appendSlice(a, &.{ 2, 2, 2 });
    try l.appendNTimes(a, 0, 13);
    try l.appendSlice(a, &.{ 2, 0, 0, 0 });
    for (0..8) |_| for (inks) |v| try put(&l, a, u16, v);
    return l.items;
}

test "black point compensation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A curve that starts at an eighth: that becomes the screen's black.
    const raised = try icc.parse(try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{ 0x2000, 0xFFFF }) }}));
    try expectRgb(raised.toRgb(.relative, &.{0}), 0, 0, 0, 0.002);
    const half = encoded(0.5);
    try expectRgb(raised.toRgb(.relative, &.{0.5}), half, half, half, 0.002);
    // Not for the absolute intent.
    const kept = encoded(0.5625);
    try expectRgb(raised.toRgb(.absolute, &.{0.5}), kept, kept, kept, 0.002);
    // Nor where the darkest colour is lighter than L* 50.
    const pale = try icc.parse(try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{ 0x8000, 0xFFFF }) }}));
    const middle = encoded(32768.0 / 65535.0);
    try expectRgb(pale.toRgb(.relative, &.{0}), middle, middle, middle, 0.002);

    // A printer's profile: black ink alone is L* 20, all four inks L* 0.
    var corners: [16][3]u16 = @splat(.{ 0xFF00, 0x8000, 0x8000 });
    corners[1] = .{ 0x3300, 0x8000, 0x8000 };
    corners[15] = .{ 0, 0x8000, 0x8000 };
    const to_pcs = try mft(a, true, 4, &corners);
    const k = [4]f64{ 0, 0, 0, 1 };
    const without = try icc.parse(try profile(a, "CMYK", "Lab ", &.{.{ "A2B0", to_pcs }}));
    try testing.expect(without.toRgb(.relative, &k).r > 0.15);
    for ([_]bool{ false, true }) |v4| {
        // It prints black with black ink alone, so that is its black.
        const tags: []const Tag = &.{ .{ "A2B1", to_pcs }, .{ "B2A0", try toInks(a, v4, .{ 0, 0, 0, 0xFFFF }) } };
        const bytes = try profile(a, "CMYK", "Lab ", tags);
        // Only for a printer.
        try testing.expect((try icc.parse(bytes)).toRgb(.relative, &k).r > 0.15);
        @memcpy(bytes[12..16], "prtr");
        const printer = try icc.parse(bytes);
        try expectRgb(printer.toRgb(.relative, &k), 0, 0, 0, 0.003);
        try testing.expect(printer.toRgb(.relative, &.{ 0, 0, 0, 0 }).r > 0.99);
        // A reverse table that does not give four inks is not asked.
        const three = try toInks(a, v4, .{ 0, 0, 0, 0xFFFF });
        three[9] = 3;
        const odd = try profile(a, "CMYK", "Lab ", &.{ .{ "A2B1", to_pcs }, .{ "B2A0", three } });
        @memcpy(odd[12..16], "prtr");
        try testing.expect((try icc.parse(odd)).toRgb(.relative, &k).r > 0.15);
    }

    // Version 4 fixes the black of a perceptual table at L* 3.1373.
    var dim: [8][3]u16 = @splat(.{ 8, 128, 128 });
    dim[0] = .{ 0, 128, 128 };
    const table = try profile(a, "RGB ", "Lab ", &.{.{ "A2B0", try mft(a, false, 3, &dim) }});
    const one = [3]f64{ 1, 1, 1 };
    try testing.expect((try icc.parse(table)).toRgb(.perceptual, &one).r > 0.03);
    table[8] = 4;
    try testing.expect((try icc.parse(table)).toRgb(.perceptual, &one).r < 0.01);
}

test "what a profile may not say" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const refused = struct {
        fn f(al: Allocator, data: *const [4]u8, pcs: *const [4]u8, tag: []const u8) !void {
            try testing.expectError(error.BadProfile, icc.parse(try profile(al, data, pcs, &.{.{ "A2B0", tag }})));
        }
    }.f;
    const corners: [16][3]u16 = @splat(.{ 100, 128, 128 });
    // No signature.
    const unsigned = try srgb(a);
    unsigned[36] = 'x';
    try testing.expectError(error.BadProfile, icc.parse(unsigned));
    // More tags than are searched.
    var many: [1025]Tag = @splat(.{ "none", "" });
    many[0] = .{ "kTRC", try curv(a, &.{}) };
    try testing.expectError(error.BadProfile, icc.parse(try profile(a, "GRAY", "XYZ ", &many)));
    // A table for other numbers of channels than the profile has.
    try refused(a, "RGB ", "Lab ", try mft(a, false, 4, &corners));
    const outputs = try mft(a, false, 3, corners[0..8]);
    outputs[9] = 4;
    try refused(a, "RGB ", "Lab ", outputs);
    // 8-bit XYZ.
    try refused(a, "RGB ", "XYZ ", try mft(a, false, 3, corners[0..8]));
    // A grid of fewer than two points, and curves of fewer than two entries.
    for ([_]u8{ 0, 1 }) |points| {
        const grid = try mft(a, false, 3, corners[0..8]);
        grid[10] = points;
        try refused(a, "RGB ", "Lab ", grid);
    }
    for ([_]usize{ 49, 51 }) |at| {
        const entries = try mft(a, true, 3, corners[0..8]);
        entries[at] = 1;
        try refused(a, "RGB ", "Lab ", entries);
    }
    // A grid of neither 1 nor 2 bytes a value.
    const matrix: [12]f64 = @splat(0.2);
    const precise = try mab(a, try curv(a, &.{}), true, matrix, try curv(a, &.{}));
    const clut_at = std.mem.readInt(u32, precise[24..28], .big);
    precise[clut_at + 16] = 0;
    try refused(a, "RGB ", "XYZ ", precise);
    // Without a grid there must be as many inputs as outputs.
    const bare = try mab(a, try curv(a, &.{}), false, matrix, try curv(a, &.{}));
    bare[8] = 4;
    try refused(a, "CMYK", "XYZ ", bare);
    // A curve's value is kept in 0..1 (10.18).
    const over: icc.Curve = .{ .para = .{ .kind = 2, .p = .{ 1, 4, 0, 0, 0, 0, 0 } } };
    try testing.expectEqual(@as(f64, 1), over.eval(0.5));
    const under: icc.Curve = .{ .para = .{ .kind = 2, .p = .{ 1, 1, 0, -0.9, 0, 0, 0 } } };
    try testing.expectEqual(@as(f64, 0), under.eval(0.5));
}

test "damaged profiles are refused or read, never overrun" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var corners: [16][3]u16 = @splat(.{ 100, 128, 128 });
    const matrix: [12]f64 = @splat(0.2);
    var good: std.ArrayList([]const u8) = .empty;
    try good.appendSlice(a, &.{
        try srgb(a),
        try profile(a, "CMYK", "Lab ", &.{.{ "A2B0", try mft(a, false, 4, &corners) }}),
        try profile(a, "RGB ", "XYZ ", &.{.{ "A2B0", try mft(a, true, 3, corners[0..8]) }}),
        try profile(a, "RGB ", "XYZ ", &.{.{ "A2B1", try mab(a, try curv(a, &.{ 0, 65535 }), true, matrix, try para(a, 4, &.{ 1, 1, 0, 1, 0, 0, 0 })) }}),
    });
    for ([_]bool{ false, true }) |v4| {
        const printer = try profile(a, "CMYK", "Lab ", &.{ .{ "A2B0", try mft(a, false, 4, &corners) }, .{ "B2A0", try toInks(a, v4, .{ 1, 2, 3, 4 }) } });
        @memcpy(printer[12..16], "prtr");
        try good.append(a, printer);
    }
    var prng = std.Random.DefaultPrng.init(22);
    const random = prng.random();
    const in = [4]f64{ 0.1, 0.9, 0.5, 1 };
    for (good.items) |bytes| {
        _ = try icc.parse(bytes);
        // Cut anywhere. Each copy is exactly as long, so an overrun is seen.
        var len: usize = 0;
        while (len < bytes.len) : (len += if (bytes.len > 2000) 7 else 1) {
            const cut = try testing.allocator.dupe(u8, bytes[0..len]);
            defer testing.allocator.free(cut);
            if (icc.parse(cut)) |p| {
                _ = p.toRgb(.relative, &in);
            } else |_| {}
        }
        // Bytes changed, mostly in the header and the sizes at the start.
        const copy = try testing.allocator.dupe(u8, bytes);
        defer testing.allocator.free(copy);
        for (0..4000) |_| {
            @memcpy(copy, bytes);
            for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
                const limit = if (random.boolean()) @min(copy.len, 300) else copy.len;
                copy[random.uintLessThan(usize, limit)] = if (random.boolean()) 0xFF else random.int(u8);
            }
            if (icc.parse(copy)) |p| {
                for ([_]icc.Intent{ .perceptual, .relative }) |intent| {
                    const c = p.toRgb(intent, &in);
                    try testing.expect(c.r >= 0 and c.r <= 1 and c.g >= 0 and c.g <= 1 and c.b >= 0 and c.b <= 1);
                }
            } else |_| {}
        }
    }
}

/// The colours of the fills of a page whose resources have `C` as the colour
/// space `space`, with the objects `extra` from number 5.
fn fills(a: Allocator, content: []const u8, space: []const u8, extra: []const []const u8) !struct { []const color.Rgb, display.Omissions } {
    const bytes = try it.page(a, content, try std.fmt.allocPrint(a, "/ColorSpace << /C {s} >>", .{space}), extra, "");
    const r = try it.render(bytes);
    defer it.done(r);
    var out: std.ArrayList(color.Rgb) = .empty;
    for (r.list.commands) |c| if (c == .fill) try out.append(a, c.fill.paint.color);
    return .{ out.items, r.list.omissions };
}

fn stream(a: Allocator, entries: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{ entries, data.len, data });
}

test "CalGray and CalRGB use their gamma and matrix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const gray, const omitted = try fills(a, "/C cs 0.5 sc 0 0 1 1 re f", "[/CalGray << /WhitePoint [0.9505 1 1.089] /Gamma 2 >>]", &.{});
    try expectRgb(gray[0], encoded(0.25), encoded(0.25), encoded(0.25), 0.002);
    try testing.expectEqual(display.Omissions{}, omitted);
    // sRGB's primaries as the matrix, with a gamma of 1: linear light.
    const rgb, _ = try fills(a, "/C cs 0.5 0 0 sc 0 0 1 1 re f 1 1 1 sc 0 0 1 1 re f", "[/CalRGB << /WhitePoint [0.9505 1 1.089] /Matrix [0.4124 0.2126 0.0193 0.3576 0.7152 0.1192 0.1805 0.0722 0.9505] >>]", &.{});
    try expectRgb(rgb[0], encoded(0.5), 0, 0, 0.03);
    try expectRgb(rgb[1], 1, 1, 1, 0.003);
    // Entries that make no sense are left at their defaults.
    const odd, _ = try fills(a, "/C cs 0.5 sc 0 0 1 1 re f", "[/CalGray << /Gamma -3 >>]", &.{});
    try expectRgb(odd[0], encoded(0.5), encoded(0.5), encoded(0.5), 0.002);
}

test "an ICC space uses its profile, its range and the intent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const linear = try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{}) }});
    const half = encoded(0.5);
    const plain, const omitted = try fills(a, "/C cs 0 0 1 1 re f 0.5 sc 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 1", linear)});
    try expectRgb(plain[0], 0, 0, 0, 0.001);
    try expectRgb(plain[1], half, half, half, 0.002);
    try testing.expectEqual(display.Omissions{}, omitted);
    // Components go through the range; the initial colour is kept inside it.
    const ranged, _ = try fills(a, "/C cs 0 0 1 1 re f 100 sc 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 1 /Range [50 150]", linear)});
    try expectRgb(ranged[0], 0, 0, 0, 0.001);
    try expectRgb(ranged[1], half, half, half, 0.002);
    // Indexed over an ICC space.
    const indexed, _ = try fills(a, "/C cs 1 sc 0 0 1 1 re f", "[/Indexed [/ICCBased 5 0 R] 1 <00 80>]", &.{try stream(a, "/N 1", linear)});
    try expectRgb(indexed[0], encoded(128.0 / 255.0), encoded(128.0 / 255.0), encoded(128.0 / 255.0), 0.002);
    // The bytes of an Indexed table cover the range of the base.
    const indexed_range, _ = try fills(a, "/C cs 1 sc 0 0 1 1 re f", "[/Indexed [/ICCBased 5 0 R] 1 <00 80>]", &.{try stream(a, "/N 1 /Range [50 150]", linear)});
    try expectRgb(indexed_range[0], encoded(128.0 / 255.0), encoded(128.0 / 255.0), encoded(128.0 / 255.0), 0.002);
    // `ri` also changes a colour already set.
    const white: [8][3]u16 = @splat(.{ 255, 128, 128 });
    const black: [8][3]u16 = @splat(.{ 0, 128, 128 });
    const two = try profile(a, "RGB ", "Lab ", &.{ .{ "A2B0", try mft(a, false, 3, &black) }, .{ "A2B1", try mft(a, false, 3, &white) } });
    const intents, _ = try fills(a, "/C cs 0.5 0.5 0.5 sc 0 0 1 1 re f /Perceptual ri 0 0 1 1 re f /RelativeColorimetric ri 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 3", two)});
    try testing.expect(intents[0].r > 0.99 and intents[1].r < 0.01 and intents[2].r > 0.99);
    // An intent set before the space applies to it.
    const before, _ = try fills(a, "/Perceptual ri /C cs 0.5 0.5 0.5 sc 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 3", two)});
    try testing.expect(before[0].r < 0.01);
    // An image's own intent comes before that of the graphics state.
    const image = try stream(a, "/Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /Intent /Perceptual /ColorSpace [/ICCBased 6 0 R]", "\x80\x80\x80");
    const bytes = try it.page(a, "/I Do", "/XObject << /I 5 0 R >>", &.{ image, try stream(a, "/N 3", two) }, "");
    const r = try it.render(bytes);
    defer it.done(r);
    for (r.list.commands) |c| if (c == .image) {
        const px = (try pdf.image.decode(&r.doc, a, c.image)).pixels;
        try testing.expect(px.rgba[0] < 3);
        return;
    };
    return error.NoImage;
}

test "a profile that cannot be used gives way to the alternate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, color.Rgb }{
        // No usable profile: the Alternate, a CalGray of gamma 2.
        .{ "/N 1 /Alternate [/CalGray << /Gamma 2 >>]", color.grayRgb(encoded(0.25)) },
        // No Alternate, or one of the wrong size: the device space.
        .{ "/N 1", color.grayRgb(0.5) },
        .{ "/N 1 /Alternate /DeviceRGB", color.grayRgb(0.5) },
    }) |case| {
        const got, const omitted = try fills(a, "/C cs 0.5 sc 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, case[0], "not a profile")});
        try expectRgb(got[0], case[1].r, case[1].g, case[1].b, 0.002);
        try testing.expect(omitted.color_profile);
    }
    // The initial colour is inside the range, also for the alternate.
    const initial, _ = try fills(a, "/C cs 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 1 /Range [0.5 1]", "not a profile")});
    try expectRgb(initial[0], 0.5, 0.5, 0.5, 0.002);
    // A profile for another number of components than `N` says is not used.
    const gray = try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{}) }});
    _, const omitted = try fills(a, "/C cs 0 0 1 sc 0 0 1 1 re f", "[/ICCBased 5 0 R]", &.{try stream(a, "/N 3", gray)});
    try testing.expect(omitted.color_profile);
}

test "the pixels of an image go through its profile" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const linear = try profile(a, "RGB ", "XYZ ", &.{
        .{ "rXYZ", try xyz(a, .{ 0.4361, 0.2225, 0.0139 }) },
        .{ "gXYZ", try xyz(a, .{ 0.3851, 0.7169, 0.0971 }) },
        .{ "bXYZ", try xyz(a, .{ 0.1431, 0.0606, 0.7142 }) },
        .{ "rTRC", try curv(a, &.{}) },
        .{ "gTRC", try curv(a, &.{}) },
        .{ "bTRC", try curv(a, &.{}) },
    });
    // More pixels than the cache of colours has slots, and more colours too.
    const width = 100;
    const height = 60;
    var data: [width * height * 3]u8 = undefined;
    for (0..width * height) |i| data[3 * i ..][0..3].* = .{ @truncate(i), @truncate(i / 256), @truncate(i * 7) };
    const image = try stream(a, try std.fmt.allocPrint(a, "/Type /XObject /Subtype /Image /Width {d} /Height {d} /BitsPerComponent 8 /ColorSpace [/ICCBased 6 0 R]", .{ width, height }), &data);
    const bytes = try it.page(a, "/I Do", "/XObject << /I 5 0 R >>", &.{ image, try stream(a, "/N 3", linear) }, "");
    const r = try it.render(bytes);
    defer it.done(r);
    for (r.list.commands) |c| if (c == .image) {
        const px = (try pdf.image.decode(&r.doc, a, c.image)).pixels;
        for (0..width * height) |i| for (0..3) |k| {
            const want = encoded(@as(f64, @floatFromInt(data[3 * i + k])) / 255) * 255;
            try testing.expectApproxEqAbs(want, @as(f32, @floatFromInt(px.rgba[4 * i + k])), 1.5);
        };
        return;
    };
    return error.NoImage;
}

fn colorsUnderAllocationFailure(gpa: Allocator, bytes: []const u8) !void {
    var doc = try pdf.Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var renderer = pdf.Renderer.init(&doc, .{});
    defer renderer.deinit();
    var dl = try renderer.render(gpa, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    // A failed allocation must not pass for a profile that cannot be used.
    var n: usize = 0;
    for (dl.commands) |c| if (c == .fill) {
        try expectRgb(c.fill.paint.color, encoded(0.5), encoded(0.5), encoded(0.5), 0.003);
        n += 1;
    };
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expect(!dl.omissions.color_profile);
}

test "every failed allocation while reading colour spaces is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const linear = try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{}) }});
    // A long table, so that reading it needs memory of its own.
    var table: [100_000]u8 = @splat('0');
    table[2] = '8';
    const bytes = try it.page(
        a,
        "/C cs 0.5 sc 0 0 1 1 re f /D cs 1 sc 0 0 1 1 re f /E cs 0.5 sc 0 0 1 1 re f",
        "/ColorSpace << /C [/ICCBased 5 0 R] /D [/Indexed [/ICCBased 5 0 R] 1 6 0 R] /E [/CalGray << >>] >>",
        &.{ try stream(a, "/N 1", linear), try stream(a, "/Filter /ASCIIHexDecode", &table) },
        "",
    );
    // Each allocation fails in turn: the page is refused or comes out right.
    // (`checkAllAllocationFailures` will not do: the renderer may go on after
    // failing to keep its scratch memory.)
    for (0..1000) |index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = index });
        colorsUnderAllocationFailure(failing.allocator(), bytes) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        if (!failing.has_induced_failure) return;
    }
    return error.TooManyAllocations;
}

/// The colours of the fills and the pixels of the images of a page, in order.
fn painted(a: Allocator, bytes: []const u8, options: pdf.interp.Options) ![]const color.Rgb {
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var renderer = pdf.Renderer.init(&doc, options);
    defer renderer.deinit();
    var dl = try renderer.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    var out: std.ArrayList(color.Rgb) = .empty;
    for (dl.commands) |c| switch (c) {
        .fill => |f| try out.append(a, f.paint.color),
        .image => |image| {
            const px = (try pdf.image.decode(&doc, a, image)).pixels.rgba;
            try out.append(a, .{ .r = @as(f32, @floatFromInt(px[0])) / 255, .g = @as(f32, @floatFromInt(px[1])) / 255, .b = @as(f32, @floatFromInt(px[2])) / 255 });
        },
        else => {},
    };
    return out.items;
}

fn expectGrays(got: []const color.Rgb, want: []const f32) !void {
    try testing.expectEqual(want.len, got.len);
    for (got, want) |c, w| try expectRgb(c, w, w, w, 0.01);
}

test "default colour spaces take the place of device spaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Gamma 2: a half shows as a quarter of the light.
    const d = encoded(0.25);
    const image = try stream(a, "/Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray", "\x80");
    // 5: the image; 6: a space over DeviceGray, used by the page and by a
    // form that has no default.
    const form_content = "/X cs 1 sc 0 0 1 1 re f 0.5 g 0 0 1 1 re f";
    const form = try stream(a, "/Type /XObject /Subtype /Form /BBox [0 0 9 9] /Resources << /ColorSpace << /X 6 0 R >> >>", form_content);
    const resources = "/XObject << /I 5 0 R /F 7 0 R >> /ColorSpace << /DefaultGray [/CalGray << /Gamma 2 >>] " ++
        "/X 6 0 R /S [/Separation /Spot /DeviceGray << /FunctionType 2 /Domain [0 1] /N 1 >>] >>";
    const content = "0.5 g 0 0 1 1 re f " ++ // the operator
        "/DeviceGray cs 0.5 sc 0 0 1 1 re f " ++ // the space by name
        "/I Do " ++ // an image
        "/X cs 1 sc 0 0 1 1 re f " ++ // under Indexed
        "/S cs 0.5 sc 0 0 1 1 re f " ++ // the alternate of a Separation
        "/F Do " ++ // a form's own resources count there
        "0.5 g 0 0 1 1 re f"; // and the page's again afterwards
    const bytes = try it.page(a, content, resources, &.{ image, "[/Indexed /DeviceGray 1 <00 80>]", form }, "");
    const indexed: f32 = 128.0 / 255.0;
    try expectGrays(try painted(a, bytes, .{}), &.{ d, d, d, encoded(indexed * indexed), d, indexed, 0.5, d });

    // Not Lab, Indexed or Pattern, and as many components as the device space.
    for ([_][]const u8{
        "[/Lab << /WhitePoint [0.95 1 1.09] >>]",
        "[/Indexed /DeviceGray 1 <00 80>]",
        "[/Pattern /DeviceGray]",
        "[/CalRGB << >>]",
    }) |bad| {
        const res = try std.fmt.allocPrint(a, "/ColorSpace << /DefaultGray {s} >>", .{bad});
        try expectGrays(try painted(a, try it.page(a, "0.5 g 0 0 1 1 re f", res, &.{}, ""), .{}), &.{0.5});
    }
}

test "DeviceCMYK shows with the output intent's profile" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A profile whose paper is white and whose black ink is a middle gray.
    var corners: [16][3]u16 = @splat(.{ 255, 128, 128 });
    corners[1] = .{ 135, 128, 128 };
    const cmyk = try stream(a, "/N 4", try profile(a, "CMYK", "Lab ", &.{.{ "A2B0", try mft(a, false, 4, &corners) }}));
    const gray = try stream(a, "/N 1", try profile(a, "GRAY", "XYZ ", &.{.{ "kTRC", try curv(a, &.{}) }}));
    const intents = " /OutputIntents [<< /S /GTS_PDFX /DestOutputProfile 6 0 R >> << /S /GTS_PDFX /DestOutputProfile 5 0 R >>]";
    // `k`, and the initial colour of the space by name, which is black.
    const content = "0 0 0 1 k 0 0 1 1 re f /DeviceCMYK cs 0 0 1 1 re f";
    const bytes = try it.pageIn(a, intents, content, "", &.{ cmyk, gray }, "");
    const shown = try painted(a, bytes, .{});
    const mid = shown[0].r;
    try testing.expect(mid > 0.4 and mid < 0.55);
    try expectGrays(shown, &.{ mid, mid });
    // Turned off: pdf-zig's own conversion.
    const plain = (color.Space{ .cmyk = {} }).toRgb(&.{ 0, 0, 0, 1 });
    const off = try painted(a, bytes, .{ .output_intent = false });
    try expectRgb(off[0], plain.r, plain.g, plain.b, 0.002);
    // A `DefaultCMYK` comes first.
    const own = try it.pageIn(a, intents, content, "/ColorSpace << /DefaultCMYK [/DeviceN [/a /b /c /d] /DeviceGray 7 0 R] >>", &.{ cmyk, gray, try stream(a, "/FunctionType 4 /Domain [0 1 0 1 0 1 0 1] /Range [0 1]", "{ pop pop pop pop 0.25 }") }, "");
    try expectGrays(try painted(a, own, .{}), &.{ 0.25, 0.25 });
}

test "overprinting is passed on with the inks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spot = "[/Separation /Spot /DeviceCMYK << /FunctionType 2 /Domain [0 1] /C0 [0 0 0 0] /C1 [0 1 0.5 0] /N 1 >>]";
    const resources = "/ExtGState << /On << /op true /OPM 1 >> /Stroke << /OP true /op false >> /Both << /OP true >> /Off << /OP false >> >> " ++
        "/ColorSpace << /S " ++ spot ++ " /I [/Indexed /DeviceCMYK 1 <00000000 FF000080>] /J [/Indexed /DeviceGray 1 <00 80>] " ++
        "/T [/Separation /Other /DeviceGray << /FunctionType 2 /Domain [0 1] /N 1 >>] /DefaultCMYK [/DeviceN [/a /b /c /d] /DeviceGray 5 0 R] >>";
    const function = try stream(a, "/FunctionType 4 /Domain [0 1 0 1 0 1 0 1] /Range [0 1]", "{ pop pop pop pop 0.25 }");
    const content = "0 0 1 1 re f " ++ // 0: off
        "/On gs 0.5 0 0 1 k 0 0 1 1 re f " ++ // 1: DeviceCMYK, though a default stands in
        "/S cs 0.5 scn 0 0 1 1 re f " ++ // 2: a spot colour
        "/I cs 1 sc 0 0 1 1 re f " ++ // 3: indexed
        "0.5 g 0 0 1 1 re f " ++ // 4: no inks
        "0 0 m 1 1 l S " ++ // 5: `op` alone leaves stroking
        "/Off gs /Stroke gs 0 0 1 0 K 0 0 1 1 re B " ++ // 6, 7
        "/Off gs /Both gs 0 0 1 1 re B " ++ // 8, 9
        "/J cs 1 sc 0 0 1 1 re f /T cs 0.5 scn 0 0 1 1 re f " ++ // 10, 11: no inks
        "2 -1 0 0 k 0 0 1 1 re f"; // 12: kept in 0..1
    const r = try it.render(try it.page(a, content, resources, &.{function}, ""));
    defer it.done(r);
    var got: std.ArrayList(?display.Overprint) = .empty;
    for (r.list.commands) |c| switch (c) {
        .fill => |f| try got.append(a, f.overprint),
        .stroke => |s| try got.append(a, s.overprint),
        else => {},
    };
    try testing.expect(r.list.omissions.overprint);
    const want = [_]?display.Overprint{
        null,
        .{ .nonzero = true, .inks = .{ 0.5, 0, 0, 1 } },
        .{ .inks = .{ 0, 0.5, 0.25, 0 } },
        .{ .inks = .{ 1, 0, 0, 128.0 / 255.0 } },
        .{},
        null,
        null,
        .{ .nonzero = true, .inks = .{ 0, 0, 1, 0 } },
    };
    try testing.expectEqual(@as(usize, 13), got.items.len);
    try testing.expectEqualDeep(@as(?display.Overprint, .{}), got.items[10]);
    try testing.expectEqualDeep(@as(?display.Overprint, .{}), got.items[11]);
    try testing.expectEqual([4]f32{ 1, 0, 0, 0 }, got.items[12].?.inks.?);
    for (want, got.items[0..want.len]) |w, g| try testing.expectEqualDeep(w, g);
    try testing.expect(got.items[8] != null and got.items[9] != null);
}

test "images, shadings and text carry overprinting and transfer functions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const invert = "<< /FunctionType 2 /Domain [0 1] /C0 [1] /C1 [0] /N 1 >>";
    const resources = "/Font << /F 5 0 R >> /XObject << /I 6 0 R /M 7 0 R >> /Shading << /H << /ShadingType 2 /ColorSpace /DeviceGray /Coords [0 0 1 1] /Function << /FunctionType 2 /Domain [0 1] /N 1 >> >> >> " ++
        "/ExtGState << /G << /op true /OP false /OPM 1 /TR " ++ invert ++ " >> /R << /TR " ++ invert ++ " /TR2 [" ++ invert ++ " /Identity /Identity /Identity] >> " ++
        "/D << /TR2 /Default >> /N << /TR /Identity >> /Short << /TR [" ++ invert ++ " " ++ invert ++ "] >> " ++
        "/Over << /TR << /FunctionType 2 /Domain [0 1] /C0 [-1] /C1 [3] /N 1 >> >> >>";
    const image = try stream(a, "/Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceGray", "\x80");
    const mask = try stream(a, "/Type /XObject /Subtype /Image /Width 8 /Height 1 /ImageMask true", "\x0f");
    const content = "/G gs 0 0 0 1 k BT /F 10 Tf (a) Tj ET /I Do /M Do /H sh " ++
        "/R gs 0 0 1 1 re f /D gs 0 0 1 1 re f /G gs /N gs 0 0 1 1 re f /G gs /Short gs 0 0 1 1 re f /Over gs 0 0 1 1 re f";
    const r = try it.render(try it.page(a, content, resources, &.{ "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>", image, mask }, ""));
    defer it.done(r);
    var filled: usize = 0;
    var images: usize = 0;
    const black: display.Overprint = .{ .nonzero = true, .inks = .{ 0, 0, 0, 1 } };
    for (r.list.commands) |c| switch (c) {
        .text => |t| {
            try testing.expectEqualDeep(@as(?display.Overprint, black), t.overprint);
            try testing.expectEqual(null, t.stroke_overprint);
            try testing.expectEqual(@as(f32, 1), t.transfer.?[2][0]);
            try testing.expectEqual(@as(f32, 0), t.transfer.?[0][255]);
        },
        .image => |i| {
            // The samples are not the current colour; a stencil paints it.
            try testing.expectEqualDeep(@as(?display.Overprint, if (i.is_mask) black else .{}), i.overprint);
            try testing.expect(i.transfer != null);
            images += 1;
        },
        .shading => |s| {
            try testing.expectEqualDeep(@as(?display.Overprint, .{}), s.overprint);
            try testing.expect(s.transfer != null);
        },
        .fill => |f| {
            defer filled += 1;
            if (filled == 0) {
                // `TR2` before `TR`: red turned over, the others unchanged.
                try testing.expectEqual(@as(f32, 1), f.transfer.?[0][0]);
                try testing.expectEqual(@as(f32, 0), f.transfer.?[1][0]);
            } else if (filled == 4) {
                try testing.expectEqual(@as(f32, 0), f.transfer.?[0][0]);
                try testing.expectEqual(@as(f32, 1), f.transfer.?[0][255]);
            } else try testing.expectEqual(null, f.transfer);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 5), filled);
    try testing.expectEqual(@as(usize, 2), images);
}
