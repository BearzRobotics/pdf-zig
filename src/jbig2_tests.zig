// SPDX-License-Identifier: LGPL-2.0-or-later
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
                for ([_][]const [2]i8{ nominal[template], moved[0..nominal[template].len], others[0..nominal[template].len] }) |at| {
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
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 1)) }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 16)) }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try with(a, good, 17, 0x20)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", good[0..25]) }, error.BadData },
        // An adaptive pixel on the current one, after it, and below.
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 0, &.{ .{ 0, 0 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } }, coded)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 0, &.{ .{ 3, -1 }, .{ 1, 0 }, .{ 2, -2 }, .{ -2, -2 } }, coded)) }, error.BadData },
        .{ &.{ page, try segment(a, 1, 38, 1, "", try genericData(a, 8, 8, .{}, 6, &.{.{ -1, 1 }}, coded)) }, error.BadData },
        // Not built: other regions, dictionaries, tables, colour, and what is
        // reserved.
        .{ &.{ page, try segment(a, 1, 0, 1, "", "x") }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 6, 1, "", good) }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 36, 1, "", good) }, error.Unsupported },
        .{ &.{ page, try segment(a, 1, 53, 1, "", "x") }, error.Unsupported },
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

fn decodeOnce(gpa: Allocator, globals: []const u8, data: []const u8) !void {
    gpa.free(try jbig2.decode(gpa, globals, data, 157, 93, .{}));
}

test "decoding survives every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const globals = try segment(arena.allocator(), 7, 62, 0, "", "\x20\x00\x00\x00");
    try testing.checkAllAllocationFailures(testing.allocator, decodeOnce, .{ globals, @as([]const u8, @embedFile("jbig2/generic.jb2")) });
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
