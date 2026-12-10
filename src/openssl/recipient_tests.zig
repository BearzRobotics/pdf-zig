// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Public-key encrypted files (decision 0025, step G). Keys, certificates and
//! envelopes are made here at run time. The files are also checked by hand
//! against pyHanko's (`test/tools/pubsec-check.py`).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const openssl = @import("pdf_openssl");
const c = @import("c");

/// Each certificate has its own serial: OpenSSL finds a recipient's entry by
/// issuer and serial, and answers a wrong key for that entry with random bytes.
var serial: c_long = 7;

const Identity = struct {
    key: *c.EVP_PKEY,
    certificate: *c.X509,

    fn make(curve: ?[*:0]const u8) !Identity {
        const context = c.EVP_PKEY_CTX_new_from_name(null, if (curve != null) "EC" else "RSA", null) orelse return error.OpenSSL;
        defer c.EVP_PKEY_CTX_free(context);
        if (c.EVP_PKEY_keygen_init(context) != 1) return error.OpenSSL;
        if (curve) |name| {
            if (c.EVP_PKEY_CTX_set_group_name(context, name) != 1) return error.OpenSSL;
        } else if (c.EVP_PKEY_CTX_set_rsa_keygen_bits(context, 2048) != 1) return error.OpenSSL;
        var key: ?*c.EVP_PKEY = null;
        if (c.EVP_PKEY_generate(context, @ptrCast(&key)) != 1) return error.OpenSSL;
        const certificate = c.X509_new() orelse return error.OpenSSL;
        const name = c.X509_get_subject_name(certificate);
        serial += 1;
        if (c.X509_set_version(certificate, 2) != 1 or c.ASN1_INTEGER_set(c.X509_get_serialNumber(certificate), serial) != 1 or
            c.X509_gmtime_adj(c.X509_getm_notBefore(certificate), 0) == null or
            c.X509_gmtime_adj(c.X509_getm_notAfter(certificate), 3600) == null or
            c.X509_set_pubkey(certificate, key) != 1 or
            c.X509_NAME_add_entry_by_txt(@constCast(name), "CN", c.MBSTRING_ASC, "pdf-zig test", -1, -1, 0) != 1 or
            c.X509_set_issuer_name(certificate, name) != 1 or
            c.X509_sign(certificate, key, c.EVP_sha256()) <= 0) return error.OpenSSL;
        return .{ .key = key.?, .certificate = certificate };
    }

    fn deinit(self: Identity) void {
        c.EVP_PKEY_free(self.key);
        c.X509_free(self.certificate);
    }

    /// Not owned: do not `deinit` the result.
    fn recipient(self: Identity) openssl.RecipientKey {
        return .{ .loaded = .{ .key = self.key, .certificate = self.certificate } };
    }
};

/// The DER of an enveloped-data object holding `content` for `to`.
fn envelope(a: Allocator, to: Identity, content: []const u8) ![]const u8 {
    const stack = c.OPENSSL_sk_new_null() orelse return error.OpenSSL;
    defer c.OPENSSL_sk_free(stack);
    if (c.OPENSSL_sk_push(stack, to.certificate) <= 0) return error.OpenSSL;
    const in = c.BIO_new_mem_buf(content.ptr, @intCast(content.len)) orelse return error.OpenSSL;
    defer _ = c.BIO_free(in);
    const message = c.CMS_encrypt(@ptrCast(stack), in, c.EVP_aes_256_cbc(), c.CMS_BINARY) orelse return error.OpenSSL;
    defer c.CMS_ContentInfo_free(message);
    const size = c.i2d_CMS_ContentInfo(message, null);
    if (size <= 0) return error.OpenSSL;
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    _ = c.i2d_CMS_ContentInfo(message, &end);
    return out;
}

const Kind = struct {
    v: i64,
    /// For V 1 and 2 the key length in bytes.
    len: u8 = 16,
    cfm: []const u8 = "",
    clear_metadata: bool = false,
    permissions: i32 = -4,
    /// Appended to the recipients' array, for hostile cases.
    first_junk: bool = false,
    /// What the envelope holds beyond the seed: 4 bytes of permissions.
    extra: usize = 4,
    /// A second crypt filter, as good as the first, for strings.
    two_filters: bool = false,
};

const seed = "abcdefghij0123456789";

/// A one-page file saying "Hello recipient", encrypted for `to`.
fn file(a: Allocator, to: Identity, kind: Kind) ![]const u8 {
    var content: [48]u8 = @splat(0);
    content[0..20].* = seed.*;
    std.mem.writeInt(i32, content[20..24], kind.permissions, .big);
    var envelopes: std.ArrayList([]const u8) = .empty;
    if (kind.first_junk) try envelopes.append(a, "not an envelope");
    try envelopes.append(a, try envelope(a, to, content[0 .. 20 + kind.extra]));

    const open_metadata = kind.v >= 4 and kind.clear_metadata;
    var key: [32]u8 = @splat(0);
    if (kind.v == 5) {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(seed);
        for (envelopes.items) |e| h.update(e);
        if (open_metadata) h.update("\xff\xff\xff\xff");
        h.final(&key);
    } else {
        var h = std.crypto.hash.Sha1.init(.{});
        h.update(seed);
        for (envelopes.items) |e| h.update(e);
        if (open_metadata) h.update("\xff\xff\xff\xff");
        key[0..20].* = h.finalResult();
    }
    const method: pdf.crypt.Method = if (std.mem.eql(u8, kind.cfm, "AESV2")) .aes128 else if (std.mem.eql(u8, kind.cfm, "AESV3")) .aes256 else .rc4;
    const sealer: pdf.crypt.Crypt = .{
        .key = key,
        .key_len = if (kind.v == 5) 32 else kind.len,
        .stream_method = method,
        .string_method = method,
        .file_method = method,
        .encrypt_metadata = !kind.clear_metadata,
        .encrypt_obj = 7,
    };

    const strings = try a.alloc(pdf.Object, envelopes.items.len);
    for (envelopes.items, strings) |e, *s| s.* = .{ .string = e };
    var encrypt = try pdf.write.makeDict(a, &.{
        .{ "Filter", .{ .name = "Adobe.PubSec" } },
        .{ "V", .{ .integer = kind.v } },
    });
    if (kind.v < 4) {
        encrypt = try pdf.write.dictWith(a, encrypt, "SubFilter", .{ .name = if (kind.v == 1) "adbe.pkcs7.s3" else "adbe.pkcs7.s4" });
        encrypt = try pdf.write.dictWith(a, encrypt, "Length", .{ .integer = @as(i64, kind.len) * 8 });
        encrypt = try pdf.write.dictWith(a, encrypt, "Recipients", .{ .array = strings });
    } else {
        const filter = try pdf.write.makeDict(a, &.{
            .{ "CFM", .{ .name = kind.cfm } },
            .{ "Recipients", .{ .array = strings } },
            .{ "EncryptMetadata", .{ .boolean = !kind.clear_metadata } },
        });
        encrypt = try pdf.write.dictWith(a, encrypt, "SubFilter", .{ .name = "adbe.pkcs7.s5" });
        encrypt = try pdf.write.dictWith(a, encrypt, "CF", .{ .dict = try pdf.write.makeDict(a, &.{ .{ "DefaultCryptFilter", .{ .dict = filter } }, .{ "Second", .{ .dict = filter } } }) });
        encrypt = try pdf.write.dictWith(a, encrypt, "StmF", .{ .name = "DefaultCryptFilter" });
        encrypt = try pdf.write.dictWith(a, encrypt, "StrF", .{ .name = if (kind.two_filters) "Second" else "DefaultCryptFilter" });
    }

    const ref = struct {
        fn to_(num: u32) pdf.Object {
            return .{ .ref = .{ .num = num } };
        }
    }.to_;
    const box = try a.dupe(pdf.Object, &.{ .{ .integer = 0 }, .{ .integer = 0 }, .{ .integer = 200 }, .{ .integer = 100 } });
    const objects = [_]pdf.Object{
        .{ .dict = try pdf.write.makeDict(a, &.{ .{ "Type", .{ .name = "Catalog" } }, .{ "Pages", ref(2) } }) },
        .{ .dict = try pdf.write.makeDict(a, &.{ .{ "Type", .{ .name = "Pages" } }, .{ "Kids", .{ .array = try a.dupe(pdf.Object, &.{ref(3)}) } }, .{ "Count", .{ .integer = 1 } } }) },
        .{ .dict = try pdf.write.makeDict(a, &.{
            .{ "Type", .{ .name = "Page" } },
            .{ "Parent", ref(2) },
            .{ "MediaBox", .{ .array = box } },
            .{ "Contents", ref(4) },
            .{ "Resources", .{ .dict = try pdf.write.makeDict(a, &.{.{ "Font", .{ .dict = try pdf.write.makeDict(a, &.{.{ "F", ref(5) }}) } }}) } },
        }) },
        .{ .stream = .{ .dict = .{}, .data = "BT /F 12 Tf 10 50 Td (Hello recipient) Tj ET" } },
        .{ .dict = try pdf.write.makeDict(a, &.{ .{ "Type", .{ .name = "Font" } }, .{ "Subtype", .{ .name = "Type1" } }, .{ "BaseFont", .{ .name = "Helvetica" } } }) },
        .{ .dict = try pdf.write.makeDict(a, &.{.{ "Title", .{ .string = "a title for few" } }}) },
        .{ .dict = encrypt },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("%PDF-1.7\n");
    var offsets: [objects.len]usize = undefined;
    for (objects, &offsets, 1..) |o, *offset, num| {
        offset.* = out.written().len;
        var sealed = try sealer.encryptObject(a, o, @intCast(num), 0, 0);
        if (sealed == .stream) sealed.stream.dict = try pdf.write.dictWith(a, sealed.stream.dict, "Length", .{ .integer = @intCast(sealed.stream.data.len) });
        try w.print("{d} 0 obj\n", .{num});
        try pdf.write.writeObject(w, sealed);
        try w.writeAll("\nendobj\n");
    }
    const xref = out.written().len;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{objects.len + 1});
    for (offsets) |offset| try w.print("{d:0>10} 00000 n \n", .{offset});
    try w.print("trailer\n<< /Size {d} /Root 1 0 R /Info 6 0 R /Encrypt 7 0 R /ID [<00> <00>] >>\nstartxref\n{d}\n%%EOF\n", .{ objects.len + 1, xref });
    return out.written();
}

const kinds = [_]Kind{
    .{ .v = 1, .len = 5 },
    .{ .v = 2, .len = 16 },
    .{ .v = 4, .cfm = "V2" },
    .{ .v = 4, .cfm = "AESV2" },
    .{ .v = 4, .cfm = "AESV2", .clear_metadata = true },
    .{ .v = 5, .len = 32, .cfm = "AESV3" },
    .{ .v = 5, .len = 32, .cfm = "AESV3", .clear_metadata = true },
};

fn expectOpens(a: Allocator, bytes: []const u8, certificate: pdf.crypt.Certificate) !void {
    var doc = try pdf.Document.open(a, bytes, .{ .certificate = certificate });
    defer doc.deinit();
    try testing.expect(!doc.repaired);
    const info = try pdf.docinfo.read(a, &doc);
    try testing.expectEqualStrings("a title for few", info.title);
    const list = try pdf.pages.PageList.build(&doc);
    var r = pdf.Renderer.init(&doc, .{});
    defer r.deinit();
    var dl = try r.render(a, pdf.pages.page(&doc, list, 0).?);
    defer dl.deinit();
    try testing.expectEqualStrings("Hello recipient\n", try pdf.text.extract(a, &dl, .reading));
}

test "every form of public-key encryption opens for its recipient, and for no one else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = try Identity.make(null);
    defer mine.deinit();
    const other = try Identity.make(null);
    defer other.deinit();
    var me = mine.recipient();
    var them = other.recipient();
    for (kinds, 0..) |kind, i| {
        errdefer std.debug.print("kind {d}\n", .{i});
        const bytes = try file(a, mine, kind);
        try testing.expect(std.mem.indexOf(u8, bytes, "Hello recipient") == null);
        try expectOpens(a, bytes, me.certificate());
        try testing.expectError(error.PasswordRequired, pdf.Document.open(a, bytes, .{ .certificate = them.certificate() }));
        try testing.expectError(error.UnsupportedEncryption, pdf.Document.open(a, bytes, .{}));
    }
}

test "an elliptic-curve recipient; a recipient object that cannot be read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const curve = try Identity.make("prime256v1");
    defer curve.deinit();
    var me = curve.recipient();
    var kind = kinds[5];
    try expectOpens(a, try file(a, curve, kind), me.certificate());
    // The key is a hash of all of them, the unreadable one included.
    kind.first_junk = true;
    try expectOpens(a, try file(a, curve, kind), me.certificate());
}

test "the recipient's permissions are told, and the file is edited with its key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = try Identity.make(null);
    defer mine.deinit();
    var me = mine.recipient();
    var kind = kinds[3];
    kind.permissions = -44;
    const bytes = try file(a, mine, kind);
    var doc = try pdf.Document.open(a, bytes, .{ .certificate = me.certificate() });
    defer doc.deinit();
    try testing.expectEqual(@as(?i32, -44), doc.crypt.?.recipient_permissions);
    var upd = try pdf.write.Update.init(a, &doc);
    defer upd.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    _ = try pdf.annot.addNote(&upd, pdf.pages.page(&doc, list, 0).?, 5, 5, .{ .contents = "a reply" });
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "a reply") == null);
    var again = try pdf.Document.open(a, out.written(), .{ .certificate = me.certificate() });
    defer again.deinit();
    const list2 = try pdf.pages.PageList.build(&again);
    const notes = try pdf.annot.list(a, &again, pdf.pages.page(&again, list2, 0).?);
    try testing.expectEqualStrings("a reply", notes[0].contents);
}

test "a recipient's key is read from PEM and PKCS #12, whatever its certificate is for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = try Identity.make(null);
    defer mine.deinit();
    const bytes = try file(a, mine, kinds[5]);

    const bio = c.BIO_new(c.BIO_s_mem()) orelse return error.OpenSSL;
    defer _ = c.BIO_free(bio);
    if (c.PEM_write_bio_PrivateKey(bio, mine.key, null, null, 0, null, null) != 1) return error.OpenSSL;
    if (c.PEM_write_bio_X509(bio, mine.certificate) != 1) return error.OpenSSL;
    var data: [*c]u8 = null;
    const size = c.BIO_ctrl(bio, c.BIO_CTRL_INFO, 0, @ptrCast(&data));
    const pem = data[0..@intCast(size)];
    var from_pem = try openssl.RecipientKey.fromPem(pem, pem, "");
    defer from_pem.deinit();
    try expectOpens(a, bytes, from_pem.certificate());

    const packed_file = c.PKCS12_create("secret", "test", mine.key, mine.certificate, null, 0, 0, 0, 0, 0) orelse return error.OpenSSL;
    defer c.PKCS12_free(packed_file);
    const der = try a.alloc(u8, @intCast(c.i2d_PKCS12(packed_file, null)));
    var end: [*c]u8 = der.ptr;
    _ = c.i2d_PKCS12(packed_file, &end);
    try testing.expectError(error.WrongPassword, openssl.RecipientKey.fromPkcs12(der, "no"));
    var from_p12 = try openssl.RecipientKey.fromPkcs12(der, "secret");
    defer from_p12.deinit();
    try expectOpens(a, bytes, from_p12.certificate());
}

test "damaged public-key dictionaries are refused, and memory may run out anywhere" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = try Identity.make(null);
    defer mine.deinit();
    var me = mine.recipient();
    const bytes = try file(a, mine, kinds[3]);
    // Same length, so that no offset moves.
    for ([_]struct { []const u8, []const u8, anyerror }{
        .{ "/Recipients", "/Recipientz", error.UnsupportedEncryption },
        .{ "/V 4", "/V 3", error.UnsupportedEncryption },
        .{ "/StrF /DefaultCryptFilter", "/StrF /DefaultCryptFilteX", error.UnsupportedEncryption },
        .{ "/CFM /AESV2", "/CFM /AESV3", error.UnsupportedEncryption },
    }) |case| {
        const damaged = try a.dupe(u8, bytes);
        const at = std.mem.indexOf(u8, damaged, case[0]).?;
        @memcpy(damaged[at..][0..case[1].len], case[1]);
        try testing.expectError(case[2], pdf.Document.open(a, damaged, .{ .certificate = me.certificate() }));
    }
    // Version 5 takes AES-256 only; strings and streams take one filter; an
    // envelope holds 20 or 24 bytes.
    const v5 = try a.dupe(u8, try file(a, mine, kinds[5]));
    const at = std.mem.indexOf(u8, v5, "/CFM /AESV3").?;
    v5[at + "/CFM /AESV".len] = '2';
    try testing.expectError(error.UnsupportedEncryption, pdf.Document.open(a, v5, .{ .certificate = me.certificate() }));
    var two = kinds[3];
    two.two_filters = true;
    try testing.expectError(error.UnsupportedEncryption, pdf.Document.open(a, try file(a, mine, two), .{ .certificate = me.certificate() }));
    var long = kinds[3];
    long.extra = 10;
    try testing.expectError(error.PasswordRequired, pdf.Document.open(a, try file(a, mine, long), .{ .certificate = me.certificate() }));
    var bare = kinds[3];
    bare.extra = 0;
    try expectOpens(a, try file(a, mine, bare), me.certificate());
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn open(gpa: Allocator, data: []const u8, certificate: pdf.crypt.Certificate) !void {
            var doc = try pdf.Document.open(gpa, data, .{ .certificate = certificate });
            doc.deinit();
        }
    }.open, .{ bytes, me.certificate() });
}
