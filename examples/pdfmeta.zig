// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Prints the document information of a PDF file, one `key: value` line each, and its page labels
//! (decision 0016):
//!
//!     zig build && zig-out/bin/pdfmeta FILE.pdf [--labels] [--attachments]
//!
//! `page-labels: N ranges` says that the file has labels of its own; with `--labels` every page's
//! label follows, a line `label PAGE: TEXT` each (PAGE from 1). With `--attachments` each embedded
//! file is a line `attachment N: NAME | FILE NAME | SIZE` (the size of the data when it is decoded,
//! up to 64 MiB, else `-`), then one `annotation file PAGE: FILE NAME | SIZE` for the files of file
//! attachment annotations. **Never use an attachment's name as a path without checking it.**

const std = @import("std");
const pdf = @import("pdf");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var all_labels = false;
    var all_attachments = false;
    if (args.len < 2) {
        std.debug.print("usage: pdfmeta FILE [--labels] [--attachments]\n", .{});
        return 2;
    }
    for (args[2..]) |flag| {
        if (std.mem.eql(u8, flag, "--labels")) {
            all_labels = true;
        } else if (std.mem.eql(u8, flag, "--attachments")) {
            all_attachments = true;
        } else {
            std.debug.print("usage: pdfmeta FILE [--labels] [--attachments]\n", .{});
            return 2;
        }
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
    if (try pdf.xmp.read(arena.allocator(), &doc)) |x| {
        try w.print("xmp: {d} bytes\n", .{x.raw.len});
        inline for (.{ "title", "description", "creator_tool", "producer", "keywords", "create_date", "modify_date", "pdfa_part", "pdfa_conformance" }) |field| {
            const value = @field(x, field);
            if (value.len > 0) try w.print("xmp-{s}: {s}\n", .{ field, value });
        }
        inline for (.{ "creators", "subjects", "languages" }) |field| {
            for (@field(x, field)) |value| try w.print("xmp-{s}: {s}\n", .{ field, value });
        }
    }
    {
        const list = try pdf.pages.PageList.build(&doc);
        const v = try pdf.viewer.read(arena.allocator(), &doc, list);
        try w.print("page-layout: {t}\npage-mode: {t}\ndirection: {t}\n", .{ v.page_layout, v.page_mode, v.direction });
        if (v.open) |o| switch (o) {
            .page => |d| try w.print("open: page {d}\n", .{d.page + 1}),
            .uri => try w.print("open: a URI\n", .{}),
            .named => |n| try w.print("open: named {s}\n", .{n}),
            .unsupported => |n| try w.print("open: {s}\n", .{n}),
        };
    }
    const labels = try pdf.labels.read(arena.allocator(), &doc);
    const own = labels.ranges.len > 1 or !std.meta.eql(labels.ranges[0], pdf.labels.default_range);
    if (own) try w.print("page-labels: {d} ranges\n", .{labels.ranges.len});
    if (all_labels) {
        const list = try pdf.pages.PageList.build(&doc);
        for (0..list.entries.len) |page| try w.print("label {d}: {s}\n", .{ page + 1, try labels.label(arena.allocator(), page) });
    }
    if (all_attachments) {
        const found = try pdf.attachments.list(arena.allocator(), &doc, .{ .annotations = true });
        var n: usize = 0;
        for (found) |att| {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const size: ?usize = if (pdf.attachments.extract(scratch.allocator(), &doc, att, 64 << 20)) |data| data.len else |_| null;
            if (att.source == .document) {
                n += 1;
                try w.print("attachment {d}: {s} | {s} | ", .{ n, att.name, att.file_name });
            } else try w.print("annotation file {d}: {s} | ", .{ (att.page orelse 0) + 1, att.file_name });
            if (size) |s| try w.print("{d}\n", .{s}) else try w.print("-\n", .{});
        }
    }
    try w.flush();
    return 0;
}
