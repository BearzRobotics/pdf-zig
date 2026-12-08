// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Whether the certificates of a trusted chain were revoked, from CRLs
//! (RFC 5280) and OCSP responses (RFC 6960) that are at hand. **Nothing is
//! fetched.** The rules are those of decision 0008, which err towards "not
//! checked": any authentic revocation counts, while "not revoked" needs data
//! that is current, complete, strongly signed and from someone entitled to
//! speak for the issuer.
//!
//! OpenSSL's own CRL checking is not used: it knows no OCSP, and cannot say
//! that a certificate was revoked after the time checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");
const openssl = @import("openssl.zig");

const trust = pdf.trust;
const element = openssl.element;

/// CRLs, and OCSP responses, read; any further ones are left out.
const max_each = 1024;
const security_bits = 112;
/// `adbe-revocationInfoArchival`.
const archival_attribute = "1.2.840.113583.1.1.8";
const ocsp_signing = "1.3.6.1.5.5.7.3.9";

/// The revocation data at hand, parsed.
pub const Data = struct {
    crls: std.ArrayList(*c.X509_CRL) = .empty,
    responses: std.ArrayList(*c.OCSP_BASICRESP) = .empty,

    pub fn deinit(self: *Data) void {
        for (self.crls.items) |crl| c.X509_CRL_free(crl);
        for (self.responses.items) |response| c.OCSP_BASICRESP_free(response);
    }

    /// The caller's, the file's, and what the signature value carries. What
    /// cannot be read is left out.
    pub fn read(self: *Data, a: Allocator, request: trust.Request) Allocator.Error!void {
        for (request.crls) |list| for (list) |der| try self.addCrl(a, der);
        for (request.ocsps) |list| for (list) |der| try self.addResponse(a, der);
        if (request.format != .x509_rsa_sha1) try self.addCarried(a, request.value);
    }

    fn addCrl(self: *Data, a: Allocator, der: []const u8) Allocator.Error!void {
        if (self.crls.items.len >= max_each) return;
        try self.crls.ensureUnusedCapacity(a, 1);
        const length = std.math.cast(c_long, der.len) orelse return;
        var next: [*c]const u8 = der.ptr;
        const crl = c.d2i_X509_CRL(null, &next, length) orelse return;
        if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) return c.X509_CRL_free(crl);
        self.crls.appendAssumeCapacity(crl);
    }

    /// A whole `OCSPResponse`, as a `DSS` and the archival attribute hold them.
    fn addResponse(self: *Data, a: Allocator, der: []const u8) Allocator.Error!void {
        if (self.responses.items.len >= max_each) return;
        try self.responses.ensureUnusedCapacity(a, 1);
        const length = std.math.cast(c_long, der.len) orelse return;
        var next: [*c]const u8 = der.ptr;
        const response = c.d2i_OCSP_RESPONSE(null, &next, length) orelse return;
        defer c.OCSP_RESPONSE_free(response);
        if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) return;
        if (c.OCSP_response_status(response) != c.OCSP_RESPONSE_STATUS_SUCCESSFUL) return;
        self.responses.appendAssumeCapacity(c.OCSP_response_get1_basic(response) orelse return);
    }

    fn addCarried(self: *Data, a: Allocator, value: []const u8) Allocator.Error!void {
        const length = std.math.cast(c_long, value.len) orelse return;
        var next: [*c]const u8 = value.ptr;
        const cms = c.d2i_CMS_ContentInfo(null, &next, length) orelse return;
        defer c.CMS_ContentInfo_free(cms);

        // Null also when there are none.
        if (c.CMS_get1_crls(cms)) |found| {
            const stack: *c.OPENSSL_STACK = @ptrCast(found);
            defer c.OPENSSL_sk_free(stack);
            var kept = true;
            var i: c_int = 0;
            while (i < c.OPENSSL_sk_num(stack)) : (i += 1) {
                const crl: *c.X509_CRL = @ptrCast(@alignCast(c.OPENSSL_sk_value(stack, i).?));
                if (kept and self.crls.items.len < max_each) {
                    self.crls.append(a, crl) catch {
                        kept = false;
                        c.X509_CRL_free(crl);
                    };
                } else c.X509_CRL_free(crl);
            }
            if (!kept) return error.OutOfMemory;
        }

        const signers: ?*const c.OPENSSL_STACK = @ptrCast(c.CMS_get0_SignerInfos(cms));
        if (signers == null or c.OPENSSL_sk_num(signers) != 1) return;
        const info: *c.CMS_SignerInfo = @ptrCast(@alignCast(c.OPENSSL_sk_value(signers, 0).?));
        const name = c.OBJ_txt2obj(archival_attribute, 1) orelse return;
        defer c.ASN1_OBJECT_free(name);
        const at = c.CMS_signed_get_attr_by_OBJ(info, name, -1);
        if (at < 0) return;
        const attribute = c.CMS_signed_get_attr(info, at) orelse return;
        const held = c.X509_ATTRIBUTE_get0_type(attribute, 0) orelse return;
        if (c.ASN1_TYPE_get(held) != c.V_ASN1_SEQUENCE) return;
        const sequence: *const c.ASN1_STRING = @ptrCast(held.*.value.asn1_string);
        const size: usize = @intCast(@max(c.ASN1_STRING_length(sequence), 0));
        try self.addArchive(a, c.ASN1_STRING_get0_data(sequence)[0..size]);
    }

    /// `RevocationInfoArchival ::= SEQUENCE { crl [0] SEQUENCE OF CRL OPTIONAL,
    /// ocsp [1] SEQUENCE OF OCSPResponse OPTIONAL, ... }`, with explicit tags.
    fn addArchive(self: *Data, a: Allocator, bytes: []const u8) Allocator.Error!void {
        const outer = element(bytes) orelse return;
        if (outer.tag != 0x30) return;
        var fields = outer.contents;
        while (element(fields)) |field| : (fields = field.rest) {
            if (field.tag != 0xa0 and field.tag != 0xa1) continue;
            const list = element(field.contents) orelse continue;
            if (list.tag != 0x30) continue;
            var entries = list.contents;
            while (element(entries)) |entry| : (entries = entry.rest) {
                if (field.tag == 0xa0) try self.addCrl(a, entry.whole) else try self.addResponse(a, entry.whole);
            }
        }
    }
};

/// What the data says about one certificate.
const Status = struct {
    /// The earliest revocation that counts at the time checked.
    revoked: ?struct { at: i64, any_date: bool } = null,
    /// The earliest that came after the time that matters.
    later: ?i64 = null,
    /// The newest `thisUpdate` of the data that can say "not revoked".
    good: ?i64 = null,

    fn addRevocation(self: *Status, at: i64, any_date: bool, matters: i64) void {
        if (any_date or at <= matters) {
            const was = self.revoked orelse {
                self.revoked = .{ .at = at, .any_date = any_date };
                return;
            };
            self.revoked = .{ .at = @min(was.at, at), .any_date = was.any_date or any_date };
        } else self.later = @min(at, self.later orelse at);
    }

    fn addGood(self: *Status, this_update: i64) void {
        self.good = @max(this_update, self.good orelse this_update);
    }
};

/// One certificate asked about, and who issued it.
const Subject = struct {
    certificate: *c.X509,
    issuer: *c.X509,
    /// It is the certificate that signed a time stamp.
    time_stamp_authority: bool,

    /// Whether a revocation for `reason` (-1 for none given) voids what the
    /// certificate did whenever it is dated.
    fn anyDate(self: Subject, reason: c_long) bool {
        // RFC 3161 4: earlier time stamps survive only these.
        if (self.time_stamp_authority) return reason != c.OCSP_REVOKED_STATUS_UNSPECIFIED and
            reason != c.OCSP_REVOKED_STATUS_AFFILIATIONCHANGED and
            reason != c.OCSP_REVOKED_STATUS_SUPERSEDED and
            reason != c.OCSP_REVOKED_STATUS_CESSATIONOFOPERATION;
        return compromised(reason);
    }
};

/// The time that a revocation's date is held against.
fn mattersAt(request: trust.Request) i64 {
    return request.stamped orelse request.time;
}

/// The answer for a chain, from the signer to the anchor.
pub fn check(data: *Data, chain: []const *c.X509, request: trust.Request) trust.Revocation {
    // The anchor is the caller's word. With nothing below it, nothing was asked.
    if (chain.len < 2) return .not_checked;
    var revoked: ?i64 = null;
    var any_date = false;
    var later: ?i64 = null;
    var as_of: ?i64 = null;
    var unanswered = false;
    for (chain[0 .. chain.len - 1], chain[1..], 0..) |certificate, issuer, i| {
        var status: Status = .{};
        const about_whom: Subject = .{
            .certificate = certificate,
            .issuer = issuer,
            .time_stamp_authority = i == 0 and request.purpose == .time_stamp,
        };
        const expires = openssl.secondsSince1970(c.X509_get0_notAfter(certificate)) orelse return .not_checked;
        for (data.crls.items) |crl| readCrl(&status, crl, about_whom, expires, request);
        for (data.responses.items) |response| readResponse(&status, response, about_whom, expires, request);
        if (status.revoked) |found| {
            revoked = @min(found.at, revoked orelse found.at);
            any_date = any_date or found.any_date;
            continue;
        }
        if (status.later) |at| {
            later = @min(at, later orelse at);
        } else if (status.good) |this_update| {
            as_of = @min(this_update, as_of orelse this_update);
        } else unanswered = true;
    }
    if (revoked) |at| return .{ .revoked = .{ .at = at, .any_date = any_date } };
    if (unanswered) return .not_checked;
    if (later) |at| return .{ .revoked_later = .{ .at = at } };
    return .{ .not_revoked = .{ .as_of = as_of orelse return .not_checked } };
}

/// Whether data dated `this_update` to `next_update` can say that a
/// certificate that expires at `expires` is not revoked.
fn current(this_update: i64, next_update: ?i64, expires: i64, request: trust.Request) bool {
    if (this_update > request.now) return false;
    // Issuers may stop listing a certificate once it has expired.
    if (this_update > expires) return false;
    if (next_update) |until| return request.time < until;
    return this_update >= request.time;
}

fn readCrl(status: *Status, crl: *c.X509_CRL, subject: Subject, expires: i64, request: trust.Request) void {
    const certificate = subject.certificate;
    const issuer = subject.issuer;
    if (!crlFrom(crl, issuer)) return;
    const key = c.X509_get0_pubkey(issuer) orelse return;

    var entry: ?*c.X509_REVOKED = null;
    // 2: the entry takes a certificate off a list, which says nothing here.
    switch (c.X509_CRL_get0_by_cert(crl, @ptrCast(&entry), certificate)) {
        1 => {
            const found = entry orelse return;
            var at = openssl.secondsSince1970(c.X509_REVOKED_get0_revocationDate(found)) orelse mattersAt(request);
            if (invalidityDate(found)) |since| at = @min(at, since);
            return status.addRevocation(at, subject.anyDate(reasonOf(found)), mattersAt(request));
        },
        0 => {},
        else => return,
    }

    // Not listed: whether that means anything.
    if (c.X509_CRL_get_ext_by_critical(crl, 1, -1) >= 0) return;
    if (c.X509_CRL_get_ext_by_NID(crl, c.NID_delta_crl, -1) >= 0) return;
    if (c.X509_CRL_get_ext_by_NID(crl, c.NID_issuing_distribution_point, -1) >= 0) return;
    var signature_algorithm: ?*const c.X509_ALGOR = null;
    c.X509_CRL_get0_signature(crl, null, @ptrCast(&signature_algorithm));
    if (!strong(@constCast(signature_algorithm orelse return), key)) return;
    const this_update = openssl.secondsSince1970(c.X509_CRL_get0_lastUpdate(crl)) orelse return;
    // Without `nextUpdate` there is no telling how long it holds.
    const next_update = openssl.secondsSince1970(c.X509_CRL_get0_nextUpdate(crl) orelse return) orelse return;
    if (current(this_update, next_update, expires, request)) status.addGood(this_update);
}

/// Whether `issuer` issued and signed `crl`, and may sign lists.
fn crlFrom(crl: *c.X509_CRL, issuer: *c.X509) bool {
    if (c.X509_NAME_cmp(c.X509_CRL_get_issuer(crl), c.X509_get_subject_name(issuer)) != 0) return false;
    if (c.X509_get_extension_flags(issuer) & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(issuer) & c.KU_CRL_SIGN == 0) return false;
    const key = c.X509_get0_pubkey(issuer) orelse return false;
    return c.X509_CRL_verify(crl, key) == 1;
}

/// Whether `crl` is signed by the issuer of a certificate of `chain` (the
/// signer first, the anchor last): data that can speak for it.
pub fn crlSpeaks(crl: *c.X509_CRL, chain: []const *c.X509) bool {
    if (chain.len < 2) return false;
    for (chain[1..]) |issuer| if (crlFrom(crl, issuer)) return true;
    return false;
}

/// Whether `response` answers about a certificate of `chain` and is signed by
/// someone entitled to speak for its issuer.
pub fn responseSpeaks(response: *c.OCSP_BASICRESP, chain: []const *c.X509) bool {
    if (chain.len < 2) return false;
    for (chain[0 .. chain.len - 1], chain[1..]) |certificate, issuer| {
        var i: c_int = 0;
        while (i < c.OCSP_resp_count(response)) : (i += 1) {
            const single = c.OCSP_resp_get0(response, i) orelse continue;
            if (about(single, certificate, issuer) and speaker(response, issuer) != null) return true;
        }
    }
    return false;
}

fn reasonOf(entry: *c.X509_REVOKED) c_long {
    const found = c.X509_REVOKED_get_ext_d2i(entry, c.NID_crl_reason, null, null) orelse return -1;
    const value: *c.ASN1_ENUMERATED = @ptrCast(@alignCast(found));
    defer c.ASN1_ENUMERATED_free(value);
    return c.ASN1_ENUMERATED_get(value);
}

fn invalidityDate(entry: *c.X509_REVOKED) ?i64 {
    const found = c.X509_REVOKED_get_ext_d2i(entry, c.NID_invalidity_date, null, null) orelse return null;
    const value: *c.ASN1_GENERALIZEDTIME = @ptrCast(@alignCast(found));
    defer c.ASN1_GENERALIZEDTIME_free(value);
    return openssl.secondsSince1970(@ptrCast(value));
}

/// Reasons that say a key was in the wrong hands, from a time that may be
/// earlier than the one recorded (RFC 5280 5.3.1).
fn compromised(reason: c_long) bool {
    return reason == c.OCSP_REVOKED_STATUS_KEYCOMPROMISE or reason == c.OCSP_REVOKED_STATUS_CACOMPROMISE or
        // `aACompromise`.
        reason == 10;
}

fn readResponse(status: *Status, response: *c.OCSP_BASICRESP, subject: Subject, expires: i64, request: trust.Request) void {
    const certificate = subject.certificate;
    const issuer = subject.issuer;
    // Who signed is looked into only for a response about this certificate.
    var signed: ?bool = null;
    var i: c_int = 0;
    while (i < c.OCSP_resp_count(response)) : (i += 1) {
        const single = c.OCSP_resp_get0(response, i) orelse continue;
        if (!about(single, certificate, issuer)) continue;
        if (signed == null) signed = speaker(response, issuer);
        const strongly = signed orelse return;

        var reason: c_int = -1;
        var revoked_at: ?*c.ASN1_GENERALIZEDTIME = null;
        var this_time: ?*c.ASN1_GENERALIZEDTIME = null;
        var next_time: ?*c.ASN1_GENERALIZEDTIME = null;
        const answer = c.OCSP_single_get0_status(single, &reason, @ptrCast(&revoked_at), @ptrCast(&this_time), @ptrCast(&next_time));
        if (answer == c.V_OCSP_CERTSTATUS_REVOKED) {
            const at = openssl.secondsSince1970(@ptrCast(revoked_at)) orelse mattersAt(request);
            status.addRevocation(at, subject.anyDate(reason), mattersAt(request));
            continue;
        }
        if (answer != c.V_OCSP_CERTSTATUS_GOOD or !strongly) continue;
        if (c.OCSP_BASICRESP_get_ext_by_critical(response, 1, -1) >= 0) continue;
        if (c.OCSP_SINGLERESP_get_ext_by_critical(single, 1, -1) >= 0) continue;
        const this_update = openssl.secondsSince1970(@ptrCast(this_time)) orelse continue;
        var next_update: ?i64 = null;
        if (next_time) |until| next_update = openssl.secondsSince1970(@ptrCast(until)) orelse continue;
        if (current(this_update, next_update, expires, request)) status.addGood(this_update);
    }
}

/// Whether a single response names `certificate` of `issuer`: by serial number
/// and digests of the issuer's name and key.
fn about(single: *c.OCSP_SINGLERESP, certificate: *c.X509, issuer: *c.X509) bool {
    const theirs: *c.OCSP_CERTID = @constCast(c.OCSP_SINGLERESP_get0_id(single) orelse return false);
    var algorithm: ?*c.ASN1_OBJECT = null;
    if (c.OCSP_id_get0_info(null, @ptrCast(&algorithm), null, null, theirs) != 1) return false;
    const name = c.OBJ_nid2sn(c.OBJ_obj2nid(algorithm)) orelse return false;
    // The digest only names the certificate, so SHA-1, which is usual, serves.
    const method = c.EVP_MD_fetch(null, name, null) orelse return false;
    defer c.EVP_MD_free(method);
    const ours = c.OCSP_cert_to_id(method, certificate, issuer) orelse return false;
    defer c.OCSP_CERTID_free(ours);
    return c.OCSP_id_cmp(ours, theirs) == 0;
}

/// Whether `response` is signed by someone entitled to answer for `issuer`:
/// null if not, else whether strongly enough to say "good".
fn speaker(response: *c.OCSP_BASICRESP, issuer: *c.X509) ?bool {
    if (signedBy(response, issuer)) return strongResponse(response, issuer);
    const carried: *const c.OPENSSL_STACK = @ptrCast(c.OCSP_resp_get0_certs(response) orelse return null);
    const produced = openssl.secondsSince1970(@ptrCast(c.OCSP_resp_get0_produced_at(response))) orelse return null;
    var i: c_int = 0;
    while (i < @min(c.OPENSSL_sk_num(carried), 8)) : (i += 1) {
        const delegate: *c.X509 = @ptrCast(@alignCast(c.OPENSSL_sk_value(carried, i) orelse continue));
        if (!delegated(delegate, issuer, produced) or !signedBy(response, delegate)) continue;
        return strongResponse(response, delegate) and strongCertificate(delegate);
    }
    return null;
}

/// Whether `signer` is the one the response names, and signed it. OpenSSL is
/// asked for nothing else: what `signer` may do is decided here.
fn signedBy(response: *c.OCSP_BASICRESP, signer: *c.X509) bool {
    const only = c.OPENSSL_sk_new_null() orelse return false;
    defer c.OPENSSL_sk_free(only);
    if (c.OPENSSL_sk_push(only, signer) <= 0) return false;
    return c.OCSP_basic_verify(response, @ptrCast(only), null, c.OCSP_NOINTERN | c.OCSP_NOVERIFY) == 1;
}

/// Whether `issuer` has allowed `delegate` to answer for it (RFC 6960 4.2.2.2).
fn delegated(delegate: *c.X509, issuer: *c.X509, produced: i64) bool {
    const flags = c.X509_get_extension_flags(delegate);
    if (flags & (c.EXFLAG_INVALID | c.EXFLAG_CRITICAL | c.EXFLAG_PROXY) != 0) return false;
    if (c.X509_NAME_cmp(c.X509_get_issuer_name(delegate), c.X509_get_subject_name(issuer)) != 0) return false;
    const key = c.X509_get0_pubkey(issuer) orelse return false;
    if (c.X509_verify(delegate, key) != 1) return false;
    const from = openssl.secondsSince1970(c.X509_get0_notBefore(delegate)) orelse return false;
    const until = openssl.secondsSince1970(c.X509_get0_notAfter(delegate)) orelse return false;
    if (produced < from or produced > until) return false;
    const signing: u32 = c.KU_DIGITAL_SIGNATURE | c.KU_NON_REPUDIATION;
    if (flags & c.EXFLAG_KUSAGE != 0 and c.X509_get_key_usage(delegate) & signing == 0) return false;
    // OpenSSL's flag for it: unlike "any", it must be named.
    return flags & c.EXFLAG_XKUSAGE != 0 and c.X509_get_extended_key_usage(delegate) & c.XKU_OCSP_SIGN != 0;
}

fn strongResponse(response: *c.OCSP_BASICRESP, signer: *c.X509) bool {
    const algorithm = c.OCSP_resp_get0_tbs_sigalg(response) orelse return false;
    return strong(@ptrCast(@constCast(algorithm)), c.X509_get0_pubkey(signer) orelse return false);
}

fn strongCertificate(certificate: *c.X509) bool {
    var bits: c_int = 0;
    if (c.X509_get_signature_info(certificate, null, null, &bits, null) != 1) return false;
    return bits >= security_bits;
}

/// Whether a signature with `algorithm` under `key` meets level 2.
fn strong(algorithm: *c.X509_ALGOR, key: *c.EVP_PKEY) bool {
    if (c.EVP_PKEY_get_security_bits(key) < security_bits) return false;
    const nid = openssl.algorithmNid(algorithm);
    if (nid == c.NID_rsassaPss) {
        const inside = openssl.pssDigests(algorithm) orelse return false;
        for (inside) |digest| if (!strongDigest(digest)) return false;
        return true;
    }
    if (nid == c.NID_ED25519 or nid == c.NID_ED448) return true;
    var digest: c_int = 0;
    if (c.OBJ_find_sigid_algs(nid, &digest, null) != 1) return false;
    return strongDigest(openssl.digestOf(digest));
}

fn strongDigest(digest: pdf.verify.Digest) bool {
    return switch (digest) {
        .sha224, .sha256, .sha384, .sha512, .sha3_256, .sha3_384, .sha3_512 => true,
        .md5, .sha1, .ripemd160, .other => false,
    };
}
