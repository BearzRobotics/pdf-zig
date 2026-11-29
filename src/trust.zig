// SPDX-License-Identifier: LGPL-2.0-or-later
//! Whether an intact signature's certificate leads to someone the caller
//! trusts, and whether it was revoked, through a judge the program supplies
//! (decision 0008, step S3). pdf-zig builds no chains itself and **fetches
//! nothing**.
//!
//! **Experimental**, like `verify`. There is no single "valid": integrity,
//! chain, revocation and the time they were checked at are separate answers.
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
    /// Revoked at or before the time checked, or because a key was compromised,
    /// whenever that was recorded.
    revoked: struct { at: i64, key_compromise: bool = false },
    /// Not revoked at the time checked, which is a past one, but revoked since.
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

pub const Report = struct {
    /// The judge's name.
    judge: []const u8,
    chain: Chain,
    revocation: Revocation,
    /// The time the answers are for. Trusted time stamps are not used yet, so
    /// it is `Options.now`. **The time a signer claims is never used.**
    time: i64,
    /// `verify.Evidence.certificate_bound`. **If false, a trusted name may not
    /// be the one the signer used:** another certificate with the same key could
    /// have been put in its place.
    certificate_bound: bool,
    /// False if some of the file's validation data was left out.
    file_data_complete: bool,
};

/// Whether the certificate of `s`, which `integrity` (a report of
/// `verify.check` for it) found intact, is trusted. Allocate from an arena.
pub fn check(
    a: Allocator,
    doc: *Document,
    s: signature.Signature,
    integrity: verify.Report,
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

    const outcome = try judge.vtable.judge(judge.ptr, a, .{
        .purpose = purpose,
        .certificate = evidence.certificate,
        .format = format.?,
        .value = s.value,
        .anchors = anchors,
        .trusted_certificates = direct,
        .certificates = .{ options.certificates, s.certificates, store.certificates },
        .crls = .{ options.crls, store.crls },
        .ocsps = .{ options.ocsps, store.ocsps },
        .time = options.now,
        .now = options.now,
    });

    report.chain = outcome.chain;
    const acceptable = switch (outcome.chain) {
        .trusted => |end| switch (end) {
            .anchor => |i| i < anchors.len,
            // Only the signer's own certificate is trusted this way.
            .certificate => |i| i < direct.len and std.mem.eql(u8, direct[i], evidence.certificate),
        },
        .untrusted => true,
        .not_checked => |why| switch (why) {
            .not_intact, .no_anchors, .not_from_this_document => false,
            .unsupported, .judge_failed => true,
        },
    };
    if (!acceptable) {
        report.chain = .{ .not_checked = .judge_failed };
        return report;
    }
    // Without a trusted chain, nothing says whose revocation data counts.
    if (outcome.chain == .trusted) {
        report.revocation = switch (outcome.revocation) {
            // Data from the future, or a later revocation that is not later.
            .not_revoked => |r| if (r.as_of > options.now) .not_checked else outcome.revocation,
            .revoked_later => |r| if (r.at <= options.now) .{ .revoked = .{ .at = r.at } } else .not_checked,
            .revoked, .not_checked => outcome.revocation,
        };
    }
    return report;
}
