// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The engine and its limits (decision 0026, step B).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const Engine = engine.Engine;

fn open(options: engine.Options) !*Engine {
    return Engine.create(testing.allocator, testing.io, options, .{}, &.{});
}

test "engine: values, errors, and what is not there" {
    const e = try open(.{});
    defer e.destroy();
    try testing.expectEqualStrings("5", try e.eval("var x = 2; x + 3"));
    // State stays.
    try testing.expectEqualStrings("2", try e.eval("x"));
    try testing.expectError(error.ScriptFailed, e.eval("throw new Error('no')"));
    try testing.expectEqualStrings("Error: no", e.message());
    try testing.expectError(error.ScriptFailed, e.eval("("));
    // Without a host, a call to it gives nothing.
    try testing.expectEqualStrings("undefined", try e.eval("String(callExternalFunction('send', [1]))"));
    // A module that throws as it runs.
    try testing.expectError(error.ScriptFailed, e.run("top.js", "throw new Error('top');"));
    try testing.expectEqualStrings("Error: top", e.message());
    // Nothing of `quickjs-libc`: no files, processes, network or timers.
    try testing.expectEqualStrings("undefined undefined undefined undefined undefined", try e.eval(
        "[typeof std, typeof os, typeof fetch, typeof require, typeof setTimeout].join(' ')",
    ));
    try testing.expectError(error.ScriptFailed, e.run("main.js", "import * as std from 'qjs:std';"));
    try testing.expectError(error.ScriptFailed, e.eval("Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0)"));
}

test "engine: the time limit ends loops that catch it, and the engine goes on" {
    const e = try open(.{ .time_limit = .fromMilliseconds(100) });
    defer e.destroy();
    for ([_][]const u8{
        "for (;;) {}",
        "for (;;) { try { for (;;) {} } catch (x) {} }",
        "/(a+)+b/.test('a'.repeat(40))",
        "function f() { return Promise.resolve().then(f); } f(); 1",
    }) |script| {
        try testing.expectError(error.TimeLimit, e.eval(script));
        try testing.expectEqualStrings("2", try e.eval("1 + 1"));
    }
}

test "engine: the memory and stack limits" {
    const e = try open(.{ .memory_limit = 4 << 20, .stack_limit = 128 << 10 });
    defer e.destroy();
    try testing.expectError(error.ScriptFailed, e.eval("var a = []; for (;;) a.push('x'.repeat(10000) + a.length)"));
    try testing.expect(std.mem.indexOf(u8, e.message(), "memory") != null);
    try testing.expectEqualStrings("0", try e.eval("a = []; a.length"));
    try testing.expectError(error.ScriptFailed, e.eval("function f() { return f() + 1; } f()"));
    try testing.expectEqualStrings("3", try e.eval("1 + 2"));
}

const Recorder = struct {
    calls: std.ArrayList(u8) = .empty,
    answer: ?[]const u8 = null,

    fn call(ptr: *anyopaque, name: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        try self.calls.print(testing.allocator, "{s}{s};", .{ name, args });
        return self.answer;
    }
};

test "engine: the one way out, modules and dispatch" {
    var recorder: Recorder = .{};
    defer recorder.calls.deinit(testing.allocator);
    const e = try Engine.create(testing.allocator, testing.io, .{}, .{ .ptr = &recorder, .call = Recorder.call }, &.{
        .{ .name = "lib/two.js", .source = "export const two = 2;" },
        .{ .name = "lib/one.js", .source = "import { two } from './two.js'; export const three = two + 1;" },
    });
    defer e.destroy();
    try e.run("main.js", "import { three } from 'lib/one.js'; globalThis.make = () => (name, x) => callExternalFunction('send', [name, x.n + three]);");
    try e.start("make()");
    try e.dispatch("go", "{\"n\": 4}");
    try testing.expectEqualStrings("send[\"go\",7];", recorder.calls.items);
    recorder.answer = "{\"ok\": [1, 2]}";
    try testing.expectEqualStrings("2", try e.eval("callExternalFunction('ask').ok[1]"));
    try testing.expectEqualStrings("send[\"go\",7];ask;", recorder.calls.items);
    recorder.answer = null;
    try testing.expectEqualStrings("undefined", try e.eval("String(callExternalFunction('ask', []))"));
    try testing.expectError(error.ScriptFailed, e.start("1"));
    try testing.expectError(error.ScriptFailed, e.run("bad.js", "import 'lib/none.js';"));
    try testing.expectError(error.ScriptFailed, e.dispatch("go", "{"));
}

test "engine: running out of memory is reported, and nothing is left behind" {
    var fail: usize = 0;
    var failed: usize = 0;
    // The engine makes thousands of allocations: a spread of them, not each.
    while (fail < 6000) : (fail += 1 + fail / 16) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail });
        const e = Engine.create(failing.allocator(), testing.io, .{}, .{}, &.{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failed += 1;
            continue;
        };
        defer e.destroy();
        if (e.eval("var s = []; for (var i = 0; i < 100; i++) s.push({ i }); s.length")) |value| {
            try testing.expectEqualStrings("100", value);
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failed += 1;
        }
    }
    try testing.expect(failed > 20);
}
