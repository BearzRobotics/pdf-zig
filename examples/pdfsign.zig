// SPDX-License-Identifier: LGPL-2.0-or-later
//! Signs a PDF, invisibly. It takes a build with `-Dopenssl=true`.
//!     pdfsign [OPTIONS] KEY.p12 IN.pdf OUT.pdf
//!     pdfsign [OPTIONS] -c CERTS.pem KEY.pem IN.pdf OUT.pdf
//! Options: -w FILE, whose first line is the key's password (otherwise the
//! variable PDFSIGN_PASSWORD, otherwise none; **a password on the command line
//! would be seen by other users**); --pades, for ETSI.CAdES.detached;
//! --certify 1|2|3, a certification allowing no changes, forms and signing, or
//! those and annotations; --name, --reason and --location, which the signature
//! claims.
//!
//! It asks no time stamp service: pdf-zig makes no network requests.

const std = @import("std");
const pdf = @import("pdf");
const with_openssl = @import("build_options").openssl;

const usage =
    \\usage: pdfsign [-w PASSWORD-FILE] [--pades] [--certify 1|2|3] [--name TEXT]
    \\               [--reason TEXT] [--location TEXT] [-c CERTS.pem] KEY IN.pdf OUT.pdf
    \\
;

pub fn main(init: std.process.Init) !u8 {
    if (!with_openssl) {
        std.debug.print("pdfsign: needs a build with -Dopenssl=true\n", .{});
        return 2;
    }
    return run(init);
}

fn run(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const a = init.arena.allocator();
    var args: []const [:0]const u8 = (try init.minimal.args.toSlice(a))[1..];
    var options: pdf.sign.Options = .{ .time = std.Io.Clock.now(.real, io).toSeconds() };
    var password_file: ?[]const u8 = null;
    var certificates_file: ?[]const u8 = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        if (std.mem.eql(u8, args[0], "--pades")) {
            options.format = .cades_detached;
            args = args[1..];
            continue;
        }
        if (args.len < 2) break;
        const value = args[1];
        if (std.mem.eql(u8, args[0], "-w")) {
            password_file = value;
        } else if (std.mem.eql(u8, args[0], "-c")) {
            certificates_file = value;
        } else if (std.mem.eql(u8, args[0], "--name")) {
            options.claims.name = value;
        } else if (std.mem.eql(u8, args[0], "--reason")) {
            options.claims.reason = value;
        } else if (std.mem.eql(u8, args[0], "--location")) {
            options.claims.location = value;
        } else if (std.mem.eql(u8, args[0], "--certify")) {
            options.certify = if (std.mem.eql(u8, value, "1"))
                .nothing
            else if (std.mem.eql(u8, value, "2"))
                .forms_and_signing
            else if (std.mem.eql(u8, value, "3"))
                .forms_signing_and_annotations
            else
                break;
        } else break;
        args = args[2..];
    }
    if (args.len != 3) {
        std.debug.print(usage, .{});
        return 2;
    }

    const cwd = std.Io.Dir.cwd();
    var password: []const u8 = init.environ_map.get("PDFSIGN_PASSWORD") orelse "";
    if (password_file) |path| {
        const text = try cwd.readFileAlloc(io, path, a, .limited(4096));
        password = std.mem.sliceTo(std.mem.sliceTo(text, '\n'), '\r');
    }
    const backend = @import("pdf_openssl");
    const key_bytes = try cwd.readFileAlloc(io, args[0], a, .limited(1 << 20));
    var key = (if (certificates_file) |path|
        backend.SigningKey.fromPem(key_bytes, try cwd.readFileAlloc(io, path, a, .limited(1 << 20)), password)
    else
        backend.SigningKey.fromPkcs12(key_bytes, password)) catch |err| {
        std.debug.print("pdfsign: {s}: {t}\n", .{ args[0], err });
        return 1;
    };
    defer key.deinit();

    var file = try cwd.openFile(io, args[1], .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{}) catch |err| {
        std.debug.print("pdfsign: {s}: {t}\n", .{ args[1], err });
        return 1;
    };
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    pdf.sign.sign(gpa, &doc, options, key.signer(), &out.writer) catch |err| {
        std.debug.print("pdfsign: {s}: not signed ({t})\n", .{ args[1], err });
        return 1;
    };
    // Never over a file that is there.
    var made = try cwd.createFile(io, args[2], .{ .exclusive = true });
    defer made.close(io);
    try made.writeStreamingAll(io, out.written());
    return 0;
}
