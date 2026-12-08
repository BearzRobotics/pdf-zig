// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The document information dictionary (ISO 32000-1 14.3.3): `read` gives its eight standard
//! entries as UTF-8, and `Info` is what `compose.Builder.setInfo` takes (decision 0016).
//! Custom keys and XMP metadata are not read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const write = @import("write.zig");

const Document = document.Document;

pub const Info = struct {
    /// UTF-8; empty ones are left out.
    title: []const u8 = "",
    author: []const u8 = "",
    subject: []const u8 = "",
    keywords: []const u8 = "",
    creator: []const u8 = "",
    producer: []const u8 = "",
    /// Dates as PDF writes them (7.9.4), such as `D:20261127120000Z`.
    created: []const u8 = "",
    modified: []const u8 = "",
};

/// The information of `doc`, allocated from `a` (use an arena). A key that is missing, not a
/// string, or too long reads as empty. Dates are text as stored: many files write them in
/// other forms than 7.9.4's (`isDate` says whether one is), and viewers show them. Trailing
/// NUL characters, which some writers add, are dropped. Never fails for a damaged document.
pub fn read(a: Allocator, doc: *Document) Allocator.Error!Info {
    const dict = doc.getDict(doc.trailer, "Info") orelse return .{};
    var left: usize = write.max_listed_bytes;
    var out: Info = .{};
    inline for (.{
        .{ "Title", "title", false },
        .{ "Author", "author", false },
        .{ "Subject", "subject", false },
        .{ "Keywords", "keywords", false },
        .{ "Creator", "creator", false },
        .{ "Producer", "producer", false },
        .{ "CreationDate", "created", true },
        .{ "ModDate", "modified", true },
    }) |field| {
        if (doc.get(dict, field[0])) |value| switch (value) {
            .string => |s| {
                const text = try write.listedText(a, s, &left);
                @field(out, field[1]) = std.mem.trimEnd(u8, text, "\x00");
            },
            else => {},
        };
    }
    return out;
}

/// Whether `s` is a PDF date (7.9.4): `D:YYYY`, then up to five more pairs of digits, then
/// optionally `Z`, `+` or `-` and the zone.
pub fn isDate(s: []const u8) bool {
    if (s.len < 6 or !std.mem.startsWith(u8, s, "D:")) return false;
    var i: usize = 2;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    const digits = i - 2;
    if (digits < 4 or digits > 14 or digits % 2 != 0) return false;
    if (i == s.len) return true;
    if (s[i] != 'Z' and s[i] != '+' and s[i] != '-') return false;
    for (s[i + 1 ..]) |c| if (!std.ascii.isDigit(c) and c != '\'') return false;
    return true;
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;
const compose = @import("compose.zig");
const tests = @import("interp_tests.zig");

/// A one-page file whose trailer has `/Info` pointing at object 4, which is `info`.
fn fileWithInfo(a: Allocator, info: []const u8) ![]u8 {
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        info,
    });
    const at = std.mem.indexOf(u8, bytes, "/Root 1 0 R") orelse unreachable;
    return std.mem.concat(a, u8, &.{ bytes[0..at], "/Root 1 0 R /Info 4 0 R", bytes[at + "/Root 1 0 R".len ..] });
}

test "the information is read as UTF-8, from either text encoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fileWithInfo(a, "<< /Title <FEFF00480069002000E9> /Author (Caf\\351) /Subject (plain) /Keywords <EFBBBF6B6579> /Creator (C) /Producer (P) /CreationDate (D:20261127120000Z) /ModDate (D:2026) >>");
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const info = try read(a, &doc);
    try testing.expectEqualStrings("Hi \xc3\xa9", info.title);
    try testing.expectEqualStrings("Caf\xc3\xa9", info.author);
    try testing.expectEqualStrings("plain", info.subject);
    try testing.expectEqualStrings("key", info.keywords);
    try testing.expectEqualStrings("C", info.creator);
    try testing.expectEqualStrings("P", info.producer);
    try testing.expectEqualStrings("D:20261127120000Z", info.created);
    try testing.expectEqualStrings("D:2026", info.modified);
}

test "missing, mistyped and damaged information reads as empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty: Info = .{};
    for ([_][]const u8{
        "<< >>",
        "42",
        "(not a dictionary)",
        "<< /Title 5 /Author /Name /Subject [(a)] /Keywords << >> /Creator null /Producer true >>",
        "<< /Title () /Author <FEFF> >>",
    }) |info_text| {
        const bytes = try fileWithInfo(a, info_text);
        var doc = try Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const info = try read(a, &doc);
        try testing.expectEqualDeep(empty, info);
    }
    // No /Info in the trailer at all.
    const plain = try tests.buildFile(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1 1] >>" });
    var doc = try Document.open(testing.allocator, plain, .{});
    defer doc.deinit();
    try testing.expectEqualDeep(empty, try read(a, &doc));
}

test "what the builder writes reads back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(100, 100);
    const want: Info = .{ .title = "T\xc3\xa4st \xe2\x82\xac", .author = "A", .subject = "S", .keywords = "k1, k2", .creator = "C", .producer = "P", .created = "D:20261127120000Z", .modified = "D:20261128" };
    try b.setInfo(want);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try b.write(&out.writer);
    var doc = try Document.open(testing.allocator, out.written(), .{});
    defer doc.deinit();
    try testing.expectEqualDeep(want, try read(a, &doc));
}

fn written(a: Allocator, b: *const compose.Builder) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    return out.written();
}

test "importing pages carries the information only when asked, and the first source wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try fileWithInfo(a, "<< /Title (First) /Author (Ann) >>");
    const two = try fileWithInfo(a, "<< /Title (Second) >>");
    var d1 = try Document.open(testing.allocator, one, .{});
    defer d1.deinit();
    var d2 = try Document.open(testing.allocator, two, .{});
    defer d2.deinit();

    // Not asked: nothing.
    var plain = compose.Builder.init(testing.allocator, .{});
    defer plain.deinit();
    try plain.importPages(&d1, &.{0}, .{});
    var doc = try Document.open(testing.allocator, try written(a, &plain), .{});
    try testing.expectEqualDeep(Info{}, try read(a, &doc));
    doc.deinit();

    // Asked: the first source's, and the second does not replace it.
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&d1, &.{0}, .{ .info = true });
    try b.importPages(&d2, &.{0}, .{ .info = true });
    var doc2 = try Document.open(testing.allocator, try written(a, &b), .{});
    defer doc2.deinit();
    const got = try read(a, &doc2);
    try testing.expectEqualStrings("First", got.title);
    try testing.expectEqualStrings("Ann", got.author);

    // Information the program set first is kept.
    var own = compose.Builder.init(testing.allocator, .{});
    defer own.deinit();
    try own.setInfo(.{ .title = "Mine" });
    try own.importPages(&d1, &.{0}, .{ .info = true });
    var doc3 = try Document.open(testing.allocator, try written(a, &own), .{});
    defer doc3.deinit();
    try testing.expectEqualStrings("Mine", (try read(a, &doc3)).title);
    try testing.expectEqualStrings("", (try read(a, &doc3)).author);

    // `setInfoFrom` replaces, and a source without information empties it.
    try own.setInfoFrom(&d2);
    var doc4 = try Document.open(testing.allocator, try written(a, &own), .{});
    defer doc4.deinit();
    try testing.expectEqualStrings("Second", (try read(a, &doc4)).title);
    const bare = try tests.buildFile(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 1 1] >>" });
    var d3 = try Document.open(testing.allocator, bare, .{});
    defer d3.deinit();
    try own.setInfoFrom(&d3);
    var doc5 = try Document.open(testing.allocator, try written(a, &own), .{});
    defer doc5.deinit();
    try testing.expectEqualDeep(Info{}, try read(a, &doc5));
}

test "a source with a bad date carries the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try fileWithInfo(a, "<< /Title (Keep) /CreationDate (last Tuesday) >>");
    var d = try Document.open(testing.allocator, src, .{});
    defer d.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&d, &.{0}, .{ .info = true });
    var out = try Document.open(testing.allocator, try written(a, &b), .{});
    defer out.deinit();
    const got = try read(a, &out);
    try testing.expectEqualStrings("Keep", got.title);
    try testing.expectEqualStrings("", got.created);
}

test "dates are read as stored, and isDate says whether they follow 7.9.4" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try fileWithInfo(a, "<< /CreationDate (Wed Feb 22 05:39:43 2006) /ModDate (D:20261127120000+01'00') >>");
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const info = try read(a, &doc);
    try testing.expectEqualStrings("Wed Feb 22 05:39:43 2006", info.created);
    try testing.expectEqualStrings("D:20261127120000+01'00'", info.modified);
    try testing.expect(!isDate(info.created));
    try testing.expect(isDate(info.modified));
    for ([_][]const u8{ "", "D:", "D:20", "D:2026", "D:202612", "D:20261127Z", "D:20261127120000-05'30'", "D:20261127120000+01'00" }) |s| {
        try testing.expectEqual(s.len >= 6 and !std.mem.eql(u8, s, "D:20"), isDate(s));
    }
    for ([_][]const u8{ "D:2026123", "D:20261127X", "2026", "D:20261127120000*", "D:202611271200001" }) |s| try testing.expect(!isDate(s));
    // Without the prefix, with too few digits before a zone, and with too many.
    for ([_][]const u8{ "xx202612", "20261127120000", "D:20+01'00'", "D:20Z0000", "D:202611271200001234", "D:20261127120000123456" }) |s| try testing.expect(!isDate(s));
}

test "UTF-16LE text with a byte order mark and trailing NULs are read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "Scan" in UTF-16LE, then a NUL; a title that is only the mark and a NUL; a pair in LE.
    const bytes = try fileWithInfo(a, "<< /Producer <FFFE5300630061006E000000> /Title <FFFE0000> /Author (Ann\\000) /Subject <FFFE3DD800DE> >>");
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const info = try read(a, &doc);
    try testing.expectEqualStrings("Scan", info.producer);
    try testing.expectEqualStrings("", info.title);
    try testing.expectEqualStrings("Ann", info.author);
    // U+1F600 as the pair D83D DE00.
    try testing.expectEqualStrings("\xf0\x9f\x98\x80", info.subject);
}

test "a source's odd dates and bad text are not carried, the rest is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try fileWithInfo(a, "<< /Title (Keep) /CreationDate (Mon Mar 12 18:28:07 2012) /ModDate (D:20261127) >>");
    const src2 = try fileWithInfo(a, "<< /Title (Keep) /CreationDate (D:20261127) /ModDate (yesterday) >>");
    var d2 = try Document.open(testing.allocator, src2, .{});
    defer d2.deinit();
    var b2 = compose.Builder.init(testing.allocator, .{});
    defer b2.deinit();
    try b2.addBlankPage(10, 10);
    try b2.setInfoFrom(&d2);
    var out2 = try Document.open(testing.allocator, try written(a, &b2), .{});
    defer out2.deinit();
    try testing.expectEqualStrings("D:20261127", (try read(a, &out2)).created);
    try testing.expectEqualStrings("", (try read(a, &out2)).modified);
    var d = try Document.open(testing.allocator, src, .{});
    defer d.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    try b.setInfoFrom(&d);
    var out = try Document.open(testing.allocator, try written(a, &b), .{});
    defer out.deinit();
    const got = try read(a, &out);
    try testing.expectEqualStrings("Keep", got.title);
    try testing.expectEqualStrings("", got.created);
    try testing.expectEqualStrings("D:20261127", got.modified);
}
