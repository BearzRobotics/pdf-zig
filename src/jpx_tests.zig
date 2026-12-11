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

const packet = @import("jpx_packet.zig");

const files = [_][]const u8{
    @embedFile("jpx/gray.jp2"),   @embedFile("jpx/rgb.jp2"),         @embedFile("jpx/rgba.jp2"),
    @embedFile("jpx/deep.jp2"),   @embedFile("jpx/bare.j2k"),        @embedFile("jpx/lossy.jp2"),
    @embedFile("jpx/tiles.jp2"),  @embedFile("jpx/layers.jp2"),      @embedFile("jpx/rlcp.jp2"),
    @embedFile("jpx/rpcl.jp2"),   @embedFile("jpx/pcrl.jp2"),        @embedFile("jpx/cprl.jp2"),
    @embedFile("jpx/offset.jp2"), @embedFile("jpx/offset_rpcl.jp2"), @embedFile("jpx/offset_pcrl.jp2"),
};

test "jpx: the packets of OpenJPEG's files use their data to the last byte" {
    for (files, 0..) |data, f| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cs = try jpx.parseCodestream(a, (try jpx.parseFile(a, data)).codestream, .{});
        var budget: packet.Budget = .{};
        for (0..cs.tiles.len) |t| {
            var spans: std.ArrayList(packet.Span) = .empty;
            const tile = try packet.read(a, cs, t, &budget, &spans);
            errdefer std.debug.print("file {d}, tile {d}\n", .{ f, t });
            try testing.expect(!tile.truncated);
            var length: usize = 0;
            for (cs.tiles[t].parts.items) |part| length += part.len;
            try testing.expectEqual(length, spans.items[spans.items.len - 1].body_end);
            // Every code-block that was given got passes that add up.
            for (tile.components) |c| for (c.resolutions) |res| for (res.bands) |band| for (band.parts) |part| for (part.blocks) |block| {
                var passes: u32 = 0;
                for (block.segments.items) |run| passes += run.passes;
                try testing.expectEqual(block.passes, passes);
            };
        }
    }
}

/// The bytes each code-block of the first tile was given, one after another.
fn blockBytes(a: Allocator, stream: []const u8, spans: ?*std.ArrayList(packet.Span)) ![]const u8 {
    const cs = try jpx.parseCodestream(a, stream, .{});
    var budget: packet.Budget = .{};
    const tile = try packet.read(a, cs, 0, &budget, spans);
    try testing.expect(!tile.truncated);
    var out: std.ArrayList(u8) = .empty;
    for (tile.components) |c| for (c.resolutions) |res| for (res.bands) |band| for (band.parts) |part| for (part.blocks) |block| {
        try out.print(a, "{d}:{d} ", .{ block.zero_planes, block.passes });
        for (block.segments.items) |run| for (run.pieces.items) |piece| try out.appendSlice(a, piece);
    };
    return out.items;
}

/// A one-tile stream with its tile data replaced.
fn withData(a: Allocator, stream: []const u8, data: []const u8) ![]u8 {
    const sot = std.mem.indexOf(u8, stream, "\xff\x90").?;
    const sod = std.mem.indexOfPos(u8, stream, sot, "\xff\x93").? + 2;
    const out = try std.mem.concat(a, u8, &.{ stream[0..sod], data, "\xff\xd9" });
    std.mem.writeInt(u32, out[sot + 6 ..][0..4], @intCast(sod - sot + data.len), .big);
    return out;
}

test "jpx: packet markers and packet headers kept apart" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stream = (try jpx.parseFile(a, @embedFile("jpx/layers.jp2"))).codestream;
    var spans: std.ArrayList(packet.Span) = .empty;
    const want = try blockBytes(a, stream, &spans);
    const data = (try jpx.parseCodestream(a, stream, .{})).tiles[0].parts.items[0];

    var inline_data: std.ArrayList(u8) = .empty;
    var headers: std.ArrayList(u8) = .empty;
    var bodies: std.ArrayList(u8) = .empty;
    for (spans.items, 0..) |span, n| {
        const sop = [_]u8{ 0xFF, 0x91, 0, 4, 0, @truncate(n) };
        const header = data[span.header..span.header_end];
        const body = data[span.header_end..span.body_end];
        try inline_data.appendSlice(a, &sop);
        for ([_][]const u8{ header, "\xff\x92", body }) |piece| try inline_data.appendSlice(a, piece);
        for ([_][]const u8{ header, "\xff\x92" }) |piece| try headers.appendSlice(a, piece);
        try bodies.appendSlice(a, &sop);
        try bodies.appendSlice(a, body);
    }
    const cod = std.mem.indexOf(u8, stream, "\xff\x52").?;
    const marked = try a.dupe(u8, stream);
    marked[cod + 4] |= 6;
    try testing.expectEqualStrings(want, try blockBytes(a, try withData(a, marked, inline_data.items), null));

    const apart = try withData(a, marked, bodies.items);
    const ppt = try segment(a, 0x61, try std.mem.concat(a, u8, &.{ "\x00", headers.items }));
    try testing.expectEqualStrings(want, try blockBytes(a, try withMarkers(a, apart, "", ppt), null));
    var length: [4]u8 = undefined;
    std.mem.writeInt(u32, &length, @intCast(headers.items.len), .big);
    const ppm = try segment(a, 0x60, try std.mem.concat(a, u8, &.{ "\x00", &length, headers.items }));
    try testing.expectEqualStrings(want, try blockBytes(a, try withMarkers(a, apart, ppm, ""), null));
}

test "jpx: a change of progression order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Three layers, five resolutions, three components, one precinct, LRCP.
    const stream = (try jpx.parseFile(a, @embedFile("jpx/layers.jp2"))).codestream;
    var spans: std.ArrayList(packet.Span) = .empty;
    const want = try blockBytes(a, stream, &spans);
    try testing.expectEqual(45, spans.items.len);
    const data = (try jpx.parseCodestream(a, stream, .{})).tiles[0].parts.items[0];

    // The two lowest resolutions by resolution first, then the rest by
    // component first within each layer.
    var moved: std.ArrayList(u8) = .empty;
    const take = struct {
        fn one(out: *std.ArrayList(u8), gpa: Allocator, from: []const u8, all: []const packet.Span, l: usize, r: usize, c: usize) !void {
            const span = all[(l * 5 + r) * 3 + c];
            try out.appendSlice(gpa, from[span.header..span.body_end]);
        }
    };
    for (0..2) |r| for (0..3) |l| for (0..3) |c| try take.one(&moved, a, data, spans.items, l, r, c);
    for (0..3) |l| for (2..5) |r| for (0..3) |c| try take.one(&moved, a, data, spans.items, l, r, c);
    const poc = try segment(a, 0x5F, "\x00\x00\x00\x03\x02\x03\x01" ++ "\x00\x00\x00\x03\x05\x03\x00");
    try testing.expectEqualStrings(want, try blockBytes(a, try withData(a, try withMarkers(a, stream, poc, ""), moved.items), null));
}

fn readAll(gpa: Allocator, data: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cs = try jpx.parseCodestream(a, (try jpx.parseFile(a, data)).codestream, .{ .max_pixels = 1 << 16 });
    var budget: packet.Budget = .{};
    for (0..@min(cs.tiles.len, 64)) |t| _ = try packet.read(a, cs, t, &budget, null);
}

test "jpx: damaged packets" {
    try testing.checkAllAllocationFailures(testing.allocator, readAll, .{@as([]const u8, @embedFile("jpx/cprl.jp2"))});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Data cut off inside a packet.
    const stream = (try jpx.parseFile(a, @embedFile("jpx/layers.jp2"))).codestream;
    const data = (try jpx.parseCodestream(a, stream, .{})).tiles[0].parts.items[0];
    const cs = try jpx.parseCodestream(a, try withData(a, stream, data[0 .. data.len / 2]), .{});
    var budget: packet.Budget = .{};
    try testing.expect((try packet.read(a, cs, 0, &budget, null)).truncated);

    var prng: std.Random.DefaultPrng = .init(0x0B29);
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    for (0..6000) |round| {
        const good: []const u8 = files[round % files.len];
        const damaged = buffer[0..good.len];
        @memcpy(damaged, good);
        const start = std.mem.indexOf(u8, good, "\xff\x93").?;
        for (0..random.intRangeAtMost(usize, 1, 12)) |_| damaged[random.intRangeLessThan(usize, if (random.boolean()) start else 100, damaged.len)] = random.int(u8);
        readAll(testing.allocator, damaged) catch {};
    }
}

/// A 1 by 1 gray codestream of two layers with `style` for its code-block and
/// `data` for its tile.
fn tiny(a: Allocator, style: u8, data: []const u8) ![]const u8 {
    const one = "\x00\x00\x00\x01";
    const zero = "\x00\x00\x00\x00";
    const header = try std.mem.concat(a, u8, &.{
        "\xff\x4f",
        try segment(a, 0x51, "\x00\x00" ++ one ++ one ++ zero ++ zero ++ one ++ one ++ zero ++ zero ++ "\x00\x01\x07\x01\x01"),
        try segment(a, 0x52, &.{ 0, 0, 0, 2, 0, 0, 4, 4, style, 1 }),
        try segment(a, 0x5C, "\x40\x40"),
        "\xff\x90\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x01\xff\x93",
    });
    return withData(a, try std.mem.concat(a, u8, &.{ header, "\xff\xd9" }), data);
}

test "jpx: what a code-block's header may say" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Got = struct {
        fn of(gpa: Allocator, style: u8, data: []const u8) !struct { *packet.Tile, packet.Block } {
            const cs = try jpx.parseCodestream(gpa, try tiny(gpa, style, data), .{});
            var budget: packet.Budget = .{};
            const tile = try packet.read(gpa, cs, 0, &budget, null);
            return .{ tile, tile.components[0].resolutions[0].bands[0].parts[0].blocks[0] };
        }
    };
    // 164 passes, the most the codewords give, then one more.
    const many, _ = try Got.of(a, 0, "\xff\x7f\xf0\x00\xc0");
    try testing.expect(many.truncated);
    // One segment goes on from packet to packet: 1 byte, then 1 more.
    const plain, const joined = try Got.of(a, 0, "\xe1a\xc2b");
    try testing.expect(!plain.truncated);
    try testing.expectEqual(1, joined.segments.items.len);
    try testing.expectEqual(2, joined.segments.items[0].passes);
    try testing.expectEqualStrings("b", joined.segments.items[0].pieces.items[1]);
    // With each pass ended, two passes are two segments with a length each.
    const ended, const apart = try Got.of(a, 4, "\xf0\xa0abc\x00");
    try testing.expect(!ended.truncated);
    try testing.expectEqual(2, apart.segments.items.len);
    try testing.expectEqualStrings("a", apart.segments.items[0].pieces.items[0]);
    try testing.expectEqualStrings("bc", apart.segments.items[1].pieces.items[0]);
    // More missing bit-planes than a coefficient has.
    const missing, _ = try Got.of(a, 0, "\xc0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x80\x00\x00");
    try testing.expect(missing.truncated);
}

test "jpx: where the bypass ends its segments, and what an image may keep" {
    // Table D.9: after pass 9, the two raw passes of a bit-plane, then cleanup.
    var ends: [8]u32 = undefined;
    var n: usize = 0;
    for (0..20) |i| if (packet.terminates(1, @intCast(i))) {
        ends[n] = @intCast(i);
        n += 1;
    };
    try testing.expectEqualSlices(u32, &.{ 9, 11, 12, 14, 15, 17, 18 }, ends[0..n]);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stream = (try jpx.parseFile(a, @embedFile("jpx/rpcl.jp2"))).codestream;
    const cs = try jpx.parseCodestream(a, stream, .{});
    var precincts: packet.Budget = .{ .precincts = packet.max_precincts };
    try testing.expectError(error.TooLarge, packet.read(a, cs, 0, &precincts, null));
    var blocks: packet.Budget = .{ .blocks = packet.max_blocks };
    try testing.expectError(error.TooLarge, packet.read(a, cs, 0, &blocks, null));
    // The most layers there can be, times its precincts.
    const layered = try a.dupe(u8, stream);
    const cod = std.mem.indexOf(u8, layered, "\xff\x52").?;
    layered[cod + 6] = 0xFF;
    layered[cod + 7] = 0xFF;
    var budget: packet.Budget = .{};
    try testing.expectError(error.TooLarge, packet.read(a, try jpx.parseCodestream(a, layered, .{}), 0, &budget, null));
}

test "jpx: a header ending in 0xFF is followed by its stuffed byte" {
    var plain: packet.Bits = .{ .data = "\x7f\x00", .at = 0 };
    for (0..8) |_| _ = try plain.one();
    try testing.expectEqual(@as(usize, 1), plain.end());
    var stuffed: packet.Bits = .{ .data = "\xff\x00", .at = 0 };
    for (0..8) |_| _ = try stuffed.one();
    try testing.expectEqual(@as(usize, 2), stuffed.end());
}

test "jpx: a precinct cut by the tile's edge is met at the edge, no earlier" {
    var cut: usize = 0;
    for (files) |data| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const cs = try jpx.parseCodestream(a, (try jpx.parseFile(a, data)).codestream, .{});
        var budget: packet.Budget = .{};
        for (0..cs.tiles.len) |t| {
            const tile = try packet.layout(a, cs, t, &budget);
            for (try packet.precinctList(a, cs, t, tile)) |p| {
                if (p.x < tile.x0 or p.y < tile.y0) return error.TestUnexpectedResult;
                if (p.x == tile.x0 or p.y == tile.y0) cut += 1;
            }
        }
    }
    try testing.expect(cut > 0);
}
