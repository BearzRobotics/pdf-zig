// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! pdf.js's scripting on the engine (decision 0026, step C).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const sandbox = @import("sandbox.zig");
const Engine = engine.Engine;

const Recorder = struct {
    sent: std.ArrayList(u8) = .empty,

    fn call(ptr: *anyopaque, name: []const u8, args: []const u8) Allocator.Error!?[]const u8 {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        // Timers for "the user did something" are of no interest here.
        if (std.mem.eql(u8, name, "send")) try self.sent.print(testing.allocator, "{s}\n", .{args});
        return null;
    }
};

const data =
    \\{"objects": {
    \\  "a": [{"id": "1R", "name": "a", "type": "text", "value": "40", "actions": null}],
    \\  "b": [{"id": "2R", "name": "b", "type": "text", "value": "3", "actions": null}],
    \\  "total": [{"id": "3R", "name": "total", "type": "text", "value": "", "actions": {
    \\    "Calculate": ["AFSimple_Calculate(\"SUM\", [\"a\", \"b\"]);"],
    \\    "Format": ["AFNumber_Format(2, 0, 0, 0, \"$\", true);"]}}],
    \\  "__proto__": [{"id": "4R", "name": "__proto__", "type": "text", "value": "7", "actions": null}]},
    \\ "calculationOrder": ["3R"],
    \\ "appInfo": {"language": "en-US", "platform": "UNIX"},
    \\ "docInfo": {"actions": null, "numPages": 1}}
;

test "sandbox: a calculation and a format" {
    var recorder: Recorder = .{};
    defer recorder.sent.deinit(testing.allocator);
    const e = try Engine.create(testing.allocator, testing.io, .{}, .{ .ptr = &recorder, .call = Recorder.call }, sandbox.modules);
    defer e.destroy();
    try sandbox.load(testing.allocator, e, data);
    try e.dispatch("dispatchEvent", "{\"id\": \"doc\", \"name\": \"Open\", \"pageNumber\": 1}");
    recorder.sent.clearRetainingCapacity();
    try e.dispatch("dispatchEvent", "{\"id\": \"1R\", \"name\": \"Keystroke\", \"value\": \"40\", \"change\": \"\", \"willCommit\": true, \"commitKey\": 1}");
    try testing.expect(std.mem.indexOf(u8, recorder.sent.items, "\"id\":\"3R\",\"value\":43,\"formattedValue\":\"$43.00\"") != null);
    // A field of that name is a field like another.
    try testing.expectEqualStrings("7", try e.eval("String(getField('__proto__').value)"));
    // The way to the host is the scripting layer's alone.
    try testing.expectEqualStrings("undefined undefined", try e.eval("[typeof callExternalFunction, typeof pdfjsScripting].join(' ')"));
}
