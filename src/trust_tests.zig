// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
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
    fn run(_: *anyopaque, _: Allocator, request: verify.Request) Allocator.Error!verify.Outcome {
        const stamped: ?i64 = if (request.format == .rfc3161) now - 50 else null;
        return .{ .intact = .{ .certificate = signer_certificate, .digest = .sha256, .key = .{ .kind = .rsa, .bits = 2048 }, .certificate_bound = true, .stamped_time = stamped } };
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
    return trust.check(a, c.doc, &.{c.s}, c.s, c.integrity, Verified.verifier(), stub.judge(), with);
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
        .{ .{ .revoked = .{ .at = 5, .any_date = true } }, .{ .revoked = .{ .at = 5, .any_date = true } } },
        // "Later" than a time that is the present: it is revoked, or nonsense.
        .{ .{ .revoked_later = .{ .at = now - 1 } }, .{ .revoked = .{ .at = now - 1 } } },
        .{ .{ .revoked_later = .{ .at = now + 1 } }, .not_checked },
        .{ .not_checked, .not_checked },
    }) |pair| {
        var stub: Stub = .{ .answer = .{ .chain = trusted.chain, .revocation = pair[0] } };
        try testing.expectEqual(pair[1], (try ask(a, c, &stub, options)).revocation);
    }
}

// Time stamps. Each stand-in token says what the stand-in verifier and judge are
// to make of it.

const Token = struct {
    /// Its value, or what a signature carries.
    name: []const u8,
    /// Null: the verifier finds it altered.
    made: ?i64,
    accuracy: u32 = 0,
    digest: verify.Digest = .sha256,
    bits: u32 = 2048,
    bound: bool = true,
    /// What the judge says of its authority, at the time first asked.
    chain: trust.Chain = .{ .trusted = .{ .anchor = 1 } },
    revocation: trust.Revocation = .{ .not_revoked = .{ .as_of = now - 100 } },
    /// What it says at the time the token was made, where that differs.
    then: ?trust.Chain = null,
};

/// The verifier and the judge for a signature and the time stamps around it.
const Script = struct {
    tokens: []const Token,
    /// The time stamps the signature carries, by name.
    carried: []const []const u8 = &.{},
    signer: trust.Outcome = trusted,
    asked: std.ArrayList(trust.Request) = .empty,
    /// What the verifier was last asked to check a carried token over.
    over: []const u8 = "",
    memory: Allocator,

    fn find(self: *Script, name: []const u8) ?Token {
        for (self.tokens) |token| if (std.mem.eql(u8, token.name, name)) return token;
        return null;
    }

    fn verifier(self: *Script) verify.Verifier {
        return .{ .ptr = self, .vtable = &.{ .name = "script", .verify = verifyRun } };
    }
    fn judge(self: *Script) trust.Judge {
        return .{ .ptr = self, .vtable = &.{ .name = "script", .judge = judgeRun } };
    }

    fn verifyRun(ptr: *anyopaque, a: Allocator, request: verify.Request) Allocator.Error!verify.Outcome {
        const self: *Script = @ptrCast(@alignCast(ptr));
        const key: verify.Key = .{ .kind = .rsa, .bits = 2048 };
        if (request.format != .rfc3161) {
            const stamps = try a.alloc(verify.SignatureTimeStamp, self.carried.len);
            for (stamps, self.carried) |*stamp, name| stamp.* = .{ .token = name, .covers = "the signature" };
            return .{ .intact = .{ .certificate = signer_certificate, .digest = .sha256, .key = key, .certificate_bound = true, .time_stamps = stamps } };
        }
        // A document time stamp's value is its name, padded with zeros.
        const token = self.find(std.mem.sliceTo(request.value, 0)) orelse return .{ .not_checked = .malformed_value };
        if (request.signed[1].len == 0) self.over = try self.memory.dupe(u8, request.signed[0]);
        const made = token.made orelse return .altered;
        return .{ .intact = .{
            .certificate = token.name,
            .digest = token.digest,
            .key = .{ .kind = .rsa, .bits = token.bits },
            .certificate_bound = token.bound,
            .stamped_time = made,
            .stamped_accuracy = token.accuracy,
        } };
    }

    fn judgeRun(ptr: *anyopaque, a: Allocator, request: trust.Request) Allocator.Error!trust.Outcome {
        const self: *Script = @ptrCast(@alignCast(ptr));
        var copy = request;
        copy.certificate = try self.memory.dupe(u8, request.certificate);
        _ = a;
        try self.asked.append(self.memory, copy);
        const token = self.find(request.certificate) orelse return self.signer;
        if (token.then) |then| if (request.time == token.made.?) return .{ .chain = then };
        return .{ .chain = token.chain, .revocation = token.revocation };
    }

    /// The questions about the certificate called `name`.
    fn about(self: *Script, name: []const u8) ![]const trust.Request {
        var found: std.ArrayList(trust.Request) = .empty;
        for (self.asked.items) |request| {
            if (std.mem.eql(u8, request.certificate, name)) try found.append(self.memory, request);
        }
        return found.items;
    }
};

const Revision = union(enum) {
    /// A further signature of the signer's kind.
    signature,
    /// A document time stamp whose token is called this.
    stamp: []const u8,
    /// The same, named by two fields.
    stamp_named_twice: []const u8,
};

/// A file with a signature, or a time stamp, in each of its revisions.
fn revisions(a: Allocator, list: []const Revision) !struct { doc: *pdf.Document, found: []signature.Signature } {
    var bytes: []u8 = try files.buildFile(a, &.{ "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [] >> >>", files.tree, "<< /Type /Page /Parent 2 0 R >>" });
    var fields: std.ArrayList(u8) = .empty;
    for (list, 0..) |revision, i| {
        const field: u32 = @intCast(100 + 2 * i);
        try fields.print(a, "{d} 0 R ", .{field});
        if (revision == .stamp_named_twice) try fields.print(a, "{d} 0 R ", .{field + 50});
        const name: []const u8 = switch (revision) {
            .signature => "",
            .stamp, .stamp_named_twice => |name| name,
        };
        var value: [40]u8 = @splat('0');
        if (revision == .signature) {
            @memcpy(value[0..10], "3003020101");
        } else for (name, 0..) |byte, j| {
            _ = try std.fmt.bufPrint(value[2 * j ..][0..2], "{x:0>2}", .{byte});
        }
        const sub_filter = if (revision == .signature) "adbe.pkcs7.detached" else "ETSI.RFC3161";
        var objects: std.ArrayList(files.New) = .empty;
        if (revision == .stamp_named_twice) try objects.append(a, .{ .num = field + 50, .body = try std.fmt.allocPrint(a, "<< /FT /Sig /T (g{d}) /V {d} 0 R >>", .{ i, field + 1 }) });
        try objects.appendSlice(a, &.{
            .{ .num = 1, .body = try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [{s}] >> >>", .{fields.items}) },
            .{ .num = field, .body = try std.fmt.allocPrint(a, "<< /FT /Sig /T (f{d}) /V {d} 0 R >>", .{ i, field + 1 }) },
            .{ .num = field + 1, .body = try std.fmt.allocPrint(a, "<< /Type /Sig /SubFilter /{s} /ByteRange {s} /Contents <{s}> >>", .{ sub_filter, files.holder, value }) },
        });
        bytes = try files.update(a, bytes, objects.items, "/Root 1 0 R");
        files.seal(bytes);
    }
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const found = try signature.list(a, doc, try pdf.pages.PageList.build(doc), .{});
    var expected = list.len;
    for (list) |revision| expected += @intFromBool(revision == .stamp_named_twice);
    try testing.expectEqual(expected, found.len);
    for (found) |s| try testing.expect(s.coverage == .sound);
    // In the order of the revisions.
    std.mem.sort(signature.Signature, found, {}, struct {
        fn less(_: void, x: signature.Signature, y: signature.Signature) bool {
            return x.coverage.sound.end < y.coverage.sound.end;
        }
    }.less);
    return .{ .doc = doc, .found = found };
}

/// `trust.check` of the signature in revision `which`.
fn checkAt(a: Allocator, list: []const Revision, which: usize, script: *Script, with: trust.Options) !trust.Report {
    const file = try revisions(a, list);
    const s = file.found[which];
    const integrity = try verify.check(a, file.doc, s, script.verifier());
    return trust.check(a, file.doc, file.found, s, integrity, script.verifier(), script.judge(), with);
}

/// A signature judged by revocation data that any time since 1000 fits.
const old_signer: trust.Outcome = .{ .chain = .{ .trusted = .{ .anchor = 0 } }, .revocation = .{ .not_revoked = .{ .as_of = 900 } } };

test "a signature time stamp gives the time the signer is judged at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{.{ .name = "s", .made = 1000, .accuracy = 3 }}, .carried = &.{"s"}, .signer = old_signer };
    const report = try checkAt(a, &.{.signature}, 0, &script, options);
    try testing.expectEqual(@as(i64, 1003), report.time);
    try testing.expectEqual(trust.TimeSource.signature_time_stamp, report.time_from);
    try testing.expectEqual(@as(usize, 1), report.stamps.len);
    try testing.expectEqual(trust.StampStatus.used, report.stamps[0].status);
    try testing.expectEqual(@as(?i64, 1003), report.stamps[0].time);
    try testing.expect(report.stamps[0].from == .signature and report.stamps_complete);
    // The token is checked over what the verifier said it must cover.
    try testing.expectEqualStrings("the signature", script.over);

    // The authority is asked about now, and again at the token's own time.
    const authority = try script.about("s");
    try testing.expectEqual(@as(usize, 2), authority.len);
    for (authority, [_]i64{ now, 1000 }) |request, time| {
        try testing.expectEqual(trust.Purpose.time_stamp, request.purpose);
        try testing.expectEqual(verify.Format.rfc3161, request.format);
        try testing.expectEqualStrings("s", request.value);
        try testing.expectEqualStrings("stamp one", request.anchors[0]);
        try testing.expectEqual(@as(usize, 0), request.trusted_certificates.len);
        try testing.expectEqual(time, request.time);
        try testing.expectEqual(@as(?i64, 1003), request.stamped);
        try testing.expectEqual(now, request.now);
    }
    const signer = try script.about(signer_certificate);
    try testing.expectEqual(@as(usize, 1), signer.len);
    try testing.expectEqual(@as(i64, 1003), signer[0].time);
    try testing.expectEqual(now, signer[0].now);
    try testing.expectEqual(@as(?i64, null), signer[0].stamped);
    try testing.expectEqualStrings("an anchor", signer[0].anchors[0]);
}

test "time stamps are looked at only with anchors for them, and when wanted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var without = options;
    without.time_stamp_anchors = &.{};
    var unwanted = options;
    unwanted.use_time_stamps = false;
    for ([_]trust.Options{ without, unwanted }) |with| {
        var script: Script = .{ .memory = a, .tokens = &.{ .{ .name = "s", .made = 1000 }, .{ .name = "d", .made = 2000 } }, .carried = &.{"s"} };
        const report = try checkAt(a, &.{ .signature, .{ .stamp = "d" } }, 0, &script, with);
        try testing.expectEqual(now, report.time);
        try testing.expectEqual(trust.TimeSource.now, report.time_from);
        try testing.expectEqual(@as(usize, 0), report.stamps.len);
        try testing.expectEqual(@as(usize, 1), script.asked.items.len);
    }
}

test "what keeps a time stamp from being used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Wrong = struct { Token, trust.StampStatus };
    for ([_]Wrong{
        .{ .{ .name = "s", .made = null }, .not_intact },
        .{ .{ .name = "s", .made = 1000, .bound = false }, .not_intact },
        .{ .{ .name = "s", .made = 1000, .digest = .sha1 }, .weak },
        .{ .{ .name = "s", .made = 1000, .bits = 1024 }, .weak },
        .{ .{ .name = "s", .made = now + 1 }, .in_the_future },
        .{ .{ .name = "s", .made = now - 1, .accuracy = 2 }, .in_the_future },
        .{ .{ .name = "s", .made = 1000, .chain = .{ .untrusted = .expired } }, .untrusted },
        .{ .{ .name = "s", .made = 1000, .chain = .{ .not_checked = .unsupported } }, .untrusted },
        // An anchor that was not given.
        .{ .{ .name = "s", .made = 1000, .chain = .{ .trusted = .{ .anchor = 2 } } }, .untrusted },
        .{ .{ .name = "s", .made = 1000, .then = .{ .untrusted = .not_yet_valid } }, .untrusted },
        .{ .{ .name = "s", .made = 1000, .revocation = .{ .revoked = .{ .at = 5000 } } }, .revoked },
        // "Later", but not later than the token.
        .{ .{ .name = "s", .made = 1000, .accuracy = 5, .revocation = .{ .revoked_later = .{ .at = 1005 } } }, .revoked },
        .{ .{ .name = "s", .made = 1000, .revocation = .not_checked }, .revocation_unknown },
        .{ .{ .name = "s", .made = 1000, .revocation = .{ .revoked_later = .{ .at = now + 1 } } }, .revocation_unknown },
        .{ .{ .name = "s", .made = 1000, .revocation = .{ .not_revoked = .{ .as_of = now + 1 } } }, .revocation_unknown },
    }) |wrong| {
        var script: Script = .{ .memory = a, .tokens = &.{wrong[0]}, .carried = &.{"s"} };
        const report = try checkAt(a, &.{.signature}, 0, &script, options);
        try testing.expectEqual(wrong[1], report.stamps[0].status);
        try testing.expectEqual(now, report.time);
        try testing.expectEqual(trust.TimeSource.now, report.time_from);
        try testing.expectEqual(now, (try script.about(signer_certificate))[0].time);
    }
}

test "a revocation after a time stamp, and an unchecked one if the caller accepts it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var accepting = options;
    accepting.accept_unchecked_time_stamps = true;
    const Right = struct { Token, trust.Options };
    for ([_]Right{
        .{ .{ .name = "s", .made = 1000, .revocation = .{ .revoked_later = .{ .at = 1001 } } }, options },
        .{ .{ .name = "s", .made = 1000, .revocation = .not_checked }, accepting },
    }) |right| {
        var script: Script = .{ .memory = a, .tokens = &.{right[0]}, .carried = &.{"s"}, .signer = old_signer };
        const report = try checkAt(a, &.{.signature}, 0, &script, right[1]);
        try testing.expectEqual(trust.StampStatus.used, report.stamps[0].status);
        try testing.expectEqualDeep(right[0].revocation, report.stamps[0].revocation);
        try testing.expectEqual(@as(i64, 1000), report.time);
    }
    // Accepting what is unchecked does not accept an authority whose chain held
    // when the token was made, but does not now.
    var lapsed: Script = .{ .memory = a, .tokens = &.{.{ .name = "s", .made = 1000, .chain = .{ .untrusted = .expired }, .then = .{ .trusted = .{ .anchor = 0 } } }}, .carried = &.{"s"} };
    const after = try checkAt(a, &.{.signature}, 0, &lapsed, accepting);
    try testing.expectEqual(trust.StampStatus.untrusted, after.stamps[0].status);
    try testing.expectEqual(now, after.time);

    // Accepting what is unchecked does not accept a revocation.
    var script: Script = .{ .memory = a, .tokens = &.{.{ .name = "s", .made = 1000, .revocation = .{ .revoked = .{ .at = 5 } } }}, .carried = &.{"s"} };
    try testing.expectEqual(trust.StampStatus.revoked, (try checkAt(a, &.{.signature}, 0, &script, accepting)).stamps[0].status);
}

test "the earliest time that a used stamp proves is the one checked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "x", .made = 3000 },
        .{ .name = "y", .made = 2000 },
        .{ .name = "w", .made = 2500 },
        .{ .name = "z", .made = 1000, .revocation = .not_checked },
    }, .carried = &.{ "x", "y", "w", "z" }, .signer = old_signer };
    const report = try checkAt(a, &.{.signature}, 0, &script, options);
    try testing.expectEqual(@as(i64, 2000), report.time);
    try testing.expectEqual(trust.StampStatus.revocation_unknown, report.stamps[3].status);
}

test "the signer's revocation is held against the time stamped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Given = struct { trust.Revocation, trust.Revocation };
    for ([_]Given{
        .{ .{ .revoked_later = .{ .at = 1001 } }, .{ .revoked_later = .{ .at = 1001 } } },
        .{ .{ .revoked_later = .{ .at = 1000 } }, .{ .revoked = .{ .at = 1000 } } },
        // Data newer than the time checked is what usually answers.
        .{ .{ .not_revoked = .{ .as_of = now } }, .{ .not_revoked = .{ .as_of = now } } },
    }) |pair| {
        var script: Script = .{ .memory = a, .tokens = &.{.{ .name = "s", .made = 1000 }}, .carried = &.{"s"}, .signer = .{ .chain = trusted.chain, .revocation = pair[0] } };
        try testing.expectEqualDeep(pair[1], (try checkAt(a, &.{.signature}, 0, &script, options)).revocation);
    }
}

test "document time stamps prove what they cover, and one another" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "s", .made = 1000 },
        .{ .name = "d1", .made = 2000 },
        .{ .name = "d2", .made = 3000 },
    }, .carried = &.{"s"}, .signer = old_signer };
    const list: []const Revision = &.{ .signature, .{ .stamp = "d1" }, .{ .stamp = "d2" } };
    const report = try checkAt(a, list, 0, &script, options);
    try testing.expectEqual(@as(i64, 1000), report.time);
    try testing.expectEqual(@as(usize, 3), report.stamps.len);
    for (report.stamps) |stamp| try testing.expectEqual(trust.StampStatus.used, stamp.status);
    // The newest first, each judged at what those after it prove.
    try testing.expectEqual(@as(usize, 2), report.stamps[0].from.document);
    try testing.expectEqual(@as(usize, 1), report.stamps[1].from.document);
    try testing.expectEqual(now, (try script.about("d2"))[0].time);
    try testing.expectEqual(@as(i64, 3000), (try script.about("d1"))[0].time);
    try testing.expectEqual(@as(i64, 2000), (try script.about("s"))[0].time);

    // Without one of its own, the signature rests on the oldest.
    script.carried = &.{};
    const plain = try checkAt(a, list, 0, &script, options);
    try testing.expectEqual(@as(i64, 2000), plain.time);
    try testing.expectEqual(trust.TimeSource.document_time_stamp, plain.time_from);
}

test "a time stamp that is not used proves nothing about older ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "s", .made = 1000 },
        .{ .name = "d", .made = 2000, .revocation = .not_checked },
    }, .carried = &.{"s"}, .signer = old_signer };
    _ = try checkAt(a, &.{ .signature, .{ .stamp = "d" } }, 0, &script, options);
    try testing.expectEqual(now, (try script.about("s"))[0].time);
}

test "a time stamp later than one that covers it is out of order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list: []const Revision = &.{ .signature, .{ .stamp = "d1" }, .{ .stamp = "d2" } };
    var script: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "s", .made = 2500 },
        .{ .name = "d1", .made = 3001 },
        .{ .name = "d2", .made = 3000 },
    }, .carried = &.{"s"}, .signer = old_signer };
    const report = try checkAt(a, list, 0, &script, options);
    try testing.expectEqual(trust.StampStatus.out_of_order, report.stamps[1].status);
    try testing.expectEqual(trust.StampStatus.used, report.stamps[2].status);
    try testing.expectEqual(@as(i64, 2500), report.time);
    // Within its accuracy, it need not be.
    var close: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "d1", .made = 3001, .accuracy = 1 },
        .{ .name = "d2", .made = 3000 },
    }, .signer = old_signer };
    try testing.expectEqual(trust.StampStatus.used, (try checkAt(a, list, 0, &close, options)).stamps[1].status);
}

test "a time stamp made before a signature says nothing of it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{.{ .name = "d", .made = 1000 }} };
    const report = try checkAt(a, &.{ .{ .stamp = "d" }, .signature }, 1, &script, options);
    try testing.expectEqual(now, report.time);
    try testing.expectEqual(@as(usize, 0), report.stamps.len);
}

test "a document time stamp is itself judged at what later ones prove" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{
        .{ .name = "d1", .made = 2000, .accuracy = 1 },
        .{ .name = "d2", .made = 3000 },
    } };
    const report = try checkAt(a, &.{ .{ .stamp = "d1" }, .{ .stamp = "d2" } }, 0, &script, options);
    try testing.expectEqual(@as(i64, 3000), report.time);
    try testing.expectEqual(@as(usize, 1), report.stamps.len);
    const asked = try script.about("d1");
    try testing.expectEqual(@as(usize, 1), asked.len);
    try testing.expectEqual(@as(i64, 3000), asked[0].time);
    try testing.expectEqual(@as(?i64, 2001), asked[0].stamped);
}

test "only so many time stamps are looked at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var carried: [trust.max_signature_time_stamps + 1][]const u8 = @splat("s");
    var script: Script = .{ .memory = a, .tokens = &.{ .{ .name = "s", .made = 1000 }, .{ .name = "d", .made = 2000 } }, .carried = &carried, .signer = old_signer };
    const many = try checkAt(a, &.{.signature}, 0, &script, options);
    try testing.expectEqual(trust.max_signature_time_stamps, many.stamps.len);
    try testing.expect(!many.stamps_complete);

    var list: [trust.max_document_time_stamps + 2]Revision = @splat(.{ .stamp = "d" });
    list[0] = .signature;
    script.carried = &.{};
    const long = try checkAt(a, &list, 0, &script, options);
    try testing.expectEqual(trust.max_document_time_stamps, long.stamps.len);
    try testing.expect(!long.stamps_complete);
    // The newest are the ones kept.
    try testing.expectEqual(list.len - 1, long.stamps[0].from.document);
}

test "a time stamp does not date itself, however often it is named" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var script: Script = .{ .memory = a, .tokens = &.{.{ .name = "d", .made = 2000 }}, .signer = old_signer };
    const report = try checkAt(a, &.{ .signature, .{ .stamp_named_twice = "d" } }, 0, &script, options);
    try testing.expectEqual(@as(usize, 2), report.stamps.len);
    // Neither proves that the other existed: both are judged now.
    var at_present: usize = 0;
    for (try script.about("d")) |request| {
        try testing.expect(request.time == now or request.time == 2000);
        at_present += @intFromBool(request.time == now);
    }
    try testing.expectEqual(@as(usize, 2), at_present);
}
