// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Whether an intact signature's certificate leads to someone the caller
//! trusts, and whether it was revoked, through a judge the program supplies
//! (decision 0008, step S3). pdf-zig builds no chains itself and **fetches
//! nothing**.
//!
//! **Experimental**, like `verify`. There is no single "valid": integrity,
//! chain, revocation and the time they were checked at are separate answers.
//! That time is the present, unless a time stamp that can be relied on proves
//! that the signature existed earlier.
//!
//! **A judge is trusted completely** for what it says about certificates. What
//! `check` can hold it to: nothing is trusted without anchors the caller gave,
//! a trusted chain must end at one of them, and revocation is only answered for
//! a trusted chain.

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const signature = @import("signature.zig");
const verify = @import("verify.zig");
const dss = @import("dss.zig");

const Document = document.Document;

/// What the caller trusts and knows. All of it is borrowed for the call.
pub const Options = struct {
    /// DER certificates trusted to be at the top of a signer's chain. **None are
    /// built in**, and the system's are not read.
    anchors: []const []const u8 = &.{},
    /// The same for time stamps, which the signers' anchors say nothing about.
    time_stamp_anchors: []const []const u8 = &.{},
    /// Signers' own certificates the caller has checked, such as a self-signed
    /// one. Each is trusted for itself only, never as another's issuer.
    trusted_certificates: []const []const u8 = &.{},
    /// DER certificates that may help to build a chain. **Never trusted.**
    certificates: []const []const u8 = &.{},
    /// DER revocation lists and OCSP responses. A judge verifies each before
    /// believing it.
    crls: []const []const u8 = &.{},
    ocsps: []const []const u8 = &.{},
    /// Whether to also use what the file's `DSS` carries.
    use_file_data: bool = true,
    /// Whether to look for time stamps that give an earlier time to check at.
    /// It takes `time_stamp_anchors`.
    use_time_stamps: bool = true,
    /// Whether to rely on a time stamp when nothing at hand says whether its
    /// authority was revoked. **Someone holding a revoked authority's key could
    /// then pass off an expired or revoked signer's signature as an old one.**
    /// A revocation that is found counts either way, and the report shows what
    /// was not checked.
    accept_unchecked_time_stamps: bool = false,
    /// The present time, in seconds since 1970 UTC.
    now: i64,
};

pub const Purpose = enum {
    /// A person's or organisation's signature on a document.
    signer,
    /// A time-stamping authority.
    time_stamp,
};

/// What a judge is asked. All of it is borrowed for the call, and **all but the
/// anchors, the trusted certificates and the time comes from an untrusted
/// source.**
pub const Request = struct {
    purpose: Purpose,
    /// The signer's certificate, from the integrity check's evidence.
    certificate: []const u8,
    /// The signature value and its format: the certificates and revocation data
    /// inside it may be used like the others here.
    format: verify.Format,
    value: []const u8,
    /// Anchors for `purpose`.
    anchors: []const []const u8,
    /// `Options.trusted_certificates`, empty when asked about a time stamp.
    trusted_certificates: []const []const u8,
    /// Help for building chains, **never trusted**: the caller's, then those of
    /// the signature dictionary's `/Cert` (whose first is the signer's), then the
    /// file's.
    certificates: [3][]const []const u8,
    crls: [2][]const []const u8,
    ocsps: [2][]const []const u8,
    /// Check at this time.
    time: i64,
    /// The present, from `Options.now`. It differs from `time` only when a past
    /// time is checked: revocation data may then be newer than `time`, never
    /// newer than this.
    now: i64,
    /// For `.time_stamp`: the latest time the token says it may have been made.
    /// **A revocation then voids the token** if it is dated at or before this,
    /// or counts whatever its date: a compromise, or for the authority's own
    /// certificate any reason but `unspecified`, `affiliationChanged`,
    /// `superseded` and `cessationOfOperation`, or no reason (RFC 3161 4). Any
    /// other revocation is `revoked_later`, even one dated before `time`.
    stamped: ?i64 = null,
    /// The signature's own limit on the certificates a chain may be built from
    /// (`verify.Evidence.certificate_limit`): intermediate certificates that match none of
    /// these are not used. Anchors are the caller's and are not limited.
    limit: ?[]const verify.CertHash = null,
};

/// Why a chain is not trusted.
pub const Distrust = enum {
    /// No path from the certificate reaches an anchor.
    no_anchor,
    expired,
    not_yet_valid,
    /// A certificate may not be used for this.
    wrong_purpose,
    /// An issuer is not allowed to issue certificates.
    not_an_issuer,
    /// A signature in the chain does not verify.
    bad_signature,
    /// A key or signature in the chain is too weak to rely on.
    too_weak,
    /// Anything else that makes the chain unacceptable.
    rejected,
};

pub const ChainNotChecked = enum {
    /// The signature is not intact, so its certificate vouches for nothing. Set
    /// by `check`.
    not_intact,
    /// The caller gave nothing to trust for this purpose. Set by `check`.
    no_anchors,
    /// The signature is not of these document bytes. Set by `check`.
    not_from_this_document,
    /// A certificate that the judge cannot read or does not handle.
    unsupported,
    /// The judge failed, or gave an answer that cannot be right.
    judge_failed,
};

/// How a trusted chain ends.
pub const Anchor = union(enum) {
    /// At `Request.anchors[i]`.
    anchor: usize,
    /// The signer's certificate is `Request.trusted_certificates[i]`.
    certificate: usize,
};

pub const Chain = union(enum) {
    trusted: Anchor,
    untrusted: Distrust,
    not_checked: ChainNotChecked,
};

pub const Revocation = union(enum) {
    /// Data that was verified says that no certificate of the chain below its
    /// anchor was revoked at the time checked, nor later as far as it knows.
    /// `as_of` is the oldest `thisUpdate` relied on: **it says nothing about
    /// later.**
    not_revoked: struct { as_of: i64 },
    /// Revoked at or before the time that matters, or in a way that counts
    /// whenever it was recorded (`any_date`): a compromised key, or what
    /// `Request.stamped` says of time stamp authorities.
    revoked: struct { at: i64, any_date: bool = false },
    /// Revoked after the time that matters, which is a past one: the time
    /// checked, or for a time stamp the time it was made.
    revoked_later: struct { at: i64 },
    /// **Not "not revoked":** there was no usable data for some certificate, or
    /// revocation was not looked at.
    not_checked,
};

pub const Outcome = struct {
    chain: Chain,
    revocation: Revocation = .not_checked,
};

/// A chain and revocation backend.
pub const Judge = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Names the backend in reports. It must outlive them.
        name: []const u8,
        /// Judges `request.certificate` for `request.purpose` at `request.time`.
        /// Whatever the answer holds is allocated from `a`, an arena. It keeps
        /// nothing of `request`.
        judge: *const fn (ptr: *anyopaque, a: Allocator, request: Request) Allocator.Error!Outcome,
    };
};

/// What gave the time that was checked at.
pub const TimeSource = enum {
    /// Nothing proves an earlier one.
    now,
    signature_time_stamp,
    document_time_stamp,
};

pub const StampStatus = enum {
    /// It proves that what it covers existed by its time.
    used,
    /// It is not intact, over what it must cover, with its certificate named.
    not_intact,
    /// A digest or key too weak to rely on (`verify.Weaknesses`).
    weak,
    /// Its time is after the present.
    in_the_future,
    /// Its time is after that of a later time stamp which covers it.
    out_of_order,
    /// Its authority's chain is not trusted, now or at its own time.
    untrusted,
    /// Its authority was revoked in a way that voids it.
    revoked,
    /// Nothing says whether its authority was revoked, and
    /// `Options.accept_unchecked_time_stamps` is false.
    revocation_unknown,
};

/// One time stamp that was looked at, whether or not it was used.
pub const Stamp = struct {
    from: union(enum) {
        /// One the signature itself carries.
        signature,
        /// The document time stamp at this index of the signatures.
        document: usize,
    },
    status: StampStatus,
    /// The latest time it says it may have been made: its time plus its
    /// accuracy. Null if it is not intact or is weak.
    time: ?i64 = null,
    chain: Chain = .{ .not_checked = .not_intact },
    revocation: Revocation = .not_checked,
};

/// At most this many time stamps of each kind are looked at.
pub const max_document_time_stamps = 32;
pub const max_signature_time_stamps = 8;

pub const Report = struct {
    /// The judge's name.
    judge: []const u8,
    chain: Chain,
    revocation: Revocation,
    /// The time the answers are for: `Options.now`, or the earliest that a time
    /// stamp which was used proves. **The time a signer claims is never used.**
    time: i64,
    time_from: TimeSource = .now,
    stamps: []const Stamp = &.{},
    /// False if some time stamps were not looked at, because there are too many.
    stamps_complete: bool = true,
    /// `verify.Evidence.certificate_bound`. **If false, a trusted name may not
    /// be the one the signer used:** another certificate with the same key could
    /// have been put in its place.
    certificate_bound: bool,
    /// False if some of the file's validation data was left out.
    file_data_complete: bool,
};

/// Whether the certificate of `s`, which `integrity` (a report of
/// `verify.check` for it) found intact, is trusted. `signatures` are the
/// document's, from `signature.list`: its document time stamps are among them,
/// and `verifier` checks those and the ones `s` carries. Allocate from an arena.
pub fn check(
    a: Allocator,
    doc: *Document,
    signatures: []const signature.Signature,
    s: signature.Signature,
    integrity: verify.Report,
    verifier: verify.Verifier,
    judge: Judge,
    options: Options,
) Allocator.Error!Report {
    var report: Report = .{
        .judge = judge.vtable.name,
        .chain = .{ .not_checked = .not_intact },
        .revocation = .not_checked,
        .time = options.now,
        .certificate_bound = false,
        .file_data_complete = true,
    };
    const evidence = switch (integrity.integrity) {
        .intact => |e| e,
        .altered, .not_checked => return report,
    };
    report.certificate_bound = evidence.certificate_bound;
    // The integrity report must be of this signature, in this document.
    const matches = verify.signedPieces(doc, s) != null and std.meta.eql(integrity.coverage, s.coverage);
    const format = if (s.sub_filter) |name| verify.Format.fromSubFilter(name) else null;
    if (!matches or format == null) {
        report.chain = .{ .not_checked = .not_from_this_document };
        return report;
    }

    const purpose: Purpose = if (format.? == .rfc3161) .time_stamp else .signer;
    const anchors = if (purpose == .signer) options.anchors else options.time_stamp_anchors;
    const direct: []const []const u8 = if (purpose == .signer) options.trusted_certificates else &.{};
    if (anchors.len == 0 and direct.len == 0) {
        report.chain = .{ .not_checked = .no_anchors };
        return report;
    }

    var store: dss.Store = .{};
    if (options.use_file_data) store = try dss.read(a, doc);
    report.file_data_complete = store.complete;

    const asking: Asking = .{ .a = a, .judge = judge, .options = options, .store = store };
    if (options.use_time_stamps and options.time_stamp_anchors.len > 0) {
        try asking.timeStamps(&report, doc, signatures, s, evidence, verifier);
    }

    var request = asking.request(purpose, evidence.certificate, format.?, s.value, s.certificates, report.time);
    request.anchors = anchors;
    request.trusted_certificates = direct;
    request.limit = evidence.certificate_limit;
    if (purpose == .time_stamp) {
        const made = evidence.stamped_time orelse {
            report.chain = .{ .not_checked = .unsupported };
            return report;
        };
        request.stamped = made +| evidence.stamped_accuracy;
    }
    const outcome = try asking.answer(request);
    report.chain = outcome.chain;
    report.revocation = outcome.revocation;
    return report;
}

/// The question `check` puts to a judge about the certificate of `s`, **at `options.now`**
/// (time stamps are not looked at): what a program needs to build the same chain, for
/// instance to see which revocation data to fetch (decision 0017). Null if `integrity` is not
/// of an intact signature of this document, or there are no anchors for it.
/// Allocate from an arena; the request borrows from `options`, the file and `s`.
pub fn requestFor(
    a: Allocator,
    doc: *Document,
    s: signature.Signature,
    integrity: verify.Report,
    options: Options,
) Allocator.Error!?Request {
    const evidence = switch (integrity.integrity) {
        .intact => |e| e,
        .altered, .not_checked => return null,
    };
    if (verify.signedPieces(doc, s) == null or !std.meta.eql(integrity.coverage, s.coverage)) return null;
    const format = verify.Format.fromSubFilter(s.sub_filter orelse return null) orelse return null;
    const purpose: Purpose = if (format == .rfc3161) .time_stamp else .signer;
    const anchors = if (purpose == .signer) options.anchors else options.time_stamp_anchors;
    const direct: []const []const u8 = if (purpose == .signer) options.trusted_certificates else &.{};
    if (anchors.len == 0 and direct.len == 0) return null;
    var store: dss.Store = .{};
    if (options.use_file_data) store = try dss.read(a, doc);
    const asking: Asking = .{ .a = a, .judge = undefined, .options = options, .store = store };
    var request = asking.request(purpose, evidence.certificate, format, s.value, s.certificates, options.now);
    request.anchors = anchors;
    request.trusted_certificates = direct;
    request.limit = evidence.certificate_limit;
    if (purpose == .time_stamp) request.stamped = (evidence.stamped_time orelse return null) +| evidence.stamped_accuracy;
    return request;
}

/// What every question to a judge shares.
const Asking = struct {
    a: Allocator,
    judge: Judge,
    options: Options,
    store: dss.Store,

    /// A question without anchors, which depend on the purpose.
    fn request(
        self: Asking,
        purpose: Purpose,
        certificate: []const u8,
        format: verify.Format,
        value: []const u8,
        certificates: []const []const u8,
        time: i64,
    ) Request {
        return .{
            .purpose = purpose,
            .certificate = certificate,
            .format = format,
            .value = value,
            .anchors = &.{},
            .trusted_certificates = &.{},
            .certificates = .{ self.options.certificates, certificates, self.store.certificates },
            .crls = .{ self.options.crls, self.store.crls },
            .ocsps = .{ self.options.ocsps, self.store.ocsps },
            .time = time,
            .now = self.options.now,
        };
    }

    /// The judge's answer, as far as it can be right.
    fn answer(self: Asking, question: Request) Allocator.Error!Outcome {
        const outcome = try self.judge.vtable.judge(self.judge.ptr, self.a, question);
        const acceptable = switch (outcome.chain) {
            .trusted => |end| switch (end) {
                .anchor => |i| i < question.anchors.len,
                // Only the signer's own certificate is trusted this way.
                .certificate => |i| i < question.trusted_certificates.len and
                    std.mem.eql(u8, question.trusted_certificates[i], question.certificate),
            },
            .untrusted => true,
            .not_checked => |why| switch (why) {
                .not_intact, .no_anchors, .not_from_this_document => false,
                .unsupported, .judge_failed => true,
            },
        };
        if (!acceptable) return .{ .chain = .{ .not_checked = .judge_failed } };
        // Without a trusted chain, nothing says whose revocation data counts.
        if (outcome.chain != .trusted) return .{ .chain = outcome.chain };
        const revocation: Revocation = switch (outcome.revocation) {
            // Data from the future.
            .not_revoked => |r| if (r.as_of > question.now) .not_checked else outcome.revocation,
            // A "later" revocation that is not later, or one yet to happen.
            .revoked_later => |r| if (r.at <= question.stamped orelse question.time)
                .{ .revoked = .{ .at = r.at } }
            else if (r.at > question.now) .not_checked else outcome.revocation,
            .revoked, .not_checked => outcome.revocation,
        };
        return .{ .chain = outcome.chain, .revocation = revocation };
    }

    /// Looks at the time stamps that cover `s`, and sets the report's time to
    /// the earliest that one of them proves (decision 0008).
    fn timeStamps(
        self: Asking,
        report: *Report,
        doc: *Document,
        signatures: []const signature.Signature,
        s: signature.Signature,
        evidence: verify.Evidence,
        verifier: verify.Verifier,
    ) Allocator.Error!void {
        var stamps: std.ArrayList(Stamp) = .empty;

        // The document time stamps that cover all that `s` signed, and its value.
        var covering: std.ArrayList(usize) = .empty;
        const signed_end = s.coverage.sound.end;
        for (signatures, 0..) |other, i| {
            const name = other.sub_filter orelse continue;
            if (verify.Format.fromSubFilter(name) != .rfc3161 or other.coverage != .sound) continue;
            if (other.coverage.sound.byte_range[1] >= signed_end) try covering.append(self.a, i);
        }
        // The newest first: each is judged at a time that those after it prove.
        std.mem.sort(usize, covering.items, signatures, newer);
        if (covering.items.len > max_document_time_stamps) {
            covering.items.len = max_document_time_stamps;
            report.stamps_complete = false;
        }
        for (covering.items) |i| {
            const other = signatures[i];
            // `verify.check` also makes sure it is of this document.
            const found = try verify.check(self.a, doc, other, verifier);
            const proven = earliest(stamps.items, signatures, other.coverage.sound.end);
            var stamp = try self.timeStamp(.{ .integrity = found.integrity, .weak = found.weak }, other.value, other.certificates, proven);
            stamp.from = .{ .document = i };
            try stamps.append(self.a, stamp);
        }

        // Those `s` carries. Every document time stamp above covers them.
        const proven = earliest(stamps.items, signatures, signed_end);
        var carried = evidence.time_stamps;
        if (carried.len > max_signature_time_stamps) {
            carried = carried[0..max_signature_time_stamps];
            report.stamps_complete = false;
        }
        for (carried) |held| {
            const found = try verify.ask(self.a, verifier, .{ .format = .rfc3161, .value = held.token, .signed = .{ held.covers, "" } });
            try stamps.append(self.a, try self.timeStamp(found, held.token, &.{}, proven));
        }

        for (stamps.items) |stamp| {
            if (stamp.status != .used or stamp.time.? >= report.time) continue;
            report.time = stamp.time.?;
            report.time_from = switch (stamp.from) {
                .signature => .signature_time_stamp,
                .document => .document_time_stamp,
            };
        }
        report.stamps = stamps.items;
    }

    /// Whether one time stamp can be relied on. `proven` is the earliest time by
    /// which a later one shows that it existed.
    fn timeStamp(
        self: Asking,
        found: verify.Answer,
        token: []const u8,
        certificates: []const []const u8,
        proven: ?i64,
    ) Allocator.Error!Stamp {
        var stamp: Stamp = .{ .from = .signature, .status = .not_intact };
        const evidence = switch (found.integrity) {
            .intact => |e| e,
            .altered, .not_checked => return stamp,
        };
        // RFC 3161 2.4.2 has the token name its certificate.
        if (!evidence.certificate_bound) return stamp;
        const made = evidence.stamped_time orelse return stamp;
        if (found.weak.any()) {
            stamp.status = .weak;
            return stamp;
        }
        const latest = made +| evidence.stamped_accuracy;
        stamp.time = latest;
        if (latest > self.options.now) {
            stamp.status = .in_the_future;
            return stamp;
        }
        if (proven) |by| if (made -| evidence.stamped_accuracy > by) {
            stamp.status = .out_of_order;
            return stamp;
        };

        var question = self.request(.time_stamp, evidence.certificate, .rfc3161, token, certificates, proven orelse self.options.now);
        question.anchors = self.options.time_stamp_anchors;
        question.limit = evidence.certificate_limit;
        question.stamped = latest;
        const outcome = try self.answer(question);
        stamp.chain = outcome.chain;
        stamp.revocation = outcome.revocation;
        stamp.status = .untrusted;
        if (outcome.chain != .trusted) return stamp;
        // The chain must also have held when the token was made.
        if (question.time != made) {
            question.time = made;
            const then = try self.answer(question);
            if (then.chain != .trusted) {
                stamp.chain = then.chain;
                stamp.revocation = .not_checked;
                return stamp;
            }
        }
        stamp.status = switch (outcome.revocation) {
            .revoked => .revoked,
            .not_checked => if (self.options.accept_unchecked_time_stamps) .used else .revocation_unknown,
            .not_revoked, .revoked_later => .used,
        };
        return stamp;
    }
};

fn newer(signatures: []const signature.Signature, a: usize, b: usize) bool {
    return signatures[a].coverage.sound.end > signatures[b].coverage.sound.end;
}

/// The earliest time proven for the first `end` bytes by a used document time
/// stamp among `stamps`.
fn earliest(stamps: []const Stamp, signatures: []const signature.Signature, end: u64) ?i64 {
    var found: ?i64 = null;
    for (stamps) |stamp| {
        if (stamp.status != .used) continue;
        const index = switch (stamp.from) {
            .document => |i| i,
            .signature => continue,
        };
        // Its first signed piece must hold all of those bytes.
        if (signatures[index].coverage.sound.byte_range[1] < end) continue;
        found = @min(stamp.time.?, found orelse stamp.time.?);
    }
    return found;
}
