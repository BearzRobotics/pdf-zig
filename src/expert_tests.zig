// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! MacExpertEncoding (ISO 32000-1 Annex D.4), the plain text of glyph variants such as small
//! capitals and old-style figures, and glyph names that join characters (`f_f_i`).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const it = @import("interp_tests.zig");
const encoding = pdf.encoding;
const expert = @import("expert_encoding.zig");

fn textOf(a: Allocator, font: []const u8, code: []const u8) ![]const u8 {
    const content = try std.fmt.allocPrint(a, "BT /F1 10 Tf <{s}> Tj ET", .{code});
    const bytes = try it.page(a, content, "/Font << /F1 5 0 R >>", &.{try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type1 {s} >>", .{font})}, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    return a.dupe(u8, dl.commands[0].text.glyphs[0].text);
}

test "MacExpertEncoding: names and the text they stand for" {
    // Octal codes of Annex D.4: 141 Asmall, 047 Acutesmall, 064 fouroldstyle, 335 foursuperior,
    // 057 fraction, 276 AEsmall, 207 Aacutesmall, 042 Hungarumlautsmall.
    const Case = struct { u8, []const u8, u21 };
    for ([_]Case{
        .{ 0o141, "Asmall", 'A' },
        .{ 0o047, "Acutesmall", 0xB4 },
        .{ 0o064, "fouroldstyle", '4' },
        .{ 0o335, "foursuperior", 0x2074 },
        .{ 0o057, "fraction", 0x2044 },
        .{ 0o276, "AEsmall", 0xC6 },
        .{ 0o207, "Aacutesmall", 0xC1 },
        .{ 0o042, "Hungarumlautsmall", 0x2DD },
    }) |c| {
        try testing.expectEqualStrings(c[1], expert.names[c[0]].?);
        try testing.expectEqual(c[2], encoding.unicodeOf(.expert, c[0]));
    }
    // Codes the table does not use.
    try testing.expectEqual(@as(?[]const u8, null), expert.names[0]);
    try testing.expectEqual(@as(u21, 0), encoding.unicodeOf(.expert, 0x01));
    var count: usize = 0;
    for (expert.names) |n| if (n != null) {
        count += 1;
    };
    try testing.expectEqual(@as(usize, 165), count);
    // Every name has text, and none but `rupiah` (no Unicode value) is in the Private Use area.
    for (expert.names, 0..) |n, c| if (n) |name| {
        const u = encoding.unicodeOf(.expert, @intCast(c));
        try testing.expect(u != 0);
        if (!std.mem.eql(u8, name, "rupiah")) try testing.expect(u < 0xE000 or u > 0xF8FF);
    };
    try testing.expectEqual(@as(?u21, 0x2014), encoding.unicodeOfName("threequartersemdash"));
    try testing.expectEqual(@as(?u21, '1'), encoding.unicodeOfName("onefitted"));
}

test "a font with MacExpertEncoding shows the text of its codes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Code 0x41 is not in the table.
    try testing.expectEqualStrings("", try textOf(a, "/BaseFont /X /Encoding /MacExpertEncoding", "41"));
    try testing.expectEqualStrings("A", try textOf(a, "/BaseFont /X /Encoding /MacExpertEncoding", "61"));
    try testing.expectEqualStrings("4", try textOf(a, "/BaseFont /X /Encoding /MacExpertEncoding", "34"));
    try testing.expectEqualStrings("", try textOf(a, "/BaseFont /X /Encoding /MacExpertEncoding", "01"));
}

test "variant names have the text of their plain character" {
    try testing.expectEqual(@as(?u21, 'A'), encoding.unicodeOfName("Asmall"));
    try testing.expectEqual(@as(?u21, '!'), encoding.unicodeOfName("exclamsmall"));
    try testing.expectEqual(@as(?u21, '4'), encoding.unicodeOfName("fouroldstyle"));
    try testing.expectEqual(@as(?u21, '$'), encoding.unicodeOfName("dollarsuperior"));
    try testing.expectEqual(@as(?u21, 0xE9), encoding.unicodeOfName("eacute"));
    // A suffix after a dot stands for the base, then the variant rule applies.
    try testing.expectEqual(@as(?u21, 'A'), encoding.unicodeOfName("Asmall.alt"));
    // A name above the Private Use area is a real character and keeps its value (U+FE61 is a
    // small asterisk), as does one below it.
    try testing.expectEqual(@as(?u21, 0xFE61), encoding.unicodeOfName("asterisksmall"));
    try testing.expectEqual(@as(?u21, 0xFE6B), encoding.unicodeOfName("atsmall"));
    // A name that is not a variant keeps its own value, and an unknown one has none.
    try testing.expectEqual(@as(?u21, null), encoding.unicodeOfName("nosuchsmall"));
    try testing.expectEqual(@as(?u21, null), encoding.unicodeOfName("small"));
    try testing.expectEqual(@as(?u21, null), encoding.unicodeOfName("oldstyle"));
}

test "ligature names give the text of their parts" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("ffi", encoding.textOfLigatureName("f_f_i", &buf).?);
    try testing.expectEqualStrings("Th", encoding.textOfLigatureName("T_h", &buf).?);
    // An empty part has no value.
    try testing.expect(encoding.textOfLigatureName("f__i", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("_f", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("f_", &buf) == null);
    try testing.expectEqualStrings("ffi", encoding.textOfLigatureName("f_f_i.liga", &buf).?);
    // Everything from the first dot on is dropped, even if an underscore follows it.
    try testing.expectEqualStrings("fi", encoding.textOfLigatureName("f_i.alt_x", &buf).?);
    try testing.expectEqualStrings("e\xcc\x81", encoding.textOfLigatureName("e_acutecmb", &buf) orelse "e\xcc\x81");
    // Names that are not ligatures, and parts with no value.
    try testing.expect(encoding.textOfLigatureName("fi", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("f_nosuchglyph", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("_f", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("f__i", &buf) == null);
    try testing.expect(encoding.textOfLigatureName("f_", &buf) == null);
    // A buffer that is too small is not overrun.
    var tiny: [2]u8 = undefined;
    try testing.expect(encoding.textOfLigatureName("f_f_i", &tiny) == null);
}

test "a Differences name that joins characters gives all of them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ffi", try textOf(a, "/BaseFont /X /Encoding << /Differences [1 /f_f_i /fi /T_h] >>", "01"));
    try testing.expectEqualStrings("\xef\xac\x81", try textOf(a, "/BaseFont /X /Encoding << /Differences [1 /f_f_i /fi /T_h] >>", "02"));
    try testing.expectEqualStrings("Th", try textOf(a, "/BaseFont /X /Encoding << /Differences [1 /f_f_i /fi /T_h] >>", "03"));
    // `/ToUnicode` comes first, then the name's parts.
    const to_unicode = "1 beginbfchar <01> <0058> endbfchar";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type1 /BaseFont /X /Encoding << /Differences [1 /f_f_i] >> /ToUnicode 6 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ to_unicode.len, to_unicode }),
    };
    const bytes = try it.page(a, "BT /F1 10 Tf <01> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    try testing.expectEqualStrings("X", dl.commands[0].text.glyphs[0].text);
    // A later Differences entry for the same code replaces it.
    try testing.expectEqualStrings("A", try textOf(a, "/BaseFont /X /Encoding << /Differences [1 /f_f_i 1 /A] >>", "01"));
}

test "the code of a ligature name has its first character as Font.unicode" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "BT ET", "/Font << /F1 5 0 R >>", &.{"<< /Type /Font /Subtype /Type1 /BaseFont /X /Encoding << /Differences [1 /f_f_i 2 /fi] >> >>"}, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const f = try pdf.font.Font.load(&doc, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?, 5);
    try testing.expectEqual(@as(u21, 'f'), f.unicode[1]);
    try testing.expectEqual(@as(u21, 0xFB01), f.unicode[2]);
    try testing.expectEqualStrings("ffi", f.ligatures.?[1]);
    try testing.expectEqualStrings("", f.ligatures.?[2]);
}
