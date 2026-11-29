// SPDX-License-Identifier: LGPL-2.0-or-later
//! What `trust.check` asks a judge and which answers it takes. The judge and
//! the verifier here are stand-ins that look at no certificate.

const std = @import("std");
const pdf = @import("root.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const signature = pdf.signature;
const verify = pdf.verify;
const trust = pdf.trust;
const files = @import("signature_tests.zig");

const now: i64 = 1_800_000_000;
const signer_certificate = "the signer";

const Verified = struct {
    fn verifier() verify.Verifier {
        return .{ .ptr = &unused, .vtable = &.{ .name = "yes", .verify = run } };
    }
    var unused: u8 = 0;
    fn run(_: *anyopaque, _: Allocator, _: verify.Request) Allocator.Error!verify.Outcome {
        return .{ .intact = .{ .certificate = signer_certificate, .digest = .sha256, .key = .{ .kind = .rsa, .bits = 2048 }, .certificate_bound = true } };
    }
};

const Stub = struct {
    answer: trust.Outcome,
    calls: usize = 0,
    seen: ?trust.Request = null,

    fn judge(self: *Stub) trust.Judge {
        return .{ .ptr = self, .vtable = &.{ .name = "stub", .judge = run } };
    }
    fn run(ptr: *anyopaque, a: Allocator, request: trust.Request) Allocator.Error!trust.Outcome {
        const self: *Stub = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        var copy = request;
        copy.certificate = try a.dupe(u8, request.certificate);
        self.seen = copy;
        return self.answer;
    }
};

const trusted: trust.Outcome = .{ .chain = .{ .trusted = .{ .anchor = 0 } }, .revocation = .{ .not_revoked = .{ .as_of = now - 100 } } };

const Case = struct { doc: *pdf.Document, s: signature.Signature, integrity: verify.Report };

fn signed(a: Allocator, comptime sub_filter: []const u8, catalog_extra: []const u8) !Case {
    const dict = "<< /Type /Sig /SubFilter /" ++ sub_filter ++ " /ByteRange " ++ files.holder ++ " /Contents <3003020101> >>";
    const catalog = try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> {s} >>", .{catalog_extra});
    const bytes = try files.buildFile(a, &.{ catalog, files.tree, files.page, files.widget, dict, "<< /Length 8 >>\nstream\nfrom dss\nendstream" });
    files.seal(bytes);
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const s = (try signature.list(a, doc, try pdf.pages.PageList.build(doc), .{}))[0];
    return .{ .doc = doc, .s = s, .integrity = try verify.check(a, doc, s, Verified.verifier()) };
}

const options: trust.Options = .{ .now = now, .anchors = &.{"an anchor"}, .time_stamp_anchors = &.{ "stamp one", "stamp two" } };

fn ask(a: Allocator, c: Case, stub: *Stub, with: trust.Options) !trust.Report {
    return trust.check(a, c.doc, c.s, c.integrity, stub.judge(), with);
}

fn expectUnchecked(report: trust.Report, why: trust.ChainNotChecked) !void {
    try testing.expectEqual(trust.Chain{ .not_checked = why }, report.chain);
    try testing.expectEqual(trust.Revocation.not_checked, report.revocation);
}

test "the judge is handed the certificate, the caller's lists and the file's data" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try signed(a, "adbe.pkcs7.detached", "/DSS << /Certs [6 0 R] /CRLs [6 0 R] >>");
    // As `signature.list` would hold them for `adbe.x509.rsa_sha1`.
    c.s.certificates = &.{"from the dictionary"};
    var stub: Stub = .{ .answer = trusted };
    var with = options;
    with.certificates = &.{"a helper"};
    with.ocsps = &.{"a response"};
    with.trusted_certificates = &.{"another"};
    const report = try ask(a, c, &stub, with);
    const asked = stub.seen.?;
    try testing.expectEqualStrings(signer_certificate, asked.certificate);
    try testing.expectEqual(trust.Purpose.signer, asked.purpose);
    try testing.expectEqualStrings("an anchor", asked.anchors[0]);
    try testing.expectEqual(@as(usize, 1), asked.trusted_certificates.len);
    try testing.expectEqualStrings("a helper", asked.certificates[0][0]);
    try testing.expectEqualStrings("from the dictionary", asked.certificates[1][0]);
    try testing.expectEqualStrings("from dss", asked.certificates[2][0]);
    try testing.expectEqualStrings("a response", asked.ocsps[0][0]);
    try testing.expectEqual(now, asked.time);
    try testing.expectEqual(now, asked.now);
    try testing.expectEqual(trust.Chain{ .trusted = .{ .anchor = 0 } }, report.chain);
    try testing.expectEqual(now - 100, report.revocation.not_revoked.as_of);
    try testing.expect(report.certificate_bound and report.file_data_complete);
    try testing.expectEqual(now, report.time);

    with.use_file_data = false;
    _ = try ask(a, c, &stub, with);
    try testing.expectEqual(@as(usize, 0), stub.seen.?.certificates[2].len);
}

test "a time stamp is judged by the time stamp anchors alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try signed(a, "ETSI.RFC3161", "");
    var stub: Stub = .{ .answer = trusted };
    var with = options;
    with.trusted_certificates = &.{signer_certificate};
    _ = try ask(a, c, &stub, with);
    try testing.expectEqual(trust.Purpose.time_stamp, stub.seen.?.purpose);
    try testing.expectEqualStrings("stamp one", stub.seen.?.anchors[0]);
    try testing.expectEqual(@as(usize, 0), stub.seen.?.trusted_certificates.len);
    // The signers' anchors say nothing about time stamps.
    with.time_stamp_anchors = &.{};
    stub.calls = 0;
    try expectUnchecked(try ask(a, c, &stub, with), .no_anchors);
    try testing.expectEqual(@as(usize, 0), stub.calls);
}

test "without anchors, or without an intact signature, the judge is not asked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = try signed(a, "adbe.pkcs7.detached", "");
    var stub: Stub = .{ .answer = trusted };
    try expectUnchecked(try ask(a, c, &stub, .{ .now = now, .time_stamp_anchors = &.{"x"} }), .no_anchors);
    for ([_]verify.Outcome{ .altered, .{ .not_checked = .unsupported_format } }) |bad| {
        c.integrity.integrity = bad;
        try expectUnchecked(try ask(a, c, &stub, options), .not_intact);
    }
    try testing.expectEqual(@as(usize, 0), stub.calls);
}

test "an integrity report of another document or signature is not built on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try signed(a, "adbe.pkcs7.detached", "");
    const other = try signed(a, "adbe.pkcs7.detached", "/Lang (en)");
    var stub: Stub = .{ .answer = trusted };
    var mixed = c;
    mixed.doc = other.doc;
    try expectUnchecked(try ask(a, mixed, &stub, options), .not_from_this_document);
    mixed = c;
    mixed.integrity = other.integrity;
    try expectUnchecked(try ask(a, mixed, &stub, options), .not_from_this_document);
    try testing.expectEqual(@as(usize, 0), stub.calls);
}

test "trust must end at something the caller gave" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try signed(a, "adbe.pkcs7.detached", "");
    var with = options;
    with.trusted_certificates = &.{ "someone else", signer_certificate };
    var good: Stub = .{ .answer = .{ .chain = .{ .trusted = .{ .certificate = 1 } } } };
    try testing.expectEqual(trust.Chain{ .trusted = .{ .certificate = 1 } }, (try ask(a, c, &good, with)).chain);
    for ([_]trust.Chain{
        .{ .trusted = .{ .anchor = 1 } },
        // A certificate trusted for itself is not the signer's.
        .{ .trusted = .{ .certificate = 0 } },
        .{ .trusted = .{ .certificate = 2 } },
        // Reasons only `check` can know.
        .{ .not_checked = .not_intact },
        .{ .not_checked = .no_anchors },
        .{ .not_checked = .not_from_this_document },
    }) |chain| {
        var stub: Stub = .{ .answer = .{ .chain = chain, .revocation = trusted.revocation } };
        try expectUnchecked(try ask(a, c, &stub, with), .judge_failed);
    }
}

test "revocation is answered for trusted chains only, and must fit the time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try signed(a, "adbe.pkcs7.detached", "");
    for ([_]trust.Chain{ .{ .untrusted = .no_anchor }, .{ .not_checked = .unsupported } }) |chain| {
        var stub: Stub = .{ .answer = .{ .chain = chain, .revocation = trusted.revocation } };
        const report = try ask(a, c, &stub, options);
        try testing.expectEqual(chain, report.chain);
        try testing.expectEqual(trust.Revocation.not_checked, report.revocation);
    }
    const Given = struct { trust.Revocation, trust.Revocation };
    for ([_]Given{
        .{ .{ .not_revoked = .{ .as_of = now + 1 } }, .not_checked },
        .{ .{ .revoked = .{ .at = 5, .key_compromise = true } }, .{ .revoked = .{ .at = 5, .key_compromise = true } } },
        // "Later" than a time that is the present: it is revoked, or nonsense.
        .{ .{ .revoked_later = .{ .at = now - 1 } }, .{ .revoked = .{ .at = now - 1 } } },
        .{ .{ .revoked_later = .{ .at = now + 1 } }, .not_checked },
        .{ .not_checked, .not_checked },
    }) |pair| {
        var stub: Stub = .{ .answer = .{ .chain = trusted.chain, .revocation = pair[0] } };
        try testing.expectEqual(pair[1], (try ask(a, c, &stub, options)).revocation);
    }
}
