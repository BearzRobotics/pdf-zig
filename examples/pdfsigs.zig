// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Lists the signatures of a PDF, what each claims and covers, and what changed
//! afterwards. Built with `-Dopenssl=true`, it also says whether the signed bytes
//! are unaltered and, given certificates to trust (DER files), whether the
//! signer's chain reaches one and what the revocation data at hand says about it.
//! It fetches nothing. **Without certificates to trust it says nothing about trust
//! or revocation.** The time checked is the present, or an earlier one that a time
//! stamp proves, which takes -A.
//!     pdfsigs [OPTIONS] IN.pdf
//!     pdfsigs [OPTIONS] IN.pdf N OUT.pdf    save what signature N covers
//! Options: -p PASSWORD; -a CERT.der, trust it for signers; -A CERT.der, trust
//! it for time stamps. -a and -A may be given more than once. -u, rely on time
//! stamps even where nothing says whether their authority was revoked.

const std = @import("std");
const pdf = @import("pdf");
const with_openssl = @import("build_options").openssl;

fn verification(a: std.mem.Allocator, doc: *pdf.Document, found: []const pdf.signature.Signature, s: pdf.signature.Signature, options: pdf.trust.Options, w: *std.Io.Writer) !void {
    if (!with_openssl) return;
    const report = try pdf.verify.check(a, doc, s, @import("pdf_openssl").verifier());
    const asked = options.anchors.len > 0 or options.time_stamp_anchors.len > 0;
    switch (report.integrity) {
        .intact => |e| {
            try w.print("   integrity: intact ({t}, {t} {d} bits){s}\n", .{ e.digest, e.key.kind, e.key.bits, if (asked) "" else ". WHO SIGNED IS NOT CHECKED" });
            if (report.weak.any()) try w.print("   WEAK ALGORITHM:{s}{s}\n", .{ if (report.weak.digest) " digest" else "", if (report.weak.key) " key" else "" });
        },
        .altered => try w.writeAll("   integrity: ALTERED, or the signature is not this certificate's\n"),
        .not_checked => |why| try w.print("   integrity: not checked ({t})\n", .{why}),
    }
    if (!asked) return;
    const backend = @import("pdf_openssl");
    const trusted = try pdf.trust.check(a, doc, found, s, report, backend.verifier(), backend.judge(), options);
    for (trusted.stamps) |stamp| {
        switch (stamp.from) {
            .signature => try w.writeAll("   time stamp carried by the signature"),
            .document => |i| try w.print("   time stamp over the document (signature {d})", .{i + 1}),
        }
        if (stamp.time) |t| try w.print(" of {f}", .{Day{ .seconds = t }});
        switch (stamp.status) {
            .used => try w.print(": used{s}\n", .{if (stamp.revocation == .not_checked) ", THOUGH ITS AUTHORITY'S REVOCATION IS NOT CHECKED" else ""}),
            .untrusted => switch (stamp.chain) {
                .untrusted => |why| try w.print(": not used, its authority is not trusted ({t})\n", .{why}),
                else => try w.writeAll(": not used, its authority could not be checked\n"),
            },
            else => try w.print(": not used ({t})\n", .{stamp.status}),
        }
    }
    if (!trusted.stamps_complete) try w.writeAll("   more time stamps were not looked at\n");
    if (trusted.chain != .not_checked) switch (trusted.time_from) {
        .now => try w.writeAll("   checked at: the present\n"),
        .signature_time_stamp, .document_time_stamp => try w.print("   checked at: {f}, which a time stamp proves\n", .{Day{ .seconds = trusted.time }}),
    };
    switch (trusted.chain) {
        .trusted => {
            try w.writeAll("   chain: reaches a certificate you trust\n");
            switch (trusted.revocation) {
                .not_revoked => |r| try w.print("   revocation: not revoked, by data from {f}, which says nothing of later\n", .{Day{ .seconds = r.as_of }}),
                .revoked => |r| try w.print("   revocation: REVOKED on {f}{s}\n", .{ Day{ .seconds = r.at }, if (r.any_date) ", in a way that also voids what came before" else "" }),
                .revoked_later => |r| try w.print("   revocation: revoked on {f}, after the time checked\n", .{Day{ .seconds = r.at }}),
                .not_checked => try w.writeAll("   revocation: NOT CHECKED, for want of usable data\n"),
            }
        },
        .untrusted => |why| try w.print("   chain: NOT TRUSTED ({t})\n", .{why}),
        .not_checked => |why| try w.print("   chain: not checked ({t})\n", .{why}),
    }
}

/// A date in UTC. The times printed come from the file, so any may be given.
const Day = struct {
    seconds: i64,

    pub fn format(self: Day, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // 1970 to the end of 9999.
        const secs: u64 = @intCast(std.math.clamp(self.seconds, 0, 253402300799));
        const year = (std.time.epoch.EpochSeconds{ .secs = secs }).getEpochDay().calculateYearDay();
        const month = year.calculateMonthDay();
        try w.print("{d}-{d:0>2}-{d:0>2}", .{ year.year, month.month.numeric(), month.day_index + 1 });
    }
};

/// Text from a file, with control characters, which could redraw a terminal,
/// shown as `?`.
fn printable(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var view = std.unicode.Utf8View.init(s) catch return "(not text)";
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const c = std.unicode.utf8Decode(slice) catch 0;
        // C0, delete, C1, and the controls that reorder text.
        const control = c < 0x20 or (c >= 0x7f and c < 0xa0) or (c >= 0x200b and c <= 0x200f) or
            (c >= 0x202a and c <= 0x202e) or (c >= 0x2066 and c <= 0x2069);
        try out.appendSlice(a, if (control) "?" else slice);
    }
    return out.items;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const a = init.arena.allocator();
    var args: []const [:0]const u8 = try init.minimal.args.toSlice(a);
    var password: []const u8 = "";
    var anchors: std.ArrayList([]const u8) = .empty;
    var stamp_anchors: std.ArrayList([]const u8) = .empty;
    var unchecked = false;
    while (args.len > 2) : (args = args[2..]) {
        if (std.mem.eql(u8, args[1], "-u")) {
            unchecked = true;
            args = args[1..];
            if (args.len <= 2) break;
        }
        if (std.mem.eql(u8, args[1], "-p")) {
            password = args[2];
        } else if (std.mem.eql(u8, args[1], "-a") or std.mem.eql(u8, args[1], "-A")) {
            const der = try std.Io.Dir.cwd().readFileAlloc(io, args[2], a, .limited(1 << 20));
            try (if (args[1][1] == 'a') &anchors else &stamp_anchors).append(a, der);
        } else break;
    }
    if ((args.len != 2 and args.len != 4) or (!with_openssl and anchors.items.len + stamp_anchors.items.len > 0)) {
        std.debug.print("usage: pdfsigs [-p PASSWORD] [-a CERT.der] [-A CERT.der] [-u] IN.pdf [N OUT.pdf]\n" ++
            "-a and -A need a build with -Dopenssl=true\n", .{});
        return 2;
    }
    var file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = try pdf.Document.openReader(gpa, &reader.interface, .{ .password = password });
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    const found = try pdf.signature.list(a, &doc, list, .{ .password = password });

    if (args.len == 4) {
        const n = std.fmt.parseInt(usize, args[2], 10) catch 0;
        if (n == 0 or n > found.len) {
            std.debug.print("pdfsigs: no signature {s}\n", .{args[2]});
            return 1;
        }
        const bytes = pdf.signature.signedRevision(&doc, found[n - 1]) orelse {
            std.debug.print("pdfsigs: the coverage of signature {d} is not sound\n", .{n});
            return 1;
        };
        var out = try std.Io.Dir.cwd().createFile(io, args[3], .{ .exclusive = true });
        defer out.close(io);
        try out.writeStreamingAll(io, bytes);
        return 0;
    }

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    const options: pdf.trust.Options = .{
        .anchors = anchors.items,
        .time_stamp_anchors = stamp_anchors.items,
        .accept_unchecked_time_stamps = unchecked,
        .now = std.Io.Clock.now(.real, io).toSeconds(),
    };
    const caveat = if (anchors.items.len + stamp_anchors.items.len > 0)
        "Nothing is fetched: revocation rests on the data at hand."
    else if (with_openssl) "No signer is checked: nothing here is known to be genuine." else "Nothing here is verified.";
    try w.print("{d} signature(s). {s}\n", .{ found.len, caveat });
    for (found, 1..) |s, n| {
        try w.print("\n{d}. {t}", .{ n, s.kind });
        if (s.field_name.len > 0) try w.print(" in field \"{s}\"", .{try printable(a, s.field_name)});
        if (s.in_permissions) try w.writeAll(", named by the document's permissions");
        try w.writeByte('\n');
        if (s.kind == .certification) try w.print("   allows: {s}\n", .{if (s.allowed) |allowed| @tagName(allowed) else "(unknown level)"});
        if (s.lock) |lock| try w.print("   locks fields: {t}, {d} named{s}\n", .{ lock.action, lock.fields.len, if (lock.complete) "" else " (more left out)" });
        inline for (.{ "name", "date", "reason", "location", "contact" }) |key| {
            if (@field(s.claims, key)) |v| try w.print("   claimed {s}: {s}\n", .{ key, try printable(a, v) });
        }
        if (s.sub_filter) |v| try w.print("   format: {s}\n", .{try printable(a, v)});
        switch (s.coverage) {
            .sound => |c| {
                try w.print("   covers the first {d} of {d} bytes, all but its own value\n", .{ c.end, doc.data.len });
                const r = c.byte_range;
                try w.print("   byte range: {d} {d} {d} {d}\n", .{ r[0], r[1], r[2], r[3] });
            },
            .unsound => |defect| try w.print("   COVERAGE NOT SOUND: {t}\n", .{defect}),
        }
        try verification(a, &doc, found, s, options, w);
        switch (s.after) {
            .unknown => {},
            .nothing => try w.writeAll("   nothing follows the signed bytes\n"),
            .changed => |c| {
                try w.print("   CHANGED AFTER SIGNING: {d} bytes follow", .{c.bytes});
                if (c.trailer) try w.writeAll("; the trailer points elsewhere");
                try w.writeByte('\n');
                for (c.objects[0..@min(c.objects.len, 20)]) |change| try w.print("     object {d} {t}\n", .{ change.num, change.kind });
                const more = c.objects.len -| 20 + c.omitted;
                if (more > 0) try w.print("     and {d} more\n", .{more});
                if (c.objects.len == 0) try w.writeAll("     no object entry differs; some readers may still show the added bytes\n");
            },
        }
    }
    try w.flush();
    return 0;
}
