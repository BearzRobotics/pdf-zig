// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Scripts in a worker process (decision 0026, amendment): the same results as
//! in the caller's, and nothing but the session lost when it goes wrong.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const pdf_js = @import("pdf_js");
const session = pdf_js.session;
const Session = pdf_js.Session;

const real: session.Isolation = .{ .worker = &.{@import("test_options").worker_path} };

/// One page with a button for each script, widgets 4, 5, …
const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    doc: pdf.Document = undefined,
    s: *Session = undefined,

    fn open(self: *Fixture, scripts: []const []const u8, options: session.Options) !void {
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        var refs: std.ArrayList(u8) = .empty;
        for (0..scripts.len) |i| try refs.print(a, "{d} 0 R ", .{4 + i});
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "%PDF-1.7\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [{s}] >> >>\nendobj\n", .{refs.items});
        try out.appendSlice(a, "2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n");
        try out.print(a, "3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [{s}] >>\nendobj\n", .{refs.items});
        for (scripts, 0..) |script, i| {
            try out.print(a, "{d} 0 obj\n<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /Rect [0 0 9 9] /T (b{d}) /A << /S /JavaScript /JS <", .{ 4 + i, i });
            for (script) |c| try out.print(a, "{X:0>2}", .{c});
            try out.appendSlice(a, "> >> >>\nendobj\n");
        }
        try out.appendSlice(a, "trailer\n<< /Root 1 0 R >>\n%%EOF\n");
        self.doc = try pdf.Document.open(testing.allocator, out.items, .{});
        errdefer self.doc.deinit();
        self.s = try Session.create(testing.allocator, testing.io, &self.doc, try pdf.pages.PageList.build(&self.doc), options);
    }

    fn close(self: *Fixture) void {
        self.s.destroy();
        self.doc.deinit();
        self.arena.deinit();
    }

    fn click(self: *Fixture, button: u32) !session.Result {
        return self.s.dispatch(.{ .field = .{ .widget = 4 + button, .event = .action } });
    }
};

/// The log lines of a result, one to a line, without the console's prefix.
fn logs(a: Allocator, r: session.Result) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.requests) |q| switch (q) {
        .log => |s| try out.print(a, "{s}\n", .{s[if (std.mem.lastIndexOf(u8, s, ":: ")) |i| i + 3 else 0..]}),
        else => {},
    };
    return out.items;
}

const Slow = struct {
    fn confirm(_: *anyopaque, _: []const u8) bool {
        std.Io.sleep(testing.io, .fromMilliseconds(2800), .awake) catch {};
        return true;
    }
    fn prompt(_: *anyopaque, question: []const u8, default: []const u8) ?[]const u8 {
        return if (std.mem.eql(u8, question, "who") and std.mem.eql(u8, default, "me")) "you" else null;
    }
};

test "worker: the same results as in the caller's process, dialogs included" {
    const script =
        \\console.println(app.alert({cMsg: 'sure?', nType: 2}));
        // Long enough for the engine to look at the clock after the dialog.
        \\for (var i = 0; i < 30000; i++) {}
        \\this.getField('b0').readonly = true;
        \\console.println(util.printf('%.2f', 1 / 3));
    ;
    for ([_]session.Isolation{ real, .in_process }) |isolation| {
        var f: Fixture = .{};
        // The user takes longer to answer than a call is allowed.
        try f.open(&.{ script, "console.println(app.response({cQuestion: 'who', cDefault: 'me'}));" }, .{
            .isolation = isolation,
            .engine = .{ .time_limit = .fromMilliseconds(500) },
            .dialogs = .{ .confirm = Slow.confirm, .prompt = Slow.prompt },
        });
        defer f.close();
        _ = try f.s.open();
        const r = try f.click(0);
        try testing.expectEqualStrings("4\n0.33\n", try logs(f.arena.allocator(), r));
        try testing.expectEqual(1, r.changes.len);
        try testing.expectEqual(4, r.changes[0].widget);
        try testing.expectEqual(true, r.changes[0].read_only);
        try testing.expectEqualStrings("you\n", try logs(f.arena.allocator(), try f.click(1)));
    }
}

test "worker: a loop the engine stops, and one it does not" {
    var f: Fixture = .{};
    try f.open(&.{
        "for (;;) {}",
        "console.println('still here');",
        // Inside a built-in function, where the engine does not look at the clock.
        "var a = []; a.length = 4294967295; a.reverse();",
    }, .{ .isolation = real, .engine = .{ .time_limit = .fromMilliseconds(300) } });
    defer f.close();
    _ = try f.s.open();
    try testing.expectError(error.TimeLimit, f.click(0));
    try testing.expectEqualStrings("still here\n", try logs(f.arena.allocator(), try f.click(1)));
    // The worker is killed, and the session is over.
    try testing.expectError(error.TimeLimit, f.click(2));
    try testing.expectError(error.WorkerFailed, f.click(1));
}

fn expectStart(expected: anyerror, shell: []const u8) !void {
    var f: Fixture = .{};
    try testing.expectError(expected, f.open(&.{"1"}, .{
        .isolation = .{ .worker = &.{ "/bin/sh", "-c", shell } },
        .engine = .{ .time_limit = .fromMilliseconds(100) },
    }));
}

test "worker: one that dies, hangs or talks nonsense costs only the session" {
    try expectStart(error.WorkerFailed, "exit 1");
    try expectStart(error.WorkerFailed, "kill -SEGV $$");
    // One that takes all it is sent and then closes.
    try expectStart(error.WorkerFailed, "timeout 0.5 cat >/dev/null");
    // Those below stay, so that only the message itself can end them.
    // Not a message there is.
    try expectStart(error.WorkerFailed, "printf 'Z\\000\\000\\000\\000'; exec sleep 30");
    // Longer than any may be: seven million bytes.
    try expectStart(error.WorkerFailed, "printf 'R\\000\\000\\160\\000'; exec sleep 30");
    // A result with no status, with two, and with one there is not.
    try expectStart(error.WorkerFailed, "printf 'R\\000\\000\\000\\000'; exec sleep 30");
    try expectStart(error.WorkerFailed, "printf 'R\\002\\000\\000\\000\\000\\000'; exec sleep 30");
    try expectStart(error.WorkerFailed, "printf 'R\\001\\000\\000\\000\\011'; exec sleep 30");
    // A host call whose name is longer than what is left of the message.
    try expectStart(error.WorkerFailed, "printf 'C\\004\\000\\000\\000\\002\\000\\000\\000'; exec sleep 30");
    try expectStart(error.TimeLimit, "exec sleep 30");
    var f: Fixture = .{};
    try testing.expectError(error.WorkerFailed, f.open(&.{"1"}, .{ .isolation = .{ .worker = &.{"/nonexistent/worker"} } }));

    // One that loads and then is gone.
    var g: Fixture = .{};
    try g.open(&.{"1"}, .{ .isolation = .{ .worker = &.{ "/bin/sh", "-c", "printf 'R\\001\\000\\000\\000\\000'; sleep 0.3" } } });
    defer g.close();
    std.Io.sleep(testing.io, .fromMilliseconds(600), .awake) catch {};
    try testing.expectError(error.WorkerFailed, g.click(0));
    try testing.expectError(error.WorkerFailed, g.click(0));
}

test "worker: random bytes from the worker end only the session" {
    var prng: std.Random.DefaultPrng = .init(0x26);
    const random = prng.random();
    for (0..40) |_| {
        // A few messages of a real kind, with lengths and contents that need
        // not be honest, as the escapes of a `printf` format.
        var shell: std.ArrayList(u8) = .empty;
        defer shell.deinit(testing.allocator);
        try shell.appendSlice(testing.allocator, "printf '");
        for (0..random.intRangeAtMost(usize, 1, 3)) |_| {
            var message: [64]u8 = undefined;
            const len = random.uintLessThan(usize, message.len - 5);
            random.bytes(message[5..][0..len]);
            message[0] = "CRZ"[random.uintLessThan(usize, 3)];
            const said = if (random.boolean()) len else random.int(u32);
            std.mem.writeInt(u32, message[1..5], @intCast(said), .little);
            // A host call whose name length is near the truth.
            if (message[0] == 'C' and len >= 4) std.mem.writeInt(u32, message[5..9], random.uintLessThan(u32, 80), .little);
            for (message[0 .. 5 + len]) |byte| try shell.print(testing.allocator, "\\{o:0>3}", .{byte});
        }
        try shell.appendSlice(testing.allocator, "'");
        var f: Fixture = .{};
        if (f.open(&.{"1"}, .{
            .isolation = .{ .worker = &.{ "/bin/sh", "-c", shell.items } },
            .engine = .{ .time_limit = .fromMilliseconds(100) },
        })) |_| f.close() else |err| switch (err) {
            error.WorkerFailed, error.OutOfMemory, error.ScriptFailed, error.TimeLimit => {},
            else => return err,
        }
    }
}
