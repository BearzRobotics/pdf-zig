// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The form scripts of one document, run as the user works (decision 0026,
//! step D).
//!
//! `Session.create` takes the document's fields and scripts, `open` runs what
//! runs on opening, and `dispatch` sends what the user does. Each gives
//! **changes** to fields and **requests**. **Nothing is performed:** a script
//! that asks to print, to go to a page or to wait gives a request, and the
//! caller decides. The scripts cannot open a URL or send a form.
//!
//! The scripting layer lets a script show one dialog, print, go to a page or
//! zoom **once for each thing the user does**; further ones are dropped.
//!
//! Scripts are hostile input: see `engine.zig` for what the limits do and do
//! not cover, and run them in a worker (`Isolation`). A session whose call
//! ended in `TimeLimit` may be left half way through a calculation; drop it.
//! One whose worker is gone gives `WorkerFailed` from then on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const engine = @import("engine.zig");
const sandbox = @import("sandbox.zig");
const worker = @import("worker.zig");
const Engine = engine.Engine;
const Json = std.json.Stringify;

/// Most bytes of fields and scripts given to the engine.
pub const max_data_bytes = 32 << 20;
/// Most bytes of changes and requests one call gives.
pub const max_output_bytes = 4 << 20;
/// How far a field's `/Parent` chain is followed.
const max_parents = 32;

/// Dialogs a script asks for. Without a function: an alert is given as a
/// request, `confirm` is answered no and `prompt` cancelled.
pub const Dialogs = struct {
    ptr: *anyopaque = undefined,
    alert: ?*const fn (ptr: *anyopaque, message: []const u8) void = null,
    confirm: ?*const fn (ptr: *anyopaque, message: []const u8) bool = null,
    /// The answer, or null to cancel. Copied before the next call.
    prompt: ?*const fn (ptr: *anyopaque, question: []const u8, default: []const u8) ?[]const u8 = null,
};

/// Where the scripts run.
pub const Isolation = union(enum) {
    /// In a process of its own: the command that starts it, which must end up
    /// in `worker.run`.
    worker: []const []const u8,
    /// In the caller's process. A script can then **crash or hang the caller**
    /// (see `engine.zig`).
    in_process,
};

pub const Options = struct {
    isolation: Isolation,
    engine: engine.Options = .{},
    dialogs: Dialogs = .{},
    /// What scripts are told in `app.language` and `app.platform`
    /// (`WIN`, `MAC` or `UNIX`). Give only what a file may learn.
    language: []const u8 = "en-US",
    platform: []const u8 = "UNIX",
};

pub const CommitKey = enum(u8) { none = 0, lost_focus = 1, enter = 2, tab = 3 };

pub const Keystroke = struct {
    /// The widget's object number, as `pdf.form.Widget.num`.
    widget: u32,
    /// What the field shows before this key.
    value: []const u8,
    /// What the key puts in place of the selection.
    change: []const u8 = "",
    /// The selection in `value`, in UTF-16 code units; -1 when not known.
    selection_start: i32 = -1,
    selection_end: i32 = -1,
    shift: bool = false,
    modifier: bool = false,
};

pub const FieldEvent = enum { action, focus, blur, mouse_down, mouse_up, mouse_enter, mouse_exit };
pub const DocumentEvent = enum { will_save, did_save, will_print, did_print, will_close };

pub const Event = union(enum) {
    keystroke: Keystroke,
    /// The field is done with: validate, calculate and format.
    commit: struct { widget: u32, value: []const u8, key: CommitKey = .lost_focus },
    /// `action` is a click's `/A`; the others are of `/AA`.
    field: struct { widget: u32, event: FieldEvent },
    page: struct { index: usize, open: bool },
    document: DocumentEvent,
    /// The caller has reset these widgets to their default values.
    reset: []const u32,
    /// A timer asked for by a `Request.timer` has come due.
    timer: struct { id: u32, repeat: bool },
};

pub const Value = union(enum) {
    text: []const u8,
    /// The selection of a list that takes several.
    many: []const []const u8,
};

pub const Display = enum { visible, hidden, no_print, no_view };

/// What a script did to a field. Only what it set is given.
pub const Change = struct {
    widget: u32,
    /// The field's other widgets, which change alike.
    siblings: []const u32 = &.{},
    value: ?Value = null,
    /// What to show in place of `value`, when a format script gave it.
    formatted: ?[]const u8 = null,
    selection: ?[2]i32 = null,
    focus: bool = false,
    hidden: ?bool = null,
    read_only: ?bool = null,
    required: ?bool = null,
    display: ?Display = null,
    /// The message as the scripting layer sent it, for what has no field here
    /// (colours, list items and the like).
    json: []const u8,
};

pub const Request = union(enum) {
    alert: []const u8,
    /// Pages are 0-based and null for all.
    print: struct { start: ?i64, end: ?i64 },
    /// 0-based.
    page: i64,
    /// A factor as text, or `page-fit`, `page-width`, `page-height`, `auto`.
    zoom: []const u8,
    layout: []const u8,
    /// `console.println`.
    log: []const u8,
    /// A script failed.
    script_error: []const u8,
    /// Dispatch `.timer` with this id after `milliseconds`.
    timer: struct { id: u32, milliseconds: u64, repeat: bool },
    clear_timer: u32,
    other: struct { command: []const u8, json: []const u8 },
};

/// Valid until the next call on the session.
pub const Result = struct {
    changes: []const Change,
    requests: []const Request,
    /// There was more than `max_output_bytes`.
    truncated: bool,
};

pub const Error = worker.Error || error{
    /// The fields and scripts pass `max_data_bytes`.
    TooLarge,
};

pub const Session = struct {
    gpa: Allocator,
    runner: Runner,
    dialogs: Dialogs,
    /// What the current call gives.
    arena: std.heap.ArenaAllocator,
    /// The scripts of each page, as JSON, for the page events.
    page_scripts: []const ?[]const u8 = &.{},
    kept: std.heap.ArenaAllocator,
    changes: std.ArrayList(Change) = .empty,
    requests: std.ArrayList(Request) = .empty,
    output: usize = 0,
    truncated: bool = false,
    /// The scripting layer asked to be told when "the user did something" is past.
    activated: bool = false,

    const Runner = union(enum) {
        local: *Engine,
        worker: *worker.Client,
    };

    /// Reads the document's fields and scripts and starts them. `doc` is not
    /// used after this returns.
    pub fn create(gpa: Allocator, io: std.Io, doc: *pdf.Document, page_list: pdf.pages.PageList, options: Options) Error!*Session {
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .runner = undefined,
            .dialogs = options.dialogs,
            .arena = .init(gpa),
            .kept = .init(gpa),
        };
        errdefer self.kept.deinit();
        errdefer self.arena.deinit();

        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const data = try self.gather(scratch.allocator(), doc, page_list, options);

        const host: engine.Host = .{ .ptr = self, .call = hostCall };
        switch (options.isolation) {
            .worker => |argv| self.runner = .{ .worker = try worker.Client.start(gpa, io, argv, options.engine, host, data) },
            .in_process => {
                const local = try Engine.create(gpa, io, options.engine, host, sandbox.modules);
                errdefer local.destroy();
                try sandbox.load(gpa, local, data);
                self.runner = .{ .local = local };
            },
        }
        return self;
    }

    pub fn destroy(self: *Session) void {
        const gpa = self.gpa;
        switch (self.runner) {
            inline else => |r| r.destroy(),
        }
        self.arena.deinit();
        self.kept.deinit();
        gpa.destroy(self);
    }

    /// Runs the document's scripts and its opening actions, and formats the
    /// fields. Call it first.
    pub fn open(self: *Session) Error!Result {
        self.begin();
        try self.send("{\"id\":\"doc\",\"name\":\"Open\",\"pageNumber\":1}");
        return self.end();
    }

    pub fn dispatch(self: *Session, event: Event) Error!Result {
        self.begin();
        const a = self.arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        const timer = event == .timer;
        self.write(&out.writer, event) catch return error.OutOfMemory;
        if (out.written().len > 0) {
            if (timer) try self.run("timeoutCb", out.written()) else try self.send(out.written());
        }
        return self.end();
    }

    fn begin(self: *Session) void {
        _ = self.arena.reset(.retain_capacity);
        self.changes = .empty;
        self.requests = .empty;
        self.output = 0;
        self.truncated = false;
        self.activated = false;
    }

    fn end(self: *Session) Error!Result {
        // A script may print or save only while it answers the user.
        if (self.activated) try self.run("timeoutCb", "{\"callbackId\":0,\"interval\":false}");
        return .{ .changes = self.changes.items, .requests = self.requests.items, .truncated = self.truncated };
    }

    fn send(self: *Session, json: []const u8) Error!void {
        try self.run("dispatchEvent", json);
    }

    fn run(self: *Session, name: []const u8, json: []const u8) Error!void {
        switch (self.runner) {
            inline else => |r| try r.dispatch(name, json),
        }
    }

    fn write(self: *Session, w: *std.Io.Writer, event: Event) (std.Io.Writer.Error || Allocator.Error)!void {
        const a = self.arena.allocator();
        var j: Json = .{ .writer = w };
        var buf: [16]u8 = undefined;
        switch (event) {
            .keystroke => |k| try j.write(.{
                .id = id(&buf, k.widget),
                .name = "Keystroke",
                .value = try utf8(a, k.value),
                .change = try utf8(a, k.change),
                .selStart = k.selection_start,
                .selEnd = k.selection_end,
                .shift = k.shift,
                .modifier = k.modifier,
                .willCommit = false,
            }),
            .commit => |c| try j.write(.{
                .id = id(&buf, c.widget),
                .name = "Keystroke",
                .value = try utf8(a, c.value),
                .change = "",
                .willCommit = true,
                .commitKey = @backingInt(c.key),
            }),
            .field => |f| try j.write(.{ .id = id(&buf, f.widget), .name = switch (f.event) {
                .action => "Action",
                .focus => "Focus",
                .blur => "Blur",
                .mouse_down => "Mouse Down",
                .mouse_up => "Mouse Up",
                .mouse_enter => "Mouse Enter",
                .mouse_exit => "Mouse Exit",
            } }),
            .page => |p| {
                const scripts = if (p.index < self.page_scripts.len) self.page_scripts[p.index] else null;
                try j.beginObject();
                try field(&j, "id", "page");
                try field(&j, "name", if (p.open) "PageOpen" else "PageClose");
                try field(&j, "pageNumber", p.index + 1);
                try j.objectField("actions");
                if (scripts) |s| try j.print("{s}", .{s}) else try j.write(null);
                try j.endObject();
            },
            .document => |d| try j.write(.{ .id = "doc", .name = switch (d) {
                .will_save => "WillSave",
                .did_save => "DidSave",
                .will_print => "WillPrint",
                .did_print => "DidPrint",
                .will_close => "WillClose",
            } }),
            .reset => |widgets| {
                try j.beginObject();
                try field(&j, "id", "app");
                try field(&j, "name", "ResetForm");
                try j.objectField("ids");
                try j.beginArray();
                for (widgets) |n| try j.write(id(&buf, n));
                try j.endArray();
                try j.endObject();
            },
            // Id 0 is the session's own.
            .timer => |t| if (t.id != 0) try j.write(.{ .callbackId = t.id, .interval = t.repeat }),
        }
    }

    // ---- the data the scripting layer starts from --------------------------

    const Scripts = std.array_hash_map.String(std.ArrayList([]const u8));

    fn gather(self: *Session, a: Allocator, doc: *pdf.Document, page_list: pdf.pages.PageList, options: Options) Error![]const u8 {
        const before = doc.oom_events;
        var out: std.Io.Writer.Allocating = .init(a);
        var j: Json = .{ .writer = &out.writer };
        var reader: pdf.action.Reader = .init(a, doc, page_list);
        defer reader.deinit();
        self.gatherInto(a, doc, page_list, &reader, &j, &out, options) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.TooLarge,
        };
        try doc.checkMemory(before);
        return out.written();
    }

    fn gatherInto(
        self: *Session,
        a: Allocator,
        doc: *pdf.Document,
        page_list: pdf.pages.PageList,
        reader: *pdf.action.Reader,
        j: *Json,
        out: *std.Io.Writer.Allocating,
        options: Options,
    ) (std.Io.Writer.Error || Allocator.Error || error{TooLarge})!void {
        const fields = try pdf.form.fields(a, doc, page_list);
        // One entry for each name, holding its widgets.
        var names: std.array_hash_map.String(std.ArrayList(usize)) = .empty;
        for (fields, 0..) |f, i| {
            const gop = try names.getOrPut(a, try utf8(a, f.name));
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, i);
        }
        try j.beginObject();
        try j.objectField("objects");
        try j.beginObject();
        for (names.keys(), names.values()) |name, indices| {
            try j.objectField(name);
            try j.beginArray();
            for (indices.items) |i| try writeField(a, doc, reader, j, out, name, fields[i]);
            try j.endArray();
        }
        try j.endObject();

        var buf: [16]u8 = undefined;
        try j.objectField("calculationOrder");
        try j.beginArray();
        if (doc.catalog()) |cat| if (doc.getDict(cat, "AcroForm")) |form| if (doc.getArray(form, "CO")) |order| {
            for (order) |item| if (item == .ref) try j.write(id(&buf, item.ref.num));
        };
        try j.endArray();

        try field(j, "appInfo", .{ .language = try utf8(a, options.language), .platform = try utf8(a, options.platform) });

        const info = try pdf.docinfo.read(a, doc);
        try j.objectField("docInfo");
        try j.beginObject();
        try field(j, "numPages", page_list.entries.len);
        inline for (.{ .{ "Title", info.title }, .{ "Author", info.author }, .{ "Subject", info.subject }, .{ "Keywords", info.keywords }, .{ "Creator", info.creator }, .{ "Producer", info.producer }, .{ "CreationDate", info.created }, .{ "ModDate", info.modified } }) |entry| {
            if (entry[1].len > 0) try field(j, entry[0], try utf8(a, entry[1]));
        }
        var scripts: Scripts = .empty;
        for (try reader.catalogActions()) |t| try collect(a, &scripts, documentName(t.trigger) orelse continue, t.actions);
        for (try reader.documentScripts()) |s| try add(a, &scripts, try utf8(a, s.name), s.source);
        try j.objectField("actions");
        try writeScripts(j, out, scripts);
        try j.endObject();
        try j.endObject();

        const per_page = try self.kept.allocator().alloc(?[]const u8, page_list.entries.len);
        var total: usize = 0;
        for (per_page, 0..) |*slot, n| {
            slot.* = null;
            const page = pdf.pages.page(doc, page_list, n) orelse continue;
            var of_page: Scripts = .empty;
            for (try reader.pageActions(page)) |t| try collect(a, &of_page, if (t.trigger == .page_open) "PageOpen" else "PageClose", t.actions);
            if (of_page.count() == 0) continue;
            var kept: std.Io.Writer.Allocating = .init(self.kept.allocator());
            var pj: Json = .{ .writer = &kept.writer };
            try writeScripts(&pj, &kept, of_page);
            total += kept.written().len;
            if (total > max_data_bytes) return error.TooLarge;
            slot.* = kept.written();
        }
        self.page_scripts = per_page;
    }

    fn writeField(
        a: Allocator,
        doc: *pdf.Document,
        reader: *pdf.action.Reader,
        j: *Json,
        out: *std.Io.Writer.Allocating,
        name: []const u8,
        f: pdf.form.Field,
    ) (std.Io.Writer.Error || Allocator.Error || error{TooLarge})!void {
        var buf: [16]u8 = undefined;
        const default = try defaultValue(a, doc, f.num);
        var merged = false;
        for (f.widgets) |w| if (w.num != 0) {
            if (w.num == f.num) merged = true;
            const d = doc.resolve(.{ .ref = .{ .num = w.num, .gen = 0 } }).asDict() orelse continue;
            var scripts: Scripts = .empty;
            for (try reader.actionsOf(d)) |t| try collect(a, &scripts, fieldName(t.trigger) orelse continue, t.actions);
            const mk = doc.getDict(d, "MK");
            const shown = (doc.getInt(d, "F") orelse 0) & (2 | 32) == 0;

            try j.beginObject();
            try field(j, "id", id(&buf, w.num));
            try field(j, "name", name);
            try field(j, "type", switch (f.kind) {
                .checkbox => "checkbox",
                .radio => "radiobutton",
                .push_button => "button",
                .combo => "combobox",
                .list => "listbox",
                .signature => "signature",
                .text, .unknown => "text",
            });
            try j.objectField("value");
            switch (f.kind) {
                .combo, .list => if (f.selected.len > 0) try j.write(try utf8(a, f.selected[0])) else try j.write(null),
                .signature, .push_button => try j.write(null),
                else => try j.write(try utf8(a, f.value)),
            }
            try field(j, "defaultValue", default);
            try field(j, "editable", !f.read_only);
            try field(j, "readonly", f.read_only);
            try field(j, "required", f.required);
            try field(j, "hidden", !shown);
            try field(j, "page", w.page orelse 0);
            try field(j, "rect", [4]f64{ w.rect.x0, w.rect.y0, w.rect.x1, w.rect.y1 });
            try j.objectField("strokeColor");
            try writeColor(doc, j, mk, "BC");
            try j.objectField("fillColor");
            try writeColor(doc, j, mk, "BG");
            const turn: i64 = if (mk) |m| doc.getInt(m, "R") orelse 0 else 0;
            try field(j, "rotation", @mod(turn, 360));
            switch (f.kind) {
                .text => {
                    try field(j, "multiline", f.multiline);
                    try field(j, "password", f.password);
                    try field(j, "comb", f.comb);
                    if (f.max_len) |n| try field(j, "charLimit", n);
                },
                .checkbox, .radio => try field(j, "exportValues", try utf8(a, w.on_state)),
                .combo, .list => {
                    try field(j, "multipleSelection", f.multi_select);
                    try field(j, "numItems", f.options.len);
                    try j.objectField("items");
                    try j.beginArray();
                    for (f.options, 0..) |label, i| {
                        const exported = if (i < f.exports.len) f.exports[i] else label;
                        try j.write(.{ .exportValue = try utf8(a, exported), .displayValue = try utf8(a, label) });
                        if (out.written().len > max_data_bytes) return error.TooLarge;
                    }
                    try j.endArray();
                },
                else => {},
            }
            try j.objectField("actions");
            try writeScripts(j, out, scripts);
            try j.endObject();
        };
        // A field apart from its widgets, which the calculation order names.
        if (!merged and f.num != 0) try j.write(.{ .id = id(&buf, f.num), .name = name, .type = "" });
        if (out.written().len > max_data_bytes) return error.TooLarge;
    }

    fn writeColor(doc: *pdf.Document, j: *Json, mk: ?pdf.Dict, key: []const u8) std.Io.Writer.Error!void {
        const items = (if (mk) |m| doc.getArray(m, key) else null) orelse return j.write(null);
        const space: []const u8 = switch (items.len) {
            1 => "G",
            3 => "RGB",
            4 => "CMYK",
            else => return j.write(null),
        };
        try j.beginArray();
        try j.write(space);
        for (items) |item| {
            const v = doc.resolve(item).asNum() orelse 0;
            try j.write(if (std.math.isFinite(v)) std.math.clamp(v, 0, 1) else 0);
        }
        try j.endArray();
    }

    fn defaultValue(a: Allocator, doc: *pdf.Document, num: u32) Allocator.Error![]const u8 {
        var node = doc.resolve(.{ .ref = .{ .num = num, .gen = 0 } }).asDict() orelse return "";
        for (0..max_parents) |_| {
            if (doc.get(node, "DV")) |v| {
                const first = if (v == .array and v.array.len > 0) doc.resolve(v.array[0]) else v;
                return switch (first) {
                    .string => |s| pdf.write.textToUtf8(a, s),
                    .name => |n| utf8(a, n),
                    else => "",
                };
            }
            node = doc.getDict(node, "Parent") orelse break;
        }
        return "";
    }

    /// The scripts among `actions`, in order, under `name`.
    fn collect(a: Allocator, scripts: *Scripts, name: []const u8, actions: []const pdf.action.Action) Allocator.Error!void {
        for (actions) |x| switch (x) {
            .javascript => |source| try add(a, scripts, name, source),
            else => {},
        };
    }

    fn add(a: Allocator, scripts: *Scripts, name: []const u8, source: []const u8) Allocator.Error!void {
        if (source.len == 0) return;
        const gop = try scripts.getOrPut(a, name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, source);
    }

    fn writeScripts(j: *Json, out: *std.Io.Writer.Allocating, scripts: Scripts) (std.Io.Writer.Error || error{TooLarge})!void {
        try j.beginObject();
        for (scripts.keys(), scripts.values()) |name, sources| {
            try j.objectField(name);
            try j.beginArray();
            // One script may be shared by thousands of fields.
            for (sources.items) |s| {
                if (s.len > max_data_bytes -| out.written().len) return error.TooLarge;
                try j.write(s);
            }
            try j.endArray();
        }
        try j.endObject();
    }

    fn documentName(t: pdf.action.Trigger) ?[]const u8 {
        return switch (t) {
            .open => "OpenAction",
            .will_close => "WillClose",
            .will_save => "WillSave",
            .did_save => "DidSave",
            .will_print => "WillPrint",
            .did_print => "DidPrint",
            else => null,
        };
    }

    fn fieldName(t: pdf.action.Trigger) ?[]const u8 {
        return switch (t) {
            .activate => "Action",
            .cursor_enter => "Mouse Enter",
            .cursor_exit => "Mouse Exit",
            .mouse_down => "Mouse Down",
            .mouse_up => "Mouse Up",
            .focus => "Focus",
            .blur => "Blur",
            .page_opened => "PageOpen",
            .page_closed => "PageClose",
            .page_visible => "PageVisible",
            .page_invisible => "PageInvisible",
            .keystroke => "Keystroke",
            .format => "Format",
            .validate => "Validate",
            .calculate => "Calculate",
            else => null,
        };
    }

    // ---- what the scripts say -----------------------------------------------

    fn hostCall(ptr: *anyopaque, name: []const u8, borrowed: []const u8) Allocator.Error!?[]const u8 {
        const self: *Session = @ptrCast(@alignCast(ptr));
        const a = self.arena.allocator();
        // Freed when this returns, and the parsed strings may point into it.
        const args_json = try a.dupe(u8, borrowed);
        const args: []const std.json.Value = blk: {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, args_json, .{ .duplicate_field_behavior = .use_last }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => break :blk &.{},
            };
            break :blk if (parsed == .array) parsed.array.items else &.{};
        };
        const first: std.json.Value = if (args.len > 0) args[0] else .null;
        const eql = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (eql(name, "send")) {
            try self.take(first, args_json);
        } else if (eql(name, "setTimeout") or eql(name, "setInterval")) {
            const number = integer(first) orelse return null;
            const ms = integer(if (args.len > 1) args[1] else .null) orelse 0;
            if (number == 0) {
                self.activated = true;
            } else if (std.math.cast(u32, number)) |timer| {
                try self.request(.{ .timer = .{ .id = timer, .milliseconds = @intCast(@max(ms, 0)), .repeat = eql(name, "setInterval") } }, 32);
            }
        } else if (eql(name, "clearTimeout") or eql(name, "clearInterval")) {
            const timer = std.math.cast(u32, integer(first) orelse return null) orelse return null;
            if (timer != 0) try self.request(.{ .clear_timer = timer }, 16);
        } else if (eql(name, "alert")) {
            const message = string(first) orelse return null;
            if (self.dialogs.alert) |f| f(self.dialogs.ptr, message) else try self.request(.{ .alert = message }, message.len);
        } else if (eql(name, "confirm")) {
            const message = string(first) orelse return "false";
            const yes = if (self.dialogs.confirm) |f| f(self.dialogs.ptr, message) else false;
            return if (yes) "true" else "false";
        } else if (eql(name, "prompt")) {
            const question = string(first) orelse return "null";
            const f = self.dialogs.prompt orelse return "null";
            const default = (if (args.len > 1) string(args[1]) else null) orelse "";
            const answer = f(self.dialogs.ptr, question, default) orelse return "null";
            return try std.json.Stringify.valueAlloc(a, try utf8(a, answer), .{});
        }
        return null;
    }

    fn take(self: *Session, message: std.json.Value, raw: []const u8) Allocator.Error!void {
        if (message != .object) return;
        const a = self.arena.allocator();
        const m = message.object;
        // The arguments are `[message]`.
        const json = if (raw.len >= 2) raw[1 .. raw.len - 1] else raw;
        if (m.get("command")) |command_value| {
            const command = string(command_value) orelse return;
            const value = m.get("value") orelse .null;
            const eql = struct {
                fn f(x: []const u8, y: []const u8) bool {
                    return std.mem.eql(u8, x, y);
                }
            }.f;
            const r: Request = if (eql(command, "print"))
                .{ .print = .{ .start = if (m.get("start")) |v| integer(v) else null, .end = if (m.get("end")) |v| integer(v) else null } }
            else if (eql(command, "page-num"))
                .{ .page = integer(value) orelse return }
            else if (eql(command, "zoom"))
                .{ .zoom = try asText(a, value) orelse return }
            else if (eql(command, "layout"))
                .{ .layout = string(value) orelse return }
            else if (eql(command, "println"))
                .{ .log = string(value) orelse return }
            else if (eql(command, "error"))
                .{ .script_error = string(value) orelse return }
            else
                .{ .other = .{ .command = command, .json = json } };
            return self.request(r, raw.len);
        }
        const widget = widgetNumber(m.get("id") orelse return) orelse return;
        var change: Change = .{ .widget = widget, .json = json };
        if (m.get("siblings")) |list| if (list == .array) {
            var out: std.ArrayList(u32) = .empty;
            for (list.array.items) |item| if (widgetNumber(item)) |n| try out.append(a, n);
            change.siblings = out.items;
        };
        if (m.get("value")) |v| {
            if (v == .array) {
                var out: std.ArrayList([]const u8) = .empty;
                for (v.array.items) |item| try out.append(a, try asText(a, item) orelse "");
                change.value = .{ .many = out.items };
            } else if (try asText(a, v)) |s| change.value = .{ .text = s };
        }
        if (m.get("formattedValue")) |v| change.formatted = try asText(a, v);
        if (m.get("selRange")) |v| if (v == .array and v.array.items.len == 2) {
            const from = std.math.cast(i32, integer(v.array.items[0]) orelse -1) orelse -1;
            const to = std.math.cast(i32, integer(v.array.items[1]) orelse -1) orelse -1;
            change.selection = .{ from, to };
        };
        change.focus = boolean(m.get("focus")) orelse false;
        change.hidden = boolean(m.get("hidden"));
        change.read_only = boolean(m.get("readonly"));
        change.required = boolean(m.get("required"));
        if (m.get("display")) |v| if (integer(v)) |n| if (n >= 0 and n <= 3) {
            change.display = @fromBackingInt(@intCast(@as(u8, @intCast(n))));
        };
        if (!self.room(raw.len)) return;
        try self.changes.append(a, change);
    }

    fn request(self: *Session, r: Request, size: usize) Allocator.Error!void {
        if (!self.room(size)) return;
        try self.requests.append(self.arena.allocator(), r);
    }

    /// The scripts' output is held outside the engine's memory limit.
    fn room(self: *Session, size: usize) bool {
        self.output +|= size +| 64;
        if (self.output > max_output_bytes) self.truncated = true;
        return !self.truncated;
    }

    fn widgetNumber(v: std.json.Value) ?u32 {
        const s = string(v) orelse return null;
        if (s.len < 2 or s[s.len - 1] != 'R') return null;
        return std.fmt.parseInt(u32, s[0 .. s.len - 1], 10) catch null;
    }

    fn string(v: std.json.Value) ?[]const u8 {
        return if (v == .string) v.string else null;
    }

    fn boolean(v: ?std.json.Value) ?bool {
        const b = v orelse return null;
        return if (b == .bool) b.bool else null;
    }

    fn integer(v: std.json.Value) ?i64 {
        return switch (v) {
            .integer => |n| n,
            .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else null,
            else => null,
        };
    }

    /// A string, number or boolean as text; null for `null` and the rest.
    fn asText(a: Allocator, v: std.json.Value) Allocator.Error!?[]const u8 {
        return switch (v) {
            .string => |s| s,
            .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
            .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
            .number_string => |s| s,
            .bool => |b| if (b) "true" else "false",
            else => null,
        };
    }

    fn id(buf: *[16]u8, num: u32) []const u8 {
        return std.fmt.bufPrint(buf, "{d}R", .{num}) catch unreachable;
    }

    fn field(j: *Json, name: []const u8, value: anytype) std.Io.Writer.Error!void {
        try j.objectField(name);
        try j.write(value);
    }

    /// `s` with what is not UTF-8 replaced: names from a file are bytes.
    fn utf8(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
        if (std.unicode.utf8ValidateSlice(s)) return s;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) {
            const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const ok = len <= s.len - i and std.unicode.utf8ValidateSlice(s[i..][0..len]);
            try out.appendSlice(a, if (ok) s[i..][0..len] else "\u{FFFD}");
            i += if (ok) len else 1;
        }
        return out.items;
    }
};

test "session: host calls of any shape" {
    // What an engine that was taken over could send. The seed is fixed.
    var s: Session = .{ .gpa = std.testing.allocator, .runner = undefined, .dialogs = .{}, .arena = .init(std.testing.allocator), .kept = .init(std.testing.allocator) };
    defer s.arena.deinit();
    const names = [_][]const u8{ "send", "setTimeout", "setInterval", "clearTimeout", "clearInterval", "alert", "confirm", "prompt", "other" };
    const keys = [_][]const u8{
        "id",    "command", "value",    "siblings", "selRange", "display", "hidden", "formattedValue",
        "start", "end",     "readonly", "required", "focus",    "x",
    };
    const values = [_][]const u8{
        "\"7R\"",      "\"R\"",     "\"print\"",  "\"page-num\"",         "\"zoom\"",    "\"layout\"",
        "\"println\"", "\"error\"", "\"x\"",      "\"\\u0000\"",          "\"\\ud800\"", "0",
        "-1",          "3",         "4294967296", "99999999999999999999", "1e300",       "-1.5",
        "true",        "null",      "{}",         "\"\xff\"",
    };
    var prng: std.Random.DefaultPrng = .init(0x0026);
    const random = prng.random();
    var buf: [2048]u8 = undefined;
    for (0..20_000) |round| {
        if (round % 64 == 0) s.begin();
        var w: std.Io.Writer = .fixed(&buf);
        // The arguments of a call: an object or a value, perhaps then another.
        w.writeAll("[{") catch unreachable;
        for (0..random.uintLessThan(usize, 6)) |i| {
            if (i > 0) w.writeByte(',') catch unreachable;
            // Most name a widget or a command, which is what is looked for first.
            const key = if (i == 0 and random.boolean()) "id" else keys[random.uintLessThan(usize, keys.len)];
            w.print("\"{s}\":", .{key}) catch unreachable;
            if (std.mem.eql(u8, key, "id") and random.boolean()) {
                w.writeAll("\"7R\"") catch unreachable;
            } else if (random.boolean()) {
                w.writeAll(values[random.uintLessThan(usize, values.len)]) catch unreachable;
            } else {
                w.writeByte('[') catch unreachable;
                for (0..random.uintLessThan(usize, 4)) |j| {
                    if (j > 0) w.writeByte(',') catch unreachable;
                    w.writeAll(values[random.uintLessThan(usize, values.len)]) catch unreachable;
                }
                w.writeByte(']') catch unreachable;
            }
        }
        w.writeByte('}') catch unreachable;
        if (random.boolean()) w.print(",{s}", .{values[random.uintLessThan(usize, values.len)]}) catch unreachable;
        w.writeByte(']') catch unreachable;
        const sent = w.buffered();
        // Some are damaged after being built.
        if (random.uintLessThan(u8, 4) == 0) buf[random.uintLessThan(usize, sent.len)] = random.int(u8);
        const to = if (random.boolean()) "send" else names[random.uintLessThan(usize, names.len)];
        _ = try Session.hostCall(&s, to, sent);
    }
}
