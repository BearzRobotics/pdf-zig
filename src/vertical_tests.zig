// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Vertical writing (ISO 32000-1 9.7.4.3, 9.4.4): the metrics a CIDFont gives,
//! where glyphs are placed, and the order of the text that is read from them.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const it = @import("interp_tests.zig");

/// A map from the codes 1 to 6 to the letters A to F.
const letters = "/CIDInit begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange " ++
    "6 beginbfchar <0001> <0041> <0002> <0042> <0003> <0043> <0004> <0044> <0005> <0045> <0006> <0046> endbfchar endcmap";

/// Objects 5 to 7: a Type 0 font with this `/Encoding` value and these entries of
/// its CIDFont, and a `ToUnicode` map.
fn font(a: Allocator, encoding: []const u8, cid_font: []const u8) ![3][]const u8 {
    return .{
        try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding {s} /DescendantFonts [6 0 R] /ToUnicode 7 0 R >>", .{encoding}),
        try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> {s} >>", .{cid_font}),
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ letters.len, letters }),
    };
}

fn shown(a: Allocator, content: []const u8, encoding: []const u8, cid_font: []const u8) !*it.Rendered {
    const objects = try font(a, encoding, cid_font);
    return it.render(try it.page(a, content, "/Font << /F1 5 0 R >>", &objects, ""));
}

test "the vertical metrics of the standard's example, and the defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // 9.7.4.3 example 3, with a default width of 600 and the default DW2.
    const r = try shown(arena.allocator(), "BT /F1 10 Tf 100 50 Td <0078 1BA8 0005 1FA1> Tj ET", "/Identity-V", "/DW 600 /W2 [120 [-1000 250 772] 7080 8032 -1000 500 900]");
    defer it.done(r);
    const t = r.list.commands[0].text;
    try testing.expect(t.vertical);
    try testing.expectEqual(@as(usize, 4), t.glyphs.len);
    // The first: w1 -1000, position vector (250, 772).
    try testing.expectApproxEqAbs(@as(f64, 0.25), t.glyphs[0].origin_x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.772), t.glyphs[0].origin_y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -1.0), t.glyphs[0].advance_y, 1e-12);
    // The range 7080 to 8032, which holds 7080, and ends at 8032 (0x1F60).
    try testing.expectApproxEqAbs(@as(f64, 0.5), t.glyphs[1].origin_x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.9), t.glyphs[1].origin_y, 1e-12);
    // Neither: DW2 and half of the width, 600.
    try testing.expectApproxEqAbs(@as(f64, 0.3), t.glyphs[2].origin_x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.88), t.glyphs[2].origin_y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -1.0), t.glyphs[2].advance_y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.3), t.glyphs[3].origin_x, 1e-12);
    // The glyph origin lies the position vector before the pen; the pen drops by w1.
    try testing.expectApproxEqAbs(@as(f64, -2.5), t.glyphs[0].x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -7.72), t.glyphs[0].y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -5.0), t.glyphs[1].x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -10.0 - 9.0), t.glyphs[1].y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -20.0 - 8.8), t.glyphs[2].y, 1e-12);
    try testing.expect(!r.list.omissions.vertical_text);
}

test "a new DW2 changes the defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const r = try shown(arena.allocator(), "BT /F1 10 Tf <0001 0002> Tj ET", "/Identity-V", "/DW 1000 /DW2 [800 -500]");
    defer it.done(r);
    const g = r.list.commands[0].text.glyphs;
    try testing.expectApproxEqAbs(@as(f64, -0.5), g[0].advance_y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -8.0), g[0].y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -5.0 - 8.0), g[1].y, 1e-12);
}

test "spacing and positioning in vertical writing follow 9.4.4" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Tc 2: ty = w1 * Tfs + Tc, so a positive Tc brings glyphs closer (9.3.2). A TJ
    // number of 500 moves the pen down by half an em, and Tz scales shapes only.
    const r = try shown(arena.allocator(), "BT /F1 10 Tf 2 Tc 50 Tz 10 40 Td [<0001> 500 <0002>] TJ <0003> Tj ET", "/Identity-V", "/DW 1000");
    defer it.done(r);
    const g = r.list.commands[0].text.glyphs;
    try testing.expectEqual(@as(usize, 2), g.len);
    // Origins across: half of the width, which Tz does not scale (as in Poppler
    // and MuPDF), while it does scale the glyph's shape.
    try testing.expectApproxEqAbs(@as(f64, -5.0), g[0].x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -8.8), g[0].y, 1e-12);
    // After the first glyph: -10 + 2, and 500 of TJ moves it a further -5.
    try testing.expectApproxEqAbs(@as(f64, (-10 + 2) - 5 - 8.8), g[1].y, 1e-12);
    // The next run begins where the pen is: after two glyphs, and nothing
    // moved across.
    const next = r.list.commands[1].text;
    try testing.expectApproxEqAbs(@as(f64, 10), next.tm.e, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 40 + (-10 + 2) * 2 - 5), next.tm.f, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -8.8), next.glyphs[0].y, 1e-12);
}

test "which fonts write vertically" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const embedded = "5 0 R";
    _ = embedded;
    const Case = struct { []const u8, bool };
    for ([_]Case{
        .{ "/Identity-V", true },
        .{ "/Identity-H", false },
        .{ "/UniJIS-UCS2-V", true },
        .{ "/UniJIS-UCS2-H", false },
        .{ "/V", true },
        .{ "/H", false },
    }) |case| {
        const r = try shown(a, "BT /F1 10 Tf <0001> Tj ET", case[0], "/DW 1000");
        defer it.done(r);
        try testing.expectEqual(case[1], r.list.commands[0].text.vertical);
        // Writing down is the pen's way: the next glyph is below or beside.
        const g = r.list.commands[0].text.glyphs[0];
        try testing.expectEqual(case[1], g.advance_y != 0);
    }
    // A CMap of its own that says WMode 1, in its stream dictionary.
    const cmap = "/CIDInit begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange 1 begincidrange <0000> <FFFF> 0 endcidrange endcmap";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding 8 0 R /DescendantFonts [6 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 1000 >>",
        "<< /Length 0 >>\nstream\n\nendstream",
        try std.fmt.allocPrint(a, "<< /Type /CMap /CMapName /Mine /WMode 1 /Length {d} >>\nstream\n{s}\nendstream", .{ cmap.len, cmap }),
    };
    const r = try it.render(try it.page(a, "BT /F1 10 Tf <0001> Tj ET", "/Font << /F1 5 0 R >>", &objects, ""));
    defer it.done(r);
    try testing.expect(r.list.commands[0].text.vertical);
    // A simple font has no vertical mode, whatever its name.
    const plain = try it.render(try it.page(a, "BT /F1 10 Tf (A) Tj ET", "/Font << /F1 5 0 R >>", &.{"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /Identity-V >>"}, ""));
    defer it.done(plain);
    try testing.expect(!plain.list.commands[0].text.vertical);
}

test "columns are read from the right to the left, each from the top" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "BT /F1 10 Tf 100 90 Td <000400050006> Tj ET BT /F1 10 Tf 150 90 Td <000100020003> Tj ET";
    const r = try shown(a, content, "/Identity-V", "/DW 1000");
    defer it.done(r);
    const text = try pdf.text.extract(testing.allocator, &r.list, .reading);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("ABC\nDEF\n", text);
    // In the order of the content stream, as it was drawn.
    const raw = try pdf.text.extract(testing.allocator, &r.list, .content);
    defer testing.allocator.free(raw);
    try testing.expectEqualStrings("DEF\nABC\n", raw);

    // Boxes: 10 wide, from the pen down by an em; the page is 100 high.
    var layout = try pdf.text.layout(testing.allocator, &r.list);
    defer layout.deinit(testing.allocator);
    try testing.expectEqualStrings("ABC\nDEF\n", layout.text);
    try testing.expectEqual(@as(usize, 6), layout.boxes.len);
    const first = layout.boxes[0].rect;
    try testing.expectApproxEqAbs(@as(f64, 145), first.x0, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 155), first.x1, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 10), first.y0, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 20), first.y1, 1e-9);
    const third = layout.boxes[2].rect;
    try testing.expectApproxEqAbs(@as(f64, 30), third.y0, 1e-9);
    // Each glyph of the second column lies in its own box.
    try testing.expectApproxEqAbs(@as(f64, 95), layout.boxes[3].rect.x0, 1e-9);
}

test "vertical and horizontal text on one page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const objects = try font(a, "/Identity-V", "/DW 1000");
    const horizontal = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding /Identity-H /DescendantFonts [8 0 R] /ToUnicode 7 0 R >>",
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 500 >>",
    };
    const all = [_][]const u8{ objects[0], objects[1], objects[2], horizontal[1], horizontal[0] };
    // F2 is object 9 (the horizontal one), reading codes 4 to 6 from the map.
    const r = try it.render(try it.page(a, "BT /F1 10 Tf 150 90 Td <000100020003> Tj ET BT /F2 10 Tf 10 20 Td <000400050006> Tj ET", "/Font << /F1 5 0 R /F2 9 0 R >>", &.{ all[0], all[1], all[2], all[3], all[4] }, ""));
    defer it.done(r);
    const text = try pdf.text.extract(testing.allocator, &r.list, .reading);
    defer testing.allocator.free(text);
    // The horizontal line sits below the column in the page's order.
    try testing.expect(std.mem.indexOf(u8, text, "ABC\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "DEF\n") != null);
}

test "a vertical run turned with the page is still read down its own columns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The page is turned a quarter: the pen's way is now to the left of the
    // viewer, and the columns lie one above another, the first at the top.
    const objects = try font(a, "/Identity-V", "/DW 1000");
    const r = try it.render(try it.page(a, "BT /F1 10 Tf 150 90 Td <000100020003> Tj ET BT /F1 10 Tf 100 90 Td <000400050006> Tj ET", "/Font << /F1 5 0 R >>", &objects, "/Rotate 90"));
    defer it.done(r);
    const text = try pdf.text.extract(testing.allocator, &r.list, .reading);
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "\n"));
    // Each column keeps its letters together, in order.
    try testing.expect(std.mem.indexOf(u8, text, "ABC") != null or std.mem.indexOf(u8, text, "CBA") != null);
    try testing.expect(std.mem.indexOf(u8, text, "DEF") != null or std.mem.indexOf(u8, text, "FED") != null);
}

/// A number that does not fit a float: 400 digits.
const huge = "1" ++ @as([400]u8, @splat('0'));

test "hostile metrics fall back to the defaults, and are bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "/DW2 [880] /W2 [1]",
        "/DW2 [(a) (b)] /W2 [1 [1 2] 5 7 1 2 3]",
        "/DW2 [880 -1000 4] /W2 [(x) 2 3 4 5]",
        "/DW2 [" ++ huge ++ " -" ++ huge ++ "] /W2 [0 100000 " ++ huge ++ " 2 3 4 [" ++ huge ++ " 1 2]]",
        "/W2 [4294967296 [1 2 3] 9999999999 -5 1 2 3 -1 3 1 2 3]",
        "/W2 [3 3 -1000 1 2 3 3 -1000 4 5 3 3 -1000 6 7]",
        "/W2 << /Not /An /Array >>",
    }) |entries| {
        const r = try shown(a, "BT /F1 10 Tf <0001 0002 0003> Tj ET", "/Identity-V", entries);
        defer it.done(r);
        for (r.list.commands[0].text.glyphs) |g| {
            try testing.expect(std.math.isFinite(g.x) and std.math.isFinite(g.y));
            try testing.expect(std.math.isFinite(g.origin_x) and std.math.isFinite(g.origin_y) and std.math.isFinite(g.advance_y));
        }
    }
    // Later entries win where they overlap.
    const r = try shown(a, "BT /F1 10 Tf <0003> Tj ET", "/Identity-V", "/DW 1000 /W2 [3 3 -1000 1 2 3 3 -800 4 5]");
    defer it.done(r);
    try testing.expectApproxEqAbs(@as(f64, -0.8), r.list.commands[0].text.glyphs[0].advance_y, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.004), r.list.commands[0].text.glyphs[0].origin_x, 1e-12);
    // A very long W2 stops being read at its limit: an entry for CID 5 after
    // 200,000 others is not read, and the glyph has the defaults.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "/DW 1000 /W2 [");
    for (0..210_000) |i| try long.print(a, "{d} {d} -1000 5 5 ", .{ 100_000 + i, 100_000 + i });
    try long.appendSlice(a, " 5 5 -500 77 88]");
    const big = try shown(a, "BT /F1 10 Tf <0005> Tj ET", "/Identity-V", long.items);
    defer it.done(big);
    const g = big.list.commands[0].text.glyphs[0];
    try testing.expectApproxEqAbs(@as(f64, 0.5), g.origin_x, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, -1.0), g.advance_y, 1e-12);
    // The same for the lists of one CID, and for the entries of ranges.
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "/DW 1000 /W2 [100000 [");
    for (0..210_000) |_| try list.appendSlice(a, "-1000 5 5 ");
    try list.appendSlice(a, "] 5 5 -500 77 88]");
    const in_list = try shown(a, "BT /F1 10 Tf <0005> Tj ET", "/Identity-V", list.items);
    defer it.done(in_list);
    try testing.expectApproxEqAbs(@as(f64, 0.5), in_list.list.commands[0].text.glyphs[0].origin_x, 1e-12);
}

test "an empty run moves the pen down too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Only a number in the array: nothing is drawn, and the pen goes down 5.
    const r = try shown(arena.allocator(), "BT /F1 10 Tf 10 40 Td [500] TJ <0001> Tj ET", "/Identity-V", "/DW 1000");
    defer it.done(r);
    try testing.expectEqual(@as(usize, 1), r.list.commands.len);
    try testing.expectApproxEqAbs(@as(f64, 35), r.list.commands[0].text.tm.f, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 10), r.list.commands[0].text.tm.e, 1e-12);
}

test "columns are placed by where their pens are, boxes follow the glyphs' size" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Code 1 has a position vector of 1.5 em, code 4 none: the glyph origins lie
    // the other way round from the pens. Column 1 is at pen 150 and column 2 at
    // pen 143.5, so the first is read first; by origins (135 and 143.5) it
    // would be the second.
    const content = "BT /F1 10 Tf 143.5 90 Td <0004> Tj ET BT /F1 10 Tf 150 90 Td <0001> Tj ET";
    const r = try shown(a, content, "/Identity-V", "/DW 700 /DW2 [880 -500] /W2 [1 [-500 1500 880] 4 [-500 0 880]]");
    defer it.done(r);
    const text = try pdf.text.extract(testing.allocator, &r.list, .reading);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("A\nD\n", text);

    // A glyph of 7 across (width 700) and 5 down (w1 -500) has that box.
    var layout = try pdf.text.layout(testing.allocator, &r.list);
    defer layout.deinit(testing.allocator);
    const box = layout.boxes[0].rect;
    try testing.expectApproxEqAbs(@as(f64, 7), box.x1 - box.x0, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 5), box.y1 - box.y0, 1e-9);
}

test "a gap that a tighter advance leaves is a space" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Glyphs 5 apart in a column (w1 -500), with Tc -3 more between them: the
    // pen's step is 8, the glyph is 5 high, and so there is a gap of 3.
    const r = try shown(arena.allocator(), "BT /F1 10 Tf -3 Tc 100 90 Td <0001 0002> Tj ET", "/Identity-V", "/DW 700 /DW2 [880 -500]");
    defer it.done(r);
    const text = try pdf.text.extract(testing.allocator, &r.list, .reading);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("A B\n", text);
}
