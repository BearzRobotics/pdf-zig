// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! pdf.js's form scripting (`pdfjs/`, Apache-2.0, see its README) loaded into
//! an engine (decision 0026, step C). It supplies Acrobat's `app`, `doc`,
//! `event`, `util` and field objects.

const std = @import("std");
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const Engine = engine.Engine;

fn module(comptime path: []const u8) engine.Module {
    return .{ .name = "pdfjs/" ++ path, .source = @embedFile("pdfjs/" ++ path) };
}

/// What an engine that takes `load` must be created with.
pub const modules: []const engine.Module = &.{
    module("scripting_api/aform.js"),
    module("scripting_api/app.js"),
    module("scripting_api/app_utils.js"),
    module("scripting_api/color.js"),
    module("scripting_api/common.js"),
    module("scripting_api/console.js"),
    module("scripting_api/constants.js"),
    module("scripting_api/doc.js"),
    module("scripting_api/event.js"),
    module("scripting_api/field.js"),
    module("scripting_api/fullscreen.js"),
    module("scripting_api/initialization.js"),
    module("scripting_api/print_params.js"),
    module("scripting_api/thermometer.js"),
    module("scripting_api/util.js"),
    module("shared/math_clamp.js"),
    module("shared/scripting_utils.js"),
};

/// Gives the engine the scripting layer and the document's `data`: the JSON of
/// what pdf.js's `initSandbox` takes (`objects`, `calculationOrder`,
/// `appInfo`, `docInfo`). Events then go to `Engine.dispatch` as
/// `dispatchEvent` and `timeoutCb`.
pub fn load(gpa: Allocator, e: *Engine, data: []const u8) engine.Error!void {
    try e.run("entry.js", "import { initSandbox } from 'pdfjs/scripting_api/initialization.js'; globalThis.pdfjsScripting = { initSandbox };");
    // Parsed as JSON, not as an object literal, where a key `__proto__` would
    // not be a key.
    const quoted = try std.json.Stringify.valueAlloc(gpa, data, .{});
    defer gpa.free(quoted);
    const source = try std.fmt.allocPrint(gpa, "pdfjsScripting.initSandbox({{ data: JSON.parse({s}) }})", .{quoted});
    defer gpa.free(source);
    try e.start(source);
}
