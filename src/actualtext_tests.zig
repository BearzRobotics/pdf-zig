// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Replacement text, `ActualText` (ISO 32000-1 14.9.4; decision 0023).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>";
const resources = "/Font << /F 5 0 R >> /Properties << /P << /ActualText (named) >> >>";

const Page = struct { text: []const u8, layout: pdf.text.Layout, omissions: display.Omissions };

/// Ten point Courier from (10, 50): each glyph is 6 points wide.
fn page(a: Allocator, content: []const u8, extra: []const []const u8, more_resources: []const u8) !Page {
    const objects = try a.alloc([]const u8, 1 + extra.len);
    objects[0] = font;
    @memcpy(objects[1..], extra);
    const stream = try std.fmt.allocPrint(a, "BT /F 10 Tf 10 50 Td {s} ET", .{content});
    const r = try it.render(try it.page(a, stream, try std.mem.concat(a, u8, &.{ resources, more_resources }), objects, ""));
    defer it.done(r);
    return .{
        .text = try pdf.text.extract(a, &r.list, .content),
        .layout = try pdf.text.layout(a, &r.list),
        .omissions = r.list.omissions,
    };
}

fn expectText(a: Allocator, content: []const u8, want: []const u8) !void {
    const got = try page(a, content, &.{}, "");
    try testing.expectEqualStrings(want, std.mem.trimEnd(u8, got.text, "\n"));
}

test "replacement text takes the place of what is drawn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The standard's example, on one line: "Druk-ker" is "Drucker".
    try expectText(a, "(Dru) Tj /Span << /ActualText (c) >> BDC (k-) Tj EMC (ker) Tj", "Drucker");
    // In UTF-16, named in the resources, and for any tag.
    try expectText(a, "/Span << /ActualText <FEFF00660069> >> BDC (X) Tj EMC", "fi");
    try expectText(a, "/Figure /P BDC (XY) Tj EMC", "named");
    // Over several runs and a graphics state change: said once.
    try expectText(a, "(a) Tj /Span << /ActualText (bc) >> BDC (1) Tj 1 0 0 rg (2) Tj [(3) -10 (4)] TJ EMC (d) Tj", "abcd");
    // The outermost wins; the inner one's end does not end it.
    try expectText(a, "/A << /ActualText (out) >> BDC (1) Tj /B << /ActualText (in) >> BDC (2) Tj EMC (3) Tj EMC (4) Tj", "out4");
    // Sections inside it that say nothing do not end it either.
    try expectText(a, "/A << /ActualText (x) >> BDC /B BMC (1) Tj EMC (2) Tj EMC (3) Tj", "x3");
    // One after another.
    try expectText(a, "/A << /ActualText (x) >> BDC (1) Tj EMC /A << /ActualText (y) >> BDC (2) Tj EMC", "xy");
    // Empty: the text is removed.
    try expectText(a, "(a) Tj /A << /ActualText () >> BDC (123) Tj EMC (b) Tj", "a b");
    // Not a string, or no property list of that name: as drawn.
    try expectText(a, "/A << /ActualText 5 >> BDC (1) Tj EMC /A /Missing BDC (2) Tj EMC", "12");
    // Left open at the end of the stream.
    try expectText(a, "/A << /ActualText (z) >> BDC (123) Tj", "z");
}

test "a selection covers all the glyphs that were replaced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Four glyphs, 24 points wide, stand for "x"; then "y" right after.
    const got = try page(a, "/A << /ActualText (x) >> BDC (12) Tj (34) Tj EMC (y) Tj", &.{}, "");
    try testing.expectEqualStrings("xy\n", got.layout.text);
    try testing.expectEqual(@as(usize, 2), got.layout.boxes.len);
    try testing.expectApproxEqAbs(@as(f64, 10), got.layout.boxes[0].rect.x0, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 34), got.layout.boxes[0].rect.x1, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 34), got.layout.boxes[1].rect.x0, 0.01);
    // A replaced glyph on another line does not stretch the box there.
    const split = try page(a, "/A << /ActualText (x) >> BDC (1) Tj 20 -20 Td (2) Tj EMC", &.{}, "");
    try testing.expectEqual(@as(usize, 1), split.layout.boxes.len);
    try testing.expectApproxEqAbs(@as(f64, 16), split.layout.boxes[0].rect.x1, 0.01);
    // After an empty replacement nothing is added to the glyph before it.
    const empty = try page(a, "(a) Tj /A << /ActualText () >> BDC (123) Tj EMC", &.{}, "");
    try testing.expectApproxEqAbs(@as(f64, 16), empty.layout.boxes[0].rect.x1, 0.01);
    const after_text = try page(a, "/A << /ActualText (x) >> BDC (1) Tj EMC /A << /ActualText () >> BDC (23) Tj EMC", &.{}, "");
    try testing.expectEqual(@as(usize, 1), after_text.layout.boxes.len);
    try testing.expectApproxEqAbs(@as(f64, 16), after_text.layout.boxes[0].rect.x1, 0.01);
    // Nor is the replaced text counted as text that could not be read.
    try testing.expect(!got.omissions.no_unicode and !empty.omissions.no_unicode);
}

test "the glyphs keep their own text, for drawing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try it.render(try it.page(a, "BT /F 10 Tf /A << /ActualText (word) >> BDC (12) Tj EMC ET", resources, &.{font}, ""));
    defer it.done(r);
    for (r.list.commands) |c| if (c == .text) {
        const g = c.text.glyphs;
        try testing.expectEqualStrings("1", g[0].text);
        try testing.expectEqualStrings("word", g[0].meaning());
        try testing.expectEqualStrings("2", g[1].text);
        try testing.expectEqualStrings("", g[1].meaning());
        return;
    };
    return error.NoText;
}

test "replacement text across forms and hidden layers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "BT /F 10 Tf (123) Tj ET";
    const form = try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 99 99] /Resources << /Font << /F 5 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ body.len, body });
    const got = try page(a, "ET /A << /ActualText (word) >> BDC /X Do EMC BT /F 10 Tf (!) Tj", &.{form}, " /XObject << /X 6 0 R >>");
    try testing.expect(std.mem.indexOf(u8, got.text, "word") != null and std.mem.indexOf(u8, got.text, "1") == null);
    // A section a form leaves open ends with the form.
    const open = "BT /F 10 Tf /A << /ActualText (q) >> BDC (1) Tj ET";
    const leaky = try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 99 99] /Resources << /Font << /F 5 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ open.len, open });
    const after = try page(a, "ET /X Do BT /F 10 Tf 10 20 Td (after) Tj", &.{leaky}, " /XObject << /X 6 0 R >>");
    try testing.expect(std.mem.indexOf(u8, after.text, "after") != null);
}

test "much replacement text is bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long: [64 << 10]u8 = @splat('w');
    // 100 sections of 64 KiB each: 4 MiB of it are used, then the glyphs'
    // own text.
    var content: std.ArrayList(u8) = .empty;
    for (0..100) |_| try content.print(a, "/A << /ActualText ({s}) >> BDC (1) Tj EMC ", .{long});
    const got = try page(a, content.items, &.{}, "");
    try testing.expect(got.text.len > 3 << 20 and got.text.len < 5 << 20);
    try testing.expect(std.mem.indexOfScalar(u8, got.text, '1') != null);
    // One longer than any is used at all.
    try expectText(a, try std.fmt.allocPrint(a, "/A << /ActualText ({s}w) >> BDC (1) Tj EMC", .{long}), "1");
}

test "what is hidden does not take the replacement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = " /OCProperties << /OCGs [6 0 R] /D << /OFF [6 0 R] >> >>";
    const bytes = try it.pageIn(a, catalog, "BT /F 10 Tf 10 50 Td /A << /ActualText (z) >> BDC /OC /H BDC (1) Tj EMC (2) Tj EMC ET", "/Font << /F 5 0 R >> /Properties << /H 6 0 R >>", &.{ font, "<< /Type /OCG /Name (layer) >>" }, "");
    const r = try it.render(bytes);
    defer it.done(r);
    const got = try pdf.text.extract(a, &r.list, .content);
    try testing.expectEqualStrings("z", std.mem.trimEnd(u8, got, "\n"));
}

test "text that has no Unicode is known once replaced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const odd = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding << /Type /Encoding /Differences [65 /nosuchglyphname] >> >>";
    for ([_]struct { []const u8, bool }{
        .{ "(A) Tj", true },
        .{ "/S << /ActualText (x) >> BDC (A) Tj EMC", false },
    }) |case| {
        const stream = try std.fmt.allocPrint(a, "BT /F 10 Tf {s} ET", .{case[0]});
        const r = try it.render(try it.page(a, stream, "/Font << /F 5 0 R >>", &.{odd}, ""));
        defer it.done(r);
        try testing.expectEqual(case[1], r.list.omissions.no_unicode);
    }
}
