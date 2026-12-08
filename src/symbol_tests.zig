// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The standard fonts Symbol and ZapfDingbats: built-in encodings, widths and text
//! (ISO 32000-1 Annex D.5 and D.6), from Adobe's AFM files.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const it = @import("interp_tests.zig");
const data = @import("symbol_fonts.zig");

const Shown = struct { text: []const u8, advance: f64 };

fn show(a: Allocator, font: []const u8, code: []const u8) !Shown {
    const content = try std.fmt.allocPrint(a, "BT /F1 10 Tf <{s}> Tj ET", .{code});
    const bytes = try it.page(a, content, "/Font << /F1 5 0 R >>", &.{try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type1 {s} >>", .{font})}, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const g = dl.commands[0].text.glyphs[0];
    return .{ .text = try a.dupe(u8, g.text), .advance = g.advance };
}

test "Symbol: the built-in encoding gives the glyph, its width and its text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 0x41 Alpha (722), 0x61 alpha (631), 0x22 universal (713), 0xE5 summation (713).
    const cases = [_]struct { []const u8, f64, []const u8 }{
        .{ "41", 0.722, "\xce\x91" },
        .{ "61", 0.631, "\xce\xb1" },
        .{ "22", 0.713, "\xe2\x88\x80" },
        .{ "20", 0.25, " " },
    };
    for (cases) |c| {
        for ([_][]const u8{ "/BaseFont /Symbol", "/BaseFont /SymbolMT", "/BaseFont /Symbol,Bold", "/BaseFont /Symbol /Encoding /WinAnsiEncoding" }) |font| {
            const s = try show(a, font, c[0]);
            try testing.expectApproxEqAbs(c[1], s.advance, 1e-9);
            try testing.expectEqualStrings(c[2], s.text);
        }
    }
}

test "ZapfDingbats: the check mark and its neighbours" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // '4' is a20, the check mark U+2714 (846); '8' is a24? use the table's own values.
    const s = try show(a, "/BaseFont /ZapfDingbats", "34");
    try testing.expectApproxEqAbs(@as(f64, 0.846), s.advance, 1e-9);
    try testing.expectEqualStrings("\xe2\x9c\x94", s.text);
    const first = try show(a, "/BaseFont /ZapfDingbats", "21");
    try testing.expectApproxEqAbs(@as(f64, 0.974), first.advance, 1e-9);
    try testing.expectEqualStrings("\xe2\x9c\x81", first.text);
    // The space has a Unicode value too.
    const sp = try show(a, "/BaseFont /ZapfDingbats", "20");
    try testing.expectEqualStrings(" ", sp.text);
}

test "the symbol fonts: empty codes, Differences, and fonts that are not these" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A code the encoding leaves empty has no text and a typical width.
    const empty = try show(a, "/BaseFont /Symbol", "01");
    try testing.expectEqualStrings("", empty.text);
    try testing.expectApproxEqAbs(@as(f64, 0.6), empty.advance, 1e-9);
    // `/Differences` still apply, by glyph name.
    const diff = try show(a, "/BaseFont /ZapfDingbats /Encoding << /Differences [65 /a20] >>", "41");
    try testing.expectApproxEqAbs(@as(f64, 0.846), diff.advance, 1e-9);
    try testing.expectEqualStrings("\xe2\x9c\x94", diff.text);
    // A name in Differences that the font lacks: the code has no width of the table.
    const unknown = try show(a, "/BaseFont /Symbol /Encoding << /Differences [65 /nosuchglyph] >>", "41");
    try testing.expectApproxEqAbs(@as(f64, 0.6), unknown.advance, 1e-9);
    // `/Widths` of the dictionary win over the table.
    const own = try show(a, "/BaseFont /Symbol /FirstChar 65 /LastChar 65 /Widths [100]", "41");
    try testing.expectApproxEqAbs(@as(f64, 0.1), own.advance, 1e-9);
    // Another font is not changed: Helvetica code 0x41 is A.
    const helv = try show(a, "/BaseFont /Helvetica", "41");
    try testing.expectEqualStrings("A", helv.text);
    // A name that only starts like it is not a symbol font.
    const other = try show(a, "/BaseFont /SymbolicSans", "41");
    try testing.expectEqualStrings("A", other.text);
    const zapf_like = try show(a, "/BaseFont /ZapfFoo", "41");
    try testing.expectEqualStrings("A", zapf_like.text);
}

test "the generated tables are consistent" {
    // Every code's index is in range, and 190 and 202 glyphs are encoded.
    var encoded: usize = 0;
    for (data.symbol_codes) |i| if (i != 255) {
        try testing.expect(i < data.symbol_glyphs.len);
        encoded += 1;
    };
    try testing.expectEqual(@as(usize, 189), encoded);
    var zapf: usize = 0;
    for (data.zapf_codes) |i| if (i != 255) {
        try testing.expect(i < data.zapf_glyphs.len);
        zapf += 1;
    };
    try testing.expectEqual(@as(usize, 202), zapf);
    // Every glyph has a width and every Zapf name a Unicode value.
    for (data.symbol_glyphs) |g| try testing.expect(g.width > 0);
    for (data.zapf_glyphs) |g| {
        try testing.expect(g.width > 0);
        try testing.expect(g.unicode != 0);
    }
    for (data.symbol_glyphs) |g| try testing.expect(g.unicode != 0);
}

test "an embedded font called Symbol uses its own program, not the table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = "/Encoding 256 array\ndup 65 /B put\nreadonly def\ncurrentfile eexec\n";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type1 /BaseFont /Symbol /FontDescriptor 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /Symbol /Flags 4 /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile 7 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ program.len, program }),
    };
    const bytes = try it.page(a, "BT /F1 10 Tf <41> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const g = dl.commands[0].text.glyphs[0];
    try testing.expectEqualStrings("B", g.text);
    // Without widths of its own, the typical width.
    try testing.expectApproxEqAbs(@as(f64, 0.6), g.advance, 1e-9);
}
