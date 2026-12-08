// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Text as a clipping path: rendering modes 4 to 7 (ISO 32000-1 9.3.6;
//! decision 0021).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

/// Everything returned lives in `a`.
fn render(a: Allocator, content: []const u8, resources: []const u8, objects: []const []const u8, options: pdf.interp.Options) !display.DisplayList {
    const bytes = try it.page(a, content, resources, objects, "");
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    var rend = pdf.Renderer.init(doc, options);
    const list = try pdf.pages.PageList.build(doc);
    return rend.render(a, pdf.pages.page(doc, list, 0).?);
}

/// `t` text, `f` fill, `C` text clip; `save` and `restore` as brackets.
fn shape(a: Allocator, commands: []const display.Command) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (commands) |c| try out.append(a, switch (c) {
        .save => '(',
        .restore => ')',
        .clip_text => 'C',
        else => @tagName(c)[0],
    });
    return out.items;
}

const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>";
const res = "/Font << /F 5 0 R >>";

fn expectShape(want: []const u8, content: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dl = try render(a, content, res, &.{font}, .{});
    try testing.expectEqualStrings(want, try shape(a, dl.commands));
    try testing.expect(!dl.omissions.text_clip);
}

test "the clip comes at ET, after the text object's painting" {
    for ([_][]const u8{ "4", "5", "6", "7" }) |mode| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const content = try std.fmt.allocPrint(arena.allocator(), "q BT /F 9 Tf {s} Tr (A) Tj (B) Tj ET 0 0 9 9 re f Q", .{mode});
        try expectShape("(ttCf)", content);
    }
    // Modes that do not clip.
    for ([_][]const u8{ "0", "1", "2", "3" }) |mode| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try expectShape("t", try std.fmt.allocPrint(arena.allocator(), "BT /F 9 Tf {s} Tr (A) Tj ET", .{mode}));
    }
}

test "the runs of one text object that clip, and only those" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A run before the mode is set is painted and does not clip; two objects
    // give two clips.
    const dl = try render(a, "BT /F 9 Tf (A) Tj 7 Tr (BC) Tj 0 -9 Td (D) Tj ET BT (E) Tj ET", res, &.{font}, .{});
    try testing.expectEqualStrings("tttCtC", try shape(a, dl.commands));
    const first = dl.commands[3].clip_text.runs;
    try testing.expectEqual(@as(usize, 2), first.len);
    try testing.expectEqual(@as(usize, 2), first[0].glyphs.len);
    try testing.expectEqual(@as(u32, 'B'), first[0].glyphs[0].code);
    try testing.expectEqual(@as(u32, 'D'), first[1].glyphs[0].code);
    try testing.expectEqual(@as(usize, 1), dl.commands[5].clip_text.runs.len);
}

test "a text object that never ends does not clip" {
    try expectShape("t", "BT /F 9 Tf 7 Tr (A) Tj");
    // A new one starts empty.
    try expectShape("tt", "BT /F 9 Tf 7 Tr (A) Tj BT 0 Tr (B) Tj ET");
    try expectShape("", "BT /F 9 Tf 7 Tr () Tj ET");
}

test "text that is extracted is not doubled by its clip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var dl = try render(a, "BT /F 9 Tf 10 50 Td 7 Tr (Word) Tj ET", res, &.{font}, .{});
    const lay = try pdf.text.layout(a, &dl);
    try testing.expectEqualStrings("Word\n", lay.text);
    const only_text = try render(a, "BT /F 9 Tf 7 Tr (Word) Tj ET", res, &.{font}, .{ .graphics = false });
    try testing.expectEqualStrings("t", try shape(a, only_text.commands));
}

test "a Type 3 font is drawn in mode 7 and never clips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const type3 = "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /ga 6 0 R >> /Encoding << /Differences [97 /ga] >> /FirstChar 97 /Widths [1000] /Resources << /Font << /F 7 0 R >> >> >>";
    // The glyph has a text object of its own, which clips inside the glyph
    // and must not take the page's runs with it.
    const proc = "1000 0 d0 BT /F 900 Tf 7 Tr (x) Tj ET 0 0 500 500 re f";
    const glyph = try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ proc.len, proc });
    const dl = try render(a, "BT /G 9 Tf 7 Tr <61> Tj /F 9 Tf (Z) Tj ET", "/Font << /G 5 0 R /F 7 0 R >>", &.{ type3, glyph, font }, .{});
    // The Type 3 run, its glyph (drawn), the plain run, then one clip.
    try testing.expectEqualStrings("t(tCf)tC", try shape(a, dl.commands));
    const runs = dl.commands[dl.commands.len - 1].clip_text.runs;
    try testing.expectEqual(@as(usize, 1), runs.len);
    try testing.expectEqual(@as(u32, 'Z'), runs[0].glyphs[0].code);
}

test "one ET gives one clip" {
    try expectShape("tC", "BT /F 9 Tf 7 Tr (A) Tj ET ET");
}

test "a glyph that ends a text object it did not begin takes no runs of the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const type3 = "<< /Type /Font /Subtype /Type3 /FontBBox [0 0 1000 1000] /FontMatrix [0.001 0 0 0.001 0 0] /CharProcs << /ga 6 0 R >> /Encoding << /Differences [97 /ga] >> /FirstChar 97 /Widths [1000] >>";
    const proc = "1000 0 d0 ET";
    const glyph = try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ proc.len, proc });
    const dl = try render(a, "BT /F 9 Tf 7 Tr (Z) Tj /G 9 Tf <61> Tj ET", "/Font << /G 5 0 R /F 7 0 R >>", &.{ type3, glyph, font }, .{});
    try testing.expectEqualStrings("tt()C", try shape(a, dl.commands));
}

test "text in a hidden layer still clips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "/OC /L BDC BT /F 9 Tf 7 Tr (A) Tj ET EMC 0 0 9 9 re f", "/Font << /F 5 0 R >> /Properties << /L 6 0 R >>", &.{ font, "<< /Type /OCG /Name (x) >>" }, "");
    const off = try std.mem.replaceOwned(u8, a, bytes, "/Pages 2 0 R >>", "/Pages 2 0 R /OCProperties << /OCGs [6 0 R] /D << /OFF [6 0 R] >> >> >>");
    var doc = try pdf.Document.open(a, off, .{});
    var rend = pdf.Renderer.init(&doc, .{});
    const dl = try rend.render(a, pdf.pages.page(&doc, try pdf.pages.PageList.build(&doc), 0).?);
    try testing.expectEqualStrings("Cf", try shape(a, dl.commands));
}
