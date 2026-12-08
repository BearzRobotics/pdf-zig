// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `pdf_openssl`'s `pdf.trust.Judge`: certificate chains with OpenSSL 3.5, and
//! then revocation (`revocation.zig`), by the rules of decision 0008. A directly
//! trusted certificate has no chain, so its revocation is never checked.
//!
//! **Only the certificates in `Request.anchors` and
//! `Request.trusted_certificates` are trusted.** No OpenSSL or system store is
//! read. All others only help to build a chain.
//!
//! OpenSSL builds the chain and checks its signatures, dates, authorities,
//! constraints, extensions and strength (security level 2). What the signer's certificate
//! may be used for is checked here: OpenSSL's own purposes are for e-mail and
//! web protocols.
//!
//! OpenSSL does not go back to try another certificate when the issuer it picked
//! leads nowhere. Added certificates can so make a good chain fail to be found;
//! they cannot make a bad one trusted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");

const trust = pdf.trust;
const revocation = @import("revocation.zig");

/// OpenSSL's levels: 2 asks 112 bits of security, such as RSA with 2048 bits,
/// and no SHA-1.
const security_level = 2;
const security_bits = 112;
/// Authorities between the signer and the anchor.
const max_intermediates = 8;
/// Certificates offered as help; any further ones are left out.
const max_help = 2048;

/// Never read: the judge has no state.
var no_state: u8 = 0;

const vtable: trust.Judge.VTable = .{ .name = "pdf_openssl", .judge = run };

pub fn judge() trust.Judge {
    return .{ .ptr = &no_state, .vtable = &vtable };
}

fn run(_: *anyopaque, a: Allocator, request: trust.Request) Allocator.Error!trust.Outcome {
    // So that what is read from the queue afterwards is this call's.
    c.ERR_clear_error();
    defer c.ERR_clear_error();
    const signer = parse(request.certificate) orelse return .{ .chain = .{ .not_checked = .unsupported } };
    defer c.X509_free(signer);
    // Before either path: OpenSSL would only say it found no chain for one.
    if (!sound(signer)) return .{ .chain = untrusted(.rejected) };

    for (request.trusted_certificates, 0..) |der, i| {
        if (std.mem.eql(u8, der, request.certificate)) return .{ .chain = direct(signer, request, i) };
    }
    return chain(a, signer, request);
}

/// The certificate that is exactly `der`, or null.
pub fn parse(der: []const u8) ?*c.X509 {
    const length = std.math.cast(c_long, der.len) orelse return null;
    var next: [*c]const u8 = der.ptr;
    const certificate = c.d2i_X509(null, &next, length) orelse return null;
    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) {
        c.X509_free(certificate);
        return null;
    }
    return certificate;
}

const failed: trust.Chain = .{ .not_checked = .judge_failed };

fn untrusted(why: trust.Distrust) trust.Chain {
    return .{ .untrusted = why };
}

/// The signer's own certificate, which the caller trusts. No chain is built, so
/// what OpenSSL would check is checked here. Its signature is not: nothing
/// rests on it.
fn direct(signer: *c.X509, request: trust.Request, index: usize) trust.Chain {
    const time = std.math.cast(c.time_t, request.time) orelse return failed;
    switch (c.ASN1_TIME_cmp_time_t(c.X509_get0_notBefore(signer), time)) {
        -1, 0 => {},
        1 => return untrusted(.not_yet_valid),
        else => return untrusted(.rejected),
    }
    switch (c.ASN1_TIME_cmp_time_t(c.X509_get0_notAfter(signer), time)) {
        0, 1 => {},
        -1 => return untrusted(.expired),
        else => return untrusted(.rejected),
    }
    const key = c.X509_get0_pubkey(signer) orelse return .{ .not_checked = .unsupported };
    if (c.EVP_PKEY_get_security_bits(key) < security_bits) return untrusted(.too_weak);
    if (!allowedFor(signer, request.purpose)) return untrusted(.wrong_purpose);
    return .{ .trusted = .{ .certificate = index } };
}

/// Whether this certificate alone may be used for `purpose`: its extensions can
/// be read and what they allow includes it (decision 0008). No chain, date or
/// revocation is looked at.
pub fn mayUse(certificate: *c.X509, purpose: trust.Purpose) bool {
    return sound(certificate) and allowedFor(certificate, purpose);
}

/// False for a certificate with extensions that cannot be read, or critical
/// ones that OpenSSL does not handle, and for proxy certificates.
fn sound(certificate: *c.X509) bool {
    const flags = c.X509_get_extension_flags(certificate);
    return flags & (c.EXFLAG_INVALID | c.EXFLAG_CRITICAL | c.EXFLAG_PROXY) == 0;
}

fn only(answer: trust.Chain) trust.Outcome {
    return .{ .chain = answer };
}

/// A chain OpenSSL built and the anchor it ends at. The links are owned.
pub const Built = struct {
    links: [max_intermediates + 2]*c.X509,
    count: usize,
    /// Which of `Request.anchors` the last link is.
    anchor: usize,

    pub fn deinit(self: *Built) void {
        for (self.links[0..self.count]) |link| c.X509_free(link);
        self.count = 0;
    }
};

pub const Build = union(enum) {
    built: Built,
    /// Why there is no trusted chain: the judge's answer.
    refused: trust.Outcome,
};

/// Builds the chain of `signer` to one of `request.anchors`, for `request.time`
/// and `request.purpose`. No revocation is looked at.
pub fn build(a: Allocator, signer: *c.X509, request: trust.Request) Allocator.Error!Build {
    const time = std.math.cast(c.time_t, request.time) orelse return refused(failed);

    var anchors = Certificates.init() orelse return refused(failed);
    defer anchors.deinit();
    // Which of `request.anchors` each is: one that cannot be read is left out.
    var indices: std.ArrayList(usize) = .empty;
    for (request.anchors, 0..) |der, i| {
        const certificate = parse(der) orelse continue;
        if (!anchors.take(certificate)) return refused(failed);
        try indices.append(a, i);
    }

    var help = Certificates.init() orelse return refused(failed);
    defer help.deinit();
    help.limit = request.limit;
    // The caller's first: of two that would do, OpenSSL takes the first.
    if (!addAll(&help, request.certificates[0])) return refused(failed);
    if (!addCarried(&help, request)) return refused(failed);
    for (request.certificates[1..]) |list| if (!addAll(&help, list)) return refused(failed);

    const context = c.X509_STORE_CTX_new() orelse return refused(failed);
    defer c.X509_STORE_CTX_free(context);
    // No store: nothing is trusted but what the next call gives.
    if (c.X509_STORE_CTX_init(context, null, signer, @ptrCast(help.stack)) != 1) return refused(failed);
    c.X509_STORE_CTX_set0_trusted_stack(context, @ptrCast(anchors.stack));
    const parameters = c.X509_STORE_CTX_get0_param(context) orelse return refused(failed);
    // An anchor need not be a root: the caller's trust starts where they say.
    if (c.X509_VERIFY_PARAM_set_flags(parameters, c.X509_V_FLAG_PARTIAL_CHAIN) != 1) return refused(failed);
    c.X509_VERIFY_PARAM_set_auth_level(parameters, security_level);
    c.X509_VERIFY_PARAM_set_time(parameters, time);
    c.X509_VERIFY_PARAM_set_depth(parameters, max_intermediates);

    const result = c.X509_verify_cert(context);
    if (result < 0) return refused(failed);
    const code = c.X509_STORE_CTX_get_error(context);
    if (result != 1) return refused(refusal(code));
    if (code != c.X509_V_OK) return refused(failed);

    const built: *const c.OPENSSL_STACK = @ptrCast(c.X509_STORE_CTX_get0_chain(context) orelse return refused(failed));
    const count = c.OPENSSL_sk_num(built);
    if (count < 1) return refused(failed);
    if (!allowedFor(signer, request.purpose)) return refused(untrusted(.wrong_purpose));

    // Which anchor it ends at. OpenSSL should not succeed without one.
    const top = item(built, count - 1);
    const end = for (indices.items, 0..) |index, at| {
        if (c.X509_cmp(item(@ptrCast(anchors.stack), @intCast(at)), top) == 0) break index;
    } else return refused(failed);

    var out: Built = .{ .links = undefined, .count = 0, .anchor = end };
    if (count > out.links.len) return refused(failed);
    for (0..@intCast(count)) |i| {
        const link = item(built, @intCast(i));
        // The context frees its own; this chain outlives it.
        if (c.X509_up_ref(link) != 1) {
            out.deinit();
            return refused(failed);
        }
        out.links[out.count] = link;
        out.count += 1;
    }
    return .{ .built = out };
}

fn refused(answer: trust.Chain) Build {
    return .{ .refused = only(answer) };
}

fn chain(a: Allocator, signer: *c.X509, request: trust.Request) Allocator.Error!trust.Outcome {
    var found = switch (try build(a, signer, request)) {
        .built => |b| b,
        .refused => |outcome| return outcome,
    };
    defer found.deinit();
    var data: revocation.Data = .{};
    defer data.deinit();
    try data.read(a, request);
    return .{
        .chain = .{ .trusted = .{ .anchor = found.anchor } },
        .revocation = revocation.check(&data, found.links[0..found.count], request),
    };
}

/// What OpenSSL's reason for refusing a chain means.
fn refusal(code: c_int) trust.Chain {
    return switch (code) {
        c.X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT,
        c.X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY,
        c.X509_V_ERR_UNABLE_TO_VERIFY_LEAF_SIGNATURE,
        c.X509_V_ERR_DEPTH_ZERO_SELF_SIGNED_CERT,
        c.X509_V_ERR_SELF_SIGNED_CERT_IN_CHAIN,
        c.X509_V_ERR_CERT_UNTRUSTED,
        => untrusted(.no_anchor),
        c.X509_V_ERR_CERT_HAS_EXPIRED => untrusted(.expired),
        c.X509_V_ERR_CERT_NOT_YET_VALID => untrusted(.not_yet_valid),
        c.X509_V_ERR_INVALID_PURPOSE => untrusted(.wrong_purpose),
        c.X509_V_ERR_INVALID_CA,
        c.X509_V_ERR_INVALID_NON_CA,
        c.X509_V_ERR_KEYUSAGE_NO_CERTSIGN,
        c.X509_V_ERR_PATH_LENGTH_EXCEEDED,
        => untrusted(.not_an_issuer),
        c.X509_V_ERR_CERT_SIGNATURE_FAILURE,
        c.X509_V_ERR_UNABLE_TO_DECRYPT_CERT_SIGNATURE,
        => untrusted(.bad_signature),
        c.X509_V_ERR_EE_KEY_TOO_SMALL,
        c.X509_V_ERR_CA_KEY_TOO_SMALL,
        c.X509_V_ERR_CA_MD_TOO_WEAK,
        => untrusted(.too_weak),
        c.X509_V_ERR_UNSUPPORTED_SIGNATURE_ALGORITHM => .{ .not_checked = .unsupported },
        c.X509_V_ERR_UNSPECIFIED, c.X509_V_ERR_OUT_OF_MEM, c.X509_V_ERR_INVALID_CALL, c.X509_V_ERR_STORE_LOOKUP => failed,
        // Any other reason OpenSSL has refuses the chain all the same.
        else => untrusted(.rejected),
    };
}

/// Extended key usages by number, as OpenSSL does not name them all.
const email_protection = "1.3.6.1.5.5.7.3.4";
const document_signing = "1.3.6.1.5.5.7.3.36";
// Two vendors' usages for signing documents, which real signers' certificates
// have in place of the standard one (decision 0008).
const adobe_documents = "1.2.840.113583.1.1.5";
const microsoft_documents = "1.3.6.1.4.1.311.10.3.12";
const any_usage = "2.5.29.37.0";
const time_stamping = "1.3.6.1.5.5.7.3.8";

/// Whether the certificate may be used for `purpose` (decision 0008). Where it
/// limits its key usage and its extended key usage, both must allow it.
fn allowedFor(certificate: *c.X509, purpose: trust.Purpose) bool {
    const limits_bits = c.X509_get_extension_flags(certificate) & c.EXFLAG_KUSAGE != 0;
    const bits = c.X509_get_key_usage(certificate);
    const signing: u32 = c.KU_DIGITAL_SIGNATURE | c.KU_NON_REPUDIATION;
    if (limits_bits and bits & signing == 0) return false;

    var critical: c_int = 0;
    const found = c.X509_get_ext_d2i(certificate, c.NID_ext_key_usage, &critical, null);
    // -1: there is none. Any other failure: there is one, or more than one, that
    // cannot be read. `sound` has refused those already.
    if (found == null) return purpose == .signer and critical == -1;
    defer c.EXTENDED_KEY_USAGE_free(@ptrCast(@alignCast(found)));
    const usages: *const c.OPENSSL_STACK = @ptrCast(@alignCast(found));
    const count = c.OPENSSL_sk_num(usages);
    switch (purpose) {
        .signer => {
            var i: c_int = 0;
            while (i < count) : (i += 1) {
                for ([_][]const u8{ email_protection, document_signing, adobe_documents, microsoft_documents, any_usage }) |accepted| {
                    if (isUsage(usages, i, accepted)) return true;
                }
            }
            return false;
        },
        // RFC 3161 2.3: critical, and for time stamping only. RFC 5280
        // 4.2.1.12 names the two key usages that go with it.
        .time_stamp => return critical == 1 and count == 1 and isUsage(usages, 0, time_stamping) and
            !(limits_bits and bits & ~signing != 0),
    }
}

fn isUsage(usages: *const c.OPENSSL_STACK, i: c_int, number: []const u8) bool {
    const object: *const c.ASN1_OBJECT = @ptrCast(@alignCast(c.OPENSSL_sk_value(usages, i) orelse return false));
    var text: [64]u8 = undefined;
    const length = c.OBJ_obj2txt(&text, text.len, object, 1);
    if (length <= 0 or length >= text.len) return false;
    return std.mem.eql(u8, text[0..@intCast(length)], number);
}

fn item(stack: *const c.OPENSSL_STACK, i: c_int) *c.X509 {
    return @ptrCast(@alignCast(c.OPENSSL_sk_value(stack, i).?));
}

/// A stack that owns its certificates.
const Certificates = struct {
    stack: *c.OPENSSL_STACK,
    /// If set, only certificates that one of these names are taken.
    limit: ?[]const pdf.verify.CertHash = null,

    fn init() ?Certificates {
        return .{ .stack = c.OPENSSL_sk_new_null() orelse return null };
    }

    fn deinit(self: *Certificates) void {
        var i: c_int = 0;
        while (i < c.OPENSSL_sk_num(self.stack)) : (i += 1) c.X509_free(item(self.stack, i));
        c.OPENSSL_sk_free(self.stack);
    }

    /// Takes over `certificate`, freeing it if that fails.
    fn take(self: *Certificates, certificate: *c.X509) bool {
        if (self.limit) |named| if (!permitted(certificate, named)) {
            c.X509_free(certificate);
            return true;
        };
        if (c.OPENSSL_sk_push(self.stack, certificate) > 0) return true;
        c.X509_free(certificate);
        return false;
    }

    fn full(self: Certificates) bool {
        return c.OPENSSL_sk_num(self.stack) >= max_help;
    }
};

/// Whether a signature's limit names `certificate`.
fn permitted(certificate: *c.X509, named: []const pdf.verify.CertHash) bool {
    const size = c.i2d_X509(certificate, null);
    if (size <= 0) return false;
    var stack_buffer: [4096]u8 = undefined;
    var heap: ?[]u8 = null;
    defer if (heap) |bytes| std.heap.page_allocator.free(bytes);
    const bytes: []u8 = if (@as(usize, @intCast(size)) <= stack_buffer.len) &stack_buffer else bytes: {
        heap = std.heap.page_allocator.alloc(u8, @intCast(size)) catch return false;
        break :bytes heap.?;
    };
    var end: [*c]u8 = bytes.ptr;
    if (c.i2d_X509(certificate, &end) != size) return false;
    for (named) |entry| if (entry.matches(bytes[0..@intCast(size)])) return true;
    return false;
}

/// Adds those of `list` that can be read. False if OpenSSL failed.
fn addAll(help: *Certificates, list: []const []const u8) bool {
    for (list) |der| {
        if (help.full()) break;
        const certificate = parse(der) orelse continue;
        if (!help.take(certificate)) return false;
    }
    return true;
}

/// Adds the certificates a CMS signature value carries. False if OpenSSL failed.
fn addCarried(help: *Certificates, request: trust.Request) bool {
    if (request.format == .x509_rsa_sha1) return true;
    const length = std.math.cast(c_long, request.value.len) orelse return true;
    var next: [*c]const u8 = request.value.ptr;
    const cms = c.d2i_CMS_ContentInfo(null, &next, length) orelse return true;
    defer c.CMS_ContentInfo_free(cms);
    // Null also when there are none.
    const carried: *c.OPENSSL_STACK = @ptrCast(c.CMS_get1_certs(cms) orelse return true);
    defer c.OPENSSL_sk_free(carried);
    var ok = true;
    var i: c_int = 0;
    while (i < c.OPENSSL_sk_num(carried)) : (i += 1) {
        const certificate = item(carried, i);
        if (!ok or help.full()) {
            c.X509_free(certificate);
        } else ok = help.take(certificate);
    }
    return ok;
}
