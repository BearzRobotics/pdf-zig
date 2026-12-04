// SPDX-License-Identifier: LGPL-2.0-or-later
//! Prints the document information of a PDF file, one `Key: value` line each (decision 0016):
//!
//!     zig build && zig-out/bin/pdfmeta FILE.pdf
//!
//! Page labels and attachments are added as they are built.

const std = @import("std");
const pdf = @import("pdf");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: pdfmeta FILE\n", .{});
        return 2;
    }
    var file = std.Io.Dir.cwd().openFile(io, args[1], .{}) catch |err| {
        std.debug.print("pdfmeta: cannot open {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{}) catch |err| {
        std.debug.print("pdfmeta: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    const info = try pdf.docinfo.read(arena.allocator(), &doc);
    inline for (.{ "title", "author", "subject", "keywords", "creator", "producer", "created", "modified" }) |field| {
        const value = @field(info, field);
        if (value.len > 0) try w.print("{s}: {s}\n", .{ field, value });
    }
    try w.flush();
    return 0;
}
