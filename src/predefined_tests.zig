// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Fonts with predefined CMaps (ISO 32000-1 9.7.5.2), through a provider of the
//! tests' own: what a font does with the map, and what it says when the map is
//! not there.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const display = pdf.display;
const it = @import("interp_tests.zig");

const Maps = struct {
    maps: []const struct { name: []const u8, map: pdf.cmap.Packed },

    fn find(ptr: *anyopaque, name: []const u8) ?pdf.cmap.Packed {
        const self: *Maps = @ptrCast(@alignCast(ptr));
        for (self.maps) |m| if (std.mem.eql(u8, m.name, name)) return m.map;
        return null;
    }

    fn unicode(_: *anyopaque, ordering: []const u8, cid: u32) ?[]const u8 {
        // Japan1: CID 231 is "a", 633 is a full stop, 635 "b"; GB1: only CID 231, as "g".
        if (std.mem.eql(u8, ordering, "Japan1")) {
            if (cid == 231) return "a";
            if (cid == 633) return "\xe3\x80\x82";
            if (cid == 635) return "b";
        }
        if (std.mem.eql(u8, ordering, "Japan1") and cid == 0) return "Z";
        if (std.mem.eql(u8, ordering, "GB1") and cid == 231) return "g";
        if (std.mem.eql(u8, ordering, "KR") and cid == 231) return "k";
        return null;
    }

    fn provider(self: *Maps) pdf.cmap.Provider {
        return .{ .ptr = self, .vtable = &.{ .name = "test", .find = find, .unicode = unicode } };
    }
};

// A map like Shift-JIS's: bytes 20 to 7E alone, and 8140 on in pairs.
const spaces = [_]pdf.cmap.PackedSpace{ .{ .lo = 0x20, .hi = 0x7E, .bytes = 1 }, .{ .lo = 0x8140, .hi = 0x9FFC, .bytes = 2 } };
const one = [_]pdf.cmap.PackedRun{.{ .lo = 0x20, .span = 0x5E, .cid = 231 }};
const two = [_]pdf.cmap.PackedRun{.{ .lo = 0x8140, .span = 0x3E, .cid = 633 }};
const horizontal: pdf.cmap.Packed = .{ .spaces = &spaces, .runs = .{ &one, &two, &.{}, &.{} } };
const vertical_over = [_]pdf.cmap.PackedRun{.{ .lo = 0x8141, .span = 0, .cid = 7887 }};
const vertical: pdf.cmap.Packed = .{ .use = "Test-H", .wmode = 1, .runs = .{ &.{}, &vertical_over, &.{}, &.{} } };

fn font(a: Allocator, encoding: []const u8) ![3][]const u8 {
    const unicode = "/CIDInit begincmap 1 begincodespacerange <00> <FFFF> endcodespacerange endcmap";
    return .{
        try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding {s} /DescendantFonts [6 0 R] >>", .{encoding}),
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 2 >> /DW 1000 /W [231 [500] 633 634 700] >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ unicode.len, unicode }),
    };
}

fn render(a: Allocator, content: []const u8, encoding: []const u8, provider: ?pdf.cmap.Provider) !*it.Rendered {
    const objects = try font(a, encoding);
    const bytes = try it.page(a, content, "/Font << /F1 5 0 R >>", &objects, "");
    const r = try testing.allocator.create(it.Rendered);
    errdefer testing.allocator.destroy(r);
    r.doc = try pdf.Document.open(testing.allocator, bytes, .{ .cmaps = provider });
    errdefer r.doc.deinit();
    r.rend = pdf.Renderer.init(&r.doc, .{});
    errdefer r.rend.deinit();
    const list = try pdf.pages.PageList.build(&r.doc);
    r.list = try r.rend.render(testing.allocator, pdf.pages.page(&r.doc, list, 0).?);
    return r;
}

test "a predefined CMap gives the code lengths, the CIDs and so the widths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var maps: Maps = .{ .maps = &.{.{ .name = "Test-H", .map = horizontal }} };
    // A one-byte code, a two-byte one, the same code's second byte read alone is
    // not a code, and one that the map does not have.
    const r = try render(arena.allocator(), "BT /F1 10 Tf 10 50 Td <41 8142 7E 9000 20 8140> Tj ET", "/Test-H", maps.provider());
    defer it.done(r);
    const t = r.list.commands[0].text;
    try testing.expect(!t.vertical);
    try testing.expectEqual(@as(usize, 6), t.glyphs.len);
    try testing.expectEqual(@as(u32, 0x41), t.glyphs[0].code);
    try testing.expectEqual(@as(u32, 231 + 0x21), t.glyphs[0].cid);
    try testing.expectEqual(@as(u32, 0x8142), t.glyphs[1].code);
    try testing.expectEqual(@as(u32, 635), t.glyphs[1].cid);
    try testing.expectEqual(@as(u32, 231 + 0x5E), t.glyphs[2].cid);
    // The code is in the code space but not in the map: CID 0, the notdef glyph.
    try testing.expectEqual(@as(u32, 0), t.glyphs[3].cid);
    // The widths come by CID: 231 is 500, 633 to 634 is 700, and CID 635 has the default.
    try testing.expectApproxEqAbs(@as(f64, 1.0), t.glyphs[1].advance, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.5), t.glyphs[4].advance, 1e-12);
    try testing.expectApproxEqAbs(@as(f64, 0.7), t.glyphs[5].advance, 1e-12);
    try testing.expect(!r.list.omissions.cmap);
}

test "a vertical predefined CMap adds to its horizontal one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var maps: Maps = .{ .maps = &.{ .{ .name = "Test-H", .map = horizontal }, .{ .name = "Test-V", .map = vertical }, .{ .name = "Odd", .map = vertical } } };
    for ([_][]const u8{ "/Test-V", "/Odd" }) |name| {
        const r = try render(arena.allocator(), "BT /F1 10 Tf 10 50 Td <8141 8142 41> Tj ET", name, maps.provider());
        defer it.done(r);
        const t = r.list.commands[0].text;
        // "Odd" is vertical because its map says WMode 1, not by its name.
        try testing.expect(t.vertical);
        try testing.expectEqual(@as(u32, 7887), t.glyphs[0].cid);
        try testing.expectEqual(@as(u32, 635), t.glyphs[1].cid);
        try testing.expectEqual(@as(u32, 231 + 0x21), t.glyphs[2].cid);
        // "Odd" adds to Test-H as well, so its code space is there.
        try testing.expect(!r.list.omissions.cmap);
    }
}

test "without the map the codes are the CIDs, and the display list says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var none: Maps = .{ .maps = &.{} };
    var some: Maps = .{ .maps = &.{.{ .name = "Test-H", .map = horizontal }} };
    const Case = struct { []const u8, ?pdf.cmap.Provider, bool };
    for ([_]Case{
        // No provider, one without the name, and the name found.
        .{ "/Test-H", null, true },
        .{ "/Test-H", none.provider(), true },
        .{ "/Test-H", some.provider(), false },
        // Identity is never looked up.
        .{ "/Identity-H", null, false },
        .{ "/Identity-V", none.provider(), false },
    }) |case| {
        const r = try render(a, "BT /F1 10 Tf 10 50 Td <8141 0042> Tj ET", case[0], case[1]);
        defer it.done(r);
        try testing.expectEqual(case[2], r.list.omissions.cmap);
        if (case[2]) {
            // Two bytes each, the code as CID.
            const t = r.list.commands[0].text;
            try testing.expectEqual(@as(usize, 2), t.glyphs.len);
            try testing.expectEqual(@as(u32, 0x8141), t.glyphs[0].cid);
        }
    }
}

test "an embedded CMap that adds to a predefined one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = "/Test-H usecmap /WMode 1 def 1 begincidchar <8142> 9000 endcidchar";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding 8 0 R /DescendantFonts [6 0 R] >>",
        "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Japan1) /Supplement 2 >> /DW 1000 >>",
        "<< /Length 0 >>\nstream\n\nendstream",
        try std.fmt.allocPrint(a, "<< /Type /CMap /CMapName /Mine /Length {d} >>\nstream\n{s}\nendstream", .{ own.len, own }),
    };
    const bytes = try it.page(a, "BT /F1 10 Tf 10 50 Td <8142 8140 41> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
    var maps: Maps = .{ .maps = &.{.{ .name = "Test-H", .map = horizontal }} };
    for ([_]?pdf.cmap.Provider{ maps.provider(), null }) |provider| {
        var doc = try pdf.Document.open(testing.allocator, bytes, .{ .cmaps = provider });
        defer doc.deinit();
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
        defer dl.deinit();
        const t = dl.commands[0].text;
        // Its WMode is read from the CMap's own text.
        try testing.expect(t.vertical);
        // Its own entry wins either way.
        try testing.expectEqual(@as(u32, 9000), t.glyphs[0].cid);
        if (provider != null) {
            try testing.expectEqual(@as(u32, 633), t.glyphs[1].cid);
            try testing.expectEqual(@as(u32, 231 + 0x21), t.glyphs[2].cid);
            try testing.expect(!dl.omissions.cmap);
        } else {
            // The base is not there: its codes and its one-byte space are lost.
            try testing.expect(dl.omissions.cmap);
        }
    }
}

test "a hostile provider answer is bounded: loops and long chains end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var loop: Maps = .{ .maps = &.{ .{ .name = "A-H", .map = .{ .use = "B-H" } }, .{ .name = "B-H", .map = .{ .use = "A-H" } } } };
    const r = try render(arena.allocator(), "BT /F1 10 Tf <0041> Tj ET", "/A-H", loop.provider());
    defer it.done(r);
    try testing.expect(r.list.omissions.cmap);
    try testing.expectEqual(@as(usize, 1), r.list.commands[0].text.glyphs.len);
}

fn fontWith(a: Allocator, encoding: []const u8, ordering: []const u8, to_unicode: ?[]const u8, program: bool) ![]u8 {
    return fontOf(a, encoding, "Adobe", ordering, to_unicode, program, "<8142 20 8140 9000>");
}

fn fontOf(a: Allocator, encoding: []const u8, registry: []const u8, ordering: []const u8, to_unicode: ?[]const u8, program: bool, shown: []const u8) ![]u8 {
    var objects: std.ArrayList([]const u8) = .empty;
    const tu: []const u8 = if (to_unicode != null) " /ToUnicode 9 0 R" else "";
    const fd: []const u8 = if (program) " /FontDescriptor 8 0 R" else "";
    try objects.append(a, try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding {s} /DescendantFonts [6 0 R]{s} >>", .{ encoding, tu }));
    try objects.append(a, try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Fake /CIDSystemInfo << /Registry ({s}) /Ordering ({s}) /Supplement 6 >> /DW 1000{s} >>", .{ registry, ordering, fd }));
    try objects.append(a, "<< /Length 0 >>\nstream\n\nendstream");
    try objects.append(a, "<< /Type /FontDescriptor /FontName /Fake /Flags 4 /FontFile3 10 0 R /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>");
    try objects.append(a, if (to_unicode) |t| try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ t.len, t }) else "null");
    try objects.append(a, "<< /Length 0 /Subtype /CIDFontType0C >>\nstream\n\nendstream");
    const content = try std.fmt.allocPrint(a, "BT /F1 10 Tf 10 50 Td {s} Tj ET", .{shown});
    return it.page(a, content, "/Font << /F1 5 0 R >>", objects.items, "");
}

fn textsOf(a: Allocator, bytes: []const u8, provider: ?pdf.cmap.Provider) ![4][]const u8 {
    var doc = try pdf.Document.open(testing.allocator, bytes, .{ .cmaps = provider });
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const t = dl.commands[0].text;
    var out: [4][]const u8 = undefined;
    for (&out, t.glyphs[0..4]) |*o, g| o.* = try a.dupe(u8, g.text);
    return out;
}

test "Unicode of a CID comes from the collection, and ToUnicode comes first (9.10.2)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var maps: Maps = .{ .maps = &.{.{ .name = "Test-H", .map = horizontal }} };
    // Codes: 8142 is CID 635, 20 is CID 231 + 0, 8140 is CID 633, 9000 has no CID (0).
    const plain = try textsOf(a, try fontWith(a, "/Test-H", "Japan1", null, false), maps.provider());
    try testing.expectEqualStrings("b", plain[0]);
    try testing.expectEqualStrings("a", plain[1]);
    try testing.expectEqualStrings("\xe3\x80\x82", plain[2]);
    // A CID that is 0 has no text, though 0 may have some in the data.
    try testing.expectEqualStrings("", plain[3]);
    // Another collection reads its own file.
    const gb = try textsOf(a, try fontWith(a, "/Test-H", "GB1", null, false), maps.provider());
    try testing.expectEqualStrings("", gb[0]);
    try testing.expectEqualStrings("g", gb[1]);
    // A collection that is not one of Adobe's four or five gets nothing.
    const other = try textsOf(a, try fontWith(a, "/Test-H", "Identity", null, false), maps.provider());
    for (other) |t| try testing.expectEqualStrings("", t);
    // ToUnicode first, for the codes it has.
    const tu = "1 beginbfchar <8142> <0058> endbfchar";
    const first = try textsOf(a, try fontWith(a, "/Test-H", "Japan1", tu, false), maps.provider());
    try testing.expectEqualStrings("X", first[0]);
    try testing.expectEqualStrings("a", first[1]);
    // Without a provider there is no data, and no text from the CIDs.
    const none = try textsOf(a, try fontWith(a, "/Identity-H", "Japan1", null, false), null);
    for (none) |t| try testing.expectEqualStrings("", t);
    // An Identity-H font of the collection finds it through the CIDs (the code is the CID).
    const identity = try textsOf(a, try fontWith(a, "/Identity-H", "Japan1", null, false), maps.provider());
    try testing.expectEqualStrings("", identity[0]);
}

test "a font whose CMap is missing gets no text from its codes as CIDs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Codes 8142 and 8140 would be taken as CIDs 33090 and 33088: wrong, so not used. Here the
    // provider has the Unicode but not the CMap.
    var maps: Maps = .{ .maps = &.{} };
    const got = try textsOf(a, try fontWith(a, "/Test-H", "Japan1", null, false), maps.provider());
    for (got) |t| try testing.expectEqualStrings("", t);
}

test "Font.collection says the registry, ordering and supplement, and whether it is embedded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |embedded| {
        const bytes = try fontWith(a, "/Identity-H", "Japan1", null, embedded);
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const dict = doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?;
        const f = try pdf.font.Font.load(&doc, dict, 5);
        const col = f.collection.?;
        try testing.expectEqualStrings("Adobe", col.registry);
        try testing.expectEqualStrings("Japan1", col.ordering);
        try testing.expectEqual(@as(i64, 6), col.supplement);
        try testing.expect(col.isAdobeCjk());
        try testing.expectEqual(embedded, col.embedded);
    }
    // A font with none, and one that says Identity.
    const bytes = try it.page(a, "BT ET", "/Font << /F1 5 0 R >>", &.{ "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding /Identity-H /DescendantFonts [6 0 R] >>", "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> >>" }, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const f = try pdf.font.Font.load(&doc, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?, 5);
    try testing.expect(!f.collection.?.isAdobeCjk());
}

test "only Adobe's collections have Unicode by CID, and each one's own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var maps: Maps = .{ .maps = &.{.{ .name = "Test-H", .map = horizontal }} };
    // KR is one of the five.
    const kr = try textsOf(a, try fontWith(a, "/Test-H", "KR", null, false), maps.provider());
    try testing.expectEqualStrings("k", kr[1]);
    // Another registry with the same ordering is not.
    const other = try textsOf(a, try fontOf(a, "/Test-H", "Other", "Japan1", null, false, "<8142 20 8140 9000>"), maps.provider());
    for (other) |t| try testing.expectEqualStrings("", t);
}

test "without its CMap a font's codes are not looked up as CIDs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 00E7 as a CID is 231, which the provider has text for: that would be wrong
    // here, where the code is only taken for the CID because no CMap was found.
    var none: Maps = .{ .maps = &.{} };
    const lost = try textsOf(a, try fontOf(a, "/Test-H", "Adobe", "Japan1", null, false, "<00E7 00E7 00E7 00E7>"), none.provider());
    for (lost) |t| try testing.expectEqualStrings("", t);
    // With an Identity CMap the code is the CID, and there is text.
    const found = try textsOf(a, try fontOf(a, "/Identity-H", "Adobe", "Japan1", null, false, "<00E7 00E7 00E7 00E7>"), none.provider());
    try testing.expectEqualStrings("a", found[0]);
}

test "a font with an empty CIDSystemInfo has no collection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "BT ET", "/Font << /F1 5 0 R >>", &.{ "<< /Type /Font /Subtype /Type0 /BaseFont /Fake /Encoding /Identity-H /DescendantFonts [6 0 R] >>", "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Fake /CIDSystemInfo << >> >>" }, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const f = try pdf.font.Font.load(&doc, doc.resolve(.{ .ref = .{ .num = 5, .gen = 0 } }).asDict().?, 5);
    try testing.expect(f.collection == null);
}

test "an embedded Type 1 font with no Encoding gives text by its own encoding (decision 0011)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = "%!PS-AdobeFont-1.0\n/Encoding 256 array\n0 1 255 {1 index exch /.notdef put} for\ndup 12 /fi put\ndup 123 /endash put\ndup 65 /B put\nreadonly def\ncurrentfile eexec\n";
    const objects = [_][]const u8{
        "<< /Type /Font /Subtype /Type1 /BaseFont /CMR10 /FirstChar 0 /LastChar 255 /FontDescriptor 6 0 R >>",
        "<< /Type /FontDescriptor /FontName /CMR10 /Flags 4 /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile 7 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ program.len, program }),
    };
    const bytes = try it.page(a, "BT /F1 10 Tf 10 50 Td <0C 7B 41 43> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    const g = dl.commands[0].text.glyphs;
    try testing.expectEqualStrings("\xef\xac\x81", g[0].text); // fi
    try testing.expectEqualStrings("\xe2\x80\x93", g[1].text); // en dash
    // The program's name wins over the guess from StandardEncoding (code 65 is /B here),
    // and a code it does not name keeps the guess.
    try testing.expectEqualStrings("B", g[2].text);
    try testing.expectEqualStrings("C", g[3].text);
}

test "a program's encoding does not override Differences, nor a named base encoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const program = "/Encoding 256 array\ndup 12 /fi put\ndup 13 /fl put\nreadonly def\ncurrentfile eexec\n";
    for ([_][]const u8{ "/Encoding << /Type /Encoding /Differences [12 /A] >>", "/Encoding /WinAnsiEncoding" }) |enc| {
        const objects = [_][]const u8{
            try std.fmt.allocPrint(a, "<< /Type /Font /Subtype /Type1 /BaseFont /CMR10 {s} /FontDescriptor 6 0 R >>", .{enc}),
            "<< /Type /FontDescriptor /FontName /CMR10 /Flags 4 /FontBBox [0 0 1000 1000] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 /FontFile 7 0 R >>",
            try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ program.len, program }),
        };
        const bytes = try it.page(a, "BT /F1 10 Tf <0C 0D> Tj ET", "/Font << /F1 5 0 R >>", &objects, "");
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, list, 0).?);
        defer dl.deinit();
        const g = dl.commands[0].text.glyphs;
        if (std.mem.indexOf(u8, enc, "Differences") != null) {
            try testing.expectEqualStrings("A", g[0].text);
        } else {
            // WinAnsi names no glyph at code 12: it is not the program's to say.
            try testing.expect(!std.mem.eql(u8, "\xef\xac\x81", g[0].text));
        }
    }
}
