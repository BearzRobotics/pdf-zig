// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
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

const Kind = enum { rsa, rsa_short, p256, p384, p521, koblitz, ed25519, ed448 };

fn newKey(kind: Kind) !*c.EVP_PKEY {
    const name = switch (kind) {
        .rsa, .rsa_short => "RSA",
        .ed25519 => "ED25519",
        .ed448 => "ED448",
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
        .ed25519, .ed448 => {},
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
    const md = digestFor(signing_key);
    if (c.X509_sign(certificate, signing_key, md) <= 0) return error.OpenSSL;
    return .{ .key = key, .certificate = certificate };
}

/// The digest to sign with: none for an EdDSA key, which takes none.
fn digestFor(key: *c.EVP_PKEY) ?*const c.EVP_MD {
    const base = c.EVP_PKEY_get_base_id(key);
    return if (base == c.EVP_PKEY_ED25519 or base == c.EVP_PKEY_ED448) null else c.EVP_sha256();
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
    /// Also takes SHA-384 and SHA-512.
    wide: bool = false,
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
        if (self.wide and (c.TS_RESP_CTX_add_md(context, c.EVP_sha384()) != 1 or c.TS_RESP_CTX_add_md(context, c.EVP_sha512()) != 1)) return error.OpenSSL;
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
        .{ .ed25519, .sha512, .ed25519, 256 },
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
                // Ed25519 is signed only in the PAdES form (decision 0018).
                if (case[0] == .ed25519 and format == .pkcs7_detached) {
                    try testing.expectError(error.KeyNotForFormat, signed(a, original, key, .{ .time = now(), .format = format }));
                    continue;
                }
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
        const second: sign.Format = if (case[0] == .ed25519) .cades_detached else .pkcs7_detached;
        const once = try signed(a, original, &from_pem, .{ .time = now(), .format = second, .certify = .forms_signing_and_annotations });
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
    for ([_]Kind{ .rsa_short, .koblitz, .ed448 }) |kind| {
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

// ---- what revocation data a chain needs (decision 0017, step A) ----------------------

const with_urls = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:FALSE" },
    .{ c.NID_key_usage, "critical,digitalSignature" },
    .{ c.NID_ext_key_usage, "emailProtection" },
    .{ c.NID_info_access, "OCSP;URI:http://ocsp.example/signer,OCSP;URI:ldap://ocsp.example/x,OCSP;URI:file:///etc/passwd,OCSP;URI:https://ocsp2.example/s" },
    .{ c.NID_crl_distribution_points, "URI:http://crl.example/signer.crl,URI:ftp://crl.example/x.crl" },
};
const root_with_urls = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:TRUE" },
    .{ c.NID_key_usage, "critical,keyCertSign,cRLSign" },
    .{ c.NID_info_access, "OCSP;URI:http://ocsp.example/root" },
    .{ c.NID_crl_distribution_points, "URI:http://crl.example/root.crl" },
};
const authority_with_urls = [_]Extension{
    .{ c.NID_basic_constraints, "critical,CA:TRUE" },
    .{ c.NID_key_usage, "critical,keyCertSign,cRLSign" },
    .{ c.NID_info_access, "OCSP;URI:http://ocsp.example/ca" },
};

/// What OpenSSL makes of a request for `certificate` under `issuer`.
fn ocspRequestFor(a: Allocator, certificate: *c.X509, issuer: *c.X509) ![]const u8 {
    const id = c.OCSP_cert_to_id(null, certificate, issuer) orelse return error.OpenSSL;
    const request = c.OCSP_REQUEST_new() orelse return error.OpenSSL;
    defer c.OCSP_REQUEST_free(request);
    if (c.OCSP_request_add0_id(request, id) == null) return error.OpenSSL;
    const size = c.i2d_OCSP_REQUEST(request, null);
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    _ = c.i2d_OCSP_REQUEST(request, &end);
    return out;
}

fn requestOf(certificate: []const u8, anchors: []const []const u8, help: []const []const u8, at: i64) trust.Request {
    return .{
        .purpose = .signer,
        .certificate = certificate,
        .format = .x509_rsa_sha1,
        .value = &.{},
        .anchors = anchors,
        .trusted_certificates = &.{},
        .certificates = .{ help, &.{}, &.{} },
        .crls = .{ &.{}, &.{} },
        .ocsps = .{ &.{}, &.{} },
        .time = at,
        .now = at,
    };
}

test "needed lists the places that speak for each certificate below the anchor, and nothing else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const root = try identity(.p256, "root", &root_with_urls, null, t - day, t + day);
    defer root.deinit();
    const middle = try identity(.p256, "middle", &authority_with_urls, root, t - day, t + day);
    defer middle.deinit();
    const person = try identity(.p256, "person", &with_urls, middle, t - day, t + day);
    defer person.deinit();
    const root_der = try root.der(a);
    const answer = try openssl.validation.needed(a, requestOf(try person.der(a), &.{root_der}, &.{try middle.der(a)}, t));
    const found = answer.needed;
    // Signer, authority, anchor.
    try testing.expectEqual(@as(usize, 3), found.chain.len);
    try testing.expectEqualSlices(u8, root_der, found.chain[2]);
    // Only http and https are kept; one ftp, one ldap and one file URL are left out.
    try testing.expectEqual(@as(usize, 3), found.left_out);
    var ocsp: usize = 0;
    var crl: usize = 0;
    for (found.items) |item| {
        try testing.expect(std.mem.startsWith(u8, item.url, "http"));
        switch (item.source) {
            .ocsp => {
                ocsp += 1;
                // A request that OpenSSL reads back, for one certificate.
                var next: [*c]const u8 = item.request.ptr;
                const parsed = c.d2i_OCSP_REQUEST(null, &next, @intCast(item.request.len)) orelse return error.OpenSSL;
                defer c.OCSP_REQUEST_free(parsed);
                try testing.expectEqual(@as(c_int, 1), c.OCSP_request_onereq_count(parsed));
                try testing.expectEqual(item.request.len, @intFromPtr(next) - @intFromPtr(item.request.ptr));
                // For the certificate and the authority above it, not another pair.
                const wanted = [_][2]*c.X509{ .{ person.certificate, middle.certificate }, .{ middle.certificate, root.certificate } };
                try testing.expectEqualSlices(u8, try ocspRequestFor(a, wanted[item.certificate][0], wanted[item.certificate][1]), item.request);
            },
            .crl => {
                crl += 1;
                try testing.expectEqualStrings("", item.request);
                try testing.expectEqual(@as(usize, 0), item.certificate);
            },
        }
        // Nothing is asked about the anchor.
        try testing.expect(item.certificate < 2);
    }
    // The signer: two OCSP and one CRL; the authority: one OCSP.
    try testing.expectEqual(@as(usize, 3), ocsp);
    try testing.expectEqual(@as(usize, 1), crl);
}

test "needed says why there is no chain, and asks nothing of a certificate that is its own anchor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const root = try identity(.p256, "root", &authority_extensions, null, t - day, t + day);
    defer root.deinit();
    const person = try identity(.p256, "person", &with_urls, root, t - day, t + day);
    defer person.deinit();
    const stranger = try identity(.p256, "stranger", &authority_extensions, null, t - day, t + day);
    defer stranger.deinit();
    // The wrong anchor.
    const wrong = try openssl.validation.needed(a, requestOf(try person.der(a), &.{try stranger.der(a)}, &.{}, t));
    try testing.expect(wrong.no_chain.chain == .untrusted);
    // Not a certificate.
    const junk = try openssl.validation.needed(a, requestOf("not DER", &.{try root.der(a)}, &.{}, t));
    try testing.expect(junk.no_chain.chain == .not_checked);
    // Expired by the time asked.
    const late = try openssl.validation.needed(a, requestOf(try person.der(a), &.{try root.der(a)}, &.{}, t + 3 * day));
    try testing.expect(late.no_chain.chain == .untrusted);
    // A chain of two (signer under anchor): asks about the signer only.
    const two = (try openssl.validation.needed(a, requestOf(try person.der(a), &.{try root.der(a)}, &.{}, t))).needed;
    try testing.expectEqual(@as(usize, 2), two.chain.len);
    for (two.items) |item| try testing.expectEqual(@as(usize, 0), item.certificate);
}

test "a signature of a document gives the question for its chain, and only when it is intact and has anchors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const root: []const []const u8 = &.{try pki.root.der(a)};
    var key = try pki.signingKey(a);
    defer key.deinit();
    const bytes = try signed(a, try plain(a), &key, .{ .time = now() });

    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const found = try pdf.signature.list(a, doc, try pdf.pages.PageList.build(doc), .{});
    const report = try verify.check(a, doc, found[0], openssl.verifier());
    const options: trust.Options = .{ .now = now(), .anchors = root };
    const request = (try trust.requestFor(a, doc, found[0], report, options)).?;
    try testing.expectEqualSlices(u8, try pki.leaf.der(a), request.certificate);
    try testing.expectEqual(trust.Purpose.signer, request.purpose);
    const answer = try openssl.validation.needed(a, request);
    try testing.expectEqual(@as(usize, 2), answer.needed.chain.len);
    try testing.expectEqualSlices(u8, root[0], answer.needed.chain[1]);

    // No anchors: no question.
    try testing.expectEqual(@as(?trust.Request, null), try trust.requestFor(a, doc, found[0], report, .{ .now = now() }));
    // A signature that is not intact: no question.
    const altered = try a.dupe(u8, bytes);
    altered[20] ^= 1;
    const doc2 = try a.create(pdf.Document);
    doc2.* = try pdf.Document.open(a, altered, .{});
    const found2 = try pdf.signature.list(a, doc2, try pdf.pages.PageList.build(doc2), .{});
    const report2 = try verify.check(a, doc2, found2[0], openssl.verifier());
    try testing.expect(report2.integrity != .intact);
    try testing.expectEqual(@as(?trust.Request, null), try trust.requestFor(a, doc2, found2[0], report2, options));
    // A report of another signature: no question.
    const twice = try signed(a, bytes, &key, .{ .time = now() });
    const doc3 = try a.create(pdf.Document);
    doc3.* = try pdf.Document.open(a, twice, .{});
    const both = try pdf.signature.list(a, doc3, try pdf.pages.PageList.build(doc3), .{});
    try testing.expect(both.len == 2);
    const other = try verify.check(a, doc3, both[0], openssl.verifier());
    try testing.expectEqual(@as(?trust.Request, null), try trust.requestFor(a, doc3, both[1], other, options));
}

test "needed keeps few, short, plain http and https URLs of a certificate, and counts the rest" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const root = try identity(.p256, "root", &authority_extensions, null, t - day, t + day);
    defer root.deinit();
    // Exactly these are kept, and the rest counted. The bad ones are: too long, no host, nothing
    // after the scheme, a space, a byte over 0x7e, a DEL, another scheme. Capitals in the scheme
    // are fine.
    var access: std.ArrayList(u8) = .empty;
    const long = try a.alloc(u8, 2100);
    @memset(long, 'a');
    try access.print(a, "OCSP;URI:http://{s}.example/,OCSP;URI:http:///nohost,OCSP;URI:http://,OCSP;URI:http://sp ace.example/,OCSP;URI:http://caf\xc3\xa9.example/,OCSP;URI:http://a\x7fb.example/,OCSP;URI:ftp://x.example/,", .{long});
    try access.appendSlice(a, "OCSP;URI:HTTP://UPPER.example/,OCSP;URI:HTTPS://CAPS.example/y");
    const extensions = [_]Extension{
        .{ c.NID_basic_constraints, "critical,CA:FALSE" },
        .{ c.NID_key_usage, "critical,digitalSignature" },
        .{ c.NID_ext_key_usage, "emailProtection" },
        .{ c.NID_info_access, (try a.dupeSentinel(u8, access.items, 0)).ptr },
    };
    const person = try identity(.p256, "person", &extensions, root, t - day, t + day);
    defer person.deinit();
    const answer = try openssl.validation.needed(a, requestOf(try person.der(a), &.{try root.der(a)}, &.{}, t));
    const found = answer.needed;
    try testing.expectEqual(@as(usize, 2), found.items.len);
    try testing.expectEqualStrings("HTTP://UPPER.example/", found.items[0].url);
    try testing.expectEqualStrings("HTTPS://CAPS.example/y", found.items[1].url);
    try testing.expectEqual(@as(usize, 7), found.left_out);

    // Ten good ones: the first eight are kept.
    var many: std.ArrayList(u8) = .empty;
    for (0..10) |i| try many.print(a, "OCSP;URI:http://ocsp{d}.example/x,", .{i});
    const crowded_extensions = [_]Extension{
        .{ c.NID_basic_constraints, "critical,CA:FALSE" },
        .{ c.NID_key_usage, "critical,digitalSignature" },
        .{ c.NID_ext_key_usage, "emailProtection" },
        .{ c.NID_info_access, (try a.dupeSentinel(u8, many.items[0 .. many.items.len - 1], 0)).ptr },
    };
    const crowded = try identity(.p256, "crowded", &crowded_extensions, root, t - day, t + day);
    defer crowded.deinit();
    const eight = (try openssl.validation.needed(a, requestOf(try crowded.der(a), &.{try root.der(a)}, &.{}, t))).needed;
    try testing.expectEqual(@as(usize, 8), eight.items.len);
    for (eight.items, 0..) |item, i| try testing.expectEqualStrings(try std.fmt.allocPrint(a, "http://ocsp{d}.example/x", .{i}), item.url);
    try testing.expectEqual(@as(usize, 2), eight.left_out);

    // Five responders and ten distribution points, and a name that is not a URL: the limit is of
    // each kind, and a name of another kind is passed over, not counted.
    var responders: std.ArrayList(u8) = .empty;
    for (0..5) |i| try responders.print(a, "OCSP;URI:http://ocsp{d}.example/x,", .{i});
    var points: std.ArrayList(u8) = .empty;
    for (0..10) |i| try points.print(a, "URI:http://crl{d}.example/x.crl,", .{i});
    try points.appendSlice(a, "DNS:crl.example");
    const mixed = [_]Extension{
        .{ c.NID_basic_constraints, "critical,CA:FALSE" },
        .{ c.NID_key_usage, "critical,digitalSignature" },
        .{ c.NID_ext_key_usage, "emailProtection" },
        .{ c.NID_info_access, (try a.dupeSentinel(u8, responders.items[0 .. responders.items.len - 1], 0)).ptr },
        .{ c.NID_crl_distribution_points, (try a.dupeSentinel(u8, points.items, 0)).ptr },
    };
    const other = try identity(.p256, "other", &mixed, root, t - day, t + day);
    defer other.deinit();
    const second = (try openssl.validation.needed(a, requestOf(try other.der(a), &.{try root.der(a)}, &.{}, t))).needed;
    try testing.expectEqual(@as(usize, 5 + 8), second.items.len);
    try testing.expectEqual(@as(usize, 2), second.left_out);
}

// ---- adding validation data (decision 0017, step B) ---------------------------------------------------

fn timeOf(at: i64, days: c_int) !*c.ASN1_TIME {
    return c.ASN1_TIME_adj(null, @intCast(at), days, 0) orelse error.OpenSSL;
}

/// A CRL of `issuer`, listing nothing, current at `at`.
fn crlBy(a: Allocator, issuer: Identity, at: i64) ![]const u8 {
    return crlAs(a, issuer.certificate, issuer.key, at);
}

/// A CRL that says it is `named`'s, signed with `key`.
fn crlAs(a: Allocator, named: *c.X509, key: *c.EVP_PKEY, at: i64) ![]const u8 {
    const crl = c.X509_CRL_new() orelse return error.OpenSSL;
    defer c.X509_CRL_free(crl);
    const last = try timeOf(at, 0);
    defer c.ASN1_TIME_free(last);
    const next = try timeOf(at, 7);
    defer c.ASN1_TIME_free(next);
    if (c.X509_CRL_set_version(crl, 1) != 1 or c.X509_CRL_set_issuer_name(crl, c.X509_get_subject_name(named)) != 1 or
        c.X509_CRL_set1_lastUpdate(crl, last) != 1 or c.X509_CRL_set1_nextUpdate(crl, next) != 1 or
        c.X509_CRL_sign(crl, key, digestFor(key)) <= 0) return error.OpenSSL;
    const size = c.i2d_X509_CRL(crl, null);
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    _ = c.i2d_X509_CRL(crl, &end);
    return out;
}

/// A whole OCSP response, signed by `by`, saying `subject` (of `issuer`) is good at `at`.
fn ocspBy(a: Allocator, by: Identity, subject: *c.X509, issuer: *c.X509, at: i64) ![]const u8 {
    const id = c.OCSP_cert_to_id(null, subject, issuer) orelse return error.OpenSSL;
    defer c.OCSP_CERTID_free(id);
    const basic = c.OCSP_BASICRESP_new() orelse return error.OpenSSL;
    defer c.OCSP_BASICRESP_free(basic);
    const this = try timeOf(at, 0);
    defer c.ASN1_TIME_free(this);
    const next = try timeOf(at, 7);
    defer c.ASN1_TIME_free(next);
    if (c.OCSP_basic_add1_status(basic, id, c.V_OCSP_CERTSTATUS_GOOD, 0, null, this, next) == null or
        c.OCSP_basic_sign(basic, by.certificate, by.key, digestFor(by.key), null, 0) != 1) return error.OpenSSL;
    const response = c.OCSP_response_create(c.OCSP_RESPONSE_STATUS_SUCCESSFUL, basic) orelse return error.OpenSSL;
    defer c.OCSP_RESPONSE_free(response);
    return responseDer(a, response);
}

fn responseDer(a: Allocator, response: *c.OCSP_RESPONSE) ![]const u8 {
    const size = c.i2d_OCSP_RESPONSE(response, null);
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    _ = c.i2d_OCSP_RESPONSE(response, &end);
    return out;
}

/// The signature of `bytes` and the judge's question for it.
fn questionFor(a: Allocator, bytes: []const u8, anchors: []const []const u8, at: i64) !struct { doc: *pdf.Document, request: trust.Request } {
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const found = try pdf.signature.list(a, doc, try pdf.pages.PageList.build(doc), .{});
    const report = try verify.check(a, doc, found[0], openssl.verifier());
    const request = (try trust.requestFor(a, doc, found[0], report, .{ .now = at, .anchors = anchors })).?;
    return .{ .doc = doc, .request = request };
}

test "add stores what speaks for the chain, refuses and lists the rest, and the judge then finds the data in the file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const stranger = try identity(.rsa, "stranger", &authority_extensions, null, t - day, t + day);
    defer stranger.deinit();
    const root: []const []const u8 = &.{try pki.root.der(a)};
    var key = try pki.signingKey(a);
    defer key.deinit();
    const bytes = try signed(a, try plain(a), &key, .{ .time = t });
    const asked = try questionFor(a, bytes, root, t);

    // Before: nothing in the file says anything about revocation.
    const before = (try check(a, bytes, .{ .now = t, .anchors = root })).trusted;
    try testing.expect(before.revocation == .not_checked);

    const good_crl = try crlBy(a, pki.root, t);
    const good_ocsp = try ocspBy(a, pki.root, pki.leaf.certificate, pki.root.certificate, t);
    const response_of_stamper = try ocspBy(a, pki.root, pki.stamper.certificate, pki.root.certificate, t);
    const trailing = try std.mem.concat(a, u8, &.{ good_crl, "x" });
    const tried_later = c.OCSP_response_create(c.OCSP_RESPONSE_STATUS_TRYLATER, null) orelse return error.OpenSSL;
    defer c.OCSP_RESPONSE_free(tried_later);
    const given: openssl.validation.Given = .{
        .certificates = &.{ try pki.leaf.der(a), try pki.root.der(a), "not a certificate" },
        .crls = &.{ good_crl, try crlBy(a, stranger, t), try crlBy(a, pki.leaf, t), try crlAs(a, pki.root.certificate, stranger.key, t), try crlAs(a, stranger.certificate, pki.root.key, t), "not a list", trailing },
        .ocsps = &.{
            good_ocsp,
            try ocspBy(a, stranger, pki.leaf.certificate, pki.root.certificate, t),
            response_of_stamper,
            try responseDer(a, tried_later),
            "not a response",
            try std.mem.concat(a, u8, &.{ good_ocsp, "x" }),
        },
    };
    var out: std.Io.Writer.Allocating = .init(a);
    const result = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, given, .{}, &out.writer);
    const refused = result.written;
    const expected = [_]openssl.validation.Refused{
        .{ .kind = .certificate, .index = 2, .why = .unreadable },
        .{ .kind = .crl, .index = 1, .why = .not_for_chain },
        .{ .kind = .crl, .index = 2, .why = .not_for_chain },
        .{ .kind = .crl, .index = 3, .why = .not_for_chain },
        .{ .kind = .crl, .index = 4, .why = .not_for_chain },
        .{ .kind = .crl, .index = 5, .why = .unreadable },
        .{ .kind = .crl, .index = 6, .why = .unreadable },
        .{ .kind = .ocsp, .index = 1, .why = .not_for_chain },
        .{ .kind = .ocsp, .index = 2, .why = .not_for_chain },
        .{ .kind = .ocsp, .index = 3, .why = .unreadable },
        .{ .kind = .ocsp, .index = 4, .why = .unreadable },
        .{ .kind = .ocsp, .index = 5, .why = .unreadable },
    };
    try testing.expectEqualSlices(openssl.validation.Refused, &expected, refused);

    const after = out.written();
    try testing.expect(std.mem.startsWith(u8, after, bytes));
    var doc = try pdf.Document.open(a, after, .{});
    const store = try pdf.dss.read(a, &doc);
    try testing.expectEqual(@as(usize, 2), store.certificates.len);
    try testing.expectEqualSlices(u8, good_crl, store.crls[0]);
    try testing.expectEqual(@as(usize, 1), store.crls.len);
    try testing.expectEqual(@as(usize, 1), store.ocsps.len);
    try testing.expectEqualSlices(u8, good_ocsp, store.ocsps[0]);

    // The judge, given only the file, now finds the data: the signature was not touched.
    const found = try pdf.signature.list(a, &doc, try pdf.pages.PageList.build(&doc), .{});
    const integrity = try verify.check(a, &doc, found[0], openssl.verifier());
    try testing.expect(integrity.integrity == .intact);
    const trusted = try trust.check(a, &doc, found, found[0], integrity, openssl.verifier(), openssl.judge(), .{ .now = t, .anchors = root });
    try testing.expect(trusted.revocation == .not_revoked);
}

test "add has nothing to say without a chain, and writes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const stranger = try identity(.rsa, "stranger", &authority_extensions, null, t - day, t + day);
    defer stranger.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    const bytes = try signed(a, try plain(a), &key, .{ .time = t });
    // The anchor is someone else's, so no chain is built.
    const asked = try questionFor(a, bytes, &.{try stranger.der(a)}, t);
    var out: std.Io.Writer.Allocating = .init(a);
    const result = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, .{ .crls = &.{try crlBy(a, pki.root, t)} }, .{}, &out.writer);
    try testing.expect(result.no_chain.chain == .untrusted);
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "add writes a VRI entry for the signature on request, keyed by the SHA-1 of its value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const root: []const []const u8 = &.{try pki.root.der(a)};
    var key = try pki.signingKey(a);
    defer key.deinit();
    const bytes = try signed(a, try plain(a), &key, .{ .time = t });
    const asked = try questionFor(a, bytes, root, t);
    var out: std.Io.Writer.Allocating = .init(a);
    const crl = try crlBy(a, pki.root, t);
    _ = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, .{ .crls = &.{crl} }, .{ .vri = true }, &out.writer);

    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(asked.request.value, &digest, .{});
    const name = std.fmt.bytesToHex(digest, .upper);
    var doc = try pdf.Document.open(a, out.written(), .{});
    const dss = doc.getDict(doc.catalog().?, "DSS").?;
    const entry = doc.getDict(doc.getDict(dss, "VRI").?, &name).?;
    try testing.expectEqual(@as(usize, 1), doc.getArray(entry, "CRL").?.len);
    try testing.expectEqual(doc.getArray(dss, "CRLs").?[0].ref.num, doc.getArray(entry, "CRL").?[0].ref.num);
    // Without the option, none.
    var plain_out: std.Io.Writer.Allocating = .init(a);
    _ = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, .{ .crls = &.{crl} }, .{}, &plain_out.writer);
    var plain_doc = try pdf.Document.open(a, plain_out.written(), .{});
    try testing.expect(plain_doc.getDict(plain_doc.getDict(plain_doc.catalog().?, "DSS").?, "VRI") == null);
}

// ---- document time stamps (decision 0017, step C) ------------------------------------------------------

/// `documentTimeStamp`, written to memory: nothing is written when it fails.
fn stamped(a: Allocator, bytes: []const u8, options: sign.StampOptions, with: sign.Signer) ![]const u8 {
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    sign.documentTimeStamp(a, &doc, options, with, &out.writer) catch |err| {
        try testing.expectEqual(@as(usize, 0), out.written().len);
        return err;
    };
    return out.written();
}

test "a document time stamp covers the file with its signatures and store, and the judge trusts it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a, .wide = true };
    const root: []const []const u8 = &.{try pki.root.der(a)};
    const first = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached });

    // The store goes in between: the stamp covers it.
    const asked = try questionFor(a, first, root, t);
    var with_store: std.Io.Writer.Allocating = .init(a);
    _ = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, .{ .crls = &.{try crlBy(a, pki.root, t)} }, .{}, &with_store.writer);

    for ([_]openssl.DocumentStamper.Hash{ .sha256, .sha384, .sha512 }) |hash| {
        var stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper(), .hash = hash };
        const out = try stamped(a, with_store.written(), .{ .time = t }, stamper.signer());
        try testing.expect(std.mem.startsWith(u8, out, with_store.written()));

        var doc = try pdf.Document.open(a, out, .{});
        const found = try pdf.signature.list(a, &doc, try pdf.pages.PageList.build(&doc), .{});
        try testing.expectEqual(@as(usize, 2), found.len);
        var stamp: ?pdf.signature.Signature = null;
        for (found) |s| if (s.kind == .timestamp) {
            stamp = s;
        };
        const s = stamp.?;
        try testing.expectEqualStrings("ETSI.RFC3161", s.sub_filter.?);
        try testing.expectEqual(out.len, s.coverage.sound.end);
        // It claims no time, name or reference of its own.
        const d = doc.resolve(doc.getObject(s.field_num).asDict().?.get("V").?).asDict().?;
        try testing.expectEqualStrings("DocTimeStamp", d.get("Type").?.name);
        try testing.expect(d.get("M") == null and d.get("Name") == null and d.get("Reference") == null);

        const result = try check(a, out, .{ .now = t + 60, .anchors = root, .time_stamp_anchors = root, .accept_unchecked_time_stamps = true });
        try testing.expect(result.integrity.integrity == .intact);
        try testing.expect(result.trusted.chain == .trusted);
        // The signature before it is as it was.
        const before = try verify.check(a, &doc, found[0], openssl.verifier());
        try testing.expect(before.integrity == .intact);
    }
}

test "a document time stamp is refused whole when anything is wrong with it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    const original = try plain(a);
    var stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper() };
    for ([_]struct { @FieldType(Tsa, "spoil"), sign.SignerError }{
        .{ .unavailable, error.TimeStampUnavailable },
        .{ .garbage, error.BadTimeStamp },
        .{ .truncated, error.BadTimeStamp },
        .{ .trailing_byte, error.BadTimeStamp },
        .{ .refuse, error.BadTimeStamp },
        .{ .rejected, error.BadTimeStamp },
        .{ .replay, error.BadTimeStamp },
        .{ .imprint, error.BadTimeStamp },
        .{ .no_certificate, error.BadTimeStamp },
    }) |spoiled| {
        tsa.spoil = spoiled[0];
        testing.expectError(spoiled[1], stamped(a, original, .{ .time = t }, stamper.signer())) catch |err| {
            std.debug.print("spoiled by {t}\n", .{spoiled[0]});
            return err;
        };
        try testing.expectEqual(@as(c_ulong, 0), c.ERR_peek_error());
    }
    tsa.spoil = .nothing;
    // An authority whose key is too weak to rely on.
    const weak = try identity(.rsa_short, "weak stamps", &stamper_extensions, pki.root, t - day, t + day);
    defer weak.deinit();
    var weak_tsa: Tsa = .{ .who = weak, .above = pki.root.certificate, .keep = a };
    var weak_stamper: openssl.DocumentStamper = .{ .stamper = weak_tsa.stamper() };
    try testing.expectError(error.BadTimeStamp, stamped(a, original, .{ .time = t }, weak_stamper.signer()));
    // A token that does not fit the room.
    try testing.expectError(error.ValueTooLarge, stamped(a, original, .{ .time = t, .reserve = 100 }, stamper.signer()));
    // A time no file can name.
    try testing.expectError(error.BadTime, stamped(a, original, .{ .time = -1 }, stamper.signer()));
    // The two kinds of signer are not taken for each other.
    try testing.expectError(error.SigningFailed, stamped(a, original, .{ .time = t }, key.signer()));
    var doc = try pdf.Document.open(a, original, .{});
    var out: std.Io.Writer.Allocating = .init(a);
    try testing.expectError(error.WrongFormat, sign.sign(a, &doc, .{ .time = t, .format = .rfc3161 }, stamper.signer(), &out.writer));
    try testing.expectError(error.SigningFailed, sign.sign(a, &doc, .{ .time = t }, stamper.signer(), &out.writer));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a certified file is given a time stamp, which a signature would not be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    var stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper() };
    const certified = try signed(a, try plain(a), &key, .{ .time = t, .certify = .nothing });
    try testing.expectError(error.CertificationForbids, signed(a, certified, &key, .{ .time = t }));
    const out = try stamped(a, certified, .{ .time = t }, stamper.signer());
    const root: []const []const u8 = &.{try pki.root.der(a)};
    const result = try check(a, out, .{ .now = t + 60, .anchors = root, .time_stamp_anchors = root, .accept_unchecked_time_stamps = true });
    try testing.expect(result.integrity.integrity == .intact);
    // Two stamps, one after the other, each over the last.
    const again = try stamped(a, out, .{ .time = t }, stamper.signer());
    var doc = try pdf.Document.open(a, again, .{});
    const found = try pdf.signature.list(a, &doc, try pdf.pages.PageList.build(&doc), .{});
    try testing.expectEqual(@as(usize, 3), found.len);
}

// ---- the level a file claims (decision 0017, step D) -------------------------------------------------------

fn levelOf(a: Allocator, bytes: []const u8, index: usize) !?openssl.validation.Level {
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const found = try pdf.signature.list(a, doc, try pdf.pages.PageList.build(doc), .{});
    return openssl.validation.level(testing.allocator, a, doc, found, index);
}

/// `bytes` with `given` added to the store for its first signature.
fn withData(a: Allocator, bytes: []const u8, anchors: []const []const u8, given: openssl.validation.Given, t: i64) ![]const u8 {
    const asked = try questionFor(a, bytes, anchors, t);
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try openssl.validation.add(testing.allocator, a, asked.doc, asked.request, given, .{}, &out.writer);
    return out.written();
}

test "level says what the file appears to have, one step at a time, and never more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const Level = openssl.validation.Level;
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    const stranger = try identity(.rsa, "stranger", &authority_extensions, null, t - day, t + day);
    defer stranger.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    var stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper() };
    const root: []const []const u8 = &.{try pki.root.der(a)};
    const crl = try crlBy(a, pki.root, t);

    // B-B, then B-T.
    const plain_signature = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached });
    try testing.expectEqual(@as(?Level, .b_b), try levelOf(a, plain_signature, 0));
    const b_t = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, b_t, 0));
    // Not CAdES: no claim.
    const old = try signed(a, try plain(a), &key, .{ .time = t, .time_stamper = tsa.stamper() });
    try testing.expectEqual(@as(?Level, null), try levelOf(a, old, 0));
    try testing.expectEqual(@as(?Level, null), try levelOf(a, b_t, 5));

    // Data that does not speak for the chain, or too little, is not enough.
    const wrong = try withData(a, b_t, root, .{ .crls = &.{try crlBy(a, stranger, t)}, .certificates = &.{try pki.root.der(a)} }, t);
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, wrong, 0));
    const nothing = try withData(a, b_t, root, .{ .certificates = &.{try pki.root.der(a)} }, t);
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, nothing, 0));

    // B-LT: with a CRL, or with an OCSP response.
    const b_lt = try withData(a, b_t, root, .{ .crls = &.{crl} }, t);
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, b_lt, 0));
    const by_ocsp = try withData(a, b_t, root, .{ .ocsps = &.{try ocspBy(a, pki.root, pki.leaf.certificate, pki.root.certificate, t)} }, t);
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, by_ocsp, 0));

    // B-LTA: a stamp after the store; and a stamp before it is not enough.
    const b_lta = try stamped(a, b_lt, .{ .time = t }, stamper.signer());
    try testing.expectEqual(@as(?Level, .b_lta), try levelOf(a, b_lta, 0));
    try testing.expectEqual(@as(?Level, null), try levelOf(a, b_lta, 1));
    const early = try stamped(a, b_t, .{ .time = t }, stamper.signer());
    const late_store = try withData(a, early, root, .{ .crls = &.{crl} }, t);
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, late_store, 0));
    // A stamp of a file with no store.
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, early, 0));

    // A chain that is not whole: the root is in neither the value nor the store.
    var short = try SigningKey.fromPem(try keyPem(a, pki.leaf.key, "secret"), try certificatesPem(a, &.{pki.leaf.certificate}), "secret");
    defer short.deinit();
    const without_root = try signed(a, try plain(a), &short, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    const held = try withData(a, without_root, root, .{ .crls = &.{crl} }, t);
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, held, 0));
    const whole = try withData(a, held, root, .{ .certificates = &.{try pki.root.der(a)} }, t);
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, whole, 0));
}

fn coreStore(a: Allocator, bytes: []const u8, addition: pdf.dss.Addition) ![]const u8 {
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try pdf.dss.add(a, &doc, addition, &out.writer);
    return out.written();
}

test "level does not count a stamp made before the signature, nor a chain held together by names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const Level = openssl.validation.Level;
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    var stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper() };

    // The store and a stamp over it come first; the signature after.
    const store = try coreStore(a, try plain(a), .{ .certificates = &.{try pki.root.der(a)}, .crls = &.{try crlBy(a, pki.root, t)} });
    const first = try stamped(a, store, .{ .time = t }, stamper.signer());
    const after = try signed(a, first, &key, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, after, 1));
    try testing.expectEqual(@as(?Level, null), try levelOf(a, after, 0));

    // A certificate with the name of the root and another key: the chain is not whole, and a
    // list by that key does not make it so.
    const fake = try identity(.rsa, "root", &authority_extensions, null, t - day, t + day);
    defer fake.deinit();
    var short = try SigningKey.fromPem(try keyPem(a, pki.leaf.key, "secret"), try certificatesPem(a, &.{pki.leaf.certificate}), "secret");
    defer short.deinit();
    const b_t = try signed(a, try plain(a), &short, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    const named = try coreStore(a, b_t, .{ .certificates = &.{try fake.der(a)}, .crls = &.{try crlBy(a, fake, t)} });
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, named, 0));
}

test "level wants data for every certificate below the end of the chain" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const Level = openssl.validation.Level;
    const root = try identity(.rsa, "root", &authority_extensions, null, t - day, t + day);
    defer root.deinit();
    const middle = try identity(.p256, "authority", &authority_extensions, root, t - day, t + day);
    defer middle.deinit();
    const person = try identity(.p256, "signer", &signer_extensions, middle, t - day, t + day);
    defer person.deinit();
    var key = try SigningKey.fromPem(
        try keyPem(a, person.key, "secret"),
        try certificatesPem(a, &.{ person.certificate, middle.certificate, root.certificate }),
        "secret",
    );
    defer key.deinit();
    var tsa: Tsa = .{ .who = (try Pki.init(.p256)).stamper, .above = root.certificate, .keep = a };
    const anchors: []const []const u8 = &.{try root.der(a)};
    const b_t = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, b_t, 0));
    // Only the signer's certificate is spoken for.
    const one = try withData(a, b_t, anchors, .{ .crls = &.{try crlBy(a, middle, t)} }, t);
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, one, 0));
    // Only the authority's.
    const other = try withData(a, b_t, anchors, .{ .crls = &.{try crlBy(a, root, t)} }, t);
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, other, 0));
    const both = try withData(a, b_t, anchors, .{ .crls = &.{ try crlBy(a, middle, t), try crlBy(a, root, t) } }, t);
    try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, both, 0));
}

test "level makes no claim for a signature that does not cover a file, and none for a chain that never ends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const Level = openssl.validation.Level;
    const pki = try Pki.init(.p256);
    defer pki.deinit();
    var key = try pki.signingKey(a);
    defer key.deinit();
    var tsa: Tsa = .{ .who = pki.stamper, .above = pki.root.certificate, .keep = a };
    const b_t = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    // The byte range no longer starts at the start.
    const broken = try a.dupe(u8, b_t);
    const at = std.mem.indexOf(u8, broken, "/ByteRange [0 ").?;
    broken[at + "/ByteRange [".len] = '1';
    try testing.expectEqual(@as(?Level, null), try levelOf(a, broken, 0));

    // Twenty authorities, one under the other: longer than a chain is followed.
    const top = try identity(.p256, "link", &authority_extensions, null, t - day, t + day);
    defer top.deinit();
    var above = top;
    var certificates: std.ArrayList([]const u8) = .empty;
    try certificates.append(a, try above.der(a));
    var held: std.ArrayList(Identity) = .empty;
    defer for (held.items) |link| link.deinit();
    for (0..20) |_| {
        const link = try identity(.p256, "link", &authority_extensions, above, t - day, t + day);
        try held.append(a, link);
        try certificates.append(a, try link.der(a));
        above = link;
    }
    const person = try identity(.p256, "signer", &signer_extensions, above, t - day, t + day);
    defer person.deinit();
    var deep = try SigningKey.fromPem(try keyPem(a, person.key, "secret"), try certificatesPem(a, &.{person.certificate}), "secret");
    defer deep.deinit();
    const signed_deep = try signed(a, try plain(a), &deep, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
    const stored = try coreStore(a, signed_deep, .{ .certificates = certificates.items, .crls = &.{try crlBy(a, above, t)} });
    try testing.expectEqual(@as(?Level, .b_t), try levelOf(a, stored, 0));
}

// ---- Ed25519 (decision 0018, step A) ---------------------------------------------------------------------

/// RFC 8419 3.1 for a value with signed attributes: SHA-512 as the signer's digest and for the
/// message digest, `id-Ed25519` as the signature algorithm, and no parameters on either.
fn expectEd25519Value(value: []const u8) !void {
    var next: [*c]const u8 = value.ptr;
    const cms = c.d2i_CMS_ContentInfo(null, &next, @intCast(value.len)) orelse return error.OpenSSL;
    defer c.CMS_ContentInfo_free(cms);
    const signers: *const c.OPENSSL_STACK = @ptrCast(c.CMS_get0_SignerInfos(cms).?);
    const info: *c.CMS_SignerInfo = @ptrCast(@alignCast(c.OPENSSL_sk_value(signers, 0).?));
    var digest_algorithm: ?*c.X509_ALGOR = null;
    var signature_algorithm: ?*c.X509_ALGOR = null;
    c.CMS_SignerInfo_get0_algs(info, null, null, @ptrCast(&digest_algorithm), @ptrCast(&signature_algorithm));
    for ([_]struct { ?*c.X509_ALGOR, c_int }{ .{ digest_algorithm, c.NID_sha512 }, .{ signature_algorithm, c.NID_ED25519 } }) |pair| {
        var object: ?*const c.ASN1_OBJECT = null;
        var kind: c_int = 0;
        c.X509_ALGOR_get0(@ptrCast(&object), &kind, null, pair[0].?);
        try testing.expectEqual(pair[1], c.OBJ_obj2nid(object));
        try testing.expectEqual(c.V_ASN1_UNDEF, kind);
    }
    const at = c.CMS_signed_get_attr_by_NID(info, c.NID_pkcs9_messageDigest, -1);
    const attribute = c.CMS_signed_get_attr(info, at) orelse return error.OpenSSL;
    const held = c.X509_ATTRIBUTE_get0_type(attribute, 0) orelse return error.OpenSSL;
    try testing.expectEqual(c.V_ASN1_OCTET_STRING, c.ASN1_TYPE_get(held));
    try testing.expectEqual(@as(c_int, 64), c.ASN1_STRING_length(@ptrCast(held.*.value.asn1_string)));
}

test "an Ed25519 signature follows RFC 8419 and does what the others do, under either kind of root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const Level = openssl.validation.Level;
    for ([_]Kind{ .rsa, .ed25519 }) |root_kind| {
        const root = try identity(root_kind, "root", &authority_extensions, null, t - day, t + day);
        defer root.deinit();
        const leaf = try identity(.ed25519, "signer", &signer_extensions, root, t - day, t + day);
        defer leaf.deinit();
        const stamper = try identity(.rsa, "time stamps", &stamper_extensions, root, t - day, t + day);
        defer stamper.deinit();
        var key = try SigningKey.fromPem(try keyPem(a, leaf.key, "secret"), try certificatesPem(a, &.{ leaf.certificate, root.certificate }), "secret");
        defer key.deinit();
        var tsa: Tsa = .{ .who = stamper, .above = root.certificate, .keep = a };
        var document_stamper: openssl.DocumentStamper = .{ .stamper = tsa.stamper() };
        const anchors: []const []const u8 = &.{try root.der(a)};

        const b_t = try signed(a, try plain(a), &key, .{ .time = t, .format = .cades_detached, .time_stamper = tsa.stamper() });
        const result = try check(a, b_t, .{ .now = t + 60, .anchors = anchors, .time_stamp_anchors = anchors, .accept_unchecked_time_stamps = true });
        const evidence = result.integrity.integrity.intact;
        try testing.expectEqual(verify.Digest.sha512, evidence.digest);
        try testing.expectEqual(@as(@FieldType(verify.Key, "kind"), .ed25519), evidence.key.kind);
        try testing.expect(!result.integrity.weak.any());
        try testing.expect(result.trusted.chain == .trusted);
        try expectEd25519Value(result.value);

        // Bytes that were signed, changed.
        const altered = try a.dupe(u8, b_t);
        // The header's version digit.
        altered[7] ^= 1;
        const bad = try check(a, altered, .{ .now = t, .anchors = anchors });
        try testing.expect(bad.integrity.integrity == .altered);

        // The rest of the chain of steps: data for the chain, then a stamp over it.
        const crl = try crlBy(a, root, t);
        const with_data = try withData(a, b_t, anchors, .{ .crls = &.{crl} }, t);
        try testing.expectEqual(@as(?Level, .b_lt), try levelOf(a, with_data, 0));
        const lta = try stamped(a, with_data, .{ .time = t }, document_stamper.signer());
        try testing.expectEqual(@as(?Level, .b_lta), try levelOf(a, lta, 0));
    }
}

// ---- the limit a signature puts on its chain (decision 0018, step B) --------------------------------------

fn derOf(a: Allocator, tag: u8, contents: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, tag);
    if (contents.len < 0x80) {
        try out.append(a, @intCast(contents.len));
    } else if (contents.len < 0x10000) {
        try out.appendSlice(a, &.{ 0x82, @intCast(contents.len >> 8), @intCast(contents.len & 0xff) });
    } else return error.TestUnexpectedResult;
    try out.appendSlice(a, contents);
    return out.items;
}

const sha384_oid = [_]u8{ 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x02 };

/// An `ESSCertIDv2` for `certificate`: SHA-256, which is left out as the default, or the
/// algorithm `oid` names, with the hash of `hashed` bytes.
fn certIdV2(a: Allocator, certificate: *c.X509, algorithm: ?[]const u8) ![]const u8 {
    const size = c.i2d_X509(certificate, null);
    const der = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = der.ptr;
    _ = c.i2d_X509(certificate, &end);
    var hash: [64]u8 = undefined;
    var length: usize = 32;
    if (algorithm) |oid| {
        if (std.mem.eql(u8, oid, &sha384_oid)) {
            std.crypto.hash.sha2.Sha384.hash(der, hash[0..48], .{});
            length = 48;
        } else {
            // An algorithm pdf-zig does not compute: the hash is whatever.
            @memset(hash[0..32], 7);
        }
    } else std.crypto.hash.sha2.Sha256.hash(der, hash[0..32], .{});
    const octets = try derOf(a, 0x04, hash[0..length]);
    if (algorithm) |oid| {
        const identifier = try derOf(a, 0x30, try derOf(a, 0x06, oid));
        return derOf(a, 0x30, try std.mem.concat(a, u8, &.{ identifier, octets }));
    }
    return derOf(a, 0x30, octets);
}

/// An `ESSCertID` (version 1, SHA-1) for `certificate`.
fn certIdV1(a: Allocator, certificate: *c.X509) ![]const u8 {
    const size = c.i2d_X509(certificate, null);
    const der = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = der.ptr;
    _ = c.i2d_X509(certificate, &end);
    var hash: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(der, &hash, .{});
    return derOf(a, 0x30, try derOf(a, 0x04, &hash));
}

/// A signer that names certificates after its own in the signing-certificate attribute.
const Naming = struct {
    key: *SigningKey,
    /// The entries after the signer's, each a whole `ESSCertID` or `ESSCertIDv2`.
    entries: []const []const u8,
    version2: bool = true,
    a: Allocator,

    fn signer(self: *Naming) sign.Signer {
        return .{ .ptr = self, .vtable = &.{ .max_size = size, .sign = run } };
    }

    fn size(_: *anyopaque, _: bool) usize {
        return 32 << 10;
    }

    fn run(ptr: *anyopaque, a: Allocator, request: sign.Request) sign.SignerError![]const u8 {
        const self: *Naming = @ptrCast(@alignCast(ptr));
        const key = self.key;
        const cms = c.CMS_sign(null, null, null, null, c.CMS_PARTIAL | c.CMS_DETACHED | c.CMS_BINARY) orelse return error.SigningFailed;
        defer c.CMS_ContentInfo_free(cms);
        const flags: c_uint = c.CMS_CADES | c.CMS_NOSMIMECAP | c.CMS_NO_SIGNING_TIME | c.CMS_PARTIAL | c.CMS_BINARY;
        const info = c.CMS_add1_signer(cms, key.certificate, key.key, c.EVP_sha256(), flags) orelse return error.SigningFailed;
        for (key.chain[0..key.chain_len]) |certificate| if (c.CMS_add1_cert(cms, certificate) != 1) return error.SigningFailed;

        // The attribute made by OpenSSL names the signer alone: replace it.
        const nid: c_int = if (self.version2) c.NID_id_smime_aa_signingCertificateV2 else c.NID_id_smime_aa_signingCertificate;
        const made = c.CMS_signed_get_attr_by_NID(info, c.NID_id_smime_aa_signingCertificateV2, -1);
        if (made < 0) return error.SigningFailed;
        if (c.CMS_signed_delete_attr(info, made)) |gone| c.X509_ATTRIBUTE_free(gone);
        const own = (if (self.version2) certIdV2(self.a, key.certificate, null) else certIdV1(self.a, key.certificate)) catch return error.OutOfMemory;
        var all: std.ArrayList(u8) = .empty;
        all.appendSlice(self.a, own) catch return error.OutOfMemory;
        for (self.entries) |entry| all.appendSlice(self.a, entry) catch return error.OutOfMemory;
        const list = derOf(self.a, 0x30, all.items) catch return error.OutOfMemory;
        const attribute = derOf(self.a, 0x30, list) catch return error.OutOfMemory;
        if (c.CMS_signed_add1_attr_by_NID(info, nid, c.V_ASN1_SEQUENCE, attribute.ptr, @intCast(attribute.len)) != 1) return error.SigningFailed;

        var pieces: openssl.Pieces = .{ .left = request.signed };
        const method = openssl.Pieces.method() orelse return error.SigningFailed;
        defer c.BIO_meth_free(method);
        const content = c.BIO_new(method) orelse return error.SigningFailed;
        defer _ = c.BIO_free(content);
        c.BIO_set_data(content, &pieces);
        c.BIO_set_init(content, 1);
        if (c.CMS_final(cms, content, null, c.CMS_DETACHED | c.CMS_BINARY) != 1) return error.SigningFailed;
        const length = c.i2d_CMS_ContentInfo(cms, null);
        if (length <= 0) return error.SigningFailed;
        const out = try a.alloc(u8, @intCast(length));
        var end: [*c]u8 = out.ptr;
        if (c.i2d_CMS_ContentInfo(cms, &end) != length) return error.SigningFailed;
        return out;
    }
};

test "a signature that names certificates after its own limits the chain that may be built" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const root = try identity(.rsa, "root", &authority_extensions, null, t - day, t + day);
    defer root.deinit();
    const middle = try identity(.p256, "authority", &authority_extensions, root, t - day, t + day);
    defer middle.deinit();
    const person = try identity(.p256, "signer", &signer_extensions, middle, t - day, t + day);
    defer person.deinit();
    const stranger = try identity(.p256, "stranger", &authority_extensions, root, t - day, t + day);
    defer stranger.deinit();
    const anchors: []const []const u8 = &.{try root.der(a)};
    var key = try SigningKey.fromPem(
        try keyPem(a, person.key, "secret"),
        try certificatesPem(a, &.{ person.certificate, middle.certificate, root.certificate }),
        "secret",
    );
    defer key.deinit();
    const plain_file = try plain(a);

    const middle_id = try certIdV2(a, middle.certificate, null);
    const root_id = try certIdV2(a, root.certificate, null);
    const Case = struct { []const []const u8, bool, bool };
    // The entries after the signer's, whether the attribute is version 2, and whether a chain is built.
    var many: std.ArrayList([]const u8) = .empty;
    for (0..70) |_| try many.append(a, try certIdV2(a, stranger.certificate, null));
    var late = try many.clone(a);
    try late.insert(a, 66, middle_id);
    var early = try many.clone(a);
    try early.insert(a, 3, middle_id);
    for ([_]Case{
        // No more than the signer's: no limit.
        .{ &.{}, true, true },
        .{ &.{}, false, true },
        // The authority named, with or without the root, in either order, in either version.
        .{ &.{middle_id}, true, true },
        .{ &.{ middle_id, root_id }, true, true },
        .{ &.{ root_id, middle_id }, true, true },
        .{ &.{try certIdV1(a, middle.certificate)}, false, true },
        .{ &.{try certIdV2(a, middle.certificate, &sha384_oid)}, true, true },
        // The authority left out, or someone else's named, or a hash by an algorithm not computed.
        .{ &.{root_id}, true, false },
        .{ &.{try certIdV2(a, stranger.certificate, null)}, true, false },
        .{ &.{try certIdV2(a, middle.certificate, &.{ 0x2a, 0x03, 0x04 })}, true, false },
        .{ &.{try certIdV1(a, stranger.certificate)}, false, false },
        // Only so many entries are read.
        .{ early.items, true, true },
        .{ late.items, true, false },
    }) |case| {
        var naming: Naming = .{ .key = &key, .entries = case[0], .version2 = case[1], .a = a };
        const out = try stamped2(a, plain_file, t, naming.signer());
        const result = try check(a, out, .{ .now = t, .anchors = anchors });
        try testing.expect(result.integrity.integrity == .intact);
        errdefer std.debug.print("entries {d}, version 2 {}\n", .{ case[0].len, case[1] });
        try testing.expectEqual(case[2], result.trusted.chain == .trusted);
        if (!case[2]) try testing.expect(result.trusted.chain == .untrusted);
        try testing.expect(result.integrity.integrity.intact.certificate_bound);
    }
}

fn stamped2(a: Allocator, bytes: []const u8, t: i64, with: sign.Signer) ![]const u8 {
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try sign.sign(a, &doc, .{ .time = t, .format = .cades_detached }, with, &out.writer);
    return out.written();
}

test "the limit applies to certificates from the file's store too, and never to the anchor or the signer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = now();
    const root = try identity(.rsa, "root", &authority_extensions, null, t - day, t + day);
    defer root.deinit();
    const middle = try identity(.p256, "authority", &authority_extensions, root, t - day, t + day);
    defer middle.deinit();
    const person = try identity(.p256, "signer", &signer_extensions, middle, t - day, t + day);
    defer person.deinit();
    const anchors: []const []const u8 = &.{try root.der(a)};
    // Only the signer's certificate is in the value; the authority is in the store.
    var key = try SigningKey.fromPem(try keyPem(a, person.key, "secret"), try certificatesPem(a, &.{person.certificate}), "secret");
    defer key.deinit();
    const base = try coreStore(a, try plain(a), .{ .certificates = &.{try middle.der(a)} });
    for ([_]struct { []const []const u8, bool }{
        .{ &.{}, true },
        .{ &.{try certIdV2(a, middle.certificate, null)}, true },
        .{ &.{try certIdV2(a, root.certificate, null)}, false },
    }) |case| {
        var naming: Naming = .{ .key = &key, .entries = case[0], .a = a };
        const out = try stamped2(a, base, t, naming.signer());
        const result = try check(a, out, .{ .now = t, .anchors = anchors });
        try testing.expectEqual(case[1], result.trusted.chain == .trusted);
        // The question the judge is asked, for `needed`, follows the same limit.
        const asked = try questionFor(a, out, anchors, t);
        const answer = try openssl.validation.needed(a, asked.request);
        try testing.expectEqual(case[1], answer == .needed);
    }
}
