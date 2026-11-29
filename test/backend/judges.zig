// SPDX-License-Identifier: LGPL-2.0-or-later
//! What every judge of trust must answer about certificate chains and
//! revocation, on the throwaway certificates and data made by
//! `make_trust_fixtures.py`. A backend's tests call `run`, `revocation`,
//! `signed` and `hostile`.
//!
//! As in `conformance.zig`, a backend that lacks something would need its own
//! expectations, never fewer cases.

const std = @import("std");
const pdf = @import("pdf");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const trust = pdf.trust;
const verify = pdf.verify;
const signature = pdf.signature;

/// 2030-01-01, when the certificates that are not about dates are all valid.
const now = 1893456000;
const in_2019 = 1546300800;
const in_2022 = 1640995200;
const in_2036 = 2082758400;
const in_2041 = 2240611200;

fn der(comptime name: []const u8) []const u8 {
    return @embedFile("trust/" ++ name ++ ".der");
}

fn ders(comptime names: []const []const u8) []const []const u8 {
    comptime {
        var out: [names.len][]const u8 = undefined;
        for (names, &out) |name, *slot| slot.* = der(name);
        const all = out;
        return &all;
    }
}

const Expected = union(enum) {
    /// Trusted at the anchor with this index.
    anchor: usize,
    /// Trusted as the caller's trusted certificate with this index.
    direct: usize,
    untrusted: trust.Distrust,
    unchecked: trust.ChainNotChecked,
};

const Case = struct {
    name: []const u8,
    certificate: []const u8,
    anchors: []const []const u8,
    help: []const []const u8,
    trusted: []const []const u8,
    purpose: trust.Purpose,
    time: i64,
    expected: Expected,
};

const With = struct {
    anchors: []const []const u8 = &.{"root"},
    help: []const []const u8 = &.{"inter"},
    trusted: []const []const u8 = &.{},
    purpose: trust.Purpose = .signer,
    time: i64 = now,
};

fn case(comptime name: []const u8, comptime certificate: []const u8, comptime with: With, expected: Expected) Case {
    return .{
        .name = name,
        .certificate = der(certificate),
        .anchors = ders(with.anchors),
        .help = ders(with.help),
        .trusted = ders(with.trusted),
        .purpose = with.purpose,
        .time = with.time,
        .expected = expected,
    };
}

const at_root: Expected = .{ .anchor = 0 };

fn refused(why: trust.Distrust) Expected {
    return .{ .untrusted = why };
}

/// A signer whose usage is in question, issued by `inter`.
fn usage(comptime certificate: []const u8, expected: Expected) Case {
    return case(certificate, certificate, .{}, expected);
}

fn stamp(comptime certificate: []const u8, expected: Expected) Case {
    return case("time stamp: " ++ certificate, certificate, .{ .purpose = .time_stamp }, expected);
}

const deep = [_][]const u8{ "deep1", "deep2", "deep3", "deep4", "deep5", "deep6", "deep7", "deep8", "deep9" };

const cases = [_]Case{
    // Chains and anchors.
    case("a chain to the second anchor", "leaf", .{ .anchors = &.{ "other_root", "root" } }, .{ .anchor = 1 }),
    case("an elliptic-curve key", "leaf_ec", .{}, at_root),
    case("the authority between is missing", "leaf", .{ .help = &.{} }, refused(.no_anchor)),
    case("another root only", "leaf", .{ .anchors = &.{"other_root"} }, refused(.no_anchor)),
    case("a root offered as help is not trusted", "leaf", .{ .anchors = &.{"other_root"}, .help = &.{ "inter", "root" } }, refused(.no_anchor)),
    case("no anchors", "leaf", .{ .anchors = &.{}, .help = &.{ "inter", "root" } }, refused(.no_anchor)),
    case("an authority as anchor", "leaf", .{ .anchors = &.{"inter"}, .help = &.{} }, at_root),
    case("the signer as anchor", "leaf", .{ .anchors = &.{"leaf"}, .help = &.{} }, at_root),
    case("a self-signed signer as anchor", "self_signed", .{ .anchors = &.{"self_signed"}, .help = &.{} }, at_root),
    case("a self-signed signer, not trusted", "self_signed", .{}, refused(.no_anchor)),

    // Certificates trusted directly.
    case("trusted directly", "self_signed", .{ .anchors = &.{}, .trusted = &.{ "leaf", "self_signed" } }, .{ .direct = 1 }),
    case("trusted directly, though issued by an unknown authority", "leaf", .{ .anchors = &.{}, .help = &.{}, .trusted = &.{"leaf"} }, .{ .direct = 0 }),
    case("a directly trusted authority issues nothing", "leaf", .{ .anchors = &.{}, .trusted = &.{"inter"} }, refused(.no_anchor)),
    case("a directly trusted root issues nothing", "leaf", .{ .anchors = &.{}, .help = &.{ "inter", "root" }, .trusted = &.{"root"} }, refused(.no_anchor)),
    case("trusted directly but expired", "self_expired", .{ .anchors = &.{}, .trusted = &.{"self_expired"} }, refused(.expired)),
    case("trusted directly but not yet valid", "self_signed", .{ .anchors = &.{}, .trusted = &.{"self_signed"}, .time = in_2019 }, refused(.not_yet_valid)),
    case("trusted directly but weak", "self_short", .{ .anchors = &.{}, .trusted = &.{"self_short"} }, refused(.too_weak)),
    case("trusted directly but for web servers", "self_server", .{ .anchors = &.{}, .trusted = &.{"self_server"} }, refused(.wrong_purpose)),
    case("trusted directly but with an unknown critical extension", "unknown_critical", .{ .anchors = &.{}, .trusted = &.{"unknown_critical"} }, refused(.rejected)),

    // Dates.
    case("expired", "leaf_expired", .{}, refused(.expired)),
    case("before it expired", "leaf_expired", .{ .time = in_2022 }, at_root),
    case("not yet valid", "leaf_future", .{}, refused(.not_yet_valid)),
    case("once valid", "leaf_future", .{ .time = in_2036 }, at_root),
    case("after everything expired", "leaf", .{ .time = in_2041 }, refused(.expired)),
    case("an expired authority", "under_expired_inter", .{ .help = &.{"inter_expired"} }, refused(.expired)),
    case("an expired anchor", "under_expired_root", .{ .anchors = &.{"root_expired"}, .help = &.{} }, refused(.expired)),

    // Authorities with extensions that cannot be accepted.
    case("an authority with an unknown critical extension", "under_inter_critical", .{ .help = &.{"inter_critical"} }, refused(.rejected)),
    case("an anchor with an unknown critical extension", "under_root_critical", .{ .anchors = &.{"root_critical"}, .help = &.{} }, refused(.rejected)),
    case("an authority with an extension that cannot be read", "under_inter_unreadable", .{ .help = &.{"inter_unreadable"} }, refused(.no_anchor)),

    // How long a chain may be.
    case("eight authorities between", "under_deep8", .{ .help = &deep }, at_root),
    case("nine authorities between", "under_deep9", .{ .help = &deep }, refused(.rejected)),

    // Who may issue.
    case("issued by a signer", "under_plain", .{ .help = &.{"plain"} }, refused(.not_an_issuer)),
    case("issued by a signer given as anchor", "under_plain", .{ .anchors = &.{"plain"}, .help = &.{} }, refused(.not_an_issuer)),
    case("issued without basic constraints", "under_no_constraints", .{ .help = &.{"no_constraints"} }, refused(.not_an_issuer)),
    case("issued without the right to sign certificates", "under_no_cert_sign", .{ .help = &.{"no_cert_sign"} }, refused(.not_an_issuer)),
    case("more authorities than allowed", "under_inter_below", .{ .help = &.{ "inter", "inter_below" } }, refused(.not_an_issuer)),

    // Weak links.
    case("a weak signer key", "leaf_short", .{}, refused(.too_weak)),
    case("signed with SHA-1", "leaf_sha1", .{}, refused(.too_weak)),
    case("a weak authority key", "under_short_inter", .{ .help = &.{"inter_short"} }, refused(.too_weak)),
    case("a weak anchor key", "under_short_root", .{ .anchors = &.{"root_short"}, .help = &.{} }, refused(.too_weak)),

    // What the signer may be used for.
    usage("usage_none", at_root),
    usage("usage_non_repudiation", at_root),
    usage("usage_document", at_root),
    usage("usage_any", at_root),
    usage("usage_adobe", at_root),
    usage("usage_microsoft", at_root),
    usage("usage_adobe_neighbour", refused(.wrong_purpose)),
    usage("usage_entrust", refused(.wrong_purpose)),
    stamp("usage_adobe", refused(.wrong_purpose)),
    stamp("usage_microsoft", refused(.wrong_purpose)),
    usage("usage_server_and_email", at_root),
    usage("usage_encipher", refused(.wrong_purpose)),
    usage("usage_server", refused(.wrong_purpose)),
    usage("stamper", refused(.wrong_purpose)),
    usage("unknown_critical", refused(.rejected)),
    usage("usage_unreadable", refused(.rejected)),
    stamp("usage_unreadable", refused(.rejected)),
    case("trusted directly with a usage that cannot be read", "self_unreadable", .{ .anchors = &.{}, .trusted = &.{"self_unreadable"} }, refused(.rejected)),

    // Time-stamping authorities.
    stamp("stamper", at_root),
    stamp("stamper_no_usage_bits", at_root),
    stamp("stamper_not_critical", refused(.wrong_purpose)),
    stamp("stamper_and_email", refused(.wrong_purpose)),
    stamp("stamper_no_purpose", refused(.wrong_purpose)),
    stamp("stamper_for_email", refused(.wrong_purpose)),
    stamp("stamper_encipher", refused(.wrong_purpose)),
    stamp("leaf", refused(.wrong_purpose)),
    stamp("usage_any", refused(.wrong_purpose)),
};

fn ask(a: Allocator, judge: trust.Judge, request: trust.Request) !trust.Chain {
    const outcome = try judge.vtable.judge(judge.ptr, a, request);
    // No revocation data was given, and the value carries none.
    try testing.expectEqual(trust.Revocation.not_checked, outcome.revocation);
    return outcome.chain;
}

fn requestFor(certificate: []const u8, anchors: []const []const u8, help: []const []const u8) trust.Request {
    return .{
        .purpose = .signer,
        .certificate = certificate,
        .format = .pkcs7_detached,
        .value = "",
        .anchors = anchors,
        .trusted_certificates = &.{},
        .certificates = .{ help, &.{}, &.{} },
        .crls = .{ &.{}, &.{} },
        .ocsps = .{ &.{}, &.{} },
        .time = now,
        .now = now,
    };
}

fn matches(expected: Expected, chain: trust.Chain) bool {
    return switch (expected) {
        .anchor => |i| std.meta.eql(chain, .{ .trusted = .{ .anchor = i } }),
        .direct => |i| std.meta.eql(chain, .{ .trusted = .{ .certificate = i } }),
        .untrusted => |why| std.meta.eql(chain, .{ .untrusted = why }),
        .unchecked => |why| std.meta.eql(chain, .{ .not_checked = why }),
    };
}

/// Every case, reporting all that fail.
pub fn run(judge: trust.Judge) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var wrong: usize = 0;
    for (cases) |c| {
        var request = requestFor(c.certificate, c.anchors, c.help);
        request.trusted_certificates = c.trusted;
        request.purpose = c.purpose;
        request.time = c.time;
        const chain = try ask(arena.allocator(), judge, request);
        if (matches(c.expected, chain)) continue;
        std.debug.print("{s}: expected {any}, got {any}\n", .{ c.name, c.expected, chain });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);

    const a = arena.allocator();
    const leaf = der("leaf");
    const root: []const []const u8 = &.{der("root")};
    const inter: []const []const u8 = &.{der("inter")};

    // Help counts from each of its three sources.
    for (0..3) |source| {
        var request = requestFor(leaf, root, &.{});
        request.certificates[source] = inter;
        try testing.expect(matches(at_root, try ask(a, judge, request)));
    }

    // No more help than a bounded number is read.
    const many = try a.alloc([]const u8, 2049);
    @memset(many, der("other_root"));
    many[0] = der("inter");
    try testing.expect(matches(at_root, try ask(a, judge, requestFor(leaf, root, many))));
    many[0] = der("other_root");
    many[2048] = der("inter");
    try testing.expect(matches(refused(.no_anchor), try ask(a, judge, requestFor(leaf, root, many))));

    // A certificate that is not one, or has something after it.
    const longer = try std.mem.concat(a, u8, &.{ leaf, "\x00" });
    for ([_][]const u8{ "", "not a certificate", longer, leaf[0 .. leaf.len - 1] }) |bad| {
        try testing.expect(matches(.{ .unchecked = .unsupported }, try ask(a, judge, requestFor(bad, root, inter))));
    }
    // Entries that cannot be read are left out, and do not move the others.
    const junk: []const []const u8 = &.{ "junk", try std.mem.concat(a, u8, &.{ der("root"), "\x00" }), der("root") };
    try testing.expect(matches(.{ .anchor = 2 }, try ask(a, judge, requestFor(leaf, junk, &.{ "junk", der("inter") }))));
    try testing.expect(matches(refused(.no_anchor), try ask(a, judge, requestFor(leaf, junk[0..2], inter))));
}

// The dates in `make_revocation_fixtures.py`.
const june_2022 = 1654041600;
const january_2022 = 1640995200;
const june_2027 = 1811808000;
const january_2028 = 1830297600;
const june_2029 = 1874966400;
const december_2029 = 1890777600;
const day_before = 1893369600;

const Revoked = struct {
    name: []const u8,
    certificate: []const u8 = der("leaf"),
    anchors: []const []const u8 = ders(&.{"root"}),
    help: []const []const u8 = ders(&.{"inter"}),
    trusted: []const []const u8 = &.{},
    crls: []const []const u8,
    ocsps: []const []const u8,
    time: i64 = now,
    expected: trust.Revocation,
};

const clean: trust.Revocation = .{ .not_revoked = .{ .as_of = december_2029 } };
const unknown: trust.Revocation = .not_checked;

fn revokedAt(at: i64, key_compromise: bool) trust.Revocation {
    return .{ .revoked = .{ .at = at, .key_compromise = key_compromise } };
}

/// A list about the signer, with a sound one about the authority above it.
fn byList(comptime list: []const u8, expected: trust.Revocation) Revoked {
    return .{ .name = list, .crls = ders(&.{ "crl_root", list }), .ocsps = &.{}, .expected = expected };
}

/// The same for an OCSP response about the signer.
fn byResponse(comptime response: []const u8, expected: trust.Revocation) Revoked {
    return .{ .name = response, .crls = ders(&.{"crl_root"}), .ocsps = ders(&.{response}), .expected = expected };
}

fn both(comptime name: []const u8, comptime crls: []const []const u8, comptime ocsps: []const []const u8, expected: trust.Revocation) Revoked {
    return .{ .name = name, .crls = ders(crls), .ocsps = ders(ocsps), .expected = expected };
}

const heard: trust.Revocation = .{ .not_revoked = .{ .as_of = december_2029 } };
const answered: trust.Revocation = .{ .not_revoked = .{ .as_of = day_before } };

const revocations = [_]Revoked{
    // Revocation lists.
    byList("crl_inter", clean),
    byList("crl_inter_revoked", revokedAt(june_2029, false)),
    byList("crl_inter_compromise", revokedAt(june_2029, true)),
    byList("crl_inter_hold", revokedAt(june_2029, false)),
    byList("crl_inter_removed", unknown),
    byList("crl_inter_invalid_since", revokedAt(june_2027, false)),
    byList("crl_inter_stale", unknown),
    byList("crl_inter_stale_revoked", revokedAt(june_2027, false)),
    byList("crl_inter_future", unknown),
    byList("crl_inter_no_next", unknown),
    byList("crl_inter_sha1", unknown),
    byList("crl_inter_sha1_revoked", revokedAt(june_2029, false)),
    byList("crl_inter_partial", unknown),
    byList("crl_inter_partial_unmarked", unknown),
    byList("crl_inter_partial_revoked", revokedAt(june_2029, false)),
    byList("crl_inter_delta", unknown),
    byList("crl_inter_critical", unknown),
    byList("crl_forged", unknown),
    byList("crl_forged_revoked", unknown),
    byList("crl_other_name", unknown),

    // OCSP responses.
    byResponse("ocsp_leaf", heard),
    byResponse("ocsp_leaf_revoked", revokedAt(june_2029, false)),
    byResponse("ocsp_leaf_compromise", revokedAt(june_2029, true)),
    byResponse("ocsp_leaf_unknown", unknown),
    byResponse("ocsp_leaf_stale", unknown),
    byResponse("ocsp_leaf_old_revoked", revokedAt(june_2029, false)),
    byResponse("ocsp_leaf_future", unknown),
    byResponse("ocsp_leaf_no_next", unknown),
    byResponse("ocsp_leaf_no_next_new", heard),
    byResponse("ocsp_leaf_named_with_sha256", heard),
    byResponse("ocsp_leaf_second", heard),
    byResponse("ocsp_other_certificate", unknown),
    byResponse("ocsp_other_issuer", unknown),
    byResponse("ocsp_leaf_sha1", unknown),
    byResponse("ocsp_leaf_critical", unknown),
    byResponse("ocsp_leaf_answer_critical", unknown),
    byResponse("ocsp_leaf_error", unknown),
    byResponse("ocsp_leaf_forged", unknown),
    byResponse("ocsp_leaf_by_root", unknown),
    // Delegated responders.
    byResponse("ocsp_by_responder", heard),
    byResponse("ocsp_by_responder_revoked", revokedAt(june_2029, false)),
    byResponse("ocsp_by_responder_unsent", unknown),
    byResponse("ocsp_by_responder_no_usage", unknown),
    byResponse("ocsp_by_responder_any", unknown),
    byResponse("ocsp_by_responder_of_root", unknown),
    byResponse("ocsp_by_responder_expired", unknown),
    byResponse("ocsp_by_responder_encipher", unknown),
    byResponse("ocsp_by_responder_short", unknown),
    byResponse("ocsp_by_responder_impostor", unknown),
    byResponse("ocsp_by_responder_critical", unknown),
    byResponse("ocsp_by_responder_renamed", unknown),
    byResponse("ocsp_by_responder_sha1", unknown),
    byResponse("ocsp_by_responder_sha1_revoked", revokedAt(june_2029, false)),

    // The whole chain.
    both("nothing", &.{}, &.{}, unknown),
    both("nothing about the authority", &.{"crl_inter"}, &.{}, unknown),
    both("nothing about the signer", &.{"crl_root"}, &.{}, unknown),
    both("revoked, with nothing about the authority", &.{"crl_inter_revoked"}, &.{}, revokedAt(june_2029, false)),
    both("the authority revoked", &.{ "crl_root_revokes_inter", "crl_inter" }, &.{}, revokedAt(june_2029, false)),
    both("a revocation outweighs a good answer", &.{ "crl_root", "crl_inter_revoked" }, &.{"ocsp_leaf"}, revokedAt(june_2029, false)),
    both("in either order", &.{ "crl_root", "crl_inter" }, &.{"ocsp_leaf_revoked"}, revokedAt(june_2029, false)),
    both("the earlier of two revocations", &.{ "crl_inter_revoked", "crl_inter_stale_revoked" }, &.{}, revokedAt(june_2027, false)),
    // Dated by the oldest answer relied on, and for each certificate the newest.
    both("OCSP for both", &.{}, &.{ "ocsp_leaf", "ocsp_inter" }, answered),
    both("the newer of two for the signer", &.{"crl_inter"}, &.{ "ocsp_leaf", "ocsp_inter" }, answered),
    both("the older certificate dates the answer", &.{"crl_root"}, &.{"ocsp_leaf"}, heard),

    // A past time, and a certificate that expired later.
    .{ .name = "data of the past time", .certificate = der("leaf_expired"), .crls = ders(&.{ "crl_root_2022", "crl_inter_2022" }), .ocsps = &.{}, .time = june_2022, .expected = .{ .not_revoked = .{ .as_of = january_2022 } } },
    .{ .name = "data from after it expired", .certificate = der("leaf_expired"), .crls = ders(&.{ "crl_root_2022", "crl_inter_after_expiry" }), .ocsps = &.{}, .time = june_2022, .expected = unknown },
    .{ .name = "revoked since", .crls = ders(&.{ "crl_root", "crl_inter_revoked" }), .ocsps = &.{}, .time = january_2028, .expected = .{ .revoked_later = .{ .at = june_2029 } } },
    .{ .name = "revoked since, and nothing about the authority", .crls = ders(&.{"crl_inter_revoked"}), .ocsps = &.{}, .time = january_2028, .expected = unknown },
    .{ .name = "a compromise counts whenever it is dated", .crls = ders(&.{ "crl_root", "crl_inter_compromise" }), .ocsps = &.{}, .time = january_2028, .expected = revokedAt(june_2029, true) },
    .{ .name = "invalid since before the time", .crls = ders(&.{ "crl_root", "crl_inter_invalid_since" }), .ocsps = &.{}, .time = january_2028, .expected = revokedAt(june_2027, false) },
    // A list that had run out by now still held then, but one dated after now never counts.
    .{ .name = "a list that held then", .crls = ders(&.{ "crl_root", "crl_inter_stale" }), .ocsps = &.{}, .time = january_2028, .expected = .{ .not_revoked = .{ .as_of = january_2028 } } },

    // Authorities that may not sign lists.
    .{ .name = "an authority without cRLSign", .certificate = der("under_no_crl_sign"), .help = ders(&.{"no_crl_sign"}), .crls = ders(&.{ "crl_root_about_no_crl_sign", "crl_no_crl_sign" }), .ocsps = &.{}, .expected = unknown },

    // Nothing below the anchor: never "not revoked".
    .{ .name = "the signer as anchor", .anchors = ders(&.{"leaf"}), .help = &.{}, .crls = ders(&.{ "crl_root", "crl_inter" }), .ocsps = &.{}, .expected = unknown },
    .{ .name = "trusted directly", .anchors = &.{}, .trusted = ders(&.{"leaf"}), .crls = ders(&.{"crl_inter_revoked"}), .ocsps = &.{}, .expected = unknown },
    // An anchor's own revocation is not asked about.
    .{ .name = "the authority as anchor", .anchors = ders(&.{"inter"}), .help = &.{}, .crls = ders(&.{ "crl_root_revokes_inter", "crl_inter" }), .ocsps = &.{}, .expected = clean },
};

/// Every revocation case, reporting all that fail.
pub fn revocation(judge: trust.Judge) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wrong: usize = 0;
    for (revocations) |c| {
        var request = requestFor(c.certificate, c.anchors, c.help);
        request.trusted_certificates = c.trusted;
        request.crls = .{ c.crls, &.{} };
        request.ocsps = .{ c.ocsps, &.{} };
        request.time = c.time;
        const outcome = try judge.vtable.judge(judge.ptr, a, request);
        try testing.expect(outcome.chain == .trusted);
        if (std.meta.eql(c.expected, outcome.revocation)) continue;
        std.debug.print("{s}: expected {any}, got {any}\n", .{ c.name, c.expected, outcome.revocation });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);

    // Data counts from either list, and entries that cannot be read are passed
    // over, as is one with something after it.
    const lists = comptime ders(&.{ "crl_root", "crl_inter" });
    const responses = comptime ders(&.{ "ocsp_inter", "ocsp_leaf" });
    const longer: []const []const u8 = &.{
        try std.mem.concat(a, u8, &.{ der("crl_inter_revoked"), "\x00" }), "junk", "",
    };
    const longer_response: []const []const u8 = &.{
        try std.mem.concat(a, u8, &.{ der("ocsp_leaf_revoked"), "\x00" }), "junk", "",
    };
    for (0..2) |source| {
        var request = requestFor(der("leaf"), comptime ders(&.{"root"}), comptime ders(&.{"inter"}));
        request.crls[source] = lists;
        request.crls[1 - source] = longer;
        request.ocsps[1 - source] = longer_response;
        try testing.expectEqual(clean, (try judge.vtable.judge(judge.ptr, a, request)).revocation);
        request.crls = .{ &.{}, &.{} };
        request.ocsps[source] = responses;
        request.ocsps[1 - source] = longer_response;
        try testing.expectEqual(answered, (try judge.vtable.judge(judge.ptr, a, request)).revocation);
    }

    // No more than a bounded number of each is read.
    const many = try a.alloc([]const u8, 1025);
    for ([_]bool{ true, false }) |lists_are_many| {
        @memset(many, if (lists_are_many) der("crl_root") else der("ocsp_inter"));
        var request = requestFor(der("leaf"), comptime ders(&.{"root"}), comptime ders(&.{"inter"}));
        const revoking = if (lists_are_many) der("crl_inter_revoked") else der("ocsp_leaf_revoked");
        if (lists_are_many) request.crls[0] = many else {
            request.ocsps[0] = many;
        }
        many[1023] = revoking;
        try testing.expect((try judge.vtable.judge(judge.ptr, a, request)).revocation == .revoked);
        many[1023] = many[0];
        many[1024] = revoking;
        try testing.expect((try judge.vtable.judge(judge.ptr, a, request)).revocation != .revoked);
    }
}

/// A changed certificate is never trusted unless what its issuer signed is
/// unchanged. Changes outside that part change nothing about who it names.
pub fn hostile(judge: trust.Judge) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root: []const []const u8 = &.{der("root")};
    for ([_][]const u8{ der("leaf"), der("inter") }, 0..) |original, which| {
        const signed_part = signedPart(original);
        const changed = try testing.allocator.dupe(u8, original);
        defer testing.allocator.free(changed);
        for (0..original.len) |i| {
            _ = arena.reset(.retain_capacity);
            changed[i] ^= 1;
            defer changed[i] ^= 1;
            const request = if (which == 0)
                requestFor(changed, root, &.{der("inter")})
            else
                requestFor(der("leaf"), root, &.{changed});
            const chain = try ask(arena.allocator(), judge, request);
            if (chain == .trusted and i >= signed_part.from and i < signed_part.to) {
                std.debug.print("certificate {d}, byte {d} changed: still trusted\n", .{ which, i });
                return error.TrustedAfterChange;
            }
        }
        // Cut short anywhere, there is no certificate.
        for (0..original.len) |length| {
            _ = arena.reset(.retain_capacity);
            if (which != 0) break;
            const chain = try ask(arena.allocator(), judge, requestFor(original[0..length], root, &.{der("inter")}));
            try testing.expect(chain != .trusted);
        }
    }
}

/// Changed revocation data never turns an answer round: from data that revokes
/// no change gives "not revoked", and from data that does not, none gives
/// "revoked".
pub fn hostileRevocation(judge: trust.Judge) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Data = struct { bytes: []const u8, response: bool, revokes: bool };
    for ([_]Data{
        .{ .bytes = der("crl_inter"), .response = false, .revokes = false },
        .{ .bytes = der("crl_inter_revoked"), .response = false, .revokes = true },
        .{ .bytes = der("ocsp_leaf"), .response = true, .revokes = false },
        .{ .bytes = der("ocsp_leaf_revoked"), .response = true, .revokes = true },
        .{ .bytes = der("ocsp_by_responder"), .response = true, .revokes = false },
    }) |data| {
        const changed = try testing.allocator.dupe(u8, data.bytes);
        defer testing.allocator.free(changed);
        for (0..data.bytes.len * 2) |step| {
            _ = arena.reset(.retain_capacity);
            // Every byte changed, then the data cut short at every length.
            const i = step % data.bytes.len;
            const cut = step >= data.bytes.len;
            if (!cut) changed[i] ^= 1;
            defer if (!cut) {
                changed[i] ^= 1;
            };
            const one: []const []const u8 = &.{if (cut) data.bytes[0..i] else changed};
            var request = requestFor(der("leaf"), comptime ders(&.{"root"}), comptime ders(&.{"inter"}));
            request.crls[0] = comptime ders(&.{"crl_root"});
            if (data.response) request.ocsps[0] = one else request.crls[1] = one;
            const outcome = try judge.vtable.judge(judge.ptr, arena.allocator(), request);
            const turned = if (data.revokes) outcome.revocation == .not_revoked else outcome.revocation == .revoked;
            if (turned or (cut and outcome.revocation != .not_checked)) {
                std.debug.print("data of {d} bytes, {s} {d}: got {any}\n", .{ data.bytes.len, if (cut) "cut at" else "changed at", i, outcome.revocation });
                return error.AnswerTurnedRound;
            }
        }
    }
}

/// Where the `tbsCertificate` of a DER certificate lies.
fn signedPart(certificate: []const u8) struct { from: usize, to: usize } {
    const outer = header(certificate);
    const inner = header(certificate[outer.header..]);
    return .{ .from = outer.header, .to = outer.header + inner.header + inner.length };
}

fn header(element: []const u8) struct { header: usize, length: usize } {
    if (element[1] < 0x80) return .{ .header = 2, .length = element[1] };
    const count = element[1] & 0x7f;
    var length: usize = 0;
    for (element[2..][0..count]) |byte| length = length * 256 + byte;
    return .{ .header = 2 + count, .length = length };
}

const Signed = struct {
    bytes: []const u8,
    anchors: []const []const u8,
    time_stamp_anchors: []const []const u8 = &.{},
    certificates: []const []const u8 = &.{},
    use_file_data: bool = true,
    expected: Expected,
    revocation: trust.Revocation = .not_checked,
};

fn file(comptime name: []const u8) []const u8 {
    return @embedFile("trust/" ++ name ++ ".pdf");
}

const root_only: []const []const u8 = ders(&.{"root"});

const signed_cases = [_]Signed{
    // The authority between comes with the signature value ...
    .{ .bytes = file("signed_with_chain"), .anchors = root_only, .expected = at_root },
    // ... or does not ...
    .{ .bytes = file("signed_leaf_only"), .anchors = root_only, .expected = refused(.no_anchor) },
    // ... so the caller gives it ...
    .{ .bytes = file("signed_leaf_only"), .anchors = root_only, .certificates = ders(&.{"inter"}), .expected = at_root },
    // ... or the file's `DSS` has it, if the caller lets it be used ...
    .{ .bytes = file("signed_with_dss"), .anchors = root_only, .expected = at_root },
    .{ .bytes = file("signed_with_dss"), .anchors = root_only, .use_file_data = false, .expected = refused(.no_anchor) },
    // ... or the signature dictionary's `/Cert`.
    .{ .bytes = file("signed_x509"), .anchors = root_only, .expected = at_root },
    // Revocation data from the file's `DSS`, if the caller lets it be used ...
    .{ .bytes = file("signed_dss_revocation"), .anchors = root_only, .expected = at_root, .revocation = heard },
    .{ .bytes = file("signed_dss_revocation"), .anchors = root_only, .certificates = ders(&.{"inter"}), .use_file_data = false, .expected = at_root },
    .{ .bytes = file("signed_dss_revoked"), .anchors = root_only, .expected = at_root, .revocation = revokedAt(june_2029, false) },
    // ... from the signature value's CRLs ...
    .{ .bytes = file("signed_value_crls"), .anchors = root_only, .expected = at_root, .revocation = clean },
    // ... and from its signed attribute for it.
    .{ .bytes = file("signed_archive"), .anchors = root_only, .expected = at_root, .revocation = heard },
    .{ .bytes = file("signed_archive_revoked"), .anchors = root_only, .expected = at_root, .revocation = revokedAt(june_2029, false) },
    // A time stamp is judged by the anchors for time stamps only.
    .{ .bytes = file("signed_stamp"), .anchors = root_only, .expected = .{ .unchecked = .no_anchors } },
    .{ .bytes = file("signed_stamp"), .anchors = &.{}, .time_stamp_anchors = root_only, .certificates = ders(&.{"inter"}), .expected = at_root },
};

/// Signed files, from the bytes to the answer through `trust.check`.
pub fn signed(judge: trust.Judge, verifier: verify.Verifier) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wrong: usize = 0;
    for (signed_cases, 0..) |c, number| {
        var doc = try pdf.Document.open(a, c.bytes, .{});
        const found = try signature.list(a, &doc, try pdf.pages.PageList.build(&doc), .{});
        try testing.expectEqual(@as(usize, 1), found.len);
        const integrity = try verify.check(a, &doc, found[0], verifier);
        try testing.expect(integrity.integrity == .intact);
        const report = try trust.check(a, &doc, found[0], integrity, judge, .{
            .now = now,
            .anchors = c.anchors,
            .time_stamp_anchors = c.time_stamp_anchors,
            .certificates = c.certificates,
            .use_file_data = c.use_file_data,
        });
        if (matches(c.expected, report.chain) and std.meta.eql(c.revocation, report.revocation)) continue;
        std.debug.print("signed case {d}: expected {any} {any}, got {any} {any}\n", .{ number, c.expected, c.revocation, report.chain, report.revocation });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
