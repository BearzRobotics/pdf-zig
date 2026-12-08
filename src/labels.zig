// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Page labels (ISO 32000-1 12.4.2): the numbering a viewer shows for the pages ("iv", "A-3"),
//! read from the catalog's `/PageLabels` number tree, and the text of each page's label
//! (decision 0016).

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const object = @import("object.zig");
const write = @import("write.zig");

const Document = document.Document;
const Object = object.Object;

pub const Style = enum {
    /// No number: the label is the prefix alone.
    none,
    decimal,
    roman_upper,
    roman_lower,
    alpha_upper,
    alpha_lower,

    /// The `/S` name of the style, or null for none.
    pub fn name(self: Style) ?[]const u8 {
        return switch (self) {
            .none => null,
            .decimal => "D",
            .roman_upper => "R",
            .roman_lower => "r",
            .alpha_upper => "A",
            .alpha_lower => "a",
        };
    }

    fn fromName(n: []const u8) Style {
        if (n.len != 1) return .none;
        return switch (n[0]) {
            'D' => .decimal,
            'R' => .roman_upper,
            'r' => .roman_lower,
            'A' => .alpha_upper,
            'a' => .alpha_lower,
            else => .none,
        };
    }
};

/// Labels from page `first_page` (0-based) on, until the next range.
pub const Range = struct {
    first_page: u32,
    style: Style = .decimal,
    /// UTF-8, put before the number.
    prefix: []const u8 = "",
    /// The number of the range's first page, 1 or more.
    start: u32 = 1,
};

/// The default labelling of a document without any: 1, 2, 3, and so on.
pub const default_range: Range = .{ .first_page = 0, .style = .decimal, .prefix = "", .start = 1 };

/// Most ranges that are read or written, and most nodes of the number tree that are visited.
pub const max_ranges = 100_000;
const max_depth = 8;

/// The largest number written in letters: `a` to `z`, `aa` to `zz`, and so on, up to 8 repeats.
const max_alpha = 26 * 8;

pub const Labels = struct {
    /// Sorted by `first_page`, which are all different, and the first is 0.
    ranges: []const Range,

    /// The range that page `page` (0-based) is in, its index, and the number the page has in it.
    pub const At = struct { index: usize, range: Range, number: u32 };

    pub fn at(self: Labels, page: usize) At {
        // The last range that starts at or before the page.
        var lo: usize = 0;
        var hi: usize = self.ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.ranges[mid].first_page <= page) lo = mid + 1 else hi = mid;
        }
        const index = if (lo == 0) 0 else lo - 1;
        const range = self.ranges[index];
        const offset: u64 = page -| range.first_page;
        const number: u32 = @intCast(@min(@as(u64, range.start) + offset, std.math.maxInt(u32)));
        return .{ .index = index, .range = range, .number = number };
    }

    /// The label of page `page` (0-based) as UTF-8, allocated from `a`.
    pub fn label(self: Labels, a: Allocator, page: usize) Allocator.Error![]u8 {
        const where = self.at(page);
        return format(a, where.range.style, where.range.prefix, where.number);
    }
};

/// `prefix` and `number` written in `style`. A number that the style cannot write (a Roman numeral
/// of 4000 or more, letters past 8 repeats) is written in decimal.
pub fn format(a: Allocator, style: Style, prefix: []const u8, number: u32) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, prefix);
    switch (style) {
        .none => {},
        .decimal => try out.print(a, "{d}", .{number}),
        .roman_upper, .roman_lower => if (number >= 1 and number <= 3999) {
            const lower = style == .roman_lower;
            const symbols = [_]struct { u32, []const u8, []const u8 }{
                .{ 1000, "M", "m" }, .{ 900, "CM", "cm" }, .{ 500, "D", "d" }, .{ 400, "CD", "cd" },
                .{ 100, "C", "c" },  .{ 90, "XC", "xc" },  .{ 50, "L", "l" },  .{ 40, "XL", "xl" },
                .{ 10, "X", "x" },   .{ 9, "IX", "ix" },   .{ 5, "V", "v" },   .{ 4, "IV", "iv" },
                .{ 1, "I", "i" },
            };
            var n = number;
            for (symbols) |s| while (n >= s[0]) {
                try out.appendSlice(a, if (lower) s[2] else s[1]);
                n -= s[0];
            };
        } else try out.print(a, "{d}", .{number}),
        .alpha_upper, .alpha_lower => if (number >= 1 and number <= max_alpha) {
            const base: u8 = if (style == .alpha_lower) 'a' else 'A';
            // 1 to 26 are a to z, 27 to 52 are aa to zz, and so on (12.4.2).
            const letter: u8 = base + @as(u8, @intCast((number - 1) % 26));
            const repeats = (number - 1) / 26 + 1;
            try out.appendNTimes(a, letter, repeats);
        } else try out.print(a, "{d}", .{number}),
    }
    return out.toOwnedSlice(a);
}

/// The labels of `doc`, allocated from `a` (use an arena). A document without `/PageLabels`, or
/// with one that gives nothing usable, has the default labelling; if the tree does not start at page
/// 0 the default range is put in front. Entries that are not usable are skipped: a key that is not a
/// whole number of 0 or more, a value that is not a dictionary, a key twice (the first is kept). The
/// tree is read to at most `max_ranges` ranges and eight levels.
pub fn read(a: Allocator, doc: *Document) Allocator.Error!Labels {
    const cat = doc.catalog() orelse return defaultLabels(a);
    const root = doc.getDict(cat, "PageLabels") orelse return defaultLabels(a);
    var found: std.ArrayList(Range) = .empty;
    var left: usize = write.max_listed_bytes;
    var nodes: usize = 0;
    try walk(a, doc, root, 0, &found, &left, &nodes);
    if (found.items.len == 0) return defaultLabels(a);
    std.mem.sort(Range, found.items, {}, struct {
        fn less(_: void, x: Range, y: Range) bool {
            return x.first_page < y.first_page;
        }
    }.less);
    // The first of equal keys is kept (a stable order of the walk).
    var kept: std.ArrayList(Range) = .empty;
    if (found.items[0].first_page != 0) try kept.append(a, default_range);
    for (found.items) |r| {
        if (kept.items.len > 0 and kept.items[kept.items.len - 1].first_page == r.first_page) continue;
        try kept.append(a, r);
    }
    return .{ .ranges = kept.items };
}

fn defaultLabels(a: Allocator) Allocator.Error!Labels {
    const ranges = try a.alloc(Range, 1);
    ranges[0] = default_range;
    return .{ .ranges = ranges };
}

fn walk(a: Allocator, doc: *Document, node: object.Dict, depth: usize, out: *std.ArrayList(Range), left: *usize, nodes: *usize) Allocator.Error!void {
    nodes.* += 1;
    if (nodes.* > max_ranges or depth > max_depth) return;
    if (doc.getArray(node, "Nums")) |nums| {
        var i: usize = 0;
        while (i + 1 < nums.len) : (i += 2) {
            if (out.items.len >= max_ranges) return;
            const key = doc.resolve(nums[i]).asInt() orelse continue;
            if (key < 0 or key > std.math.maxInt(u32)) continue;
            const value = doc.resolve(nums[i + 1]).asDict() orelse continue;
            var range: Range = .{ .first_page = @intCast(key), .style = .none, .prefix = "", .start = 1 };
            if (doc.getName(value, "S")) |s| range.style = Style.fromName(s);
            if (doc.get(value, "P")) |p| if (p == .string) {
                range.prefix = try write.listedText(a, p.string, left);
            };
            if (doc.getInt(value, "St")) |st| {
                if (st >= 1 and st <= std.math.maxInt(u32)) range.start = @intCast(st);
            }
            try out.append(a, range);
        }
    }
    if (doc.getArray(node, "Kids")) |kids| for (kids) |kid| {
        const child = doc.resolve(kid).asDict() orelse continue;
        try walk(a, doc, child, depth + 1, out, left, nodes);
    };
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;
const tests = @import("interp_tests.zig");

fn fileWithLabels(a: Allocator, labels_dict: []const u8) ![]u8 {
    return tests.buildFile(a, &.{
        try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /PageLabels {s} >>", .{labels_dict}),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
    });
}

fn labelsOf(a: Allocator, labels_dict: []const u8) !Labels {
    const bytes = try fileWithLabels(a, labels_dict);
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    return read(a, &doc);
}

test "formats: decimal, Roman, letters, prefixes, and what a style cannot write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { Style, []const u8, u32, []const u8 };
    for ([_]Case{
        .{ .decimal, "", 1, "1" },
        .{ .decimal, "A-", 8, "A-8" },
        .{ .decimal, "", 4294967295, "4294967295" },
        .{ .none, "Cover", 5, "Cover" },
        .{ .none, "", 5, "" },
        .{ .roman_lower, "", 1, "i" },
        .{ .roman_lower, "", 4, "iv" },
        .{ .roman_lower, "", 9, "ix" },
        .{ .roman_upper, "", 14, "XIV" },
        .{ .roman_upper, "", 49, "XLIX" },
        .{ .roman_upper, "", 400, "CD" },
        .{ .roman_lower, "", 444, "cdxliv" },
        .{ .roman_upper, "", 1994, "MCMXCIV" },
        .{ .roman_upper, "", 3999, "MMMCMXCIX" },
        .{ .roman_upper, "", 4000, "4000" },
        .{ .roman_upper, "", 0, "0" },
        .{ .alpha_lower, "", 1, "a" },
        .{ .alpha_lower, "", 26, "z" },
        .{ .alpha_lower, "", 27, "aa" },
        .{ .alpha_lower, "", 52, "zz" },
        .{ .alpha_lower, "", 53, "aaa" },
        .{ .alpha_upper, "p", 28, "pBB" },
        .{ .alpha_upper, "", 208, "ZZZZZZZZ" },
        .{ .alpha_upper, "", 209, "209" },
        .{ .alpha_upper, "", 0, "0" },
    }) |c| {
        const got = try format(a, c[0], c[1], c[2]);
        try testing.expectEqualStrings(c[3], got);
    }
}

test "the ranges of a number tree give each page its label" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pages 0 to 2 in lower-case Roman, 3 to 5 decimal from 1, and 6 on "A-" from 8.
    const l = try labelsOf(a, "<< /Nums [0 << /S /r >> 3 << /S /D >> 6 << /S /D /P (A-) /St 8 >>] >>");
    try testing.expectEqual(@as(usize, 3), l.ranges.len);
    const want = [_][]const u8{ "i", "ii", "iii", "1", "2", "3", "A-8", "A-9", "A-10" };
    for (want, 0..) |w, page| try testing.expectEqualStrings(w, try l.label(a, page));
    const where = l.at(7);
    try testing.expectEqual(@as(usize, 2), where.index);
    try testing.expectEqual(@as(u32, 9), where.number);
}

test "no labels, or none that is usable, is the default numbering" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "<< >>", "<< /Nums [] >>", "<< /Nums [(x) << /S /D >>] >>", "<< /Nums [-1 << /S /r >>] >>", "<< /Nums [0 5] >>", "42", "(text)", "<< /Kids [] >>" }) |dict| {
        const l = try labelsOf(a, dict);
        try testing.expectEqual(@as(usize, 1), l.ranges.len);
        try testing.expectEqualStrings("1", try l.label(a, 0));
        try testing.expectEqualStrings("30", try l.label(a, 29));
    }
    // No /PageLabels at all.
    const bytes = try tests.buildFile(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1 1] >>" });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqualStrings("7", try (try read(a, &doc)).label(a, 6));
}

test "a tree that does not start at 0, with keys out of order, twice, or in /Kids" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The first key is 2: the default range is put in front.
    const late = try labelsOf(a, "<< /Nums [2 << /S /r >>] >>");
    try testing.expectEqual(@as(usize, 2), late.ranges.len);
    try testing.expectEqualStrings("1", try late.label(a, 0));
    try testing.expectEqualStrings("2", try late.label(a, 1));
    try testing.expectEqualStrings("i", try late.label(a, 2));
    // Out of order and repeated keys: sorted, and the first of a repeated key is kept.
    const messy = try labelsOf(a, "<< /Nums [5 << /S /a >> 0 << /S /D >> 5 << /S /A >>] >>");
    try testing.expectEqual(@as(usize, 2), messy.ranges.len);
    try testing.expectEqualStrings("a", try messy.label(a, 5));
    // A tree of /Kids, with /Limits that are not looked at.
    const kids = try labelsOf(a, "<< /Kids [<< /Limits [0 3] /Nums [0 << /S /R >>] >> << /Limits [4 9] /Nums [4 << /S /D /St 10 >>] >>] >>");
    try testing.expectEqualStrings("III", try kids.label(a, 2));
    try testing.expectEqualStrings("11", try kids.label(a, 5));
}

test "a range's start is 1 or more, and a prefix may be in UTF-16" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try labelsOf(a, "<< /Nums [0 << /S /D /St 0 >> 2 << /S /D /St -4 >> 4 << /P <FEFF00E9002D> /S /D /St 3 >> 6 << /P (x) >>] >>");
    try testing.expectEqualStrings("1", try l.label(a, 0));
    try testing.expectEqualStrings("1", try l.label(a, 2));
    try testing.expectEqualStrings("\xc3\xa9-3", try l.label(a, 4));
    // A range with no style is its prefix alone, for every page of it.
    try testing.expectEqualStrings("x", try l.label(a, 6));
    try testing.expectEqualStrings("x", try l.label(a, 100));
}

test "a deep or huge tree is cut off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Twelve levels of /Kids: the Nums below the ninth level are not read.
    var deep: std.ArrayList(u8) = .empty;
    for (0..12) |_| try deep.appendSlice(a, "<< /Kids [");
    try deep.appendSlice(a, "<< /Nums [0 << /S /r >>] >>");
    for (0..12) |_| try deep.appendSlice(a, "] >>");
    const cut = try labelsOf(a, deep.items);
    try testing.expectEqualStrings("1", try cut.label(a, 0));
    // Few enough levels is read.
    var shallow: std.ArrayList(u8) = .empty;
    for (0..3) |_| try shallow.appendSlice(a, "<< /Kids [");
    try shallow.appendSlice(a, "<< /Nums [0 << /S /r >>] >>");
    for (0..3) |_| try shallow.appendSlice(a, "] >>");
    try testing.expectEqualStrings("i", try (try labelsOf(a, shallow.items)).label(a, 0));
    // A cycle of /Kids ends at the depth limit.
    const looped = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /PageLabels 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1 1] >>",
        "<< /Kids [4 0 R] /Nums [0 << /S /R >>] >>",
    });
    var doc = try Document.open(testing.allocator, looped, .{});
    defer doc.deinit();
    const l = try read(a, &doc);
    try testing.expect(l.ranges.len >= 1 and l.ranges.len <= max_depth + 2);
    try testing.expectEqualStrings("I", try l.label(a, 0));
}

test "a page far past the last range keeps counting, and numbers do not overflow" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const l = try labelsOf(a, "<< /Nums [0 << /S /D /St 4294967290 >>] >>");
    try testing.expectEqualStrings("4294967290", try l.label(a, 0));
    try testing.expectEqualStrings("4294967295", try l.label(a, 5));
    // Past the largest number it stays there.
    try testing.expectEqualStrings("4294967295", try l.label(a, 50));
}

// ---- the builder ---------------------------------------------------------------------

const compose = @import("compose.zig");

fn written(a: Allocator, b: *const compose.Builder) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    return out.written();
}

/// A document of `n` blank pages with the given labels.
fn labelled(a: Allocator, n: usize, ranges: []const Range) ![]u8 {
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    for (0..n) |_| try b.addBlankPage(10, 10);
    if (ranges.len > 0) try b.setPageLabels(ranges);
    return written(a, &b);
}

fn labelTexts(a: Allocator, bytes: []const u8, n: usize) ![]const []const u8 {
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const l = try read(a, &doc);
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*slot, i| slot.* = try l.label(a, i);
    return out;
}

/// Whether the file's catalog has a `/PageLabels` entry (the catalog is in a compressed stream, so
/// the bytes cannot be searched).
fn hasTree(bytes: []const u8) !bool {
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const cat = doc.catalog() orelse return false;
    return cat.has("PageLabels");
}

fn expectTexts(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "labels written by the builder read back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ranges = [_]Range{
        .{ .first_page = 0, .style = .roman_lower },
        .{ .first_page = 3, .style = .decimal },
        .{ .first_page = 6, .style = .decimal, .prefix = "A-\xc3\xa9", .start = 8 },
        .{ .first_page = 8, .style = .none, .prefix = "Index" },
        .{ .first_page = 9, .style = .alpha_upper, .start = 27 },
    };
    const bytes = try labelled(a, 11, &ranges);
    try expectTexts(&.{ "i", "ii", "iii", "1", "2", "3", "A-\xc3\xa9" ++ "8", "A-\xc3\xa9" ++ "9", "Index", "AA", "BB" }, try labelTexts(a, bytes, 11));
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const l = try read(a, &doc);
    try testing.expectEqual(@as(usize, 5), l.ranges.len);
    try testing.expectEqual(Style.none, l.ranges[3].style);
    try testing.expectEqualStrings("Index", l.ranges[3].prefix);
    try testing.expectEqual(@as(u32, 27), l.ranges[4].start);
}

test "labels that do not start at page 0 get the default numbering first; none writes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try labelled(a, 4, &.{.{ .first_page = 2, .style = .roman_upper }});
    try expectTexts(&.{ "1", "2", "I", "II" }, try labelTexts(a, bytes, 4));
    // An empty list removes labels that were set.
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    try b.setPageLabels(&.{.{ .first_page = 0, .style = .roman_lower }});
    try b.setPageLabels(&.{});
    const plain = try written(a, &b);
    try testing.expect(!try hasTree(plain));
    try testing.expect(try hasTree(bytes));
}

test "labels that cannot be written are refused, and refusing changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    try b.setPageLabels(&.{.{ .first_page = 0, .style = .alpha_lower }});
    const bad = [_][]const Range{
        &.{ .{ .first_page = 3 }, .{ .first_page = 1 } },
        &.{ .{ .first_page = 3 }, .{ .first_page = 3 } },
        &.{.{ .first_page = 0, .start = 0 }},
        &.{.{ .first_page = 0, .prefix = "\xff\xfe" }},
    };
    for (bad) |ranges| try testing.expectError(error.BadValue, b.setPageLabels(ranges));
    const many = try a.alloc(Range, max_ranges + 1);
    for (many, 0..) |*r, i| r.* = .{ .first_page = @intCast(i) };
    try testing.expectError(error.BadValue, b.setPageLabels(many));
    // The earlier labels are still there.
    try expectTexts(&.{"a"}, try labelTexts(a, try written(a, &b), 1));
    // The most that is allowed is written.
    try b.setPageLabels(many[0..max_ranges]);
}

test "importing pages keeps their labels when asked, and not otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src_bytes = try labelled(a, 6, &.{ .{ .first_page = 0, .style = .roman_lower }, .{ .first_page = 3, .style = .decimal, .prefix = "p" } });
    var src = try Document.open(testing.allocator, src_bytes, .{});
    defer src.deinit();

    const Case = struct { []const usize, []const []const u8 };
    for ([_]Case{
        // Within one range, across two, reordered, one page, a repeated step.
        .{ &.{ 2, 3, 4 }, &.{ "iii", "p1", "p2" } },
        .{ &.{ 5, 4, 3 }, &.{ "p3", "p2", "p1" } },
        .{ &.{ 0, 1, 2, 3, 4, 5 }, &.{ "i", "ii", "iii", "p1", "p2", "p3" } },
        .{ &.{ 1, 3 }, &.{ "ii", "p1" } },
        .{ &.{4}, &.{"p2"} },
        .{ &.{ 0, 2, 4 }, &.{ "i", "iii", "p2" } },
    }) |c| {
        var b = compose.Builder.init(testing.allocator, .{});
        defer b.deinit();
        try b.importPages(&src, c[0], .{ .page_labels = true });
        try expectTexts(c[1], try labelTexts(a, try written(a, &b), c[0].len));
        // Not asked: the default numbering, and no tree.
        var plain = compose.Builder.init(testing.allocator, .{});
        defer plain.deinit();
        try plain.importPages(&src, c[0], .{});
        const bytes = try written(a, &plain);
        try testing.expect(!try hasTree(bytes));
    }
}

test "labels of several imports follow each other, and earlier labels are kept" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var labelled_src = try Document.open(testing.allocator, try labelled(a, 4, &.{.{ .first_page = 0, .style = .roman_upper, .start = 5 }}), .{});
    defer labelled_src.deinit();
    // A source with no labels: its pages keep their numbers.
    var bare_src = try Document.open(testing.allocator, try labelled(a, 5, &.{}), .{});
    defer bare_src.deinit();

    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    try b.setPageLabels(&.{.{ .first_page = 0, .style = .none, .prefix = "Cover" }});
    try b.importPages(&bare_src, &.{ 3, 4 }, .{ .page_labels = true });
    try b.importPages(&labelled_src, &.{ 1, 2 }, .{ .page_labels = true });
    // One more with labels not asked for: it continues the previous range, by the numbers.
    try b.importPages(&labelled_src, &.{3}, .{});
    try expectTexts(&.{ "Cover", "4", "5", "VI", "VII", "VIII" }, try labelTexts(a, try written(a, &b), 6));

    // A failed import leaves the labels as they were.
    const before = b.page_labels.len;
    try testing.expectError(error.NoSuchPage, b.importPages(&labelled_src, &.{ 0, 99 }, .{ .page_labels = true }));
    try testing.expectEqual(before, b.page_labels.len);
    try testing.expectEqual(@as(usize, 6), b.pageCount());
}

test "the labels of a source with a prefix and UTF-16 text carry intact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src = try Document.open(testing.allocator, try labelled(a, 3, &.{.{ .first_page = 0, .style = .decimal, .prefix = "\xe2\x82\xac" }}), .{});
    defer src.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&src, &.{ 2, 0 }, .{ .page_labels = true });
    // The scratch memory of the reading is gone: the prefixes were copied.
    try expectTexts(&.{ "\xe2\x82\xac" ++ "3", "\xe2\x82\xac" ++ "1" }, try labelTexts(a, try written(a, &b), 2));
}

test "styles are one letter, keys and starts are 32-bit numbers, and an odd /Nums is read as far as it goes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `/S /Decimal` is not `/S /D`: no number.
    const named = try labelsOf(a, "<< /Nums [0 << /S /Decimal /P (x) >>] >>");
    try testing.expectEqual(Style.none, named.ranges[0].style);
    try testing.expectEqualStrings("x", try named.label(a, 3));
    // A key or a start that does not fit 32 bits is not used.
    const big = try labelsOf(a, "<< /Nums [0 << /S /D >> 4294967296 << /S /r >> 4294967295 << /S /a >>] >>");
    try testing.expectEqual(@as(usize, 2), big.ranges.len);
    try testing.expectEqual(@as(u32, 4294967295), big.ranges[1].first_page);
    const start = try labelsOf(a, "<< /Nums [0 << /S /D /St 4294967296 >> 1 << /S /D /St 4294967295 >>] >>");
    try testing.expectEqual(@as(u32, 1), start.ranges[0].start);
    try testing.expectEqual(@as(u32, 4294967295), start.ranges[1].start);
    // A key with no value at the end.
    const odd = try labelsOf(a, "<< /Nums [0 << /S /r >> 5] >>");
    try testing.expectEqual(@as(usize, 1), odd.ranges.len);
    try testing.expectEqualStrings("ii", try odd.label(a, 1));
}

test "a tree with more nodes than the limit is read only as far as it goes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree: std.ArrayList(u8) = .empty;
    try tree.appendSlice(a, "<< /Kids [");
    for (0..max_ranges + 10) |_| try tree.appendSlice(a, "<< >> ");
    // This one comes after the limit: it is not read.
    try tree.appendSlice(a, "<< /Nums [0 << /S /r >>] >>] >>");
    const l = try labelsOf(a, tree.items);
    try testing.expectEqualStrings("1", try l.label(a, 0));
}

test "the tree the builder writes starts at page 0, and a range per page is not made for runs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try labelled(a, 4, &.{.{ .first_page = 2, .style = .roman_upper }});
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const tree = doc.getDict(doc.catalog().?, "PageLabels").?;
    const nums = doc.getArray(tree, "Nums").?;
    // The default range (0 and a dictionary) comes first, then the range at page 2.
    try testing.expectEqual(@as(usize, 4), nums.len);
    try testing.expectEqual(@as(i64, 0), doc.resolve(nums[0]).asInt().?);
    try testing.expectEqual(@as(i64, 2), doc.resolve(nums[2]).asInt().?);
    // One range for a run of pages that were in one range.
    var src = try Document.open(testing.allocator, try labelled(a, 6, &.{.{ .first_page = 0, .style = .roman_lower }}), .{});
    defer src.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&src, &.{ 0, 1, 2, 3, 4, 5 }, .{ .page_labels = true });
    try testing.expectEqual(@as(usize, 1), b.page_labels.len);
    // Pages that are one number apart, in ranges that are not the same: a range each.
    var two = try Document.open(testing.allocator, try labelled(a, 6, &.{ .{ .first_page = 0, .style = .roman_lower }, .{ .first_page = 3, .style = .decimal, .start = 4 } }), .{});
    defer two.deinit();
    var c = compose.Builder.init(testing.allocator, .{});
    defer c.deinit();
    try c.importPages(&two, &.{ 2, 3 }, .{ .page_labels = true });
    try expectTexts(&.{ "iii", "4" }, try labelTexts(a, try written(a, &c), 2));
    try testing.expectEqual(@as(usize, 2), c.page_labels.len);
}
