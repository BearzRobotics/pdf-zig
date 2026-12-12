// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tagged structure and reading order (ISO 32000-1 14.7 and 14.8; decision 0030).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const font = "<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>";

/// The `mcid` and `owner` of each text run (the owner counts with an MCID), with its text.
fn runs(a: Allocator, r: *it.Rendered) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.list.commands) |c| if (c == .text) {
        try out.print(a, "{d}/{d}{s}:", .{ c.text.mcid, c.text.owner, if (c.text.artifact) "A" else "" });
        for (c.text.glyphs) |g| try out.appendSlice(a, g.text);
        try out.append(a, ' ');
    };
    return out.items;
}

test "text runs know the marked-content sequence they are in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = "BT /F 10 Tf 10 50 Td " ++
        "(a) Tj /P << /MCID 0 >> BDC (b) Tj /Span << /Lang (en) >> BDC (c) Tj EMC /Span << /MCID 7 >> BDC (d) Tj EMC (e) Tj EMC " ++
        "/Artifact BMC (f) Tj /P << /MCID 9 >> BDC (z) Tj EMC EMC /Artifact << /Type /Pagination >> BDC (y) Tj EMC /P << /MCID 2 >> BDC (g) Tj ET /Fm Do EMC /Fm Do";
    const inside = "BT /F 10 Tf 10 20 Td (i) Tj /P << /MCID 3 >> BDC (j) Tj EMC (k) Tj ET";
    const form = try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 200 100] /Resources << /Font << /F 5 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ inside.len, inside });
    const r = try it.render(try it.page(a, content, "/Font << /F 5 0 R >> /XObject << /Fm 6 0 R >>", &.{ font, form }, ""));
    defer it.done(r);
    try testing.expectEqualStrings("-1/0:a 0/0:b 0/0:c 7/0:d 0/0:e -1/0A:f 9/0A:z -1/0A:y 2/0:g 2/0:i 3/6:j 2/0:k -1/0:i 3/6:j -1/0:k ", try runs(a, r));
}

const structure = pdf.structure;

/// The three first objects of a file of `pages` pages (1 catalog, 2 pages, then
/// each page and its content stream from 3: page n is object 3 + 2n), the font
/// in the object after them, and `rest`.
fn tagged(a: Allocator, catalog: []const u8, contents: []const []const u8, rest: []const []const u8) ![]u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{catalog}));
    var kids: std.ArrayList(u8) = .empty;
    for (contents, 0..) |_, n| try kids.print(a, "{d} 0 R ", .{3 + 2 * n});
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Pages /Kids [{s}] /Count {d} >>", .{ kids.items, contents.len }));
    const font_num = 3 + 2 * contents.len;
    for (contents, 0..) |c, n| {
        try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents {d} 0 R /Resources << /Font << /F {d} 0 R >> /XObject << /Fm {d} 0 R >> >> >>", .{ 4 + 2 * n, font_num, font_num + 1 }));
        try bodies.append(a, try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ c.len, c }));
    }
    try bodies.append(a, font);
    for (rest) |r| try bodies.append(a, r);
    return it.buildFile(a, bodies.items);
}

const Opened = struct {
    doc: pdf.Document,
    list: pdf.pages.PageList,
    tree: ?structure.Tree,

    fn open(a: Allocator, bytes: []const u8) !*Opened {
        const self = try a.create(Opened);
        self.doc = try pdf.Document.open(testing.allocator, bytes, .{});
        self.list = try pdf.pages.PageList.build(&self.doc);
        self.tree = try structure.read(a, &self.doc, self.list);
        return self;
    }

    fn close(self: *Opened) void {
        self.doc.deinit();
    }

    /// The tagged text of page `index`, and what the tags leave uncovered.
    fn text(self: *Opened, a: Allocator, index: usize) !struct { []const u8, usize } {
        var rend = pdf.Renderer.init(&self.doc, .{});
        defer rend.deinit();
        var list = try rend.render(testing.allocator, pdf.pages.page(&self.doc, self.list, index).?);
        defer list.deinit();
        const reading = try structure.order(a, self.tree.?, index, &list);
        return .{ try structure.text(a, reading, &list), reading.uncovered };
    }
};

// Objects after the font (n pages: 4 + 2n is the first): the structure.
test "the structure tree: elements, roles, properties and the page of each" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One page: 1 catalog, 2 pages, 3 page, 4 content, 5 font; the tree from 6.
    const o = try Opened.open(a, try tagged(a, "/StructTreeRoot 6 0 R /MarkInfo << /Marked true >>", &.{"BT ET"}, &.{
        "<< /Type /StructTreeRoot /K [7 0 R 10 0 R] /RoleMap << /Heading /H1 /Chapter /Heading /Odd /Odd /Loop1 /Loop2 /Loop2 /Loop1 >> /ClassMap << /Big << /O /Layout /Placement /Block >> >> >>",
        "<< /Type /StructElem /S /Document /P 6 0 R /Pg 3 0 R /Lang (en-US) /ID (d1) /K [8 0 R 9 0 R << /Type /MCR /MCID 5 /Stm 12 0 R >>] >>",
        "<< /Type /StructElem /S /Chapter /P 7 0 R /T (Intro) /K 0 /A << /O /Layout /Width 20 >> /C /Big >>",
        "<< /Type /StructElem /S /Figure /P 7 0 R /Alt (A cat) /E (expanded) /ActualText <FEFF0058> /K << /Type /OBJR /Obj 12 0 R >> >>",
        "<< /Type /StructElem /S /Odd /P 6 0 R /K [11 0 R 11 0 R 6 0 R] >>",
        "<< /Type /StructElem /S /Loop1 /P 10 0 R /K [10 0 R] >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 1 1] /Length 0 >>\nstream\n\nendstream",
    }));
    defer o.close();
    const tree = o.tree.?;
    try testing.expect(tree.marked and !tree.suspects and !tree.truncated);
    try testing.expectEqual(@as(usize, 5), tree.count);
    try testing.expectEqualStrings("StructTreeRoot", tree.root.kind);
    try testing.expectEqual(@as(usize, 2), tree.root.kids.len);
    const document = tree.root.kids[0].element;
    try testing.expectEqualStrings("Document", document.kind);
    try testing.expectEqualStrings("en-US", document.lang);
    try testing.expectEqualStrings("d1", document.id);
    try testing.expectEqual(@as(?usize, 0), document.page);
    try testing.expectEqual(@as(usize, 3), document.kids.len);
    // A role mapped through another, to a standard type; the class's attributes follow.
    const chapter = document.kids[0].element;
    try testing.expectEqualStrings("Chapter", chapter.kind);
    try testing.expectEqualStrings("H1", chapter.standard);
    try testing.expectEqualStrings("Intro", chapter.title);
    try testing.expectEqual(@as(?usize, 0), chapter.page);
    try testing.expectEqual(@as(u32, 0), chapter.kids[0].content.mcid);
    try testing.expectEqual(@as(?usize, 0), chapter.kids[0].content.page);
    try testing.expectEqual(@as(usize, 2), chapter.attributes.len);
    try testing.expectEqual(@as(i64, 20), chapter.attribute(&o.doc, "Layout", "Width").?.integer);
    try testing.expectEqualStrings("Block", chapter.attribute(&o.doc, "Layout", "Placement").?.name);
    try testing.expectEqual(document, chapter.parent.?);
    // The text properties are UTF-8, and an object reference is kept.
    const figure = document.kids[1].element;
    try testing.expectEqualStrings("A cat", figure.alt);
    try testing.expectEqualStrings("expanded", figure.expansion);
    try testing.expectEqualStrings("X", figure.actual_text);
    try testing.expectEqual(@as(u32, 12), figure.kids[0].object.num);
    // A marked-content reference in a form.
    try testing.expectEqual(@as(u32, 5), document.kids[2].content.mcid);
    try testing.expectEqual(@as(u32, 12), document.kids[2].content.stream);
    // A role that leads nowhere, or round in a loop, stays as written; a loop
    // through `/K` gives each element once.
    const odd = tree.root.kids[1].element;
    try testing.expectEqualStrings("Odd", odd.standard);
    try testing.expectEqual(@as(usize, 1), odd.kids.len);
    try testing.expectEqualStrings("Loop1", odd.kids[0].element.kind);
    try testing.expectEqualStrings("Loop1", odd.kids[0].element.standard);
    try testing.expectEqual(@as(usize, 0), odd.kids[0].element.kids.len);
    try testing.expect(structure.isTagged(&o.doc));
    try testing.expect(structure.isStandard("TD") and !structure.isStandard("Chapter"));
}

test "files without tags have no tree, and /MarkInfo is read alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try Opened.open(a, try tagged(a, "", &.{"BT ET"}, &.{}));
    defer plain.close();
    try testing.expectEqual(null, plain.tree);
    try testing.expect(!structure.isTagged(&plain.doc));
    const marked = try Opened.open(a, try tagged(a, "/MarkInfo << /Marked true /Suspects true /UserProperties true >> /StructTreeRoot << >>", &.{"BT ET"}, &.{}));
    defer marked.close();
    try testing.expect(marked.tree.?.marked and marked.tree.?.suspects and marked.tree.?.user_properties);
    try testing.expectEqual(@as(usize, 0), marked.tree.?.root.kids.len);
}

test "a tree nested deeper than the limit is cut, and says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each element is the child of the one before it, by reference.
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, "<< /Type /StructTreeRoot /K 7 0 R >>");
    for (0..structure.max_depth + 10) |i| try bodies.append(a, try std.fmt.allocPrint(a, "<< /S /Div /K {d} 0 R >>", .{8 + i}));
    try bodies.append(a, "<< /S /Div /K 0 >>");
    const o = try Opened.open(a, try tagged(a, "/StructTreeRoot 6 0 R", &.{"BT ET"}, bodies.items));
    defer o.close();
    try testing.expect(o.tree.?.truncated);
    try testing.expectEqual(@as(usize, structure.max_depth), o.tree.?.count);
    // A chain of roles longer than the limit is not followed to its end.
    var map: std.ArrayList(u8) = .empty;
    for (0..12) |i| try map.print(a, "/R{d} /R{d} ", .{ i, i + 1 });
    try map.appendSlice(a, "/R12 /H1");
    const long = try std.fmt.allocPrint(a, "<< /Type /StructTreeRoot /RoleMap << {s} >> /K << /S /R0 >> >>", .{map.items});
    const p = try Opened.open(a, try tagged(a, "/StructTreeRoot 6 0 R", &.{"BT ET"}, &.{long}));
    defer p.close();
    try testing.expectEqualStrings("R0", p.tree.?.root.kids[0].element.standard);
}

test "reading order follows the tree, not the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Drawn in this order: the bottom line (4), then the top (3), a heading
    // (0), a paragraph in two runs (1, 2), a figure (5), an artifact, and a
    // stray line that no tag mentions.
    const content =
        "BT /F 10 Tf 10 20 Td /P << /MCID 4 >> BDC (bottom) Tj EMC ET " ++
        "BT /F 10 Tf 10 40 Td /P << /MCID 3 >> BDC (top) Tj EMC ET " ++
        "BT /F 10 Tf 10 90 Td /H1 << /MCID 0 >> BDC (Title) Tj EMC ET " ++
        "BT /F 10 Tf 10 70 Td /P << /MCID 1 >> BDC (Hello) Tj EMC /Span << /MCID 2 >> BDC ( world) Tj EMC ET " ++
        "/Figure << /MCID 5 >> BDC 100 10 5 5 re f EMC " ++
        "/Artifact BMC BT /F 10 Tf 150 5 Td (page 1) Tj ET EMC " ++
        "BT /F 10 Tf 120 50 Td (stray) Tj ET";
    const o = try Opened.open(a, try tagged(a, "/StructTreeRoot 6 0 R /MarkInfo << /Marked true >>", &.{content}, &.{
        "<< /Type /StructTreeRoot /K 7 0 R >>",
        "<< /S /Document /Pg 3 0 R /K [8 0 R 9 0 R 10 0 R 11 0 R 12 0 R] >>",
        "<< /S /H1 /K 0 >>",
        "<< /S /P /K [1 2] >>",
        "<< /S /P /K 3 >>",
        "<< /S /P /K 4 >>",
        "<< /S /Figure /Alt (A cat) /K 5 >>",
    }));
    defer o.close();
    const got = try o.text(a, 0);
    try testing.expectEqualStrings("Title\nHello world\ntop\nbottom\nA cat\n", got[0]);
    // Only the stray line is left out: the artifact is not content.
    try testing.expectEqual(@as(usize, 1), got[1]);
}

test "tables, lists, replacement text, runs that run together or do not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A table of two rows; a list item (label and body, one line); a paragraph
    // in three runs, the first two of one word and the third on another line;
    // and a paragraph that has `/ActualText` over two runs.
    const content =
        "BT /F 10 Tf 10 90 Td /TD << /MCID 0 >> BDC (a1) Tj EMC ET BT /F 10 Tf 60 90 Td /TD << /MCID 1 >> BDC (b1) Tj EMC ET " ++
        "BT /F 10 Tf 10 80 Td /TD << /MCID 2 >> BDC (a2) Tj EMC ET BT /F 10 Tf 60 80 Td /TD << /MCID 3 >> BDC (b2) Tj EMC ET " ++
        "BT /F 10 Tf 10 70 Td /Lbl << /MCID 4 >> BDC (1.) Tj EMC ET BT /F 10 Tf 30 70 Td /LBody << /MCID 5 >> BDC (item) Tj EMC ET " ++
        "BT /F 10 Tf 10 60 Td /Span << /MCID 6 >> BDC (Wor) Tj EMC /Span << /MCID 7 >> BDC (d) Tj EMC 0 -10 Td /Span << /MCID 8 >> BDC (next) Tj EMC ET " ++
        "BT /F 10 Tf 10 30 Td /Span << /MCID 9 >> BDC (a) Tj EMC /Span << /MCID 10 >> BDC (b) Tj EMC ET";
    const o = try Opened.open(a, try tagged(a, "/StructTreeRoot 6 0 R", &.{content}, &.{
        "<< /Type /StructTreeRoot /K 7 0 R >>",
        "<< /S /Document /Pg 3 0 R /K [8 0 R 11 0 R 15 0 R 20 0 R] >>",
        "<< /S /Table /K [9 0 R 10 0 R] >>",
        "<< /S /TR /K [16 0 R 17 0 R] >>",
        "<< /S /TR /K [18 0 R 19 0 R] >>",
        "<< /S /L /K [12 0 R] >>",
        "<< /S /LI /K [13 0 R 14 0 R] >>",
        "<< /S /Lbl /K 4 >>",
        "<< /S /LBody /K 5 >>",
        "<< /S /P /K [6 7 8] >>",
        "<< /S /TD /K 0 >>",
        "<< /S /TD /K 1 >>",
        "<< /S /TD /K 2 >>",
        "<< /S /TD /K 3 >>",
        "<< /S /P /ActualText (fi) /K [9 10] >>",
    }));
    defer o.close();
    const got = try o.text(a, 0);
    try testing.expectEqualStrings("a1\tb1\na2\tb2\n1. item\nWord next\nfi\n", got[0]);
    try testing.expectEqual(@as(usize, 0), got[1]);
}

test "an MCID is the page's own, and content in a form is found through its stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two pages that both have an MCID 0. On the second, 1 is drawn by a form.
    // Objects: 1 to 2, pages 3 and 5 with contents 4 and 6, font 7, form 8,
    // the tree from 9.
    const inside = "BT /F 10 Tf 10 50 Td /P << /MCID 1 >> BDC (in a form) Tj EMC ET";
    const form = try std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Form /BBox [0 0 200 100] /Resources << /Font << /F 7 0 R >> >> /Length {d} >>\nstream\n{s}\nendstream", .{ inside.len, inside });
    const o = try Opened.open(a, try tagged(a, "/StructTreeRoot 9 0 R", &.{
        "BT /F 10 Tf 10 50 Td /P << /MCID 0 >> BDC (first page) Tj EMC ET",
        "BT /F 10 Tf 10 50 Td /P << /MCID 0 >> BDC (second page) Tj EMC ET /Fm Do",
    }, &.{
        form,
        "<< /Type /StructTreeRoot /K [10 0 R 11 0 R 12 0 R] >>",
        "<< /S /P /Pg 3 0 R /K 0 >>",
        "<< /S /P /Pg 5 0 R /K 0 >>",
        "<< /S /P /Pg 5 0 R /K << /Type /MCR /MCID 1 /Stm 8 0 R >> >>",
    }));
    defer o.close();
    const first = try o.text(a, 0);
    try testing.expectEqualStrings("first page\n", first[0]);
    try testing.expectEqual(@as(usize, 0), first[1]);
    // Each run is given by the element of its own page.
    var rend = pdf.Renderer.init(&o.doc, .{});
    defer rend.deinit();
    var second_list = try rend.render(testing.allocator, pdf.pages.page(&o.doc, o.list, 1).?);
    defer second_list.deinit();
    const reading = try structure.order(a, o.tree.?, 1, &second_list);
    try testing.expectEqual(@as(usize, 2), reading.pieces.len);
    try testing.expectEqual(@as(?usize, 1), reading.pieces[0].run.element.page);
    const second = try o.text(a, 1);
    try testing.expectEqualStrings("second page\nin a form\n", second[0]);
    try testing.expectEqual(@as(usize, 0), second[1]);
}
