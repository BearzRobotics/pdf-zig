// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Prints what pdf-zig sees in a PDF file, and decodes every stream:
//!
//!     zig build && zig-out/bin/pdfinfo FILE.pdf [-r | -a]
//!
//! `-r` interprets every page and decodes its images; `-a` prints the actions
//! and scripts the file holds, running none of them.

const std = @import("std");
const pdf = @import("pdf");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: pdfinfo FILE [-r | -a]\n", .{});
        return 2;
    }
    var file = std.Io.Dir.cwd().openFile(io, args[1], .{}) catch |err| {
        std.debug.print("pdfinfo: cannot open {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = pdf.Document.openReader(gpa, &reader.interface, .{}) catch |err| {
        std.debug.print("pdfinfo: {s}: {s}\n", .{ args[1], @errorName(err) });
        return 1;
    };
    defer doc.deinit();

    var streams: usize = 0;
    var failed: usize = 0;
    var image_codecs: usize = 0;
    var it = doc.xref.keyIterator();
    var nums: std.ArrayList(u32) = .empty;
    defer nums.deinit(gpa);
    while (it.next()) |k| try nums.append(gpa, k.*);
    for (nums.items) |n| {
        const o = doc.getObject(n);
        if (o != .stream) continue;
        streams += 1;
        const r = doc.decodeStream(o.stream) catch {
            failed += 1;
            continue;
        };
        if (r.rest.len > 0) image_codecs += 1;
    }
    const list = try pdf.pages.PageList.build(&doc);
    if (args.len > 2 and std.mem.eql(u8, args[2], "-a")) try printActions(init.arena.allocator(), &doc, list);
    // With -r every page is interpreted (graphics on): a robustness check.
    var render_errors: usize = 0;
    var commands: usize = 0;
    if (args.len > 2 and std.mem.eql(u8, args[2], "-r")) {
        var rend = pdf.Renderer.init(&doc, .{});
        defer rend.deinit();
        for (0..list.entries.len) |n| {
            const page = pdf.pages.page(&doc, list, n) orelse continue;
            var dl = rend.render(gpa, page) catch {
                render_errors += 1;
                continue;
            };
            commands += dl.commands.len;
            // Decode every image too (JPEG and the like are left to a codec).
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            for (dl.commands) |c| if (c == .image) {
                _ = pdf.image.decode(&doc, scratch.allocator(), c.image) catch {
                    render_errors += 1;
                };
                _ = scratch.reset(.retain_capacity);
            };
            dl.deinit();
        }
        std.debug.print("rendered: commands={d} page-errors={d}\n", .{ commands, render_errors });
    }
    std.debug.print("{s}: pages={d} objects={d} streams={d} undecodable={d} image-codec-streams={d} repaired={} tagged={}\n", .{
        args[1], list.entries.len, doc.xref.count(), streams, failed, image_codecs, doc.repaired, pdf.structure.isTagged(&doc),
    });
    return @intFromBool(render_errors > 0);
}

fn printActions(a: std.mem.Allocator, doc: *pdf.Document, list: pdf.pages.PageList) !void {
    var actions: pdf.action.Reader = .init(a, doc, list);
    defer actions.deinit();
    for (try actions.documentScripts()) |s| {
        std.debug.print("document script ", .{});
        printSafe(s.name);
        std.debug.print(":\n", .{});
        printSafe(s.source);
        std.debug.print("\n", .{});
    }
    print("document", try actions.catalogActions());
    for (0..list.entries.len) |n| {
        const page = pdf.pages.page(doc, list, n) orelse continue;
        var buf: [64]u8 = undefined;
        print(try std.fmt.bufPrint(&buf, "page {d}", .{n + 1}), try actions.pageActions(page));
        for (try pdf.annot.list(a, doc, page)) |item| {
            if (item.num == 0) continue;
            const where = try std.fmt.bufPrint(&buf, "page {d} object {d}", .{ n + 1, item.num });
            print(where, try actions.actionsOfObject(item.num));
        }
    }
}

fn print(where: []const u8, found: []const pdf.action.Triggered) void {
    for (found) |t| for (t.actions) |x| {
        std.debug.print("{s} {s}: {s}", .{ where, @tagName(t.trigger), @tagName(x) });
        switch (x) {
            .javascript => |s| {
                std.debug.print("\n", .{});
                printSafe(s);
            },
            .uri => |u| {
                std.debug.print(" ", .{});
                printSafe(u.uri);
            },
            .named, .other, .transition => |s| {
                std.debug.print(" ", .{});
                printSafe(s);
            },
            else => {},
        }
        std.debug.print("\n", .{});
    };
}

/// Text from the file: control characters would reach the terminal.
fn printSafe(s: []const u8) void {
    var it = (std.unicode.Utf8View.init(s) catch return).iterator();
    while (it.nextCodepointSlice()) |c| {
        const code = std.unicode.utf8Decode(c) catch continue;
        // A script's lines end in CR as often as in LF.
        if (code == '\n' or code == '\r') {
            std.debug.print("\n", .{});
        } else if (code == '\t' or (code >= 0x20 and code != 0x7f and (code < 0x80 or code > 0x9f))) {
            std.debug.print("{s}", .{c});
        } else std.debug.print("?", .{});
    }
}
