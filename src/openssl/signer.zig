// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `pdf_openssl`'s `pdf.sign.Signer`: a private key held by OpenSSL 3.5, and
//! the signature value OpenSSL's CMS functions make with it, by the rules of
//! decision 0007.
//!
//! **pdf-zig looks for no keys and writes none:** the program passes the bytes
//! of a PKCS #12 or PEM file and its password. Nothing ever prompts. Files whose
//! ciphers are not in OpenSSL's default provider, as old PKCS #12 files can be,
//! are not read.
//!
//! The signed attributes are the content type, the message digest and the
//! signing certificate (version 2), and no signing time: the time is claimed
//! by `/M` in the signature dictionary. That is what PAdES baseline signatures
//! allow (ETSI EN 319 142-1, 6.3), and both formats are written the same way.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");
const openssl = @import("openssl.zig");
const judge = @import("judge.zig");

const sign = pdf.sign;
const verify = pdf.verify;

pub const KeyError = error{
    /// The bytes cannot be read, or use a cipher OpenSSL does not offer.
    UnreadableKey,
    /// The password is not the one the file wants.
    WrongPassword,
    /// Not RSA of 2048 bits or more, ECDSA on P-256, P-384 or P-521, nor Ed25519.
    UnsupportedKey,
    /// No certificate came with the key (in a PKCS #12 file, none for it), or
    /// too many did.
    NoCertificate,
    /// None of the certificates is for the key.
    KeyMismatch,
    /// The certificate says it is for something other than signing documents.
    WrongPurpose,
};

pub const max_password_bytes = 1023;
/// Certificates besides the signer's that go into the signature.
pub const max_chain = 16;
/// Real key files are far smaller.
const max_file_bytes = 1 << 20;
/// Room in a value for all but the certificates, the signature and a time stamp.
const value_overhead = 4096;
/// Room for a time-stamp token, which carries certificates of its own.
const time_stamp_room = 32 << 10;
const min_rsa_bits = 2048;

/// A private key with its certificate and those above it. The key stays in
/// OpenSSL's memory.
pub const SigningKey = struct {
    key: *c.EVP_PKEY,
    certificate: *c.X509,
    chain: [max_chain]*c.X509 = undefined,
    chain_len: usize = 0,

    /// From the bytes of a PKCS #12 file (`.p12`, `.pfx`).
    pub fn fromPkcs12(bytes: []const u8, password: []const u8) KeyError!SigningKey {
        var out = try loadPkcs12(bytes, password);
        errdefer out.deinit();
        try out.check();
        return out;
    }

    /// The key and its certificates, without asking what they are for.
    pub fn loadPkcs12(bytes: []const u8, password: []const u8) KeyError!SigningKey {
        c.ERR_clear_error();
        defer c.ERR_clear_error();
        if (bytes.len > max_file_bytes) return error.UnreadableKey;
        var secret: Secret = try .init(password);
        defer secret.deinit();

        var next: [*c]const u8 = bytes.ptr;
        const file = c.d2i_PKCS12(null, &next, @intCast(bytes.len)) orelse return error.UnreadableKey;
        defer c.PKCS12_free(file);
        // Tells a wrong password from a file that cannot be read.
        if (c.PKCS12_mac_present(file) == 1 and c.PKCS12_verify_mac(file, secret.text(), -1) != 1 and
            !(password.len == 0 and c.PKCS12_verify_mac(file, null, 0) == 1)) return error.WrongPassword;

        var key: ?*c.EVP_PKEY = null;
        var certificate: ?*c.X509 = null;
        var others: ?*c.struct_stack_st_X509 = null;
        if (c.PKCS12_parse(file, secret.text(), @ptrCast(&key), @ptrCast(&certificate), @ptrCast(&others)) != 1) return error.UnreadableKey;
        const stack: ?*c.OPENSSL_STACK = @ptrCast(others);
        defer if (stack) |s| {
            while (c.OPENSSL_sk_num(s) > 0) c.X509_free(@ptrCast(@alignCast(c.OPENSSL_sk_pop(s))));
            c.OPENSSL_sk_free(s);
        };
        var out: SigningKey = .{
            .key = key orelse {
                c.X509_free(certificate);
                return error.UnreadableKey;
            },
            .certificate = certificate orelse {
                c.EVP_PKEY_free(key);
                return error.NoCertificate;
            },
        };
        errdefer out.deinit();
        if (stack) |s| {
            var i: c_int = 0;
            while (i < c.OPENSSL_sk_num(s)) : (i += 1) {
                const other: *c.X509 = @ptrCast(@alignCast(c.OPENSSL_sk_value(s, i)));
                if (c.X509_cmp(other, out.certificate) == 0) continue;
                if (out.chain_len == max_chain) return error.NoCertificate;
                if (c.X509_up_ref(other) != 1) return error.UnreadableKey;
                out.chain[out.chain_len] = other;
                out.chain_len += 1;
            }
        }
        return out;
    }

    /// From PEM text: a private key, and certificates, among which the one for
    /// the key is the signer's and the others go with it. Both arguments may be
    /// the same file.
    pub fn fromPem(key_pem: []const u8, certificates_pem: []const u8, password: []const u8) KeyError!SigningKey {
        var out = try loadPem(key_pem, certificates_pem, password);
        errdefer out.deinit();
        try out.check();
        return out;
    }

    /// `fromPem` without asking what the key is for.
    pub fn loadPem(key_pem: []const u8, certificates_pem: []const u8, password: []const u8) KeyError!SigningKey {
        c.ERR_clear_error();
        defer c.ERR_clear_error();
        if (key_pem.len > max_file_bytes or certificates_pem.len > max_file_bytes) return error.UnreadableKey;
        var secret: Secret = try .init(password);
        defer secret.deinit();

        const key = key: {
            const source = c.BIO_new_mem_buf(key_pem.ptr, @intCast(key_pem.len)) orelse return error.UnreadableKey;
            defer _ = c.BIO_free(source);
            // With a callback, OpenSSL never asks at a terminal.
            break :key c.PEM_read_bio_PrivateKey(source, null, Secret.give, &secret) orelse
                return if (secret.asked) error.WrongPassword else error.UnreadableKey;
        };
        var held = true;
        defer if (held) c.EVP_PKEY_free(key);

        const source = c.BIO_new_mem_buf(certificates_pem.ptr, @intCast(certificates_pem.len)) orelse return error.UnreadableKey;
        defer _ = c.BIO_free(source);
        var found: [max_chain + 1]*c.X509 = undefined;
        var count: usize = 0;
        defer for (found[0..count]) |certificate| c.X509_free(certificate);
        while (c.PEM_read_bio_X509(source, null, Secret.give, &secret)) |certificate| {
            if (count == found.len) {
                c.X509_free(certificate);
                return error.NoCertificate;
            }
            found[count] = certificate;
            count += 1;
        }
        // The end of the text is an error that says there is no further one.
        if (c.ERR_GET_REASON(c.ERR_peek_last_error()) != c.PEM_R_NO_START_LINE) return error.UnreadableKey;
        if (count == 0) return error.NoCertificate;
        const mine = for (found[0..count], 0..) |certificate, i| {
            if (c.X509_check_private_key(certificate, key) == 1) break i;
        } else return error.KeyMismatch;

        // Everything is moved to the result, which frees it.
        var out: SigningKey = .{ .key = key, .certificate = found[mine] };
        for (found[0..count], 0..) |certificate, i| {
            if (i == mine) continue;
            if (c.X509_cmp(certificate, found[mine]) == 0 or out.chain_len == max_chain) {
                c.X509_free(certificate);
                continue;
            }
            out.chain[out.chain_len] = certificate;
            out.chain_len += 1;
        }
        count = 0;
        held = false;
        return out;
    }

    pub fn deinit(self: *SigningKey) void {
        c.EVP_PKEY_free(self.key);
        c.X509_free(self.certificate);
        for (self.chain[0..self.chain_len]) |certificate| c.X509_free(certificate);
        self.* = undefined;
    }

    fn check(self: *const SigningKey) KeyError!void {
        if (c.X509_check_private_key(self.certificate, self.key) != 1) return error.KeyMismatch;
        _ = try self.digest();
        // The rule that pdf-zig holds signers to (decision 0008).
        if (!judge.mayUse(self.certificate, .signer)) return error.WrongPurpose;
    }

    /// The digest this key signs with, if it is one pdf-zig signs with.
    fn digest(self: *const SigningKey) KeyError!*const c.EVP_MD {
        switch (c.EVP_PKEY_get_base_id(self.key)) {
            c.EVP_PKEY_RSA => {
                if (c.EVP_PKEY_get_bits(self.key) < min_rsa_bits) return error.UnsupportedKey;
                return c.EVP_sha256().?;
            },
            c.EVP_PKEY_EC => {
                var group: [32]u8 = undefined;
                var length: usize = 0;
                if (c.EVP_PKEY_get_group_name(self.key, &group, group.len, &length) != 1) return error.UnsupportedKey;
                const name = group[0..length];
                if (std.mem.eql(u8, name, "prime256v1")) return c.EVP_sha256().?;
                if (std.mem.eql(u8, name, "secp384r1")) return c.EVP_sha384().?;
                if (std.mem.eql(u8, name, "secp521r1")) return c.EVP_sha512().?;
                return error.UnsupportedKey;
            },
            // RFC 8419 3.1: with signed attributes, Ed25519 signs with SHA-512 as the digest
            // of the content, and OpenSSL would take another if asked, so it is named here.
            c.EVP_PKEY_ED25519 => return c.EVP_sha512().?,
            else => return error.UnsupportedKey,
        }
    }

    /// The signer. **It refers to `self`**, which must stay where it is while
    /// the signer is used. Threads may share it as far as OpenSSL allows.
    pub fn signer(self: *SigningKey) sign.Signer {
        return .{ .ptr = self, .vtable = &.{ .max_size = maxSize, .sign = run } };
    }

    fn maxSize(ptr: *anyopaque, time_stamped: bool) usize {
        const self: *SigningKey = @ptrCast(@alignCast(ptr));
        var size: usize = value_overhead + @as(usize, @intCast(@max(c.EVP_PKEY_get_size(self.key), 0)));
        // The signer's certificate is also named in an attribute.
        size += 2 * derSize(self.certificate);
        for (self.chain[0..self.chain_len]) |certificate| size += derSize(certificate);
        if (time_stamped) size += time_stamp_room;
        return size;
    }

    fn derSize(certificate: *c.X509) usize {
        return @intCast(@max(c.i2d_X509(certificate, null), 0));
    }

    fn run(ptr: *anyopaque, a: Allocator, request: sign.Request) sign.SignerError![]const u8 {
        const self: *SigningKey = @ptrCast(@alignCast(ptr));
        c.ERR_clear_error();
        defer c.ERR_clear_error();
        // Whose values are tokens is `DocumentStamper`'s business.
        if (request.format == .rfc3161) return error.SigningFailed;
        if (!holds(self.certificate, request.time)) return error.CertificateNotValid;
        const md = self.digest() catch return error.SigningFailed;
        // Nothing allows Ed25519 in the older Adobe format (decision 0018).
        if (c.EVP_PKEY_get_base_id(self.key) == c.EVP_PKEY_ED25519 and request.format != .cades_detached) return error.KeyNotForFormat;

        const cms = c.CMS_sign(null, null, null, null, c.CMS_PARTIAL | c.CMS_DETACHED | c.CMS_BINARY) orelse return error.SigningFailed;
        defer c.CMS_ContentInfo_free(cms);
        // **No signing time**, and the attribute that names the certificate.
        const flags: c_uint = c.CMS_CADES | c.CMS_NOSMIMECAP | c.CMS_NO_SIGNING_TIME | c.CMS_PARTIAL | c.CMS_BINARY;
        const info = c.CMS_add1_signer(cms, self.certificate, self.key, md, flags) orelse return error.SigningFailed;
        for (self.chain[0..self.chain_len]) |certificate| {
            if (c.CMS_add1_cert(cms, certificate) != 1) return error.SigningFailed;
        }
        {
            var pieces: openssl.Pieces = .{ .left = request.signed };
            const method = openssl.Pieces.method() orelse return error.SigningFailed;
            defer c.BIO_meth_free(method);
            const content = c.BIO_new(method) orelse return error.SigningFailed;
            defer _ = c.BIO_free(content);
            c.BIO_set_data(content, &pieces);
            c.BIO_set_init(content, 1);
            if (c.CMS_final(cms, content, null, c.CMS_DETACHED | c.CMS_BINARY) != 1) return error.SigningFailed;
        }
        if (request.time_stamper) |stamper| try addTimeStamp(a, info, stamper);

        const size = c.i2d_CMS_ContentInfo(cms, null);
        if (size <= 0) return error.SigningFailed;
        const out = try a.alloc(u8, @intCast(size));
        var end: [*c]u8 = out.ptr;
        if (c.i2d_CMS_ContentInfo(cms, &end) != size) return error.SigningFailed;
        return out;
    }

    fn holds(certificate: *c.X509, time: i64) bool {
        const at = std.math.cast(c.time_t, time) orelse return false;
        const from = c.ASN1_TIME_cmp_time_t(c.X509_get0_notBefore(certificate), at);
        const until = c.ASN1_TIME_cmp_time_t(c.X509_get0_notAfter(certificate), at);
        return (from == -1 or from == 0) and (until == 0 or until == 1);
    }
};

/// A password with the zero byte OpenSSL wants, wiped after use.
const Secret = struct {
    buffer: [max_password_bytes + 1]u8,
    len: usize,
    /// OpenSSL asked for it.
    asked: bool = false,

    fn init(password: []const u8) KeyError!Secret {
        if (password.len > max_password_bytes or std.mem.indexOfScalar(u8, password, 0) != null) return error.WrongPassword;
        var out: Secret = .{ .buffer = undefined, .len = password.len };
        @memcpy(out.buffer[0..password.len], password);
        out.buffer[password.len] = 0;
        return out;
    }

    fn text(self: *const Secret) [*c]const u8 {
        return &self.buffer;
    }

    fn deinit(self: *Secret) void {
        c.OPENSSL_cleanse(&self.buffer, self.buffer.len);
    }

    fn give(out: [*c]u8, size: c_int, _: c_int, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Secret = @ptrCast(@alignCast(data.?));
        self.asked = true;
        if (size <= 0 or self.len > @as(usize, @intCast(size))) return -1;
        @memcpy(out[0..self.len], self.buffer[0..self.len]);
        return @intCast(self.len);
    }
};

/// Gets a time stamp of the signature through `stamper`, checks that it is one,
/// and adds it as the unsigned attribute of RFC 3161's appendix A.
fn addTimeStamp(a: Allocator, info: *c.CMS_SignerInfo, stamper: sign.TimeStamper) sign.SignerError!void {
    const signature: *const c.ASN1_STRING = @ptrCast(c.CMS_SignerInfo_get0_signature(info) orelse return error.SigningFailed);
    const length: usize = @intCast(@max(c.ASN1_STRING_length(signature), 0));
    const covers = c.ASN1_STRING_get0_data(signature)[0..length];
    var imprint: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(covers, &imprint, .{});

    // So that an answer to another request is not taken.
    var random: [16]u8 = undefined;
    if (c.RAND_bytes(&random, random.len) != 1) return error.SigningFailed;
    const number = c.BN_bin2bn(&random, random.len, null) orelse return error.SigningFailed;
    defer c.BN_free(number);
    const nonce = c.BN_to_ASN1_INTEGER(number, null) orelse return error.SigningFailed;
    defer c.ASN1_INTEGER_free(nonce);

    const request = try buildRequest(a, c.NID_sha256, &imprint, nonce);
    const response_der = try stamper.stamp(stamper.ptr, a, request);
    const token = try checkResponse(a, response_der, nonce);

    // The token itself, as any reader will check it.
    const checked = try verify.ask(a, openssl.verifier(), .{ .format = .rfc3161, .value = token, .signed = .{ covers, "" } });
    if (checked.integrity != .intact) return error.BadTimeStamp;
    // An intact time stamp is one that names its certificate: the verifier
    // takes no other.
    if (checked.weak.any()) return error.BadTimeStamp;
    // The verifier's own calls leave the queue as they found it empty.
    const size = std.math.cast(c_int, token.len) orelse return error.BadTimeStamp;
    if (c.CMS_unsigned_add1_attr_by_NID(info, c.NID_id_smime_aa_timeStampToken, c.V_ASN1_SEQUENCE, token.ptr, size) != 1) return error.SigningFailed;
}

/// A DER `TimeStampReq` (RFC 3161 2.4.1) that asks for the authority's
/// certificate.
fn buildRequest(a: Allocator, nid: c_int, imprint: []const u8, nonce: *const c.ASN1_INTEGER) sign.SignerError![]const u8 {
    const request = c.TS_REQ_new() orelse return error.SigningFailed;
    defer c.TS_REQ_free(request);
    const message = c.TS_MSG_IMPRINT_new() orelse return error.SigningFailed;
    defer c.TS_MSG_IMPRINT_free(message);
    const algorithm = c.X509_ALGOR_new() orelse return error.SigningFailed;
    defer c.X509_ALGOR_free(algorithm);
    if (c.X509_ALGOR_set0(algorithm, c.OBJ_nid2obj(nid), c.V_ASN1_NULL, null) != 1) return error.SigningFailed;
    if (c.TS_REQ_set_version(request, 1) != 1 or
        c.TS_MSG_IMPRINT_set_algo(message, algorithm) != 1 or
        c.TS_MSG_IMPRINT_set_msg(message, @constCast(imprint.ptr), @intCast(imprint.len)) != 1 or
        c.TS_REQ_set_msg_imprint(request, message) != 1 or
        c.TS_REQ_set_nonce(request, nonce) != 1 or
        c.TS_REQ_set_cert_req(request, 1) != 1) return error.SigningFailed;

    const size = c.i2d_TS_REQ(request, null);
    if (size <= 0) return error.SigningFailed;
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    if (c.i2d_TS_REQ(request, &end) != size) return error.SigningFailed;
    return out;
}

/// The token of a response that grants this request. Whether the token is of
/// the signature is for the verifier to say.
fn checkResponse(a: Allocator, der: []const u8, nonce: *const c.ASN1_INTEGER) sign.SignerError![]const u8 {
    if (der.len > time_stamp_room) return error.BadTimeStamp;
    var next: [*c]const u8 = der.ptr;
    const response = c.d2i_TS_RESP(null, &next, @intCast(der.len)) orelse return error.BadTimeStamp;
    defer c.TS_RESP_free(response);
    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) return error.BadTimeStamp;

    const status = c.TS_RESP_get_status_info(response) orelse return error.BadTimeStamp;
    const code = c.ASN1_INTEGER_get(c.TS_STATUS_INFO_get0_status(status));
    // Granted, or granted with changes (RFC 3161 2.4.2).
    if (code != 0 and code != 1) return error.BadTimeStamp;
    const content = c.TS_RESP_get_tst_info(response) orelse return error.BadTimeStamp;
    const answered = c.TS_TST_INFO_get_nonce(content) orelse return error.BadTimeStamp;
    if (c.ASN1_INTEGER_cmp(answered, nonce) != 0) return error.BadTimeStamp;

    const token = c.TS_RESP_get_token(response) orelse return error.BadTimeStamp;
    const size = c.i2d_PKCS7(token, null);
    if (size <= 0) return error.BadTimeStamp;
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    if (c.i2d_PKCS7(token, &end) != size) return error.BadTimeStamp;
    return out;
}

/// A `pdf.sign.Signer` whose values are time-stamp tokens for the file, for
/// `pdf.sign.documentTimeStamp`: it hashes the two pieces it is given, gets a
/// token through the program's `TimeStamper`, and returns it only if the token's
/// own signature checks out for exactly those bytes, with a digest and key that are
/// not weak. **Whether the authority is trusted is for `trust.check` to say.**
pub const DocumentStamper = struct {
    stamper: sign.TimeStamper,
    hash: Hash = .sha256,

    pub const Hash = enum { sha256, sha384, sha512 };

    pub fn signer(self: *DocumentStamper) sign.Signer {
        return .{ .ptr = self, .vtable = &.{ .max_size = stampSize, .sign = stampRun } };
    }

    fn stampSize(_: *anyopaque, _: bool) usize {
        return time_stamp_room;
    }

    fn stampRun(ptr: *anyopaque, a: Allocator, request: sign.Request) sign.SignerError![]const u8 {
        const self: *DocumentStamper = @ptrCast(@alignCast(ptr));
        c.ERR_clear_error();
        defer c.ERR_clear_error();
        if (request.format != .rfc3161) return error.SigningFailed;
        var imprint: [64]u8 = undefined;
        const nid: c_int, const length: usize = switch (self.hash) {
            .sha256 => .{ c.NID_sha256, hashPieces(std.crypto.hash.sha2.Sha256, request.signed, &imprint) },
            .sha384 => .{ c.NID_sha384, hashPieces(std.crypto.hash.sha2.Sha384, request.signed, &imprint) },
            .sha512 => .{ c.NID_sha512, hashPieces(std.crypto.hash.sha2.Sha512, request.signed, &imprint) },
        };

        var random: [16]u8 = undefined;
        if (c.RAND_bytes(&random, random.len) != 1) return error.SigningFailed;
        const number = c.BN_bin2bn(&random, random.len, null) orelse return error.SigningFailed;
        defer c.BN_free(number);
        const nonce = c.BN_to_ASN1_INTEGER(number, null) orelse return error.SigningFailed;
        defer c.ASN1_INTEGER_free(nonce);

        const asked = try buildRequest(a, nid, imprint[0..length], nonce);
        const token = try checkResponse(a, try self.stamper.stamp(self.stamper.ptr, a, asked), nonce);
        const checked = try verify.ask(a, openssl.verifier(), .{ .format = .rfc3161, .value = token, .signed = request.signed });
        if (checked.integrity != .intact or checked.weak.any()) return error.BadTimeStamp;
        return token;
    }
};

fn hashPieces(comptime Hash: type, pieces: [2][]const u8, out: *[64]u8) usize {
    var h = Hash.init(.{});
    h.update(pieces[0]);
    h.update(pieces[1]);
    h.final(out[0..Hash.digest_length]);
    return Hash.digest_length;
}
