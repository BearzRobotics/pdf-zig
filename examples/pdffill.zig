// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Lists the form fields of a PDF, or fills them:
//!     pdffill IN.pdf                       list the fields
//!     pdffill IN.pdf OUT.pdf name=value…   fill text fields; for a choice an option's value
//!                                          or text, for a check box "on" or "off", for a
//!                                          radio group the number of the button (0, 1, …)
//!     pdffill IN.pdf OUT.pdf --flatten     make the fields part of the pages (after any
//!                                          filling given before it)
//!     pdffill IN.pdf OUT.pdf --js name=value…
//!                                          fill text fields as a viewer that runs the file's
//!                                          form scripts would (built with `-Djs=true`). The
//!                                          scripts are untrusted, so they run in a second
//!                                          process of this program (decision 0026)

const std = @import("std");
const pdf = @import("pdf");
const build_options = @import("build_options");
const pdf_js = if (build_options.js) @import("pdf_js") else struct {};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // This program is its own script worker.
    if (build_options.js and args.len == 2 and std.mem.eql(u8, args[1], "--script-worker")) return pdf_js.worker.run(gpa, io);
    // Checked before anything is read: a mistake must not produce a file.
    var well_formed = args.len == 2 or args.len >= 4;
    for (args[@min(3, args.len)..]) |assign| {
        if (std.mem.indexOfScalar(u8, assign, '=') == null and !std.mem.eql(u8, assign, "--flatten") and !std.mem.eql(u8, assign, "--js")) well_formed = false;
    }
    if (!well_formed) {
        std.debug.print("usage: pdffill IN.pdf [OUT.pdf name=value...]\n", .{});
        return 2;
    }
    var in_file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer in_file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = in_file.reader(io, &buf);
    var doc = try pdf.Document.openReader(gpa, &reader.interface, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    const all = try pdf.form.fields(arena, &doc, list);

    if (args.len < 4) {
        for (all) |f| std.debug.print("{s}\t{s}\t\"{s}\"\t{d} widget(s)\n", .{ f.name, @tagName(f.kind), f.value, f.widgets.len });
        return 0;
    }
    var upd = try pdf.write.Update.init(gpa, &doc);
    defer upd.deinit();
    var flatten = false;
    var scripted = false;
    for (args[3..]) |assign| if (std.mem.eql(u8, assign, "--js")) {
        scripted = true;
    };
    if (scripted and !build_options.js) {
        std.debug.print("pdffill: built without -Djs=true\n", .{});
        return 2;
    }
    var session: if (build_options.js) ?*pdf_js.Session else void = if (build_options.js) null else {};
    defer if (build_options.js) if (session) |s| s.destroy();
    if (build_options.js) if (scripted) {
        const self_path = try std.process.executablePathAlloc(io, init.arena.allocator());
        session = try pdf_js.Session.create(gpa, io, &doc, list, .{ .isolation = .{ .worker = &.{ self_path, "--script-worker" } } });
        report(try session.?.open());
    };
    for (args[3..]) |assign| {
        if (std.mem.eql(u8, assign, "--js")) continue;
        if (std.mem.eql(u8, assign, "--flatten")) {
            flatten = true;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, assign, '=').?;
        const name = assign[0..eq];
        const value = assign[eq + 1 ..];
        var field: ?pdf.form.Field = null;
        for (all) |f| if (std.mem.eql(u8, f.name, name)) {
            field = f;
        };
        const f = field orelse {
            std.debug.print("pdffill: no field \"{s}\"\n", .{name});
            return 1;
        };
        if (build_options.js) if (session) |s| if (f.kind == .text or f.kind == .combo) {
            if (f.widgets.len == 0 or f.read_only) {
                std.debug.print("pdffill: \"{s}\" cannot be typed into\n", .{name});
                return 1;
            }
            const widget = f.widgets[0].num;
            const result = try s.dispatch(.{ .commit = .{ .widget = widget, .value = value } });
            report(result);
            // A script that refuses a value asks to stay in the field.
            for (result.changes) |c| if (c.widget == widget and c.focus) {
                std.debug.print("pdffill: the file's script refuses that value for \"{s}\"\n", .{name});
                return 1;
            };
            const unwritten = try pdf_js.apply(&upd, all, result.changes);
            if (unwritten > 0) std.debug.print("pdffill: {d} value(s) the scripts gave could not be written\n", .{unwritten});
            continue;
        };
        switch (f.kind) {
            .text, .combo => try pdf.form.setText(&upd, f, value),
            .list => try pdf.form.setChoice(&upd, f, value),
            .checkbox => {
                const on = std.mem.eql(u8, value, "on");
                if (!on and !std.mem.eql(u8, value, "off")) {
                    std.debug.print("pdffill: a check box takes \"on\" or \"off\", not \"{s}\"\n", .{value});
                    return 2;
                }
                try pdf.form.setChecked(&upd, f, 0, on);
            },
            .radio => try pdf.form.setChecked(&upd, f, try std.fmt.parseInt(usize, value, 10), true),
            else => {
                std.debug.print("pdffill: cannot fill a {s} field\n", .{@tagName(f.kind)});
                return 1;
            },
        }
    }
    if (flatten) {
        var total: pdf.flatten.Result = .{};
        for (0..list.entries.len) |i| {
            const result = try pdf.flatten.widgets(&upd, pdf.pages.page(&doc, list, i).?);
            total.flattened += result.flattened;
            total.kept += result.kept;
            total.unencodable += result.unencodable;
        }
        std.debug.print("pdffill: flattened {d} widget(s), left {d}\n", .{ total.flattened, total.kept });
        if (total.unencodable > 0) std.debug.print("pdffill: {d} of those left hold text that Helvetica cannot show\n", .{total.unencodable});
    }
    // Written beside the target and then renamed over it, so that a failure
    // leaves what was there, the input included if it is the target.
    var out_file = try std.Io.Dir.cwd().createFileAtomic(io, args[2], .{ .replace = true });
    defer out_file.deinit(io);
    var wbuf: [65536]u8 = undefined;
    var writer = out_file.file.writer(io, &wbuf);
    try upd.write(gpa, &writer.interface);
    try writer.interface.flush();
    try out_file.replace(io);
    return 0;
}

/// What the scripts asked for and said. None of it is performed.
fn report(result: if (build_options.js) pdf_js.session.Result else void) void {
    if (!build_options.js) return;
    for (result.requests) |request| switch (request) {
        .alert, .log, .script_error => |text| {
            std.debug.print("script {s}: ", .{@tagName(request)});
            // Control characters from the file would reach the terminal.
            for (text) |c| std.debug.print("{c}", .{if (c >= 0x20 and c != 0x7f or c == '\n') c else '?'});
            std.debug.print("\n", .{});
        },
        else => std.debug.print("script asks: {s}\n", .{@tagName(request)}),
    };
}
