// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Tests of `Document` on small PDFs built in memory.

const std = @import("std");
const pdf = @import("root.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;

/// A PDF with the given object bodies (object 1 is `bodies[0]`), a classic
/// cross-reference table and a trailer naming object 1 as the catalog.
fn build(a: Allocator, bodies: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    const offsets = try a.alloc(usize, bodies.len);
    for (bodies, 0..) |b, i| {
        offsets[i] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, b });
    }
    const xref_at = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offsets) |o| try out.print(a, "{d:0>10} 00000 n \n", .{o});
    try out.print(a, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ bodies.len + 1, xref_at });
    return out.items;
}

const simple = [_][]const u8{
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>",
};

test "a simple file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &simple);
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    const cat = doc.catalog().?;
    try testing.expectEqualStrings("Catalog", doc.getName(cat, "Type").?);
    const pages = doc.getDict(cat, "Pages").?;
    try testing.expectEqual(@as(i64, 1), doc.getInt(pages, "Count").?);
    const page = doc.getObject(3).asDict().?;
    try testing.expectEqual(@as(usize, 4), doc.getArray(page, "MediaBox").?.len);
    // A reference to an object that does not exist is null (7.3.9).
    try testing.expect(doc.getObject(99) == .null);
    try testing.expect(doc.getObject(0) == .null);
}

test "a reference with the wrong generation is null, unless the file was repaired" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try build(a, &simple);
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(doc.resolve(.{ .ref = .{ .num = 3 } }) == .dict);
    try testing.expect(doc.resolve(.{ .ref = .{ .num = 3, .gen = 1 } }) == .null);
    // The same through a dictionary.
    try testing.expect(doc.get(.{ .entries = &.{.{ .key = "K", .value = .{ .ref = .{ .num = 3, .gen = 2 } } }} }, "K") == null);
    // Without its cross-reference data the file is repaired, and any generation is taken.
    const broken = try std.mem.replaceOwned(u8, a, bytes, "startxref", "startxxxx");
    var again = try pdf.Document.open(testing.allocator, broken, .{});
    defer again.deinit();
    try testing.expect(again.repaired);
    try testing.expect(again.resolve(.{ .ref = .{ .num = 3, .gen = 1 } }) == .dict);
}

test "streams: direct length, wrong length, indirect length" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Length 5 >>\nstream\nhello\nendstream",
        "<< /Length 99 >>\nstream\nworld\nendstream", // too long: scan for endstream
        "<< /Length 6 0 R >>\nstream\r\nthere\r\nendstream",
        "5",
        "<< /Length 4 0 R >>\nstream\nloop\nendstream", // length refers to another stream: not an integer
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqualStrings("hello", doc.getObject(3).stream.data);
    try testing.expectEqualStrings("world", doc.getObject(4).stream.data);
    try testing.expectEqualStrings("there", doc.getObject(5).stream.data);
    try testing.expectEqualStrings("loop", doc.getObject(7).stream.data);
}

test "streams: a correct /Length keeps data that contains endstream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "<< /Length 18 >>\nstream\nbefore endstream x\nendstream",
        "<< /Length 5 0 R >>\nstream\nbefore endstream x\nendstream",
        "18",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqualStrings("before endstream x", doc.getObject(3).stream.data);
    try testing.expectEqualStrings("before endstream x", doc.getObject(4).stream.data);
}

test "incremental update: the newest version of an object wins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try build(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "(old)",
    });
    const prev = std.mem.lastIndexOf(u8, first, "xref\n0 4").?;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, first);
    const new_at = out.items.len;
    try out.appendSlice(a, "3 0 obj\n(new)\nendobj\n");
    const xref_at = out.items.len;
    try out.print(a, "xref\n3 1\n{d:0>10} 00000 n \ntrailer\n<< /Size 4 /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ new_at, prev, xref_at });
    var doc = try pdf.Document.open(testing.allocator, out.items, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    try testing.expectEqualStrings("new", doc.getObject(3).string);
    try testing.expectEqualStrings("Catalog", doc.getName(doc.catalog().?, "Type").?);
}

test "a loop in the /Prev chain ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try build(a, &simple);
    const at = std.mem.lastIndexOf(u8, base, "xref\n0 4").?;
    const patched = try std.mem.replaceOwned(u8, a, base, "/Root 1 0 R >>", try std.fmt.allocPrint(a, "/Root 1 0 R /Prev {d} >>", .{at}));
    var doc = try pdf.Document.open(testing.allocator, patched, .{});
    defer doc.deinit();
    try testing.expect(doc.catalog() != null);
    // The loop is noticed. Without that, the chain would run into
    // max_sections and the file would be repaired.
    try testing.expect(!doc.repaired);
}

test "cross-reference stream and object stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Object stream 4 holds objects 1 (catalog), 2 (pages) and 3 (a page).
    const objs = "<< /Type /Catalog /Pages 2 0 R >> << /Type /Pages /Kids [3 0 R] /Count 1 >> << /Type /Page /Parent 2 0 R >>";
    const o1 = "<< /Type /Catalog /Pages 2 0 R >>".len;
    const o2 = "<< /Type /Pages /Kids [3 0 R] /Count 1 >>".len;
    const header = try std.fmt.allocPrint(a, "1 0 2 {d} 3 {d} ", .{ o1 + 1, o1 + 1 + o2 + 1 });
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.5\n");
    const stm_at = out.items.len;
    try out.print(a, "4 0 obj\n<< /Type /ObjStm /N 3 /First {d} /Length {d} >>\nstream\n{s}{s}\nendstream\nendobj\n", .{ header.len, header.len + objs.len, header, objs });
    const xs_at = out.items.len;
    // W [1 2 1]: type, offset or stream number, generation or index. Objects 0..5.
    const rows = [_][4]u8{
        .{ 0, 0, 0, 255 }, // 0 free
        .{ 2, 0, 4, 0 }, // 1 in stream 4, index 0
        .{ 2, 0, 4, 1 }, // 2
        .{ 2, 0, 4, 2 }, // 3
        .{ 1, @intCast(stm_at >> 8), @intCast(stm_at & 255), 0 }, // 4 the object stream
        .{ 1, @intCast(xs_at >> 8), @intCast(xs_at & 255), 0 }, // 5 this xref stream
    };
    var table: [24]u8 = undefined;
    for (rows, 0..) |r, i| @memcpy(table[i * 4 .. i * 4 + 4], &r);
    try out.print(a, "5 0 obj\n<< /Type /XRef /Size 6 /W [1 2 1] /Root 1 0 R /Length 24 >>\nstream\n", .{});
    try out.appendSlice(a, &table);
    try out.print(a, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{xs_at});
    var doc = try pdf.Document.open(testing.allocator, out.items, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    const cat = doc.catalog().?;
    try testing.expectEqualStrings("Catalog", doc.getName(cat, "Type").?);
    const page = doc.getObject(3).asDict().?;
    try testing.expectEqualStrings("Page", doc.getName(page, "Type").?);
    try testing.expect(doc.xref.get(3).? == .compressed);
    // An object in a stream has generation 0.
    try testing.expect(doc.resolve(.{ .ref = .{ .num = 3 } }) == .dict);
    try testing.expect(doc.resolve(.{ .ref = .{ .num = 3, .gen = 1 } }) == .null);
}

test "repair: wrong startxref, garbage offsets, truncated tail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try build(a, &simple);

    // startxref points into the middle of nowhere.
    const bad_start = try std.mem.replaceOwned(u8, a, good, "startxref\n", "startxref\n9");
    var d1 = try pdf.Document.open(testing.allocator, bad_start, .{});
    defer d1.deinit();
    try testing.expect(d1.repaired);
    try testing.expect(d1.catalog() != null);
    try testing.expect(d1.getObject(3).asDict() != null);

    // The table claims wrong offsets for every object.
    const bad_offsets = try std.mem.replaceOwned(u8, a, good, "0000000009 00000 n", "0000000777 00000 n");
    var d2 = try pdf.Document.open(testing.allocator, bad_offsets, .{});
    defer d2.deinit();
    try testing.expect(d2.catalog() != null);
    try testing.expect(d2.getObject(2).asDict() != null);

    // The file is cut off before the table and trailer: the catalog is found by type.
    const cut = good[0..std.mem.indexOf(u8, good, "xref\n").?];
    var d3 = try pdf.Document.open(testing.allocator, cut, .{});
    defer d3.deinit();
    try testing.expect(d3.repaired);
    try testing.expectEqualStrings("Catalog", d3.getName(d3.catalog().?, "Type").?);
}

test "junk before the header shifts offsets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try build(a, &simple);
    const shifted = try std.mem.concat(a, u8, &.{ "GARBAGE BEFORE THE HEADER\n", good });
    var doc = try pdf.Document.open(testing.allocator, shifted, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    try testing.expectEqualStrings("Page", doc.getName(doc.getObject(3).asDict().?, "Type").?);
}

test "errors: not a PDF, no catalog, unsupported encryption, too large" {
    try testing.expectError(error.NotPdf, pdf.Document.open(testing.allocator, "hello, world", .{}));
    try testing.expectError(error.NotPdf, pdf.Document.open(testing.allocator, "", .{}));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NoCatalog, pdf.Document.open(testing.allocator, try build(a, &.{"<< /Type /Pages >>"}), .{}));
    // A handler that is not the standard one is refused, not misread.
    const enc = try std.mem.replaceOwned(u8, a, try build(a, &simple), "/Root 1 0 R >>", "/Root 1 0 R /Encrypt << /Filter /Adobe.PubSec /V 4 >> >>");
    try testing.expectError(error.UnsupportedEncryption, pdf.Document.open(testing.allocator, enc, .{}));
    try testing.expectError(error.InputTooLarge, pdf.Document.open(testing.allocator, try build(a, &simple), .{ .max_bytes = 10 }));
}

test "openReader owns its bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &simple);
    var r: std.Io.Reader = .fixed(bytes);
    var doc = try pdf.Document.openReader(testing.allocator, &r, .{});
    defer doc.deinit();
    try testing.expect(doc.catalog() != null);
}

test "references that loop do not hang" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        "4 0 R",
        "3 0 R",
        "<< /Self 5 0 R >>",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(doc.resolve(.{ .ref = .{ .num = 3 } }) == .null);
    try testing.expect(doc.getObject(5).asDict() != null);
}

test "damaged files never crash (seeded mutation)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try build(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /MediaBox [0 0 10 10] >>",
        "<< /Length 12 >>\nstream\n0 0 m 5 5 l\nendstream",
    });
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var i: usize = 0;
    while (i < 400) : (i += 1) {
        const copy = try a.dupe(u8, good);
        const flips = rnd.intRangeAtMost(usize, 1, 8);
        for (0..flips) |_| copy[rnd.uintLessThan(usize, copy.len)] = rnd.int(u8);
        const len = if (rnd.boolean()) copy.len else rnd.uintLessThan(usize, copy.len) + 1;
        var doc = pdf.Document.open(testing.allocator, copy[0..len], .{}) catch continue;
        defer doc.deinit();
        _ = doc.catalog();
        var n: u32 = 0;
        while (n < 6) : (n += 1) {
            const o = doc.getObject(n);
            if (o == .stream) _ = doc.streamData(o.stream) catch {};
        }
    }
}

test "page tree: inheritance, nesting, wrong counts, cycles" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 5 0 R 2 0 R] /Count 99 /MediaBox [0 0 300 400] /Rotate 90 /Resources << /Font << >> >> >>",
        "<< /Type /Pages /Parent 2 0 R /Kids [4 0 R] /Count 1 /MediaBox [0 0 100 50] >>",
        "<< /Type /Page /Parent 3 0 R >>",
        "<< /Type /Page /Parent 2 0 R /CropBox [50 50 5000 5000] /Rotate -90 >>",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expectEqual(@as(usize, 2), list.entries.len); // /Count 99 is ignored; the cycle (2 0 R) ends
    const p1 = pdf.pages.page(&doc, list, 0).?;
    try testing.expectEqual(@as(f64, 100), p1.media_box.width()); // nearest /MediaBox wins
    try testing.expectEqual(@as(u16, 90), p1.rotate); // inherited from the root
    try testing.expect(p1.resources.has("Font"));
    const s1 = p1.displaySize();
    try testing.expectEqual(@as(f64, 50), s1.w); // rotated: width and height swap
    const p2 = pdf.pages.page(&doc, list, 1).?;
    try testing.expectEqual(@as(u16, 270), p2.rotate); // -90 is 270
    try testing.expectEqual(@as(f64, 250), p2.crop_box.width()); // clipped to the media box
    try testing.expect(pdf.pages.page(&doc, list, 2) == null);
}

test "page contents: one stream, several streams, none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>",
        "<< /Type /Page /Contents 6 0 R >>",
        "<< /Type /Page /Contents [6 0 R 7 0 R] >>",
        "<< /Type /Page >>",
        "<< /Length 3 >>\nstream\n0 g\nendstream",
        "<< /Length 6 >>\nstream\n1 0 0 RG\nendstream",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expectEqualStrings("0 g", try pdf.pages.contents(&doc, arena.allocator(), pdf.pages.page(&doc, list, 0).?));
    try testing.expectEqualStrings("0 g\n1 0 0 RG\n", try pdf.pages.contents(&doc, arena.allocator(), pdf.pages.page(&doc, list, 1).?));
    try testing.expectEqualStrings("", try pdf.pages.contents(&doc, arena.allocator(), pdf.pages.page(&doc, list, 2).?));
}

test "page resources given as an indirect object, inherited" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /Resources 5 0 R >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Type /Page /Parent 2 0 R /Resources 6 0 R >>",
        "<< /Font << /F1 7 0 R >> >>",
        "<< /XObject << >> >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expect(pdf.pages.page(&doc, list, 0).?.resources.has("Font")); // inherited, through a reference
    try testing.expect(pdf.pages.page(&doc, list, 1).?.resources.has("XObject")); // its own, through a reference
}

test "xref table object numbers past 2^32 do not overflow" {
    const bytes = "%PDF-1.7\nxref\n4294967295 2\n0000000000 00000 f \n0000000000 00000 f \ntrailer\n<<>>\nstartxref\n9\n%%EOF\n";
    try testing.expectError(error.NotPdf, pdf.Document.open(testing.allocator, bytes, .{}));
}

test "xref stream /Index and /Size larger than u32 do not crash" {
    const head = "%PDF-1.7\n1 0 obj\n<< /Type /XRef /W [1 1 1] ";
    const tail = " /Length 3 >>\nstream\nabc\nendstream\nendobj\nstartxref\n9\n%%EOF\n";
    for ([_][]const u8{
        head ++ "/Index [0 4294967296] /Size 1" ++ tail,
        head ++ "/Index [4294967296 1] /Size 1" ++ tail,
        head ++ "/Size 4294967296" ++ tail,
    }) |bytes| {
        try testing.expectError(error.NoCatalog, pdf.Document.open(testing.allocator, bytes, .{}));
    }
}

test "repair finds objects that sit before the %PDF- header" {
    // No usable xref, so the file is scanned; the objects come before the header.
    const bytes = "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n%PDF-1.7\n";
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(doc.repaired);
    try testing.expectEqualStrings("Pages", doc.getName(doc.getObject(2).asDict().?, "Type").?);
}

test "page rotation is normalised for any integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { []const u8, u16 }{
        .{ "-9223372036854775807", 270 }, .{ "9223372036854775807", 0 },
        .{ "-90", 270 },                  .{ "-45", 270 },
        .{ "450", 90 },                   .{ "135", 90 },
        .{ "360", 0 },                    .{ "180", 180 },
    };
    for (cases) |c| {
        const bytes = try build(arena.allocator(), &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            try std.fmt.allocPrint(arena.allocator(), "<< /Type /Page /Rotate {s} >>", .{c[0]}),
        });
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        try testing.expectEqual(c[1], pdf.pages.page(&doc, list, 0).?.rotate);
    }
}

test "a long chain of indirect stream lengths does not overflow the stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 100_000;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [] /Count 0 >>" });
    // The length of stream i is stream i + 1.
    for (3..n) |i| try bodies.append(a, try std.fmt.allocPrint(a, "<< /Length {d} 0 R >>\nstream\nx\nendstream", .{i + 1}));
    try bodies.append(a, "1");
    var doc = try pdf.Document.open(testing.allocator, try build(a, bodies.items), .{});
    defer doc.deinit();
    // The data is still found, by its endstream.
    try testing.expectEqualStrings("x", doc.getObject(3).stream.data);
    // An object past the depth that was reached must not have been cached as missing.
    try testing.expect(doc.getObject(40) == .stream);
    try testing.expectEqualStrings("x", doc.getObject(n - 1).stream.data);
}

test "a chain of object streams inside object streams does not overflow the stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 100_000;
    // Cross-reference stream: object i is said to be stored in object stream i + 1.
    var rows: std.ArrayList(u8) = .empty;
    try rows.appendSlice(a, &.{ 0, 0, 0, 0, 0 });
    for (1..n) |i| {
        const next: u32 = @intCast(i + 1);
        try rows.appendSlice(a, &.{ 2, @intCast(next >> 16), @intCast((next >> 8) & 0xFF), @intCast(next & 0xFF), 0 });
    }
    var file: std.ArrayList(u8) = .empty;
    try file.print(a, "%PDF-1.7\n9999999 0 obj\n<< /Type /XRef /W [1 3 1] /Size {d} /Root 1 0 R /Length {d} >>\nstream\n", .{ n, rows.items.len });
    try file.appendSlice(a, rows.items);
    try file.appendSlice(a, "\nendstream\nendobj\nstartxref\n9\n%%EOF\n");
    try testing.expectError(error.NotPdf, pdf.Document.open(testing.allocator, file.items, .{}));
}

test "page tree: a shared /Kids array is expanded once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each level names the next array twice through direct dictionaries: 2^40
    // nodes if every mention were expanded.
    const levels = 40;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(a, &.{ "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids 3 0 R >>" });
    for (0..levels) |i| try bodies.append(a, try std.fmt.allocPrint(a, "[ << /Kids {d} 0 R >> << /Kids {d} 0 R >> ]", .{ i + 4, i + 4 }));
    try bodies.append(a, "[ << /Type /Page >> ]");
    var doc = try pdf.Document.open(testing.allocator, try build(a, bodies.items), .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expectEqual(@as(usize, 1), list.entries.len);
}

test "openReader frees everything when opening fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Enough parsed data that opening has to grow the document's arena.
    const zeros = try a.alloc(u8, 200_000);
    for (zeros, 0..) |*c, i| c.* = if (i % 2 == 0) '0' else ' ';
    const bytes = try std.fmt.allocPrint(a, "%PDF-1.7\n1 0 obj\n[{s}]\nendobj\n", .{zeros});
    var r: std.Io.Reader = .fixed(bytes);
    // testing.allocator reports any leak.
    try testing.expectError(error.NoCatalog, pdf.Document.openReader(testing.allocator, &r, .{}));
}

test "hybrid file: /XRefStm supplies the objects its table marks free" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Object 3 lives in object stream 4 and is listed only by the xref stream 5.
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.5\n");
    var off: [6]usize = @splat(0);
    const bodies = [_]struct { usize, []const u8 }{
        .{ 1, "<< /Type /Catalog /Pages 2 0 R >>" },
        .{ 2, "<< /Type /Pages /Kids [] /Count 0 >>" },
        .{ 4, "<< /Type /ObjStm /N 1 /First 4 /Length 12 >>\nstream\n3 0 (hidden)\nendstream" },
        .{ 5, "<< /Type /XRef /Size 6 /Index [3 1] /W [1 1 1] /Length 3 >>\nstream\n\x02\x04\x00\nendstream" },
    };
    for (bodies) |b| {
        off[b[0]] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ b[0], b[1] });
    }
    const table = out.items.len;
    try out.appendSlice(a, "xref\n0 6\n0000000000 65535 f \n");
    for (1..6) |i| try out.print(a, "{d:0>10} 00000 {c} \n", .{ off[i], @as(u8, if (i == 3) 'f' else 'n') });
    try out.print(a, "trailer\n<< /Size 6 /Root 1 0 R /XRefStm {d} >>\nstartxref\n{d}\n%%EOF\n", .{ off[5], table });
    var doc = try pdf.Document.open(testing.allocator, out.items, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    try testing.expectEqualStrings("hidden", doc.getObject(3).string);
    // Object 0, free in the table and absent from the stream, stays free.
    try testing.expect(doc.getObject(0) == .null);
}

test "repair: a stream length stored in an object stream is not remembered as missing" {
    // No cross-reference data at all, so the file is scanned.
    const bytes = "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n" ++
        "2 0 obj\n<< /Type /Pages /Kids [] /Count 0 >>\nendobj\n" ++
        "3 0 obj\n<< /Length 5 0 R >>\nstream\nhello\nendstream\nendobj\n" ++
        "4 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Length 5 >>\nstream\n5 0 5\nendstream\nendobj\n";
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(doc.repaired);
    try testing.expectEqual(@as(?i64, 5), doc.getObject(5).asInt());
    try testing.expectEqualStrings("hello", doc.getObject(3).stream.data);
}

test "repair: the trailer latest in the file wins, whatever the object numbers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..20) |k| {
        // Two cross-reference streams, the second newer.
        const bytes = try std.fmt.allocPrint(a, "%PDF-1.5\n" ++
            "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] >>\nendobj\n" ++
            "{d} 0 obj\n<< /Type /XRef /Root 1 0 R /Info 3 0 R /W [1 1 1] /Length 0 >>\nstream\n\nendstream\nendobj\n" ++
            "{d} 0 obj\n<< /Type /XRef /Root 1 0 R /Info 4 0 R /W [1 1 1] /Length 0 >>\nstream\n\nendstream\nendobj\n", .{ 10 + k, 40 + k });
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        try testing.expectEqual(@as(u32, 4), doc.trailer.get("Info").?.ref.num);
        try testing.expect(doc.trailer.get("W") == null);
    }
    // A classic trailer newer than a cross-reference stream wins over it.
    var doc = try pdf.Document.open(testing.allocator, "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] >>\nendobj\n" ++
        "9 0 obj\n<< /Type /XRef /Root 1 0 R /Info 3 0 R /W [1 1 1] /Length 0 >>\nstream\n\nendstream\nendobj\ntrailer\n<< /Root 1 0 R /Info 4 0 R >>\n", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(u32, 4), doc.trailer.get("Info").?.ref.num);
}

test "repair: the definition latest in the file wins, direct or in an object stream" {
    const head = "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] >>\nendobj\n";
    const old_stm = "{s} 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Length 9 >>\nstream\n5 0 (old)\nendstream\nendobj\n";
    const new_stm = "{s} 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Length 9 >>\nstream\n5 0 (new)\nendstream\nendobj\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first_old = try std.fmt.allocPrint(a, old_stm, .{"7"});
    const then_new = try std.fmt.allocPrint(a, new_stm, .{"6"});
    for ([_][2][]const u8{
        .{ try std.mem.concat(a, u8, &.{ head, first_old, then_new }), "new" },
        .{ try std.mem.concat(a, u8, &.{ head, "5 0 obj\n(old)\nendobj\n", then_new }), "new" },
        // And a direct definition after the object stream stays the newest.
        .{ try std.mem.concat(a, u8, &.{ head, first_old, "5 0 obj\n(new)\nendobj\n" }), "new" },
    }) |c| {
        var doc = try pdf.Document.open(testing.allocator, c[0], .{});
        defer doc.deinit();
        try testing.expectEqualStrings(c[1], doc.getObject(5).string);
    }
}

test "repair: a guessed catalog keeps the rest of the trailer" {
    // The trailer has /Info but its /Root points nowhere.
    var doc = try pdf.Document.open(testing.allocator, "%PDF-1.5\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] >>\nendobj\ntrailer\n<< /Root 99 0 R /Info 4 0 R >>\n", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(u32, 1), doc.trailer.get("Root").?.ref.num);
    try testing.expectEqual(@as(u32, 4), doc.trailer.get("Info").?.ref.num);
}

test "repair: an encrypted file that lost its trailer is not read as plain text" {
    const bytes = @embedFile("enc_aes_256.pdf");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Remove every way of finding the trailer.
    const no_start = try std.mem.replaceOwned(u8, a, bytes, "startxref", "startxrex");
    const lost = try std.mem.replaceOwned(u8, a, no_start, "trailer", "trailex");
    try testing.expect(std.mem.indexOf(u8, bytes, "trailer") != null);
    var doc = try pdf.Document.open(testing.allocator, lost, .{});
    defer doc.deinit();
    const text = try pageText(a, &doc);
    try testing.expect(std.mem.indexOf(u8, text, "Hello encrypted world") != null);
}

fn pageText(a: Allocator, doc: *pdf.Document) ![]const u8 {
    const list = try pdf.pages.PageList.build(doc);
    var rend = pdf.Renderer.init(doc, .{ .graphics = false });
    defer rend.deinit();
    var dl = try rend.render(testing.allocator, pdf.pages.page(doc, list, 0).?);
    defer dl.deinit();
    return pdf.text.extract(a, &dl, .reading);
}

/// Bytes requested from the allocator while `bytes` is opened.
fn openCost(bytes: []const u8) !usize {
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    if (pdf.Document.open(counting.allocator(), bytes, .{})) |opened| {
        var doc = opened;
        doc.deinit();
    } else |_| {}
    return counting.allocated_bytes;
}

test "repair takes memory in proportion to the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 3000;
    // Every candidate starts a string that never ends.
    for ([_][]const u8{ "trailer(\n", "{d} 0 obj (\n", "{d} 0 obj <<>> stream\n", "trailer [\n", "{d} 0 obj [[[[\n" }) |pattern| {
        var file: std.ArrayList(u8) = .empty;
        try file.appendSlice(a, "%PDF-1.7\n");
        for (1..n) |i| {
            var parts = std.mem.splitSequence(u8, pattern, "{d}");
            try file.appendSlice(a, parts.first());
            if (parts.next()) |rest| try file.print(a, "{d}{s}", .{ i, rest });
        }
        try testing.expect(try openCost(file.items) < 100 * file.items.len);
    }
}

test "repair still reads objects that contain what looks like another object" {
    // The title of object 2 mentions "7 0 obj" and "trailer".
    var doc = try pdf.Document.open(testing.allocator, "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n" ++
        "2 0 obj\n<< /Type /Pages /Kids [] /Note (see 7 0 obj and the trailer below) /N 3 >>\nendobj\n" ++
        "3 0 obj\n<< /Length 27 >>\nstream\n8 0 obj trailer << >> data\n\nendstream\nendobj\ntrailer\n<< /Root 1 0 R /T (a trailer) >>\n", .{});
    defer doc.deinit();
    try testing.expectEqual(@as(?i64, 3), doc.getObject(2).asDict().?.get("N").?.asInt());
    try testing.expectEqualStrings("see 7 0 obj and the trailer below", doc.getObject(2).asDict().?.get("Note").?.string);
    try testing.expectEqualStrings("8 0 obj trailer << >> data\n", doc.getObject(3).stream.data);
    try testing.expectEqualStrings("a trailer", doc.trailer.get("T").?.string);
}

test "limits: a long filter chain is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const chain: [40][]const u8 = @splat("/AHx");
    const body = try std.fmt.allocPrint(a, "<< /Length 1 /Filter [{s}] >>\nstream\n>\nendstream", .{try std.mem.join(a, " ", &chain)});
    var doc = try pdf.Document.open(testing.allocator, try build(a, &(simple ++ .{body})), .{});
    defer doc.deinit();
    try testing.expectError(error.TooLarge, doc.decodeStream(doc.getObject(4).stream));
}

test "limits: page contents that repeat a stream are bounded by what is decoded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 100,000 bytes of RunLength end-of-data markers, hex encoded: they decode to
    // nothing, so only the intermediate stage has any size.
    const hex = try a.alloc(u8, 200_000);
    for (hex, 0..) |*c, i| c.* = if (i % 2 == 0) '8' else '0';
    const stream = try std.fmt.allocPrint(a, "<< /Length {d} /Filter [/AHx /RL] >>\nstream\n{s}\nendstream", .{ hex.len, hex });
    const refs: [200][]const u8 = @splat("4 0 R");
    const bytes = try build(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        try std.fmt.allocPrint(a, "<< /Type /Page /Contents [{s}] >>", .{try std.mem.join(a, " ", &refs)}),
        stream,
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{ .max_stream_bytes = 1 << 20 });
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var scratch = std.heap.ArenaAllocator.init(counting.allocator());
    defer scratch.deinit();
    try testing.expectError(error.TooLarge, pdf.pages.contents(&doc, scratch.allocator(), pdf.pages.page(&doc, list, 0).?));
    try testing.expect(counting.allocated_bytes < 4 << 20);
}

/// A file without cross-reference data: catalog, page tree and `extra`.
fn looseFile(a: Allocator, extra: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [] >>\nendobj\n{s}", .{extra});
}

test "limits: an object stream's /N is bounded by its data" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var streams: std.ArrayList(u8) = .empty;
    for (10..110) |i| try streams.print(a, "{d} 0 obj\n<< /Type /ObjStm /N 1000000 /First 0 /Length 0 >>\nstream\n\nendstream\nendobj\n", .{i});
    try testing.expect(try openCost(try looseFile(a, streams.items)) < 4 << 20);
}

test "limits: object stream entries sharing an offset share one parsed object" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var header: std.ArrayList(u8) = .empty;
    for (0..500) |i| try header.print(a, "{d} 0 ", .{i + 10});
    const big: [100_000]u8 = @splat('x');
    const data = try std.fmt.allocPrint(a, "{s}({s})", .{ header.items, &big });
    const stm = try std.fmt.allocPrint(a, "3 0 obj\n<< /Type /ObjStm /N 500 /First {d} /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ header.items.len, data.len, data });
    const bytes = try looseFile(a, stm);
    var counting = std.testing.FailingAllocator.init(testing.allocator, .{});
    var doc = try pdf.Document.open(counting.allocator(), bytes, .{});
    defer doc.deinit();
    for (10..510) |n| try testing.expectEqual(@as(usize, big.len), doc.getObject(@intCast(n)).string.len);
    try testing.expect(counting.allocated_bytes < 4 << 20);
}

test "limits: the document keeps a bounded amount of decoded data" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try pdf.Document.open(testing.allocator, try build(a, &(simple ++ .{"<< /Length 20 /Filter /AHx >>\nstream\n41414141414141414141\nendstream"})), .{ .max_retained_bytes = 25 });
    defer doc.deinit();
    const st = doc.getObject(4).stream;
    _ = try doc.decodeStream(st);
    _ = try doc.decodeStream(st);
    try testing.expectError(error.TooLarge, doc.decodeStream(st));
    // Decoding into the caller's own allocator is not counted.
    _ = try doc.decodeStreamIn(a, st);
}

test "out of memory is reported and never remembered as a missing object" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Large enough that parsing object 4 must allocate.
    const items: [20_000][]const u8 = @splat("7");
    const big = try std.fmt.allocPrint(a, "[{s}]", .{try std.mem.join(a, " ", &items)});
    const bytes = try build(a, &(simple ++ .{big}));

    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at, .resize_fail_index = 0 });
        var doc = pdf.Document.open(failing.allocator(), bytes, .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer doc.deinit();
        // A successful open is a complete one.
        try testing.expect(!doc.repaired);
        const first = doc.getObject(4);
        const failed = failing.has_induced_failure;
        if (failed) {
            try testing.expect(doc.oom_events > 0);
            // With memory available again the object is there.
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            try testing.expectEqual(@as(usize, items.len), doc.getObject(4).array.len);
            try testing.expect(!doc.repaired);
        } else {
            try testing.expectEqual(@as(usize, items.len), first.array.len);
            break;
        }
    }
}

test "out of memory during rendering or page listing is an error, not a partial result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var content: std.ArrayList(u8) = .empty;
    for (0..3000) |_| try content.appendSlice(a, "0 0 5 5 re f ");
    var hex: std.ArrayList(u8) = .empty;
    for (content.items) |c| try hex.print(a, "{x:0>2}", .{c});
    const form = try std.fmt.allocPrint(a, "<< /Subtype /Form /BBox [0 0 9 9] /Filter /AHx /Length {d} >>\nstream\n{s}\nendstream", .{ hex.items.len, hex.items });
    const bytes = try @import("interp_tests.zig").page(a, "/F Do", "/XObject << /F 5 0 R >>", &.{form}, "");

    var fail_at: usize = 0;
    var successes: usize = 0;
    while (successes == 0) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at, .resize_fail_index = 0 });
        const gpa = failing.allocator();
        var doc = pdf.Document.open(gpa, bytes, .{}) catch continue;
        defer doc.deinit();
        const list = pdf.pages.PageList.build(&doc) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(@as(usize, 1), list.entries.len);
        const p = pdf.pages.page(&doc, list, 0).?;
        if (failing.has_induced_failure) continue;
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        var dl = rend.render(gpa, p) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer dl.deinit();
        var fills: usize = 0;
        for (dl.commands) |c| {
            if (c == .fill) fills += 1;
        }
        try testing.expectEqual(@as(usize, 3000), fills);
        successes += 1;
    }
}

test "out of memory inside an object stream is not remembered either" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Object 5 is stored in object stream 4. No xref data: the file is scanned,
    // so object 5 is parsed when first asked for.
    const zeros: [40_000]u8 = @splat(' ');
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(a, "5 0 [");
    for (&zeros, 0..) |_, i| try data.append(a, if (i % 2 == 0) '7' else ' ');
    try data.append(a, ']');
    const bytes = try looseFile(a, try std.fmt.allocPrint(a, "4 0 obj\n<< /Type /ObjStm /N 1 /First 4 /Length {d} >>\nstream\n{s}\nendstream\nendobj\n", .{ data.items.len, data.items }));
    var fail_at: usize = 0;
    var reached = false;
    while (!reached) : (fail_at += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at, .resize_fail_index = 0 });
        var doc = pdf.Document.open(failing.allocator(), bytes, .{}) catch continue;
        defer doc.deinit();
        _ = doc.getObject(5);
        reached = !failing.has_induced_failure;
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try testing.expectEqual(@as(usize, 20_000), doc.getObject(5).array.len);
    }
}

test "a trailer with very many keys is merged quickly, first value first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var keys: std.ArrayList(u8) = .empty;
    // Comparing every key with every other would take minutes.
    for (0..200_000) |i| try keys.print(a, "/K{d} {d} ", .{ i, i });
    try keys.appendSlice(a, "/K7 999 ");
    const bytes = try std.mem.replaceOwned(u8, a, try build(a, &simple), "/Root 1 0 R", try std.fmt.allocPrint(a, "/Root 1 0 R {s}", .{keys.items}));
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqual(@as(?i64, 7), doc.trailer.get("K7").?.asInt());
    try testing.expectEqual(@as(?i64, 199_999), doc.trailer.get("K199999").?.asInt());
}

test "references inside a /DecodeParms array are resolved" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // PNG predictor given indirectly: tag 1 (Sub), then 1 1 1.
    var doc = try pdf.Document.open(testing.allocator, try build(a, &(simple ++ .{
        // A zlib stored block holding 01 01 01 01, hex encoded.
        "<< /Filter [/AHx /Fl] /DecodeParms [null << /Predictor 5 0 R /Columns 6 0 R >>] /Length 31 >>\nstream\n7801010400fbff01010101000e0005>\nendstream",
        "12",
        "3",
    })), .{});
    defer doc.deinit();
    const list = try doc.filterList(doc.getObject(4).stream.dict);
    try testing.expectEqual(@as(?i64, 12), list[1].parms.get("Predictor").?.asInt());
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, try doc.streamData(doc.getObject(4).stream));
}

test "decoding into the caller's allocator does not grow the document" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try pdf.Document.open(testing.allocator, try build(a, &(simple ++ .{
        "<< /Filter [/AHx /Fl] /DecodeParms [null << /Predictor 1 /Columns 3 >>] /Length 31 >>\nstream\n7801010400fbff01010101000e0005>\nendstream",
    })), .{});
    defer doc.deinit();
    const st = doc.getObject(4).stream;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const before = doc.arena.queryCapacity();
    for (0..20_000) |_| {
        _ = try doc.decodeStreamIn(scratch.allocator(), st);
        _ = scratch.reset(.retain_capacity);
    }
    try testing.expectEqual(before, doc.arena.queryCapacity());
}

test "page tree: one over-deep branch does not hide the pages after it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = 300;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, "<< /Type /Catalog /Pages 2 0 R >>");
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Pages /Kids [3 0 R {d} 0 R] >>", .{deep + 3}));
    for (0..deep - 1) |i| try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Pages /Kids [{d} 0 R] >>", .{i + 4}));
    try bodies.append(a, "<< /Type /Page /Marker 1 >>");
    try bodies.append(a, "<< /Type /Page /Marker 2 >>");
    var doc = try pdf.Document.open(testing.allocator, try build(a, bodies.items), .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expectEqual(@as(usize, 1), list.entries.len);
    try testing.expectEqual(@as(?i64, 2), list.entries[0].dict.get("Marker").?.asInt());
    try testing.expect(list.truncated);
}

test "page boxes that cannot be a page are replaced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nines: [400]u8 = @splat('9');
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "[{s} 0 {s} 10]", .{ &nines, &nines }),
        try std.fmt.allocPrint(a, "[-{s} 0 {s} 10]", .{ &nines, &nines }),
        "[0 0 0 100]",
        "[10 10 10 10]",
    }) |box| {
        var doc = try pdf.Document.open(testing.allocator, try build(a, &.{
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] >>",
            try std.fmt.allocPrint(a, "<< /Type /Page /MediaBox {s} >>", .{box}),
        }), .{});
        defer doc.deinit();
        const p = pdf.pages.page(&doc, try pdf.pages.PageList.build(&doc), 0).?;
        try testing.expectEqual(pdf.pages.Rect.letter, p.media_box);
        try testing.expectEqual(pdf.pages.Rect.letter, p.crop_box);
    }
}

test "a page tree node without kids is not a page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { []const u8, usize }{
        // An empty node between two pages; an untyped leaf still counts.
        .{ "<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] >>", 2 },
        // A root without kids.
        .{ "<< /Type /Pages >>", 0 },
    }) |case| {
        var doc = try pdf.Document.open(testing.allocator, try build(a, &.{
            "<< /Type /Catalog /Pages 2 0 R >>", case[0], "<< /Type /Page >>", "<< /Type /Pages /Count 0 >>", "<< /MediaBox [0 0 9 9] >>",
        }), .{});
        defer doc.deinit();
        try testing.expectEqual(case[1], (try pdf.pages.PageList.build(&doc)).entries.len);
    }
}

test "filter names: canonical in the result, damage not skipped, /F not a filter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try pdf.Document.open(testing.allocator, try build(a, &(simple ++ .{
        "<< /Filter [/AHx /DCT] /Length 5 >>\nstream\n6162>\nendstream",
        "<< /Filter [99 0 R /AHx] /Length 5 >>\nstream\n6162>\nendstream",
        // /F names an external file in a stream dictionary.
        "<< /F (elsewhere.bin) /Length 2 >>\nstream\nab\nendstream",
    })), .{});
    defer doc.deinit();
    const image = try doc.decodeStream(doc.getObject(4).stream);
    try testing.expectEqualStrings("DCTDecode", image.rest[0].name);
    try testing.expectError(error.UnsupportedFilter, doc.decodeStream(doc.getObject(5).stream));
    try testing.expectEqualStrings("ab", try doc.streamData(doc.getObject(6).stream));
}

test "a wrong offset found on first use repairs the file then" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try arena.allocator().dupe(u8, try build(arena.allocator(), &simple));
    // Object 3, which opening does not read.
    const table = std.mem.lastIndexOf(u8, bytes, "xref\n0 4\n").? + "xref\n0 4\n".len;
    @memcpy(bytes[table + 3 * 20 ..][0..10], "0000000011");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    try testing.expectEqualStrings("Page", doc.getName(doc.getObject(3).asDict().?, "Type").?);
    try testing.expect(doc.repaired);
}

test "objects that need themselves to be read end as null or by endstream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        // Its own length, and two that are each other's.
        "<< /Length 3 0 R >>\nstream\nself\nendstream",
        "<< /Length 5 0 R >>\nstream\none\nendstream",
        "<< /Length 4 0 R >>\nstream\ntwo\nendstream",
        "<< /Type /ObjStm /N 1 /First 4 /Length 6 0 R >>\nstream\n7 0 5\nendstream",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqualStrings("self", doc.getObject(3).stream.data);
    try testing.expectEqualStrings("one", doc.getObject(4).stream.data);
    try testing.expectEqualStrings("two", doc.getObject(5).stream.data);
    try testing.expect(doc.getObject(6) == .stream);
}

test "a page box is clipped to the media box on every side" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try build(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] >>",
        "<< /Type /Page /MediaBox [10 20 300 400] /CropBox [-50 -60 5000 5000] >>",
    });
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const crop = pdf.pages.page(&doc, try pdf.pages.PageList.build(&doc), 0).?.crop_box;
    try testing.expectEqual(pdf.pages.Rect{ .x0 = 10, .y0 = 20, .x1 = 300, .y1 = 400 }, crop);
}

test "limits: max_objects, max_sections and the reader's size limit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try build(a, &simple);
    {
        var doc = try pdf.Document.open(testing.allocator, bytes, .{ .max_objects = 3 });
        defer doc.deinit();
        try testing.expect(doc.xref.get(3) == null);
        try testing.expect(doc.getObject(3) == .null);
    }
    {
        // A /Prev chain longer than max_sections is given up and the file scanned.
        const at = std.mem.lastIndexOf(u8, bytes, "xref\n0 4").?;
        var chained: std.ArrayList(u8) = .empty;
        try chained.appendSlice(a, bytes);
        var previous = at;
        for (0..5) |_| {
            const here = chained.items.len;
            try chained.print(a, "xref\n0 0\ntrailer\n<< /Root 1 0 R /Prev {d} >>\nstartxref\n{d}\n%%EOF\n", .{ previous, here });
            previous = here;
        }
        var short = try pdf.Document.open(testing.allocator, chained.items, .{ .max_sections = 3 });
        defer short.deinit();
        try testing.expect(short.repaired);
        var enough = try pdf.Document.open(testing.allocator, chained.items, .{ .max_sections = 6 });
        defer enough.deinit();
        try testing.expect(!enough.repaired);
    }
    var reader: std.Io.Reader = .fixed(bytes);
    try testing.expectError(error.InputTooLarge, pdf.Document.openReader(testing.allocator, &reader, .{ .max_bytes = 20 }));
}

test "cross-reference stream with /Index, several subsections and a Flate predictor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.5\n");
    var offsets: [10]usize = @splat(0);
    for ([_]struct { usize, []const u8 }{ .{ 1, "<< /Type /Catalog /Pages 2 0 R >>" }, .{ 2, "<< /Type /Pages /Kids [] >>" }, .{ 8, "(eight)" } }) |b| {
        offsets[b[0]] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ b[0], b[1] });
    }
    const here = out.items.len;
    // Rows of W [1 2 1] for objects 1, 2, 8 and 9, as PNG "Up" differences.
    var rows: [4][4]u8 = undefined;
    for ([_]usize{ offsets[1], offsets[2], offsets[8], here }, 0..) |at, i| rows[i] = .{ 1, @intCast(at >> 8), @intCast(at & 255), 0 };
    var plain: std.ArrayList(u8) = .empty;
    var above: [4]u8 = @splat(0);
    for (rows) |row| {
        try plain.append(a, 2);
        for (row, above) |byte, up| try plain.append(a, byte -% up);
        above = row;
    }
    // A zlib stream of one stored block.
    var packed_rows: std.ArrayList(u8) = .empty;
    const n: u16 = @intCast(plain.items.len);
    try packed_rows.appendSlice(a, &.{ 0x78, 0x01, 0x01, @intCast(n & 255), @intCast(n >> 8), @intCast(~n & 255), @intCast(~n >> 8) });
    try packed_rows.appendSlice(a, plain.items);
    try out.print(a, "9 0 obj\n<< /Type /XRef /Size 10 /Index [1 2 8 2] /W [1 2 1] /Root 1 0 R /Filter /FlateDecode /DecodeParms << /Predictor 12 /Columns 4 >> /Length {d} >>\nstream\n", .{packed_rows.items.len});
    try out.appendSlice(a, packed_rows.items);
    try out.print(a, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{here});
    var doc = try pdf.Document.open(testing.allocator, out.items, .{});
    defer doc.deinit();
    try testing.expectEqualStrings("eight", doc.getObject(8).string);
    try testing.expectEqualStrings("Pages", doc.getName(doc.getObject(2).asDict().?, "Type").?);
    try testing.expect(!doc.repaired);
    try testing.expect(doc.xref.get(3) == null);
}

test "an object stream with a wrong index in the table is searched by number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try looseFile(arena.allocator(), "4 0 obj\n<< /Type /ObjStm /N 2 /First 8 /Length 19 >>\nstream\n5 0 6 4 (a) (second)\nendstream\nendobj\n");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try doc.xref.put(doc.arena.allocator(), 6, .{ .compressed = .{ .stream_num = 4, .index = 0 } });
    try testing.expectEqualStrings("second", doc.getObject(6).string);
}

/// Replaces a few tokens of `file` with ones that damage rarely produces by
/// flipping bytes: huge and negative numbers, other references, keywords out of
/// place, deep nesting.
fn mutateTokens(a: Allocator, rnd: std.Random, file: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, file);
    const nasty = [_][]const u8{
        "-1",                   "0",                          "4294967295",       "4294967296", "9223372036854775807",
        "-9223372036854775808", "99999999999999999999999999", "1e9",              "-0.0",       "null",
        "1 0 R",                "2 0 R",                      "3 0 R",            "4 0 R",      "999999 0 R",
        "<< >>",                "[]",                         "[[[[[[[[[[[[[[[[", "(",          "<<",
        "obj",                  "endobj",                     "stream",           "endstream",  "xref",
        "trailer",              "/Length",                    "/Kids",            "/Root",      "/Type /ObjStm",
    };
    for (0..rnd.intRangeAtMost(usize, 1, 4)) |_| {
        if (out.items.len < 2) break;
        // A run of characters between white space.
        var start = rnd.uintLessThan(usize, out.items.len);
        while (start > 0 and !std.ascii.isWhitespace(out.items[start - 1])) start -= 1;
        var end = start;
        while (end < out.items.len and !std.ascii.isWhitespace(out.items[end])) end += 1;
        try out.replaceRange(a, start, end - start, nasty[rnd.uintLessThan(usize, nasty.len)]);
    }
    return out.items;
}

test "token-level mutations: opening and rendering every page never crashes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const classic = try build(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 8 0 R /AcroForm << /Fields [9 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 200] /Rotate 90 >>",
        "<< /Type /Page /Parent 2 0 R /Contents 4 0 R /Annots [9 0 R] /Resources << /Font << /F 5 0 R >> /XObject << /X 6 0 R >> /ColorSpace << /C [/Indexed /DeviceRGB 1 <000000FFFFFF>] >> /Pattern << /P 7 0 R >> >> >>",
        "<< /Length 80 >>\nstream\nq /C cs 1 sc 0 0 9 9 re f /Pattern cs /P scn 0 0 9 9 re f BT /F 9 Tf (hi) Tj ET /X Do Q\nendstream",
        "<< /Type /Font /Subtype /Type0 /BaseFont /X /Encoding /Identity-H /DescendantFonts [<< /Subtype /CIDFontType2 /W [1 [500 600] 5 9 700] >>] /ToUnicode 10 0 R >>",
        "<< /Subtype /Form /BBox [0 0 9 9] /Matrix [1 0 0 1 0 0] /Length 14 >>\nstream\n0 0 1 1 re f\n\nendstream",
        "<< /PatternType 1 /PaintType 1 /BBox [0 0 1 1] /XStep 1 /YStep 1 /Length 12 >>\nstream\n0 0 1 1 re f\nendstream",
        "<< /First 9 0 R /Last 9 0 R /Count 1 >>",
        "<< /Subtype /Widget /FT /Tx /T (f) /Title (t) /Parent 8 0 R /Rect [0 0 50 20] /DA (/F 9 Tf 0 g) /V (v) >>",
        "<< /Length 60 >>\nstream\n1 beginbfrange <0000> <00FF> <0041> endbfrange endcmap     \nendstream",
    });
    const sources = [_][]const u8{ classic, @embedFile("enc_aes_128_objstm.pdf"), @embedFile("enc_aes_256_r5.pdf") };
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    // Small limits keep a mutation that makes real work from taking long.
    const options: pdf.document.Options = .{ .max_stream_bytes = 1 << 20, .max_retained_bytes = 8 << 20, .max_objects = 10_000 };
    for (0..1500) |i| {
        var round = std.heap.ArenaAllocator.init(testing.allocator);
        defer round.deinit();
        const damaged = try mutateTokens(round.allocator(), rnd, sources[i % sources.len]);
        var doc = pdf.Document.open(testing.allocator, damaged, options) catch continue;
        defer doc.deinit();
        const list = try pdf.pages.PageList.build(&doc);
        var rend = pdf.Renderer.init(&doc, .{ .max_ops = 100_000, .max_content_bytes = 1 << 20, .max_commands = 100_000 });
        defer rend.deinit();
        for (0..@min(list.entries.len, 4)) |n| {
            const page = pdf.pages.page(&doc, list, n) orelse continue;
            var dl = rend.render(testing.allocator, page) catch continue;
            defer dl.deinit();
            var lay = try pdf.text.layout(testing.allocator, &dl);
            lay.deinit(testing.allocator);
            _ = try pdf.annot.list(round.allocator(), &doc, page);
        }
        _ = try pdf.outline.read(round.allocator(), &doc, list);
        const fields = try pdf.form.fields(round.allocator(), &doc, list);
        // And editing what was read.
        var upd = pdf.write.Update.init(testing.allocator, &doc) catch continue;
        defer upd.deinit();
        if (list.entries.len > 0) _ = pdf.annot.addNote(&upd, pdf.pages.page(&doc, list, 0).?, 1, 1, .{}) catch {};
        for (fields) |f| pdf.form.setText(&upd, f, "x") catch {};
        if (list.entries.len > 0) _ = pdf.outline.add(&upd, list.entries[0].num, "x", null) catch {};
        var written: std.Io.Writer.Allocating = .init(testing.allocator);
        defer written.deinit();
        upd.write(testing.allocator, &written.writer) catch {};
    }
}

test "a stream /Length larger than the address space is not believed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Near 2^32, just past it, and the largest integer.
    for ([_][]const u8{ "4294967290", "4294967296", "9223372036854775807" }) |length| {
        const bytes = try build(arena.allocator(), &(simple ++ .{try std.fmt.allocPrint(arena.allocator(), "<< /Length {s} >>\nstream\ndata\nendstream", .{length})}));
        var doc = try pdf.Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        try testing.expectEqualStrings("data", doc.getObject(4).stream.data);
    }
}
