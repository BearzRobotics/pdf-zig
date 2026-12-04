// SPDX-License-Identifier: LGPL-2.0-or-later
//! Prints the document information of a PDF file, one `key: value` line each, and its page labels
//! (decision 0016):
//!
//!     zig build && zig-out/bin/pdfmeta FILE.pdf [--labels]
//!
//! `page-labels: N ranges` says that the file has labels of its own; with `--labels` every page's
//! label follows, a line `label PAGE: TEXT` each (PAGE from 1). Attachments are added as built.

const std = @import("std");
const pdf = @import("pdf");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 3 or (args.len == 3 and !std.mem.eql(u8, args[2], "--labels"))) {
        std.debug.print("usage: pdfmeta FILE [--labels]\n", .{});
        return 2;
    }
    const all_labels = args.len == 3;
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
    const labels = try pdf.labels.read(arena.allocator(), &doc);
    const own = labels.ranges.len > 1 or !std.meta.eql(labels.ranges[0], pdf.labels.default_range);
    if (own) try w.print("page-labels: {d} ranges\n", .{labels.ranges.len});
    if (all_labels) {
        const list = try pdf.pages.PageList.build(&doc);
        for (0..list.entries.len) |page| try w.print("label {d}: {s}\n", .{ page + 1, try labels.label(arena.allocator(), page) });
    }
    try w.flush();
    return 0;
}
