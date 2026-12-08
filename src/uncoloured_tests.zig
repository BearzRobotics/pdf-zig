// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Colour inside Type 3 glyphs that begin with `d1` and inside uncoloured tiling patterns
//! (ISO 32000-1 8.6.8, 9.6.5; decision 0013).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const Rgb = display.Rgb;

/// The colour of each fill that is a plain colour, in order, of the page's list.
fn fills(a: Allocator, content: []const u8, resources: []const u8, objects: []const []const u8) ![]Rgb {
    const bytes = try it.page(a, content, resources, objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    var out: std.ArrayList(Rgb) = .empty;
    for (dl.commands) |c| if (c == .fill) switch (c.fill.paint) {
        .color => |rgb| try out.append(a, rgb),
        else => {},
    };
    return out.items;
}

fn glyph(a: Allocator, proc: []const u8) ![]const []const u8 {
    const objects = try a.alloc([]const u8, 2);
    objects[0] = "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /ga 6 0 R >> /Encoding << /Differences [97 /ga] >> /FirstChar 97 /Widths [1000] >>";
    objects[1] = try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ proc.len, proc });
    return objects;
}

fn expectRgb(want: [3]f64, got: Rgb) !void {
    try testing.expectApproxEqAbs(want[0], got.r, 1e-6);
    try testing.expectApproxEqAbs(want[1], got.g, 1e-6);
    try testing.expectApproxEqAbs(want[2], got.b, 1e-6);
}

test "a d1 glyph is drawn in the text colour, whatever it sets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Text is blue; the glyph sets red with each of the colour operators.
    for ([_][]const u8{ "1 0 0 rg", "1 0 0 RG", "0 1 1 0 k", "0.3 g", "/DeviceRGB cs 1 0 0 sc", "/DeviceRGB cs 1 0 0 scn", "/DeviceRGB CS 1 0 0 SC", "0 ri 1 0 0 rg" }) |set| {
        const proc = try std.fmt.allocPrint(a, "1000 0 0 0 1000 1000 d1 {s} 0 0 500 500 re f", .{set});
        const got = try fills(a, "0 0 1 rg BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", try glyph(a, proc));
        try testing.expectEqual(@as(usize, 1), got.len);
        try expectRgb(.{ 0, 0, 1 }, got[0]);
    }
}

test "a d1 glyph's stroke colour is the text's, even after it sets a stroking colour space" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const proc = "1000 0 0 0 1000 1000 d1 /DeviceRGB CS 0 0 500 500 re S";
    const bytes = try it.page(a, "0 0 1 RG BT 1 Tr /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", try glyph(a, proc), "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    var strokes: usize = 0;
    for (dl.commands) |c| if (c == .stroke and c.stroke.paint == .color) {
        try expectRgb(.{ 0, 0, 1 }, c.stroke.paint.color);
        strokes += 1;
    };
    try testing.expectEqual(@as(usize, 1), strokes);
}

test "a glyph shown inside a d1 glyph stays locked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The outer glyph (d1) shows the inner glyph (d0, red) of another font: blue text stays blue.
    const outer = "1000 0 0 0 1000 1000 d1 BT /F2 1000 Tf <61> Tj ET";
    const inner = "1000 0 d0 1 0 0 rg 0 0 500 500 re f";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /ga 6 0 R >> /Encoding << /Differences [97 /ga] >> /FirstChar 97 /Widths [1000] /Resources << /Font << /F2 7 0 R >> >> >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ outer.len, outer }),
        "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /ga 8 0 R >> /Encoding << /Differences [97 /ga] >> /FirstChar 97 /Widths [1000] >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ inner.len, inner }),
    };
    const got = try fills(a, "0 0 1 rg BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", &objects);
    try testing.expectEqual(@as(usize, 1), got.len);
    try expectRgb(.{ 0, 0, 1 }, got[0]);
}

test "a d0 glyph keeps its own colours, and a stray d1 on a page changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try fills(a, "0 0 1 rg BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", try glyph(a, "1000 0 d0 1 0 0 rg 0 0 500 500 re f"));
    try expectRgb(.{ 1, 0, 0 }, own[0]);
    // A glyph without either operator also keeps them.
    const none = try fills(a, "0 0 1 rg BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", try glyph(a, "1 0 0 rg 0 0 500 500 re f"));
    try expectRgb(.{ 1, 0, 0 }, none[0]);
    // `d1` outside a glyph does not lock the page's colours.
    const stray = try fills(a, "1000 0 0 0 1000 1000 d1 1 0 0 rg 0 0 5 5 re f", "", &.{});
    try expectRgb(.{ 1, 0, 0 }, stray[0]);
}

test "the lock ends with the glyph: the page and the next glyph set colours again" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Glyph (d1) then the page sets green and fills; then the glyph again, still blue text? The
    // page's colour is the text colour of the second showing.
    const got = try fills(a, "0 0 1 rg BT /F1 10 Tf <61> Tj ET 0 1 0 rg 0 0 5 5 re f BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >>", try glyph(a, "1000 0 0 0 1000 1000 d1 1 0 0 rg 0 0 500 500 re f"));
    try testing.expectEqual(@as(usize, 3), got.len);
    try expectRgb(.{ 0, 0, 1 }, got[0]);
    try expectRgb(.{ 0, 1, 0 }, got[1]);
    try expectRgb(.{ 0, 1, 0 }, got[2]);
    // After a glyph, a `d1` on the page is still only a stray operator.
    const after = try fills(a, "BT /F1 10 Tf <61> Tj ET 1000 0 0 0 1000 1000 d1 1 0 0 rg 0 0 5 5 re f", "/Font << /F1 5 0 R >>", try glyph(a, "1000 0 0 0 1000 1000 d1 0 1 0 rg 0 0 500 500 re f"));
    try expectRgb(.{ 1, 0, 0 }, after[after.len - 1]);
}

test "a d1 glyph takes shapes from image masks only, and ignores shadings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = "/Font << /F1 5 0 R >>";
    // An inline image that is not a mask, and one that is.
    const plain = "1000 0 0 0 1000 1000 d1 q 500 0 0 500 0 0 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \x80 EI Q";
    const mask = "1000 0 0 0 1000 1000 d1 q 500 0 0 500 0 0 cm BI /W 1 /H 1 /IM true /BPC 1 ID \x00 EI Q";
    for ([_]struct { []const u8, usize }{ .{ plain, 0 }, .{ mask, 1 } }) |c| {
        const bytes = try it.page(a, "BT /F1 10 Tf <61> Tj ET", resources, try glyph(a, c[0]), "");
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
        defer dl.deinit();
        var images: usize = 0;
        for (dl.commands) |cmd| if (cmd == .image) {
            images += 1;
        };
        try testing.expectEqual(c[1], images);
    }
    // The same plain image in a d0 glyph is drawn.
    const bytes = try it.page(a, "BT /F1 10 Tf <61> Tj ET", resources, try glyph(a, "1000 0 d0 q 500 0 0 500 0 0 cm BI /W 1 /H 1 /CS /G /BPC 8 ID \x80 EI Q"), "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    var images: usize = 0;
    for (dl.commands) |cmd| if (cmd == .image) {
        images += 1;
    };
    try testing.expectEqual(@as(usize, 1), images);
}

/// The plain-colour fills inside the cell of the first tiling fill of the page.
fn cellFills(a: Allocator, content: []const u8, pattern: []const u8) ![]Rgb {
    const bytes = try it.page(a, content, "/ColorSpace << /CS [/Pattern /DeviceRGB] >> /Pattern << /P 5 0 R >>", &.{pattern}, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    var out: std.ArrayList(Rgb) = .empty;
    for (dl.commands) |c| if (c == .fill and c.fill.paint == .tiling) {
        for (c.fill.paint.tiling.cell.commands) |inner| if (inner == .fill and inner.fill.paint == .color) {
            try out.append(a, inner.fill.paint.color);
        };
    };
    return out.items;
}

test "an uncoloured pattern's cell takes the colour it is painted with" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cell = "1 0 0 rg 0 0 1 1 re f";
    const uncoloured = try std.fmt.allocPrint(a, "<< /PatternType 1 /PaintType 2 /BBox [0 0 1 1] /XStep 1 /YStep 1 /Length {d} >>\nstream\n{s}\nendstream", .{ cell.len, cell });
    const got = try cellFills(a, "/CS cs 0 0 1 /P scn 0 0 5 5 re f", uncoloured);
    try testing.expectEqual(@as(usize, 1), got.len);
    try expectRgb(.{ 0, 0, 1 }, got[0]);
    // A coloured pattern (PaintType 1) keeps its own.
    const coloured = try std.fmt.allocPrint(a, "<< /PatternType 1 /PaintType 1 /BBox [0 0 1 1] /XStep 1 /YStep 1 /Length {d} >>\nstream\n{s}\nendstream", .{ cell.len, cell });
    const own = try cellFills(a, "/Pattern cs /P scn 0 0 5 5 re f", coloured);
    try expectRgb(.{ 1, 0, 0 }, own[0]);
}

test "a d1 glyph's shading operator is ignored, a d0 glyph's is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shading = "<< /ShadingType 2 /ColorSpace /DeviceGray /Coords [0 0 1 0] /Function << /FunctionType 2 /Domain [0 1] /N 1 >> >>";
    for ([_]struct { []const u8, usize }{ .{ "1000 0 0 0 1000 1000 d1 /S sh", 0 }, .{ "1000 0 d0 /S sh", 1 } }) |c| {
        const base = try glyph(a, c[0]);
        const objects = [_][]const u8{ base[0], base[1], shading };
        const bytes = try it.page(a, "BT /F1 10 Tf <61> Tj ET", "/Font << /F1 5 0 R >> /Shading << /S 7 0 R >>", &objects, "");
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
        defer dl.deinit();
        var count: usize = 0;
        for (dl.commands) |cmd| if (cmd == .shading) {
            count += 1;
        };
        try testing.expectEqual(c[1], count);
    }
}

test "a pattern with no PaintType is a coloured one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cell = "1 0 0 rg 0 0 1 1 re f";
    const pattern = try std.fmt.allocPrint(a, "<< /PatternType 1 /BBox [0 0 1 1] /XStep 1 /YStep 1 /Length {d} >>\nstream\n{s}\nendstream", .{ cell.len, cell });
    const got = try cellFills(a, "/Pattern cs /P scn 0 0 5 5 re f", pattern);
    try expectRgb(.{ 1, 0, 0 }, got[0]);
}
