// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! JPEG 2000 against images of our own made by OpenJPEG (`test/fixtures/jpx`,
//! decision 0029).

const std = @import("std");
const testing = std.testing;
const jpx = @import("jpx.zig");
const Allocator = std.mem.Allocator;

test "jpx: the boxes and headers of OpenJPEG's files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { data: []const u8, components: usize = 3, tiles: usize = 1, order: u8 = 0, layers: u16 = 1, levels: u8 = 4, precision: u8 = 8, colour: ?u32 = 16, reversible: bool = true };
    for ([_]Case{
        .{ .data = @embedFile("jpx/gray.jp2"), .components = 1, .colour = 17 },
        .{ .data = @embedFile("jpx/rgb.jp2") },
        .{ .data = @embedFile("jpx/rgba.jp2"), .components = 4 },
        .{ .data = @embedFile("jpx/deep.jp2"), .components = 1, .precision = 16, .colour = 17 },
        .{ .data = @embedFile("jpx/bare.j2k"), .colour = null },
        .{ .data = @embedFile("jpx/lossy.jp2"), .reversible = false },
        .{ .data = @embedFile("jpx/tiles.jp2"), .tiles = 6 },
        .{ .data = @embedFile("jpx/layers.jp2"), .layers = 3 },
        .{ .data = @embedFile("jpx/rlcp.jp2"), .layers = 2, .order = 1 },
        .{ .data = @embedFile("jpx/rpcl.jp2"), .order = 2, .levels = 2 },
        .{ .data = @embedFile("jpx/pcrl.jp2"), .order = 3, .levels = 2 },
        .{ .data = @embedFile("jpx/cprl.jp2"), .order = 4, .levels = 2, .tiles = 4 },
    }) |case| {
        const file = try jpx.parseFile(a, case.data);
        if (case.colour) |c| try testing.expectEqual(c, file.colour.?.enumerated) else try testing.expectEqual(null, file.colour);
        const s = try jpx.parseCodestream(a, file.codestream, .{});
        try testing.expectEqual(37, s.x1 - s.x0);
        try testing.expectEqual(29, s.y1 - s.y0);
        try testing.expectEqual(case.components, s.components.len);
        try testing.expectEqual(case.precision, s.components[0].precision);
        try testing.expectEqual(case.tiles, s.tiles.len);
        try testing.expect(!s.truncated);
        for (s.tiles) |*tile| {
            try testing.expect(tile.parts.items.len > 0);
            try testing.expectEqual(case.order, s.general(tile).order);
            try testing.expectEqual(case.layers, s.general(tile).layers);
            try testing.expectEqual(case.levels, s.style(tile, 0).levels);
            try testing.expectEqual(case.reversible, s.style(tile, 0).reversible);
        }
    }
    // The image's place on the reference grid, and the tiles' beside it.
    const offset = try jpx.parseCodestream(a, (try jpx.parseFile(a, @embedFile("jpx/offset.jp2"))).codestream, .{});
    try testing.expectEqual([4]u32{ 5, 3, 42, 32 }, [4]u32{ offset.x0, offset.y0, offset.x1, offset.y1 });
    try testing.expectEqual([4]u32{ 1, 2, 20, 20 }, [4]u32{ offset.tile_x0, offset.tile_y0, offset.tile_width, offset.tile_height });
}

fn parseOnly(gpa: Allocator, data: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const file = try jpx.parseFile(arena.allocator(), data);
    _ = try jpx.parseCodestream(arena.allocator(), file.codestream, .{ .max_pixels = 1 << 16 });
}

test "jpx: headers that are cut short, refused or damaged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const whole = @embedFile("jpx/tiles.jp2");
    const stream = (try jpx.parseFile(a, whole)).codestream;
    try testing.expectError(error.TooLarge, jpx.parseCodestream(a, stream, .{ .max_pixels = 37 * 29 - 1 }));
    try testing.expectError(error.BadData, jpx.parseFile(a, "jpeg"));
    try testing.expectError(error.BadData, jpx.parseCodestream(a, stream[0..60], .{}));

    // Cut inside the data of a later tile: what came before is kept.
    const cut = try jpx.parseCodestream(a, stream[0 .. stream.len - 100], .{});
    try testing.expect(cut.truncated);
    try testing.expect(cut.tiles[0].parts.items.len > 0);

    // A damaged second tile-part keeps the first; a damaged first one is
    // refused.
    const broken = try a.dupe(u8, stream);
    const first = std.mem.indexOf(u8, broken, "\xff\x90").?;
    const second = std.mem.indexOfPos(u8, broken, first + 2, "\xff\x90").?;
    broken[second + 1] = 0x01;
    const kept = try jpx.parseCodestream(a, broken, .{});
    try testing.expect(kept.truncated);
    try testing.expectEqual(0, kept.tiles[1].parts.items.len);
    broken[second + 1] = 0x90;
    broken[first + 5] = 200;
    try testing.expectError(error.BadData, jpx.parseCodestream(a, broken, .{}));

    // A tile size that makes too many tiles to number.
    const many = try a.dupe(u8, stream);
    const siz = std.mem.indexOf(u8, many, "\xff\x51").?;
    @memset(many[siz + 22 ..][0..8], 0);
    many[siz + 25] = 1;
    many[siz + 29] = 1;
    std.mem.writeInt(u32, many[siz + 6 ..][0..4], 1000, .big);
    std.mem.writeInt(u32, many[siz + 10 ..][0..4], 1000, .big);
    try testing.expectError(error.BadData, jpx.parseCodestream(a, many, .{}));

    try testing.checkAllAllocationFailures(testing.allocator, parseOnly, .{@as([]const u8, whole)});

    var prng: std.Random.DefaultPrng = .init(0x0029);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    for (0..4000) |round| {
        const good: []const u8 = if (round % 2 == 0) whole else @embedFile("jpx/cprl.jp2");
        const data = buffer[0..good.len];
        @memcpy(data, good);
        // Most of the damage goes to the headers.
        for (0..random.intRangeAtMost(usize, 1, 8)) |_| data[random.uintLessThan(usize, if (random.boolean()) 200 else data.len)] = random.int(u8);
        const len = if (random.boolean()) data.len else random.uintLessThan(usize, data.len);
        parseOnly(testing.allocator, data[0..len]) catch {};
    }
}

fn segment(a: Allocator, code: u8, body: []const u8) ![]const u8 {
    const head = [4]u8{ 0xFF, code, @intCast((body.len + 2) >> 8), @truncate(body.len + 2) };
    return std.mem.concat(a, u8, &.{ &head, body });
}

/// `stream`, which has one tile, with markers added to the end of its main
/// header and to its tile-part header.
fn withMarkers(a: Allocator, stream: []const u8, main: []const u8, tile: []const u8) ![]const u8 {
    const sot = std.mem.indexOf(u8, stream, "\xff\x90").?;
    const sod = std.mem.indexOfPos(u8, stream, sot, "\xff\x93").?;
    const out = try std.mem.concat(a, u8, &.{ stream[0..sot], main, stream[sot..sod], tile, stream[sod..] });
    const length = out[sot + main.len + 6 ..][0..4];
    std.mem.writeInt(u32, length, std.mem.readInt(u32, length, .big) + @as(u32, @intCast(tile.len)), .big);
    return out;
}

test "jpx: which markers hold for a component of a tile" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stream = (try jpx.parseFile(a, @embedFile("jpx/rgb.jp2"))).codestream;
    // Levels 1, 2 and 3 in a coding style, code-blocks of 32 by 32.
    const main_coc = try segment(a, 0x53, "\x01\x00\x01\x03\x03\x00\x01");
    const tile_cod = try segment(a, 0x52, "\x00\x02\x00\x07\x00\x02\x03\x03\x00\x01");
    const tile_coc = try segment(a, 0x53, "\x02\x00\x03\x03\x03\x00\x01");
    const main_qcc = try segment(a, 0x5D, "\x01\x20\x40");
    const tile_qcc = try segment(a, 0x5D, "\x02\x42\x91\x23\x45\x67");
    const main_rgn = try segment(a, 0x5E, "\x00\x00\x05");
    const tile_rgn = try segment(a, 0x5E, "\x00\x00\x07");
    const poc = try segment(a, 0x5F, "\x00\x00\x00\x07\x05\x00\x01\x01\x01\x00\x09\x06\x03\x04");

    const plain = try jpx.parseCodestream(a, try withMarkers(a, stream, try std.mem.concat(a, u8, &.{ main_coc, main_qcc, main_rgn, poc }), ""), .{});
    const t = &plain.tiles[0];
    try testing.expectEqual(4, plain.style(t, 0).levels);
    try testing.expectEqual(1, plain.style(t, 1).levels);
    try testing.expectEqual(0, plain.quant(t, 0).style);
    try testing.expectEqual(1, plain.quant(t, 1).guard);
    try testing.expectEqual(5, plain.roi(t, 0));
    try testing.expectEqual(0, plain.roi(t, 1));
    try testing.expectEqual(2, plain.changes(t).len);
    try testing.expectEqual(jpx.Change{ .resolution_start = 1, .component_start = 1, .layer_end = 9, .resolution_end = 6, .component_end = 3, .order = 4 }, plain.changes(t)[1]);
    // A component end of 0 stands for 256.
    try testing.expectEqual(5, plain.changes(t)[0].resolution_end);
    try testing.expectEqual(256, plain.changes(t)[0].component_end);

    const tiled = try jpx.parseCodestream(a, try withMarkers(a, stream, try std.mem.concat(a, u8, &.{ main_coc, main_qcc, main_rgn }), try std.mem.concat(a, u8, &.{ tile_cod, tile_coc, tile_qcc, tile_rgn })), .{});
    const u = &tiled.tiles[0];
    // The tile's `COD` beats the main `COC`, and the tile's `COC` beats both.
    try testing.expectEqual(2, tiled.style(u, 0).levels);
    try testing.expectEqual(2, tiled.style(u, 1).levels);
    try testing.expectEqual(3, tiled.style(u, 2).levels);
    try testing.expectEqual(7, tiled.general(u).layers);
    try testing.expectEqual(2, tiled.general(u).order);
    try testing.expectEqual(2, tiled.quant(u, 2).guard);
    try testing.expectEqualSlices(u16, &.{ 0x9123, 0x4567 }, tiled.quant(u, 2).steps);
    try testing.expectEqual(7, tiled.roi(u, 0));

    // A component that is not there, and values no header may hold.
    for ([_][]const u8{
        try segment(a, 0x5D, "\x03\x20\x40"),
        try segment(a, 0x52, "\x00\x00\x00\x00\x00\x02\x03\x03\x00\x01"),
        try segment(a, 0x52, "\x00\x00\x00\x01\x00\x02\x05\x04\x00\x01"),
        try segment(a, 0x52, "\x01\x00\x00\x01\x00\x01\x03\x03\x00\x01\x88\x80"),
        try segment(a, 0x5F, "\x05\x00\x00\x07\x05\x03\x01"),
    }) |bad| {
        try testing.expectError(error.BadData, jpx.parseCodestream(a, try withMarkers(a, stream, bad, ""), .{}));
    }
}

test "jpx: packet headers kept apart come in the order of their numbers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stream = (try jpx.parseFile(a, @embedFile("jpx/rgb.jp2"))).codestream;
    const ppt = try std.mem.concat(a, u8, &.{ try segment(a, 0x61, "\x01def"), try segment(a, 0x61, "\x00abc") });
    const by_tile = try jpx.parseCodestream(a, try withMarkers(a, stream, "", ppt), .{});
    try testing.expect(!by_tile.packed_headers);
    try testing.expectEqualStrings("abcdef", by_tile.tiles[0].packed_headers.items[0]);

    // In the main header a length stands before each tile-part's headers.
    const ppm = try std.mem.concat(a, u8, &.{ try segment(a, 0x60, "\x01cde"), try segment(a, 0x60, "\x00\x00\x00\x00\x05ab") });
    const whole = try jpx.parseCodestream(a, try withMarkers(a, stream, ppm, ""), .{});
    try testing.expect(whole.packed_headers);
    try testing.expectEqualStrings("abcde", whole.tiles[0].packed_headers.items[0]);
    try testing.expectError(error.BadData, jpx.parseCodestream(a, try withMarkers(a, stream, ppm, ppt), .{}));
}

fn box(a: Allocator, kind: *const [4]u8, body: []const u8) ![]const u8 {
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, @intCast(body.len + 8), .big);
    return std.mem.concat(a, u8, &.{ &head, kind, body });
}

test "jpx: palettes, mappings, channels and long boxes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const header = try box(a, "jp2h", try std.mem.concat(a, u8, &.{
        // Two entries of a column of 8 bits and one of 12 signed bits.
        try box(a, "pclr", "\x00\x02\x02\x07\x8b\xff\x0f\xff\x01\x07\xff"),
        try box(a, "cmap", "\x00\x00\x01\x00\x00\x00\x01\x01"),
        try box(a, "cdef", "\x00\x01\x00\x03\x00\x01\x00\x00"),
        // A method not known here, then a profile.
        try box(a, "colr", "\x09\x00\x00x"),
        try box(a, "colr", "\x02\x00\x00profile"),
    }));
    const signature = "\x00\x00\x00\x0cjP  \r\n\x87\n";
    // A codestream box with its length in eight bytes, and one without.
    for ([_][]const u8{ "\x00\x00\x00\x01jp2c\x00\x00\x00\x00\x00\x00\x00\x14data", "\x00\x00\x00\x00jp2cdata" }) |last| {
        const file = try jpx.parseFile(a, try std.mem.concat(a, u8, &.{ signature, header, last }));
        try testing.expectEqualStrings("data", file.codestream);
        try testing.expectEqualStrings("profile", file.colour.?.icc);
        try testing.expectEqualSlices(i32, &.{ 255, -1, 1, 2047 }, file.palette.?.values);
        try testing.expectEqual(jpx.Mapping{ .component = 0, .palette = true, .column = 1 }, file.mapping[1]);
        try testing.expectEqual(jpx.Channel{ .channel = 3, .kind = 1, .colour = 0 }, file.channels[0]);
    }
    try testing.expectError(error.BadData, jpx.parseFile(a, signature ++ "\x00\x00\x00\x00jp2c"));
}
