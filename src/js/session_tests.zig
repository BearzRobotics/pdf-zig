// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A document's form scripts as the user works (decision 0026, step D). The
//! events and their order are those of 12.6.3.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const session = @import("session.zig");
const Session = session.Session;

/// A one-page file of the objects `extra` (numbered from 4), with `catalog`.
fn file(a: Allocator, catalog: []const u8, page: []const u8, extra: []const []const u8) ![]const u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{catalog}));
    try bodies.append(a, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] {s} >>", .{page}));
    try bodies.appendSlice(a, extra);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    for (bodies.items, 1..) |body, n| try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ n, body });
    try out.appendSlice(a, "trailer\n<< /Root 1 0 R >>\n%%EOF\n");
    return out.items;
}

fn js(a: Allocator, script: []const u8) ![]const u8 {
    var hex: std.ArrayList(u8) = .empty;
    for (script) |c| try hex.print(a, "{X:0>2}", .{c});
    return std.fmt.allocPrint(a, "<< /S /JavaScript /JS <{s}> >>", .{hex.items});
}

fn text(a: Allocator, num_name: []const u8, value: []const u8, aa: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Type /Annot /Subtype /Widget /FT /Tx /Rect [0 0 50 20] /T ({s}) /V ({s}) {s} >>", .{ num_name, value, aa });
}

fn button(a: Allocator, name: []const u8, script: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /Rect [0 0 9 9] /T ({s}) /A {s} >>", .{ name, try js(a, script) });
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    doc: pdf.Document,
    s: *Session,

    fn open(self: *Fixture, catalog: []const u8, page: []const u8, extra: []const []const u8, options: session.Options) !void {
        const bytes = try file(self.arena.allocator(), catalog, page, extra);
        self.doc = try pdf.Document.open(testing.allocator, bytes, .{});
        errdefer self.doc.deinit();
        const list = try pdf.pages.PageList.build(&self.doc);
        self.s = try Session.create(testing.allocator, testing.io, &self.doc, list, options);
    }

    fn close(self: *Fixture) void {
        self.s.destroy();
        self.doc.deinit();
        self.arena.deinit();
    }
};

fn changeOf(r: session.Result, widget: u32) ?session.Change {
    var found: ?session.Change = null;
    for (r.changes) |c| if (c.widget == widget) {
        found = c;
    };
    return found;
}

fn expectLog(r: session.Result, lines: []const []const u8) !void {
    var n: usize = 0;
    for (r.requests) |q| switch (q) {
        .log => |s| {
            try testing.expect(n < lines.len);
            try testing.expect(std.mem.endsWith(u8, s, lines[n]));
            n += 1;
        },
        .script_error => |s| {
            std.debug.print("script error: {s}\n", .{s});
            return error.ScriptError;
        },
        else => {},
    };
    try testing.expectEqual(lines.len, n);
}

test "session: keystrokes are checked, and a commit calculates and formats" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open(
        "/AcroForm << /Fields [4 0 R 5 0 R 6 0 R] /CO [6 0 R] >>",
        "/Annots [4 0 R 5 0 R 7 0 R]",
        &.{
            try text(a, "a", "2", try std.fmt.allocPrint(a, "/AA << /K {s} /F {s} >>", .{
                try js(a, "AFNumber_Keystroke(2, 0, 0, 0, '', true);"),
                try js(a, "AFNumber_Format(2, 0, 0, 0, '', true);"),
            })),
            try text(a, "b", "3", ""),
            // A field apart from its widget, as the calculation order names it.
            try std.fmt.allocPrint(a, "<< /FT /Tx /T (total) /Kids [7 0 R] /AA << /C {s} /F {s} >> >>", .{
                try js(a, "AFSimple_Calculate('SUM', ['a', 'b']);"),
                try js(a, "AFNumber_Format(2, 0, 0, 0, '$', true);"),
            }),
            "<< /Type /Annot /Subtype /Widget /Parent 6 0 R /Rect [0 0 9 9] >>",
        },
        .{ .isolation = .in_process },
    );
    defer f.close();
    // Opening formats what has a format.
    _ = try f.s.open();
    // A letter is refused: the value stays.
    const refused = try f.s.dispatch(.{ .keystroke = .{ .widget = 4, .value = "2", .change = "x", .selection_start = 1, .selection_end = 1 } });
    try testing.expectEqualStrings("2", changeOf(refused, 4).?.value.?.text);
    const taken = try f.s.dispatch(.{ .keystroke = .{ .widget = 4, .value = "2", .change = "5", .selection_start = 1, .selection_end = 1 } });
    try testing.expectEqualStrings("25", changeOf(taken, 4).?.value.?.text);
    try testing.expectEqual([2]i32{ 2, 2 }, changeOf(taken, 4).?.selection.?);

    const done = try f.s.dispatch(.{ .commit = .{ .widget = 4, .value = "40" } });
    try testing.expectEqualStrings("40", changeOf(done, 4).?.value.?.text);
    try testing.expectEqualStrings("40.00", changeOf(done, 4).?.formatted.?);
    try testing.expectEqualStrings("43", changeOf(done, 7).?.value.?.text);
    try testing.expectEqualStrings("$43.00", changeOf(done, 7).?.formatted.?);
    try testing.expectEqual(null, changeOf(done, 5));
}

test "session: validation, buttons, and what scripts ask of the viewer" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open(
        "/AcroForm << /Fields [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R] >>",
        "/Annots [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R]",
        &.{
            try text(a, "n", "", try std.fmt.allocPrint(a, "/AA << /V {s} >>", .{try js(a, "if (event.value > 10) { app.alert('too big'); event.rc = false; }")})),
            try button(a, "go",
                \\console.println(app.language + ' ' + app.platform);
                \\var t = app.setTimeOut("console.println('later')", 250);
                \\var f = this.getField('n'); f.display = display.hidden; f.readonly = true;
                \\app.launchURL('https://example.org/'); this.submitForm('https://example.org/');
            ),
            try button(a, "page", "this.pageNum = 0; this.zoom = 200;"),
            try button(a, "zoom", "this.zoom = 200;"),
            try button(a, "print", "this.print(false, 0, 0);"),
            try button(a, "ask", "console.println(String(app.alert({cMsg: 'sure?', nType: 2}))); console.println(String(app.alert('again')));"),
        },
        .{ .isolation = .in_process, .language = "fr-FR", .platform = "MAC" },
    );
    defer f.close();
    _ = try f.s.open();
    const bad = try f.s.dispatch(.{ .commit = .{ .widget = 4, .value = "11" } });
    try testing.expectEqualStrings("too big", bad.requests[0].alert);
    try testing.expectEqualStrings("", changeOf(bad, 4).?.value.?.text);
    try testing.expect(changeOf(bad, 4).?.focus);
    const good = try f.s.dispatch(.{ .commit = .{ .widget = 4, .value = "9" } });
    try testing.expectEqualStrings("9", changeOf(good, 4).?.value.?.text);
    try testing.expectEqual(0, good.requests.len);

    const r = try f.s.dispatch(.{ .field = .{ .widget = 5, .event = .action } });
    try expectLog(r, &.{"FRA MAC"});
    // The one request is the timer: nothing opens a URL or sends the form.
    var timer: ?u32 = null;
    for (r.requests) |q| switch (q) {
        .timer => |t| {
            timer = t.id;
            try testing.expect(t.milliseconds == 250 and !t.repeat);
        },
        .log => {},
        else => return error.UnexpectedRequest,
    };
    var hidden = false;
    var locked = false;
    for (r.changes) |c| {
        if (c.widget != 4) continue;
        if (c.display == .hidden) hidden = true;
        if (c.read_only == true) locked = true;
    }
    try testing.expect(hidden and locked);
    try expectLog(try f.s.dispatch(.{ .timer = .{ .id = timer.?, .repeat = false } }), &.{"later"});
    // The session's own timer is not the caller's to fire.
    try testing.expectEqual(0, (try f.s.dispatch(.{ .timer = .{ .id = 0, .repeat = false } })).requests.len);

    // One of these for each thing the user does: the zoom after the page is dropped.
    const page = try f.s.dispatch(.{ .field = .{ .widget = 6, .event = .action } });
    try testing.expectEqual(1, page.requests.len);
    try testing.expectEqual(0, page.requests[0].page);
    const zoom = try f.s.dispatch(.{ .field = .{ .widget = 7, .event = .action } });
    try testing.expectEqualStrings("2", zoom.requests[0].zoom);
    const print = try f.s.dispatch(.{ .field = .{ .widget = 8, .event = .action } });
    try testing.expectEqual(0, print.requests[0].print.start.?);
    // Without a dialog `confirm` is answered no.
    try expectLog(try f.s.dispatch(.{ .field = .{ .widget = 9, .event = .action } }), &.{ "3", "0" });
}

test "session: what the user did allows nothing afterwards" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open(
        try std.fmt.allocPrint(a, "/AA << /WS {s} >> /AcroForm << /Fields [4 0 R] >>", .{try js(a, "app.alert('saving');")}),
        "/Annots [4 0 R]",
        &.{try button(a, "go", "console.println('clicked');")},
        .{ .isolation = .in_process },
    );
    defer f.close();
    _ = try f.s.open();
    try expectLog(try f.s.dispatch(.{ .field = .{ .widget = 4, .event = .action } }), &.{"clicked"});
    // Saving is not something the user did to the script.
    const saved = try f.s.dispatch(.{ .document = .will_save });
    for (saved.requests) |q| try testing.expect(q == .other);
}

test "session: dialogs answered by the caller" {
    const Answers = struct {
        alerts: usize = 0,
        fn alert(ptr: *anyopaque, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.eql(u8, message, "hi")) self.alerts += 1;
        }
        fn confirm(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn prompt(_: *anyopaque, _: []const u8, default: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, default, "me")) "you \"too\"" else null;
        }
    };
    var answers: Answers = .{};
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open("/AcroForm << /Fields [4 0 R 5 0 R 6 0 R] >>", "/Annots [4 0 R 5 0 R 6 0 R]", &.{
        try button(a, "a", "app.alert('hi');"),
        try button(a, "c", "console.println(String(app.alert('q', 0, 2)));"),
        try button(a, "p", "console.println(app.response('n', '', 'me'));"),
    }, .{ .isolation = .in_process, .dialogs = .{ .ptr = &answers, .alert = Answers.alert, .confirm = Answers.confirm, .prompt = Answers.prompt } });
    defer f.close();
    _ = try f.s.open();
    try testing.expectEqual(0, (try f.s.dispatch(.{ .field = .{ .widget = 4, .event = .action } })).requests.len);
    try testing.expectEqual(1, answers.alerts);
    try expectLog(try f.s.dispatch(.{ .field = .{ .widget = 5, .event = .action } }), &.{"4"});
    try expectLog(try f.s.dispatch(.{ .field = .{ .widget = 6, .event = .action } }), &.{"you \"too\""});
}

test "session: document and page scripts, and fields apart from their widgets" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open(
        try std.fmt.allocPrint(a, "/Names << /JavaScript << /Names [(lib) {s}] >> >> /OpenAction {s} /AA << /WS {s} >> /AcroForm << /Fields [4 0 R] /CO [4 0 R] >>", .{
            try js(a, "function twice(x) { return 2 * x; }"),
            try js(a, "console.println('opened ' + twice(2) + ' ' + this.numPages + ' ' + this.info.Title);"),
            try js(a, "console.println('saving');"),
        }),
        try std.fmt.allocPrint(a, "/Annots [5 0 R 6 0 R] /AA << /O {s} /C {s} >>", .{ try js(a, "console.println('in');"), try js(a, "console.println('out');") }),
        &.{
            // A radio group: the field, then two widgets.
            try std.fmt.allocPrint(a, "<< /FT /Btn /Ff 32768 /T (pick) /V /Off /Kids [5 0 R 6 0 R] /AA << /C {s} >> >>", .{try js(a, "console.println('calc ' + event.target.value);")}),
            "<< /Type /Annot /Subtype /Widget /Parent 4 0 R /Rect [0 0 9 9] /AP << /N << /one 7 0 R >> >> >>",
            "<< /Type /Annot /Subtype /Widget /Parent 4 0 R /Rect [20 0 29 9] /AP << /N << /two 7 0 R >> >> >>",
            "<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Length 0 >>\nstream\n\nendstream",
        },
        .{ .isolation = .in_process },
    );
    defer f.close();
    try expectLog(try f.s.open(), &.{"opened 4 1 "});
    try expectLog(try f.s.dispatch(.{ .page = .{ .index = 0, .open = true } }), &.{"in"});
    try expectLog(try f.s.dispatch(.{ .page = .{ .index = 0, .open = false } }), &.{"out"});
    try expectLog(try f.s.dispatch(.{ .page = .{ .index = 7, .open = true } }), &.{});
    try expectLog(try f.s.dispatch(.{ .document = .will_save }), &.{"saving"});
}

test "session: the limits on what scripts give back" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    try f.open(try std.fmt.allocPrint(a, "/OpenAction {s}", .{
        try js(a, "var s = 'x'.repeat(1000000); for (var i = 0; i < 9; i++) console.println(s);"),
    }), "", &.{}, .{ .isolation = .in_process });
    defer f.close();
    const r = try f.s.open();
    try testing.expect(r.truncated);
    try testing.expectEqual(4, r.requests.len);
    const next = try f.s.dispatch(.{ .document = .will_save });
    try testing.expect(!next.truncated);
}

test "session: scripts shared by too many fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script = try a.alloc(u8, 1 << 20);
    @memset(script, ' ');
    var extra: std.ArrayList([]const u8) = .empty;
    try extra.append(a, try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ script.len, script }));
    var refs: std.ArrayList(u8) = .empty;
    for (0..40) |i| {
        try refs.print(a, "{d} 0 R ", .{i + 5});
        try extra.append(a, try text(a, try std.fmt.allocPrint(a, "f{d}", .{i}), "", "/AA << /K << /S /JavaScript /JS 4 0 R >> >>"));
    }
    const bytes = try file(a, try std.fmt.allocPrint(a, "/AcroForm << /Fields [{s}] >>", .{refs.items}), "", extra.items);
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    try testing.expectError(error.TooLarge, Session.create(testing.allocator, testing.io, &doc, list, .{ .isolation = .in_process }));
}

test "session: running out of memory is reported, and nothing is left behind" {
    // The sweep reaches a crash of QuickJS-ng that is not fixed (0026,
    // "Allocation failure"). Optimised builds fault on it; a Debug build has
    // so far read past the array without faulting.
    if (@import("builtin").mode != .debug) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try file(a, "/AcroForm << /Fields [4 0 R] >>", "/Annots [4 0 R]", &.{
        try button(a, "go", "var f = this.getField('go'); f.readonly = true; console.println('x'); app.setTimeOut('1', 5);"),
    });
    var fail: usize = 0;
    var failed: usize = 0;
    // Thousands of allocations: a spread of them, not each.
    while (fail < 20_000) : (fail += 1 + fail / 12) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail });
        const gpa = failing.allocator();
        var doc = pdf.Document.open(gpa, bytes, .{}) catch continue;
        defer doc.deinit();
        const list = pdf.pages.PageList.build(&doc) catch continue;
        const s = Session.create(gpa, testing.io, &doc, list, .{ .isolation = .in_process }) catch |err| {
            if (err != error.OutOfMemory) return err;
            failed += 1;
            continue;
        };
        defer s.destroy();
        _ = s.open() catch |err| {
            if (err != error.OutOfMemory) return err;
            failed += 1;
            continue;
        };
        if (s.dispatch(.{ .field = .{ .widget = 4, .event = .action } })) |r| {
            // Nothing lost without saying so.
            try testing.expectEqual(2, r.requests.len);
            try testing.expectEqual(1, r.changes.len);
        } else |err| {
            if (err != error.OutOfMemory) return err;
            failed += 1;
        }
    }
    try testing.expect(failed > 30);
}

test "session: what a call gives stays after the engine has freed its own" {
    var f: Fixture = .{ .arena = .init(testing.allocator), .doc = undefined, .s = undefined };
    const a = f.arena.allocator();
    // Many calls, so the engine reuses the memory of the earlier ones.
    try f.open("/AcroForm << /Fields [4 0 R] >>", "/Annots [4 0 R]", &.{try button(a, "go", "for (var i = 0; i < 200; i++) console.println('line number ' + i);")}, .{ .isolation = .in_process });
    defer f.close();
    _ = try f.s.open();
    const r = try f.s.dispatch(.{ .field = .{ .widget = 4, .event = .action } });
    var n: usize = 0;
    for (r.requests) |q| if (q == .log) {
        var buf: [32]u8 = undefined;
        try testing.expect(std.mem.endsWith(u8, q.log, try std.fmt.bufPrint(&buf, "line number {d}", .{n})));
        n += 1;
    };
    try testing.expectEqual(200, n);
}
