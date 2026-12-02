// SPDX-License-Identifier: LGPL-2.0-or-later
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

    fn provider(self: *Maps) pdf.cmap.Provider {
        return .{ .ptr = self, .vtable = &.{ .name = "test", .find = find } };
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
