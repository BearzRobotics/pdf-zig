// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Actions read and reported (decision 0026): table 198 and the triggers of
//! tables 194 to 197.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const pages = @import("pages.zig");
const action = @import("action.zig");
const tests = @import("interp_tests.zig");

const Action = action.Action;

const Fixture = struct {
    doc: document.Document,
    list: pages.PageList,
    reader: action.Reader,

    fn open(self: *Fixture, a: Allocator, catalog: []const u8, extra: []const []const u8, page_extra: []const u8) !void {
        self.doc = try document.Document.open(testing.allocator, try tests.pageIn(a, catalog, "0 g", "", extra, page_extra), .{});
        errdefer self.doc.deinit();
        self.list = try pages.PageList.build(&self.doc);
        self.reader = .init(a, &self.doc, self.list);
    }

    fn close(self: *Fixture) void {
        self.reader.deinit();
        self.doc.deinit();
    }

    /// The one action of the dictionary `body`, written as `/A`.
    fn single(self: *Fixture, a: Allocator, body: []const u8) !Action {
        try self.open(a, "", &.{try std.fmt.allocPrint(a, "<< /A {s} >>", .{body})}, "");
        const got = try self.reader.actionsOfObject(5);
        try testing.expectEqual(1, got.len);
        try testing.expectEqual(action.Trigger.activate, got[0].trigger);
        try testing.expectEqual(1, got[0].actions.len);
        return got[0].actions[0];
    }
};

fn expectOne(body: []const u8, check: *const fn (Action) anyerror!void) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f: Fixture = undefined;
    const got = try f.single(arena.allocator(), body);
    defer f.close();
    try check(got);
}

test "actions: destinations in this file, another and an embedded one" {
    try expectOne("<< /S /GoTo /D [3 0 R /XYZ 5 6 0] >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(0, x.goto.dest.?.page);
            try testing.expectEqual(5, x.goto.dest.?.x.?);
            try testing.expectEqual(null, x.goto.name);
        }
    }.f);
    try expectOne("<< /S /GoTo /D (nowhere) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(null, x.goto.dest);
            try testing.expectEqualStrings("nowhere", x.goto.name.?);
        }
    }.f);
    try expectOne("<< /S /GoToR /F (other.pdf) /D [2 /Fit] /NewWindow true >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("other.pdf", x.goto_remote.file);
            try testing.expectEqual(2, x.goto_remote.page.?);
            try testing.expectEqual(true, x.goto_remote.new_window.?);
        }
    }.f);
    try expectOne("<< /S /GoToE /F << /Type /Filespec /F (a.pdf) /UF (b.pdf) >> /D /chapter >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("b.pdf", x.goto_embedded.file);
            try testing.expectEqualStrings("chapter", x.goto_embedded.name.?);
            try testing.expectEqual(null, x.goto_embedded.new_window);
        }
    }.f);
}

test "actions: what leaves the document" {
    try expectOne("<< /S /Launch /F (tool) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("tool", x.launch.file);
        }
    }.f);
    try expectOne("<< /S /Thread /F (t.pdf) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("t.pdf", x.thread.file);
        }
    }.f);
    try expectOne("<< /S /URI /URI (https://example.org/) /IsMap true >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("https://example.org/", x.uri.uri);
            try testing.expect(x.uri.is_map);
        }
    }.f);
    // Control characters are not handed on.
    try expectOne("<< /S /URI /URI (a\\000b) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("URI", x.other);
        }
    }.f);
    try expectOne("<< /S /ImportData /F (data.fdf) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("data.fdf", x.import_data.file);
        }
    }.f);
}

test "actions: media, view and named" {
    try expectOne("<< /S /Sound /Sound 9 0 R /Volume 0.5 /Repeat true >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(9, x.sound.sound);
            try testing.expectEqual(0.5, x.sound.volume);
            try testing.expect(x.sound.repeat);
            try testing.expect(!x.sound.mix);
            try testing.expect(!x.sound.synchronous);
        }
    }.f);
    try expectOne("<< /S /Movie /Annotation 8 0 R /T (clip) /Operation /Pause >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(8, x.movie.annotation);
            try testing.expectEqualStrings("clip", x.movie.title);
            try testing.expectEqualStrings("Pause", x.movie.operation);
        }
    }.f);
    try expectOne("<< /S /Rendition /OP 0 /AN 7 0 R /JS (go\\(\\)) >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(0, x.rendition.operation.?);
            try testing.expectEqual(7, x.rendition.annotation);
            try testing.expectEqualStrings("go()", x.rendition.script);
        }
    }.f);
    try expectOne("<< /S /Trans /Trans << /S /Wipe >> >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("Wipe", x.transition);
        }
    }.f);
    try expectOne("<< /S /GoTo3DView /TA 6 0 R >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(6, x.goto_3d_view.annotation);
        }
    }.f);
    try expectOne("<< /S /Named /N /NextPage >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("NextPage", x.named);
        }
    }.f);
    try expectOne("<< /S /RichMediaExecute >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("RichMediaExecute", x.other);
        }
    }.f);
}

test "actions: form actions and layers" {
    try expectOne("<< /S /Hide /T [(a.b) 9 0 R 5] /H false >>", &struct {
        fn f(x: Action) !void {
            // Object 9 is not there, so is no field.
            try testing.expectEqual(1, x.hide.targets.len);
            try testing.expectEqualStrings("a.b", x.hide.targets[0].name);
            try testing.expect(!x.hide.hide);
        }
    }.f);
    try expectOne("<< /S /Hide /T 5 0 R >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(5, x.hide.targets[0].object);
            try testing.expect(x.hide.hide);
        }
    }.f);
    try expectOne("<< /S /SubmitForm /F << /FS /URL /F (https://example.org/f) >> /Fields [(x)] /Flags 4 >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqualStrings("https://example.org/f", x.submit_form.url);
            try testing.expectEqualStrings("x", x.submit_form.fields[0].name);
            try testing.expectEqual(4, x.submit_form.flags);
        }
    }.f);
    try expectOne("<< /S /ResetForm /Flags 1 >>", &struct {
        fn f(x: Action) !void {
            try testing.expectEqual(0, x.reset_form.fields.len);
            try testing.expectEqual(1, x.reset_form.flags);
        }
    }.f);
    try expectOne("<< /S /SetOCGState /State [7 0 R /OFF 8 0 R 9 0 R /Toggle 10 0 R] /PreserveRB false >>", &struct {
        fn f(x: Action) !void {
            const c = x.set_layers.changes;
            // The first layer has no state before it.
            try testing.expectEqual(3, c.len);
            try testing.expectEqual(action.LayerChange{ .op = .off, .layer = 8 }, c[0]);
            try testing.expectEqual(action.LayerChange{ .op = .off, .layer = 9 }, c[1]);
            try testing.expectEqual(action.LayerChange{ .op = .toggle, .layer = 10 }, c[2]);
            try testing.expect(!x.set_layers.preserve_radio);
        }
    }.f);
}

test "actions: scripts as strings and streams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f: Fixture = undefined;
    try f.open(arena.allocator(), " /Names << /JavaScript 9 0 R >>", &.{
        "<< /A << /S /JavaScript /JS 6 0 R >> >>",
        "<< /Length 7 >>\nstream\nvar x;\n\nendstream",
        "<< /S /JavaScript /JS (\\376\\377\\000a\\000=\\000\\061\\0001) >>",
        "<< /S /JavaScript /JS (second) >>",
        "<< /Kids [10 0 R 9 0 R] >>",
        "<< /Names [(one) 7 0 R (two) 8 0 R (other) 5 0 R (named) 11 0 R] >>",
        "<< /S /Named /N /x /JS (not a script) >>",
    }, "");
    defer f.close();
    const got = try f.reader.actionsOfObject(5);
    try testing.expectEqualStrings("var x;\n", got[0].actions[0].javascript);
    // Decoded once, then shared.
    const again = try f.reader.actionsOfObject(5);
    try testing.expectEqual(got[0].actions[0].javascript.ptr, again[0].actions[0].javascript.ptr);
    // The tree, whose root is among its own kids; entries that are no script.
    const scripts = try f.reader.documentScripts();
    try testing.expectEqual(2, scripts.len);
    try testing.expectEqualStrings("one", scripts[0].name);
    try testing.expectEqualStrings("a=11", scripts[0].source);
    try testing.expectEqualStrings("second", scripts[1].source);
}

test "actions: scripts stop at the budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f: Fixture = undefined;
    try f.open(arena.allocator(), "", &.{ "<< /A << /S /JavaScript /JS (12345) >> >>", "<< /A << /S /JavaScript /JS (123) >> >>" }, "");
    defer f.close();
    f.reader.script_left = 4;
    try testing.expectEqualStrings("", (try f.reader.actionsOfObject(5))[0].actions[0].javascript);
    try testing.expectEqualStrings("123", (try f.reader.actionsOfObject(6))[0].actions[0].javascript);
    try testing.expectEqual(1, f.reader.script_left);
}

fn names(a: Allocator, actions: []const Action) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (actions) |x| try out.print(a, "{s} ", .{x.named});
    return out.items;
}

test "actions: chains in order, and loops" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = undefined;
    try f.open(a, "", &.{
        "<< /A 6 0 R >>",
        "<< /S /Named /N /a /Next [7 0 R 8 0 R] >>",
        // Leads back to the first: followed no further.
        "<< /S /Named /N /b /Next 6 0 R >>",
        "<< /S /Named /N /c /Next << /S /Named /N /d /Next 9 0 R >> >>",
        "<< /S /Named /N /e >>",
    }, "");
    defer f.close();
    const got = try f.reader.actionsOfObject(5);
    try testing.expectEqualStrings("a b c d e ", try names(a, got[0].actions));
}

test "actions: a chain and a reader have their limits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = undefined;
    // 2^40 paths through shared actions.
    var extra: std.ArrayList([]const u8) = .empty;
    try extra.append(a, "<< /A 6 0 R >>");
    for (0..20) |i| try extra.append(a, try std.fmt.allocPrint(a, "<< /S /Named /N /x /Next [{d} 0 R {d} 0 R] >>", .{ i + 7, i + 7 }));
    try extra.append(a, "<< /S /Named /N /x >>");
    try f.open(a, "", extra.items, "");
    defer f.close();
    try testing.expectEqual(action.max_chain, (try f.reader.actionsOfObject(5))[0].actions.len);
    f.reader.actions_left = 3;
    try testing.expectEqual(3, (try f.reader.actionsOfObject(5))[0].actions.len);
    try testing.expectEqual(0, (try f.reader.actionsOfObject(5)).len);
}

test "actions: where they sit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var f: Fixture = undefined;
    try f.open(arena.allocator(), " /OpenAction [3 0 R /Fit] /AA << /WC 5 0 R /WS 5 0 R /DS 5 0 R /WP 5 0 R /DP 5 0 R >>", &.{
        "<< /S /Named /N /n >>",
        // A widget and, above it, its field: the nearer one gives `K`.
        "<< /Parent 7 0 R /AA << /K 5 0 R /E 5 0 R /X 5 0 R /D 5 0 R /U 5 0 R /Fo 5 0 R /Bl 5 0 R /PO 5 0 R /PC 5 0 R /PV 5 0 R /PI 5 0 R >> >>",
        "<< /Parent 6 0 R /AA << /K << /S /Named /N /far >> /F 5 0 R /V 5 0 R /C 5 0 R >> >>",
    }, "/AA << /O 5 0 R /C 5 0 R >>");
    defer f.close();

    const doc = try f.reader.catalogActions();
    try testing.expectEqual(6, doc.len);
    try testing.expectEqual(action.Trigger.open, doc[0].trigger);
    try testing.expectEqual(0, doc[0].actions[0].goto.dest.?.page);
    for (doc[1..], [_]action.Trigger{ .will_close, .will_save, .did_save, .will_print, .did_print }) |t, want| try testing.expectEqual(want, t.trigger);

    const page = try f.reader.pageActions(pages.page(&f.doc, f.list, 0).?);
    try testing.expectEqual(2, page.len);
    try testing.expectEqual(action.Trigger.page_open, page[0].trigger);
    try testing.expectEqual(action.Trigger.page_close, page[1].trigger);

    const widget = try f.reader.actionsOfObject(6);
    var seen: std.EnumSet(action.Trigger) = .empty;
    for (widget) |t| {
        seen.insert(t.trigger);
        if (t.trigger == .keystroke) try testing.expectEqualStrings("n", t.actions[0].named);
    }
    try testing.expectEqual(14, widget.len);
    try testing.expectEqual(14, seen.count());
    try testing.expectEqual(0, (try f.reader.actionsOfObject(99)).len);
}

test "actions: running out of memory is reported" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try tests.pageIn(arena.allocator(), " /Names << /JavaScript << /Names [(s) 6 0 R] >> >> /OpenAction 5 0 R", "0 g", "", &.{
        "<< /S /GoTo /D (x) /Next 6 0 R >>",
        "<< /S /JavaScript /JS 7 0 R >>",
        "<< /Length 13 /Filter /ASCIIHexDecode >>\nstream\n76617220783b>\nendstream",
    }, "");
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, file: []const u8) !void {
            var inner = std.heap.ArenaAllocator.init(gpa);
            defer inner.deinit();
            var doc = try document.Document.open(gpa, file, .{});
            defer doc.deinit();
            const list = try pages.PageList.build(&doc);
            var reader: action.Reader = .init(inner.allocator(), &doc, list);
            defer reader.deinit();
            const got = try reader.catalogActions();
            try testing.expectEqual(2, got[0].actions.len);
            try testing.expectEqualStrings("var x;", (try reader.documentScripts())[0].source);
        }
    }.run, .{bytes});
}
