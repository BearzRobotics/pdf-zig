// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! New documents written encrypted, the owner password and `/EFF`
//! (decision 0025, step E).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const compose = pdf.compose;

const secret = "the secret title";
const attached = "the attached secret bytes, which are long enough to be worth finding";

fn build(a: Allocator, how: pdf.write.Encryption) ![]u8 {
    var b = compose.Builder.init(a, .{ .encryption = how });
    defer b.deinit();
    var canvas = try pdf.draw.Canvas.init(a, 200, 100);
    defer canvas.deinit();
    try canvas.text(.{ .builtin = .helvetica }, 10, 10, 50, "Visible words here");
    try b.addPage(&canvas);
    try b.setInfo(.{ .title = secret });
    _ = try b.attach("note.txt", attached, .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    return out.written();
}

fn passwords() pdf.write.Encryption {
    return .{ .io = testing.io, .user_password = "user pw", .owner_password = "owner pw" };
}

fn open(a: Allocator, bytes: []const u8, password: []const u8) !pdf.Document {
    return pdf.Document.open(a, bytes, .{ .password = password });
}

fn words(a: Allocator, doc: *pdf.Document) ![]const u8 {
    const pl = try pdf.pages.PageList.build(doc);
    var r = pdf.Renderer.init(doc, .{});
    defer r.deinit();
    var list = try r.render(a, pdf.pages.page(doc, pl, 0).?);
    defer list.deinit();
    return pdf.text.extract(a, &list, .reading);
}

fn attachment(a: Allocator, doc: *pdf.Document) ![]const u8 {
    const found = try pdf.attachments.list(a, doc, .{});
    try testing.expectEqual(@as(usize, 1), found.len);
    return pdf.attachments.extract(a, doc, found[0], 1 << 20);
}

test "an encrypted new document opens with either password and no other" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try build(a, passwords());
    try testing.expect(std.mem.startsWith(u8, bytes, "%PDF-2.0"));
    for ([_][]const u8{ secret, attached, "Visible words", "user pw", "owner pw" }) |clear| {
        try testing.expect(std.mem.indexOf(u8, bytes, clear) == null);
    }
    try testing.expectError(error.PasswordRequired, open(a, bytes, ""));
    try testing.expectError(error.PasswordRequired, open(a, bytes, "wrong"));
    for ([_]struct { []const u8, bool }{ .{ "user pw", false }, .{ "owner pw", true } }) |c| {
        var doc = try open(a, bytes, c[0]);
        defer doc.deinit();
        try testing.expect(!doc.repaired);
        try testing.expectEqual(c[1], doc.crypt.?.owner);
        try testing.expectEqualStrings("Visible words here\n", try words(a, &doc));
        const info = try pdf.docinfo.read(a, &doc);
        try testing.expectEqualStrings(secret, info.title);
        try testing.expectEqualStrings(attached, try attachment(a, &doc));
    }
    // Two documents do not share a key.
    try testing.expect(!std.mem.eql(u8, bytes, try build(a, passwords())));
}

test "no user password, no owner password; permissions are recorded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s: pdf.write.Encryption = .{ .io = testing.io };
    s.permissions = .{ .modify = false, .copy = false, .print_high = false };
    const bytes = try build(a, s);
    var doc = try open(a, bytes, "");
    defer doc.deinit();
    try testing.expectEqualStrings("Visible words here\n", try words(a, &doc));
    const p: u32 = @bitCast(@as(i32, @intCast(doc.getInt(doc.encrypt_dict, "P").?)));
    try testing.expectEqual(@as(u32, 0xFFFFF0C0 | (1 << 2) | (1 << 5) | (1 << 8) | (1 << 9) | (1 << 10)), p);
    // With only a user password, it is the owner's too.
    s.user_password = "one";
    const only = try build(a, s);
    var again = try open(a, only, "one");
    defer again.deinit();
    try testing.expect(!again.crypt.?.owner);
}

test "attachments only: the document reads, the attached file does not without the password" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = passwords();
    s.attachments_only = true;
    s.user_password = "";
    s.owner_password = "";
    s.user_password = "attach pw";
    const bytes = try build(a, s);
    try testing.expect(std.mem.indexOf(u8, bytes, attached) == null);
    var doc = try open(a, bytes, "attach pw");
    defer doc.deinit();
    try testing.expectEqualStrings("Visible words here\n", try words(a, &doc));
    try testing.expectEqualStrings(attached, try attachment(a, &doc));
    try testing.expectEqualStrings("Identity", doc.getName(doc.encrypt_dict, "StmF").?);
    try testing.expectEqualStrings("StdCF", doc.getName(doc.encrypt_dict, "EFF").?);
    // The names are readable, the checksum of the contents is not there.
    try testing.expect(std.mem.indexOf(u8, bytes, "/CheckSum") == null);
    try testing.expect(std.mem.indexOf(u8, bytes, "/Crypt") != null);
}

test "an encrypted file is rewritten encrypted without asking for decrypted output, and then edited" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source = try open(a, @embedFile("enc_aes_128.pdf"), "");
    defer source.deinit();
    var b = compose.Builder.init(a, .{ .encryption = passwords() });
    defer b.deinit();
    try b.importPages(&source, &.{0}, .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    var doc = try open(a, out.written(), "owner pw");
    defer doc.deinit();
    try testing.expectEqualStrings("Hello encrypted world\n", try words(a, &doc));
    var upd = try pdf.write.Update.init(a, &doc);
    defer upd.deinit();
    const pl = try pdf.pages.PageList.build(&doc);
    _ = try pdf.annot.addNote(&upd, pdf.pages.page(&doc, pl, 0).?, 5, 5, .{ .contents = "added later" });
    var edited: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &edited.writer);
    try testing.expect(std.mem.indexOf(u8, edited.written(), "added later") == null);
    var last = try open(a, edited.written(), "user pw");
    defer last.deinit();
    const pl2 = try pdf.pages.PageList.build(&last);
    const notes = try pdf.annot.list(a, &last, pdf.pages.page(&last, pl2, 0).?);
    try testing.expectEqualStrings("added later", notes[0].contents);
}

test "the owner password of files qpdf made opens them, for every revision" {
    // The owner password of all these fixtures is "o" (test/fixtures/README.md).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_][]const u8{
        @embedFile("enc_rc4_40_pw.pdf"),         @embedFile("enc_rc4_128_pw.pdf"),        @embedFile("enc_aes_256_pw.pdf"),
        @embedFile("enc_rc4_40.pdf"),            @embedFile("enc_rc4_128.pdf"),           @embedFile("enc_aes_128.pdf"),
        @embedFile("enc_aes_256.pdf"),           @embedFile("enc_aes_256_r5.pdf"),        @embedFile("enc_rc4_r3_pdfdoc_pw.pdf"),
        @embedFile("enc_aes_128_pdfdoc_pw.pdf"), @embedFile("enc_aes_256_mapped_pw.pdf"),
    };
    for (files, 0..) |bytes, i| {
        var doc = open(a, bytes, "o") catch |err| {
            std.debug.print("owner password not accepted: file {d}\n", .{i});
            return err;
        };
        defer doc.deinit();
        try testing.expect(doc.crypt.?.owner);
        try testing.expectEqualStrings("Hello encrypted world\n", try words(a, &doc));
    }
}

test "the keys, /Perms and the prepared password" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = passwords();
    s.permissions = .{ .copy = false };
    // A soft hyphen is dropped in preparing a password.
    s.user_password = "pa\u{00AD}ss";
    var first = try open(a, try build(a, s), "pass");
    defer first.deinit();
    var second = try open(a, try build(a, s), "pa\u{00AD}ss");
    defer second.deinit();
    const key = first.crypt.?.key;
    try testing.expect(!std.mem.eql(u8, &key, &second.crypt.?.key));
    try testing.expect(!std.mem.allEqual(u8, &key, 0));

    // Algorithm 13: /Perms deciphers to the permissions and a mark.
    var plain: [16]u8 = undefined;
    std.crypto.core.aes.Aes256.initDec(key).decrypt(&plain, first.get(first.encrypt_dict, "Perms").?.string[0..16]);
    try testing.expectEqual(s.permissions.value(), std.mem.readInt(i32, plain[0..4], .little));
    try testing.expectEqualSlices(u8, "\xff\xff\xff\xffTadb", plain[4..12]);
}

test "with no passwords at all, an owner's is not made up" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = passwords();
    s.owner_password = "";
    const bytes = try build(a, s);
    try testing.expectError(error.PasswordRequired, open(a, bytes, ""));
}

test "an embedded font, written last, is encrypted too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var font = try pdf.truetype.Font.init(testing.allocator, try @import("test_font.zig").make(a, .{}), .{});
    defer font.deinit();
    var b = compose.Builder.init(a, .{ .encryption = passwords() });
    defer b.deinit();
    var canvas = try pdf.draw.Canvas.init(a, 200, 100);
    defer canvas.deinit();
    try canvas.text(.{ .embedded = &font }, 10, 10, 50, "AB");
    try b.addPage(&canvas);
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    var doc = try open(a, out.written(), "user pw");
    defer doc.deinit();
    try testing.expectEqualStrings("AB\n", try words(a, &doc));
}

test "/EFF alone says how attachments are encrypted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = passwords();
    s.attachments_only = true;
    const bytes = try build(a, s);
    // As a writer that relies on `/EFF` would make it: the stream names no filter
    // of its own. Same length, so that no offset moves.
    for ([_][2][]const u8{
        .{ "[/Crypt /FlateDecode]", "[/FlateDecode       ]" },
        .{ "[<< /Name /StdCF >> null]", "[null                   ]" },
    }) |change| {
        try testing.expectEqual(change[0].len, change[1].len);
        const at = std.mem.indexOf(u8, bytes, change[0]).?;
        @memcpy(bytes[at..][0..change[1].len], change[1]);
    }
    var doc = try open(a, bytes, "user pw");
    defer doc.deinit();
    try testing.expectEqualStrings(attached, try attachment(a, &doc));
}
