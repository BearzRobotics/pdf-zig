// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Shapes, lines, stamps and links; changing colour, place and width; removing
//! replies with their parent (decision 0025, step B).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const annot = pdf.annot;
const display = pdf.display;
const it = @import("interp_tests.zig");

/// The page is 200 by 100, so a displayed y is 100 minus the user y.
fn base(a: Allocator) ![]u8 {
    return it.page(a, "0 g", "", &.{}, "");
}

const Doc = struct {
    doc: pdf.Document,
    page: pdf.pages.Page,

    fn init(a: Allocator, bytes: []const u8) !*Doc {
        const d = try a.create(Doc);
        d.doc = try pdf.Document.open(a, bytes, .{});
        const pl = try pdf.pages.PageList.build(&d.doc);
        d.page = pdf.pages.page(&d.doc, pl, 0).?;
        return d;
    }
};

fn commit(a: Allocator, upd: *pdf.write.Update) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &out.writer);
    try it.expectSoundFile(out.written());
    return out.written();
}

fn draw(a: Allocator, bytes: []const u8) !display.DisplayList {
    const d = try Doc.init(a, bytes);
    var r = pdf.Renderer.init(&d.doc, .{});
    return r.render(a, d.page);
}

fn count(list: display.DisplayList, comptime tag: std.meta.Tag(display.Command)) usize {
    var n: usize = 0;
    for (list.commands) |c| if (c == tag) {
        n += 1;
    };
    return n;
}

fn dictOf(d: *Doc, num: u32) pdf.object.Dict {
    return d.doc.resolve(.{ .ref = .{ .num = num, .gen = 0 } }).asDict().?;
}

fn numbers(d: *Doc, num: u32, key: []const u8, out: []f64) !void {
    const arr = d.doc.getArray(dictOf(d, num), key).?;
    try testing.expectEqual(out.len, arr.len);
    for (out, arr) |*o, v| o.* = d.doc.resolve(v).asNum().?;
}

fn expectNumbers(d: *Doc, num: u32, key: []const u8, want: []const f64) !void {
    var got: [16]f64 = undefined;
    try numbers(d, num, key, got[0..want.len]);
    for (want, got[0..want.len]) |w, g| try testing.expectApproxEqAbs(w, g, 0.001);
}

test "a square, a circle, a line, a stamp and links are written, read and drawn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Doc.init(a, try base(a));
    var upd = try pdf.write.Update.init(a, &d.doc);
    const square = try annot.addShape(&upd, d.page, .square, .{ .x0 = 10, .y0 = 10, .x1 = 50, .y1 = 30 }, .{ .width = 2, .interior = .{ 0, 1, 0 } }, .{ .color = .{ 1, 0, 0 }, .contents = "box" });
    const circle = try annot.addShape(&upd, d.page, .circle, .{ .x0 = 60, .y0 = 10, .x1 = 90, .y1 = 40 }, .{}, .{});
    const line = try annot.addLine(&upd, d.page, .{ .x = 20, .y = 60 }, .{ .x = 120, .y = 60 }, .{ .width = 2, .end = .closed_arrow, .start = .open_arrow, .interior = .{ 0, 0, 1 } }, .{ .color = .{ 0, 0, 0 } });
    const stamp = try annot.addStamp(&upd, d.page, .{ .x0 = 100, .y0 = 70, .x1 = 190, .y1 = 95 }, .not_approved, .{ .color = .{ 0.8, 0, 0 } });
    const link = try annot.addLink(&upd, d.page, .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 }, .{ .uri = "https://example.org/" });
    const jump = try annot.addLink(&upd, d.page, .{ .x0 = 0, .y0 = 20, .x1 = 10, .y1 = 30 }, .{ .page = .{ .num = d.page.num, .top = 50 } });
    const bytes = try commit(a, &upd);
    const d2 = try Doc.init(a, bytes);
    const found = try annot.list(a, &d2.doc, d2.page);
    try testing.expectEqual(@as(usize, 6), found.len);
    try testing.expectEqualStrings("Square", found[0].subtype);
    try testing.expectEqualStrings("box", found[0].contents);
    try expectNumbers(d2, square.num, "Rect", &.{ 10, 70, 50, 90 });
    try expectNumbers(d2, circle.num, "Rect", &.{ 60, 60, 90, 90 });
    try expectNumbers(d2, line.num, "L", &.{ 20, 40, 120, 40 });
    // The arrows need room beside the line: 4 widths, plus the width.
    try expectNumbers(d2, line.num, "Rect", &.{ 10, 30, 130, 50 });
    try testing.expectEqualStrings("NotApproved", d2.doc.getName(dictOf(d2, stamp.num), "Name").?);
    const links = try pdf.link.list(a, &d2.doc, try pdf.pages.PageList.build(&d2.doc), d2.page);
    try testing.expectEqual(@as(usize, 2), links.len);
    try testing.expectEqualStrings("https://example.org/", links[0].target.uri);
    try testing.expectEqual(@as(?f64, 50), links[1].target.page.y);
    try testing.expect(link.num != jump.num);
    const list = try draw(a, bytes);
    // Square: fill and stroke. Circle: stroke. Line: a stroke and two arrowheads.
    // Stamp: its border and words.
    try testing.expectEqual(@as(usize, 2), count(list, .fill));
    try testing.expect(count(list, .stroke) >= 6);
    try testing.expect(count(list, .text) >= 1);
    var words: std.ArrayList(u8) = .empty;
    for (list.commands) |c| if (c == .text) for (c.text.glyphs) |g| try words.appendSlice(a, g.text);
    try testing.expectEqualStrings("NOT APPROVED", words.items);
}

test "change colour, width and place; the appearance follows" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Doc.init(a, try base(a));
    var upd = try pdf.write.Update.init(a, &d.doc);
    const square = try annot.addShape(&upd, d.page, .square, .{ .x0 = 10, .y0 = 10, .x1 = 50, .y1 = 30 }, .{}, .{ .color = .{ 1, 0, 0 } });
    const line = try annot.addLine(&upd, d.page, .{ .x = 20, .y = 60 }, .{ .x = 120, .y = 80 }, .{}, .{});
    const ink = try annot.addInk(&upd, d.page, &.{&.{ .{ .x = 10, .y = 50 }, .{ .x = 30, .y = 70 } }}, 1, .{});
    const first = try commit(a, &upd);

    const d2 = try Doc.init(a, first);
    var upd2 = try pdf.write.Update.init(a, &d2.doc);
    try annot.setColor(&upd2, square.num, .{ 0, 0, 1 });
    try annot.setBorder(&upd2, d2.page, square.num, 4);
    try annot.setRect(&upd2, d2.page, square.num, .{ .x0 = 100, .y0 = 20, .x1 = 180, .y1 = 60 });
    const lrect = (try annot.list(a, &d2.doc, d2.page))[1].rect;
    // Twice as wide, same height, moved 5 to the right.
    try annot.setRect(&upd2, d2.page, line.num, .{ .x0 = lrect.x0 + 5, .y0 = 100 - lrect.y1, .x1 = lrect.x0 + 5 + 2 * lrect.width(), .y1 = 100 - lrect.y0 });
    try annot.setRect(&upd2, d2.page, ink.num, .{ .x0 = 0, .y0 = 0, .x1 = 40, .y1 = 40 });
    const second = try commit(a, &upd2);

    const d3 = try Doc.init(a, second);
    try expectNumbers(d3, square.num, "C", &.{ 0, 0, 1 });
    try testing.expectEqual(@as(f64, 4), d3.doc.getNum(d3.doc.getDict(dictOf(d3, square.num), "BS").?, "W").?);
    try expectNumbers(d3, square.num, "Rect", &.{ 100, 40, 180, 80 });
    var l: [4]f64 = undefined;
    try numbers(d3, line.num, "L", &l);
    // The old ends were 20 and 120 in a rectangle that is now twice as wide.
    try testing.expectApproxEqAbs(lrect.x0 + 5 + (20 - lrect.x0) * 2, l[0], 0.01);
    try testing.expectApproxEqAbs(lrect.x0 + 5 + (120 - lrect.x0) * 2, l[2], 0.01);
    try testing.expectApproxEqAbs(@as(f64, 40), l[1], 0.01);
    // The ink's stroke went with its rectangle, now 40 by 40 at the top left.
    const strokes = d3.doc.getArray(dictOf(d3, ink.num), "InkList").?;
    const points = d3.doc.resolve(strokes[0]).array;
    const x0 = points[0].asNum().?;
    const x1 = points[2].asNum().?;
    try testing.expect(x0 >= 0 and x0 < 5 and x1 > 35 and x1 <= 40);
    try testing.expect(points[1].asNum().? >= 60 and points[3].asNum().? <= 100);
    // The square is drawn in blue, four wide.
    const list = try draw(a, second);
    var blue = false;
    for (list.commands) |c| if (c == .stroke and c.stroke.style.width == 4) {
        const col = c.stroke.paint.color;
        if (col.b == 1 and col.r == 0) blue = true;
    };
    try testing.expect(blue);
}

test "a stamp keeps its look when moved or recoloured, and refusals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Doc.init(a, try base(a));
    var upd = try pdf.write.Update.init(a, &d.doc);
    const stamp = try annot.addStamp(&upd, d.page, .{ .x0 = 10, .y0 = 10, .x1 = 90, .y1 = 35 }, .draft, .{ .color = .{ 0, 0, 0 } });
    const first = try commit(a, &upd);
    const d2 = try Doc.init(a, first);
    var upd2 = try pdf.write.Update.init(a, &d2.doc);
    try annot.setColor(&upd2, stamp.num, .{ 0, 1, 0 });
    const second = try commit(a, &upd2);
    const list = try draw(a, second);
    var seen = false;
    for (list.commands) |c| if (c == .text) {
        try testing.expectEqual(@as(f32, 1), c.text.fill.color.g);
        seen = true;
    };
    try testing.expect(seen);

    var upd3 = try pdf.write.Update.init(a, &d2.doc);
    try testing.expectError(error.NoSuchAnnotation, annot.setColor(&upd3, 999, .{ 0, 0, 0 }));
    try testing.expectError(error.NoSuchAnnotation, annot.setColor(&upd3, 1, .{ 0, 0, 0 }));
    try testing.expectError(error.BadGeometry, annot.setColor(&upd3, stamp.num, .{ std.math.nan(f64), 0, 0 }));
    try testing.expectError(error.BadGeometry, annot.setBorder(&upd3, d2.page, stamp.num, -1));
    try testing.expectError(error.BadGeometry, annot.setRect(&upd3, d2.page, stamp.num, .{ .x0 = 5, .y0 = 5, .x1 = 5, .y1 = 9 }));
    try testing.expectError(error.BadGeometry, annot.addShape(&upd3, d2.page, .square, .{ .x0 = 0, .y0 = 0, .x1 = 1e9, .y1 = 5 }, .{}, .{}));
    try testing.expectError(error.BadGeometry, annot.addShape(&upd3, d2.page, .square, .{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 5 }, .{ .width = 2000 }, .{}));
    try testing.expectError(error.BadGeometry, annot.addLine(&upd3, d2.page, .{ .x = 0, .y = std.math.inf(f64) }, .{ .x = 1, .y = 1 }, .{}, .{}));
    try testing.expectError(error.BadGeometry, annot.addLink(&upd3, d2.page, .{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 5 }, .{ .uri = "a b" }));
    try testing.expectError(error.BadGeometry, annot.addLink(&upd3, d2.page, .{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 5 }, .{ .uri = "" }));
    try testing.expectError(error.DirectPage, annot.addLink(&upd3, d2.page, .{ .x0 = 0, .y0 = 0, .x1 = 5, .y1 = 5 }, .{ .page = .{ .num = 0 } }));
}

test "replies and popups go with the annotation they answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 5: the note. 6: a reply with a popup (7). 8: a reply to the reply. 9: unrelated, with a popup (10).
    // 11 and 12 answer each other: a loop that is not part of it.
    const annots = [_][]const u8{
        "<< /Subtype /Text /Rect [0 0 9 9] /Popup 13 0 R >>",
        "<< /Subtype /Text /Rect [0 0 9 9] /IRT 5 0 R /Popup 7 0 R >>",
        "<< /Subtype /Popup /Rect [0 0 9 9] >>",
        "<< /Subtype /Text /Rect [0 0 9 9] /IRT 6 0 R >>",
        "<< /Subtype /Text /Rect [0 0 9 9] >>",
        "<< /Subtype /Popup /Rect [0 0 9 9] /Parent 9 0 R >>",
        "<< /Subtype /Text /Rect [0 0 9 9] /IRT 12 0 R >>",
        "<< /Subtype /Text /Rect [0 0 9 9] /IRT 11 0 R >>",
        "<< /Subtype /Popup /Rect [0 0 9 9] /Parent 5 0 R >>",
        "<< /Subtype /Popup /Rect [0 0 9 9] /Parent 8 0 R >>",
        // Not a popup, so its /Parent says nothing about it.
        "<< /Subtype /Square /Rect [0 0 9 9] /Parent 5 0 R >>",
    };
    const bytes = try it.page(a, "0 g", "", &annots, "/Annots [5 0 R 6 0 R 7 0 R 8 0 R 9 0 R 10 0 R 11 0 R 12 0 R 13 0 R 14 0 R 15 0 R]");
    const d = try Doc.init(a, bytes);
    var upd = try pdf.write.Update.init(a, &d.doc);
    try annot.remove(&upd, d.page, 5);
    const left = upd.get(d.page.num).asDict().?.get("Annots").?.array;
    var nums: std.ArrayList(u32) = .empty;
    for (left) |x| try nums.append(a, x.ref.num);
    try testing.expectEqualSlices(u32, &.{ 9, 10, 11, 12, 15 }, nums.items);
    // The loop goes as one when one of it is removed.
    try annot.remove(&upd, d.page, 11);
    try testing.expectEqual(@as(usize, 3), upd.get(d.page.num).asDict().?.get("Annots").?.array.len);
}

test "every allocation failing in turn" {
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();
    const bytes = try base(outer.allocator());
    var fail: usize = 0;
    while (fail < 600) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail, .resize_fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(fa.allocator());
        defer arena.deinit();
        var doc = pdf.Document.open(fa.allocator(), bytes, .{}) catch continue;
        defer doc.deinit();
        const pl = pdf.pages.PageList.build(&doc) catch continue;
        const page = pdf.pages.page(&doc, pl, 0) orelse continue;
        var upd = pdf.write.Update.init(fa.allocator(), &doc) catch continue;
        defer upd.deinit();
        const ok = blk: {
            const s = annot.addShape(&upd, page, .square, .{ .x0 = 1, .y0 = 1, .x1 = 20, .y1 = 20 }, .{}, .{}) catch break :blk false;
            _ = annot.addLine(&upd, page, .{ .x = 1, .y = 1 }, .{ .x = 20, .y = 20 }, .{ .end = .open_arrow }, .{}) catch break :blk false;
            _ = annot.addStamp(&upd, page, .{ .x0 = 1, .y0 = 1, .x1 = 80, .y1 = 20 }, .final, .{}) catch break :blk false;
            annot.setColor(&upd, s.num, .{ 0, 0, 0 }) catch break :blk false;
            annot.setRect(&upd, page, s.num, .{ .x0 = 2, .y0 = 2, .x1 = 30, .y1 = 30 }) catch break :blk false;
            annot.remove(&upd, page, s.num) catch break :blk false;
            break :blk true;
        };
        if (!fa.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
}
