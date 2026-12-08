// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Long-term validation data for signed PDFs (decision 0017). It takes a build with
//! `-Dopenssl=true`. **It fetches nothing**: it says what a signature's chain needs, a
//! program or a person gets it, and this adds it to the file.
//!
//!     pdfvalidate level IN.pdf
//!     pdfvalidate needed --anchor CERT... [--signature N] IN.pdf
//!     pdfvalidate add --anchor CERT... [--signature N] [--vri] [--cert F]... [--crl F]... [--ocsp F]... IN.pdf OUT.pdf
//!     pdfvalidate stamp --command PROGRAM [--hash sha256|sha384|sha512] IN.pdf OUT.pdf
//!
//! `level` says what each signature appears to have (B-B, B-T, B-LT or B-LTA), **from the
//! file's structure, not as a conformance check**. `needed` prints, for the signature's chain,
//! one line per place that speaks for a certificate's revocation: `crl URL`, or `ocsp URL
//! BASE64-REQUEST` (POST the decoded request as `application/ocsp-request`). **The URLs come
//! from certificates**: a script that opens them should refuse addresses on its own network
//! and bound time and size. `add` writes the DER (or PEM) files it is given to the file's
//! store, keeping only what speaks for the chain, and says what it refused. `stamp` adds a
//! document time stamp: PROGRAM is run with the name of a file that holds a DER time-stamp
//! request and must print the DER response (for instance `curl --data-binary @"$1" -H
//! 'Content-Type: application/timestamp-query' URL`). Anchors are the certificates trusted
//! (DER or PEM), so that a chain can be built. No file is overwritten.

const std = @import("std");
const pdf = @import("pdf");
const with_openssl = @import("build_options").openssl;

const usage =
    \\usage: pdfvalidate level IN.pdf
    \\       pdfvalidate needed --anchor CERT... [--signature N] IN.pdf
    \\       pdfvalidate add --anchor CERT... [--signature N] [--vri] [--cert F]... [--crl F]... [--ocsp F]... IN.pdf OUT.pdf
    \\       pdfvalidate stamp --command PROGRAM [--hash sha256|sha384|sha512] IN.pdf OUT.pdf
    \\
;

pub fn main(init: std.process.Init) !u8 {
    if (!with_openssl) {
        std.debug.print("pdfvalidate: needs a build with -Dopenssl=true\n", .{});
        return 2;
    }
    return run(init);
}

const Kind = enum { cert, crl, ocsp };

fn run(init: std.process.Init) !u8 {
    const backend = @import("pdf_openssl");
    const gpa = init.gpa;
    const io = init.io;
    const a = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(a))[1..];
    if (args.len < 2) {
        std.debug.print(usage, .{});
        return 2;
    }
    const command = args[0];
    const known = [_][]const u8{ "level", "needed", "add", "stamp" };
    for (known) |name| {
        if (std.mem.eql(u8, name, command)) break;
    } else {
        std.debug.print(usage, .{});
        return 2;
    }

    var anchor_files: std.ArrayList([]const u8) = .empty;
    var given: std.ArrayList(struct { Kind, []const u8 }) = .empty;
    var signature: usize = 0;
    var vri = false;
    var program: ?[]const u8 = null;
    var hash: backend.DocumentStamper.Hash = .sha256;
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len > 1 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--vri")) {
                vri = true;
                continue;
            }
            if (i + 1 >= args.len) {
                std.debug.print(usage, .{});
                return 2;
            }
            i += 1;
            const value = args[i];
            if (std.mem.eql(u8, arg, "--anchor")) {
                try anchor_files.append(a, value);
            } else if (std.mem.eql(u8, arg, "--cert")) {
                try given.append(a, .{ .cert, value });
            } else if (std.mem.eql(u8, arg, "--crl")) {
                try given.append(a, .{ .crl, value });
            } else if (std.mem.eql(u8, arg, "--ocsp")) {
                try given.append(a, .{ .ocsp, value });
            } else if (std.mem.eql(u8, arg, "--signature")) {
                signature = std.fmt.parseInt(usize, value, 10) catch {
                    std.debug.print("pdfvalidate: --signature wants a number\n", .{});
                    return 2;
                };
            } else if (std.mem.eql(u8, arg, "--command")) {
                program = value;
            } else if (std.mem.eql(u8, arg, "--hash")) {
                hash = std.meta.stringToEnum(@TypeOf(hash), value) orelse {
                    std.debug.print(usage, .{});
                    return 2;
                };
            } else {
                std.debug.print(usage, .{});
                return 2;
            }
            continue;
        }
        try rest.append(a, arg);
    }
    const writes = std.mem.eql(u8, command, "add") or std.mem.eql(u8, command, "stamp");
    if (rest.items.len != (if (writes) @as(usize, 2) else 1)) {
        std.debug.print(usage, .{});
        return 2;
    }
    if (std.mem.eql(u8, command, "stamp") and program == null) {
        std.debug.print(usage, .{});
        return 2;
    }

    const cwd = std.Io.Dir.cwd();
    var file = try cwd.openFile(io, rest.items[0], .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{}) catch |err| {
        std.debug.print("pdfvalidate: {s}: {t}\n", .{ rest.items[0], err });
        return 1;
    };
    defer doc.deinit();

    if (std.mem.eql(u8, command, "stamp")) {
        var tool: Command = .{ .io = io, .program = program.?, .path = try std.fmt.allocPrint(a, "{s}.tsq", .{rest.items[1]}) };
        var stamper: backend.DocumentStamper = .{ .stamper = .{ .ptr = &tool, .stamp = Command.ask }, .hash = hash };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        pdf.sign.documentTimeStamp(gpa, &doc, .{ .time = std.Io.Clock.now(.real, io).toSeconds() }, stamper.signer(), &out.writer) catch |err| {
            std.debug.print("pdfvalidate: {s}: no time stamp ({t})\n", .{ rest.items[0], err });
            return 1;
        };
        return save(io, rest.items[1], out.written());
    }

    const list = try pdf.pages.PageList.build(&doc);
    const found = try pdf.signature.list(a, &doc, list, .{});
    if (std.mem.eql(u8, command, "level")) {
        for (found, 0..) |_, n| {
            const level = try backend.validation.level(gpa, a, &doc, found, n);
            std.debug.print("{d}: {s}\n", .{ n, if (level) |l| switch (l) {
                .b_b => "B-B",
                .b_t => "B-T",
                .b_lt => "B-LT",
                .b_lta => "B-LTA",
            } else "no claim" });
        }
        return 0;
    }

    if (signature >= found.len) {
        std.debug.print("pdfvalidate: {s} has {d} signatures\n", .{ rest.items[0], found.len });
        return 1;
    }
    var anchors: std.ArrayList([]const u8) = .empty;
    for (anchor_files.items) |path| try anchors.append(a, try certificateOrDer(a, try cwd.readFileAlloc(io, path, a, .limited(1 << 20))));
    const integrity = try pdf.verify.check(a, &doc, found[signature], backend.verifier());
    const request = (try pdf.trust.requestFor(a, &doc, found[signature], integrity, .{
        .now = std.Io.Clock.now(.real, io).toSeconds(),
        .anchors = anchors.items,
    })) orelse {
        std.debug.print("pdfvalidate: signature {d} is not intact, or no anchor was given\n", .{signature});
        return 1;
    };

    if (std.mem.eql(u8, command, "needed")) {
        switch (try backend.validation.needed(a, request)) {
            .no_chain => {
                std.debug.print("pdfvalidate: no trusted chain for signature {d}\n", .{signature});
                return 1;
            },
            .needed => |n| {
                var stdout_buffer: [4096]u8 = undefined;
                var w = std.Io.File.stdout().writer(io, &stdout_buffer);
                for (n.items) |item| switch (item.source) {
                    .crl => try w.interface.print("crl {s}\n", .{item.url}),
                    .ocsp => {
                        const encoded = try a.alloc(u8, std.base64.standard.Encoder.calcSize(item.request.len));
                        try w.interface.print("ocsp {s} {s}\n", .{ item.url, std.base64.standard.Encoder.encode(encoded, item.request) });
                    },
                };
                try w.interface.flush();
                if (n.left_out > 0) std.debug.print("pdfvalidate: {d} URLs left out (other schemes, too long, or too many)\n", .{n.left_out});
            },
        }
        return 0;
    }

    // add
    var certificates: std.ArrayList([]const u8) = .empty;
    var crls: std.ArrayList([]const u8) = .empty;
    var ocsps: std.ArrayList([]const u8) = .empty;
    for (given.items) |entry| {
        const bytes = try cwd.readFileAlloc(io, entry[1], a, .limited(16 << 20));
        const der = try certificateOrDer(a, bytes);
        try switch (entry[0]) {
            .cert => certificates.append(a, der),
            .crl => crls.append(a, der),
            .ocsp => ocsps.append(a, der),
        };
    }
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const result = backend.validation.add(gpa, a, &doc, request, .{
        .certificates = certificates.items,
        .crls = crls.items,
        .ocsps = ocsps.items,
    }, .{ .vri = vri }, &out.writer) catch |err| {
        std.debug.print("pdfvalidate: {s}: nothing added ({t})\n", .{ rest.items[0], err });
        return 1;
    };
    switch (result) {
        .no_chain => {
            std.debug.print("pdfvalidate: no trusted chain for signature {d}\n", .{signature});
            return 1;
        },
        .written => |refused| {
            for (refused) |r| std.debug.print("pdfvalidate: refused {t} {d}: {t}\n", .{ r.kind, r.index, r.why });
            // The rest is saved; the exit status says that something was left out.
            const saved = try save(io, rest.items[1], out.written());
            return if (refused.len > 0) 1 else saved;
        },
    }
    return save(io, rest.items[1], out.written());
}

fn save(io: std.Io, path: []const u8, bytes: []const u8) !u8 {
    // Never over a file that is there.
    var made = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer made.close(io);
    try made.writeStreamingAll(io, bytes);
    return 0;
}

/// The bytes as they are, or the first PEM block's contents.
fn certificateOrDer(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const begin = std.mem.indexOf(u8, bytes, "-----BEGIN ") orelse return bytes;
    const body_start = std.mem.indexOfScalarPos(u8, bytes, begin, '\n') orelse return bytes;
    const end = std.mem.indexOfPos(u8, bytes, body_start, "-----END ") orelse return bytes;
    var text: std.ArrayList(u8) = .empty;
    for (bytes[body_start..end]) |ch| if (!std.ascii.isWhitespace(ch)) try text.append(a, ch);
    const size = std.base64.standard.Decoder.calcSizeForSlice(text.items) catch return bytes;
    const out = try a.alloc(u8, size);
    std.base64.standard.Decoder.decode(out, text.items) catch return bytes;
    return out;
}

/// A time stamp service reached through a program the user names.
const Command = struct {
    io: std.Io,
    program: []const u8,
    path: []const u8,

    fn ask(ptr: *anyopaque, a: std.mem.Allocator, request: []const u8) error{ OutOfMemory, TimeStampUnavailable }![]const u8 {
        const self: *Command = @ptrCast(@alignCast(ptr));
        const cwd = std.Io.Dir.cwd();
        cwd.writeFile(self.io, .{ .sub_path = self.path, .data = request, .flags = .{ .exclusive = true } }) catch return error.TimeStampUnavailable;
        defer cwd.deleteFile(self.io, self.path) catch {};
        const result = std.process.run(a, self.io, .{
            .argv = &.{ self.program, self.path },
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 16),
        }) catch return error.TimeStampUnavailable;
        switch (result.term) {
            .exited => |code| if (code != 0) return error.TimeStampUnavailable,
            else => return error.TimeStampUnavailable,
        }
        return result.stdout;
    }
};
