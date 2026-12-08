// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The JBIG2 decoder. Streams come from two places: `jbig2enc`, an encoder
//! written elsewhere (`test/fixtures/jbig2/make.py`), and the encoder here,
//! which is written from annex E of T.88 with its own description of the
//! templates, for what `jbig2enc` does not write.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const jbig2 = @import("jbig2.zig");
const arith = @import("jbig2_arith.zig");

// ---- an arithmetic encoder (E.2) ------------------------------------------------------

const Encoder = struct {
    a: Allocator,
    /// The first byte is the one before the output.
    out: std.ArrayList(u8),
    interval: u32 = 0x8000,
    c: u32 = 0,
    count: u32 = 12,

    fn init(a: Allocator) !Encoder {
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, 0);
        return .{ .a = a, .out = out };
    }

    fn encode(self: *Encoder, state: *arith.State, bit: u1) !void {
        const entry = arith.table[state.* >> 1];
        var mps: u1 = @truncate(state.*);
        const qe: u32 = entry.qe;
        self.interval -= qe;
        if (bit == mps) {
            if (self.interval & 0x8000 != 0) {
                self.c += qe;
                return;
            }
            if (self.interval < qe) self.interval = qe else self.c += qe;
            state.* = (entry.nmps << 1) | mps;
        } else {
            if (self.interval < qe) self.c += qe else self.interval = qe;
            mps ^= entry.swap;
            state.* = (entry.nlps << 1) | mps;
        }
        while (true) {
            self.interval <<= 1;
            self.c <<= 1;
            self.count -= 1;
            if (self.count == 0) try self.byteOut();
            if (self.interval & 0x8000 != 0) break;
        }
    }

    fn byteOut(self: *Encoder) !void {
        const last = &self.out.items[self.out.items.len - 1];
        if (last.* != 0xFF and self.c >= 0x800_0000) {
            // The carry.
            last.* += 1;
            if (last.* == 0xFF) self.c &= 0x7FF_FFFF;
        }
        const stuffed = self.out.items[self.out.items.len - 1] == 0xFF;
        const shift: u5 = if (stuffed) 20 else 19;
        try self.out.append(self.a, @truncate(self.c >> shift));
        self.c &= (@as(u32, 1) << shift) - 1;
        self.count = if (stuffed) 7 else 8;
    }

    /// FLUSH, and the marker that ends the data.
    fn finish(self: *Encoder) ![]const u8 {
        const top = self.c + self.interval;
        self.c |= 0xFFFF;
        if (self.c >= top) self.c -= 0x8000;
        for (0..2) |_| {
            self.c <<= @intCast(self.count);
            try self.byteOut();
        }
        if (self.out.items[self.out.items.len - 1] != 0xFF) try self.out.append(self.a, 0xFF);
        try self.out.append(self.a, 0xAC);
        return self.out.items[1..];
    }
};

test "the encoder of these tests writes the test sequence of H.2" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decisions = [_]u8{
        0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xC0, 0x03, 0x52, 0x87, 0x2A, 0xAA, 0xAA, 0xAA, 0xAA,
        0x82, 0xC0, 0x20, 0x00, 0xFC, 0xD7, 0x9E, 0xF6, 0xBF, 0x7F, 0xED, 0x90, 0x4F, 0x46, 0xA3, 0xBF,
    };
    var encoder = try Encoder.init(arena.allocator());
    var state: arith.State = 0;
    for (0..decisions.len * 8) |i| try encoder.encode(&state, @truncate(decisions[i / 8] >> @intCast(7 - i % 8)));
    try testing.expectEqualSlices(u8, &.{
        0x84, 0xC7, 0x3B, 0xFC, 0xE1, 0xA1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0D, 0xBB,
        0x86, 0xF4, 0x31, 0x7F, 0xFF, 0x88, 0xFF, 0x37, 0x47, 0x1A, 0xDB, 0x6A, 0xDF, 0xFF, 0xAC,
    }, try encoder.finish());
}

// ---- a generic region encoder -------------------------------------------------------

const Spot = union(enum) { fixed: [2]i8, adaptive: usize };

fn row(comptime y: i8, comptime first: i8, comptime last: i8) [last - first + 1]Spot {
    var out: [last - first + 1]Spot = undefined;
    for (&out, 0..) |*spot, i| spot.* = .{ .fixed = .{ first + @as(i8, @intCast(i)), y } };
    return out;
}

/// Figures 3(a) and 4 to 6, pixel by pixel in reading order.
const layouts = [4][]const Spot{
    &([_]Spot{.{ .adaptive = 3 }} ++ row(-2, -1, 1) ++ [_]Spot{ .{ .adaptive = 2 }, .{ .adaptive = 1 } } ++ row(-1, -2, 2) ++ [_]Spot{.{ .adaptive = 0 }} ++ row(0, -4, -1)),
    &(row(-2, -1, 2) ++ row(-1, -2, 2) ++ [_]Spot{.{ .adaptive = 0 }} ++ row(0, -3, -1)),
    &(row(-2, -1, 1) ++ row(-1, -2, 1) ++ [_]Spot{.{ .adaptive = 0 }} ++ row(0, -2, -1)),
    &(row(-1, -3, 1) ++ [_]Spot{.{ .adaptive = 0 }} ++ row(0, -4, -1)),
};

/// Figures 8 to 11, as printed.
const typical_contexts = [4][]const u8{
    "10011" ++ "0110010" ++ "0101",
    "0011" ++ "110010" ++ "101",
    "001" ++ "11001" ++ "01",
    "011001" ++ "0101",
};

/// Table 5.
const nominal = [4][]const [2]i8{
    &.{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
    &.{.{ 3, -1 }},
    &.{.{ 2, -1 }},
    &.{.{ 2, -1 }},
};

const Picture = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    fn init(a: Allocator, width: u32, height: u32, comptime f: fn (usize, usize) bool) !Picture {
        const pixels = try a.alloc(u8, @as(usize, width) * height);
        for (0..height) |y| for (0..width) |x| {
            pixels[y * width + x] = @intFromBool(f(x, y));
        };
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    fn get(self: Picture, x: i64, y: i64) u1 {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return 0;
        return @intCast(self.pixels[@intCast(y * self.width + x)]);
    }

    /// The rows as `jbig2.decode` gives them.
    fn packed_(self: Picture, a: Allocator) ![]u8 {
        const stride = (self.width + 7) / 8;
        const out = try a.alloc(u8, @as(usize, stride) * self.height);
        @memset(out, 0);
        for (0..self.height) |y| for (0..self.width) |x| {
            out[y * stride + x / 8] |= self.pixels[y * self.width + x] << @intCast(7 - x % 8);
        };
        return out;
    }
};

/// Some of everything, with rows that repeat.
fn mixed(x: usize, y: usize) bool {
    const band = y / 3;
    return (x * x + 3 * band * band) / 7 % 3 == 0 or (x % 11 < 2 and band % 4 < 2);
}
/// What `make.py` draws.
fn fixture(x: usize, y: usize) bool {
    return ((x * x + 3 * y * y) / 97) % 3 == 0 or (x % 31 < 3 and y % 17 < 9) or (y >= 40 and y < 48);
}
fn black(_: usize, _: usize) bool {
    return true;
}
fn checks(x: usize, y: usize) bool {
    return (x / 2 + y / 2) % 2 == 0;
}

fn codeGeneric(a: Allocator, picture: Picture, template: u2, typical: bool, at: []const [2]i8) ![]const u8 {
    var encoder = try Encoder.init(a);
    const states = try a.alloc(arith.State, 1 << 16);
    @memset(states, 0);
    var was_typical: u1 = 0;
    for (0..picture.height) |y| {
        if (typical) {
            var same = true;
            for (0..picture.width) |x| {
                if (picture.get(@intCast(x), @intCast(y)) != picture.get(@intCast(x), @as(i64, @intCast(y)) - 1)) same = false;
            }
            const context = try std.fmt.parseInt(u16, typical_contexts[template], 2);
            try encoder.encode(&states[context], @intFromBool(same) ^ was_typical);
            was_typical = @intFromBool(same);
            if (same) continue;
        }
        for (0..picture.width) |x| {
            var context: u16 = 0;
            for (layouts[template]) |spot| {
                const offset = switch (spot) {
                    .fixed => |o| o,
                    .adaptive => |i| at[i],
                };
                context = (context << 1) | picture.get(@as(i64, @intCast(x)) + offset[0], @as(i64, @intCast(y)) + offset[1]);
            }
            try encoder.encode(&states[context], picture.get(@intCast(x), @intCast(y)));
        }
    }
    return encoder.finish();
}

// ---- segments ------------------------------------------------------------------------

fn int(a: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .big);
    try out.appendSlice(a, &bytes);
}

/// A segment with a header of the short form; `refs` at most 4.
fn segment(a: Allocator, number: u32, kind: u8, page: u8, refs: []const u8, data: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try int(a, &out, u32, number);
    try out.append(a, kind);
    try out.append(a, @intCast(refs.len << 5));
    try out.appendSlice(a, refs);
    try out.append(a, page);
    try int(a, &out, u32, @intCast(data.len));
    try out.appendSlice(a, data);
    return out.items;
}

fn pageData(a: Allocator, width: u32, height: u32, flags: u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ width, height, 0, 0 }) |v| try int(a, &out, u32, v);
    try out.append(a, flags);
    try int(a, &out, u16, 0);
    return out.items;
}

fn pageInfo(a: Allocator, width: u32, height: u32, flags: u8) ![]const u8 {
    return segment(a, 0, 48, 1, "", try pageData(a, width, height, flags));
}

const Place = struct { x: u32 = 0, y: u32 = 0, operator: u8 = 0 };

fn genericData(a: Allocator, width: u32, height: u32, place: Place, flags: u8, at: []const [2]i8, coded: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ width, height, place.x, place.y }) |v| try int(a, &out, u32, v);
    try out.append(a, place.operator);
    try out.append(a, flags);
    for (at) |pixel| try out.appendSlice(a, &.{ @bitCast(pixel[0]), @bitCast(pixel[1]) });
    try out.appendSlice(a, coded);
    return out.items;
}

/// An immediate generic region segment that codes `picture` by template 0.
fn region(a: Allocator, number: u32, picture: Picture, place: Place) ![]const u8 {
    const coded = try codeGeneric(a, picture, 0, false, nominal[0]);
    return segment(a, number, 38, 1, "", try genericData(a, picture.width, picture.height, place, 0, nominal[0], coded));
}

fn stream(a: Allocator, parts: []const []const u8) ![]const u8 {
    return std.mem.concat(a, u8, parts);
}

fn expectImage(a: Allocator, data: []const u8, expected: Picture) !void {
    const got = try jbig2.decode(a, "", data, expected.width, expected.height, .{});
    try testing.expectEqualSlices(u8, try expected.packed_(a), got);
}

// ---- tests --------------------------------------------------------------------------

test "streams from jbig2enc decode to the bitmap they were made from" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 157, 93, fixture);
    try expectImage(a, @embedFile("jbig2/generic.jb2"), picture);
    try expectImage(a, @embedFile("jbig2/generic_tpgd.jb2"), picture);
}

test "every template, with typical prediction or not, wherever its adaptive pixels are" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // As far out as they go, near, and on top of a fixed pixel.
    const moved = [_][2]i8{ .{ 127, -128 }, .{ -128, 0 }, .{ -1, 0 }, .{ 0, -1 } };
    const others = [_][2]i8{ .{ -9, 0 }, .{ 5, -3 }, .{ -128, -128 }, .{ 127, -1 } };
    for ([_][2]u32{ .{ 1, 1 }, .{ 1, 19 }, .{ 23, 1 }, .{ 141, 37 } }) |size| {
        const picture = try Picture.init(a, size[0], size[1], mixed);
        for (0..4) |t| {
            const template: u2 = @intCast(t);
            for ([_]bool{ false, true }) |typical| {
                // Only one coordinate of the first adaptive pixel off its place.
                var only_x: [4][2]i8 = undefined;
                var only_y: [4][2]i8 = undefined;
                const used = nominal[template].len;
                @memcpy(only_x[0..used], nominal[template]);
                @memcpy(only_y[0..used], nominal[template]);
                only_x[0][0] += 1;
                only_y[0][1] -= 1;
                for ([_][]const [2]i8{ nominal[template], moved[0..nominal[template].len], others[0..nominal[template].len], only_x[0..used], only_y[0..used] }) |at| {
                    const coded = try codeGeneric(a, picture, template, typical, at);
                    const flags = @as(u8, template) << 1 | @as(u8, @intFromBool(typical)) << 3;
                    const bytes = try stream(a, &.{
                        try pageInfo(a, size[0], size[1], 0),
                        try segment(a, 1, 39, 1, "", try genericData(a, size[0], size[1], .{}, flags, at, coded)),
                    });
                    try expectImage(a, bytes, picture);
                }
            }
        }
    }
}

test "regions are combined with the page, by each operator, and cut at its edges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const under = try Picture.init(a, 8, 8, checks);
    const over = try Picture.init(a, 8, 8, mixed);
    for (0..5) |operator| {
        for ([_]u8{ 0, 4 }) |page_flags| {
            const bytes = try stream(a, &.{
                try pageInfo(a, 20, 14, page_flags),
                try region(a, 1, under, .{ .x = 2, .y = 3, .operator = 4 }),
                try region(a, 2, over, .{ .x = 6, .y = 5, .operator = @intCast(operator) }),
                // Partly outside, and wholly.
                try region(a, 3, over, .{ .x = 15, .y = 10 }),
                try region(a, 4, over, .{ .x = 20, .y = 0 }),
                try region(a, 5, over, .{ .x = 0, .y = 0xFFFF_FFFF }),
            });
            const expected = try a.alloc(u8, 20 * 14);
            for (0..14) |y| for (0..20) |x| {
                var pixel: u8 = page_flags >> 2;
                const sx: i64 = @intCast(x);
                const sy: i64 = @intCast(y);
                if (x >= 2 and x < 10 and y >= 3 and y < 11) pixel = under.get(sx - 2, sy - 3);
                if (x >= 6 and x < 14 and y >= 5 and y < 13) {
                    const new: u8 = over.get(sx - 6, sy - 5);
                    pixel = switch (operator) {
                        0 => pixel | new,
                        1 => pixel & new,
                        2 => pixel ^ new,
                        3 => 1 - (pixel ^ new),
                        else => new,
                    };
                }
                if (x >= 15 and y >= 10) pixel |= over.get(sx - 15, sy - 10);
                expected[y * 20 + x] = pixel;
            };
            try expectImage(a, bytes, .{ .width = 20, .height = 14, .pixels = expected });
        }
    }
}

test "the page is cut or filled out to the image's size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const small = try Picture.init(a, 10, 6, checks);
    for ([_]u8{ 0, 4 }) |flags| {
        const bytes = try stream(a, &.{ try pageInfo(a, 10, 6, flags), try region(a, 1, small, .{ .operator = 4 }) });
        for ([_][2]u32{ .{ 17, 9 }, .{ 3, 2 }, .{ 10, 6 } }) |size| {
            const expected = try a.alloc(u8, @as(usize, size[0]) * size[1]);
            for (0..size[1]) |y| for (0..size[0]) |x| {
                expected[y * size[0] + x] = if (x < 10 and y < 6) small.get(@intCast(x), @intCast(y)) else flags >> 2;
            };
            try expectImage(a, bytes, .{ .width = size[0], .height = size[1], .pixels = expected });
        }
    }
    // A page of unknown height is as tall as the image.
    const all = try Picture.init(a, 4, 5, black);
    try expectImage(a, try stream(a, &.{ try pageInfo(a, 4, 0xFFFF_FFFF, 4), try segment(a, 1, 50, 1, "", "\x00\x00\x00\x04") }), all);
    // What is drawn near its foot is there.
    const foot = try Picture.init(a, 4, 5, black);
    const strip = try Picture.init(a, 4, 1, black);
    for (foot.pixels[0..16]) |*pixel| pixel.* = 0;
    try expectImage(a, try stream(a, &.{ try pageInfo(a, 4, 0xFFFF_FFFF, 0), try region(a, 1, strip, .{ .y = 4 }) }), foot);
    // Nothing is read after the end of the page or of the file.
    for ([_]u8{ 49, 51 }) |end| {
        try expectImage(a, try stream(a, &.{ try pageInfo(a, 4, 5, 4), try segment(a, 1, end, if (end == 49) 1 else 0, "", ""), "nonsense" }), all);
    }
}

/// The data of a region whose length is not given: with its end, and `rows`.
fn unsized(a: Allocator, number: u32, kind: u8, data: []const u8, rows: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try int(a, &out, u32, number);
    try out.appendSlice(a, &.{ kind, 0, 1 });
    try int(a, &out, u32, 0xFFFF_FFFF);
    try out.appendSlice(a, data);
    try int(a, &out, u32, rows);
    return out.items;
}

test "a region of unknown length ends with its marker and number of rows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 30, 8, mixed);
    const coded = try codeGeneric(a, picture, 0, false, nominal[0]);
    // The region says 20 rows, and has 8.
    const data = try genericData(a, 30, 20, .{}, 0, nominal[0], coded);
    const marked = try Picture.init(a, 30, 12, mixed);
    for (marked.pixels[30 * 8 ..]) |*pixel| pixel.* = 0;
    const bytes = try stream(a, &.{ try pageInfo(a, 30, 12, 0), try unsized(a, 1, 38, data, 8), try segment(a, 2, 49, 1, "", "") });
    try expectImage(a, bytes, marked);
    // No rows at all.
    const none = try Picture.init(a, 30, 12, black);
    try expectImage(a, try stream(a, &.{ try pageInfo(a, 30, 12, 4), try unsized(a, 1, 38, data, 0) }), none);

    // The marker's bytes in the header end nothing.
    const away = try genericData(a, 30, 20, .{ .x = 0xFFAC }, 0, nominal[0], coded);
    const empty = try Picture.init(a, 30, 12, black);
    try expectImage(a, try stream(a, &.{ try pageInfo(a, 30, 12, 4), try unsized(a, 1, 38, away, 8) }), empty);

    const page = try pageInfo(a, 30, 12, 0);
    // Less than a header.
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, (try unsized(a, 1, 38, data[0..6], 8)) }), 30, 12, .{}));
    // More rows than the region has, only for type 38, and never without a
    // marker or with the marker inside the header.
    for ([_][]const u8{
        try unsized(a, 1, 38, data, 21),
        try unsized(a, 1, 39, data, 8),
        try unsized(a, 1, 38, data[0 .. data.len - 2], 8),
        try unsized(a, 1, 38, data[0..17], 8),
        try unsized(a, 1, 38, try stream(a, &.{ data[0..18], "\xff\xac" }), 8),
        try unsized(a, 1, 38, try stream(a, &.{ data[0..23], "\xff\xac" }), 8),
        (try unsized(a, 1, 38, try stream(a, &.{ data[0..26], "\xff\xac" }), 0))[0 .. 11 + 26 + 3],
    }) |bad| {
        try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, bad }), 30, 12, .{}));
    }
}

test "globals come first, belong to no page, and can be referred to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const comment = "\x20\x00\x00\x00hello\x00\x00";
    const globals = try segment(a, 0, 62, 0, "", comment);
    const picture = try Picture.init(a, 9, 9, checks);
    // An extension that refers to the global one, and one with the long form
    // of the count, which any number of extensions may have.
    var long: std.ArrayList(u8) = .empty;
    try int(a, &long, u32, 3);
    try long.appendSlice(a, &.{ 62, 0xE0, 0, 0, 9 });
    // Nine bits of retention and one for itself, in two bytes.
    try long.appendSlice(a, &.{ 0, 0 });
    try long.appendSlice(a, &.{ 0, 1, 2, 0, 1, 2, 0, 1, 2 });
    try long.append(a, 1);
    try int(a, &long, u32, comment.len);
    try long.appendSlice(a, comment);
    const bytes = try stream(a, &.{
        try segment(a, 1, 48, 1, "", try pageData(a, 9, 9, 0)),
        try segment(a, 2, 62, 1, &.{ 0, 1 }, comment),
        long.items,
        try region(a, 4, picture, .{}),
    });
    const got = try jbig2.decode(a, globals, bytes, 9, 9, .{});
    try testing.expectEqualSlices(u8, try picture.packed_(a), got);
    // Without the globals, the reference is to nothing.
    try testing.expectError(error.BadData, jbig2.decode(a, "", bytes, 9, 9, .{}));
    // A global segment of a page, and a segment of another page.
    try testing.expectError(error.BadData, jbig2.decode(a, try segment(a, 0, 62, 1, "", comment), bytes, 9, 9, .{}));
    const other = try stream(a, &.{ try pageInfo(a, 9, 9, 0), try segment(a, 1, 62, 2, "", comment) });
    try testing.expectError(error.BadData, jbig2.decode(a, "", other, 9, 9, .{}));
    // An end in the globals ends everything.
    const ended = try stream(a, &.{ globals, try segment(a, 100, 51, 0, "", "") });
    try testing.expectError(error.BadData, jbig2.decode(a, ended, bytes, 9, 9, .{}));
}

test "what is damaged is refused, and what is not built is said to be unsupported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try pageInfo(a, 8, 8, 0);
    const picture = try Picture.init(a, 8, 8, checks);
    const coded = try codeGeneric(a, picture, 0, false, nominal[0]);
    const good = try genericData(a, 8, 8, .{}, 0, nominal[0], coded);
    const with = struct {
        fn f(al: Allocator, data: []const u8, index: usize, value: u8) ![]const u8 {
            const out = try al.dupe(u8, data);
            out[index] = value;
            return out;
        }
    }.f;
    const Case = struct { []const []const u8, jbig2.Error };
    for ([_]Case{
        // The segment before the page's, and no page at all.
        .{ &.{}, error.BadData },
        .{ &.{try segment(a, 0, 38, 1, "", good)}, error.BadData },
        .{ &.{ page, try segment(a, 1, 48, 1, "", try pageData(a, 8, 8, 0)) }, error.BadData },
        .{ &.{try segment(a, 0, 48, 0, "", try pageData(a, 8, 8, 0))}, error.BadData },
        .{ &.{try segment(a, 0, 48, 1, "", (try pageData(a, 8, 8, 0))[0..18])}, error.BadData },
        .{ &.{try pageInfo(a, 0, 8, 0)}, error.BadData },
        .{ &.{try pageInfo(a, 8, 0, 0)}, error.BadData },
        .{ &.{try pageInfo(a, 8, 8, 0x80)}, error.Unsupported },
        // Headers.
        .{ &.{ page, "\x00\x00\x00" }, error.BadData },
        .{ &.{ page, "\x00\x00\x00\x01\x26" }, error.BadData },
        .{ &.{ page, "\x00\x00\x00\x01\x3e\xa0\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00" }, error.BadData },
        .{ &.{ page, "\x00\x00\x00\x01\x3e\xe0\x00\x00\x00\x01\x00" }, error.BadData },
        .{ &.{ page, "\x00\x00\x00\x01\x3e\xff\xff\xff\xff\x00\x00" }, error.BadData },
        // A count of five in the short form, otherwise in order.
        .{ &.{ page, "\x00\x00\x00\x01\x3e\xa0\x00\x00\x00\x00\x00\x01\x00\x00\x00\x04\x20\x00\x00\x00" }, error.BadData },
        // A reference to a segment that is there, with a higher number.
        .{ &.{ page, try segment(a, 5, 62, 1, "", "\x20\x00\x00\x00"), try segment(a, 3, 62, 1, &.{5}, "\x20\x00\x00\x00") }, error.BadData },
        // A number twice, and references to itself, to a later segment and to
        // one that is not there.
        .{ &.{ page, try segment(a, 0, 62, 1, "", "\x20\x00\x00\x00") }, error.BadData },
        .{ &.{ page, try segment(a, 1, 62, 1, &.{1}, "\x20\x00\x00\x00") }, error.BadData },
        .{ &.{ page, try segment(a, 1, 62, 1, &.{2}, "\x20\x00\x00\x00") }, error.BadData },
        .{ &.{ page, try segment(a, 5, 62, 1, &.{3}, "\x20\x00\x00\x00") }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, &.{0}, good) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 0, "", good) }, error.BadData },
        .{ &.{ page, (try segment(a, 1, 38, 1, "", good))[0..40] }, error.BadData },
        // Region information and generic flags.
        .{ &.{ page, try segment(a, 1, 38, 1, "", good[0..16]) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 16, 5)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 16, 0x10)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 16, 8)) }, error.Unsupported },
        // MMR is built (decision 0019): arithmetic data is not valid T.6.
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 1)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 16)) }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 0x20)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", good[0..25]) }, error.BadData },
        // An adaptive pixel on the current one, after it, and below.
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 0, &.{ .{ 0, 0 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } }, coded)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 0, &.{ .{ 3, -1 }, .{ 1, 0 }, .{ 2, -2 }, .{ -2, -2 } }, coded)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 6, &.{.{ -1, 1 }}, coded)) }, error.BadData },
        // Halftones are built (decision 0019, step C): these are not what they must be.
        .{ &.{ page, try segment(a, 1, 20, 1, "", good) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 16, 1, "", good) }, error.BadData },
        // Not built: colour, and what is reserved.
        // A code table is built (decision 0019), and "x" is not one.
        .{ &.{ page, try segment(a, 1, 53, 1, "", "x") }, error.BadData },
        .{ &.{ page, try segment(a, 1, 54, 1, "", "x") }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 63, 1, "", "x") }, error.Unsupported },
        // An extension that must be understood, and one cut short.
        .{ &.{ page, try segment(a, 1, 62, 1, "", "\xa0\x00\x00\x00") }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 62, 1, "", "\x20\x00") }, error.BadData },
    }, 0..) |case, i| {
        const result = jbig2.decode(a, "", try stream(a, case[0]), 8, 8, .{});
        testing.expectError(case[1], result) catch |err| {
            std.debug.print("case {d}\n", .{i});
            return err;
        };
    }
    // An image of no size.
    try testing.expectError(error.BadData, jbig2.decode(a, "", page, 0, 8, .{}));
    try testing.expectError(error.BadData, jbig2.decode(a, "", page, 8, 0, .{}));
}

test "a region of no pixels costs nothing, however long its other side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blank = try Picture.init(a, 8, 8, black);
    for ([_][2]u32{ .{ 0, 0xFFFF_FFFF }, .{ 0xFFFF_FFFF, 0 }, .{ 0, 0 } }) |size| {
        // With typical prediction, each row would cost a decision.
        const data = try genericData(a, size[0], size[1], .{}, 8, nominal[0], "");
        try expectImage(a, try stream(a, &.{ try pageInfo(a, 8, 8, 4), try segment(a, 1, 38, 1, "", data) }), blank);
    }
}

test "limits on pixels, work and segments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 8, 8, checks);
    const page = try pageInfo(a, 8, 8, 0);
    const bytes = try stream(a, &.{ page, try region(a, 1, picture, .{}) });
    // The image, the page and a region.
    _ = try jbig2.decode(a, "", bytes, 8, 8, .{ .max_pixels = 64 });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 8, 8, .{ .max_pixels = 63 }));
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try pageInfo(a, 9, 8, 0), 8, 8, .{ .max_pixels = 64 }));
    const wide = try genericData(a, 65, 1, .{}, 0, nominal[0], "");
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 38, 1, "", wide) }), 8, 8, .{ .max_pixels = 64 }));
    // Sizes whose product leaves 32 bits.
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try pageInfo(a, 0xFFFF_FFFF, 0xFFFF_FFFE, 0), 8, 8, .{}));
    const huge = try genericData(a, 0xFFFF_FFFF, 0xFFFF_FFFF, .{}, 0, nominal[0], "");
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 38, 1, "", huge) }), 8, 8, .{}));
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 0xFFFF_FFFF, 0xFFFF_FFFF, .{}));

    // The page, the region with its statistics, and combining.
    const work = 64 + (64 + (1 << 16)) + 64;
    _ = try jbig2.decode(a, "", bytes, 8, 8, .{ .max_work = work });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 8, 8, .{ .max_work = work - 1 }));

    _ = try jbig2.decode(a, "", bytes, 8, 8, .{ .max_segments = 2 });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 8, 8, .{ .max_segments = 1 }));
}

// ---- symbols and text: against the standard and another decoder -----------------------

test "jbig2enc's symbols and text decode as Poppler decodes them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try jbig2.decode(arena.allocator(), @embedFile("jbig2/symbols.jb2"), @embedFile("jbig2/text.jb2"), 611, 237, .{});
    const reference = @embedFile("jbig2/text_poppler.pbm");
    const header = "P4\n611 237\n";
    try testing.expectEqualStrings(header, reference[0..header.len]);
    try testing.expectEqualSlices(u8, reference[header.len..], got);
}

/// Page 3 of the datastream of T.88 annex H, from the bytes printed there: a
/// global dictionary of one symbol; a dictionary that imports it, makes one
/// symbol from it by refinement and one from both, and exports all three; and
/// a text region of four instances, one of them refined.
const annex_h_globals = "\x00\x00\x00\x10\x00\x01\x00\x00\x00\x00\x16" ++
    "\x08\x00\x02\xff\x00\x00\x00\x01\x00\x00\x00\x01\x4f\xe7\x8d\x68\x1b\x14\x2f\x3f\xff\xac";
const annex_h_page = "\x00\x00\x00\x0f\x30\x00\x03\x00\x00\x00\x13" ++
    "\x00\x00\x00\x25\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00" ++
    "\x00\x00\x00\x11\x00\x21\x10\x03\x00\x00\x00\x20" ++
    "\x08\x02\x02\xff\xff\xff\xff\xff\x00\x00\x00\x03\x00\x00\x00\x02" ++
    "\x4f\xe9\xd7\xd5\x90\xc3\xb5\x26\xa7\xfb\x6d\x14\x98\x3f\xff\xac" ++
    "\x00\x00\x00\x12\x07\x20\x11\x03\x00\x00\x00\x25" ++
    "\x00\x00\x00\x25\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00\x8c\x12\x00\x00\x00\x04" ++
    "\xa9\x5c\x8b\xf4\xc3\x7d\x96\x6a\x28\xe5\x76\x8f\xff\xac";

test "page 3 of the datastream in annex H: refinement and aggregation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try jbig2.decode(arena.allocator(), annex_h_globals, annex_h_page, 37, 8, .{});
    // As Poppler decodes it, too.
    const rows = [8][]const u8{
        ".####....####...####....####....####.",
        "#....#.......#..#...#.......#..#....#",
        "#........#####..#...#...#####..#.....",
        "#.......#....#..#...#..#....#..#.....",
        "#....#..#....#..####...#....#..#....#",
        ".####....#####..#.......#####...####.",
        "................#....................",
        "................#....................",
    };
    for (rows, 0..) |expected, y| {
        var line: [37]u8 = undefined;
        for (&line, 0..) |*c, x| c.* = if (got[y * 5 + x / 8] >> @intCast(7 - x % 8) & 1 != 0) '#' else '.';
        try testing.expectEqualStrings(expected, &line);
    }
}

// ---- symbols, text and refinement: with the tests' own encoder ------------------------

const Ints = struct {
    states: [512]arith.State = @splat(0),

    /// The inverse of annex A.2: null is OOB.
    fn put(self: *Ints, e: *Encoder, value: ?i64) !void {
        var previous: u32 = 1;
        const v = value orelse 0;
        try self.bit(e, &previous, @intFromBool(value == null or v < 0));
        var magnitude: u64 = @abs(v);
        const bases = [6]u64{ 0, 4, 20, 84, 340, 4436 };
        const lengths = [6]u6{ 2, 4, 6, 8, 12, 32 };
        var class: usize = 0;
        while (class < 5 and magnitude >= bases[class + 1]) class += 1;
        for (0..class) |_| try self.bit(e, &previous, 1);
        if (class < 5) try self.bit(e, &previous, 0);
        magnitude -= bases[class];
        var i = lengths[class];
        while (i > 0) {
            i -= 1;
            try self.bit(e, &previous, @truncate(magnitude >> i));
        }
    }

    fn bit(self: *Ints, e: *Encoder, previous: *u32, value: u1) !void {
        try e.encode(&self.states[previous.*], value);
        const next = (previous.* << 1) | value;
        previous.* = if (previous.* < 256) next else (next & 511) | 256;
    }
};

fn putId(e: *Encoder, states: []arith.State, length: u5, id: u32) !void {
    var previous: u32 = 1;
    var i = length;
    while (i > 0) {
        i -= 1;
        const bit: u1 = @truncate(id >> i);
        try e.encode(&states[previous], bit);
        previous = (previous << 1) | bit;
    }
}

/// The integer procedures and other contexts of one segment.
const Coders = struct {
    height: Ints = .{},
    width: Ints = .{},
    run: Ints = .{},
    count: Ints = .{},
    dt: Ints = .{},
    fs: Ints = .{},
    ds: Ints = .{},
    it: Ints = .{},
    ri: Ints = .{},
    rdw: Ints = .{},
    rdh: Ints = .{},
    rdx: Ints = .{},
    rdy: Ints = .{},
    ids: [256]arith.State = @splat(0),
    refinement: [1 << 13]arith.State = @splat(0),
};

/// Adds the bits of `picture` in the generic coding of template `template`.
fn putGeneric(e: *Encoder, states: []arith.State, picture: Picture, template: u2) !void {
    for (0..picture.height) |y| for (0..picture.width) |x| {
        var context: u16 = 0;
        for (layouts[template]) |spot| {
            const offset = switch (spot) {
                .fixed => |o| o,
                .adaptive => |i| nominal[template][i],
            };
            context = (context << 1) | picture.get(@as(i64, @intCast(x)) + offset[0], @as(i64, @intCast(y)) + offset[1]);
        }
        try e.encode(&states[context], picture.get(@intCast(x), @intCast(y)));
    };
}

const Refining = struct {
    template: u1 = 0,
    typical: bool = false,
    /// RA1 and RA2.
    at: [2][2]i8 = .{ .{ -1, -1 }, .{ -1, -1 } },
};

/// Codes `picture` as a refinement of `reference`, whose pixel `x - dx`,
/// `y - dy` goes with `picture`'s `x`, `y` (figures 12 to 16).
fn putRefinement(e: *Encoder, states: []arith.State, params: Refining, picture: Picture, reference: Picture, dx: i64, dy: i64) !void {
    const own: []const [2]i8 = if (params.template == 0)
        &.{ params.at[0], .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 } }
    else
        &.{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 } };
    const theirs: []const [2]i8 = if (params.template == 0)
        &.{ params.at[1], .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 0, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } }
    else
        &.{ .{ 0, -1 }, .{ -1, 0 }, .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } };
    // Figures 14 and 15.
    const typical_context = try std.fmt.parseInt(u13, if (params.template == 0) "0000" ++ "000010000" else "0000" ++ "001000", 2);
    const Around = struct {
        /// The one colour of the 3 by 3 pixels, or null.
        fn colour(r: Picture, x: i64, y: i64) ?u1 {
            var set: u32 = 0;
            for ([_]i64{ -1, 0, 1 }) |j| for ([_]i64{ -1, 0, 1 }) |i| {
                set += r.get(x + i, y + j);
            };
            return if (set == 0) 0 else if (set == 9) 1 else null;
        }
    };
    var was_typical: u1 = 0;
    for (0..picture.height) |row_| {
        const y: i64 = @intCast(row_);
        var typical = params.typical;
        if (params.typical) {
            // A row is typical if every predictable pixel has its colour.
            for (0..picture.width) |column| {
                const x: i64 = @intCast(column);
                if (Around.colour(reference, x - dx, y - dy)) |value| {
                    if (picture.get(x, y) != value) typical = false;
                }
            }
            try e.encode(&states[typical_context], @intFromBool(typical) ^ was_typical);
            was_typical = @intFromBool(typical);
        }
        for (0..picture.width) |column| {
            const x: i64 = @intCast(column);
            if (typical and Around.colour(reference, x - dx, y - dy) != null) continue;
            var context: u13 = 0;
            for (own) |o| context = (context << 1) | picture.get(x + o[0], y + o[1]);
            for (theirs) |o| context = (context << 1) | reference.get(x - dx + o[0], y - dy + o[1]);
            try e.encode(&states[context], picture.get(x, y));
        }
    }
}

fn shape(a: Allocator, width: u32, height: u32, seed: u32) !Picture {
    const pixels = try a.alloc(u8, @as(usize, width) * height);
    var random = std.Random.DefaultPrng.init(seed);
    for (pixels, 0..) |*p, i| {
        // Blocks, so that there are areas of one colour.
        const x = i % @max(width, 1);
        const y = i / @max(width, 1);
        p.* = @intFromBool((x / 4 + y / 3 + seed) % 3 == 0 or random.random().uintLessThan(u8, 9) == 0);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn atBytes(a: Allocator, out: *std.ArrayList(u8), pixels: []const [2]i8) !void {
    for (pixels) |p| try out.appendSlice(a, &.{ @bitCast(p[0]), @bitCast(p[1]) });
}

/// The header of a symbol dictionary's data.
fn dictionaryHeader(a: Allocator, flags: u16, refine: Refining, exported: u32, new: u32) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    try int(a, &out, u16, flags);
    try atBytes(a, &out, nominal[@as(u2, @truncate(flags >> 10))]);
    if (flags & 2 != 0 and refine.template == 0) try atBytes(a, &out, &refine.at);
    try int(a, &out, u32, exported);
    try int(a, &out, u32, new);
    return out;
}

const Class = struct { height: u32, symbols: []const Picture };

/// A dictionary of symbols coded directly: its classes of heights, in order,
/// and its export runs. `states` carry the generic statistics.
fn directDictionary(a: Allocator, flags: u16, classes: []const Class, runs: []const u32, exported: u32, states: []arith.State) ![]const u8 {
    var new: u32 = 0;
    for (classes) |class| new += @intCast(class.symbols.len);
    var out = try dictionaryHeader(a, flags, .{}, exported, new);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    var height: i64 = 0;
    for (classes) |class| {
        try coders.height.put(&e, class.height - height);
        height = class.height;
        var width: i64 = 0;
        for (class.symbols) |symbol| {
            try coders.width.put(&e, symbol.width - width);
            width = symbol.width;
            try putGeneric(&e, states, symbol, @truncate(flags >> 10));
        }
        try coders.width.put(&e, null);
    }
    for (runs) |length| try coders.run.put(&e, length);
    try out.appendSlice(a, try e.finish());
    return out.items;
}

const Instance = struct {
    id: u32,
    /// For the first of a strip, its leading edge from the last strip's
    /// first; for the others, the gap after the one before (without the
    /// region's offset).
    s: i64,
    /// Its row within the strip.
    t: u32 = 0,
    /// If set, what the instance shows instead of the symbol, with the
    /// reference's offset from half of the change in size.
    refined: ?struct { picture: Picture, x: i64 = 0, y: i64 = 0 } = null,
};

/// A strip: how many strips further than the last, and its instances.
const Strip = struct { step: i64, instances: []const Instance };

const TextOptions = struct {
    width: u32,
    height: u32,
    log_strips: u2 = 0,
    /// 0 bottom left, 1 top left, 2 bottom right, 3 top right.
    corner: u2 = 1,
    transposed: bool = false,
    operator: u2 = 0,
    background: u1 = 0,
    offset: i5 = 0,
    refine: bool = false,
    refinement: Refining = .{},
    /// The first strip's start, in strips, negated as coded.
    start: i64 = 0,
};

/// Codes instances into `e`, and draws what they should look like into
/// `expected`: the rules of 6.4.5, said as where each box lies.
fn putText(e: *Encoder, coders: *Coders, o: TextOptions, symbols: []const Picture, id_length: u5, strips: []const Strip, expected: ?Picture) !void {
    var sink: ArithmeticSink = .{ .e = e, .coders = coders, .id_length = id_length };
    try putTextWith(&sink, o, symbols, strips, expected);
}

/// What `putText` needs of the coding: the arithmetic one, or the Huffman one.
const ArithmeticSink = struct {
    e: *Encoder,
    coders: *Coders,
    id_length: u5,

    fn stripDelta(self: *ArithmeticSink, v: i64) !void {
        try self.coders.dt.put(self.e, v);
    }
    fn first(self: *ArithmeticSink, v: i64) !void {
        try self.coders.fs.put(self.e, v);
    }
    fn delta(self: *ArithmeticSink, v: ?i64) !void {
        try self.coders.ds.put(self.e, v);
    }
    fn within(self: *ArithmeticSink, v: u32) !void {
        try self.coders.it.put(self.e, v);
    }
    fn id(self: *ArithmeticSink, v: u32) !void {
        try putId(self.e, &self.coders.ids, self.id_length, v);
    }
    fn refined(self: *ArithmeticSink, yes: bool) !void {
        try self.coders.ri.put(self.e, @intFromBool(yes));
    }
    fn wider(self: *ArithmeticSink, v: i64) !void {
        try self.coders.rdw.put(self.e, v);
    }
    fn taller(self: *ArithmeticSink, v: i64) !void {
        try self.coders.rdh.put(self.e, v);
    }
    fn dx(self: *ArithmeticSink, v: i64) !void {
        try self.coders.rdx.put(self.e, v);
    }
    fn dy(self: *ArithmeticSink, v: i64) !void {
        try self.coders.rdy.put(self.e, v);
    }
    fn refinement(self: *ArithmeticSink, params: Refining, picture: Picture, reference: Picture, x: i64, y: i64) !void {
        try putRefinement(self.e, &self.coders.refinement, params, picture, reference, x, y);
    }
};

fn putTextWith(sink: anytype, o: TextOptions, symbols: []const Picture, strips: []const Strip, expected: ?Picture) !void {
    const size = @as(i64, 1) << o.log_strips;
    try sink.stripDelta(o.start);
    var strip: i64 = -o.start * size;
    var first: i64 = 0;
    for (strips) |one| {
        try sink.stripDelta(one.step);
        strip += one.step * size;
        // The far edge along the strip of the instance before.
        var edge: i64 = undefined;
        for (one.instances, 0..) |instance, i| {
            var leading: i64 = undefined;
            if (i == 0) {
                try sink.first(instance.s);
                first += instance.s;
                leading = first;
            } else {
                try sink.delta(instance.s);
                leading = edge + instance.s + o.offset;
            }
            if (size > 1) try sink.within(instance.t);
            try sink.id(instance.id);
            var picture = symbols[instance.id];
            if (o.refine) {
                try sink.refined(instance.refined != null);
                if (instance.refined) |r| {
                    const wider = @as(i64, r.picture.width) - picture.width;
                    const taller = @as(i64, r.picture.height) - picture.height;
                    try sink.wider(wider);
                    try sink.taller(taller);
                    try sink.dx(r.x);
                    try sink.dy(r.y);
                    try sink.refinement(o.refinement, r.picture, picture, @divFloor(wider, 2) + r.x, @divFloor(taller, 2) + r.y);
                    picture = r.picture;
                }
            }
            const along: i64 = if (o.transposed) picture.height else picture.width;
            const across: i64 = if (o.transposed) picture.width else picture.height;
            edge = leading + along - 1;
            // The corner's place across the strip is the box's near or far
            // side.
            const corner_is_far = if (o.transposed) o.corner >= 2 else o.corner == 0 or o.corner == 2;
            const side = strip + instance.t - if (corner_is_far) across - 1 else 0;
            const left = if (o.transposed) side else leading;
            const top = if (o.transposed) leading else side;
            if (expected) |into| for (0..picture.height) |y| for (0..picture.width) |x| {
                const px = left + @as(i64, @intCast(x));
                const py = top + @as(i64, @intCast(y));
                if (px < 0 or py < 0 or px >= into.width or py >= into.height) continue;
                const at: usize = @intCast(py * into.width + px);
                const over = picture.get(@intCast(x), @intCast(y));
                into.pixels[at] = switch (o.operator) {
                    0 => into.pixels[at] | over,
                    1 => into.pixels[at] & over,
                    2 => into.pixels[at] ^ over,
                    3 => 1 ^ into.pixels[at] ^ over,
                };
            };
        }
        try sink.delta(null);
    }
}

fn instanceCount(strips: []const Strip) u32 {
    var out: u32 = 0;
    for (strips) |strip| out += @intCast(strip.instances.len);
    return out;
}

fn idLength(count: usize) u5 {
    var out: u5 = 0;
    while (@as(usize, 1) << out < count) out += 1;
    return out;
}

const Built = struct { data: []const u8, expected: Picture };

/// The data of a text region segment at the page's corner, and its bitmap.
fn textData(a: Allocator, o: TextOptions, symbols: []const Picture, strips: []const Strip) !Built {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ o.width, o.height, 0, 0 }) |v| try int(a, &out, u32, v);
    try out.append(a, 4);
    var flags: u16 = @intFromBool(o.refine);
    flags <<= 1;
    flags |= @as(u16, o.log_strips) << 2 | @as(u16, o.corner) << 4 | @as(u16, @intFromBool(o.transposed)) << 6 |
        @as(u16, o.operator) << 7 | @as(u16, o.background) << 9 | @as(u16, @as(u5, @bitCast(o.offset))) << 10;
    if (o.refine) flags |= @as(u16, o.refinement.template) << 15;
    try int(a, &out, u16, flags);
    if (o.refine and o.refinement.template == 0) try atBytes(a, &out, &o.refinement.at);
    try int(a, &out, u32, instanceCount(strips));
    const expected: Picture = .{ .width = o.width, .height = o.height, .pixels = try a.alloc(u8, @as(usize, o.width) * o.height) };
    @memset(expected.pixels, o.background);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    try putText(&e, &coders, o, symbols, idLength(symbols.len), strips, expected);
    try out.appendSlice(a, try e.finish());
    return .{ .data = out.items, .expected = expected };
}

fn fourSymbols(a: Allocator) ![]const Picture {
    return a.dupe(Picture, &.{ try shape(a, 5, 9, 1), try shape(a, 11, 4, 2), try shape(a, 1, 1, 3), try shape(a, 8, 8, 4) });
}

/// A dictionary of `fourSymbols`, as segment 1, in classes of heights that go
/// down as well as up, with an empty one.
fn fourDictionary(a: Allocator) ![]const u8 {
    const s = try fourSymbols(a);
    var states: [1 << 16]arith.State = @splat(0);
    return segment(a, 1, 0, 1, "", try directDictionary(a, 0, &.{
        .{ .height = 9, .symbols = s[0..1] }, .{ .height = 4, .symbols = s[1..2] }, .{ .height = 12, .symbols = &.{} },
        .{ .height = 1, .symbols = s[2..3] }, .{ .height = 8, .symbols = s[3..4] },
    }, &.{ 0, 4 }, 4, &states));
}

test "text regions: strips, corners, turning, operators and offsets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const symbols = try fourSymbols(arena.allocator());
    var round: u32 = 0;
    for (0..4) |corner| for ([_]bool{ false, true }) |transposed| for (0..4) |log_strips| {
        var inner = std.heap.ArenaAllocator.init(testing.allocator);
        defer inner.deinit();
        const a = inner.allocator();
        round += 1;
        const last: u32 = (@as(u32, 1) << @intCast(log_strips)) - 1;
        const built = try textData(a, .{
            .width = 47,
            .height = 39,
            .log_strips = @intCast(log_strips),
            .corner = @intCast(corner),
            .transposed = transposed,
            .operator = @intCast(round / 3 % 4),
            .background = @truncate(round),
            .offset = ([_]i5{ 0, 3, -16, 15 })[round % 4],
            .start = ([_]i64{ 0, 1, -1 })[round % 3],
        }, symbols, &.{
            .{ .step = 1, .instances = &.{ .{ .id = 0, .s = 2, .t = 0 }, .{ .id = 1, .s = 1, .t = last }, .{ .id = 2, .s = -3 }, .{ .id = 3, .s = 2 } } },
            // Back again, partly off every side, and wholly off.
            .{ .step = if (log_strips < 2) 17 else 4, .instances = &.{ .{ .id = 3, .s = -7 }, .{ .id = 3, .s = 25 }, .{ .id = 1, .s = 900 }, .{ .id = 0, .s = -950 } } },
            .{ .step = -3, .instances = &.{.{ .id = 1, .s = 30, .t = last }} },
        });
        const bytes = try stream(a, &.{
            try pageInfo(a, 47, 39, 0),
            try fourDictionary(a),
            try segment(a, 2, 6, 1, &.{1}, built.data),
        });
        expectImage(a, bytes, built.expected) catch |err| {
            std.debug.print("corner {d} transposed {} strips {d}\n", .{ corner, transposed, log_strips });
            return err;
        };
    };
}

/// A text region of one instance of each symbol in a row, in a page that holds
/// them, as segment `number`.
fn showAll(a: Allocator, number: u32, refers: []const u8, symbols: []const Picture) !Built {
    var instances: std.ArrayList(Instance) = .empty;
    var width: u32 = 2;
    var height: u32 = 1;
    for (symbols, 0..) |symbol, i| {
        try instances.append(a, .{ .id = @intCast(i), .s = 2 });
        width += symbol.width + 1;
        height = @max(height, symbol.height);
    }
    const built = try textData(a, .{ .width = width, .height = height }, symbols, &.{.{ .step = 0, .instances = instances.items }});
    return .{ .data = try segment(a, number, 6, 1, refers, built.data), .expected = built.expected };
}

test "dictionaries import symbols, export some, and may pass on their statistics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = [_]Picture{ try shape(a, 6, 7, 10), try shape(a, 9, 7, 11), try shape(a, 0, 7, 12), try shape(a, 3, 7, 13) };
    const more = [_]Picture{ try shape(a, 7, 7, 14), try shape(a, 7, 7, 15) };
    for ([_]u2{ 0, 1, 2, 3 }) |template| {
        const flags = @as(u16, template) << 10;
        var states: [1 << 16]arith.State = @splat(0);
        // The first keeps its statistics (bit 9), the second starts from them
        // (bit 8), as the encoder does here.
        const one = try directDictionary(a, flags | 0x200, &.{.{ .height = 7, .symbols = &first }}, &.{ 0, 4 }, 4, &states);
        // Of 4 imported and 2 new: the second and fourth imported, and the
        // last new one.
        const two = try directDictionary(a, flags | 0x100, &.{.{ .height = 7, .symbols = &more }}, &.{ 1, 1, 1, 1, 1, 1 }, 3, &states);
        const shown = try showAll(a, 3, &.{2}, &.{ first[1], first[3], more[1] });
        const bytes = try stream(a, &.{
            try pageInfo(a, shown.expected.width, shown.expected.height, 0),
            try segment(a, 1, 0, 1, "", one),
            try segment(a, 2, 0, 1, &.{1}, two),
            shown.data,
        });
        try expectImage(a, bytes, shown.expected);
    }
}

test "symbols made by refining one, and by gathering several" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try fourSymbols(a);
    for ([_]Refining{ .{}, .{ .template = 1 }, .{ .at = .{ .{ -5, -2 }, .{ 7, 4 } } } }) |refining| {
        const alone = try shape(a, 13, 10, 21);
        var all: std.ArrayList(Picture) = .empty;
        try all.appendSlice(a, base);
        try all.append(a, alone);
        // Two together, the second refined from the one just made, in a box
        // of 30 by 10.
        const gathered: Picture = .{ .width = 30, .height = 10, .pixels = try a.alloc(u8, 300) };
        @memset(gathered.pixels, 0);
        const changed = try shape(a, 12, 10, 22);
        // Of 4 imported and 2 new: ids of 3 bits.
        var e = try Encoder.init(a);
        var coders: Coders = .{};
        try coders.height.put(&e, 10);
        try coders.width.put(&e, 13);
        try coders.count.put(&e, 1);
        try putId(&e, &coders.ids, 3, 3);
        try coders.rdx.put(&e, 2);
        try coders.rdy.put(&e, -1);
        try putRefinement(&e, &coders.refinement, refining, alone, base[3], 2, -1);
        try coders.width.put(&e, 17);
        try coders.count.put(&e, 2);
        try putText(&e, &coders, .{ .width = 30, .height = 10, .refine = true, .refinement = refining }, all.items, 3, &.{.{ .step = 0, .instances = &.{
            .{ .id = 0, .s = 1 },
            .{ .id = 4, .s = 4, .refined = .{ .picture = changed, .x = -1, .y = 1 } },
        } }}, gathered);
        try coders.width.put(&e, null);
        try coders.run.put(&e, 4);
        try coders.run.put(&e, 2);
        const flags: u16 = 2 | @as(u16, refining.template) << 12;
        var data = try dictionaryHeader(a, flags, refining, 2, 2);
        try data.appendSlice(a, try e.finish());
        const shown = try showAll(a, 3, &.{2}, &.{ alone, gathered });
        const bytes = try stream(a, &.{
            try pageInfo(a, shown.expected.width, shown.expected.height, 0),
            try fourDictionary(a),
            try segment(a, 2, 0, 1, &.{1}, data.items),
            shown.data,
        });
        try expectImage(a, bytes, shown.expected);
    }
}

test "text regions with refined instances" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const symbols = try fourSymbols(a);
    for ([_]Refining{ .{}, .{ .template = 1 }, .{ .at = .{ .{ 100, -90 }, .{ -128, 127 } } } }) |refining| {
        for ([_]u2{ 0, 1, 3 }) |corner| {
            const built = try textData(a, .{ .width = 60, .height = 30, .refine = true, .refinement = refining, .corner = corner }, symbols, &.{
                .{
                    .step = 14,
                    .instances = &.{
                        // Larger by odd and even amounts, smaller, and moved.
                        .{ .id = 0, .s = 1, .refined = .{ .picture = try shape(a, 8, 12, 31), .x = 1, .y = -2 } },
                        .{ .id = 3, .s = 2, .refined = .{ .picture = try shape(a, 5, 3, 32), .x = -3, .y = 4 } },
                        .{ .id = 1, .s = 2 },
                        .{ .id = 2, .s = 2, .refined = .{ .picture = try shape(a, 6, 6, 33) } },
                        // Refined to nothing.
                        .{ .id = 3, .s = 2, .refined = .{ .picture = try shape(a, 0, 6, 34) } },
                        .{ .id = 3, .s = 2 },
                    },
                },
            });
            const bytes = try stream(a, &.{ try pageInfo(a, 60, 30, 0), try fourDictionary(a), try segment(a, 2, 7, 1, &.{1}, built.data) });
            try expectImage(a, bytes, built.expected);
        }
    }
}

fn refinementData(a: Allocator, width: u32, height: u32, place: Place, refining: Refining, picture: Picture, reference: Picture) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ width, height, place.x, place.y }) |v| try int(a, &out, u32, v);
    try out.append(a, place.operator);
    try out.append(a, @as(u8, refining.template) | @as(u8, @intFromBool(refining.typical)) << 1);
    if (refining.template == 0) try atBytes(a, &out, &refining.at);
    var e = try Encoder.init(a);
    var states: [1 << 13]arith.State = @splat(0);
    try putRefinement(&e, &states, refining, picture, reference, 0, 0);
    try out.appendSlice(a, try e.finish());
    return out.items;
}

test "refinement regions, of a kept region and of the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rough = try shape(a, 40, 21, 41);
    // Mostly like it, so that typical rows come and go.
    const fine = try a.dupe(u8, rough.pixels);
    for (0..40) |x| fine[9 * 40 + x] ^= @intFromBool(x % 3 == 0);
    const better: Picture = .{ .width = 40, .height = 21, .pixels = fine };
    const place: Place = .{ .x = 3, .y = 2, .operator = 4 };
    for ([_]Refining{ .{}, .{ .template = 1 }, .{ .at = .{ .{ -3, 0 }, .{ 2, -5 } } } }) |base| {
        for ([_]bool{ false, true }) |typical| {
            var refining = base;
            refining.typical = typical;
            const expected: Picture = .{ .width = 50, .height = 25, .pixels = try a.alloc(u8, 50 * 25) };
            @memset(expected.pixels, 0);
            for (0..21) |y| @memcpy(expected.pixels[(y + 2) * 50 + 3 ..][0..40], better.pixels[y * 40 ..][0..40]);
            const data = try refinementData(a, 40, 21, place, refining, better, rough);

            // The page itself: drawn, then refined where it was drawn.
            try expectImage(a, try stream(a, &.{
                try pageInfo(a, 50, 25, 0), try region(a, 1, rough, place), try segment(a, 2, 42, 1, "", data),
            }), expected);
            // A kept generic region, refined in two steps: it stays off the
            // page until the last.
            const coded = try codeGeneric(a, rough, 0, false, nominal[0]);
            const kept = try segment(a, 1, 36, 1, "", try genericData(a, 40, 21, place, 0, nominal[0], coded));
            const same = try refinementData(a, 40, 21, place, refining, rough, rough);
            try expectImage(a, try stream(a, &.{
                try pageInfo(a, 50, 25, 0), kept, try segment(a, 2, 40, 1, &.{1}, same), try segment(a, 3, 43, 1, &.{2}, data),
            }), expected);
        }
    }
    // A kept text region, too.
    const symbols = try fourSymbols(a);
    const built = try textData(a, .{ .width = 40, .height = 21 }, symbols, &.{.{ .step = 3, .instances = &.{ .{ .id = 0, .s = 4 }, .{ .id = 3, .s = 5 } } }});
    var data = try a.dupe(u8, built.data);
    data[16] = 0;
    const bytes = try stream(a, &.{
        try pageInfo(a, 40, 21, 0),
        try fourDictionary(a),
        try segment(a, 2, 4, 1, &.{1}, data),
        try segment(a, 3, 42, 1, &.{2}, try refinementData(a, 40, 21, .{}, .{}, better, built.expected)),
    });
    try expectImage(a, bytes, better);
}

test "dictionaries, text regions and refinements that break rules are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try pageInfo(a, 40, 21, 0);
    const four = try fourDictionary(a);
    const symbols = try fourSymbols(a);
    var states: [1 << 16]arith.State = @splat(0);
    const one = try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states);
    const with = struct {
        fn f(al: Allocator, data: []const u8, index: usize, value: u8) ![]const u8 {
            const out = try al.dupe(u8, data);
            out[index] = value;
            return out;
        }
    }.f;
    const plain_text = (try textData(a, .{ .width = 40, .height = 21 }, symbols, &.{.{ .step = 3, .instances = &.{.{ .id = 0, .s = 4 }} }})).data;
    const rough = try shape(a, 40, 21, 41);
    const kept = try segment(a, 1, 36, 1, "", try genericData(a, 40, 21, .{ .operator = 4 }, 0, nominal[0], try codeGeneric(a, rough, 0, false, nominal[0])));
    const refine_data = try refinementData(a, 40, 21, .{ .operator = 4 }, .{}, rough, rough);

    // Custom dictionary data: classes and runs as given.
    const Raw = struct {
        fn dictionary(al: Allocator, exported: u32, new: u32, values: []const struct { u8, ?i64 }) ![]const u8 {
            var out = try dictionaryHeader(al, 0, .{}, exported, new);
            var e = try Encoder.init(al);
            var coders: Coders = .{};
            var generic: [1 << 16]arith.State = @splat(0);
            for (values) |v| switch (v[0]) {
                'h' => try coders.height.put(&e, v[1]),
                'w' => try coders.width.put(&e, v[1]),
                'r' => try coders.run.put(&e, v[1]),
                // A symbol's pixels: all 0, as many as the value says.
                'p' => for (0..@intCast(v[1].?)) |_| try e.encode(&generic[0], 0),
                else => unreachable,
            };
            try out.appendSlice(al, try e.finish());
            return out.items;
        }
    };
    const Case = struct { []const []const u8, jbig2.Error };
    for ([_]Case{
        // Dictionary flags and header. Huffman coding has other fields than this arithmetic one.
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 1, 1))}, error.TooLarge },
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 1, 4))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 0, 0x10))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 0, 0x20))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", one[0..13])}, error.BadData },
        // More exported than there are.
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 13, 2))}, error.BadData },
        // Heights and widths below nothing, and a height that is OOB.
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{.{ 'h', -1 }}))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', -1 } }))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{.{ 'h', null }}))}, error.BadData },
        // A symbol more than the dictionary says.
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', 0 } }))}, error.BadData },
        // Export runs: below nothing, past the end, OOB, and of the wrong sum.
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', null }, .{ 'r', -1 } }))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', null }, .{ 'r', 2 } }))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', null }, .{ 'r', null } }))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 1, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', null }, .{ 'r', 1 } }))}, error.BadData },
        .{ &.{try segment(a, 1, 0, 1, "", try Raw.dictionary(a, 0, 1, &.{ .{ 'h', 1 }, .{ 'w', 2 }, .{ 'p', 2 }, .{ 'w', null }, .{ 'r', 0 }, .{ 'r', 1 } }))}, error.BadData },
        // Statistics: none to start from, none kept, and kept by other coding.
        .{ &.{try segment(a, 1, 0, 1, "", try with(a, one, 0, 1))}, error.BadData },
        .{ &.{ four, try segment(a, 2, 0, 1, &.{1}, try with(a, one, 0, 1)) }, error.BadData },
        .{ &.{ try segment(a, 1, 0, 1, "", try with(a, one, 0, 2)), try segment(a, 2, 0, 1, &.{1}, try directDictionary(a, 0x400 | 0x100, &.{}, &.{ 0, 0, 0 }, 0, &states)) }, error.BadData },
        // A dictionary that refers to what is no dictionary.
        .{ &.{ try segment(a, 1, 62, 1, "", "\x20\x00\x00\x00"), try segment(a, 2, 0, 1, &.{1}, one) }, error.BadData },
        // Text flags: Huffman (whose fields the arithmetic data lacks), and a refinement template
        // without refinement.
        .{ &.{ four, try segment(a, 2, 6, 1, &.{1}, try with(a, plain_text, 18, 0x11)) }, error.BadData },
        .{ &.{ four, try segment(a, 2, 6, 1, &.{1}, try with(a, plain_text, 17, 0x80)) }, error.BadData },
        .{ &.{ four, try segment(a, 2, 6, 0, &.{}, plain_text) }, error.BadData },
        // Instances and no symbols.
        .{ &.{try segment(a, 1, 6, 1, "", plain_text)}, error.BadData },
        // An ID of no symbol: of three symbols, the fourth.
        .{ &.{ try segment(a, 1, 0, 1, "", try directDictionary(a, 0, &.{.{ .height = 9, .symbols = &.{ symbols[0], symbols[0], symbols[0] } }}, &.{ 0, 3 }, 3, &states)), try segment(a, 2, 6, 1, &.{1}, (try textData(a, .{ .width = 40, .height = 21 }, symbols, &.{.{ .step = 3, .instances = &.{.{ .id = 3, .s = 4 }} }})).data) }, error.BadData },
        // Fewer instances claimed than the strip holds.
        .{ &.{ four, try segment(a, 2, 6, 1, &.{1}, try with(a, (try textData(a, .{ .width = 40, .height = 21 }, symbols, &.{.{ .step = 3, .instances = &.{ .{ .id = 0, .s = 4 }, .{ .id = 0, .s = 4 } } }})).data, 22, 1)) }, error.BadData },
        // Refinement flags and references.
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, try with(a, refine_data, 17, 4)) }, error.BadData },
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, refine_data[0..20]) }, error.BadData },
        .{ &.{ kept, try segment(a, 2, 42, 0, &.{}, refine_data) }, error.BadData },
        // RA1 where nothing is decoded yet.
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, try with(a, try with(a, refine_data, 18, 0), 19, 0)) }, error.BadData },
        // Two references, and one to a region that was not kept.
        .{ &.{ kept, try segment(a, 2, 62, 1, "", "\x20\x00\x00\x00"), try segment(a, 3, 42, 1, &.{ 1, 2 }, refine_data) }, error.BadData },
        .{ &.{ try region(a, 1, rough, .{}), try segment(a, 2, 42, 1, &.{1}, refine_data) }, error.BadData },
        // Taken twice.
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, refine_data), try segment(a, 3, 42, 1, &.{1}, refine_data) }, error.BadData },
        // Not the kept region's place, size or operator.
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, try refinementData(a, 40, 21, .{ .x = 1, .operator = 4 }, .{}, rough, rough)) }, error.BadData },
        .{ &.{ kept, try segment(a, 2, 42, 1, &.{1}, try refinementData(a, 40, 21, .{}, .{}, rough, rough)) }, error.BadData },
        // Of the page: only by replacing, only immediately, only inside it.
        .{ &.{try segment(a, 1, 42, 1, "", try refinementData(a, 40, 21, .{}, .{}, rough, rough))}, error.BadData },
        .{ &.{try segment(a, 1, 40, 1, "", refine_data)}, error.BadData },
        .{ &.{try segment(a, 1, 42, 1, "", try refinementData(a, 40, 21, .{ .x = 1, .operator = 4 }, .{}, rough, rough))}, error.BadData },
        .{ &.{try segment(a, 1, 42, 1, "", try refinementData(a, 40, 21, .{ .y = 1, .operator = 4 }, .{}, rough, rough))}, error.BadData },
        .{ &.{try segment(a, 1, 42, 1, "", try refinementData(a, 40, 21, .{ .x = 0xFFFF_FFFF, .operator = 4 }, .{}, rough, rough))}, error.BadData },
        // Kept generic regions refer to nothing.
        .{ &.{ four, try segment(a, 2, 36, 1, &.{1}, refine_data) }, error.BadData },
    }, 0..) |case, i| {
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(a, page);
        try parts.appendSlice(a, case[0]);
        const result = jbig2.decode(a, "", try stream(a, parts.items), 40, 21, .{});
        testing.expectError(case[1], result) catch |err| {
            std.debug.print("case {d}\n", .{i});
            return err;
        };
    }
}

test "limits on symbols, and on work that makes no pixels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const symbols = try fourSymbols(a);
    const built = try textData(a, .{ .width = 40, .height = 21 }, symbols, &.{.{ .step = 3, .instances = &.{.{ .id = 0, .s = 4 }} }});
    const bytes = try stream(a, &.{ try pageInfo(a, 40, 21, 0), try fourDictionary(a), try segment(a, 2, 6, 1, &.{1}, built.data) });
    _ = try jbig2.decode(a, "", bytes, 40, 21, .{ .max_symbols = 4 });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 40, 21, .{ .max_symbols = 3 }));
    // Imports count too.
    var states: [1 << 16]arith.State = @splat(0);
    const more = try segment(a, 2, 0, 1, &.{1}, try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 5 }, 5, &states));
    const two = try stream(a, &.{ try pageInfo(a, 40, 21, 0), try fourDictionary(a), more });
    _ = try jbig2.decode(a, "", two, 40, 21, .{ .max_symbols = 5 });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", two, 40, 21, .{ .max_symbols = 4 }));
    // The pixels of all symbols together, which are kept: 45, 44, 1 and 64.
    _ = try jbig2.decode(a, "", try stream(a, &.{ try pageInfo(a, 12, 12, 0), try fourDictionary(a) }), 12, 12, .{ .max_pixels = 154 });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, &.{ try pageInfo(a, 12, 12, 0), try fourDictionary(a) }), 12, 12, .{ .max_pixels = 153 }));

    // Classes with no symbol, one after another, and export runs of nothing.
    var classes = try dictionaryHeader(a, 0, .{}, 1, 1);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    for (0..2000) |_| {
        try coders.height.put(&e, 0);
        try coders.width.put(&e, null);
    }
    try classes.appendSlice(a, try e.finish());
    const endless = try stream(a, &.{ try pageInfo(a, 8, 8, 0), try segment(a, 1, 0, 1, "", classes.items) });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", endless, 8, 8, .{ .max_work = 64 + (1 << 16) + (1 << 13) + 100 * 16 }));
    var runs = try dictionaryHeader(a, 0, .{}, 0, 0);
    var f = try Encoder.init(a);
    var others: Coders = .{};
    // With nothing to export, no run is needed: so one symbol, and runs of 0.
    runs = try dictionaryHeader(a, 0, .{}, 0, 1);
    try others.height.put(&f, 1);
    try others.width.put(&f, 0);
    try others.width.put(&f, null);
    for (0..2000) |_| try others.run.put(&f, 0);
    try runs.appendSlice(a, try f.finish());
    const circling = try stream(a, &.{ try pageInfo(a, 8, 8, 0), try segment(a, 1, 0, 1, "", runs.items) });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", circling, 8, 8, .{ .max_work = 64 + (1 << 16) + (1 << 13) + 100 * 16 }));

    // Instances placed off the region cost something each.
    var off: std.ArrayList(Instance) = .empty;
    for (0..500) |_| try off.append(a, .{ .id = 2, .s = 5000 });
    const away = try textData(a, .{ .width = 8, .height = 8 }, symbols, &.{.{ .step = 3, .instances = off.items }});
    const crowd = try stream(a, &.{ try pageInfo(a, 8, 8, 0), try fourDictionary(a), try segment(a, 2, 6, 1, &.{1}, away.data) });
    _ = try jbig2.decode(a, "", crowd, 8, 8, .{});
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", crowd, 8, 8, .{ .max_work = 86_000 }));
}

fn decodeOnce(gpa: Allocator, globals: []const u8, data: []const u8) !void {
    gpa.free(try jbig2.decode(gpa, globals, data, 157, 93, .{}));
}

test "decoding survives every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const globals = try segment(arena.allocator(), 7, 62, 0, "", "\x20\x00\x00\x00");
    try testing.checkAllAllocationFailures(testing.allocator, decodeOnce, .{ globals, @as([]const u8, @embedFile("jbig2/generic.jb2")) });
}

test "rules that only well formed data can show to be kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try pageInfo(a, 40, 21, 0);
    const symbols = try fourSymbols(a);
    var states: [1 << 16]arith.State = @splat(0);
    const four = try fourDictionary(a);

    // A segment of no page that refers to one of a page.
    const note = "\x20\x00\x00\x00";
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 62, 0, &.{0}, note) }), 40, 21, .{}));
    // A kept generic region that refers to something, otherwise in order.
    const coded = try codeGeneric(a, symbols[0], 0, false, nominal[0]);
    const generic = try genericData(a, 5, 9, .{}, 0, nominal[0], coded);
    _ = try jbig2.decode(a, "", try stream(a, &.{ page, four, try segment(a, 2, 36, 1, "", generic) }), 40, 21, .{});
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, four, try segment(a, 2, 36, 1, &.{1}, generic) }), 40, 21, .{}));
    // Far more exports than symbols: refused before room is made for them.
    var many = try a.dupe(u8, (try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states)));
    @memset(many[10..14], 0xFF);
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 0, 1, "", many) }), 40, 21, .{}));
    // Statistics are taken only from a dictionary that kept them. The second
    // is coded with them either way.
    for ([_]u16{ 0x200, 0 }) |keep| {
        @memset(&states, 0);
        const one = try directDictionary(a, keep, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states);
        const two = try directDictionary(a, 0x100, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 1, 1 }, 1, &states);
        const result = jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 0, 1, "", one), try segment(a, 2, 0, 1, &.{1}, two) }), 40, 21, .{});
        if (keep != 0) {
            _ = try result;
        } else try testing.expectError(error.BadData, result);
    }
    // A region of no page, whose symbols are of no page.
    @memset(&states, 0);
    const global = try segment(a, 1, 0, 0, "", try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states));
    const one_instance = (try textData(a, .{ .width = 40, .height = 21 }, symbols[0..1], &.{.{ .step = 3, .instances = &.{.{ .id = 0, .s = 4 }} }})).data;
    _ = try jbig2.decode(a, global, try stream(a, &.{ page, try segment(a, 2, 6, 1, &.{1}, one_instance) }), 40, 21, .{});
    try testing.expectError(error.BadData, jbig2.decode(a, global, try stream(a, &.{ page, try segment(a, 2, 6, 0, &.{1}, one_instance) }), 40, 21, .{}));

    // The bit that says an instance is refined is 0 or 1.
    var text: std.ArrayList(u8) = .empty;
    for ([_]u32{ 40, 21, 0, 0 }) |v| try int(a, &text, u32, v);
    try text.appendSlice(a, &.{ 4, 0x80, 0x12 });
    try int(a, &text, u32, 1);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    try coders.dt.put(&e, 0);
    try coders.dt.put(&e, 0);
    try coders.fs.put(&e, 0);
    try putId(&e, &coders.ids, 2, 0);
    try coders.ri.put(&e, 2);
    try coders.ds.put(&e, null);
    try text.appendSlice(a, try e.finish());
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, four, try segment(a, 2, 6, 1, &.{1}, text.items) }), 40, 21, .{}));

    // Strips that walk further than any page: each step is the largest.
    var walk: std.ArrayList(Strip) = .empty;
    for (0..40) |_| try walk.append(a, .{ .step = 0xFFFF_FFFF, .instances = &.{.{ .id = 2, .s = 0 }} });
    const far = try textData(a, .{ .width = 40, .height = 21, .log_strips = 3 }, symbols, walk.items);
    try testing.expectError(error.BadData, jbig2.decode(a, "", try stream(a, &.{ page, four, try segment(a, 2, 6, 1, &.{1}, far.data) }), 40, 21, .{}));
}

/// One dictionary of one symbol, made by refining the first of `fourSymbols`.
fn refinedDictionary(a: Allocator, flags: u16, id: u32, picture: Picture, reference: Picture, refinement: []arith.State) ![]const u8 {
    var data = try dictionaryHeader(a, 2 | flags, .{}, 1, 1);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    @memcpy(&coders.refinement, refinement);
    try coders.height.put(&e, picture.height);
    try coders.width.put(&e, picture.width);
    try coders.count.put(&e, 1);
    // Four imported and one new: 3 bits.
    try putId(&e, &coders.ids, 3, id);
    try coders.rdx.put(&e, 0);
    try coders.rdy.put(&e, 0);
    try putRefinement(&e, &coders.refinement, .{}, picture, reference, 0, 0);
    try coders.width.put(&e, null);
    try coders.run.put(&e, 4);
    try coders.run.put(&e, 1);
    try data.appendSlice(a, try e.finish());
    @memcpy(refinement, &coders.refinement);
    return data.items;
}

test "statistics of refinement are passed on too, and refined symbols are checked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const symbols = try fourSymbols(a);
    const picture = try shape(a, 24, 16, 51);
    var refinement: [1 << 13]arith.State = @splat(0);
    // Refers to the four, then to the first of these two, which keeps what it
    // learnt. The imports of the second are the first's export alone.
    const one = try refinedDictionary(a, 0x200, 3, picture, symbols[3], &refinement);
    var data = try dictionaryHeader(a, 2 | 0x100, .{}, 1, 1);
    var e = try Encoder.init(a);
    var coders: Coders = .{};
    @memcpy(&coders.refinement, &refinement);
    try coders.height.put(&e, 16);
    try coders.width.put(&e, 24);
    try coders.count.put(&e, 1);
    try putId(&e, &coders.ids, 1, 0);
    try coders.rdx.put(&e, 0);
    try coders.rdy.put(&e, 0);
    try putRefinement(&e, &coders.refinement, .{}, picture, picture, 0, 0);
    try coders.width.put(&e, null);
    try coders.run.put(&e, 1);
    try coders.run.put(&e, 1);
    try data.appendSlice(a, try e.finish());
    const shown = try showAll(a, 4, &.{3}, &.{picture});
    const bytes = try stream(a, &.{
        try pageInfo(a, shown.expected.width, shown.expected.height, 0),
        try fourDictionary(a),
        try segment(a, 2, 0, 1, &.{1}, one),
        try segment(a, 3, 0, 1, &.{2}, data.items),
        shown.data,
    });
    try expectImage(a, bytes, shown.expected);

    // A symbol that is not made yet: the fifth ID, of four.
    @memset(&refinement, 0);
    const early = try refinedDictionary(a, 0, 4, picture, symbols[3], &refinement);
    const bad = try stream(a, &.{ try pageInfo(a, 40, 21, 0), try fourDictionary(a), try segment(a, 2, 0, 1, &.{1}, early) });
    try testing.expectError(error.BadData, jbig2.decode(a, "", bad, 40, 21, .{}));
}

/// The least `max_work` with which `bytes` decode.
fn leastWork(a: Allocator, bytes: []const u8, width: u32, height: u32) !u64 {
    var low: u64 = 0;
    var high: u64 = 1 << 24;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (jbig2.decode(a, "", bytes, width, height, .{ .max_work = middle })) |_| {
            high = middle;
        } else |err| {
            try testing.expectEqual(error.TooLarge, err);
            low = middle + 1;
        }
    }
    return low;
}

test "what each step of decoding costs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 8, 8, checks);
    // The page; a generic region with its statistics, and drawn; a refinement
    // of the page with its own, and drawn.
    const refined = try stream(a, &.{
        try pageInfo(a, 8, 8, 0),
        try region(a, 1, picture, .{}),
        try segment(a, 2, 42, 1, "", try refinementData(a, 8, 8, .{ .operator = 4 }, .{}, picture, picture)),
    });
    try testing.expectEqual(64 + (64 + (1 << 16) + 64) + (64 + (1 << 13) + 16 + 64), try leastWork(a, refined, 8, 8));

    // The page; a dictionary with its statistics, one class, one symbol of 45
    // pixels and two runs.
    var states: [1 << 16]arith.State = @splat(0);
    const symbols = try fourSymbols(a);
    const dictionary = try segment(a, 1, 0, 1, "", try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states));
    const defined = 64 + (1 << 16) + (1 << 13) + 16 + (45 + 16) + 2 * 16;
    try testing.expectEqual(defined, try leastWork(a, try stream(a, &.{ try pageInfo(a, 8, 8, 0), dictionary }), 8, 8));

    // And a text region: its pixels, contexts and the import, an instance
    // that draws 5 by 8 of its pixels, a refined one of 6 by 7 that draws 3
    // by 7, and the region drawn.
    const built = try textData(a, .{ .width = 8, .height = 8, .refine = true }, symbols[0..1], &.{.{ .step = 0, .instances = &.{
        .{ .id = 0, .s = 0 },
        .{ .id = 0, .s = 1, .refined = .{ .picture = try shape(a, 6, 7, 5) } },
    } }});
    const text = try stream(a, &.{ try pageInfo(a, 8, 8, 0), dictionary, try segment(a, 2, 6, 1, &.{1}, built.data) });
    try testing.expectEqual(defined + 1 + (64 + 1 + (1 << 13)) + (16 + 40) + (16 + 42 + 21) + 64, try leastWork(a, text, 8, 8));
}

test "limits on the pixels of each kind of region, and on symbols referred to" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try pageInfo(a, 8, 8, 0);
    const symbols = try fourSymbols(a);
    var states: [1 << 16]arith.State = @splat(0);
    const dictionary = try segment(a, 1, 0, 1, "", try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states));
    const limits: jbig2.Limits = .{ .max_pixels = 64 };
    // A refinement, before it is seen not to be on the page.
    const picture = try Picture.init(a, 8, 8, checks);
    var data = try a.dupe(u8, try refinementData(a, 8, 8, .{ .operator = 4 }, .{}, picture, picture));
    data[3] = 9;
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 42, 1, "", data) }), 8, 8, limits));
    // A text region, and a refined instance in one, with the one symbol's 45.
    const wide = try textData(a, .{ .width = 9, .height = 8 }, symbols[0..1], &.{});
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, &.{ page, dictionary, try segment(a, 2, 6, 1, &.{1}, wide.data) }), 8, 8, limits));
    for ([_]u32{ 8, 9 }) |side| {
        const built = try textData(a, .{ .width = 8, .height = 8, .refine = true }, symbols[0..1], &.{.{ .step = 0, .instances = &.{
            .{ .id = 0, .s = 0, .refined = .{ .picture = try shape(a, side, 8, 5) } },
        } }});
        const result = jbig2.decode(a, "", try stream(a, &.{ page, dictionary, try segment(a, 2, 6, 1, &.{1}, built.data) }), 8, 8, limits);
        if (side == 8) {
            _ = try result;
        } else try testing.expectError(error.TooLarge, result);
    }
    // Two dictionaries referred to, of more symbols together than allowed.
    @memset(&states, 0);
    const other = try segment(a, 2, 0, 1, "", try directDictionary(a, 0, &.{.{ .height = 9, .symbols = symbols[0..1] }}, &.{ 0, 1 }, 1, &states));
    const both = try textData(a, .{ .width = 8, .height = 8 }, symbols[0..2], &.{});
    const bytes = try stream(a, &.{ page, dictionary, other, try segment(a, 3, 6, 1, &.{ 1, 2 }, both.data) });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", bytes, 8, 8, .{ .max_symbols = 1 }));
}

test "changed and cut streams are decoded or refused, without harm" {
    const original = @embedFile("jbig2/generic_tpgd.jb2");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(0x7411);
    const r = random.random();
    const limits: jbig2.Limits = .{ .max_pixels = 1 << 16, .max_work = 1 << 19 };
    for (0..3000) |_| {
        _ = arena.reset(.retain_capacity);
        const data = try arena.allocator().dupe(u8, original);
        // Most changes in the headers, where they matter.
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const at = if (r.boolean()) r.uintLessThan(usize, 60) else r.uintLessThan(usize, data.len);
            data[at] = if (r.boolean()) r.int(u8) else @as(u8, 0xFF) * r.uintLessThan(u8, 2);
        }
        const length = if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, data.len) else data.len;
        _ = jbig2.decode(arena.allocator(), data[0..r.uintLessThan(usize, 8)], data[0..length], 157, 93, limits) catch {};
        _ = jbig2.decode(arena.allocator(), "", data[0..length], 157, 93, limits) catch {};
    }
}

test "changed symbol and refinement streams are decoded or refused, without harm" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var random = std.Random.DefaultPrng.init(0x7412);
    const r = random.random();
    const limits: jbig2.Limits = .{ .max_pixels = 1 << 18, .max_work = 1 << 20, .max_symbols = 1 << 10 };
    const seeds = [_][2][]const u8{
        .{ annex_h_globals, annex_h_page },
        .{ @embedFile("jbig2/symbols.jb2"), @embedFile("jbig2/text.jb2") },
    };
    for (0..3000) |i| {
        _ = arena.reset(.retain_capacity);
        var parts = [2][]u8{
            try arena.allocator().dupe(u8, seeds[i % 2][0]),
            try arena.allocator().dupe(u8, seeds[i % 2][1]),
        };
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const part = &parts[r.uintLessThan(usize, 2)];
            const at = r.uintLessThan(usize, part.len);
            part.*[at] = if (r.boolean()) r.int(u8) else part.*[at] ^ (@as(u8, 1) << r.int(u3));
        }
        _ = jbig2.decode(arena.allocator(), parts[0], parts[1], 37, 8, limits) catch {};
    }
}

// ---- MMR (T.6), written here from the coding rules of T.6 (decision 0019, step A) ----------

const fax = @import("ccitt_tables.zig");
const ccitt = @import("ccitt.zig");

const BitWriter = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    count: usize = 0,

    fn put(self: *BitWriter, bits: u32, length: u8) !void {
        var i: u8 = length;
        while (i > 0) : (i -= 1) {
            if (self.count % 8 == 0) try self.out.append(self.a, 0);
            const bit: u8 = @intCast((bits >> @intCast(i - 1)) & 1);
            self.out.items[self.out.items.len - 1] |= bit << @intCast(7 - self.count % 8);
            self.count += 1;
        }
    }

    fn alignByte(self: *BitWriter) void {
        self.count = (self.count + 7) / 8 * 8;
    }

    fn codeFor(self: *BitWriter, set: []const fax.Code, length: u32) !void {
        for (set) |c| if (c.run == length) return self.put(c.code, c.len);
        return error.TestUnexpectedResult;
    }

    fn putRun(self: *BitWriter, length: u32, is_black: bool) !void {
        var left = length;
        while (left >= 2560) : (left -= 2560) try self.codeFor(&fax.additional_make_up, 2560);
        if (left >= 64) {
            const make_up = left / 64 * 64;
            try self.codeFor(if (make_up >= 1792) &fax.additional_make_up else if (is_black) &fax.black_make_up else &fax.white_make_up, make_up);
            left -= make_up;
        }
        try self.codeFor(if (is_black) &fax.black_terminating else &fax.white_terminating, left);
    }
};

/// `picture` as T.6 data: the modes of table 1 of T.6, chosen as its text says (pass if b2 is left
/// of a1, vertical if a1 is within 3 of b1, else horizontal).
fn mmr(a: Allocator, picture: Picture, end_of_block: bool) ![]u8 {
    var w: BitWriter = .{ .a = a };
    const cols: i64 = picture.width;
    const zero = try a.alloc(u8, picture.width);
    @memset(zero, 0);
    var above: []const u8 = zero;
    for (0..picture.height) |y| {
        const line = picture.pixels[y * picture.width ..][0..picture.width];
        var a0: i64 = -1;
        var color: u8 = 0;
        while (a0 < cols) {
            const a1 = changeAfter(line, a0, color);
            const a2 = if (a1 >= cols) cols else changeAfter(line, a1, 1 - color);
            const b1 = referenceChange(above, a0, color);
            const b2 = if (b1 >= cols) cols else changeAfter(above, b1, 1 - color);
            if (b2 < a1) {
                try w.put(0b0001, 4);
                a0 = b2;
            } else if (@abs(a1 - b1) <= 3) {
                switch (a1 - b1) {
                    0 => try w.put(0b1, 1),
                    1 => try w.put(0b011, 3),
                    2 => try w.put(0b000011, 6),
                    3 => try w.put(0b0000011, 7),
                    -1 => try w.put(0b010, 3),
                    -2 => try w.put(0b000010, 6),
                    -3 => try w.put(0b0000010, 7),
                    else => unreachable,
                }
                a0 = a1;
                color = 1 - color;
            } else {
                try w.put(0b001, 3);
                try w.putRun(@intCast(a1 - @max(a0, 0)), color == 1);
                try w.putRun(@intCast(a2 - a1), color == 0);
                a0 = a2;
            }
        }
        above = line;
    }
    if (end_of_block) {
        try w.put(1, 12);
        try w.put(1, 12);
    }
    return w.out.items;
}

/// The first x after `from` (from 0 if `from` is -1) whose pixel is not `color`; `row.len` if none.
fn changeAfter(pixels: []const u8, from: i64, color: u8) i64 {
    var x = from + 1;
    while (x < pixels.len and pixels[@intCast(x)] == color) x += 1;
    return x;
}

/// b1 of T.6: right of `a0`, a changing element, of the colour opposite to `color`.
fn referenceChange(pixels: []const u8, a0: i64, color: u8) i64 {
    var x = a0 + 1;
    while (x < pixels.len) : (x += 1) {
        const before: u8 = if (x == 0) 0 else pixels[@intCast(x - 1)];
        if (pixels[@intCast(x)] != color and pixels[@intCast(x)] != before) return x;
    }
    return @intCast(pixels.len);
}

fn mmrRegion(a: Allocator, number: u32, picture: Picture, place: Place, flags: u8, end_of_block: bool) ![]const u8 {
    const coded = try mmr(a, picture, end_of_block);
    return segment(a, number, 38, 1, "", try genericData(a, picture.width, picture.height, place, flags | 1, &.{}, coded));
}

fn rightColumn(x: usize, _: usize) bool {
    return x % 5 == 4 or x % 13 == 0;
}
fn white(_: usize, _: usize) bool {
    return false;
}
fn stripes(_: usize, y: usize) bool {
    return y % 2 == 0;
}
fn dots(x: usize, y: usize) bool {
    return (x * 7 + y * 3) % 11 == 0;
}

test "MMR generic regions decode to the picture they were coded from, with or without the end-of-block code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const widths = [_]u32{ 1, 2, 7, 8, 9, 17, 64, 65, 157, 1728, 2600, 5200 };
    inline for (.{ mixed, fixture, black, white, rightColumn, stripes, dots }) |f| {
        for (widths) |width| {
            const picture = try Picture.init(a, width, 9, f);
            for ([_]bool{ false, true }) |end| {
                const data = try stream(a, &.{ try pageInfo(a, width, 9, 0), try mmrRegion(a, 1, picture, .{}, 0, end) });
                try expectImage(a, data, picture);
            }
        }
    }
}

test "MMR does not read the bits that name a template, typical prediction or adaptive pixels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 157, 93, fixture);
    // No adaptive pixels follow either, since the flags say MMR.
    for ([_]u8{ 0, 2, 4, 6, 8, 14 }) |extra| {
        const data = try stream(a, &.{ try pageInfo(a, 157, 93, 0), try mmrRegion(a, 1, picture, .{}, extra, true) });
        try expectImage(a, data, picture);
    }
    // The extended template stays refused.
    const data = try stream(a, &.{ try pageInfo(a, 157, 93, 0), try mmrRegion(a, 1, picture, .{}, 16, true) });
    try testing.expectError(error.Unsupported, jbig2.decode(a, "", data, 157, 93, .{}));
}

test "an MMR region goes where it is placed, with its operator" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try Picture.init(a, 40, 30, mixed);
    const patch = try Picture.init(a, 13, 11, dots);
    var expected = try Picture.init(a, 40, 30, mixed);
    for (0..11) |y| for (0..13) |x| {
        expected.pixels[(y + 5) * 40 + x + 9] ^= patch.pixels[y * 13 + x];
    };
    const data = try stream(a, &.{
        try pageInfo(a, 40, 30, 0),
        try region(a, 1, base, .{}),
        try mmrRegion(a, 2, patch, .{ .x = 9, .y = 5, .operator = 2 }, 0, false),
    });
    try expectImage(a, data, expected);
}

test "MMR data that is cut, broken or too large is refused, and the bytes it takes are counted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 157, 93, fixture);
    for ([_]bool{ false, true }) |end| {
        const coded = try mmr(a, picture, end);
        // What follows is not read, and the count is up to the next byte.
        const padded = try std.mem.concat(a, u8, &.{ coded, &[_]u8{ 0xAA, 0x55, 0xAA } });
        const made = try ccitt.decodeMmr(a, padded, 157, 93, 1 << 20);
        try testing.expectEqual(coded.len, made.consumed);
        try testing.expectEqualSlices(u8, try picture.packed_(a), made.pixels);
        // Too few rows in the data.
        try testing.expectError(error.BadData, ccitt.decodeMmr(a, coded[0 .. coded.len / 2], 157, 93, 1 << 20));
        try testing.expectError(error.BadData, ccitt.decodeMmr(a, "", 157, 93, 1 << 20));
        // More rows than the data holds.
        try testing.expectError(error.BadData, ccitt.decodeMmr(a, coded, 157, 400, 1 << 20));
        try testing.expectError(error.TooLarge, ccitt.decodeMmr(a, coded, 157, 93, 157 / 8 * 93));
        try testing.expectError(error.BadData, ccitt.decodeMmr(a, coded, 0, 93, 1 << 20));
        try testing.expectError(error.BadData, ccitt.decodeMmr(a, coded, 157, 0, 1 << 20));
    }
    // The code for leaving the two-dimensional coding is no row.
    try testing.expectError(error.BadData, ccitt.decodeMmr(a, &.{ 0x02, 0x00 }, 8, 1, 1 << 20));
    // In a segment, damage is `BadData` and not a picture of what was read.
    const coded = try mmr(a, picture, true);
    const data = try stream(a, &.{ try pageInfo(a, 157, 93, 0), segment(a, 1, 38, 1, "", try genericData(a, 157, 93, .{}, 1, &.{}, coded[0 .. coded.len / 3])) catch unreachable });
    try testing.expectError(error.BadData, jbig2.decode(a, "", data, 157, 93, .{}));
    // Pixels of a region count against the limits as before.
    const big = try stream(a, &.{ try pageInfo(a, 8, 8, 0), try mmrRegion(a, 1, picture, .{}, 0, true) });
    _ = try jbig2.decode(a, "", big, 8, 8, .{});
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", big, 8, 8, .{ .max_work = 1000 }));
}

test "MMR streams that libtiff's Group 4 encoder made decode to the page, or to its other side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const picture = try Picture.init(a, 157, 93, fixture);
    try expectImage(a, @embedFile("jbig2/mmr.jb2"), picture);
    // The same page with its ink as the white of the coding: what that stream decodes to is
    // the other side of the page (`make_mmr.py`).
    var turned = picture;
    turned.pixels = try a.dupe(u8, picture.pixels);
    for (turned.pixels) |*pixel| pixel.* ^= 1;
    try expectImage(a, @embedFile("jbig2/mmr_inverted.jb2"), turned);
}

// ---- Huffman coding (decision 0019, step B) -----------------------------------------------------

const huffman = @import("jbig2_huffman.zig");
const standard_data = @import("jbig2_tables.zig");

/// Writes `value` (null for OOB) by `table`.
fn putHuffman(w: *BitWriter, table: huffman.Table, value: ?i64) !void {
    for (table.lines, 0..) |line, number| {
        if (line.prefix == 0) continue;
        var offset: i64 = 0;
        switch (line.kind) {
            .out_of_band => if (value != null) continue,
            .normal => {
                const v = value orelse continue;
                if (v < line.low or v >= line.low + (@as(i64, 1) << @intCast(line.range))) continue;
                offset = v - line.low;
            },
            .lower => {
                const v = value orelse continue;
                if (v > line.low) continue;
                offset = line.low - v;
            },
            .upper => {
                const v = value orelse continue;
                if (v < line.low) continue;
                offset = v - line.low;
            },
        }
        try w.put(table.code(number).?, line.prefix);
        if (line.range > 0) try w.put(std.math.cast(u32, offset) orelse {
            std.debug.print("value {?} line {d} kind {t} low {d} range {d} offset {d}\n", .{ value, number, line.kind, line.low, line.range, offset });
            return error.TestUnexpectedResult;
        }, line.range);
        return;
    }
    return error.TestUnexpectedResult;
}

fn bitsFor(value: u32) u8 {
    var n: u8 = 0;
    while (value >> @intCast(n) != 0) n += 1;
    return @max(n, 1);
}

/// A code table segment's data for `given` (B.2).
fn tableBytes(a: Allocator, given: standard_data.Standard) ![]const u8 {
    var longest: u8 = @max(given.lower, @max(given.upper, given.out_of_band));
    var widest: u8 = 0;
    var span: i64 = 0;
    for (given.lines) |line| {
        longest = @max(longest, line[0]);
        widest = @max(widest, line[1]);
        span += @as(i64, 1) << @intCast(line[1]);
    }
    const prefix_bits = bitsFor(longest);
    const range_bits = bitsFor(widest);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, @as(u8, @intFromBool(given.oob)) | (prefix_bits - 1) << 1 | (range_bits - 1) << 4);
    try int(a, &out, i32, given.low);
    try int(a, &out, i32, @intCast(@as(i64, given.low) + span));
    var w: BitWriter = .{ .a = a };
    for (given.lines) |line| {
        try w.put(line[0], prefix_bits);
        try w.put(line[1], range_bits);
    }
    try w.put(given.lower, prefix_bits);
    try w.put(given.upper, prefix_bits);
    if (given.oob) try w.put(given.out_of_band, prefix_bits);
    try out.appendSlice(a, w.out.items);
    return out.items;
}

/// A table of the test's own, with other codes than any of the standard ones.
const own_dt: standard_data.Standard = .{
    .oob = false,
    .low = 0,
    .lines = &.{ .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 3 } },
    .lower = 0,
    .upper = 4,
    .out_of_band = 0,
    .printed = &.{},
};
const own_fs: standard_data.Standard = .{
    .oob = false,
    .low = -8,
    .lines = &.{ .{ 3, 3 }, .{ 2, 4 }, .{ 2, 5 } },
    .lower = 3,
    .upper = 3,
    .out_of_band = 0,
    .printed = &.{},
};
const own_ds: standard_data.Standard = .{
    .oob = true,
    .low = -2,
    .lines = &.{ .{ 3, 1 }, .{ 2, 0 }, .{ 3, 2 }, .{ 3, 6 } },
    .lower = 4,
    .upper = 4,
    .out_of_band = 2,
    .printed = &.{},
};

fn tableOf(a: Allocator, given: standard_data.Standard) !huffman.Table {
    return (try huffman.Table.read(a, try tableBytes(a, given), 1000)).table;
}

const Selection = struct { fs: u2 = 0, ds: u2 = 0, dt: u2 = 0, rdw: u2 = 0, rdh: u2 = 0, rdx: u2 = 0, rdy: u2 = 0, rsize: u1 = 0 };

fn pick(a: Allocator, selection: u2, standards: [4]u8, custom_value: u2, customs: *[]const huffman.Table) !huffman.Table {
    if (selection == custom_value) {
        const table = customs.*[0];
        customs.* = customs.*[1..];
        return table;
    }
    return huffman.Table.standard(a, standards[selection]);
}

const HuffmanSink = struct {
    a: Allocator,
    w: *BitWriter,
    first_s: huffman.Table,
    delta_s: huffman.Table,
    delta_t: huffman.Table,
    rdw: huffman.Table,
    rdh: huffman.Table,
    rdx: huffman.Table,
    rdy: huffman.Table,
    rsize: huffman.Table,
    ids: ?huffman.Table = null,
    id_length: u8 = 0,
    log_strips: u2 = 0,
    states: [1 << 13]arith.State = @splat(0),

    fn init(a: Allocator, w: *BitWriter, sel: Selection, customs_in: []const huffman.Table) !HuffmanSink {
        var customs = customs_in;
        return .{
            .a = a,
            .w = w,
            .first_s = try pick(a, sel.fs, .{ 6, 7, 0, 0 }, 3, &customs),
            .delta_s = try pick(a, sel.ds, .{ 8, 9, 10, 0 }, 3, &customs),
            .delta_t = try pick(a, sel.dt, .{ 11, 12, 13, 0 }, 3, &customs),
            .rdw = try pick(a, sel.rdw, .{ 14, 15, 0, 0 }, 3, &customs),
            .rdh = try pick(a, sel.rdh, .{ 14, 15, 0, 0 }, 3, &customs),
            .rdx = try pick(a, sel.rdx, .{ 14, 15, 0, 0 }, 3, &customs),
            .rdy = try pick(a, sel.rdy, .{ 14, 15, 0, 0 }, 3, &customs),
            .rsize = try pick(a, sel.rsize, .{ 1, 0, 0, 0 }, 1, &customs),
        };
    }

    fn stripDelta(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.delta_t, v);
    }
    fn first(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.first_s, v);
    }
    fn delta(self: *HuffmanSink, v: ?i64) !void {
        try putHuffman(self.w, self.delta_s, v);
    }
    fn within(self: *HuffmanSink, v: u32) !void {
        try self.w.put(v, self.log_strips);
    }
    fn id(self: *HuffmanSink, v: u32) !void {
        if (self.ids) |table| return putHuffman(self.w, table, v);
        try self.w.put(v, self.id_length);
    }
    fn refined(self: *HuffmanSink, yes: bool) !void {
        try self.w.put(@intFromBool(yes), 1);
    }
    fn wider(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.rdw, v);
    }
    fn taller(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.rdh, v);
    }
    fn dx(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.rdx, v);
    }
    fn dy(self: *HuffmanSink, v: i64) !void {
        try putHuffman(self.w, self.rdy, v);
    }
    fn refinement(self: *HuffmanSink, params: Refining, picture: Picture, reference: Picture, x: i64, y: i64) !void {
        var e = try Encoder.init(self.a);
        try putRefinement(&e, &self.states, params, picture, reference, x, y);
        const bytes = try e.finish();
        try putHuffman(self.w, self.rsize, @intCast(bytes.len));
        self.w.alignByte();
        for (bytes) |b| try self.w.put(b, 8);
    }
};

/// The symbol ID code lengths as 7.4.3.1.7 sends them: run codes of 6 bits each, then the lengths
/// by those, with the repeats where they pay.
fn putSymbolLengths(a: Allocator, w: *BitWriter, lengths: []const u8) !void {
    var codes: std.ArrayList([3]u32) = .empty;
    var used: [35]bool = @splat(false);
    var i: usize = 0;
    while (i < lengths.len) {
        const length = lengths[i];
        var run: usize = 1;
        while (i + run < lengths.len and lengths[i + run] == length) run += 1;
        if (length == 0 and run >= 11) {
            const n = @min(run, 138);
            try codes.append(a, .{ 34, @intCast(n - 11), 7 });
            i += n;
        } else if (length == 0 and run >= 3) {
            const n = @min(run, 10);
            try codes.append(a, .{ 33, @intCast(n - 3), 3 });
            i += n;
        } else if (length != 0 and i > 0 and lengths[i - 1] == length and run >= 3) {
            const n = @min(run, 6);
            try codes.append(a, .{ 32, @intCast(n - 3), 2 });
            i += n;
        } else {
            try codes.append(a, .{ length, 0, 0 });
            i += 1;
        }
    }
    var run_lengths: [35]u8 = @splat(0);
    for (codes.items) |c| used[c[0]] = true;
    for (&run_lengths, used) |*length, yes| length.* = if (yes) 6 else 0;
    for (run_lengths) |length| try w.put(length, 4);
    const table = try huffman.Table.fromLengths(a, &run_lengths);
    for (codes.items) |c| {
        try putHuffman(w, table, c[0]);
        if (c[2] != 0) try w.put(c[1], @intCast(c[2]));
    }
    w.alignByte();
}

/// The data of a Huffman coded text region segment at the page's corner, and its bitmap.
fn textDataHuffman(a: Allocator, o: TextOptions, symbols: []const Picture, lengths: []const u8, strips: []const Strip, sel: Selection, customs: []const huffman.Table) !Built {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ o.width, o.height, 0, 0 }) |v| try int(a, &out, u32, v);
    try out.append(a, 4);
    var flags: u16 = 1 | @as(u16, @intFromBool(o.refine)) << 1;
    flags |= @as(u16, o.log_strips) << 2 | @as(u16, o.corner) << 4 | @as(u16, @intFromBool(o.transposed)) << 6 |
        @as(u16, o.operator) << 7 | @as(u16, o.background) << 9 | @as(u16, @as(u5, @bitCast(o.offset))) << 10;
    if (o.refine) flags |= @as(u16, o.refinement.template) << 15;
    try int(a, &out, u16, flags);
    const selected: u16 = @as(u16, sel.fs) | @as(u16, sel.ds) << 2 | @as(u16, sel.dt) << 4 | @as(u16, sel.rdw) << 6 |
        @as(u16, sel.rdh) << 8 | @as(u16, sel.rdx) << 10 | @as(u16, sel.rdy) << 12 | @as(u16, sel.rsize) << 14;
    try int(a, &out, u16, selected);
    if (o.refine and o.refinement.template == 0) try atBytes(a, &out, &o.refinement.at);
    try int(a, &out, u32, instanceCount(strips));
    const expected: Picture = .{ .width = o.width, .height = o.height, .pixels = try a.alloc(u8, @as(usize, o.width) * o.height) };
    @memset(expected.pixels, o.background);
    var w: BitWriter = .{ .a = a };
    try putSymbolLengths(a, &w, lengths);
    var sink = try HuffmanSink.init(a, &w, sel, customs);
    sink.ids = try huffman.Table.fromLengths(a, lengths);
    sink.log_strips = o.log_strips;
    try putTextWith(&sink, o, symbols, strips, expected);
    try out.appendSlice(a, w.out.items);
    return .{ .data = out.items, .expected = expected };
}

fn tableSegment(a: Allocator, number: u32, given: standard_data.Standard) ![]const u8 {
    return segment(a, number, 53, 1, "", try tableBytes(a, given));
}

// What the text region tests draw: the strips of the arithmetic test, whatever the corner.
fn stripsFor(a: Allocator, last: u32, log_strips: usize, third: i64) ![]const Strip {
    return a.dupe(Strip, &.{
        .{ .step = 1, .instances = try a.dupe(Instance, &.{ .{ .id = 0, .s = 2, .t = 0 }, .{ .id = 1, .s = 1, .t = last }, .{ .id = 2, .s = -3 }, .{ .id = 3, .s = 2 } }) },
        .{ .step = if (log_strips < 2) 17 else 4, .instances = try a.dupe(Instance, &.{ .{ .id = 3, .s = -7 }, .{ .id = 3, .s = 25 }, .{ .id = 1, .s = 900 }, .{ .id = 0, .s = -950 } }) },
        .{ .step = third, .instances = try a.dupe(Instance, &.{.{ .id = 1, .s = 30, .t = last }}) },
    });
}

test "Huffman text regions: strips, corners, turning, operators and offsets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const symbols = try fourSymbols(arena.allocator());
    var round: u32 = 0;
    for (0..4) |corner| for ([_]bool{ false, true }) |transposed| for (0..4) |log_strips| {
        var inner = std.heap.ArenaAllocator.init(testing.allocator);
        defer inner.deinit();
        const a = inner.allocator();
        round += 1;
        const last: u32 = (@as(u32, 1) << @intCast(log_strips)) - 1;
        // The standard tables for the step to the next strip code 1 and more only.
        const strips = try stripsFor(a, last, log_strips, 5);
        const lengths = ([_][4]u8{ .{ 1, 2, 3, 3 }, .{ 3, 3, 2, 1 }, .{ 2, 2, 2, 2 } })[round % 3];
        const built = try textDataHuffman(a, .{
            .width = 47,
            .height = 39,
            .log_strips = @intCast(log_strips),
            .corner = @intCast(corner),
            .transposed = transposed,
            .operator = @intCast(round / 3 % 4),
            .background = @truncate(round),
            .offset = ([_]i5{ 0, 3, -16, 15 })[round % 4],
            .start = ([_]i64{ 1, 2, 4 })[round % 3],
        }, symbols, &lengths, strips, .{}, &.{});
        const bytes = try stream(a, &.{
            try pageInfo(a, 47, 39, 0),
            try fourDictionary(a),
            try segment(a, 2, 6, 1, &.{1}, built.data),
        });
        expectImage(a, bytes, built.expected) catch |err| {
            std.debug.print("round {d}: corner {d}, transposed {}, strips 1 << {d}\n", .{ round, corner, transposed, log_strips });
            return err;
        };
    };
}

/// A page with a dictionary of `fourSymbols`, the code tables `customs` as segments, and a Huffman
/// text region that refers to all of them; decoded, it must be what `o` and `strips` say.
fn huffmanCase(a: Allocator, o: TextOptions, strips: []const Strip, lengths: []const u8, sel: Selection, customs: []const standard_data.Standard) !void {
    errdefer std.debug.print("selection {any}, {d} tables sent\n", .{ sel, customs.len });
    const symbols = try fourSymbols(a);
    var tables: std.ArrayList(huffman.Table) = .empty;
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, try pageInfo(a, o.width, o.height, 0));
    try parts.append(a, try fourDictionary(a));
    var refs: std.ArrayList(u8) = .empty;
    try refs.append(a, 1);
    for (customs, 0..) |given, i| {
        try parts.append(a, try tableSegment(a, @intCast(2 + i), given));
        try refs.append(a, @intCast(2 + i));
        try tables.append(a, try tableOf(a, given));
    }
    const built = try textDataHuffman(a, o, symbols, lengths, strips, sel, tables.items);
    try parts.append(a, try segment(a, @intCast(2 + customs.len), 6, 1, refs.items, built.data));
    try expectImage(a, try stream(a, parts.items), built.expected);
}

const own_dt_both_ways: standard_data.Standard = .{
    .oob = false,
    .low = -3,
    .lines = &.{ .{ 3, 1 }, .{ 2, 1 }, .{ 1, 2 }, .{ 4, 3 } },
    .lower = 0,
    .upper = 4,
    .out_of_band = 0,
    .printed = &.{},
};

test "Huffman text regions: every standard table for the steps, and tables that the segment sends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forward = try stripsFor(a, 1, 1, 5);
    const both = try stripsFor(a, 1, 1, -3);
    const base: TextOptions = .{ .width = 47, .height = 39, .log_strips = 1, .start = 1 };
    for (0..2) |fs| for (0..3) |ds| for (0..3) |dt| {
        try huffmanCase(a, base, forward, &.{ 1, 2, 3, 3 }, .{ .fs = @intCast(fs), .ds = @intCast(ds), .dt = @intCast(dt) }, &.{});
    };
    // The standard tables, sent as they are.
    const all = [3]standard_data.Standard{ standard_data.tables[5], standard_data.tables[7], standard_data.tables[10] };
    try huffmanCase(a, base, forward, &.{ 1, 2, 3, 3 }, .{ .fs = 3, .ds = 3, .dt = 3 }, &all);
    // Each of the three alone, among standard ones.
    try huffmanCase(a, base, forward, &.{ 1, 2, 3, 3 }, .{ .fs = 3, .ds = 1 }, &.{standard_data.tables[5]});
    try huffmanCase(a, base, forward, &.{ 1, 2, 3, 3 }, .{ .ds = 3, .dt = 2 }, &.{standard_data.tables[8]});
    try huffmanCase(a, base, forward, &.{ 1, 2, 3, 3 }, .{ .fs = 1, .dt = 3 }, &.{standard_data.tables[10]});
    // Tables of the test's own: the one for the steps between strips reaches back as well.
    try huffmanCase(a, .{ .width = 47, .height = 39, .log_strips = 1, .start = -1 }, both, &.{ 1, 2, 3, 3 }, .{ .fs = 3, .ds = 3, .dt = 3 }, &.{ own_fs, own_ds, own_dt_both_ways });
    try huffmanCase(a, .{ .width = 47, .height = 39, .log_strips = 0, .start = 0 }, try stripsFor(a, 0, 0, 5), &.{ 1, 2, 3, 3 }, .{ .dt = 3 }, &.{own_dt});
}

test "Huffman text regions with refined instances, by every table that the refinement may use" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const strips = try a.dupe(Strip, &.{.{
        .step = 14,
        .instances = try a.dupe(Instance, &.{
            .{ .id = 0, .s = 1, .refined = .{ .picture = try shape(a, 8, 12, 31), .x = 1, .y = -2 } },
            .{ .id = 3, .s = 2, .refined = .{ .picture = try shape(a, 5, 3, 32), .x = -3, .y = 4 } },
            .{ .id = 1, .s = 2 },
            .{ .id = 2, .s = 2, .refined = .{ .picture = try shape(a, 6, 6, 33) } },
            .{ .id = 3, .s = 2, .refined = .{ .picture = try shape(a, 0, 6, 34) } },
            .{ .id = 3, .s = 2 },
        }),
    }});
    // Table B.14 codes only -2 to 2: changes of that size.
    const small = try a.dupe(Strip, &.{.{
        .step = 14,
        .instances = try a.dupe(Instance, &.{
            .{ .id = 0, .s = 1, .refined = .{ .picture = try shape(a, 7, 10, 31), .x = 1, .y = -1 } },
            .{ .id = 3, .s = 2, .refined = .{ .picture = try shape(a, 7, 7, 32), .x = -2, .y = 2 } },
            .{ .id = 1, .s = 2 },
            .{ .id = 2, .s = 2, .refined = .{ .picture = try shape(a, 3, 2, 33) } },
            .{ .id = 3, .s = 2 },
        }),
    }});
    const wide_rsize: standard_data.Standard = standard_data.tables[0];
    for ([_]Refining{ .{}, .{ .template = 1 } }) |refining| {
        const o: TextOptions = .{ .width = 60, .height = 30, .refine = true, .refinement = refining, .start = 1 };
        try huffmanCase(a, o, small, &.{ 1, 2, 3, 3 }, .{}, &.{});
        try huffmanCase(a, o, strips, &.{ 1, 2, 3, 3 }, .{ .rdw = 1, .rdh = 1, .rdx = 1, .rdy = 1 }, &.{});
        try huffmanCase(a, o, small, &.{ 1, 2, 3, 3 }, .{ .rdw = 1, .rdx = 1 }, &.{});
        // Some of them and the size, sent: B.15 twice, and the size by B.1 (the header of a
        // segment refers to four others at most).
        const b15 = standard_data.tables[14];
        try huffmanCase(a, o, strips, &.{ 1, 2, 3, 3 }, .{ .rdw = 3, .rdh = 1, .rdx = 3, .rdy = 1, .rsize = 1 }, &.{ b15, b15, wide_rsize });
    }
}

test "Huffman text regions: many symbols, whose code lengths are sent by runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 160 symbols, in classes of heights; only some of them are used and so have codes.
    var pictures: std.ArrayList(Picture) = .empty;
    var classes: std.ArrayList(Class) = .empty;
    for (0..8) |height_class| {
        var group: std.ArrayList(Picture) = .empty;
        for (0..20) |i| try group.append(a, try shape(a, @intCast(3 + (i + height_class) % 6), @intCast(4 + height_class), @intCast(height_class * 20 + i)));
        try classes.append(a, .{ .height = @intCast(4 + height_class), .symbols = group.items });
        try pictures.appendSlice(a, group.items);
    }
    var states: [1 << 16]arith.State = @splat(0);
    const dictionary = try segment(a, 1, 0, 1, "", try directDictionary(a, 0, classes.items, &.{ 0, 160 }, 160, &states));
    var lengths: [160]u8 = @splat(0);
    // Four with codes of length 2, with long and short runs of zeros between them, and a repeat.
    const used = [_]u32{ 0, 30, 31, 159 };
    for (used) |i| lengths[i] = 2;
    const o: TextOptions = .{ .width = 90, .height = 40, .start = 1 };
    const strips = try a.dupe(Strip, &.{.{ .step = 3, .instances = try a.dupe(Instance, &.{
        .{ .id = 0, .s = 1 }, .{ .id = 30, .s = 2 }, .{ .id = 31, .s = 2 }, .{ .id = 159, .s = 2 }, .{ .id = 30, .s = 3 },
    }) }});
    const built = try textDataHuffman(a, o, pictures.items, &lengths, strips, .{}, &.{});
    const bytes = try stream(a, &.{ try pageInfo(a, 90, 40, 0), dictionary, try segment(a, 2, 6, 1, &.{1}, built.data) });
    try expectImage(a, bytes, built.expected);
}

const BitmapMode = enum { mmr, mmr_end_of_block, raw };

const DictionaryOptions = struct { dh: u2 = 1, dw: u2 = 0, bm: u1 = 0, mode: BitmapMode = .mmr };

/// A Huffman coded symbol dictionary's data, of symbols that are coded directly: heights and widths
/// by the tables, the bitmaps of each class in one, and the exports by table B.1.
fn huffmanDictionary(a: Allocator, o: DictionaryOptions, classes: []const Class, runs: []const u32, exported: u32, customs_in: []const huffman.Table) ![]const u8 {
    var customs = customs_in;
    const heights = try pick(a, o.dh, .{ 4, 5, 0, 0 }, 3, &customs);
    const widths = try pick(a, o.dw, .{ 2, 3, 0, 0 }, 3, &customs);
    const sizes = try pick(a, o.bm, .{ 1, 0, 0, 0 }, 1, &customs);
    const run_table = try huffman.Table.standard(a, 1);
    var total: u32 = 0;
    for (classes) |class| total += @intCast(class.symbols.len);
    var out: std.ArrayList(u8) = .empty;
    try int(a, &out, u16, 1 | @as(u16, o.dh) << 2 | @as(u16, o.dw) << 4 | @as(u16, o.bm) << 6);
    try int(a, &out, u32, exported);
    try int(a, &out, u32, total);
    var w: BitWriter = .{ .a = a };
    var height: i64 = 0;
    for (classes) |class| {
        try putHuffman(&w, heights, @as(i64, class.height) - height);
        height = class.height;
        var width: i64 = 0;
        var together: u32 = 0;
        for (class.symbols) |symbol| {
            try putHuffman(&w, widths, @as(i64, symbol.width) - width);
            width = symbol.width;
            together += symbol.width;
        }
        try putHuffman(&w, widths, null);
        const strip: Picture = .{ .width = together, .height = class.height, .pixels = try a.alloc(u8, @as(usize, together) * class.height) };
        var left: usize = 0;
        for (class.symbols) |symbol| {
            for (0..class.height) |y| @memcpy(strip.pixels[y * together + left ..][0..symbol.width], symbol.pixels[y * symbol.width ..][0..symbol.width]);
            left += symbol.width;
        }
        if (together == 0 or class.height == 0) {
            try putHuffman(&w, sizes, 0);
            w.alignByte();
        } else if (o.mode == .raw) {
            try putHuffman(&w, sizes, 0);
            w.alignByte();
            for (try strip.packed_(a)) |byte| try w.put(byte, 8);
        } else {
            const coded = try mmr(a, strip, o.mode == .mmr_end_of_block);
            try putHuffman(&w, sizes, @intCast(coded.len));
            w.alignByte();
            for (coded) |byte| try w.put(byte, 8);
        }
    }
    for (runs) |length| try putHuffman(&w, run_table, length);
    try out.appendSlice(a, w.out.items);
    return out.items;
}

/// Runs of the export flags that `exports` gives, in the form B.1 codes.
fn exportRuns(a: Allocator, exports: []const bool) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var wanted = false;
    var i: usize = 0;
    while (i < exports.len) {
        var n: u32 = 0;
        while (i < exports.len and exports[i] == wanted) : (i += 1) n += 1;
        try out.append(a, n);
        wanted = !wanted;
    }
    return out.items;
}

/// A page with a Huffman coded dictionary (with the tables `customs` before it) and an arithmetic
/// text region that draws each exported symbol once: the picture is what the symbols look like.
fn dictionaryCase(a: Allocator, o: DictionaryOptions, classes: []const Class, exports: []const bool, customs: []const standard_data.Standard) !void {
    errdefer std.debug.print("dictionary {any}, {d} tables sent\n", .{ o, customs.len });
    var flat: std.ArrayList(Picture) = .empty;
    for (classes) |class| try flat.appendSlice(a, class.symbols);
    var shown: std.ArrayList(Picture) = .empty;
    for (flat.items, exports) |picture, yes| if (yes) try shown.append(a, picture);
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, try pageInfo(a, 80, 40, 0));
    var tables: std.ArrayList(huffman.Table) = .empty;
    var refs: std.ArrayList(u8) = .empty;
    for (customs, 0..) |given, i| {
        try parts.append(a, try tableSegment(a, @intCast(1 + i), given));
        try refs.append(a, @intCast(1 + i));
        try tables.append(a, try tableOf(a, given));
    }
    var exported: u32 = 0;
    for (exports) |yes| exported += @intFromBool(yes);
    const number: u32 = @intCast(1 + customs.len);
    try parts.append(a, try segment(a, number, 0, 1, refs.items, try huffmanDictionary(a, o, classes, try exportRuns(a, exports), exported, tables.items)));
    var instances: std.ArrayList(Instance) = .empty;
    for (0..shown.items.len) |i| try instances.append(a, .{ .id = @intCast(i), .s = if (i == 0) 1 else 1 });
    const built = try textData(a, .{ .width = 80, .height = 40 }, shown.items, &.{.{ .step = 12, .instances = instances.items }});
    try parts.append(a, try segment(a, number + 1, 6, 1, &.{@intCast(number)}, built.data));
    try expectImage(a, try stream(a, parts.items), built.expected);
}

test "Huffman symbol dictionaries: heights, widths, collective bitmaps and exports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try fourSymbols(a);
    // Heights that go down as well as up, and a class with none (what table B.5 is for).
    const mixed_classes = [_]Class{
        .{ .height = 9, .symbols = s[0..1] }, .{ .height = 4, .symbols = s[1..2] }, .{ .height = 12, .symbols = &.{} },
        .{ .height = 1, .symbols = s[2..3] }, .{ .height = 8, .symbols = s[3..4] },
    };
    for ([_]BitmapMode{ .mmr, .mmr_end_of_block, .raw }) |mode| {
        for ([_][]const bool{ &.{ true, true, true, true }, &.{ false, true, true, false }, &.{ false, false, false, true } }) |exports| {
            try dictionaryCase(a, .{ .mode = mode }, &mixed_classes, exports, &.{});
        }
    }
    // Table B.4 for the heights, which only go up; table B.3 for widths that go down within a class.
    const up_classes = [_]Class{
        .{ .height = 8, .symbols = &.{ try shape(a, 9, 8, 41), try shape(a, 3, 8, 42), try shape(a, 6, 8, 43) } },
        .{ .height = 9, .symbols = &.{ try shape(a, 5, 9, 44), try shape(a, 0, 9, 45) } },
        .{ .height = 12, .symbols = &.{try shape(a, 17, 12, 46)} },
    };
    const all: [6]bool = @splat(true);
    try dictionaryCase(a, .{ .dh = 0, .dw = 1 }, &up_classes, &all, &.{});
    try dictionaryCase(a, .{ .dh = 1, .dw = 1, .mode = .raw }, &up_classes, &all, &.{});
}

test "Huffman symbol dictionaries: tables that the segment sends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try fourSymbols(a);
    const classes = [_]Class{
        .{ .height = 9, .symbols = s[0..1] }, .{ .height = 4, .symbols = s[1..2] }, .{ .height = 12, .symbols = &.{} },
        .{ .height = 1, .symbols = s[2..3] }, .{ .height = 8, .symbols = s[3..4] },
    };
    const all: [4]bool = @splat(true);
    // B.5 and B.3 and B.1 sent as they are, and tables of the test's own.
    try dictionaryCase(a, .{ .dh = 3, .dw = 3, .bm = 1 }, &classes, &all, &.{ standard_data.tables[4], standard_data.tables[2], standard_data.tables[0] });
    try dictionaryCase(a, .{ .dh = 3 }, &classes, &all, &.{standard_data.tables[4]});
    try dictionaryCase(a, .{ .dw = 3 }, &classes, &all, &.{standard_data.tables[1]});
    try dictionaryCase(a, .{ .dh = 1, .bm = 1 }, &classes, &all, &.{standard_data.tables[0]});
    const own_dw: standard_data.Standard = .{
        .oob = true,
        .low = 0,
        .lines = &.{ .{ 2, 0 }, .{ 2, 2 }, .{ 3, 4 }, .{ 4, 5 } },
        .lower = 0,
        .upper = 4,
        .out_of_band = 3,
        .printed = &.{},
    };
    const own_dh: standard_data.Standard = .{
        .oob = false,
        .low = -16,
        .lines = &.{ .{ 3, 4 }, .{ 3, 4 }, .{ 2, 3 }, .{ 2, 3 } },
        .lower = 4,
        .upper = 4,
        .out_of_band = 0,
        .printed = &.{},
    };
    try dictionaryCase(a, .{ .dh = 3, .dw = 3 }, &classes, &all, &.{ own_dh, own_dw });
}

// ---- pages 1 and 2 of the datastream in annex H: Huffman symbols and text, MMR and halftones ----

/// The datastream of H.2 (T.88, annex H): the global dictionary, and the segments of each of the
/// first two pages.
const annex_h_huffman_globals = "\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x18\x00\x01\x00\x00\x00\x01\x00\x00\x00\x01\xe9\xcb\xf4" ++
    "\x00\x26\xaf\x04\xbf\xf0\x78\x2f\xe0\x00\x40";
const annex_h_page_1 = "\x00\x00\x00\x01\x30\x00\x01\x00\x00\x00\x13\x00\x00\x00\x40\x00\x00\x00\x38\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x01\x00\x00\x00\x00\x00\x02\x00\x01\x01\x00\x00\x00\x1c\x00\x01\x00\x00\x00\x02\x00" ++
    "\x00\x00\x02\xe5\xcd\xf8\x00\x79\xe0\x84\x10\x81\xf0\x82\x10\x86\x10\x79\xf0\x00\x80\x00\x00\x00" ++
    "\x03\x07\x42\x00\x02\x01\x00\x00\x00\x31\x00\x00\x00\x25\x00\x00\x00\x08\x00\x00\x00\x04\x00\x00" ++
    "\x00\x01\x00\x0c\x09\x00\x10\x00\x00\x00\x05\x01\x10\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x00\x0c\x40\x07\x08\x70\x41\xd0\x00\x00\x00\x04\x27\x00\x01\x00\x00\x00\x2c\x00\x00" ++
    "\x00\x36\x00\x00\x00\x2c\x00\x00\x00\x04\x00\x00\x00\x0b\x00\x01\x26\xa0\x71\xce\xa7\xff\xff\xff" ++
    "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xf8\xf0\x00\x00\x00\x05\x10\x01" ++
    "\x01\x00\x00\x00\x2d\x01\x04\x04\x00\x00\x00\x0f\x20\xd1\x84\x61\x18\x45\xf2\xf9\x7c\x8f\x11\xc3" ++
    "\x9e\x45\xf2\xf9\x7d\x42\x85\x0a\xaa\x84\x62\x2f\xee\xec\x44\x62\x22\x35\x2a\x0a\x83\xb9\xdc\xee" ++
    "\x77\x80\x00\x00\x00\x06\x17\x20\x05\x01\x00\x00\x00\x57\x00\x00\x00\x20\x00\x00\x00\x24\x00\x00" ++
    "\x00\x10\x00\x00\x00\x0f\x00\x01\x00\x00\x00\x08\x00\x00\x00\x09\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x04\x00\x00\x00\xaa\xaa\xaa\xaa\x80\x08\x00\x80\x36\xd5\x55\x6b\x5a\xd4\x00\x40\x04\x2e\xe9\x52" ++
    "\xd2\xd2\xd2\x8a\xa5\x4a\x00\x20\x02\x23\xe0\x95\x24\xb4\x92\x8a\x4a\x92\x54\x92\xd2\x4a\x29\x2a" ++
    "\x49\x40\x04\x00\x40\x00\x00\x00\x07\x31\x00\x01\x00\x00\x00\x00";
const annex_h_page_2 = "\x00\x00\x00\x08\x30\x00\x02\x00\x00\x00\x13\x00\x00\x00\x40\x00\x00\x00\x38\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x01\x00\x00\x00\x00\x00\x09\x00\x01\x02\x00\x00\x00\x1b\x08\x00\x02\xff\x00\x00\x00" ++
    "\x02\x00\x00\x00\x02\x4f\xe7\x8c\x20\x0e\x1d\xc7\xcf\x01\x11\xc4\xb2\x6f\xff\xac\x00\x00\x00\x0a" ++
    "\x07\x40\x00\x09\x02\x00\x00\x00\x1f\x00\x00\x00\x25\x00\x00\x00\x08\x00\x00\x00\x04\x00\x00\x00" ++
    "\x01\x00\x0c\x08\x00\x00\x00\x05\x8d\x6e\x5a\x12\x40\x85\xff\xac\x00\x00\x00\x0b\x27\x00\x02\x00" ++
    "\x00\x00\x23\x00\x00\x00\x36\x00\x00\x00\x2c\x00\x00\x00\x04\x00\x00\x00\x0b\x00\x08\x03\xff\xfd" ++
    "\xff\x02\xfe\xfe\xfe\x04\xee\xed\x87\xfb\xcb\x2b\xff\xac\x00\x00\x00\x0c\x10\x01\x02\x00\x00\x00" ++
    "\x1c\x06\x04\x04\x00\x00\x00\x0f\x90\x71\x6b\x6d\x99\xa7\xaa\x49\x7d\xf2\xe5\x48\x1f\xdc\x68\xbc" ++
    "\x6e\x40\xbb\xff\xac\x00\x00\x00\x0d\x17\x20\x0c\x02\x00\x00\x00\x3e\x00\x00\x00\x20\x00\x00\x00" ++
    "\x24\x00\x00\x00\x10\x00\x00\x00\x0f\x00\x02\x00\x00\x00\x08\x00\x00\x00\x09\x00\x00\x00\x00\x00" ++
    "\x00\x00\x00\x04\x00\x00\x00\x87\xcb\x82\x1e\x66\xa4\x14\xeb\x3c\x4a\x15\xfa\xcc\xd6\xf3\xb1\x6f" ++
    "\x4c\xed\xbf\xa7\xbf\xff\xac\x00\x00\x00\x0e\x31\x00\x02\x00\x00\x00\x00";
const annex_h_picture_1 = [56][]const u8{
    "................................................................",
    ".....####....####...####....####....####........................",
    "....#....#.......#..#...#.......#..#....#.......................",
    "....#........#####..#...#...#####..#............................",
    "....#.......#....#..#...#..#....#..#............................",
    "....#....#..#....#..####...#....#..#....#.......................",
    ".....####....#####..#.......#####...####........................",
    "....................#...........................................",
    "....................#...........................................",
    "................................................................",
    "................................................................",
    "....######################################################......",
    "....######################################################......",
    "....##..................................................##......",
    "....##..................................................##......",
    "....##................................#...#...#.........##......",
    "....##................#..##..##..##..##.###.###.........##......",
    "....##........................#..##..##..##..##.........##......",
    "....##.......................................#..........##......",
    "....##............................#...#...#...#.........##......",
    "....##............#..##..##..##..##.###.###.###.........##......",
    "....##....................#..##..##..##..##..###........##......",
    "....##...................................#...#..........##......",
    "....##........................#...#...#...#..##.........##......",
    "....##...........##..##..##..##.###.###.###.###.........##......",
    "....##................#..##..##..##..##..#######........##......",
    "....##...............................#...#...#..........##......",
    "....##....................#...#...#...#..##..##.........##......",
    "....##...........##..##..##.###.###.###.###.###.........##......",
    "....##............#..##..##..##..##..###########........##......",
    "....##...........................#...#...#...##.........##......",
    "....##................#...#...#...#..##..##..##.........##......",
    "....##...........##..##.###.###.###.###.###.####........##......",
    "....##...........##..##..##..##..###############........##......",
    "....##.......................#...#...#...##..##.........##......",
    "....##............#...#...#...#..##..##..##.###.........##......",
    "....##...........##.###.###.###.###.###.########........##......",
    "....##...........##..##..##..###################........##......",
    "....##...................#...#...#...##..##..##.........##......",
    "....##............#...#...#..##..##..##.###.####........##......",
    "....##..........###.###.###.###.###.############........##......",
    "....##...........##..##..#######################........##......",
    "....##...............#...#...#...##..##..##..##.........##......",
    "....##............#...#..##..##..##.###.########........##......",
    "....##..........###.###.###.###.################........##......",
    "....##...........##..###########################........##......",
    "....##...........#...#...#...##..##..##..##..###........##......",
    "....##............#..##..##..##.###.############........##......",
    "....##..........###.###.###.####################........##......",
    "....##...........###############################........##......",
    "....##...........#...#...##..##..##..##..#######........##......",
    "....##..................................................##......",
    "....##..................................................##......",
    "....######################################################......",
    "....######################################################......",
    "................................................................",
};
const annex_h_picture_2 = [56][]const u8{
    "................................................................",
    ".....####....####...####....####....####........................",
    "....#....#.......#..#...#.......#..#....#.......................",
    "....#........#####..#...#...#####..#............................",
    "....#.......#....#..#...#..#....#..#............................",
    "....#....#..#....#..####...#....#..#....#.......................",
    ".....####....#####..#.......#####...####........................",
    "....................#...........................................",
    "....................#...........................................",
    "................................................................",
    "................................................................",
    "....######################################################......",
    "....######################################################......",
    "....##..................................................##......",
    "....##..................................................##......",
    "....##................................#...#...#.........##......",
    "....##................#..##..##..##..##.###.###.........##......",
    "....##........................#..##..##..##..##.........##......",
    "....##.......................................#..........##......",
    "....##............................#...#...#...#.........##......",
    "....##............#..##..##..##..##.###.###.###.........##......",
    "....##....................#..##..##..##..##..###........##......",
    "....##...................................#...#..........##......",
    "....##........................#...#...#...#..##.........##......",
    "....##...........##..##..##..##.###.###.###.###.........##......",
    "....##................#..##..##..##..##..#######........##......",
    "....##...............................#...#...#..........##......",
    "....##....................#...#...#...#..##..##.........##......",
    "....##...........##..##..##.###.###.###.###.###.........##......",
    "....##............#..##..##..##..##..###########........##......",
    "....##...........................#...#...#...##.........##......",
    "....##................#...#...#...#..##..##..##.........##......",
    "....##...........##..##.###.###.###.###.###.####........##......",
    "....##...........##..##..##..##..###############........##......",
    "....##.......................#...#...#...##..##.........##......",
    "....##............#...#...#...#..##..##..##.###.........##......",
    "....##...........##.###.###.###.###.###.########........##......",
    "....##...........##..##..##..###################........##......",
    "....##...................#...#...#...##..##..##.........##......",
    "....##............#...#...#..##..##..##.###.####........##......",
    "....##..........###.###.###.###.###.############........##......",
    "....##...........##..##..#######################........##......",
    "....##...............#...#...#...##..##..##..##.........##......",
    "....##............#...#..##..##..##.###.########........##......",
    "....##..........###.###.###.###.################........##......",
    "....##...........##..###########################........##......",
    "....##...........#...#...#...##..##..##..##..###........##......",
    "....##............#..##..##..##.###.############........##......",
    "....##..........###.###.###.####################........##......",
    "....##...........###############################........##......",
    "....##...........#...#...##..##..##..##..#######........##......",
    "....##..................................................##......",
    "....##..................................................##......",
    "....######################################################......",
    "....######################################################......",
    "................................................................",
};

test "pages 1 and 2 of the datastream in annex H: Huffman symbols and text, MMR, and halftones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    inline for (.{ .{ annex_h_page_1, annex_h_picture_1 }, .{ annex_h_page_2, annex_h_picture_2 } }) |page| {
        const got = try jbig2.decode(arena.allocator(), annex_h_huffman_globals, page[0], 64, 56, .{});
        for (page[1], 0..) |expected, y| for (expected, 0..) |c, x| {
            const bit = got[y * 8 + x / 8] >> @intCast(7 - x % 8) & 1;
            try testing.expectEqual(@as(u1, if (c == '#') 1 else 0), @as(u1, @truncate(bit)));
        };
    }
}

/// A Huffman coded dictionary whose symbols are all made from others (SDREFAGG): one by refining
/// one of the four imported, and one by gathering two (an imported one, and the first new one,
/// refined). Both are exported. The picture of the second, as the instances draw it, is returned.
fn huffmanAggregateDictionary(a: Allocator, refinement: Refining, symbols: []const Picture, refined: Picture, width: u32, height: u32, tweak: Picture, aggregate: *Picture, first_count: u32, first_id: u32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try int(a, &out, u16, 1 | 2 | @as(u16, refinement.template) << 12);
    if (refinement.template == 0) try atBytes(a, &out, &refinement.at);
    try int(a, &out, u32, 2);
    try int(a, &out, u32, 2);
    var w: BitWriter = .{ .a = a };
    var sink = try HuffmanSink.init(a, &w, .{ .rdw = 1, .rdh = 1, .rdx = 1, .rdy = 1 }, &.{});
    sink.id_length = 3;
    const heights = try huffman.Table.standard(a, 4);
    const widths = try huffman.Table.standard(a, 2);
    const counts = try huffman.Table.standard(a, 1);
    // The first class: the refined one.
    try putHuffman(&w, heights, refined.height);
    try putHuffman(&w, widths, refined.width);
    try putHuffman(&w, counts, first_count);
    if (first_count == 0) {
        // What a text region of no instances would still read.
        try sink.stripDelta(1);
    } else {
        try sink.id(first_id);
        try sink.dx(0);
        try sink.dy(0);
        try sink.refinement(refinement, refined, symbols[3], 0, 0);
    }
    try putHuffman(&w, widths, null);
    // The second: two instances, the second refined from the first new symbol.
    try putHuffman(&w, heights, @as(i64, height) - refined.height);
    try putHuffman(&w, widths, width);
    try putHuffman(&w, counts, 2);
    const used = try std.mem.concat(a, Picture, &.{ symbols, &.{refined} });
    const strips = try a.dupe(Strip, &.{.{ .step = 1, .instances = try a.dupe(Instance, &.{
        .{ .id = 0, .s = 1 },
        .{ .id = 4, .s = 2, .refined = .{ .picture = tweak, .x = 1, .y = -1 } },
    }) }});
    aggregate.* = .{ .width = width, .height = height, .pixels = try a.alloc(u8, @as(usize, width) * height) };
    @memset(aggregate.pixels, 0);
    try putTextWith(&sink, .{ .width = width, .height = height, .refine = true, .refinement = refinement, .start = 1 }, used, strips, aggregate.*);
    try putHuffman(&w, widths, null);
    // Exports: none of the four, then both.
    try putHuffman(&w, counts, 4);
    try putHuffman(&w, counts, 2);
    try out.appendSlice(a, w.out.items);
    return out.items;
}

test "Huffman symbol dictionaries whose symbols are refined or gathered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const symbols = try fourSymbols(a);
    const refined = try shape(a, 24, 16, 51);
    const tweak = try shape(a, 22, 15, 52);
    for ([_]Refining{ .{}, .{ .template = 1 } }) |refinement| {
        var aggregate: Picture = undefined;
        const data = try huffmanAggregateDictionary(a, refinement, symbols, refined, 40, 20, tweak, &aggregate, 1, 3);
        const shown = try showAll(a, 3, &.{2}, &.{ refined, aggregate });
        const bytes = try stream(a, &.{
            try pageInfo(a, shown.expected.width, shown.expected.height, 0),
            try fourDictionary(a),
            try segment(a, 2, 0, 1, &.{1}, data),
            shown.data,
        });
        try expectImage(a, bytes, shown.expected);
    }
}

/// Decoding `parts` as a page of 47 by 39 (or 80 by 40), and what it must say.
fn refuses(a: Allocator, parts: []const []const u8, width: u32, height: u32, err: jbig2.Error) !void {
    try testing.expectError(err, jbig2.decode(a, "", try stream(a, parts), width, height, .{}));
}

/// The segments of a Huffman text region with the tables `sent` before it, whose data was coded
/// for `customs`; `patch` changes the data's byte `at` by or-ing `mask`.
fn huffmanText(a: Allocator, sel: Selection, customs: []const standard_data.Standard, sent: []const standard_data.Standard, at: usize, mask: u8, size: ?[4]u32) ![]const []const u8 {
    var tables: std.ArrayList(huffman.Table) = .empty;
    for (customs) |given| try tables.append(a, try tableOf(a, given));
    const strips = try stripsFor(a, 1, 1, 5);
    const built = try textDataHuffman(a, .{ .width = 47, .height = 39, .log_strips = 1, .start = 1 }, try fourSymbols(a), &.{ 1, 2, 3, 3 }, strips, sel, tables.items);
    const data = try a.dupe(u8, built.data);
    data[at] |= mask;
    if (size) |r| for (r, 0..) |v, i| std.mem.writeInt(u32, data[i * 4 ..][0..4], v, .big);
    var parts: std.ArrayList([]const u8) = .empty;
    try parts.append(a, try pageInfo(a, 47, 39, 0));
    try parts.append(a, try fourDictionary(a));
    var refs: std.ArrayList(u8) = .empty;
    try refs.append(a, 1);
    for (sent, 0..) |given, i| {
        try parts.append(a, try tableSegment(a, @intCast(2 + i), given));
        try refs.append(a, @intCast(2 + i));
    }
    try parts.append(a, try segment(a, @intCast(2 + sent.len), 6, 1, refs.items, data));
    return parts.items;
}

test "Huffman text regions that break the rules are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: Selection = .{};
    // The Huffman flags are the two bytes after the 17 of the region and the 2 of the text flags.
    const flags_high = 19;
    const flags_low = 20;
    try expectImageOf(a, try huffmanText(a, none, &.{}, &.{}, 0, 0, null));
    // A selection no table has (the third of the first), a custom table that nothing sends.
    try refuses(a, try huffmanText(a, none, &.{}, &.{}, flags_low, 2, null), 47, 39, error.BadData);
    try refuses(a, try huffmanText(a, none, &.{}, &.{}, flags_low, 3, null), 47, 39, error.BadData);
    // A table that nothing selects.
    try refuses(a, try huffmanText(a, none, &.{}, &.{standard_data.tables[0]}, 0, 0, null), 47, 39, error.BadData);
    // Bits that mean nothing without refinement, and the reserved one.
    try refuses(a, try huffmanText(a, none, &.{}, &.{}, flags_low, 0x40, null), 47, 39, error.BadData);
    try refuses(a, try huffmanText(a, none, &.{}, &.{}, flags_high, 0x80, null), 47, 39, error.BadData);
    // Tables that can and cannot code OOB, where they must not and must.
    try refuses(a, try huffmanText(a, .{ .ds = 3 }, &.{own_ds}, &.{own_dt}, 0, 0, null), 47, 39, error.BadData);
    try refuses(a, try huffmanText(a, .{ .dt = 3 }, &.{own_dt}, &.{own_ds}, 0, 0, null), 47, 39, error.BadData);
    // The same, where the data is coded with the table that is not allowed: it would decode.
    try refuses(a, try huffmanText(a, .{ .dt = 3 }, &.{own_ds}, &.{own_ds}, 0, 0, null), 47, 39, error.BadData);
    // A region past the limit on pixels, which the page is not.
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, try huffmanText(a, none, &.{}, &.{}, 0, 0, .{ 200, 200, 0, 0 })), 47, 39, .{ .max_pixels = 47 * 39, .max_work = 1 << 40 }));
}

fn expectImageOf(a: Allocator, parts: []const []const u8) !void {
    const got = try jbig2.decode(a, "", try stream(a, parts), 47, 39, .{});
    try testing.expect(got.len > 0);
}

test "tables and Huffman text regions are paid for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = [_][]const u8{ try pageInfo(a, 47, 39, 0), try fourDictionary(a) };
    const base = try leastWork(a, try stream(a, &page), 47, 39);
    const with_table = try leastWork(a, try stream(a, &(page ++ [_][]const u8{try tableSegment(a, 2, standard_data.tables[4])})), 47, 39);
    try testing.expect(with_table >= base + standard_data.tables[4].lines.len);
    const text = try huffmanText(a, .{}, &.{}, &.{}, 0, 0, null);
    const with_text = try leastWork(a, try stream(a, text), 47, 39);
    try testing.expect(with_text >= base + 47 * 39 + 8192);
}

test "tables that are damaged or misplaced are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try tableBytes(a, standard_data.tables[4]);
    const page = try pageInfo(a, 47, 39, 0);
    // One that refers to another segment, and one with a byte too many.
    try refuses(a, &.{ page, try segment(a, 1, 53, 1, "", good), try segment(a, 2, 53, 1, &.{1}, good) }, 47, 39, error.BadData);
    try refuses(a, &.{ page, try segment(a, 1, 53, 1, "", try std.mem.concat(a, u8, &.{ good, "\x00" })) }, 47, 39, error.BadData);
}

test "Huffman symbol dictionaries that break the rules are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try fourSymbols(a);
    const classes = [_]Class{ .{ .height = 9, .symbols = s[0..1] }, .{ .height = 4, .symbols = s[1..2] }, .{ .height = 1, .symbols = s[2..3] }, .{ .height = 8, .symbols = s[3..4] } };
    const runs = [_]u32{ 0, 4 };
    for ([_]BitmapMode{ .mmr, .raw }) |mode| {
        const good = try huffmanDictionary(a, .{ .mode = mode }, &classes, &runs, 4, &.{});
        const page = try pageInfo(a, 80, 40, 0);
        // As it is, it decodes (to a page with nothing on it).
        _ = try jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 0, 1, "", good) }), 80, 40, .{});
        // A flag that Huffman coding does not have (the template), and one of aggregation only.
        for ([_]u8{ 0x04, 0x10 }) |bit| {
            const bad = try a.dupe(u8, good);
            bad[(if (bit == 0x04) @as(usize, 0) else 0)] |= bit;
            try refuses(a, &.{ page, try segment(a, 1, 0, 1, "", bad) }, 80, 40, error.BadData);
        }
        // More exported than there are; more symbols than the count says.
        var bad = try a.dupe(u8, good);
        bad[5] = 9;
        try refuses(a, &.{ page, try segment(a, 1, 0, 1, "", bad) }, 80, 40, error.BadData);
        // Exported more than 4 billion: refused before anything is made for them.
        bad = try a.dupe(u8, good);
        @memset(bad[2..6], 0xff);
        try refuses(a, &.{ page, try segment(a, 1, 0, 1, "", bad) }, 80, 40, error.BadData);
        // A table that nothing selects.
        try refuses(a, &.{ page, try tableSegment(a, 1, standard_data.tables[0]), try segment(a, 2, 0, 1, &.{1}, good) }, 80, 40, error.BadData);
        // Cut in the bitmaps.
        try refuses(a, &.{ page, try segment(a, 1, 0, 1, "", good[0 .. good.len - 6]) }, 80, 40, error.BadData);
    }
    // Aggregation: no instances, a symbol that is not made yet.
    var aggregate: Picture = undefined;
    const refined = try shape(a, 24, 16, 51);
    const tweak = try shape(a, 22, 15, 52);
    const page = try pageInfo(a, 80, 40, 0);
    for ([_][2]u32{ .{ 0, 3 }, .{ 1, 4 } }) |case| {
        const data = try huffmanAggregateDictionary(a, .{}, s, refined, 40, 20, tweak, &aggregate, case[0], case[1]);
        try refuses(a, &.{ page, try fourDictionary(a), try segment(a, 2, 0, 1, &.{1}, data) }, 80, 40, error.BadData);
    }
}

test "a height class with more symbols than the dictionary says is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pair = [_]Picture{ try shape(a, 5, 7, 61), try shape(a, 6, 7, 62) };
    const classes = [_]Class{.{ .height = 7, .symbols = &pair }};
    const page = try pageInfo(a, 80, 40, 0);
    // Two symbols, exported from 0 and 2: as sent it decodes; with the count of new symbols 1
    // it has one too many, though one export fits.
    const good = try huffmanDictionary(a, .{}, &classes, &.{ 0, 2 }, 2, &.{});
    _ = try jbig2.decode(a, "", try stream(a, &.{ page, try segment(a, 1, 0, 1, "", good) }), 80, 40, .{});
    const bad = try a.dupe(u8, try huffmanDictionary(a, .{}, &classes, &.{ 0, 1 }, 1, &.{}));
    bad[9] = 1;
    try refuses(a, &.{ page, try segment(a, 1, 0, 1, "", bad) }, 80, 40, error.BadData);
}

fn decodeHuffmanOnce(gpa: Allocator, globals: []const u8, data: []const u8) !void {
    gpa.free(try jbig2.decode(gpa, globals, data, 64, 56, .{}));
}

test "Huffman streams survive every allocation failing" {
    try testing.checkAllAllocationFailures(testing.allocator, decodeHuffmanOnce, .{ @as([]const u8, annex_h_huffman_globals), @as([]const u8, annex_h_page_1) });
    try testing.checkAllAllocationFailures(testing.allocator, decodeHuffmanOnce, .{ @as([]const u8, annex_h_huffman_globals), @as([]const u8, annex_h_page_2) });
}

test "changed Huffman streams are decoded or refused, without harm" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const keep = arena.allocator();
    // The datastream of annex H, and streams of the tests' own: sent tables, a symbol ID table by
    // runs, a dictionary by MMR, one of aggregates.
    var seeds: std.ArrayList([]const u8) = .empty;
    try seeds.append(keep, try stream(keep, &.{try keep.dupe(u8, annex_h_huffman_globals ++ annex_h_page_1)}));
    const sent = try huffmanText(keep, .{ .fs = 3, .ds = 3, .dt = 3 }, &.{ standard_data.tables[5], own_ds, own_dt_both_ways }, &.{ standard_data.tables[5], own_ds, own_dt_both_ways }, 0, 0, null);
    try seeds.append(keep, try stream(keep, sent));
    const s = try fourSymbols(keep);
    const classes = [_]Class{ .{ .height = 9, .symbols = s[0..1] }, .{ .height = 4, .symbols = s[1..2] }, .{ .height = 1, .symbols = s[2..3] }, .{ .height = 8, .symbols = s[3..4] } };
    var aggregate: Picture = undefined;
    const refined = try shape(keep, 24, 16, 51);
    const tweak = try shape(keep, 22, 15, 52);
    const page = try pageInfo(keep, 80, 40, 0);
    try seeds.append(keep, try stream(keep, &.{ page, try segment(keep, 1, 0, 1, "", try huffmanDictionary(keep, .{}, &classes, &.{ 0, 4 }, 4, &.{})) }));
    try seeds.append(keep, try stream(keep, &.{ page, try segment(keep, 1, 0, 1, "", try huffmanDictionary(keep, .{ .mode = .raw }, &classes, &.{ 0, 4 }, 4, &.{})) }));
    try seeds.append(keep, try stream(keep, &.{ page, try fourDictionary(keep), try segment(keep, 2, 0, 1, &.{1}, try huffmanAggregateDictionary(keep, .{}, s, refined, 40, 20, tweak, &aggregate, 1, 3)) }));

    var random = std.Random.DefaultPrng.init(0x7413);
    const r = random.random();
    const limits: jbig2.Limits = .{ .max_pixels = 1 << 18, .max_work = 1 << 20, .max_symbols = 1 << 10 };
    var work = std.heap.ArenaAllocator.init(testing.allocator);
    defer work.deinit();
    for (0..4000) |i| {
        _ = work.reset(.retain_capacity);
        const original = seeds.items[i % seeds.items.len];
        const data = try work.allocator().dupe(u8, original);
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const at = if (r.boolean()) r.uintLessThan(usize, @min(data.len, 120)) else r.uintLessThan(usize, data.len);
            data[at] = if (r.boolean()) r.int(u8) else data[at] ^ (@as(u8, 1) << r.int(u3));
        }
        const length = if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, data.len) else data.len;
        _ = jbig2.decode(work.allocator(), "", data[0..length], 80, 56, limits) catch {};
    }
}

// ---- halftones: pattern dictionaries and halftone regions (decision 0019, step C) -----------

/// Adds the bits of `picture` in the generic coding of `template`, where the first adaptive pixel
/// may be elsewhere than table 5 puts it, and pixels that `skip` marks are not coded.
fn putGenericWith(e: *Encoder, states: []arith.State, picture: Picture, template: u2, first: ?[2]i64, skip: ?Picture) !void {
    for (0..picture.height) |y| for (0..picture.width) |x| {
        if (skip) |mask| if (mask.get(@intCast(x), @intCast(y)) == 1) {
            try testing.expectEqual(@as(u8, 0), picture.pixels[y * picture.width + x]);
            continue;
        };
        var context: u16 = 0;
        for (layouts[template]) |spot| {
            const offset: [2]i64 = switch (spot) {
                .fixed => |o| .{ o[0], o[1] },
                .adaptive => |i| if (i == 0 and first != null) first.? else .{ nominal[template][i][0], nominal[template][i][1] },
            };
            context = (context << 1) | picture.get(@as(i64, @intCast(x)) + offset[0], @as(i64, @intCast(y)) + offset[1]);
        }
        try e.encode(&states[context], picture.get(@intCast(x), @intCast(y)));
    };
}

const DictionaryKind = union(enum) { arithmetic: u2, mmr, mmr_without_end };

/// The data of a pattern dictionary segment of `patterns`, which are all of one size.
fn patternData(a: Allocator, kind: DictionaryKind, patterns: []const Picture) ![]const u8 {
    const width = patterns[0].width;
    const height = patterns[0].height;
    const sheet: Picture = .{ .width = @intCast(width * patterns.len), .height = height, .pixels = try a.alloc(u8, width * patterns.len * height) };
    for (patterns, 0..) |one, i| for (0..height) |y| @memcpy(sheet.pixels[y * sheet.width + i * width ..][0..width], one.pixels[y * width ..][0..width]);
    var out: std.ArrayList(u8) = .empty;
    const flags: u8 = switch (kind) {
        .arithmetic => |template| @as(u8, template) << 1,
        else => 1,
    };
    try out.appendSlice(a, &.{ flags, @intCast(width), @intCast(height) });
    try int(a, &out, u32, @intCast(patterns.len - 1));
    switch (kind) {
        .arithmetic => |template| {
            var e = try Encoder.init(a);
            const states = try a.alloc(arith.State, 1 << 16);
            @memset(states, 0);
            try putGenericWith(&e, states, sheet, template, .{ -@as(i64, width), 0 }, null);
            try out.appendSlice(a, try e.finish());
        },
        .mmr => try out.appendSlice(a, try mmr(a, sheet, true)),
        .mmr_without_end => try out.appendSlice(a, try mmr(a, sheet, false)),
    }
    return out.items;
}

const Halftone = struct {
    /// The region.
    width: u32,
    height: u32,
    place: Place = .{},
    mmr: bool = false,
    template: u2 = 0,
    skip: bool = false,
    operator: u3 = 0,
    background: u1 = 0,
    grid_width: u32,
    grid_height: u32,
    x: i32 = 0,
    y: i32 = 0,
    step_x: u16,
    step_y: u16 = 0,
    /// Bit planes whose MMR coding lacks the end-of-block code.
    mmr_without_end: bool = false,
};

fn planesFor(count: usize) u8 {
    var n: u8 = 0;
    while ((@as(usize, 1) << @intCast(n)) < count) n += 1;
    return n;
}

fn cellAt(h: Halftone, ng: usize, mg: usize) [2]i64 {
    const g: i64 = @intCast(ng);
    const m: i64 = @intCast(mg);
    return .{
        (@as(i64, h.x) + m * h.step_y + g * h.step_x) >> 8,
        (@as(i64, h.y) + m * h.step_x - g * h.step_y) >> 8,
    };
}

/// The data of a halftone region segment with the gray values `gray` (row by row), and what it
/// must draw. A skipped cell has the value 0, which `gray` is changed to say.
fn halftoneData(a: Allocator, h: Halftone, patterns: []const Picture, gray: []u32, expected: *Picture) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_]u32{ h.width, h.height, h.place.x, h.place.y }) |v| try int(a, &out, u32, v);
    try out.append(a, h.place.operator);
    const flags: u8 = @as(u8, @intFromBool(h.mmr)) | @as(u8, h.template) << 1 | @as(u8, @intFromBool(h.skip)) << 3 | @as(u8, h.operator) << 4 | @as(u8, h.background) << 7;
    try out.append(a, flags);
    for ([_]u32{ h.grid_width, h.grid_height }) |v| try int(a, &out, u32, v);
    for ([_]i32{ h.x, h.y }) |v| try int(a, &out, i32, v);
    for ([_]u16{ h.step_x, h.step_y }) |v| try int(a, &out, u16, v);

    const pw: i64 = patterns[0].width;
    const ph: i64 = patterns[0].height;
    const mask: Picture = .{ .width = h.grid_width, .height = h.grid_height, .pixels = try a.alloc(u8, @as(usize, h.grid_width) * h.grid_height) };
    @memset(mask.pixels, 0);
    for (0..h.grid_height) |mg| for (0..h.grid_width) |ng| {
        const at = cellAt(h, ng, mg);
        if (h.skip and (at[0] + pw <= 0 or at[0] >= h.width or at[1] + ph <= 0 or at[1] >= h.height)) {
            mask.pixels[mg * h.grid_width + ng] = 1;
            gray[mg * h.grid_width + ng] = 0;
        }
    };
    const planes = planesFor(patterns.len);
    var e = try Encoder.init(a);
    const states = try a.alloc(arith.State, 1 << 16);
    @memset(states, 0);
    var j: u8 = planes;
    while (j > 0) {
        j -= 1;
        const plane: Picture = .{ .width = h.grid_width, .height = h.grid_height, .pixels = try a.alloc(u8, gray.len) };
        for (plane.pixels, gray) |*p, g| p.* = @intCast(((g >> @intCast(j)) ^ (if (j + 1 < planes) g >> @intCast(j + 1) else 0)) & 1);
        if (h.mmr) {
            try out.appendSlice(a, try mmr(a, plane, !h.mmr_without_end));
        } else {
            try putGenericWith(&e, states, plane, h.template, null, if (h.skip) mask else null);
        }
    }
    if (!h.mmr) try out.appendSlice(a, try e.finish());

    // What it draws, as 6.6.5.2 says.
    expected.* = .{ .width = h.width, .height = h.height, .pixels = try a.alloc(u8, @as(usize, h.width) * h.height) };
    @memset(expected.pixels, h.background);
    for (0..h.grid_height) |mg| for (0..h.grid_width) |ng| {
        const at = cellAt(h, ng, mg);
        const pattern = patterns[gray[mg * h.grid_width + ng]];
        for (0..pattern.height) |y| for (0..pattern.width) |x| {
            const px = at[0] + @as(i64, @intCast(x));
            const py = at[1] + @as(i64, @intCast(y));
            if (px < 0 or py < 0 or px >= h.width or py >= h.height) continue;
            const here = &expected.pixels[@intCast(py * h.width + px)];
            const over = pattern.pixels[y * pattern.width + x];
            here.* = switch (h.operator) {
                0 => here.* | over,
                1 => here.* & over,
                2 => here.* ^ over,
                3 => 1 ^ here.* ^ over,
                else => over,
            };
        };
    };
    return out.items;
}

fn expectHalftone(a: Allocator, kind: DictionaryKind, patterns: []const Picture, h: Halftone, gray: []u32) !void {
    var expected: Picture = undefined;
    const data = try halftoneData(a, h, patterns, gray, &expected);
    const bytes = try stream(a, &.{
        try pageInfo(a, h.width, h.height, 0),
        try segment(a, 1, 16, 1, "", try patternData(a, kind, patterns)),
        try segment(a, 2, 23, 1, &.{1}, data),
    });
    try expectImage(a, bytes, expected);
}

test "pattern dictionaries of every kind and size give the patterns that were coded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sizes = [_][3]u32{ .{ 4, 4, 16 }, .{ 130, 3, 3 }, .{ 255, 2, 2 }, .{ 1, 1, 2 }, .{ 7, 5, 1 }, .{ 9, 2, 5 } };
    const kinds = [_]DictionaryKind{ .{ .arithmetic = 0 }, .{ .arithmetic = 1 }, .{ .arithmetic = 2 }, .{ .arithmetic = 3 }, .mmr, .mmr_without_end };
    for (sizes, 0..) |size, n| for (kinds) |kind| {
        const patterns = try a.alloc(Picture, size[2]);
        for (patterns, 0..) |*p, i| p.* = try shape(a, size[0], size[1], @intCast(n * 100 + i));
        const gray = try a.alloc(u32, size[2]);
        for (gray, 0..) |*g, i| g.* = @intCast(i);
        try expectHalftone(a, kind, patterns, .{
            .width = size[0] * size[2],
            .height = size[1],
            .grid_width = size[2],
            .grid_height = 1,
            .step_x = @intCast(size[0] * 256),
        }, gray);
    };
}

fn randomGray(a: Allocator, count: usize, patterns: usize, seed: u64) ![]u32 {
    var random = std.Random.DefaultPrng.init(seed);
    const gray = try a.alloc(u32, count);
    for (gray) |*g| g.* = random.random().uintLessThan(u32, @intCast(patterns));
    return gray;
}

test "halftone regions: grids that are turned, offset, tighter than the patterns, and cut by the region" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Five patterns: three planes, of which the values reach only 4.
    var patterns: [5]Picture = undefined;
    for (&patterns, 0..) |*p, i| p.* = try shape(a, 6, 5, @intCast(70 + i));
    const grids = [_]Halftone{
        .{ .width = 50, .height = 36, .grid_width = 8, .grid_height = 7, .step_x = 6 * 256 },
        .{ .width = 50, .height = 36, .grid_width = 8, .grid_height = 7, .step_x = 4 * 256 },
        .{ .width = 50, .height = 36, .grid_width = 9, .grid_height = 8, .step_x = 1500, .step_y = 300, .x = 256 * 3, .y = 700 },
        .{ .width = 30, .height = 22, .grid_width = 9, .grid_height = 8, .step_x = 1300, .step_y = 450, .x = -700, .y = 5000 },
        .{ .width = 17, .height = 11, .grid_width = 12, .grid_height = 12, .step_x = 6 * 256, .x = -256 * 8, .y = -256 * 7 },
        .{ .width = 40, .height = 30, .grid_width = 20, .grid_height = 20, .step_x = 0x00FF, .step_y = 0xFFFF / 3 },
        // Cells that just touch the region: one pattern ends at its left edge, one starts at its right.
        .{ .width = 12, .height = 12, .grid_width = 5, .grid_height = 5, .step_x = 6 * 256, .x = -6 * 256 },
    };
    var seed: u64 = 1;
    for (grids) |grid| {
        for (0..5) |operator| {
            for ([_]u1{ 0, 1 }) |background| {
                var g = grid;
                g.operator = @intCast(operator);
                g.background = background;
                seed += 1;
                const gray = try randomGray(a, grid.grid_width * grid.grid_height, 5, seed);
                try expectHalftone(a, .{ .arithmetic = 0 }, &patterns, g, gray);
            }
        }
        // The templates, with skipping and without, and MMR.
        for (0..4) |template| for ([_]bool{ false, true }) |skipping| {
            var g = grid;
            g.template = @intCast(template);
            g.skip = skipping;
            seed += 1;
            const gray = try randomGray(a, grid.grid_width * grid.grid_height, 5, seed);
            try expectHalftone(a, .{ .arithmetic = @intCast(template) }, &patterns, g, gray);
        };
        var g = grid;
        g.mmr = true;
        seed += 1;
        try expectHalftone(a, .mmr, &patterns, g, try randomGray(a, grid.grid_width * grid.grid_height, 5, seed));
    }
}

test "halftone regions: one pattern needs no planes, and many patterns many" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 1, 2, 3, 4, 17, 64, 300 }) |count| {
        const patterns = try a.alloc(Picture, count);
        for (patterns, 0..) |*p, i| p.* = try shape(a, 3, 3, @intCast(900 + i));
        for ([_]bool{ false, true }) |as_mmr| {
            const gray = try randomGray(a, 12 * 9, count, count);
            try expectHalftone(a, .{ .arithmetic = 0 }, patterns, .{ .width = 36, .height = 27, .grid_width = 12, .grid_height = 9, .step_x = 3 * 256, .mmr = as_mmr }, gray);
        }
    }
}

/// The segments of a page with the patterns as a dictionary, and a halftone region from `data`.
fn halftoneParts(a: Allocator, dictionary: []const u8, data: []const u8, width: u32, height: u32) ![]const []const u8 {
    return a.dupe([]const u8, &.{
        try pageInfo(a, width, height, 0),
        try segment(a, 1, 16, 1, "", dictionary),
        try segment(a, 2, 23, 1, &.{1}, data),
    });
}

test "pattern dictionaries and halftone regions that break the rules are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var patterns: [4]Picture = undefined;
    for (&patterns, 0..) |*p, i| p.* = try shape(a, 4, 4, @intCast(40 + i));
    const dictionary = try patternData(a, .{ .arithmetic = 0 }, &patterns);
    const mmr_dictionary = try patternData(a, .mmr, &patterns);
    const h: Halftone = .{ .width = 16, .height = 8, .grid_width = 4, .grid_height = 2, .step_x = 1024 };
    var expected: Picture = undefined;
    const gray = try randomGray(a, 8, 4, 5);
    const data = try halftoneData(a, h, &patterns, gray, &expected);
    // As it is: it decodes.
    try expectImage(a, try stream(a, try halftoneParts(a, dictionary, data, 16, 8)), expected);

    // Pattern dictionaries: reserved flags, a pattern of no size, and cut data.
    for ([_]struct { usize, u8 }{ .{ 0, 0x08 }, .{ 0, 0x80 }, .{ 1, 0 }, .{ 2, 0 } }) |case| {
        const bad = try a.dupe(u8, dictionary);
        if (case[1] == 0) bad[case[0]] = 0 else bad[case[0]] |= case[1];
        try refuses(a, try halftoneParts(a, bad, data, 16, 8), 16, 8, error.BadData);
    }
    try refuses(a, try halftoneParts(a, dictionary[0..6], data, 16, 8), 16, 8, error.BadData);
    try refuses(a, try halftoneParts(a, mmr_dictionary[0 .. 7 + (mmr_dictionary.len - 7) / 2], data, 16, 8), 16, 8, error.BadData);
    // A dictionary that refers to another segment.
    try refuses(a, &.{ try pageInfo(a, 16, 8, 0), try segment(a, 1, 16, 1, "", dictionary), try segment(a, 2, 16, 1, &.{1}, dictionary) }, 16, 8, error.BadData);

    // Halftone regions: reserved operators, cut headers, the wrong number of dictionaries or a
    // segment that is none, and a segment of no page.
    for ([_]u8{ 5, 6, 7 }) |op| {
        const bad = try a.dupe(u8, data);
        bad[17] = (bad[17] & 0x8F) | op << 4;
        try refuses(a, try halftoneParts(a, dictionary, bad, 16, 8), 16, 8, error.BadData);
    }
    try refuses(a, try halftoneParts(a, dictionary, data[0..30], 16, 8), 16, 8, error.BadData);
    try refuses(a, &.{ try pageInfo(a, 16, 8, 0), try segment(a, 1, 16, 1, "", dictionary), try segment(a, 2, 23, 1, "", data) }, 16, 8, error.BadData);
    try refuses(a, &.{ try pageInfo(a, 16, 8, 0), try segment(a, 1, 16, 1, "", dictionary), try segment(a, 2, 16, 1, "", dictionary), try segment(a, 3, 23, 1, &.{ 1, 2 }, data) }, 16, 8, error.BadData);
    try refuses(a, &.{ try pageInfo(a, 16, 8, 0), try segment(a, 1, 23, 1, &.{0}, data) }, 16, 8, error.BadData);
    try refuses(a, &.{ try pageInfo(a, 16, 8, 0), try segment(a, 1, 16, 0, "", dictionary), try segment(a, 2, 23, 0, &.{1}, data) }, 16, 8, error.BadData);

    // A value that no pattern has: three patterns, and the value 3.
    const three = try patternData(a, .{ .arithmetic = 0 }, patterns[0..3]);
    var wild = try a.dupe(u32, &.{ 0, 1, 2, 3, 0, 1, 2, 3 });
    const wild_data = try halftoneData(a, h, &patterns, wild[0..], &expected);
    try refuses(a, try halftoneParts(a, three, wild_data, 16, 8), 16, 8, error.BadData);

    // MMR planes without their end-of-block codes cannot be told apart.
    var many = h;
    many.mmr = true;
    many.mmr_without_end = true;
    wild = try a.dupe(u32, &.{ 0, 1, 2, 3, 0, 1, 2, 3 });
    try refuses(a, try halftoneParts(a, dictionary, try halftoneData(a, many, &patterns, wild[0..], &expected), 16, 8), 16, 8, error.BadData);

    // Under MMR the template and skipping bits are not read.
    many.mmr_without_end = false;
    wild = try a.dupe(u32, &.{ 0, 1, 2, 3, 0, 1, 2, 3 });
    const kept = try a.dupe(u8, try halftoneData(a, many, &patterns, wild[0..], &expected));
    kept[17] |= 0x0E;
    try expectImage(a, try stream(a, try halftoneParts(a, dictionary, kept, 16, 8)), expected);
}

test "halftones are paid for, and cut at the limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var patterns: [4]Picture = undefined;
    for (&patterns, 0..) |*p, i| p.* = try shape(a, 4, 4, @intCast(40 + i));
    const dictionary = try patternData(a, .{ .arithmetic = 0 }, &patterns);
    const h: Halftone = .{ .width = 16, .height = 8, .grid_width = 4, .grid_height = 2, .step_x = 1024 };
    var expected: Picture = undefined;
    const data = try halftoneData(a, h, &patterns, try randomGray(a, 8, 4, 5), &expected);
    const page = try pageInfo(a, 16, 8, 0);
    const base = try leastWork(a, try stream(a, &.{page}), 16, 8);
    const with_dictionary = try leastWork(a, try stream(a, &.{ page, try segment(a, 1, 16, 1, "", dictionary) }), 16, 8);
    // The collective bitmap (16 by 4, four patterns) and the statistics of the template.
    try testing.expect(with_dictionary >= base + 16 * 4 + (1 << 16));
    const with_region = try leastWork(a, try stream(a, try halftoneParts(a, dictionary, data, 16, 8)), 16, 8);
    // The region, and two planes of 8 cells and the cells themselves, with their statistics.
    try testing.expect(with_region >= with_dictionary + 16 * 8 + 8 * 3 + (1 << 16));
    // Exactly: the region and its cells (3 per cell: two planes and the value), their statistics,
    // the drawing of the region on the page, and the item; the patterns, which fall outside the
    // region, are not drawn.
    var away = h;
    away.x = -256 * 100;
    away.y = -256 * 100;
    const data_away = try halftoneData(a, away, &patterns, try randomGray(a, 8, 4, 5), &expected);
    const outside = try leastWork(a, try stream(a, try halftoneParts(a, dictionary, data_away, 16, 8)), 16, 8);
    try testing.expectEqual(with_dictionary + 16 * 8 + 8 * 3 + 16 + (1 << 16) + 16 * 8, outside);
    // A dictionary alone is cut by the pixels it may have.
    // The page is smaller than the dictionary's 64 pixels, so that only the dictionary is cut.
    const only = try stream(a, &.{ try pageInfo(a, 4, 4, 0), try segment(a, 1, 16, 1, "", dictionary) });
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", only, 4, 4, .{ .max_pixels = 63 }));
    _ = try jbig2.decode(a, "", only, 4, 4, .{ .max_pixels = 64 });

    // Too many patterns, too large a collective bitmap, a region or a grid too large.
    const parts = try halftoneParts(a, dictionary, data, 16, 8);
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, parts), 16, 8, .{ .max_symbols = 3 }));
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, parts), 16, 8, .{ .max_pixels = 100 }));
    const big_region = try a.dupe(u8, data);
    std.mem.writeInt(u32, big_region[0..4], 60, .big);
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, try halftoneParts(a, dictionary, big_region, 16, 8)), 16, 8, .{ .max_pixels = 128 }));
    const big_grid = try a.dupe(u8, data);
    std.mem.writeInt(u32, big_grid[18..22], 200, .big);
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, try halftoneParts(a, dictionary, big_grid, 16, 8)), 16, 8, .{ .max_pixels = 128 }));
    // A grid whose cells together cost more than the work allowed.
    try testing.expectError(error.TooLarge, jbig2.decode(a, "", try stream(a, parts), 16, 8, .{ .max_work = with_region - 1 }));
}

test "an intermediate halftone region draws nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var patterns: [2]Picture = undefined;
    for (&patterns, 0..) |*p, i| p.* = try shape(a, 4, 4, @intCast(i));
    var expected: Picture = undefined;
    const h: Halftone = .{ .width = 8, .height = 4, .grid_width = 2, .grid_height = 1, .step_x = 1024 };
    const data = try halftoneData(a, h, &patterns, try randomGray(a, 2, 2, 1), &expected);
    const bytes = try stream(a, &.{
        try pageInfo(a, 8, 4, 0),
        try segment(a, 1, 16, 1, "", try patternData(a, .{ .arithmetic = 0 }, &patterns)),
        try segment(a, 2, 20, 1, &.{1}, data),
    });
    const blank: Picture = .{ .width = 8, .height = 4, .pixels = try a.alloc(u8, 32) };
    @memset(blank.pixels, 0);
    try expectImage(a, bytes, blank);
}

fn decodeHalftoneOnce(a: Allocator, bytes: []const u8) !void {
    a.free(try jbig2.decode(a, "", bytes, 16, 8, .{}));
}

fn halftoneSeeds(keep: Allocator) ![]const []const u8 {
    var patterns: [4]Picture = undefined;
    for (&patterns, 0..) |*p, i| p.* = try shape(keep, 4, 4, @intCast(40 + i));
    var expected: Picture = undefined;
    var out: std.ArrayList([]const u8) = .empty;
    for ([_]DictionaryKind{ .{ .arithmetic = 0 }, .{ .arithmetic = 2 }, .mmr }) |kind| {
        var h: Halftone = .{ .width = 16, .height = 8, .grid_width = 4, .grid_height = 2, .step_x = 1024, .skip = kind != .mmr, .mmr = kind == .mmr };
        if (kind == .arithmetic) h.template = kind.arithmetic;
        const data = try halftoneData(keep, h, &patterns, try randomGray(keep, 8, 4, 3), &expected);
        try out.append(keep, try stream(keep, try halftoneParts(keep, try patternData(keep, kind, &patterns), data, 16, 8)));
    }
    return out.items;
}

test "halftone streams survive every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (try halftoneSeeds(arena.allocator())) |bytes| try testing.checkAllAllocationFailures(testing.allocator, decodeHalftoneOnce, .{bytes});
}

test "changed halftone streams are decoded or refused, without harm" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const seeds = try halftoneSeeds(arena.allocator());
    var random = std.Random.DefaultPrng.init(0x4a11);
    const r = random.random();
    const limits: jbig2.Limits = .{ .max_pixels = 1 << 18, .max_work = 1 << 20, .max_symbols = 1 << 10 };
    var work = std.heap.ArenaAllocator.init(testing.allocator);
    defer work.deinit();
    for (0..4000) |i| {
        _ = work.reset(.retain_capacity);
        const data = try work.allocator().dupe(u8, seeds[i % seeds.len]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| {
            const at = r.uintLessThan(usize, data.len);
            data[at] = if (r.boolean()) r.int(u8) else data[at] ^ (@as(u8, 1) << r.int(u3));
        }
        const length = if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, data.len) else data.len;
        _ = jbig2.decode(work.allocator(), "", data[0..length], 16, 8, limits) catch {};
    }
}
