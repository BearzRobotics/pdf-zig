// SPDX-License-Identifier: LGPL-2.0-or-later
//! `pdf_openssl`'s signer: what it signs is checked by the backend's verifier
//! and judge. **Keys, certificates and the time stamp authority are made when
//! the tests run and kept in memory only.**

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");
const openssl = @import("pdf_openssl");

const sign = pdf.sign;
const verify = pdf.verify;
const trust = pdf.trust;
const SigningKey = openssl.SigningKey;

fn now() i64 {
    return std.Io.Clock.now(.real, testing.io).toSeconds();
}

const day = 24 * 60 * 60;

const Kind = enum { rsa, rsa_short, p256, p384, p521, koblitz, ed25519 };

fn newKey(kind: Kind) !*c.EVP_PKEY {
    const name = switch (kind) {
        .rsa, .rsa_short => "RSA",
        .ed25519 => "ED25519",
        else => "EC",
    };
    const context = c.EVP_PKEY_CTX_new_from_name(null, name, null) orelse return error.OpenSSL;
    defer c.EVP_PKEY_CTX_free(context);
    if (c.EVP_PKEY_keygen_init(context) != 1) return error.OpenSSL;
    switch (kind) {
        .rsa, .rsa_short => if (c.EVP_PKEY_CTX_set_rsa_keygen_bits(context, if (kind == .rsa) 2048 else 1024) != 1) return error.OpenSSL,
        .p256, .p384, .p521, .koblitz => {
            const group = switch (kind) {
                .p256 => "prime256v1",
                .p384 => "secp384r1",
                .p521 => "secp521r1",
                else => "secp256k1",
            };
            if (c.EVP_PKEY_CTX_set_group_name(context, group) != 1) return error.OpenSSL;
        },
        .ed25519 => {},
    }
    var key: ?*c.EVP_PKEY = null;
    if (c.EVP_PKEY_generate(context, @ptrCast(&key)) != 1) return error.OpenSSL;
    return key.?;
}

const Extension = struct { c_int, [*:0]const u8 };

const authority_extensions = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:TRUE" },
    .{ c.NID_key_usage, "critical,keyCertSign,cRLSign" },
};
const signer_extensions = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:FALSE" },
    .{ c.NID_key_usage, "critical,digitalSignature" },
    .{ c.NID_ext_key_usage, "emailProtection" },
};
const stamper_extensions = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:FALSE" },
    .{ c.NID_key_usage, "critical,digitalSignature" },
    .{ c.NID_ext_key_usage, "critical,timeStamping" },
};
const server_extensions = [_]Extension{.{ c.NID_ext_key_usage, "serverAuth" }};

const Identity = struct {
    key: *c.EVP_PKEY,
    certificate: *c.X509,

    fn deinit(self: Identity) void {
        c.EVP_PKEY_free(self.key);
        c.X509_free(self.certificate);
    }

    fn der(self: Identity, a: Allocator) ![]const u8 {
        const size = c.i2d_X509(self.certificate, null);
        const out = try a.alloc(u8, @intCast(size));
        var end: [*c]u8 = out.ptr;
        _ = c.i2d_X509(self.certificate, &end);
        return out;
    }
};

var serial: c_long = 1;

/// A certificate for a new key, issued by `issuer`, or by itself.
fn identity(kind: Kind, comptime name: [:0]const u8, extensions: []const Extension, issuer: ?Identity, from: i64, until: i64) !Identity {
    const key = try newKey(kind);
    errdefer c.EVP_PKEY_free(key);
    const certificate = c.X509_new() orelse return error.OpenSSL;
    errdefer c.X509_free(certificate);
    serial += 1;
    if (c.X509_set_version(certificate, 2) != 1 or c.ASN1_INTEGER_set(c.X509_get_serialNumber(certificate), serial) != 1 or
        c.ASN1_TIME_set(c.X509_getm_notBefore(certificate), @intCast(from)) == null or
        c.ASN1_TIME_set(c.X509_getm_notAfter(certificate), @intCast(until)) == null or
        c.X509_set_pubkey(certificate, key) != 1) return error.OpenSSL;
    const subject = c.X509_NAME_new() orelse return error.OpenSSL;
    defer c.X509_NAME_free(subject);
    const common: [:0]const u8 = "pdf-zig test " ++ name;
    if (c.X509_NAME_add_entry_by_txt(subject, "CN", c.MBSTRING_ASC, common.ptr, -1, -1, 0) != 1 or
        c.X509_set_subject_name(certificate, subject) != 1) return error.OpenSSL;
    const above = if (issuer) |i| i.certificate else certificate;
    if (c.X509_set_issuer_name(certificate, c.X509_get_subject_name(above)) != 1) return error.OpenSSL;
    var context: c.X509V3_CTX = undefined;
    c.X509V3_set_ctx(&context, above, certificate, null, null, 0);
    for (extensions) |extension| {
        const made = c.X509V3_EXT_conf_nid(null, &context, extension[0], extension[1]) orelse return error.OpenSSL;
        defer c.X509_EXTENSION_free(made);
        if (c.X509_add_ext(certificate, made, -1) != 1) return error.OpenSSL;
    }
    const signing_key = if (issuer) |i| i.key else key;
    const md = if (c.EVP_PKEY_get_base_id(signing_key) == c.EVP_PKEY_ED25519) null else c.EVP_sha256();
    if (c.X509_sign(certificate, signing_key, md) <= 0) return error.OpenSSL;
    return .{ .key = key, .certificate = certificate };
}

fn memory(a: Allocator, bio: *c.BIO) ![]const u8 {
    var data: [*c]u8 = null;
    const size = c.BIO_ctrl(bio, c.BIO_CTRL_INFO, 0, @ptrCast(&data));
    return a.dupe(u8, data[0..@intCast(size)]);
}

fn keyPem(a: Allocator, key: *c.EVP_PKEY, password: []const u8) ![]const u8 {
    const bio = c.BIO_new(c.BIO_s_mem()) orelse return error.OpenSSL;
    defer _ = c.BIO_free(bio);
    const cipher = if (password.len > 0) c.EVP_aes_256_cbc() else null;
    const secret: [*c]const u8 = if (password.len > 0) password.ptr else null;
    if (c.PEM_write_bio_PrivateKey(bio, key, cipher, secret, @intCast(password.len), null, null) != 1) return error.OpenSSL;
    return memory(a, bio);
}

fn certificatesPem(a: Allocator, certificates: []const *c.X509) ![]const u8 {
    const bio = c.BIO_new(c.BIO_s_mem()) orelse return error.OpenSSL;
    defer _ = c.BIO_free(bio);
    for (certificates) |certificate| if (c.PEM_write_bio_X509(bio, certificate) != 1) return error.OpenSSL;
    return memory(a, bio);
}

fn pkcs12(a: Allocator, who: Identity, above: []const *c.X509, password: [:0]const u8) ![]const u8 {
    return pkcs12Of(a, who.key, who.certificate, above, password);
}

fn pkcs12Of(a: Allocator, key: ?*c.EVP_PKEY, certificate: ?*c.X509, above: []const *c.X509, password: [:0]const u8) ![]const u8 {
    const stack = c.OPENSSL_sk_new_null() orelse return error.OpenSSL;
    defer c.OPENSSL_sk_free(stack);
    for (above) |other| if (c.OPENSSL_sk_push(stack, other) <= 0) return error.OpenSSL;
    const file = c.PKCS12_create(password.ptr, "test", key, certificate, @ptrCast(stack), 0, 0, 0, 0, 0) orelse return error.OpenSSL;
    defer c.PKCS12_free(file);
    const size = c.i2d_PKCS12(file, null);
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    _ = c.i2d_PKCS12(file, &end);
    return out;
}

/// A time stamp authority in memory, which stamps the present.
const Tsa = struct {
    who: Identity,
    above: *c.X509,
    /// What it does to the request before answering, or to the answer after.
    spoil: enum { nothing, imprint, no_certificate, trailing_byte, truncated, replay, refuse, rejected, unavailable, garbage } = .nothing,
    /// The last answer, for `replay`. Its memory is the test's.
    last: []const u8 = "",
    keep: Allocator,
    calls: usize = 0,

    fn stamper(self: *Tsa) sign.TimeStamper {
        return .{ .ptr = self, .stamp = answer };
    }

    var number: c_long = 100;

    fn nextSerial(_: ?*c.TS_RESP_CTX, _: ?*anyopaque) callconv(.c) ?*c.ASN1_INTEGER {
        const out = c.ASN1_INTEGER_new() orelse return null;
        number += 1;
        _ = c.ASN1_INTEGER_set(out, number);
        return out;
    }

    fn answer(ptr: *anyopaque, a: Allocator, request: []const u8) error{ OutOfMemory, TimeStampUnavailable }![]const u8 {
        const self: *Tsa = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.spoil == .unavailable) return error.TimeStampUnavailable;
        if (self.spoil == .garbage) return "not a response";
        if (self.spoil == .replay) return a.dupe(u8, self.last);
        const asked = try a.dupe(u8, request);
        // SHA-256's imprint follows its algorithm: `04 20` and the digest.
        if (self.spoil == .imprint) {
            const at = std.mem.indexOf(u8, asked, &.{ 0x05, 0x00, 0x04, 0x20 }).?;
            asked[at + 4] ^= 1;
        }
        // `certReq`, the last field, set to false.
        if (self.spoil == .no_certificate) asked[asked.len - 1] = 0;
        const made = self.respond(a, asked) catch return error.TimeStampUnavailable;
        self.last = self.keep.dupe(u8, made) catch return error.OutOfMemory;
        // A token that comes with a status that grants nothing.
        if (self.spoil == .rejected) {
            const out = try a.dupe(u8, made);
            const at = std.mem.indexOf(u8, out, &.{ 0x30, 0x03, 0x02, 0x01, 0x00 }).?;
            out[at + 4] = 2;
            return out;
        }
        if (self.spoil == .trailing_byte) return std.mem.concat(a, u8, &.{ made, "\x00" });
        if (self.spoil == .truncated) return made[0 .. made.len - 1];
        return made;
    }

    fn respond(self: *Tsa, a: Allocator, request: []const u8) ![]const u8 {
        const context = c.TS_RESP_CTX_new() orelse return error.OpenSSL;
        defer c.TS_RESP_CTX_free(context);
        c.TS_RESP_CTX_set_serial_cb(context, nextSerial, null);
        const policy = c.OBJ_txt2obj("1.2.3.4.1", 1) orelse return error.OpenSSL;
        defer c.ASN1_OBJECT_free(policy);
        const certs = c.OPENSSL_sk_new_null() orelse return error.OpenSSL;
        defer c.OPENSSL_sk_free(certs);
        if (c.OPENSSL_sk_push(certs, self.above) <= 0) return error.OpenSSL;
        // Refusing: it takes no digest that it is asked with.
        const accepted = if (self.spoil == .refuse) c.EVP_sha512() else c.EVP_sha256();
        if (c.TS_RESP_CTX_set_signer_cert(context, self.who.certificate) != 1 or
            c.TS_RESP_CTX_set_signer_key(context, self.who.key) != 1 or
            c.TS_RESP_CTX_set_signer_digest(context, c.EVP_sha256()) != 1 or
            c.TS_RESP_CTX_set_ess_cert_id_digest(context, c.EVP_sha256()) != 1 or
            c.TS_RESP_CTX_set_certs(context, @ptrCast(certs)) != 1 or
            c.TS_RESP_CTX_set_def_policy(context, policy) != 1 or
            c.TS_RESP_CTX_add_md(context, accepted) != 1) return error.OpenSSL;
        const source = c.BIO_new_mem_buf(request.ptr, @intCast(request.len)) orelse return error.OpenSSL;
        defer _ = c.BIO_free(source);
        const response = c.TS_RESP_create_response(context, source) orelse return error.OpenSSL;
        defer c.TS_RESP_free(response);
        const size = c.i2d_TS_RESP(response, null);
        if (size <= 0) return error.OpenSSL;
        const out = try a.alloc(u8, @intCast(size));
        var end: [*c]u8 = out.ptr;
        _ = c.i2d_TS_RESP(response, &end);
        return out;
    }
};

const Pki = struct {
    root: Identity,
    leaf: Identity,
    stamper: Identity,

    fn init(kind: Kind) !Pki {
        const from = now() - day;
        const until = now() + 365 * day;
        const root = try identity(.rsa, "root", &authority_extensions, null, from, until);
        errdefer root.deinit();
        const leaf = try identity(kind, "signer", &signer_extensions, root, from, until);
        errdefer leaf.deinit();
        return .{ .root = root, .leaf = leaf, .stamper = try identity(.rsa, "time stamps", &stamper_extensions, root, from, until) };
    }

    fn deinit(self: Pki) void {
        self.root.deinit();
        self.leaf.deinit();
        self.stamper.deinit();
    }

    fn signingKey(self: Pki, a: Allocator) !SigningKey {
        return SigningKey.fromPem(
            try keyPem(a, self.leaf.key, "secret"),
            try certificatesPem(a, &.{ self.leaf.certificate, self.root.certificate }),
            "secret",
        );
    }
};

fn plain(a: Allocator) ![]const u8 {
    var builder: pdf.compose.Builder = .init(a, .{});
    defer builder.deinit();
    try builder.addBlankPage(200, 300);
    var out: std.Io.Writer.Allocating = .init(a);
    try builder.write(&out.writer);
    return out.written();
}

fn signed(a: Allocator, bytes: []const u8, key: *SigningKey, options: sign.Options) ![]const u8 {
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    sign.sign(a, &doc, options, key.signer(), &out.writer) catch |err| {
        try testing.expectEqual(@as(usize, 0), out.written().len);
        return err;
    };
    return out.written();
}

const Checked = struct { integrity: verify.Report, trusted: trust.Report, value: []const u8 };

/// The newest signature of `bytes`, verified and judged with `anchors`.
fn check(a: Allocator, bytes: []const u8, options: trust.Options) !Checked {
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const found = try pdf.signature.list(a, doc, try pdf.pages.PageList.build(doc), .{});
    var s = found[0];
    for (found) |other| if (other.coverage.sound.end > s.coverage.sound.end) {
        s = other;
    };
    try testing.expectEqual(bytes.len, s.coverage.sound.end);
    const integrity = try verify.check(a, doc, s, openssl.verifier());
    return .{
        .integrity = integrity,
        .trusted = try trust.check(a, doc, found, s, integrity, openssl.verifier(), openssl.judge(), options),
        .value = s.value,
    };
}

/// The signed and unsigned attributes of a value's signer, by number.
fn expectAttributes(value: []const u8, unsigned: []const c_int) !void {
    var next: [*c]const u8 = value.ptr;
    const cms = c.d2i_CMS_ContentInfo(null, &next, @intCast(value.len)) orelse return error.OpenSSL;
    defer c.CMS_ContentInfo_free(cms);
    const signers: *const c.OPENSSL_STACK = @ptrCast(c.CMS_get0_SignerInfos(cms).?);
    try testing.expectEqual(@as(c_int, 1), c.OPENSSL_sk_num(signers));
    const info: *c.CMS_SignerInfo = @ptrCast(@alignCast(c.OPENSSL_sk_value(signers, 0).?));
    const wanted = [_]c_int{ c.NID_pkcs9_contentType, c.NID_pkcs9_messageDigest, c.NID_id_smime_aa_signingCertificateV2 };
    try testing.expectEqual(@as(c_int, wanted.len), c.CMS_signed_get_attr_count(info));
    for (wanted) |nid| try testing.expect(c.CMS_signed_get_attr_by_NID(info, nid, -1) >= 0);
    try testing.expectEqual(@as(c_int, @intCast(unsigned.len)), @max(c.CMS_unsigned_get_attr_count(info), 0));
    for (unsigned) |nid| try testing.expect(c.CMS_unsigned_get_attr_by_NID(info, nid, -1) >= 0);
    // The content is the document's, not carried.
    try testing.expectEqual(@as(c_int, 1), c.CMS_is_detached(cms));
    try testing.expectEqual(c.NID_pkcs7_data, c.OBJ_obj2nid(c.CMS_get0_eContentType(cms)));
}

test "each kind of key signs, from PEM and PKCS #12, what the backend then trusts" {
    const Case = struct { Kind, verify.Digest, @FieldType(verify.Key, "kind"), u32 };
    for ([_]Case{
        .{ .rsa, .sha256, .rsa, 2048 },
        .{ .p256, .sha256, .ecdsa, 256 },
        .{ .p384, .sha384, .ecdsa, 384 },
        .{ .p521, .sha512, .ecdsa, 521 },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pki = try Pki.init(case[0]);
        defer pki.deinit();
        const root: []const []const u8 = &.{try pki.root.der(a)};
        const original = try plain(a);

        var from_pem = try pki.signingKey(a);
        defer from_pem.deinit();
        var from_p12 = try SigningKey.fromPkcs12(try pkcs12(a, pki.leaf, &.{pki.root.certificate}, "secret"), "secret");
        defer from_p12.deinit();
        for ([_]*SigningKey{ &from_pem, &from_p12 }) |key| {
            try testing.expectEqual(@as(usize, 1), key.chain_len);
            for ([_]sign.Format{ .pkcs7_detached, .cades_detached }) |format| {
                const out = try signed(a, original, key, .{ .time = now(), .format = format });
                try testing.expect(std.mem.startsWith(u8, out, original));
                const result = try check(a, out, .{ .now = now(), .anchors = root });
                const evidence = result.integrity.integrity.intact;
                try testing.expectEqual(case[1], evidence.digest);
                try testing.expectEqual(case[2], evidence.key.kind);
                try testing.expectEqual(case[3], evidence.key.bits);
                try testing.expect(evidence.certificate_bound);
                try testing.expect(!result.integrity.weak.any());
                try testing.expectEqual(@as(?i64, null), evidence.claimed_time);
                try testing.expectEqual(@as(usize, 0), evidence.time_stamps.len);
                try testing.expectEqualSlices(u8, try pki.leaf.der(a), evidence.certificate);
                try testing.expect(result.trusted.chain == .trusted);
                try expectAttributes(result.value, &.{});
            }
        }
        // A second signature on the first.
        const once = try signed(a, original, &from_pem, .{ .time = now(), .certify = .forms_signing_and_annotations });
        const result = try check(a, once, .{ .now = now(), .anchors = root });
        try testing.expect(result.integrity.integrity == .intact);
        try testing.expectEqual(@as(c_ulong, 0), c.ERR_peek_error());
    }
}

test "keys that cannot or should not sign are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const certificates = try certificatesPem(a, &.{pki.leaf.certificate});
    const key = try keyPem(a, pki.leaf.key, "secret");
    const open_key = try keyPem(a, pki.leaf.key, "");

    // An unencrypted key needs no password, and one file may hold everything.
    var plain_key = try SigningKey.fromPem(open_key, certificates, "");
    plain_key.deinit();
    const together = try std.mem.concat(a, u8, &.{ open_key, certificates });
    var one_file = try SigningKey.fromPem(together, together, "");
    one_file.deinit();
    // The signer's certificate need not come first, and twice is once.
    var shuffled = try SigningKey.fromPem(key, try certificatesPem(a, &.{ pki.root.certificate, pki.leaf.certificate, pki.leaf.certificate }), "secret");
    try testing.expectEqual(@as(usize, 1), shuffled.chain_len);
    shuffled.deinit();

    const Wrong = struct { []const u8, []const u8, []const u8, openssl.KeyError };
    for ([_]Wrong{
        .{ key, certificates, "not it", error.WrongPassword },
        // Never a prompt at a terminal.
        .{ key, certificates, "", error.WrongPassword },
        .{ key, certificates, "secret\x00", error.WrongPassword },
        .{ key, certificates, &@as([1024]u8, @splat('s')), error.WrongPassword },
        .{ "no key", certificates, "", error.UnreadableKey },
        .{ certificates, certificates, "", error.UnreadableKey },
        .{ key, "no certificate", "secret", error.NoCertificate },
        .{ key, try certificatesPem(a, &.{pki.root.certificate}), "secret", error.KeyMismatch },
        .{ key, try std.mem.concat(a, u8, &.{ certificates, "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n" }), "secret", error.UnreadableKey },
    }) |wrong| {
        try testing.expectError(wrong[3], SigningKey.fromPem(wrong[0], wrong[1], wrong[2]));
        try testing.expectEqual(@as(c_ulong, 0), c.ERR_peek_error());
    }

    const file = try pkcs12(a, pki.leaf, &.{pki.root.certificate}, "secret");
    try testing.expectError(error.WrongPassword, SigningKey.fromPkcs12(file, "not it"));
    try testing.expectError(error.WrongPassword, SigningKey.fromPkcs12(file, ""));
    try testing.expectError(error.UnreadableKey, SigningKey.fromPkcs12("not a file", "secret"));
    try testing.expectError(error.UnreadableKey, SigningKey.fromPkcs12(file[0 .. file.len / 2], "secret"));
    var unprotected = try SigningKey.fromPkcs12(try pkcs12(a, pki.leaf, &.{}, ""), "");
    unprotected.deinit();

    // Kinds and sizes of key that are not signed with.
    for ([_]Kind{ .rsa_short, .koblitz, .ed25519 }) |kind| {
        const other = try identity(kind, "other", &signer_extensions, pki.root, now() - day, now() + day);
        defer other.deinit();
        const result = SigningKey.fromPem(try keyPem(a, other.key, ""), try certificatesPem(a, &.{other.certificate}), "");
        try testing.expectError(error.UnsupportedKey, result);
        try testing.expectError(error.UnsupportedKey, SigningKey.fromPkcs12(try pkcs12(a, other, &.{}, "x"), "x"));
    }
    // A certificate for something else.
    const server = try identity(.p256, "server", &server_extensions, pki.root, now() - day, now() + day);
    defer server.deinit();
    try testing.expectError(error.WrongPurpose, SigningKey.fromPem(try keyPem(a, server.key, ""), try certificatesPem(a, &.{server.certificate}), ""));

    // A certificate with a critical extension that is not handled.
    const odd_extensions = signer_extensions ++ [_]Extension{.{ c.NID_netscape_comment, "critical,odd" }};
    const odd = try identity(.p256, "odd", &odd_extensions, pki.root, now() - day, now() + day);
    defer odd.deinit();
    try testing.expectError(error.WrongPurpose, SigningKey.fromPem(try keyPem(a, odd.key, ""), try certificatesPem(a, &.{odd.certificate}), ""));

    // A PKCS #12 file whose only certificate is another's, or that lacks one of
    // the two.
    try testing.expectError(error.NoCertificate, SigningKey.fromPkcs12(try pkcs12Of(a, pki.leaf.key, null, &.{pki.root.certificate}, "x"), "x"));
    try testing.expectError(error.UnreadableKey, SigningKey.fromPkcs12(try pkcs12Of(a, null, pki.leaf.certificate, &.{}, "x"), "x"));

    // Files far larger than keys are.
    const filler = try a.alloc(u8, 1 << 20);
    for (filler, 0..) |*byte, i| byte.* = if (i % 64 == 63) '\n' else '#';
    try testing.expectError(error.UnreadableKey, SigningKey.fromPem(try std.mem.concat(a, u8, &.{ filler, open_key }), certificates, ""));
    try testing.expectError(error.UnreadableKey, SigningKey.fromPem(open_key, try std.mem.concat(a, u8, &.{ filler, certificates }), ""));
    try testing.expectError(error.UnreadableKey, SigningKey.fromPkcs12(try std.mem.concat(a, u8, &.{ file, filler }), "secret"));

    // More certificates than go into a signature.
    var many: std.ArrayList(*c.X509) = .empty;
    try many.append(a, pki.leaf.certificate);
    for (0..openssl.max_chain + 1) |_| try many.append(a, pki.root.certificate);
    try testing.expectError(error.NoCertificate, SigningKey.fromPem(key, try certificatesPem(a, many.items), "secret"));
}

test "a certificate must hold at the time of signing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = now() - day;
    const until = now() + day;
    const self_signed = try identity(.p256, "self", &signer_extensions, null, from, until);
    defer self_signed.deinit();
    var key = try SigningKey.fromPem(try keyPem(a, self_signed.key, ""), try certificatesPem(a, &.{self_signed.certificate}), "");
    defer key.deinit();
    const original = try plain(a);
    for ([_]i64{ from, until }) |time| _ = try signed(a, original, &key, .{ .time = time });
    for ([_]i64{ from - 1, until + 1 }) |time| {
        try testing.expectError(error.CertificateNotValid, signed(a, original, &key, .{ .time = time }));
    }
}

test "a time stamp is got through the stamper, and the backend then trusts it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pki = try Pki.init(.rsa);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    const root: []const []const u8 = &.{try pki.root.der(a)};
    const original = try plain(a);
    for ([_]sign.Format{ .pkcs7_detached, .cades_detached }) |format| {
        const out = try signed(a, original, &key, .{ .time = now(), .format = format, .time_stamper = tsa.stamper() });
        const result = try check(a, out, .{
            .now = now() + 60,
            .anchors = root,
            .time_stamp_anchors = root,
            // Nothing is at hand that says whether the authority was revoked.
            .accept_unchecked_time_stamps = true,
        });
        try testing.expectEqual(@as(usize, 1), result.integrity.integrity.intact.time_stamps.len);
        try testing.expectEqual(trust.TimeSource.signature_time_stamp, result.trusted.time_from);
        try testing.expectEqual(trust.StampStatus.used, result.trusted.stamps[0].status);
        try testing.expect(result.trusted.chain == .trusted);
        try expectAttributes(result.value, &.{c.NID_id_smime_aa_timeStampToken});
    }
    try testing.expectEqual(@as(usize, 2), tsa.calls);

    // **Anything wrong with the answer, and nothing is signed.**
    const Spoiled = struct { @FieldType(Tsa, "spoil"), sign.SignerError };
    for ([_]Spoiled{
        .{ .unavailable, error.TimeStampUnavailable },
        .{ .garbage, error.BadTimeStamp },
        .{ .truncated, error.BadTimeStamp },
        .{ .trailing_byte, error.BadTimeStamp },
        .{ .refuse, error.BadTimeStamp },
        .{ .rejected, error.BadTimeStamp },
        // A true answer to an earlier request.
        .{ .replay, error.BadTimeStamp },
        // A true answer about other bytes.
        .{ .imprint, error.BadTimeStamp },
        .{ .no_certificate, error.BadTimeStamp },
    }) |spoiled| {
        tsa.spoil = spoiled[0];
        const result = signed(a, original, &key, .{ .time = now(), .time_stamper = tsa.stamper() });
        testing.expectError(spoiled[1], result) catch |err| {
            std.debug.print("spoiled by {t}\n", .{spoiled[0]});
            return err;
        };
        try testing.expectEqual(@as(c_ulong, 0), c.ERR_peek_error());
    }

    // An authority whose key is too weak to rely on.
    const weak = try identity(.rsa_short, "weak stamps", &stamper_extensions, pki.root, now() - day, now() + day);
    defer weak.deinit();
    var weak_tsa: Tsa = .{ .who = weak, .above = pki.root.certificate, .keep = a };
    try testing.expectError(error.BadTimeStamp, signed(a, original, &key, .{ .time = now(), .time_stamper = weak_tsa.stamper() }));
}

test "the room asked for holds the value, with a long chain and a time stamp" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pki = try Pki.init(.rsa);
    defer pki.deinit();
    var above: std.ArrayList(*c.X509) = .empty;
    try above.append(a, pki.leaf.certificate);
    var others: [openssl.max_chain + 1]Identity = undefined;
    for (&others, 0..) |*other, i| {
        other.* = try identity(.p256, "extra", &authority_extensions, null, now() - day, now() + day);
        if (i < openssl.max_chain) try above.append(a, other.certificate);
    }
    defer for (others) |other| other.deinit();
    var all: [openssl.max_chain + 1]*c.X509 = undefined;
    for (others, &all) |other, *slot| slot.* = other.certificate;
    var fullest = try SigningKey.fromPkcs12(try pkcs12(a, pki.leaf, all[0..openssl.max_chain], "x"), "x");
    try testing.expectEqual(openssl.max_chain, fullest.chain_len);
    fullest.deinit();
    try testing.expectError(error.NoCertificate, SigningKey.fromPkcs12(try pkcs12(a, pki.leaf, &all, "x"), "x"));
    var key = try SigningKey.fromPem(try keyPem(a, pki.leaf.key, ""), try certificatesPem(a, above.items), "");
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    const out = try signed(a, try plain(a), &key, .{ .time = now(), .time_stamper = tsa.stamper() });
    const result = try check(a, out, .{ .now = now() + 60 });
    try testing.expect(result.integrity.integrity == .intact);
    // The chain alone takes room of its own.
    const bare = try signed(a, try plain(a), &key, .{ .time = now() });
    try testing.expect((try check(a, bare, .{ .now = now() + 60 })).integrity.integrity == .intact);
}

test "a long time stamp has room of its own, and one too long is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    const original = try plain(a);
    // The authority's answer carries this certificate along.
    const long: [8000:0]u8 = @splat('x');
    const longer: [40000:0]u8 = @splat('x');
    for ([_][*:0]const u8{ &long, &longer }, 0..) |comment, i| {
        const bulky_extensions = [_]Extension{.{ c.NID_netscape_comment, comment }};
        const bulky = try identity(.p256, "bulky", &bulky_extensions, null, now() - day, now() + day);
        defer bulky.deinit();
        var tsa: Tsa = .{ .who = pki.stamper, .above = bulky.certificate, .keep = a };
        const result = signed(a, original, &key, .{ .time = now(), .time_stamper = tsa.stamper() });
        if (i == 0) {
            try testing.expect((try result).len > original.len + long.len);
        } else try testing.expectError(error.BadTimeStamp, result);
    }
}

test "the certificates between the signer and its authority go into the signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = now() - day;
    const until = now() + day;
    const root = try identity(.p256, "far root", &authority_extensions, null, from, until);
    defer root.deinit();
    const between = try identity(.p256, "between", &authority_extensions, root, from, until);
    defer between.deinit();
    const leaf = try identity(.p256, "far signer", &signer_extensions, between, from, until);
    defer leaf.deinit();
    var key = try SigningKey.fromPem(try keyPem(a, leaf.key, ""), try certificatesPem(a, &.{ leaf.certificate, between.certificate }), "");
    defer key.deinit();
    const out = try signed(a, try plain(a), &key, .{ .time = now() });
    // Only the authority is given: the certificate between comes with the value.
    const result = try check(a, out, .{ .now = now(), .anchors = &.{try root.der(a)} });
    try testing.expect(result.trusted.chain == .trusted);
}
