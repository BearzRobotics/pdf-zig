// SPDX-License-Identifier: LGPL-2.0-or-later
//! What revocation data a signature's chain needs, for a program to fetch
//! (decision 0017, step A). **pdf-zig fetches nothing.**
//!
//! `needed` builds the same chain the judge does and lists, for every certificate
//! below its anchor, the places that speak for its revocation: the OCSP responders
//! and CRL distribution points the certificate names, with a ready OCSP request for
//! each responder. **The URLs come from an untrusted certificate.** A program that
//! opens them should refuse addresses on its own machine and network, follow few
//! redirects, and bound the time and the size of the answer.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");
const judge = @import("judge.zig");
const revocation = @import("revocation.zig");

const trust = pdf.trust;

/// Most URLs of each kind taken from one certificate, and the longest.
pub const max_urls = 8;
pub const max_url_bytes = 2048;

pub const Source = enum {
    /// POST `request` to `url` as `application/ocsp-request` (RFC 6960 A.1).
    ocsp,
    /// GET `url`: a DER CRL (RFC 5280 4.2.1.13).
    crl,
};

pub const Item = struct {
    /// The certificate this is about: an index of `Needed.chain`.
    certificate: usize,
    source: Source,
    /// An `http` or `https` URL, from the certificate.
    url: []const u8,
    /// For `.ocsp`: the DER `OCSPRequest`, for the certificate and its issuer, with no nonce
    /// (so that a responder may answer from a cache). Empty for `.crl`.
    request: []const u8,
};

pub const Needed = struct {
    /// The chain, DER, the signer's certificate first and the anchor last. The anchor's
    /// own revocation is not asked about.
    chain: []const []const u8,
    items: []const Item,
    /// How many URLs were left out: of another scheme, too long, with odd characters, or
    /// more than `max_urls` of a kind.
    left_out: usize,
};

pub const Answer = union(enum) {
    needed: Needed,
    /// No trusted chain was found; why, as the judge says.
    no_chain: trust.Outcome,
};

/// What data `request.certificate`'s chain needs. Allocate from an arena. The request is
/// the judge's (`trust.requestFor` makes it for a signature of a document).
pub fn needed(a: Allocator, request: trust.Request) Allocator.Error!Answer {
    c.ERR_clear_error();
    defer c.ERR_clear_error();
    const signer = judge.parse(request.certificate) orelse return .{ .no_chain = .{ .chain = .{ .not_checked = .unsupported } } };
    defer c.X509_free(signer);
    var found = switch (try judge.build(a, signer, request)) {
        .built => |b| b,
        .refused => |outcome| return .{ .no_chain = outcome },
    };
    defer found.deinit();

    const chain = try a.alloc([]const u8, found.count);
    for (found.links[0..found.count], chain) |link, *der| der.* = try encode(a, link) orelse return .{ .no_chain = .{ .chain = .{ .not_checked = .judge_failed } } };

    var items: std.ArrayList(Item) = .empty;
    var left_out: usize = 0;
    // The last link is the anchor.
    for (0..found.count -| 1) |i| {
        const link = found.links[i];
        const issuer = found.links[i + 1];
        var taken: usize = 0;
        if (c.X509_get1_ocsp(link)) |urls| {
            defer c.X509_email_free(urls);
            var k: c_int = 0;
            while (k < c.OPENSSL_sk_num(@ptrCast(urls))) : (k += 1) {
                const text: [*:0]const u8 = @ptrCast(c.OPENSSL_sk_value(@ptrCast(urls), k) orelse continue);
                const url = std.mem.span(text);
                if (taken >= max_urls or !usable(url)) {
                    left_out += 1;
                    continue;
                }
                const body = try ocspRequest(a, link, issuer) orelse {
                    left_out += 1;
                    continue;
                };
                taken += 1;
                try items.append(a, .{ .certificate = i, .source = .ocsp, .url = try a.dupe(u8, url), .request = body });
            }
        }
        taken = 0;
        if (c.X509_get_ext_d2i(link, c.NID_crl_distribution_points, null, null)) |found_points| {
            const points: *c.struct_stack_st_DIST_POINT = @ptrCast(@alignCast(found_points));
            defer c.CRL_DIST_POINTS_free(points);
            const stack: *const c.OPENSSL_STACK = @ptrCast(points);
            var k: c_int = 0;
            while (k < c.OPENSSL_sk_num(stack)) : (k += 1) {
                const point: *c.DIST_POINT = @ptrCast(@alignCast(c.OPENSSL_sk_value(stack, k) orelse continue));
                if (point.distpoint == null) continue;
                const name: *c.DIST_POINT_NAME = @ptrCast(point.distpoint);
                if (name.type != 0) continue;
                const names: *const c.OPENSSL_STACK = @ptrCast(name.name.fullname orelse continue);
                var m: c_int = 0;
                while (m < c.OPENSSL_sk_num(names)) : (m += 1) {
                    const general: *c.GENERAL_NAME = @ptrCast(@alignCast(c.OPENSSL_sk_value(names, m) orelse continue));
                    if (general.type != c.GEN_URI) continue;
                    const text = general.d.uniformResourceIdentifier;
                    const length = c.ASN1_STRING_length(@ptrCast(text));
                    const data = c.ASN1_STRING_get0_data(@ptrCast(text)) orelse continue;
                    if (length < 0) continue;
                    const url = data[0..@intCast(length)];
                    if (taken >= max_urls or !usable(url)) {
                        left_out += 1;
                        continue;
                    }
                    taken += 1;
                    try items.append(a, .{ .certificate = i, .source = .crl, .url = try a.dupe(u8, url), .request = "" });
                }
            }
        }
    }
    return .{ .needed = .{ .chain = chain, .items = items.items, .left_out = left_out } };
}

/// Whether a program may be offered `url`: `http` or `https`, short, and of plain printable
/// ASCII without spaces (so that no header or line can be added through it).
fn usable(url: []const u8) bool {
    if (url.len > max_url_bytes) return false;
    const http = std.ascii.startsWithIgnoreCase(url, "http://");
    if (!http and !std.ascii.startsWithIgnoreCase(url, "https://")) return false;
    const rest = url[if (http) 7 else 8..];
    if (rest.len == 0 or rest[0] == '/') return false;
    for (url) |ch| if (ch <= 0x20 or ch >= 0x7f) return false;
    return true;
}

fn encode(a: Allocator, certificate: *c.X509) Allocator.Error!?[]const u8 {
    const size = c.i2d_X509(certificate, null);
    if (size <= 0) return null;
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    if (c.i2d_X509(certificate, &end) != size) return null;
    return out;
}

/// The DER `OCSPRequest` for `certificate`, whose issuer is `issuer`.
fn ocspRequest(a: Allocator, certificate: *c.X509, issuer: *c.X509) Allocator.Error!?[]const u8 {
    const id = c.OCSP_cert_to_id(null, certificate, issuer) orelse return null;
    const request = c.OCSP_REQUEST_new() orelse {
        c.OCSP_CERTID_free(id);
        return null;
    };
    defer c.OCSP_REQUEST_free(request);
    // On success the request owns the id.
    if (c.OCSP_request_add0_id(request, id) == null) {
        c.OCSP_CERTID_free(id);
        return null;
    }
    const size = c.i2d_OCSP_REQUEST(request, null);
    if (size <= 0) return null;
    const out = try a.alloc(u8, @intCast(size));
    var end: [*c]u8 = out.ptr;
    if (c.i2d_OCSP_REQUEST(request, &end) != size) return null;
    return out;
}

// ---- adding ------------------------------------------------------------------------------------------

/// What a program fetched, DER: certificates, CRLs, and whole `OCSPResponse`s.
pub const Given = struct {
    certificates: []const []const u8 = &.{},
    crls: []const []const u8 = &.{},
    ocsps: []const []const u8 = &.{},
};

pub const Options = struct {
    /// Also write a `VRI` entry for the signature (ETSI EN 319 142-1, 5.4.2.3), keyed
    /// by the SHA-1 of the signature's `/Contents`.
    vri: bool = false,
};

pub const Kind = enum { certificate, crl, ocsp };

pub const Why = enum {
    /// Not DER of what it should be (or with bytes after it, or an OCSP response
    /// whose status is not `successful`).
    unreadable,
    /// A list or a response that no certificate of the chain's issuers signed, or
    /// is not about a certificate of the chain.
    not_for_chain,
};

pub const Refused = struct { kind: Kind, index: usize, why: Why };

pub const Result = union(enum) {
    /// The file and the update was written. Items left out are listed; the rest were
    /// added to the store or were in it already.
    written: []const Refused,
    /// Nothing was written: there is no trusted chain to say what data is for.
    no_chain: trust.Outcome,
};

/// Writes the file of `doc` with what is in `given` added to its Document Security Store
/// (`pdf.dss.add`), but only what **speaks for the chain** of `request` (the judge's own
/// question for a signature, `trust.requestFor`): certificates that are certificates, CRLs
/// signed by an issuer in the chain, and OCSP responses signed by one entitled to answer for
/// it, about a certificate of the chain. The rest is refused and listed. Whether the data is
/// current is not looked at: a program that wants what is current asks `needed` and
/// fetches it. `a` holds the result (an arena); `gpa` the work.
pub fn add(
    gpa: Allocator,
    a: Allocator,
    doc: *pdf.Document,
    request: trust.Request,
    given: Given,
    options: Options,
    w: *std.Io.Writer,
) pdf.dss.AddError!Result {
    c.ERR_clear_error();
    defer c.ERR_clear_error();
    const signer = judge.parse(request.certificate) orelse return .{ .no_chain = .{ .chain = .{ .not_checked = .unsupported } } };
    defer c.X509_free(signer);
    var found = switch (try judge.build(a, signer, request)) {
        .built => |b| b,
        .refused => |outcome| return .{ .no_chain = outcome },
    };
    defer found.deinit();
    const chain = found.links[0..found.count];

    var refused: std.ArrayList(Refused) = .empty;
    var certificates: std.ArrayList([]const u8) = .empty;
    var crls: std.ArrayList([]const u8) = .empty;
    var ocsps: std.ArrayList([]const u8) = .empty;
    for (given.certificates, 0..) |der, i| {
        if (readCertificate(der)) |parsed| {
            c.X509_free(parsed);
            try certificates.append(a, der);
        } else try refused.append(a, .{ .kind = .certificate, .index = i, .why = .unreadable });
    }
    for (given.crls, 0..) |der, i| {
        const crl = readCrl(der) orelse {
            try refused.append(a, .{ .kind = .crl, .index = i, .why = .unreadable });
            continue;
        };
        defer c.X509_CRL_free(crl);
        if (revocation.crlSpeaks(crl, chain)) {
            try crls.append(a, der);
        } else try refused.append(a, .{ .kind = .crl, .index = i, .why = .not_for_chain });
    }
    for (given.ocsps, 0..) |der, i| {
        const basic = readResponse(der) orelse {
            try refused.append(a, .{ .kind = .ocsp, .index = i, .why = .unreadable });
            continue;
        };
        defer c.OCSP_BASICRESP_free(basic);
        if (revocation.responseSpeaks(basic, chain)) {
            try ocsps.append(a, der);
        } else try refused.append(a, .{ .kind = .ocsp, .index = i, .why = .not_for_chain });
    }
    try pdf.dss.add(gpa, doc, .{
        .certificates = certificates.items,
        .crls = crls.items,
        .ocsps = ocsps.items,
        .vri_for = if (options.vri) request.value else null,
    }, w);
    return .{ .written = refused.items };
}

fn readCertificate(der: []const u8) ?*c.X509 {
    return judge.parse(der);
}

fn readCrl(der: []const u8) ?*c.X509_CRL {
    const length = std.math.cast(c_long, der.len) orelse return null;
    var next: [*c]const u8 = der.ptr;
    const crl = c.d2i_X509_CRL(null, &next, length) orelse return null;
    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) {
        c.X509_CRL_free(crl);
        return null;
    }
    return crl;
}

/// The basic response inside a whole, successful `OCSPResponse`.
fn readResponse(der: []const u8) ?*c.OCSP_BASICRESP {
    const length = std.math.cast(c_long, der.len) orelse return null;
    var next: [*c]const u8 = der.ptr;
    const response = c.d2i_OCSP_RESPONSE(null, &next, length) orelse return null;
    defer c.OCSP_RESPONSE_free(response);
    if (@intFromPtr(next) - @intFromPtr(der.ptr) != der.len) return null;
    if (c.OCSP_response_status(response) != c.OCSP_RESPONSE_STATUS_SUCCESSFUL) return null;
    return c.OCSP_response_get1_basic(response);
}
