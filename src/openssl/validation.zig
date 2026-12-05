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
