// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The text of the glyphs of an embedded font program (decision 0020): programs the tests make,
//! and fonts in PDF files that have no `/ToUnicode`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const glyphs = @import("font_glyphs.zig");
const it = @import("interp_tests.zig");
const test_font = @import("test_font.zig");

const List = std.ArrayList(u8);

fn put(a: Allocator, out: *List, comptime T: type, v: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, v, .big);
    try out.appendSlice(a, &bytes);
}

const Table = struct { tag: *const [4]u8, data: []const u8 };

/// An sfnt with these tables.
fn sfntOf(a: Allocator, version: *const [4]u8, tables: []const Table) ![]u8 {
    var out: List = .empty;
    try out.appendSlice(a, version);
    try put(a, &out, u16, @intCast(tables.len));
    try out.appendNTimes(a, 0, 6);
    var offset: u32 = @intCast(12 + tables.len * 16);
    for (tables) |t| {
        try out.appendSlice(a, t.tag);
        try put(a, &out, u32, 0);
        try put(a, &out, u32, offset);
        try put(a, &out, u32, @intCast(t.data.len));
        offset += @intCast((t.data.len + 3) / 4 * 4);
    }
    for (tables) |t| {
        try out.appendSlice(a, t.data);
        while (out.items.len % 4 != 0) try out.append(a, 0);
    }
    return out.items;
}

fn maxp(a: Allocator, glyph_count: u16) ![]u8 {
    var out: List = .empty;
    try put(a, &out, u32, 0x00010000);
    try put(a, &out, u16, glyph_count);
    return out.items;
}

const Segment = struct {
    start: u16,
    end: u16,
    delta: i16 = 0,
    /// Glyphs, when the segment uses the glyph array.
    array: []const u16 = &.{},
};

/// A format 4 subtable.
fn format4(a: Allocator, segments: []const Segment) ![]u8 {
    var out: List = .empty;
    const count = segments.len + 1;
    try put(a, &out, u16, 4);
    try put(a, &out, u16, 0); // length, set below
    try put(a, &out, u16, 0);
    try put(a, &out, u16, @intCast(count * 2));
    try out.appendNTimes(a, 0, 6);
    for (segments) |s| try put(a, &out, u16, s.end);
    try put(a, &out, u16, 0xFFFF);
    try put(a, &out, u16, 0);
    for (segments) |s| try put(a, &out, u16, s.start);
    try put(a, &out, u16, 0xFFFF);
    for (segments) |s| try put(a, &out, i16, s.delta);
    try put(a, &out, i16, 1);
    // Offsets from each entry into the glyph array that follows all of them.
    var used: usize = 0;
    for (segments, 0..) |s, i| {
        if (s.array.len == 0) {
            try put(a, &out, u16, 0);
        } else {
            const remaining_entries = count - i;
            try put(a, &out, u16, @intCast((remaining_entries + used) * 2));
            used += s.array.len;
        }
    }
    try put(a, &out, u16, 0);
    for (segments) |s| for (s.array) |g| try put(a, &out, u16, g);
    std.mem.writeInt(u16, out.items[2..4], @intCast(out.items.len), .big);
    return out.items;
}

const Group = struct { start: u32, end: u32, glyph: u32 };

fn format12(a: Allocator, groups: []const Group) ![]u8 {
    var out: List = .empty;
    try put(a, &out, u16, 12);
    try put(a, &out, u16, 0);
    try put(a, &out, u32, @intCast(16 + groups.len * 12));
    try put(a, &out, u32, 0);
    try put(a, &out, u32, @intCast(groups.len));
    for (groups) |g| {
        try put(a, &out, u32, g.start);
        try put(a, &out, u32, g.end);
        try put(a, &out, u32, g.glyph);
    }
    return out.items;
}

const Record = struct { platform: u16, encoding: u16, sub: []const u8 };

fn cmapOf(a: Allocator, records: []const Record) ![]u8 {
    var out: List = .empty;
    try put(a, &out, u16, 0);
    try put(a, &out, u16, @intCast(records.len));
    var offset: u32 = @intCast(4 + records.len * 8);
    for (records) |r| {
        try put(a, &out, u16, r.platform);
        try put(a, &out, u16, r.encoding);
        try put(a, &out, u32, offset);
        offset += @intCast(r.sub.len);
    }
    for (records) |r| try out.appendSlice(a, r.sub);
    return out.items;
}

/// `post` format 2: glyph `i` has the name `names[i]`; "#36" is the standard name of that index
/// (here "A"), and null is index 3 ("space").
fn postOf(a: Allocator, names: []const ?[]const u8) ![]u8 {
    var out: List = .empty;
    try put(a, &out, u32, 0x00020000);
    try out.appendNTimes(a, 0, 28);
    try put(a, &out, u16, @intCast(names.len));
    var next: u16 = 258;
    for (names) |n| {
        if (n == null) {
            try put(a, &out, u16, 3);
        } else if (n.?[0] == '#') {
            try put(a, &out, u16, try std.fmt.parseInt(u16, n.?[1..], 10));
        } else {
            try put(a, &out, u16, next);
            next += 1;
        }
    }
    for (names) |n| if (n) |name| if (name[0] != '#') {
        try out.append(a, @intCast(name.len));
        try out.appendSlice(a, name);
    };
    return out.items;
}

fn expectTexts(got: []const []const u8, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| try testing.expectEqualStrings(e, g);
}

test "format 4: segments, deltas and the glyph array give each glyph its character" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try format4(a, &.{
        .{ .start = 'A', .end = 'C', .delta = -64 }, // A B C: glyphs 1 2 3
        .{ .start = 0xE9, .end = 0xEA, .array = &.{ 5, 0 } }, // é: glyph 5; ê has glyph 0
    });
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 6) },
    });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "A", "B", "C", "", "é" });
}

test "several characters for one glyph: the lowest that is not private use or a control" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try format4(a, &.{
        .{ .start = 0x01, .end = 0x01, .delta = 0 }, // control: glyph 1
        .{ .start = 'B', .end = 'B', .delta = -65 }, // B: glyph 1
        .{ .start = 0x00A0, .end = 0x00A0, .delta = -0x9F }, // no-break space: glyph 1
        .{ .start = 0xE000, .end = 0xE000, .delta = 2 -% @as(i16, @bitCast(@as(u16, 0xE000))) }, // private use: glyph 2
        .{ .start = 0xE001, .end = 0xE001, .delta = 3 -% @as(i16, @bitCast(@as(u16, 0xE001))) }, // glyph 3
        .{ .start = 'z', .end = 'z', .delta = 3 -% @as(i16, 'z') }, // z: glyph 3
    });
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 4) },
    });
    // Glyph 1: B (0x42) is lower than U+00A0, and the control is last. Glyph 2: only private use,
    // which is better than nothing. Glyph 3: z, not the private use.
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "B", "\u{E000}", "z" });
}

test "format 12 and the order of subtables: format 12 first, symbol and Macintosh not at all" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const twelve = try format12(a, &.{ .{ .start = 0x1F600, .end = 0x1F601, .glyph = 1 }, .{ .start = 'a', .end = 'b', .glyph = 3 } });
    const four = try format4(a, &.{.{ .start = 'a', .end = 'a', .delta = 1 - 'a' }}); // a: glyph 1
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{
            .{ .platform = 3, .encoding = 0, .sub = try format4(a, &.{.{ .start = 'x', .end = 'x', .delta = 2 -% 'x' }}) },
            .{ .platform = 1, .encoding = 0, .sub = try format4(a, &.{.{ .start = 'y', .end = 'y', .delta = 2 -% 'y' }}) },
            .{ .platform = 3, .encoding = 1, .sub = four },
            .{ .platform = 3, .encoding = 10, .sub = twelve },
        }) },
        .{ .tag = "maxp", .data = try maxp(a, 5) },
    });
    // Glyph 1 has U+0061 (format 4) and U+1F600 (format 12): the lower. Glyph 2 is U+1F601, and
    // not x or y. Glyphs 3 and 4 are a and b by format 12.
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "a", "\u{1F601}", "a", "b" });
    // Only symbol and Macintosh: nothing to say.
    const only = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 0, .sub = four }}) },
        .{ .tag = "maxp", .data = try maxp(a, 5) },
    });
    try testing.expect((try glyphs.unicodeOfGlyphs(a, only)) == null);
}

test "post names give the glyphs that the cmap leaves, by name, uniXXXX, uXXXX and ligature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try format4(a, &.{.{ .start = 'Q', .end = 'Q', .delta = 1 -% 'Q' }}); // Q: glyph 1
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 8) },
        .{ .tag = "post", .data = try postOf(a, &.{ ".notdef", "Zeta", "alpha", "uni0416", "u1F600", "f_f_i", "a.sc", "nosuchname" }) },
    });
    // Glyph 1 has a character, so its name (Zeta) is not read.
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "Q", "α", "Ж", "\u{1F600}", "ffi", "a", "" });
    // The Macintosh standard names by index (a font that has dropped its cmap often has these).
    const standard = try sfntOf(a, "\x00\x01\x00\x00", &.{ .{ .tag = "maxp", .data = try maxp(a, 6) }, .{ .tag = "post", .data = try postOf(a, &.{ "#0", null, "#36", "#68", "#192", "#257" }) } });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, standard)).?, &.{ "", " ", "A", "a", "\u{FB01}", "\u{0111}" });
    // Another version of the table: nothing.
    const version3 = try a.dupe(u8, try postOf(a, &.{ ".notdef", "alpha" }));
    std.mem.writeInt(u32, version3[0..4], 0x00030000, .big);
    const other = try sfntOf(a, "\x00\x01\x00\x00", &.{ .{ .tag = "maxp", .data = try maxp(a, 2) }, .{ .tag = "post", .data = version3 } });
    try testing.expect((try glyphs.unicodeOfGlyphs(a, other)) == null);
}

/// An INDEX of objects.
fn index(a: Allocator, objects: []const []const u8) ![]u8 {
    var out: List = .empty;
    try put(a, &out, u16, @intCast(objects.len));
    if (objects.len == 0) return out.items;
    try out.append(a, 2);
    var at: u16 = 1;
    try put(a, &out, u16, at);
    for (objects) |o| {
        at += @intCast(o.len);
        try put(a, &out, u16, at);
    }
    for (objects) |o| try out.appendSlice(a, o);
    return out.items;
}

fn dictInt(a: Allocator, out: *List, v: i32, op: []const u8) !void {
    try out.append(a, 29);
    try put(a, out, i32, v);
    try out.appendSlice(a, op);
}

const CffOptions = struct {
    /// Glyph names after `.notdef`; the charset lists them by custom string.
    names: []const []const u8,
    cid_keyed: bool = false,
    /// A charset of format 1 with one range (so the names must be consecutive strings).
    format1: bool = false,
    iso_adobe: bool = false,
    /// An escaped operator of the Top DICT that is not ROS (FontMatrix, 12 7).
    font_matrix: bool = false,
    /// The charset is the Expert one (offset 1).
    expert: bool = false,
};

fn cffOf(a: Allocator, o: CffOptions) ![]u8 {
    const count: u16 = @intCast(o.names.len + 1);
    var charset: List = .empty;
    if (!o.iso_adobe) {
        if (o.format1) {
            try charset.append(a, 1);
            try put(a, &charset, u16, 391);
            try charset.append(a, @intCast(o.names.len - 1));
        } else {
            try charset.append(a, 0);
            for (o.names, 0..) |_, i| try put(a, &charset, u16, @intCast(391 + i));
        }
    }
    const string_index = try index(a, o.names);
    const head = [_]u8{ 1, 0, 4, 2 };
    const name_index = try index(a, &.{"Test"});
    // The Top DICT has a fixed size: its operands are 5 bytes each.
    const top_size: usize = (if (o.cid_keyed) @as(usize, 3 * 5 + 2 + 12) else 12) + (if (o.font_matrix) @as(usize, 3) else 0);
    const top_index_size = 2 + 1 + 4 + top_size;
    const charset_at = head.len + name_index.len + top_index_size + string_index.len;
    const strings_at = charset_at + charset.items.len;
    var top: List = .empty;
    if (o.cid_keyed) {
        for ([_]i32{ 391, 392, 0 }) |v| {
            try top.append(a, 29);
            try put(a, &top, i32, v);
        }
        try top.appendSlice(a, &.{ 12, 30 });
    }
    if (o.font_matrix) {
        try top.append(a, 139);
        try top.appendSlice(a, &.{ 12, 7 });
    }
    try dictInt(a, &top, if (o.iso_adobe) 0 else if (o.expert) 1 else @intCast(charset_at), &.{15});
    try dictInt(a, &top, @intCast(strings_at), &.{17});
    std.debug.assert(top.items.len == top_size);
    const top_index = try index(a, &.{top.items});
    std.debug.assert(top_index.len == top_index_size);
    var objects: std.ArrayList([]const u8) = .empty;
    for (0..count) |_| try objects.append(a, "\x0e");
    const strings = try index(a, objects.items);
    return std.mem.concat(a, u8, &.{ &head, name_index, top_index, string_index, charset.items, strings });
}

test "a name-keyed CFF program names its glyphs by its charset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try cffOf(a, .{ .names = &.{ "alpha", "uni0416", "f_i", "nosuch" } });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, program)).?, &.{ "", "α", "Ж", "fi", "" });
    // Format 1: ranges of consecutive strings.
    const ranged = try cffOf(a, .{ .names = &.{ "alpha", "beta", "gamma" }, .format1 = true });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, ranged)).?, &.{ "", "α", "β", "γ" });
    // ISOAdobe: glyph n is the standard string n (1 is space, 34 is A).
    const iso = try cffOf(a, .{ .names = &.{ "x", "x", "x" }, .iso_adobe = true });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, iso)).?, &.{ "", " ", "!", "\"" });
    // CID-keyed: glyphs have no names.
    try testing.expect((try glyphs.unicodeOfGlyphs(a, try cffOf(a, .{ .names = &.{ "alpha", "beta" }, .cid_keyed = true }))) == null);
}

test "an OpenType font: the cmap first, then the names of its CFF table; a CID-keyed CFF says nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cff = try cffOf(a, .{ .names = &.{ "alpha", "beta", "gamma" } });
    const sub = try format4(a, &.{.{ .start = 'Q', .end = 'Q', .delta = 2 -% 'Q' }}); // Q: glyph 2
    const font = try sfntOf(a, "OTTO", &.{
        .{ .tag = "CFF ", .data = cff },
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 4) },
    });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "α", "Q", "γ" });
    const cid = try sfntOf(a, "OTTO", &.{
        .{ .tag = "CFF ", .data = try cffOf(a, .{ .names = &.{ "alpha", "beta", "gamma" }, .cid_keyed = true }) },
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 4) },
    });
    try testing.expect((try glyphs.unicodeOfGlyphs(a, cid)) == null);
}

test "what is not a font program, or says nothing, gives null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "abc", "%!PS-AdobeFont-1.0", "\x00\x01\x00\x00", "OTTO\x00\x00", "ttcf\x00\x01\x00\x00" }) |data| {
        try testing.expect((try glyphs.unicodeOfGlyphs(a, data)) == null);
    }
    // No glyphs by maxp.
    const sub = try format4(a, &.{.{ .start = 'A', .end = 'A', .delta = 1 -% 'A' }});
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{.{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) }});
    try testing.expect((try glyphs.unicodeOfGlyphs(a, font)) == null);
}

test "damaged programs are read or refused, and always end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const keep = arena.allocator();
    const four = try format4(keep, &.{ .{ .start = 'A', .end = 'C', .delta = -64 }, .{ .start = 0xE9, .end = 0xEA, .array = &.{ 5, 0 } } });
    const twelve = try format12(keep, &.{.{ .start = 0x20, .end = 0x1000, .glyph = 1 }});
    const seeds = [_][]const u8{
        try sfntOf(keep, "\x00\x01\x00\x00", &.{
            .{ .tag = "cmap", .data = try cmapOf(keep, &.{ .{ .platform = 3, .encoding = 1, .sub = four }, .{ .platform = 3, .encoding = 10, .sub = twelve } }) },
            .{ .tag = "maxp", .data = try maxp(keep, 6) },
            .{ .tag = "post", .data = try postOf(keep, &.{ ".notdef", "Zeta", "alpha", "uni0416", "u1F600", "f_f_i" }) },
        }),
        try cffOf(keep, .{ .names = &.{ "alpha", "uni0416", "f_i", "nosuch" } }),
        try sfntOf(keep, "OTTO", &.{ .{ .tag = "CFF ", .data = try cffOf(keep, .{ .names = &.{ "alpha", "beta" } }) }, .{ .tag = "maxp", .data = try maxp(keep, 3) } }),
    };
    var work = std.heap.ArenaAllocator.init(testing.allocator);
    defer work.deinit();
    // Every prefix, and one byte changed at every place.
    for (seeds) |seed| {
        for (0..seed.len) |n| {
            _ = work.reset(.retain_capacity);
            _ = try glyphs.unicodeOfGlyphs(work.allocator(), seed[0..n]);
        }
        const copy = try keep.dupe(u8, seed);
        for (0..seed.len) |at| {
            _ = work.reset(.retain_capacity);
            const was = copy[at];
            for ([_]u8{ 0, 0xFF, was ^ 0x80 }) |v| {
                copy[at] = v;
                _ = try glyphs.unicodeOfGlyphs(work.allocator(), copy);
            }
            copy[at] = was;
        }
    }
    var random = std.Random.DefaultPrng.init(0x61795);
    const r = random.random();
    for (0..3000) |i| {
        _ = work.reset(.retain_capacity);
        const copy = try work.allocator().dupe(u8, seeds[i % seeds.len]);
        for (0..1 + r.uintLessThan(usize, 4)) |_| copy[r.uintLessThan(usize, copy.len)] = r.int(u8);
        _ = try glyphs.unicodeOfGlyphs(work.allocator(), copy);
    }
}

test "every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const keep = arena.allocator();
    const four = try format4(keep, &.{.{ .start = 'A', .end = 'C', .delta = -64 }});
    const font = try sfntOf(keep, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(keep, &.{.{ .platform = 3, .encoding = 1, .sub = four }}) },
        .{ .tag = "maxp", .data = try maxp(keep, 6) },
        .{ .tag = "post", .data = try postOf(keep, &.{ ".notdef", "Zeta", "alpha", "uni0416", "u1F600", "f_f_i" }) },
    });
    const Run = struct {
        fn run(gpa: Allocator, data: []const u8) !void {
            // The program is read into an arena, as the font is.
            var reading = std.heap.ArenaAllocator.init(gpa);
            defer reading.deinit();
            _ = try glyphs.unicodeOfGlyphs(reading.allocator(), data);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{font});
}

/// The texts of the glyphs shown by `shown` (hex) in a composite font over the TrueType font
/// `program`, with the extra entries of the CIDFont, of the Type 0 font, and a stream for object 9.
fn shownTexts(a: Allocator, program: []const u8, cid_extra: []const u8, font_extra: []const u8, shown: []const u8, other: ?[]const u8) ![]const []const u8 {
    const objects = [_][]const u8{
        try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding /Identity-H /DescendantFonts [6 0 R] {s} >>", .{font_extra}),
        try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 1000 /FontDescriptor 7 0 R {s} >>", .{cid_extra}),
        "<< /Type /FontDescriptor /FontName /Fake /Flags 4 /FontFile2 8 0 R /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ program.len, program }),
        if (other) |o| try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ o.len, o }) else "null",
    };
    const content = try std.fmt.allocPrint(a, "BT /F1 10 Tf 10 50 Td <{s}> Tj ET", .{shown});
    const bytes = try it.page(a, content, "/Font << /F1 5 0 R >>", &objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const run = dl.commands[0].text;
    const out = try a.alloc([]const u8, run.glyphs.len);
    for (out, run.glyphs) |*t, g| t.* = try a.dupe(u8, g.text);
    return out;
}

test "an Identity-H font without ToUnicode has the text of its TrueType program's cmap" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try test_font.make(a, .{ .format12 = true });
    // Glyphs 1 to 4 are A to D, 6 is é, 5 has no character, 7 is U+1F600.
    try expectTexts(try shownTexts(a, program, "", "", "0001000200030004000600050007", null), &.{ "A", "B", "C", "D", "é", "", "\u{1F600}" });
    // The same program with only a format 4 map: no U+1F600.
    const four = try test_font.make(a, .{});
    try expectTexts(try shownTexts(a, four, "", "", "00010007", null), &.{ "A", "" });
}

test "the CIDToGIDMap turns CIDs into glyphs before their text is found" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try test_font.make(a, .{});
    // CID 0 to 3: glyphs 0, 4, 2, 6.
    const map = "\x00\x00\x00\x04\x00\x02\x00\x06";
    try expectTexts(try shownTexts(a, program, "/CIDToGIDMap 9 0 R", "", "0001000200030000", map), &.{ "D", "B", "é", "" });
    // A CID past the map has no glyph.
    try expectTexts(try shownTexts(a, program, "/CIDToGIDMap 9 0 R", "", "0004", map), &.{""});
}

test "a ToUnicode map is used alone: what it leaves out is not filled from the program" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try test_font.make(a, .{});
    const to_unicode = "1 beginbfchar <0001> <0058> endbfchar";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding /Identity-H /DescendantFonts [6 0 R] /ToUnicode 9 0 R >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 1000 /FontDescriptor 7 0 R >>",
        "<< /Type /FontDescriptor /FontName /Fake /Flags 4 /FontFile2 8 0 R /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ program.len, program }),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ to_unicode.len, to_unicode }),
    };
    const bytes = try it.page(a, "BT /F1 10 Tf <00010002> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const run = dl.commands[0].text;
    try testing.expectEqualStrings("X", run.glyphs[0].text);
    try testing.expectEqualStrings("", run.glyphs[1].text);
}

test "a font program that says nothing, is not a font, or is Type 1, leaves the text empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectTexts(try shownTexts(a, "not a font", "", "", "00010002", null), &.{ "", "" });
    try expectTexts(try shownTexts(a, "%!PS-AdobeFont-1.0: X\n/FontName /X def\n", "", "", "0001", null), &.{""});
}

test "the rules of choosing a glyph's character: private use and controls are the last resort" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try format4(a, &.{
        // Glyph 1: U+E000 (private use) and U+F900; glyph 2: U+0085 (a control) and U+00C0;
        // glyph 3: a control and a private use only (the lower, the control... both poor).
        .{ .start = 0xE000, .end = 0xE000, .delta = 1 -% @as(i16, @bitCast(@as(u16, 0xE000))) },
        .{ .start = 0xF900, .end = 0xF900, .delta = 1 -% @as(i16, @bitCast(@as(u16, 0xF900))) },
        .{ .start = 0x85, .end = 0x85, .delta = 2 -% 0x85 },
        .{ .start = 0xC0, .end = 0xC0, .delta = 2 -% 0xC0 },
        // Glyph 0 is no glyph, whatever maps to it.
        .{ .start = 0x20, .end = 0x20, .delta = -0x20 },
    });
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 3) },
    });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "\u{F900}", "\u{C0}" });
}

test "the tags of an sfnt, and Unicode subtables of platform 0 but not the Macintosh one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const four = try format4(a, &.{.{ .start = 'A', .end = 'A', .delta = 1 -% 'A' }});
    for ([_][]const u8{ "true", "\x00\x01\x00\x00" }) |tag| {
        const font = try sfntOf(a, tag[0..4], &.{
            .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 0, .encoding = 3, .sub = four }}) },
            .{ .tag = "maxp", .data = try maxp(a, 2) },
        });
        try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "A" });
    }
    const mac = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 1, .encoding = 0, .sub = four }}) },
        .{ .tag = "maxp", .data = try maxp(a, 2) },
    });
    try testing.expect((try glyphs.unicodeOfGlyphs(a, mac)) == null);
}

test "format 4: an empty glyph-array entry is no glyph, the array is indexed by the character, and 0xFFFF ends it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sub = try format4(a, &.{
        // é, ê, ë have the array's 3, 0 and 4, plus the delta 1; the 0 is no glyph, not 0 + 1.
        .{ .start = 0xE9, .end = 0xEB, .delta = 1, .array = &.{ 3, 0, 4 } },
        // U+FFFF is the end of the table, not a character.
        .{ .start = 0xFFFF, .end = 0xFFFF, .delta = 2 -% @as(i16, -1) },
    });
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = sub }}) },
        .{ .tag = "maxp", .data = try maxp(a, 6) },
    });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "", "", "", "é", "ë" });
}

test "format 12: groups past the end of Unicode are cut, and the work is bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const make = struct {
        fn font(al: Allocator, groups: []const Group) ![]u8 {
            return sfntOf(al, "\x00\x01\x00\x00", &.{
                .{ .tag = "cmap", .data = try cmapOf(al, &.{.{ .platform = 3, .encoding = 10, .sub = try format12(al, groups) }}) },
                .{ .tag = "maxp", .data = try maxp(al, 4) },
            });
        }
    };
    // A group at the very end of 32 bits does not overflow or give a character.
    const high = try make.font(a, &.{ .{ .start = 0xFFFFFFF0, .end = 0xFFFFFFFF, .glyph = 1 }, .{ .start = 'A', .end = 'A', .glyph = 2 } });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, high)).?, &.{ "", "", "A", "" });
    // The budget of steps is spent by twenty groups that each walk the 65535 glyphs, so the group for A
    // after them is not read. (Glyph 2 keeps the control U+0002 that an early group gave it.)
    var groups: std.ArrayList(Group) = .empty;
    for (0..20) |_| try groups.append(a, .{ .start = 0, .end = 0x10FFFF, .glyph = 0 });
    try groups.append(a, .{ .start = 'A', .end = 'A', .glyph = 2 });
    const spent = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 10, .sub = try format12(a, groups.items) }}) },
        .{ .tag = "maxp", .data = try maxp(a, 65535) },
    });
    const got = (try glyphs.unicodeOfGlyphs(a, spent)).?;
    try testing.expectEqualStrings("\u{2}", got[2]);
}

test "format 4: the work is bounded too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Twenty segments of 65534 codes each use up the budget; the segment for A after them is not read.
    var segments: std.ArrayList(Segment) = .empty;
    for (0..20) |_| try segments.append(a, .{ .start = 1, .end = 0xFFFE, .delta = 0 });
    try segments.append(a, .{ .start = 'A', .end = 'A', .delta = 2 -% 'A' });
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{
        .{ .tag = "cmap", .data = try cmapOf(a, &.{.{ .platform = 3, .encoding = 1, .sub = try format4(a, segments.items) }}) },
        .{ .tag = "maxp", .data = try maxp(a, 4) },
    });
    const got = (try glyphs.unicodeOfGlyphs(a, font)).?;
    try testing.expectEqualStrings("\u{2}", got[2]);
}

test "post: only as many names as the table counts, and the cmap's character is kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The table names 2 glyphs; the font has 4. Bytes after the indexes must not be read as indexes.
    const post = try postOf(a, &.{ ".notdef", "#36", "#68", "#68" });
    std.mem.writeInt(u16, post[32..34], 2, .big);
    const font = try sfntOf(a, "\x00\x01\x00\x00", &.{ .{ .tag = "maxp", .data = try maxp(a, 4) }, .{ .tag = "post", .data = post } });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, font)).?, &.{ "", "A", "", "" });
}

test "CFF: other escaped operators are not ROS, glyph 229 of ISOAdobe has no name, Expert charsets say nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const matrix = try cffOf(a, .{ .names = &.{ "alpha", "beta" }, .font_matrix = true });
    try expectTexts((try glyphs.unicodeOfGlyphs(a, matrix)).?, &.{ "", "α", "β" });
    try testing.expect((try glyphs.unicodeOfGlyphs(a, try cffOf(a, .{ .names = &.{ "alpha", "beta" }, .expert = true }))) == null);
    const names = try a.alloc([]const u8, 230);
    @memset(names, "x");
    const got = (try glyphs.unicodeOfGlyphs(a, try cffOf(a, .{ .names = names, .iso_adobe = true }))).?;
    try testing.expectEqualStrings("", got[229]);
    try testing.expectEqualStrings("~", got[95]);
}

test "a CIDToGIDMap that points past the glyphs, and a CID past them, give no text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = try test_font.make(a, .{});
    const map = "\x00\x00\x00\x01\x00\x64"; // CID 2 is glyph 100
    try expectTexts(try shownTexts(a, program, "/CIDToGIDMap 9 0 R", "", "00010002", map), &.{ "A", "" });
    try expectTexts(try shownTexts(a, program, "", "", "0009", null), &.{""});
}
