// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Border styles of generated widget appearances (ISO 32000-1 12.5.4; decision 0014):
//! solid, dashed, beveled, inset and underline, as Poppler draws them.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const Drawn = struct {
    rendered: *it.Rendered,
    fills: []const display.Fill,
    strokes: []const display.Stroke,

    fn deinit(self: Drawn) void {
        it.done(self.rendered);
    }
};

/// A page with one text field (50 by 30 at the origin) that has no appearance stream and the
/// given widget entries; what its generated appearance draws. Call `deinit`.
fn draw(a: Allocator, entries: []const u8) !Drawn {
    return drawField(a, "/FT /Tx /V ()", entries);
}

/// The same for a field of another kind: `kind` is its `/FT` and flags.
fn drawField(a: Allocator, kind: []const u8, entries: []const u8) !Drawn {
    const widget = try std.fmt.allocPrint(a, "<< /Type /Annot /Subtype /Widget {s} /T (f) /Rect [10 10 60 40] /F 4 /P 3 0 R {s} >>", .{ kind, entries });
    const bytes = try it.page(a, "", "", &.{widget}, "/Annots [5 0 R]");
    const r = try it.render(bytes);
    errdefer it.done(r);
    var fills: std.ArrayList(display.Fill) = .empty;
    var strokes: std.ArrayList(display.Stroke) = .empty;
    for (r.list.commands) |c| switch (c) {
        .fill => |f| try fills.append(a, f),
        .stroke => |st| try strokes.append(a, st),
        else => {},
    };
    return .{ .rendered = r, .fills = fills.items, .strokes = strokes.items };
}

fn near(want: f64, got: f64) !void {
    try testing.expectApproxEqAbs(want, got, 0.002);
}

fn colorOf(p: display.Paint) display.Rgb {
    return p.color;
}

test "solid and unknown styles draw one stroked rectangle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "/S /S", "/S /X", "/S /Solid", "" }) |s| {
        const d = try draw(a, try std.fmt.allocPrint(a, "/MK << /BC [0 0 1] >> /BS << /W 4 {s} >>", .{s}));
        defer d.deinit();
        try testing.expectEqual(@as(usize, 1), d.strokes.len);
        try near(4, d.strokes[0].style.width);
        try testing.expectEqual(@as(usize, 0), d.strokes[0].style.dash.len);
    }
}

test "dashed: the /D array, its default, and the old Border form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, []const f64 };
    // A number with 400 digits is not finite as a float.
    const zeros = try a.alloc(u8, 400);
    @memset(zeros, '0');
    const huge = try std.fmt.allocPrint(a, "/BS << /W 2 /S /D /D [1{s} 1] >>", .{zeros});
    for ([_]Case{
        .{ "/BS << /W 2 /S /D /D [4 1] >>", &.{ 4, 1 } },
        .{ "/BS << /W 2 /S /D >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [0 0] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [-1 2] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [1 (x)] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [5000 1] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [1000 1] >>", &.{ 1000, 1 } },
        .{ huge, &.{3} },
        // An empty style name, and a short old-style border: solid, no dash.
        .{ "/BS << /W 2 /S / >>", &.{} },
        .{ "/Border [0 0 2]", &.{} },
        .{ "/Border [0 0 2 3]", &.{} },
        .{ "/BS << /W 2 /S /D /D [1 2 3 4 5 6 7 8 9] >>", &.{3} },
        .{ "/BS << /W 2 /S /D /D [1 2 3 4 5 6 7 8] >>", &.{ 1, 2, 3, 4, 5, 6, 7, 8 } },
        .{ "/Border [0 0 2 [5 2]]", &.{ 5, 2 } },
        // /BS wins over /Border.
        .{ "/BS << /W 2 /S /S >> /Border [0 0 2 [5 2]]", &.{} },
    }) |c| {
        const d = try draw(a, try std.fmt.allocPrint(a, "/MK << /BC [0 0 1] >> {s}", .{c[0]}));
        defer d.deinit();
        try testing.expectEqual(@as(usize, 1), d.strokes.len);
        try testing.expectEqual(c[1].len, d.strokes[0].style.dash.len);
        for (c[1], d.strokes[0].style.dash) |want, got| try near(want, got);
    }
}

test "beveled and inset: four bands in two shades, light above and left for beveled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, bool }{ .{ "B", true }, .{ "I", false } }) |c| {
        const d = try draw(a, try std.fmt.allocPrint(a, "/MK << /BC [0 0 1] >> /BS << /W 4 /S /{s} >>", .{c[0]}));
        defer d.deinit();
        try testing.expectEqual(@as(usize, 0), d.strokes.len);
        // Four bands, each a quadrilateral. The first two are above and to the left.
        try testing.expectEqual(@as(usize, 4), d.fills.len);
        const first = colorOf(d.fills[0].paint);
        const last = colorOf(d.fills[3].paint);
        // Blue (0, 0, 1): light is (0.5, 0.5, 1), dark is (0, 0, 0.5).
        const light = if (c[1]) first else last;
        const dark = if (c[1]) last else first;
        try near(0.5, light.r);
        try near(0.5, light.g);
        try near(1, light.b);
        try near(0, dark.r);
        try near(0, dark.g);
        try near(0.5, dark.b);
        try testing.expectEqual(first, colorOf(d.fills[1].paint));
        try testing.expectEqual(last, colorOf(d.fills[2].paint));
        for (d.fills) |f| try testing.expectEqual(@as(usize, 4), f.path.len);
    }
}

test "the bands of a bevel cover the border and nothing inside it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try draw(a, "/MK << /BC [0 0 1] >> /BS << /W 4 /S /B >>");
    defer d.deinit();
    // The widget is 50 by 30; the bands' points are in the widget's own space. Every point of
    // every band lies on the outer box or the box inset by the width (4), and the top band is the
    // light one: its points include (0, 30) and (50, 30).
    var outer: usize = 0;
    var inner: usize = 0;
    for (d.fills) |f| for (f.path) |seg| {
        const p = switch (seg) {
            .move => |p| p,
            .line => |p| p,
            else => continue,
        };
        const on_outer = (p.x == 0 or p.x == 50) and (p.y == 0 or p.y == 30);
        const on_inner = (p.x == 4 or p.x == 46) and (p.y == 4 or p.y == 26);
        try testing.expect(on_outer or on_inner);
        if (on_outer) outer += 1 else inner += 1;
    };
    // Four bands of four distinct corners (the fifth point of each path closes it): 8 on each box.
    try testing.expectEqual(@as(usize, 8), outer);
    try testing.expectEqual(@as(usize, 8), inner);
}

test "underline: one line along the bottom, as thick as the border" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try draw(a, "/MK << /BC [1 0 0] >> /BS << /W 3 /S /U >>");
    defer d.deinit();
    try testing.expectEqual(@as(usize, 1), d.strokes.len);
    try near(3, d.strokes[0].style.width);
    try testing.expectEqual(@as(usize, 2), d.strokes[0].path.len);
    try near(1.5, d.strokes[0].path[0].move.y);
    try near(1.5, d.strokes[0].path[1].line.y);
    try near(50, d.strokes[0].path[1].line.x);
    try near(1, colorOf(d.strokes[0].paint).r);
}

test "shades of gray and CMYK borders, and borders that are not drawn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Gray 0.2: light 0.6, dark 0.1.
    const gray = try draw(a, "/MK << /BC [0.2] >> /BS << /W 4 /S /B >>");
    defer gray.deinit();
    try near(0.6, colorOf(gray.fills[0].paint).r);
    try near(0.1, colorOf(gray.fills[3].paint).r);
    // CMYK (0.4 0 0.8 0.2): more ink is darker, so the dark band has (c + 1) / 2 and the light c / 2.
    const cmyk = try draw(a, "/MK << /BC [0.4 0 0.8 0.2] >> /BS << /W 4 /S /B >>");
    defer cmyk.deinit();
    // Whatever the conversion to RGB, the light band is the lighter one.
    const l = colorOf(cmyk.fills[0].paint);
    const k = colorOf(cmyk.fills[3].paint);
    try testing.expect(l.r + l.g + l.b > k.r + k.g + k.b);
    // No border colour, a width of 0: nothing drawn, whatever the style.
    for ([_][]const u8{ "/BS << /W 4 /S /B >>", "/MK << /BC [0 0 1] >> /BS << /W 0 /S /B >>", "/MK << /BC [0 0 1] >> /BS << /W 0 /S /U >>", "/MK << /BC [0 0 1] >> /BS << /W 0 /S /D >>" }) |e| {
        const d = try draw(a, e);
        defer d.deinit();
        try testing.expectEqual(@as(usize, 0), d.strokes.len);
        try testing.expectEqual(@as(usize, 0), d.fills.len);
    }
    // A colour of two numbers is not one.
    const odd = try draw(a, "/MK << /BC [0 1] >> /BS << /W 4 /S /B >>");
    defer odd.deinit();
    try testing.expectEqual(@as(usize, 0), odd.fills.len);
}

test "a background is drawn under every style" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "S", "D", "B", "I", "U" }) |s| {
        const d = try draw(a, try std.fmt.allocPrint(a, "/MK << /BC [0 0 1] /BG [1 1 0] >> /BS << /W 2 /S /{s} >>", .{s}));
        defer d.deinit();
        try testing.expect(d.fills.len >= 1);
        const bg = colorOf(d.fills[0].paint);
        try near(1, bg.r);
        try near(1, bg.g);
        try near(0, bg.b);
    }
}

test "check boxes get the same borders, and radio buttons a circle that is solid or dashed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A check box (not a radio button): a bevel is four bands.
    const box = try drawField(a, "/FT /Btn", "/MK << /BC [0 0 1] >> /BS << /W 3 /S /B >>");
    defer box.deinit();
    try testing.expectEqual(@as(usize, 4), box.fills.len);
    try testing.expectEqual(@as(usize, 0), box.strokes.len);
    // A radio button: 32768 is the radio flag. Dashed: a stroked circle with the dash.
    const dashed = try drawField(a, "/FT /Btn /Ff 32768", "/MK << /BC [0 0 1] >> /BS << /W 2 /S /D /D [4 1] >>");
    defer dashed.deinit();
    try testing.expectEqual(@as(usize, 1), dashed.strokes.len);
    try testing.expectEqual(@as(usize, 2), dashed.strokes[0].style.dash.len);
    try near(4, dashed.strokes[0].style.dash[0]);
    var curves: usize = 0;
    for (dashed.strokes[0].path) |seg| if (seg == .curve) {
        curves += 1;
    };
    try testing.expectEqual(@as(usize, 4), curves);
    // The 3-D styles are drawn solid on a circle: one stroke, no dash, no bands.
    for ([_][]const u8{ "B", "I", "U" }) |s| {
        const solid = try drawField(a, "/FT /Btn /Ff 32768", try std.fmt.allocPrint(a, "/MK << /BC [0 0 1] >> /BS << /W 2 /S /{s} >>", .{s}));
        defer solid.deinit();
        try testing.expectEqual(@as(usize, 1), solid.strokes.len);
        try testing.expectEqual(@as(usize, 0), solid.strokes[0].style.dash.len);
        try testing.expectEqual(@as(usize, 0), solid.fills.len);
    }
}

test "the shades are made from the colour as the standard's components, clamped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const widget = "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [0 0 10 10] /MK << /BC [2 -1 0.5] >> /BS << /W 1 /S /B >> >>";
    const bytes = try it.page(a, "", "", &.{widget}, "/Annots [5 0 R]");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const style = try pdf.form.widgetStyle(&doc, a, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?);
    // Out of range components are clamped before the shade: light (1 0 0.5) is (1 0.5 0.75).
    try testing.expectEqualStrings("1.000 0.500 0.750 rg", style.border_light.?);
    try testing.expectEqualStrings("0.500 0.000 0.250 rg", style.border_dark.?);
    // A colour of two numbers is none, and so are its shades.
    const two = "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [0 0 10 10] /MK << /BC [0 1] >> >>";
    const bytes2 = try it.page(a, "", "", &.{two}, "/Annots [5 0 R]");
    var doc2 = try pdf.Document.open(testing.allocator, bytes2, .{});
    defer doc2.deinit();
    const none = try pdf.form.widgetStyle(&doc2, a, doc2.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?);
    try testing.expect(none.border == null and none.border_light == null and none.border_dark == null);
}
