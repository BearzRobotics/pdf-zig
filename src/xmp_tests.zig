// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! XMP metadata (ISO 32000-1 14.3.2; decision 0024).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const xmp = pdf.xmp;
const it = @import("interp_tests.zig");

const head = "<?xpacket begin='\u{FEFF}' id='W5M0MpCehiHzreSzNTczkc9d'?><x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">";
const tail = "</rdf:RDF></x:xmpmeta><?xpacket end='w'?>";
const dc = "xmlns:dc=\"http://purl.org/dc/elements/1.1/\"";
const xap = "xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"";
const pdfns = "xmlns:pdf=\"http://ns.adobe.com/pdf/1.3/\"";

fn parseIn(a: Allocator, body: []const u8) !xmp.Xmp {
    return xmp.parse(a, try std.mem.concat(a, u8, &.{ head, body, tail }));
}

test "the usual properties, as elements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try parseIn(a, "<rdf:Description rdf:about=\"\" " ++ dc ++ " " ++ xap ++ " " ++ pdfns ++ " xmlns:pdfaid=\"http://www.aiim.org/pdfa/ns/id/\">" ++
        "<dc:title><rdf:Alt><rdf:li xml:lang=\"de\">Titel</rdf:li><rdf:li xml:lang=\"x-default\">Title &amp; more</rdf:li></rdf:Alt></dc:title>" ++
        "<dc:creator><rdf:Seq><rdf:li>Ann</rdf:li><rdf:li>Bo</rdf:li></rdf:Seq></dc:creator>" ++
        "<dc:description><rdf:Alt><rdf:li xml:lang=\"fr\">Une</rdf:li><rdf:li xml:lang=\"it\">Una</rdf:li></rdf:Alt></dc:description>" ++
        "<dc:subject><rdf:Bag><rdf:li>a</rdf:li><rdf:li>b</rdf:li></rdf:Bag></dc:subject>" ++
        "<dc:language><rdf:Bag><rdf:li>en-GB</rdf:li></rdf:Bag></dc:language>" ++
        "<xmp:CreatorTool>Writer</xmp:CreatorTool><xmp:CreateDate>2026-01-02T03:04:05Z</xmp:CreateDate><xmp:ModifyDate>2026-02-03</xmp:ModifyDate>" ++
        "<pdf:Producer>Lib 1</pdf:Producer><pdf:Keywords>k1, k2</pdf:Keywords><pdfaid:part>2</pdfaid:part><pdfaid:conformance>B</pdfaid:conformance>" ++
        "</rdf:Description>");
    try testing.expectEqualStrings("Title & more", x.title);
    // No default language: the first.
    try testing.expectEqualStrings("Une", x.description);
    try testing.expectEqual(@as(usize, 2), x.creators.len);
    try testing.expectEqualStrings("Ann", x.creators[0]);
    try testing.expectEqualStrings("Bo", x.creators[1]);
    try testing.expectEqual(@as(usize, 2), x.subjects.len);
    try testing.expectEqualStrings("en-GB", x.languages[0]);
    try testing.expectEqualStrings("Writer", x.creator_tool);
    try testing.expectEqualStrings("2026-01-02T03:04:05Z", x.create_date);
    try testing.expectEqualStrings("2026-02-03", x.modify_date);
    try testing.expectEqualStrings("Lib 1", x.producer);
    try testing.expectEqualStrings("k1, k2", x.keywords);
    try testing.expectEqualStrings("2", x.pdfa_part);
    try testing.expectEqualStrings("B", x.pdfa_conformance);
    try testing.expect(std.mem.startsWith(u8, x.raw, "<?xpacket"));
}

test "properties as attributes, other prefixes, and references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Prefixes are the file's own choice; the namespaces count. The default
    // namespace names elements too.
    const x = try parseIn(a, "<rdf:Description xmlns:q=\"http://ns.adobe.com/xap/1.0/\" xmlns:w=\"http://ns.adobe.com/pdf/1.3/\" q:CreatorTool='A &lt;b&gt; &#65;&#x42;&#99999999;' w:Producer=\"P\">" ++
        "<t:title xmlns:t=\"http://purl.org/dc/elements/1.1/\"><rdf:Alt><rdf:li>Plain</rdf:li></rdf:Alt></t:title>" ++
        "<Keywords xmlns=\"http://ns.adobe.com/pdf/1.3/\">kw</Keywords></rdf:Description>");
    try testing.expectEqualStrings("A <b> AB\u{FFFD}", x.creator_tool);
    try testing.expectEqualStrings("P", x.producer);
    try testing.expectEqualStrings("Plain", x.title);
    try testing.expectEqualStrings("kw", x.keywords);
    // A reference longer than ten bytes is not one: it stays as written.
    const longref = try parseIn(a, "<rdf:Description xmlns:q=\"http://ns.adobe.com/xap/1.0/\" q:CreatorTool='&#x00000041; &#x0000041;'/>");
    try testing.expectEqualStrings("&#x00000041; A", longref.creator_tool);
    // Another namespace under the same local name is not the property.
    const other = try parseIn(a, "<rdf:Description xmlns:z=\"http://example.com/\"><z:title><rdf:Alt><rdf:li>no</rdf:li></rdf:Alt></z:title></rdf:Description>");
    try testing.expectEqualStrings("", other.title);
    // A declaration ends with its element.
    const scoped = try parseIn(a, "<rdf:Description><a:b xmlns:a=\"http://purl.org/dc/elements/1.1/\"/><a:title><rdf:Alt><rdf:li>no</rdf:li></rdf:Alt></a:title></rdf:Description>");
    try testing.expectEqualStrings("", scoped.title);
}

test "text that is not clean, and packets that are not read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = try parseIn(a, "<rdf:Description " ++ xap ++ "><xmp:CreatorTool>  <![CDATA[a<b]]>\x01\x07 \xFF\xC3 end \n</xmp:CreatorTool></rdf:Description>");
    try testing.expectEqualStrings("a<b \u{FFFD}\u{FFFD} end", x.creator_tool);
    // A document type ends the reading: nothing it declares is used.
    const bomb = try xmp.parse(a, "<!DOCTYPE x [<!ENTITY a \"aaaa\">]><rdf:Description xmlns:rdf=\"" ++ "http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:p=\"http://ns.adobe.com/xap/1.0/\" p:CreatorTool=\"&a;\"/>");
    try testing.expectEqualStrings("", bomb.creator_tool);
    try testing.expect(bomb.raw.len > 0);
    // UTF-16: the bytes only.
    const wide = try xmp.parse(a, "\xFE\xFF\x00<\x00r");
    try testing.expectEqualStrings("", wide.title);
    try testing.expectEqual(@as(usize, 6), wide.raw.len);
    // The first value stays.
    const twice = try parseIn(a, "<rdf:Description " ++ xap ++ " xmp:CreatorTool=\"one\"><xmp:CreatorTool>two</xmp:CreatorTool></rdf:Description>");
    try testing.expectEqualStrings("one", twice.creator_tool);
}

test "hostile packets are cut short, never overrun" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = head ++ "<rdf:Description " ++ dc ++ " " ++ xap ++ " xmp:CreatorTool=\"t\"><dc:creator><rdf:Seq><rdf:li>x</rdf:li></rdf:Seq></dc:creator></rdf:Description>" ++ tail;
    // Cut anywhere.
    for (0..good.len) |n| {
        const cut = try testing.allocator.dupe(u8, good[0..n]);
        defer testing.allocator.free(cut);
        var each = std.heap.ArenaAllocator.init(testing.allocator);
        defer each.deinit();
        _ = try xmp.parse(each.allocator(), cut);
    }
    // Bytes changed.
    var prng = std.Random.DefaultPrng.init(24);
    const random = prng.random();
    const copy = try testing.allocator.dupe(u8, good);
    defer testing.allocator.free(copy);
    for (0..3000) |_| {
        @memcpy(copy, good);
        for (0..random.intRangeAtMost(usize, 1, 5)) |_| copy[random.uintLessThan(usize, copy.len)] = "<>/=\"' &;:!?-"[random.uintLessThan(usize, 13)];
        var each = std.heap.ArenaAllocator.init(testing.allocator);
        defer each.deinit();
        _ = try xmp.parse(each.allocator(), copy);
    }
    // Nesting beyond the limit: nothing after it is read.
    var deep: std.ArrayList(u8) = .empty;
    for (0..100) |_| try deep.appendSlice(a, "<a>");
    try deep.appendSlice(a, "<rdf:Description xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:p=\"http://ns.adobe.com/xap/1.0/\" p:CreatorTool=\"deep\"/>");
    try testing.expectEqualStrings("", (try xmp.parse(a, deep.items)).creator_tool);
    // A value over the limit is cut; many items are counted.
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, "<rdf:Description " ++ xap ++ "><xmp:CreatorTool>");
    try long.appendNTimes(a, 'w', 200_000);
    try long.appendSlice(a, "</xmp:CreatorTool></rdf:Description>");
    const cut = try parseIn(a, long.items);
    try testing.expect(cut.creator_tool.len > 0 and cut.creator_tool.len <= 64 << 10);
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "<rdf:Description " ++ dc ++ "><dc:subject><rdf:Bag>");
    for (0..1000) |_| try many.appendSlice(a, "<rdf:li>s</rdf:li>");
    try many.appendSlice(a, "</rdf:Bag></dc:subject></rdf:Description>");
    try testing.expectEqual(@as(usize, 256), (try parseIn(a, many.items)).subjects.len);
    // More elements than are read: what follows is not.
    var crowd: std.ArrayList(u8) = .empty;
    for (0..210_000) |_| try crowd.appendSlice(a, "<a/>");
    try crowd.appendSlice(a, "<rdf:Description xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\" xmlns:p=\"http://ns.adobe.com/xap/1.0/\" p:CreatorTool=\"late\"/>");
    try testing.expectEqualStrings("", (try xmp.parse(a, crowd.items)).creator_tool);
    // All the values together are bounded.
    var heavy: std.ArrayList(u8) = .empty;
    try heavy.appendSlice(a, "<rdf:Description " ++ dc ++ "><dc:creator><rdf:Seq>");
    for (0..10) |_| {
        try heavy.appendSlice(a, "<rdf:li>");
        try heavy.appendNTimes(a, 'v', 60_000);
        try heavy.appendSlice(a, "</rdf:li>");
    }
    try heavy.appendSlice(a, "</rdf:Seq></dc:creator></rdf:Description>");
    const heavy_read = try parseIn(a, heavy.items);
    try testing.expect(heavy_read.creators.len >= 3 and heavy_read.creators.len <= 4);
    // Many namespace declarations and attributes.
    var decls: std.ArrayList(u8) = .empty;
    try decls.appendSlice(a, "<rdf:Description ");
    for (0..2000) |i| try decls.print(a, "xmlns:n{d}=\"u{d}\" n{d}:x=\"1\" ", .{ i, i, i });
    try decls.appendSlice(a, "/>");
    _ = try parseIn(a, decls.items);
}

fn metadataPage(a: Allocator, entry: []const u8, objects: []const []const u8) ![]u8 {
    return it.pageIn(a, entry, "", "", objects, "");
}

fn readOnce(gpa: Allocator, bytes: []const u8) !void {
    var doc = try pdf.Document.open(gpa, bytes, .{});
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const x = (try xmp.read(arena.allocator(), &doc)) orelse return error.NoXmp;
    try testing.expectEqualStrings("From file", x.title);
}

test "the catalog's metadata stream" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packet = head ++ "<rdf:Description " ++ dc ++ "><dc:title><rdf:Alt><rdf:li xml:lang=\"x-default\">From file</rdf:li></rdf:Alt></dc:title></rdf:Description>" ++ tail;
    const stream = try std.fmt.allocPrint(a, "<< /Type /Metadata /Subtype /XML /Length {d} >>\nstream\n{s}\nendstream", .{ packet.len, packet });
    const bytes = try metadataPage(a, " /Metadata 5 0 R", &.{stream});
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const x = (try xmp.read(a, &doc)).?;
    try testing.expectEqualStrings("From file", x.title);
    try testing.expectEqualStrings(packet, x.raw);
    // None, or not a stream, or too long: null.
    for ([_][]const u8{ "", " /Metadata 5 0 R" }, [_][]const []const u8{ &.{}, &.{"<< /Type /Metadata >>"} }) |entry, objects| {
        var other = try pdf.Document.open(testing.allocator, try metadataPage(a, entry, objects), .{});
        defer other.deinit();
        try testing.expectEqual(@as(?xmp.Xmp, null), try xmp.read(a, &other));
    }
    const huge = try a.alloc(u8, xmp.max_bytes + 1);
    @memset(huge, ' ');
    const big = try std.fmt.allocPrint(a, "<< /Type /Metadata /Length {d} >>\nstream\n{s}\nendstream", .{ huge.len, huge });
    var over = try pdf.Document.open(testing.allocator, try metadataPage(a, " /Metadata 5 0 R", &.{big}), .{});
    defer over.deinit();
    try testing.expectEqual(@as(?xmp.Xmp, null), try xmp.read(a, &over));
    // Every allocation failing in turn is reported, and a success is right.
    var strict = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(strict.allocator(), readOnce, .{bytes});
}
