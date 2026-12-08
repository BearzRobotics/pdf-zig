// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Prints the text of a PDF:  zig build && zig-out/bin/pdftext [-raw] FILE.pdf [PAGE]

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
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-raw")) {
            raw = true;
        } else if (std.mem.eql(u8, a, "-p") and i + 1 < args.len) {
            i += 1;
            password = args[i];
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
        std.debug.print("usage: pdftext [-raw] [-p PASSWORD] FILE [PAGE]\n", .{});
        return 2;
    };
    var file = try std.Io.Dir.cwd().openFile(io, file_path, .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{ .password = password, .cmaps = cmaps() }) catch |err| {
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

/// The predefined CMaps of CJK fonts, when built with `-Dcjk=true`.
fn cmaps() ?pdf.cmap.Provider {
    if (!@import("build_options").cjk) return null;
    return @import("pdf_cjk").provider();
}
