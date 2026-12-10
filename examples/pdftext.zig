// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Prints the text of a PDF:  zig build && zig-out/bin/pdftext [-raw] FILE.pdf [PAGE]
//!
//! Built with `-Dopenssl=true`, `-cert FILE.p12` opens a file encrypted for
//! that certificate; the password of the PKCS #12 file is given with `-p`.

const std = @import("std");
const pdf = @import("pdf");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var raw = false;
    var path: ?[]const u8 = null;
    var only: ?usize = null;
    var password: []const u8 = "";
    var cert_path: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-raw")) {
            raw = true;
        } else if (std.mem.eql(u8, a, "-p") and i + 1 < args.len) {
            i += 1;
            password = args[i];
        } else if (std.mem.eql(u8, a, "-cert") and i + 1 < args.len) {
            i += 1;
            cert_path = args[i];
        } else if (path == null) {
            path = a;
        } else {
            only = std.fmt.parseInt(usize, a, 10) catch 0;
            if (only == 0) {
                std.debug.print("pdftext: not a page number: {s}\n", .{a});
                return 2;
            }
        }
    }
    const file_path = path orelse {
        std.debug.print("usage: pdftext [-raw] [-p PASSWORD] [-cert FILE.p12] FILE [PAGE]\n", .{});
        return 2;
    };
    var key: Recipient = .{};
    defer key.deinit();
    const certificate: ?pdf.crypt.Certificate = if (cert_path) |c| key.load(io, gpa, c, password) catch |err| {
        std.debug.print("pdftext: {s}: {s}\n", .{ c, @errorName(err) });
        return 1;
    } else null;
    var file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{ .password = password, .certificate = certificate, .cmaps = cmaps() }) catch |err| {
        std.debug.print("pdftext: {s}: {s}\n", .{ file_path, @errorName(err) });
        return 1;
    };
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    var rend = pdf.Renderer.init(&doc, .{ .graphics = false });
    defer rend.deinit();

    var out_buf: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    var failed_pages = false;
    var n: usize = 0;
    while (n < list.entries.len) : (n += 1) {
        if (only) |o| if (o != n + 1) continue;
        const page = pdf.pages.page(&doc, list, n) orelse continue;
        var dl = rend.render(gpa, page) catch |err| {
            std.debug.print("pdftext: page {d}: {s}\n", .{ n + 1, @errorName(err) });
            failed_pages = true;
            continue;
        };
        defer dl.deinit();
        const text = try pdf.text.extract(gpa, &dl, if (raw) .content else .reading);
        defer gpa.free(text);
        try w.writeAll(text);
        try w.writeAll("\x0c");
    }
    try w.flush();
    return @intFromBool(failed_pages);
}

/// The key of `-cert`, which takes `pdf_openssl`.
const Recipient = if (@import("build_options").openssl) struct {
    key: ?@import("pdf_openssl").RecipientKey = null,

    fn load(self: *@This(), io: std.Io, gpa: std.mem.Allocator, path: []const u8, password: []const u8) !pdf.crypt.Certificate {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
        defer gpa.free(bytes);
        self.key = try @import("pdf_openssl").RecipientKey.fromPkcs12(bytes, password);
        return self.key.?.certificate();
    }

    fn deinit(self: *@This()) void {
        if (self.key) |*k| k.deinit();
    }
} else struct {
    fn load(_: *@This(), _: std.Io, _: std.mem.Allocator, _: []const u8, _: []const u8) !pdf.crypt.Certificate {
        return error.BuiltWithoutOpenSsl;
    }

    fn deinit(_: *@This()) void {}
};

/// The predefined CMaps of CJK fonts, when built with `-Dcjk=true`.
fn cmaps() ?pdf.cmap.Provider {
    if (!@import("build_options").cjk) return null;
    return @import("pdf_cjk").provider();
}
