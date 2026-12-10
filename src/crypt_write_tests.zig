// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Editing encrypted files: what is written is encrypted with the file's own
//! method and key, and reads back (decision 0025, step D).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const crypt = @import("crypt.zig");
const object = pdf.object;

const Case = struct { bytes: []const u8, password: []const u8 };

const cases = [_]Case{
    .{ .bytes = @embedFile("enc_rc4_40.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_rc4_128.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_aes_128.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_aes_256.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_aes_256_r5.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_aes_128_objstm.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_rc4_v4_clearmeta.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_aes_128_clearmeta.pdf"), .password = "" },
    .{ .bytes = @embedFile("enc_rc4_40_pw.pdf"), .password = "pw" },
    .{ .bytes = @embedFile("enc_aes_256_mapped_pw.pdf"), .password = "open sesame" },
};

const note = "a secret remark";
const body = "BT stream data written by the edit ET";

fn edit(a: Allocator, c: Case) ![]u8 {
    var doc = try pdf.Document.open(a, c.bytes, .{ .password = c.password });
    defer doc.deinit();
    var upd = try pdf.write.Update.init(a, &doc);
    defer upd.deinit();
    const pl = try pdf.pages.PageList.build(&doc);
    const page = pdf.pages.page(&doc, pl, 0).?;
    _ = try pdf.annot.addNote(&upd, page, 10, 10, .{ .contents = note });
    const stream = try upd.add(.{ .stream = .{ .dict = .{}, .data = body } });
    const kept = try upd.add(.{ .dict = try pdf.write.makeDict(upd.allocator(), &.{
        .{ "Kept", .{ .ref = stream } },
        .{ "Empty", .{ .string = "" } },
        .{ "Sixteen", .{ .string = "0123456789abcdef" } },
    }) });
    const root = upd.refTo(doc.trailer.get("Root").?.ref.num);
    const cat = upd.get(root.num).asDict().?;
    try upd.set(root.num, .{ .dict = try pdf.write.dictWith(upd.allocator(), cat, "Test", .{ .ref = kept }) });
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &out.writer);
    return out.written();
}

fn check(a: Allocator, c: Case, bytes: []const u8) !void {
    var doc = try pdf.Document.open(a, bytes, .{ .password = c.password });
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    try testing.expect(doc.crypt != null);
    const test_dict = doc.getDict(doc.catalog().?, "Test").?;
    const kept = doc.get(test_dict, "Kept").?.stream;
    try testing.expectEqualStrings(body, try doc.streamData(kept));
    try testing.expectEqualStrings("", (doc.get(test_dict, "Empty") orelse return error.Missing).string);
    const pl = try pdf.pages.PageList.build(&doc);
    const page = pdf.pages.page(&doc, pl, 0).?;
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    var list = try rend.render(a, page);
    defer list.deinit();
    const words = try pdf.text.extract(a, &list, .reading);
    try testing.expect(std.mem.startsWith(u8, words, "Hello encrypted world"));
    const found = try pdf.annot.list(a, &doc, page);
    try testing.expectEqualStrings(note, found[found.len - 1].contents);
}

test "an edit of an encrypted file is encrypted, and reads back" {
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const bytes = try edit(a, c);
        // The original bytes are kept.
        try testing.expect(std.mem.startsWith(u8, bytes, c.bytes));
        const added = bytes[c.bytes.len..];
        // Nothing the edit wrote is in the clear.
        try testing.expect(std.mem.indexOf(u8, added, note) == null);
        try testing.expect(std.mem.indexOf(u8, added, body) == null);
        try testing.expect(std.mem.indexOf(u8, added, "0123456789abcdef") == null);
        try testing.expect(std.mem.indexOf(u8, added, "/Encrypt") != null);
        check(a, c, bytes) catch |err| {
            std.debug.print("case with {d} bytes\n", .{c.bytes.len});
            return err;
        };
        // Writing the same edit again gives the same bytes: nothing random.
        try testing.expectEqualStrings(bytes, try edit(a, c));
    }
}

test "a stream taken from the file is decrypted under its own number and encrypted under the new one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases[0..4]) |c| {
        var doc = try pdf.Document.open(a, c.bytes, .{ .password = c.password });
        defer doc.deinit();
        const pl = try pdf.pages.PageList.build(&doc);
        const page = pdf.pages.page(&doc, pl, 0).?;
        const contents = doc.get(page.dict, "Contents").?.stream;
        const plain = try doc.streamData(contents);
        var upd = try pdf.write.Update.init(a, &doc);
        defer upd.deinit();
        const copy = try upd.add(.{ .stream = contents });
        const root = upd.refTo(doc.trailer.get("Root").?.ref.num);
        const cat = upd.get(root.num).asDict().?;
        try upd.set(root.num, .{ .dict = try pdf.write.dictWith(upd.allocator(), cat, "Copy", .{ .ref = copy }) });
        var out: std.Io.Writer.Allocating = .init(a);
        try upd.write(a, &out.writer);
        var again = try pdf.Document.open(a, out.written(), .{ .password = c.password });
        defer again.deinit();
        const got = again.get(again.catalog().?, "Copy").?.stream;
        try testing.expectEqualStrings(plain, try again.streamData(got));
    }
}

test "encrypt and decrypt: every length around a block, for each method" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: crypt.Crypt = .{ .key_len = 16 };
    for (&c.key, 0..) |*b, i| b.* = @intCast(i * 7);
    var data: [50]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i);
    for ([_]crypt.Method{ .rc4, .aes128, .aes256 }) |m| {
        if (m == .aes256) c.key_len = 32;
        for (0..data.len) |n| {
            const sealed = try c.encrypt(a, m, 9, 1, data[0..n]);
            if (m != .rc4) try testing.expectEqual((n / 16 + 2) * 16, sealed.len);
            try testing.expectEqualSlices(u8, data[0..n], try c.decrypt(a, m, 9, 1, sealed));
        }
    }
    // The vector depends on the data and the object.
    const one = try c.encrypt(a, .aes256, 9, 0, "same");
    const two = try c.encrypt(a, .aes256, 10, 0, "same");
    const three = try c.encrypt(a, .aes256, 9, 0, "sam!");
    try testing.expect(!std.mem.eql(u8, one[0..16], two[0..16]));
    try testing.expect(!std.mem.eql(u8, one[0..16], three[0..16]));
}

test "a stream's own crypt filter, exempt metadata and strings in a stream's dictionary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The file asks for metadata to be left in the clear.
    const source = @embedFile("enc_aes_128_clearmeta.pdf");
    var doc = try pdf.Document.open(a, source, .{});
    defer doc.deinit();
    var upd = try pdf.write.Update.init(a, &doc);
    defer upd.deinit();
    const u = upd.allocator();
    const meta = try upd.add(.{ .stream = .{ .dict = try pdf.write.makeDict(u, &.{.{ "Type", .{ .name = "Metadata" } }}), .data = "<m>readable</m>" } });
    const identity = try upd.add(.{ .stream = .{
        .dict = try pdf.write.makeDict(u, &.{.{ "Filter", .{ .name = "Crypt" } }}),
        .data = "left as it is",
        .crypt_method = .none,
    } });
    const labelled = try upd.add(.{ .stream = .{ .dict = try pdf.write.makeDict(u, &.{.{ "Label", .{ .string = "hidden label" } }}), .data = "x" } });
    const root = upd.refTo(doc.trailer.get("Root").?.ref.num);
    const cat = upd.get(root.num).asDict().?;
    try upd.set(root.num, .{ .dict = try pdf.write.dictWith(u, cat, "Test", .{ .dict = try pdf.write.makeDict(u, &.{
        .{ "M", .{ .ref = meta } },
        .{ "I", .{ .ref = identity } },
        .{ "L", .{ .ref = labelled } },
    }) }) });
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &out.writer);
    const added = out.written()[source.len..];
    try testing.expect(std.mem.indexOf(u8, added, "<m>readable</m>") != null);
    try testing.expect(std.mem.indexOf(u8, added, "left as it is") != null);
    try testing.expect(std.mem.indexOf(u8, added, "hidden label") == null);
    var again = try pdf.Document.open(a, out.written(), .{});
    defer again.deinit();
    const t = again.getDict(again.catalog().?, "Test").?;
    try testing.expectEqualStrings("<m>readable</m>", try again.streamData(again.get(t, "M").?.stream));
    try testing.expectEqualStrings("left as it is", try again.streamData(again.get(t, "I").?.stream));
    try testing.expectEqualStrings("hidden label", again.get(again.get(t, "L").?.stream.dict, "Label").?.string);
}
