// SPDX-License-Identifier: LGPL-2.0-or-later
//! `pdf_openssl`: a `pdf.verify.Verifier` on OpenSSL's CMS functions (3.5 or
//! later). Optional: built with `-Dopenssl=true`. A program that includes
//! OpenSSL should be distributed under LGPL version 3 or later (decision 0006).
//!
//! **The verifier checks integrity only.** It looks at no certificate chain,
//! purpose, date or revocation, so `intact` says nothing about who signed. **The
//! certificate itself may have been swapped or edited** for another with the same
//! key, since the signature need not cover it. `judge` (see `judge.zig`) is the
//! separate step that checks the signer's chain, and revocation from the data at
//! hand.
//!
//! The digest reported is the weakest of those the answer rests on: the
//! signature's, both of RSA-PSS and a time stamp's.
//!
//! Handled: `adbe.pkcs7.detached`, `adbe.pkcs7.sha1`, `ETSI.CAdES.detached`,
//! `ETSI.RFC3161` and `adbe.x509.rsa_sha1`. Where a signed attribute names the
//! signing certificate, it must be the one that verified (CAdES and time stamps
//! must have the attribute). CAdES is not checked for anything else that its
//! profiles require.
//!
//! The signature value is hostile input to OpenSSL's parser. Calls clear the
//! calling thread's OpenSSL error queue. The verifier has no state, so threads
//! may share it as far as OpenSSL itself allows.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");

const verify = pdf.verify;
/// The `pdf.trust.Judge`: whether a signer is trusted.
pub const judge = @import("judge.zig").judge;
const Outcome = verify.Outcome;

/// Never read: the verifier has no state.
var no_state: u8 = 0;

const vtable: verify.Verifier.VTable = .{ .name = "pdf_openssl", .verify = run };

pub fn verifier() verify.Verifier {
    return .{ .ptr = &no_state, .vtable = &vtable };
}

fn cannot(why: verify.CannotCheck) Outcome {
    return .{ .not_checked = why };
}

fn run(_: *anyopaque, a: Allocator, request: verify.Request) Allocator.Error!Outcome {
    // So that what is read from the queue afterwards is this call's.
    c.ERR_clear_error();
    defer c.ERR_clear_error();
    if (request.format == .x509_rsa_sha1) return rsaSha1(a, request);

    const length = std.math.cast(c_long, request.value.len) orelse return cannot(.malformed_value);
    var next: [*c]const u8 = request.value.ptr;
    const cms = c.d2i_CMS_ContentInfo(null, &next, length) orelse return cannot(.malformed_value);
    defer c.CMS_ContentInfo_free(cms);
    const used = @intFromPtr(next) - @intFromPtr(request.value.ptr);
    if (!std.mem.allEqual(u8, request.value[used..], 0)) return cannot(.malformed_value);
    if (c.OBJ_obj2nid(c.CMS_get0_type(cms)) != c.NID_pkcs7_signed) return cannot(.malformed_value);

    // The format says where the signed content is. It decides what is checked,
    // so a value that disagrees is refused.
    const detached = c.CMS_is_detached(cms) == 1;
    const wants_detached = request.format == .pkcs7_detached or request.format == .cades_detached;
    if (detached != wants_detached) return cannot(.malformed_value);

    const signers: ?*const c.OPENSSL_STACK = @ptrCast(c.CMS_get0_SignerInfos(cms));
    if (signers == null or c.OPENSSL_sk_num(signers) != 1) return cannot(.not_one_signer);
    const info: *c.CMS_SignerInfo = @ptrCast(@alignCast(c.OPENSSL_sk_value(signers, 0).?));

    // `CMS_BINARY`: the bytes as they are, without turning line ends into
    // CR LF. The chain is not checked. **Never add the flags that leave the
    // content or the signed attributes unchecked.**
    const flags: c_uint = c.CMS_BINARY | c.CMS_NO_SIGNER_CERT_VERIFY;
    // The digest of a time stamp's imprint, which the answer also rests on.
    var imprint: ?verify.Digest = null;
    var stamped_time: ?i64 = null;
    if (wants_detached) {
        var pieces: Pieces = .{ .left = request.signed };
        const method = Pieces.method() orelse return cannot(.verifier_failed);
        defer c.BIO_meth_free(method);
        const content = c.BIO_new(method) orelse return cannot(.verifier_failed);
        defer _ = c.BIO_free(content);
        c.BIO_set_data(content, &pieces);
        c.BIO_set_init(content, 1);
        if (c.CMS_verify(cms, null, null, content, null, flags) != 1) return failure();
    } else {
        const kind = c.OBJ_obj2nid(c.CMS_get0_eContentType(cms));
        if (request.format == .rfc3161 and kind != c.NID_id_smime_ct_TSTInfo) return cannot(.malformed_value);
        // This checks the content the value carries, which holds a digest ...
        if (c.CMS_verify(cms, null, null, null, null, flags) != 1) return failure();
        const holder = c.CMS_get0_content(cms);
        if (holder == null or holder.* == null) return cannot(.malformed_value);
        // ... and this that it is the digest of the signed bytes.
        if (request.format == .rfc3161) {
            switch (checkStamp(holder.*, request.signed)) {
                .matches => |stamp| {
                    imprint = stamp.digest;
                    stamped_time = stamp.time;
                },
                .answer => |answer| return answer,
            }
        } else {
            const stored = holder.*;
            if (c.ASN1_STRING_length(stored) != 20) return cannot(.malformed_value);
            var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
            var sha1 = std.crypto.hash.Sha1.init(.{});
            for (request.signed) |piece| sha1.update(piece);
            sha1.final(&digest);
            if (!std.mem.eql(u8, &digest, c.ASN1_STRING_get0_data(stored)[0..20])) return .altered;
        }
    }

    var public_key: ?*c.EVP_PKEY = null;
    var certificate: ?*c.X509 = null;
    var digest_algorithm: ?*c.X509_ALGOR = null;
    var signature_algorithm: ?*c.X509_ALGOR = null;
    c.CMS_SignerInfo_get0_algs(info, @ptrCast(&public_key), @ptrCast(&certificate), @ptrCast(&digest_algorithm), @ptrCast(&signature_algorithm));
    if (certificate == null or digest_algorithm == null or signature_algorithm == null) return cannot(.verifier_failed);

    const bound = switch (namedCertificate(cms, info, certificate.?)) {
        .matches => true,
        .absent => if (request.format == .cades_detached or request.format == .rfc3161) return cannot(.malformed_value) else false,
        .differs => return .altered,
        .unreadable => return cannot(.malformed_value),
        .failed => return cannot(.verifier_failed),
    };

    var digest = algorithmDigest(digest_algorithm.?);
    if (imprint) |other| digest = weaker(digest, other);
    if (algorithmNid(signature_algorithm.?) == c.NID_rsassaPss) {
        const inside = pssDigests(signature_algorithm.?) orelse return cannot(.unsupported_algorithm);
        for (inside) |other| digest = weaker(digest, other);
    }
    return evidence(a, certificate.?, .{
        .certificate = "",
        .digest = digest,
        .key = undefined,
        .claimed_time = signingTime(info),
        .certificate_bound = bound,
        .stamped_time = stamped_time,
    });
}

/// `found`, completed with the certificate and its key.
fn evidence(a: Allocator, certificate: *c.X509, found: verify.Evidence) Allocator.Error!Outcome {
    const key = c.X509_get0_pubkey(certificate) orelse return cannot(.verifier_failed);
    const size = c.i2d_X509(certificate, null);
    if (size <= 0) return cannot(.verifier_failed);
    const der = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = der.ptr;
    if (c.i2d_X509(certificate, &end) != size) return cannot(.verifier_failed);
    const bits = c.EVP_PKEY_get_bits(key);
    if (bits <= 0) return cannot(.verifier_failed);
    var out = found;
    out.certificate = der;
    out.key = .{
        .kind = switch (c.EVP_PKEY_get_base_id(key)) {
            c.EVP_PKEY_RSA => .rsa,
            c.EVP_PKEY_RSA_PSS => .rsa_pss,
            c.EVP_PKEY_DSA => .dsa,
            c.EVP_PKEY_EC => .ecdsa,
            c.EVP_PKEY_ED25519 => .ed25519,
            c.EVP_PKEY_ED448 => .ed448,
            else => .other,
        },
        .bits = @intCast(bits),
    };
    return .{ .intact = out };
}

const Stamp = union(enum) {
    matches: struct { digest: verify.Digest, time: i64 },
    answer: Outcome,
};

/// Whether the time-stamp token's content (RFC 3161, `TSTInfo`) holds the
/// digest of the signed bytes.
fn checkStamp(content: *c.ASN1_OCTET_STRING, signed: [2][]const u8) Stamp {
    const bytes = c.ASN1_STRING_get0_data(content);
    const length = c.ASN1_STRING_length(content);
    var next = bytes;
    const token = c.d2i_TS_TST_INFO(null, &next, length) orelse return .{ .answer = cannot(.malformed_value) };
    defer c.TS_TST_INFO_free(token);
    if (@intFromPtr(next) - @intFromPtr(bytes) != length) return .{ .answer = cannot(.malformed_value) };
    const message = c.TS_TST_INFO_get_msg_imprint(token) orelse return .{ .answer = cannot(.malformed_value) };
    const nid = algorithmNid(c.TS_MSG_IMPRINT_get_algo(message) orelse return .{ .answer = cannot(.malformed_value) });
    const stored = c.TS_MSG_IMPRINT_get_msg(message) orelse return .{ .answer = cannot(.malformed_value) };
    var computed: [c.EVP_MAX_MD_SIZE]u8 = undefined;
    const size = hash(nid, signed, &computed) orelse return .{ .answer = cannot(.unsupported_algorithm) };
    if (c.ASN1_STRING_length(stored) != size) return .{ .answer = .altered };
    if (!std.mem.eql(u8, computed[0..size], c.ASN1_STRING_get0_data(stored)[0..size])) return .{ .answer = .altered };
    const time = secondsSince1970(@ptrCast(c.TS_TST_INFO_get_time(token))) orelse return .{ .answer = cannot(.malformed_value) };
    return .{ .matches = .{ .digest = digestOf(nid), .time = time } };
}

/// The digest of the two pieces, or null if OpenSSL has no such digest.
fn hash(nid: c_int, pieces: [2][]const u8, out: *[c.EVP_MAX_MD_SIZE]u8) ?usize {
    const name = c.OBJ_nid2sn(nid) orelse return null;
    const method = c.EVP_MD_fetch(null, name, null) orelse return null;
    defer c.EVP_MD_free(method);
    const state = c.EVP_MD_CTX_new() orelse return null;
    defer c.EVP_MD_CTX_free(state);
    if (c.EVP_DigestInit_ex2(state, method, null) != 1) return null;
    for (pieces) |piece| if (c.EVP_DigestUpdate(state, piece.ptr, piece.len) != 1) return null;
    var size: c_uint = 0;
    if (c.EVP_DigestFinal_ex(state, out, &size) != 1) return null;
    return size;
}

const Named = enum { matches, absent, differs, unreadable, failed };

/// Compares the signer's certificate with the one that the signed attributes
/// name (RFC 2634 and 5035, `signingCertificate` and its version 2), if they do.
fn namedCertificate(cms: *c.CMS_ContentInfo, info: *c.CMS_SignerInfo, signer: *c.X509) Named {
    var first: ?*c.ESS_SIGNING_CERT = null;
    var second: ?*c.ESS_SIGNING_CERT_V2 = null;
    defer c.ESS_SIGNING_CERT_free(first);
    defer c.ESS_SIGNING_CERT_V2_free(second);
    for ([_]c_int{ c.NID_id_smime_aa_signingCertificate, c.NID_id_smime_aa_signingCertificateV2 }) |nid| {
        const at = c.CMS_signed_get_attr_by_NID(info, nid, -1);
        if (at < 0) continue;
        // Once, with one value: a second could say something else.
        if (c.CMS_signed_get_attr_by_NID(info, nid, at) >= 0) return .unreadable;
        const attribute = c.CMS_signed_get_attr(info, at) orelse return .unreadable;
        if (c.X509_ATTRIBUTE_count(attribute) != 1) return .unreadable;
        const value = c.X509_ATTRIBUTE_get0_type(attribute, 0) orelse return .unreadable;
        if (c.ASN1_TYPE_get(value) != c.V_ASN1_SEQUENCE) return .unreadable;
        const sequence: *c.ASN1_STRING = @ptrCast(value.*.value.asn1_string);
        var next = c.ASN1_STRING_get0_data(sequence);
        const length = c.ASN1_STRING_length(sequence);
        if (nid == c.NID_id_smime_aa_signingCertificate) {
            first = c.d2i_ESS_SIGNING_CERT(null, &next, length) orelse return .unreadable;
        } else second = c.d2i_ESS_SIGNING_CERT_V2(null, &next, length) orelse return .unreadable;
    }
    if (first == null and second == null) return .absent;

    // The signer first, then the other certificates the value carries, which the
    // attribute may also name.
    const carried: ?*c.OPENSSL_STACK = @ptrCast(c.CMS_get1_certs(cms));
    defer if (carried) |stack| {
        var i: c_int = 0;
        while (i < c.OPENSSL_sk_num(stack)) : (i += 1) c.X509_free(@ptrCast(@alignCast(c.OPENSSL_sk_value(stack, i))));
        c.OPENSSL_sk_free(stack);
    };
    const chain = c.OPENSSL_sk_new_null() orelse return .failed;
    defer c.OPENSSL_sk_free(chain);
    if (c.OPENSSL_sk_push(chain, signer) <= 0) return .failed;
    if (carried) |stack| {
        var i: c_int = 0;
        while (i < c.OPENSSL_sk_num(stack)) : (i += 1) {
            const other: *c.X509 = @ptrCast(@alignCast(c.OPENSSL_sk_value(stack, i).?));
            if (c.X509_cmp(other, signer) != 0 and c.OPENSSL_sk_push(chain, other) <= 0) return .failed;
        }
    }
    return switch (c.OSSL_ESS_check_signing_certs(first, second, @ptrCast(chain), 1)) {
        1 => .matches,
        0 => .differs,
        else => .failed,
    };
}

/// The digest of the message and of the mask in RSA-PSS parameters (RFC 4055),
/// where leaving one out means SHA-1. Null if they cannot be read.
pub fn pssDigests(algorithm: *c.X509_ALGOR) ?[2]verify.Digest {
    var kind: c_int = 0;
    var value: ?*const anyopaque = null;
    c.X509_ALGOR_get0(null, &kind, &value, algorithm);
    if (kind != c.V_ASN1_SEQUENCE) return null;
    const sequence: *const c.ASN1_STRING = @ptrCast(@alignCast(value orelse return null));
    var next = c.ASN1_STRING_get0_data(sequence);
    const parameters = c.d2i_RSA_PSS_PARAMS(null, &next, c.ASN1_STRING_length(sequence)) orelse return null;
    defer c.RSA_PSS_PARAMS_free(parameters);
    var out: [2]verify.Digest = .{ .sha1, .sha1 };
    if (parameters.*.hashAlgorithm) |message| out[0] = algorithmDigest(@ptrCast(message));
    if (parameters.*.maskGenAlgorithm) |mask| {
        // MGF1, whose parameter names its digest.
        var mask_kind: c_int = 0;
        var mask_value: ?*const anyopaque = null;
        c.X509_ALGOR_get0(null, &mask_kind, &mask_value, @ptrCast(mask));
        if (algorithmNid(@ptrCast(mask)) != c.NID_mgf1 or mask_kind != c.V_ASN1_SEQUENCE) return null;
        const inner: *const c.ASN1_STRING = @ptrCast(@alignCast(mask_value orelse return null));
        var at = c.ASN1_STRING_get0_data(inner);
        const named = c.d2i_X509_ALGOR(null, &at, c.ASN1_STRING_length(inner)) orelse return null;
        defer c.X509_ALGOR_free(named);
        out[1] = algorithmDigest(named);
    }
    return out;
}

/// `adbe.x509.rsa_sha1` (ISO 32000-1 12.8.3.2): no CMS, only the signature.
fn rsaSha1(a: Allocator, request: verify.Request) Allocator.Error!Outcome {
    const length = std.math.cast(c_long, request.value.len) orelse return cannot(.malformed_value);
    var next: [*c]const u8 = request.value.ptr;
    const holder = c.d2i_ASN1_OCTET_STRING(null, &next, length) orelse return cannot(.malformed_value);
    defer c.ASN1_OCTET_STRING_free(holder);
    const used = @intFromPtr(next) - @intFromPtr(request.value.ptr);
    if (!std.mem.allEqual(u8, request.value[used..], 0)) return cannot(.malformed_value);
    const signed_size: usize = @intCast(@max(c.ASN1_STRING_length(holder), 0));
    const signature = c.ASN1_STRING_get0_data(holder);

    if (request.certificates.len == 0) return cannot(.no_signer_certificate);
    const der = request.certificates[0];
    var at: [*c]const u8 = der.ptr;
    const certificate = c.d2i_X509(null, &at, std.math.cast(c_long, der.len) orelse return cannot(.no_signer_certificate)) orelse
        return cannot(.no_signer_certificate);
    defer c.X509_free(certificate);
    const key = c.X509_get0_pubkey(certificate) orelse return cannot(.unsupported_algorithm);
    if (c.EVP_PKEY_get_base_id(key) != c.EVP_PKEY_RSA) return cannot(.unsupported_algorithm);

    // The digest the signature says it holds, only to know what to compute. The
    // comparison itself is OpenSSL's, of the whole padded block.
    const nid = recoveredDigest(key, signature[0..signed_size]) orelse return .altered;
    const digest = digestOf(nid);
    switch (digest) {
        .sha1, .sha256, .sha384, .sha512, .ripemd160 => {},
        else => return cannot(.unsupported_algorithm),
    }
    var computed: [c.EVP_MAX_MD_SIZE]u8 = undefined;
    const size = hash(nid, request.signed, &computed) orelse return cannot(.unsupported_algorithm);
    const method = c.EVP_MD_fetch(null, c.OBJ_nid2sn(nid), null) orelse return cannot(.unsupported_algorithm);
    defer c.EVP_MD_free(method);
    const context = c.EVP_PKEY_CTX_new_from_pkey(null, key, null) orelse return cannot(.verifier_failed);
    defer c.EVP_PKEY_CTX_free(context);
    if (c.EVP_PKEY_verify_init(context) != 1 or
        c.EVP_PKEY_CTX_set_rsa_padding(context, c.RSA_PKCS1_PADDING) != 1 or
        c.EVP_PKEY_CTX_set_signature_md(context, method) != 1) return cannot(.unsupported_algorithm);
    return switch (c.EVP_PKEY_verify(context, signature, signed_size, &computed, size)) {
        // The certificate is in the dictionary, which the signature covers.
        1 => evidence(a, certificate, .{ .certificate = "", .digest = digest, .key = undefined, .certificate_bound = true }),
        0 => .altered,
        else => cannot(.verifier_failed),
    };
}

/// The digest named in the `DigestInfo` that `signature` holds under `key`, or
/// null if it holds none.
fn recoveredDigest(key: *c.EVP_PKEY, signature: []const u8) ?c_int {
    const context = c.EVP_PKEY_CTX_new_from_pkey(null, key, null) orelse return null;
    defer c.EVP_PKEY_CTX_free(context);
    if (c.EVP_PKEY_verify_recover_init(context) != 1 or c.EVP_PKEY_CTX_set_rsa_padding(context, c.RSA_PKCS1_PADDING) != 1) return null;
    var block: [2048]u8 = undefined;
    var size: usize = block.len;
    if (c.EVP_PKEY_verify_recover(context, &block, &size, signature.ptr, signature.len) != 1) return null;
    var next: [*c]const u8 = &block;
    const info = c.d2i_X509_SIG(null, &next, @intCast(size)) orelse return null;
    defer c.X509_SIG_free(info);
    var algorithm: ?*const c.X509_ALGOR = null;
    c.X509_SIG_get0(info, @ptrCast(&algorithm), null);
    return algorithmNid(@constCast(algorithm orelse return null));
}

pub fn algorithmNid(algorithm: *c.X509_ALGOR) c_int {
    var oid: ?*const c.ASN1_OBJECT = null;
    c.X509_ALGOR_get0(@ptrCast(&oid), null, null, algorithm);
    return c.OBJ_obj2nid(oid);
}

fn algorithmDigest(algorithm: *c.X509_ALGOR) verify.Digest {
    return digestOf(algorithmNid(algorithm));
}

/// The one of two digests to report: a weak or unknown one before a strong one.
fn weaker(a: verify.Digest, b: verify.Digest) verify.Digest {
    return if (strength(b) < strength(a)) b else a;
}

fn strength(digest: verify.Digest) u8 {
    return switch (digest) {
        .md5 => 0,
        .ripemd160 => 1,
        .sha1 => 2,
        .other => 3,
        .sha224 => 4,
        .sha256, .sha3_256 => 5,
        .sha384, .sha3_384 => 6,
        .sha512, .sha3_512 => 7,
    };
}

/// What a failed `CMS_verify` means. Only a comparison that was made and did not
/// match is `altered`; anything else, known or not, is not a verdict.
fn failure() Outcome {
    var mismatch = false;
    var no_certificate = false;
    var unknown_digest = false;
    while (true) {
        const code = c.ERR_get_error();
        if (code == 0) break;
        if (c.ERR_GET_LIB(code) != c.ERR_LIB_CMS) continue;
        switch (c.ERR_GET_REASON(code)) {
            c.CMS_R_VERIFICATION_FAILURE => mismatch = true,
            c.CMS_R_SIGNER_CERTIFICATE_NOT_FOUND => no_certificate = true,
            c.CMS_R_UNKNOWN_DIGEST_ALGORITHM => unknown_digest = true,
            else => {},
        }
    }
    if (no_certificate) return cannot(.no_signer_certificate);
    if (unknown_digest) return cannot(.unsupported_algorithm);
    if (mismatch) return .altered;
    // OpenSSL failed for a reason not told apart here.
    return cannot(.verifier_failed);
}

pub fn digestOf(nid: c_int) verify.Digest {
    return switch (nid) {
        c.NID_md5 => .md5,
        c.NID_ripemd160 => .ripemd160,
        c.NID_sha1 => .sha1,
        c.NID_sha224 => .sha224,
        c.NID_sha256 => .sha256,
        c.NID_sha384 => .sha384,
        c.NID_sha512 => .sha512,
        c.NID_sha3_256 => .sha3_256,
        c.NID_sha3_384 => .sha3_384,
        c.NID_sha3_512 => .sha3_512,
        else => .other,
    };
}

/// The `signingTime` signed attribute, in seconds since 1970.
fn signingTime(info: *c.CMS_SignerInfo) ?i64 {
    const at = c.CMS_signed_get_attr_by_NID(info, c.NID_pkcs9_signingTime, -1);
    if (at < 0) return null;
    const attribute = c.CMS_signed_get_attr(info, at) orelse return null;
    const value = c.X509_ATTRIBUTE_get0_type(attribute, 0) orelse return null;
    const kind = c.ASN1_TYPE_get(value);
    if (kind != c.V_ASN1_UTCTIME and kind != c.V_ASN1_GENERALIZEDTIME) return null;
    return secondsSince1970(@ptrCast(value.*.value.asn1_string));
}

pub fn secondsSince1970(time: ?*const c.ASN1_TIME) ?i64 {
    if (time == null) return null;
    const epoch = c.ASN1_TIME_set(null, 0) orelse return null;
    defer c.ASN1_STRING_free(@ptrCast(epoch));
    var days: c_int = 0;
    var seconds: c_int = 0;
    if (c.ASN1_TIME_diff(&days, &seconds, epoch, time) != 1) return null;
    return @as(i64, days) * std.time.s_per_day + seconds;
}

/// A source that gives OpenSSL the two signed pieces without joining them,
/// which would copy nearly the whole file.
const Pieces = struct {
    left: [2][]const u8,

    fn method() ?*c.BIO_METHOD {
        const made = c.BIO_meth_new(c.BIO_TYPE_SOURCE_SINK, "pdf signed bytes") orelse return null;
        if (c.BIO_meth_set_read_ex(made, read) != 1 or c.BIO_meth_set_ctrl(made, control) != 1) {
            c.BIO_meth_free(made);
            return null;
        }
        return made;
    }

    fn read(bio: ?*c.BIO, out: [*c]u8, len: usize, done: [*c]usize) callconv(.c) c_int {
        const self: *Pieces = @ptrCast(@alignCast(c.BIO_get_data(bio).?));
        for (&self.left) |*piece| {
            if (piece.len == 0) continue;
            const n = @min(len, piece.len);
            @memcpy(out[0..n], piece.*[0..n]);
            piece.* = piece.*[n..];
            done.* = n;
            return 1;
        }
        done.* = 0;
        return 0;
    }

    fn control(bio: ?*c.BIO, command: c_int, _: c_long, _: ?*anyopaque) callconv(.c) c_long {
        if (command != c.BIO_CTRL_EOF) return 0;
        const self: *Pieces = @ptrCast(@alignCast(c.BIO_get_data(bio).?));
        return @intFromBool(self.left[0].len == 0 and self.left[1].len == 0);
    }
};
