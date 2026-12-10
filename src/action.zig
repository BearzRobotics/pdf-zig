// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The actions of a document (ISO 32000-1:2008, 12.6, and what PDF 2.0 adds),
//! read and reported (decision 0026).
//!
//! **Nothing here is run, followed or opened.** Every name, address and script
//! is as an untrusted file gives it.
//!
//! A `Reader` holds what one reading may still spend: use an arena, ask for
//! what is needed, and drop both.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const outline = @import("outline.zig");
const write = @import("write.zig");
const link = @import("link.zig");

const Object = object.Object;
const Dict = object.Dict;
const Document = document.Document;

/// Most actions one reader gives.
pub const max_actions = 100_000;
/// Most actions in one chain through `/Next`.
pub const max_chain = 256;
/// Most targets, fields or layer changes one reader gives.
pub const max_entries = 100_000;
/// Most bytes of script one reader decodes.
pub const max_script_bytes = 16 << 20;
/// How far a field's `/Parent` chain is followed.
const max_parents = 32;

/// What sets an action off. `activate` is a click on a link, button or
/// bookmark (`/A`) and `open` the catalog's `/OpenAction`; the rest are the
/// keys of `/AA` (tables 194 to 197).
pub const Trigger = enum {
    activate,
    open,
    // Annotations.
    cursor_enter,
    cursor_exit,
    mouse_down,
    mouse_up,
    focus,
    blur,
    page_opened,
    page_closed,
    page_visible,
    page_invisible,
    // Form fields.
    keystroke,
    format,
    validate,
    calculate,
    // Pages.
    page_open,
    page_close,
    // The document.
    will_close,
    will_save,
    did_save,
    will_print,
    did_print,
};

const Key = struct { []const u8, Trigger };
const annotation_keys = [_]Key{
    .{ "E", .cursor_enter },    .{ "X", .cursor_exit },  .{ "D", .mouse_down },
    .{ "U", .mouse_up },        .{ "Fo", .focus },       .{ "Bl", .blur },
    .{ "PO", .page_opened },    .{ "PC", .page_closed }, .{ "PV", .page_visible },
    .{ "PI", .page_invisible },
};
const field_keys = [_]Key{ .{ "K", .keystroke }, .{ "F", .format }, .{ "V", .validate }, .{ "C", .calculate } };
const page_keys = [_]Key{ .{ "O", .page_open }, .{ "C", .page_close } };
const document_keys = [_]Key{
    .{ "WC", .will_close }, .{ "WS", .will_save }, .{ "DS", .did_save },
    .{ "WP", .will_print }, .{ "DP", .did_print },
};

/// A field or annotation an action names.
pub const Subject = union(enum) {
    /// A fully qualified field name.
    name: []const u8,
    /// The object number of a field or annotation dictionary.
    object: u32,
};

pub const Place = struct {
    /// Null when the destination cannot be resolved.
    dest: ?outline.Destination = null,
    /// The named destination, when one is used.
    name: ?[]const u8 = null,
};

/// A place in another file.
pub const Remote = struct {
    /// The file specification's name, empty when there is none.
    file: []const u8 = "",
    /// Page index, 0-based.
    page: ?usize = null,
    name: ?[]const u8 = null,
    new_window: ?bool = null,
};

pub const LayerChange = struct {
    pub const Op = enum { on, off, toggle };
    op: Op,
    /// The object number of the optional content group.
    layer: u32,
};

pub const Action = union(enum) {
    goto: Place,
    goto_remote: Remote,
    /// To an embedded file; the path through the target dictionaries is not read.
    goto_embedded: Remote,
    launch: struct { file: []const u8, new_window: ?bool },
    thread: struct { file: []const u8 },
    /// As in `link.Target.uri`: UTF-8 without control characters.
    uri: struct { uri: []const u8, is_map: bool },
    /// `sound` is the object number of the sound stream, 0 if direct.
    sound: struct { sound: u32, volume: f64, synchronous: bool, repeat: bool, mix: bool },
    movie: struct { annotation: u32, title: []const u8, operation: []const u8 },
    hide: struct { targets: []const Subject, hide: bool },
    named: []const u8,
    submit_form: struct { url: []const u8, fields: []const Subject, flags: u32 },
    reset_form: struct { fields: []const Subject, flags: u32 },
    import_data: struct { file: []const u8 },
    javascript: []const u8,
    set_layers: struct { changes: []const LayerChange, preserve_radio: bool },
    /// `script` is empty when there is none.
    rendition: struct { operation: ?i64, annotation: u32, script: []const u8 },
    /// The transition's style (table 162), `R` when it gives none.
    transition: []const u8,
    goto_3d_view: struct { annotation: u32 },
    /// A type with no case here (`GoToDp`, `RichMediaExecute`, or none of the
    /// standard's), or one that cannot be read: its `/S`.
    other: []const u8,
};

pub const Triggered = struct {
    trigger: Trigger,
    /// In the order they are to be performed.
    actions: []const Action,
};

pub const Script = struct {
    /// Its name in the `/Names /JavaScript` tree.
    name: []const u8,
    source: []const u8,
};

pub const Reader = struct {
    a: Allocator,
    doc: *Document,
    page_list: pages.PageList,
    page_of: outline.PageIndex = .empty,
    work: outline.Work = .{},
    indexed: bool = false,
    text_left: usize = write.max_listed_bytes,
    script_left: usize = max_script_bytes,
    actions_left: usize = max_actions,
    entries_left: usize = max_entries,
    /// Scripts already decoded, by stream object number: forms often give many
    /// fields the same one.
    scripts: std.AutoHashMapUnmanaged(u32, []const u8) = .empty,

    pub fn init(a: Allocator, doc: *Document, page_list: pages.PageList) Reader {
        return .{ .a = a, .doc = doc, .page_list = page_list };
    }

    pub fn deinit(self: *Reader) void {
        self.work.deinit();
        self.page_of.deinit(self.a);
        self.scripts.deinit(self.a);
    }

    /// The catalog's `/OpenAction` and `/AA`.
    pub fn catalogActions(self: *Reader) Allocator.Error![]const Triggered {
        const before = self.doc.oom_events;
        var out: std.ArrayList(Triggered) = .empty;
        if (self.doc.catalog()) |cat| {
            if (cat.get("OpenAction")) |o| try self.add(&out, .open, o);
            if (self.doc.getDict(cat, "AA")) |aa| try self.addKeys(&out, aa, &document_keys);
        }
        try self.doc.checkMemory(before);
        return out.items;
    }

    /// The scripts of the `/Names /JavaScript` tree, run when the document is
    /// opened, in the tree's order.
    pub fn documentScripts(self: *Reader) Allocator.Error![]const Script {
        const before = self.doc.oom_events;
        var out: std.ArrayList(Script) = .empty;
        if (self.doc.catalog()) |cat| if (self.doc.getDict(cat, "Names")) |names| if (self.doc.getDict(names, "JavaScript")) |root| {
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(self.a);
            try self.scriptNode(&out, &seen, root, 0);
        };
        try self.doc.checkMemory(before);
        return out.items;
    }

    fn scriptNode(self: *Reader, out: *std.ArrayList(Script), seen: *std.AutoHashMapUnmanaged(u32, void), node: Dict, depth: usize) Allocator.Error!void {
        if (depth > 16 or self.entries_left == 0) return;
        if (self.doc.getArray(node, "Names")) |pairs| {
            var i: usize = 0;
            while (i + 1 < pairs.len and self.entries_left > 0) : (i += 2) {
                self.entries_left -= 1;
                const key = self.doc.resolve(pairs[i]);
                if (key != .string) continue;
                const d = self.doc.resolve(pairs[i + 1]).asDict() orelse continue;
                if (!std.mem.eql(u8, self.doc.getName(d, "S") orelse continue, "JavaScript")) continue;
                try out.append(self.a, .{
                    .name = try write.listedText(self.a, key.string, &self.text_left),
                    .source = try self.script(d.get("JS")),
                });
            }
        }
        if (self.doc.getArray(node, "Kids")) |kids| for (kids) |kid| {
            if (self.entries_left == 0) break;
            self.entries_left -= 1;
            if (kid == .ref and (try seen.getOrPut(self.a, kid.ref.num)).found_existing) continue;
            const d = self.doc.resolve(kid).asDict() orelse continue;
            try self.scriptNode(out, seen, d, depth + 1);
        };
    }

    pub fn pageActions(self: *Reader, page: pages.Page) Allocator.Error![]const Triggered {
        const before = self.doc.oom_events;
        var out: std.ArrayList(Triggered) = .empty;
        if (self.doc.getDict(page.dict, "AA")) |aa| try self.addKeys(&out, aa, &page_keys);
        try self.doc.checkMemory(before);
        return out.items;
    }

    /// What an annotation, form field or outline item does: its `/A`, and the
    /// `/AA` of it and of the fields above it, the nearest giving each trigger.
    pub fn actionsOf(self: *Reader, d: Dict) Allocator.Error![]const Triggered {
        const before = self.doc.oom_events;
        var out: std.ArrayList(Triggered) = .empty;
        if (d.get("A")) |o| try self.add(&out, .activate, o);
        var given: std.EnumSet(Trigger) = .empty;
        var node = d;
        var depth: usize = 0;
        while (depth < max_parents) : (depth += 1) {
            if (self.doc.getDict(node, "AA")) |aa| {
                for (annotation_keys ++ field_keys) |key| {
                    const o = aa.get(key[0]) orelse continue;
                    if (given.contains(key[1])) continue;
                    given.insert(key[1]);
                    try self.add(&out, key[1], o);
                }
            }
            node = self.doc.getDict(node, "Parent") orelse break;
        }
        try self.doc.checkMemory(before);
        return out.items;
    }

    /// `actionsOf` the dictionary that is object `num`; empty if there is none.
    pub fn actionsOfObject(self: *Reader, num: u32) Allocator.Error![]const Triggered {
        const before = self.doc.oom_events;
        const d = self.doc.resolve(.{ .ref = .{ .num = num, .gen = 0 } }).asDict();
        try self.doc.checkMemory(before);
        return self.actionsOf(d orelse return &.{});
    }

    fn addKeys(self: *Reader, out: *std.ArrayList(Triggered), aa: Dict, keys: []const Key) Allocator.Error!void {
        for (keys) |key| if (aa.get(key[0])) |o| try self.add(out, key[1], o);
    }

    fn add(self: *Reader, out: *std.ArrayList(Triggered), trigger: Trigger, o: Object) Allocator.Error!void {
        const actions = try self.chainOf(o);
        if (actions.len > 0) try out.append(self.a, .{ .trigger = trigger, .actions = actions });
    }

    /// The action `o` and those its `/Next` leads to, each before what follows
    /// it. A destination in place of an action (as `/OpenAction` may be) is a
    /// `goto`.
    pub fn chain(self: *Reader, o: Object) Allocator.Error![]const Action {
        const before = self.doc.oom_events;
        const actions = try self.chainOf(o);
        try self.doc.checkMemory(before);
        return actions;
    }

    fn chainOf(self: *Reader, o: Object) Allocator.Error![]const Action {
        var out: std.ArrayList(Action) = .empty;
        var above: [max_parents]u32 = undefined;
        var left: usize = max_chain;
        try self.follow(&out, o, &above, 0, &left);
        return out.items;
    }

    fn follow(self: *Reader, out: *std.ArrayList(Action), o: Object, above: *[max_parents]u32, depth: usize, left: *usize) Allocator.Error!void {
        if (depth >= max_parents or left.* == 0 or self.actions_left == 0) return;
        left.* -= 1;
        self.actions_left -= 1;
        const num: u32 = if (o == .ref) o.ref.num else 0;
        // An action that leads back to one above it ends there.
        if (num != 0) for (above[0..depth]) |n| if (n == num) return;
        above[depth] = num;
        const v = self.doc.resolve(o);
        switch (v) {
            .array, .name, .string => if (depth == 0) try out.append(self.a, .{ .goto = try self.place(v) }),
            .dict => |d| {
                const kind = self.doc.getName(d, "S") orelse {
                    // A destination dictionary.
                    if (depth == 0 and d.get("D") != null) try out.append(self.a, .{ .goto = try self.place(v) });
                    return;
                };
                try out.append(self.a, try self.one(kind, d));
                const next = d.get("Next") orelse return;
                const n = self.doc.resolve(next);
                if (n == .array) {
                    for (n.array) |item| try self.follow(out, item, above, depth + 1, left);
                } else if (n == .dict) try self.follow(out, next, above, depth + 1, left);
            },
            else => {},
        }
    }

    fn one(self: *Reader, kind: []const u8, d: Dict) Allocator.Error!Action {
        const doc = self.doc;
        const eql = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (eql(kind, "GoTo")) return .{ .goto = try self.place(d.get("D") orelse .null) };
        if (eql(kind, "GoToR")) return .{ .goto_remote = try self.remote(d) };
        if (eql(kind, "GoToE")) return .{ .goto_embedded = try self.remote(d) };
        if (eql(kind, "Launch")) return .{ .launch = .{ .file = try self.file(d.get("F")), .new_window = self.boolean(d, "NewWindow") } };
        if (eql(kind, "Thread")) return .{ .thread = .{ .file = try self.file(d.get("F")) } };
        if (eql(kind, "URI")) {
            const v = doc.get(d, "URI") orelse return self.unread(kind);
            if (v != .string or !link.printable(v.string)) return self.unread(kind);
            return .{ .uri = .{ .uri = try self.bytes(v.string) orelse return self.unread(kind), .is_map = self.boolean(d, "IsMap") orelse false } };
        }
        if (eql(kind, "Sound")) {
            const volume = if (doc.get(d, "Volume")) |v| v.asNum() orelse 1 else 1;
            return .{ .sound = .{
                .sound = numberOf(d.get("Sound")),
                .volume = volume,
                .synchronous = self.boolean(d, "Synchronous") orelse false,
                .repeat = self.boolean(d, "Repeat") orelse false,
                .mix = self.boolean(d, "Mix") orelse false,
            } };
        }
        if (eql(kind, "Movie")) return .{ .movie = .{
            .annotation = numberOf(d.get("Annotation")),
            .title = try self.text(doc.get(d, "T")),
            .operation = try self.name(doc.getName(d, "Operation") orelse "Play"),
        } };
        if (eql(kind, "Hide")) return .{ .hide = .{
            .targets = try self.subjects(d.get("T")),
            .hide = self.boolean(d, "H") orelse true,
        } };
        if (eql(kind, "Named")) return .{ .named = try self.name(doc.getName(d, "N") orelse return self.unread(kind)) };
        if (eql(kind, "SubmitForm")) return .{ .submit_form = .{
            .url = try self.file(d.get("F")),
            .fields = try self.subjects(d.get("Fields")),
            .flags = self.flags(d),
        } };
        if (eql(kind, "ResetForm")) return .{ .reset_form = .{ .fields = try self.subjects(d.get("Fields")), .flags = self.flags(d) } };
        if (eql(kind, "ImportData")) return .{ .import_data = .{ .file = try self.file(d.get("F")) } };
        if (eql(kind, "JavaScript")) return .{ .javascript = try self.script(d.get("JS")) };
        if (eql(kind, "SetOCGState")) return self.setLayers(d);
        if (eql(kind, "Rendition")) return .{ .rendition = .{
            .operation = doc.getInt(d, "OP"),
            .annotation = numberOf(d.get("AN")),
            .script = try self.script(d.get("JS")),
        } };
        if (eql(kind, "Trans")) {
            const trans = doc.getDict(d, "Trans");
            const style = if (trans) |t| doc.getName(t, "S") else null;
            return .{ .transition = try self.name(style orelse "R") };
        }
        if (eql(kind, "GoTo3DView")) return .{ .goto_3d_view = .{ .annotation = numberOf(d.get("TA")) } };
        return self.unread(kind);
    }

    fn unread(self: *Reader, kind: []const u8) Allocator.Error!Action {
        return .{ .other = try self.name(kind) };
    }

    fn place(self: *Reader, o: Object) Allocator.Error!Place {
        if (!self.indexed) {
            for (self.page_list.entries, 0..) |e, i| {
                const gop = try self.page_of.getOrPut(self.a, e.num);
                if (!gop.found_existing) gop.value_ptr.* = i;
            }
            self.work.page_of = &self.page_of;
            self.work.index_allocator = self.doc.arena.child_allocator;
            self.indexed = true;
        }
        var v = self.doc.resolve(o);
        if (v == .dict) v = self.doc.resolve(v.dict.get("D") orelse .null);
        return .{
            .dest = outline.resolveDest(self.doc, self.page_list, v, 0, &self.work),
            .name = switch (v) {
                .name => |n| try self.name(n),
                .string => |s| try self.text(.{ .string = s }),
                else => null,
            },
        };
    }

    fn remote(self: *Reader, d: Dict) Allocator.Error!Remote {
        var out: Remote = .{ .file = try self.file(d.get("F")), .new_window = self.boolean(d, "NewWindow") };
        const v = self.doc.get(d, "D") orelse return out;
        switch (v) {
            .name => |n| out.name = try self.name(n),
            .string => out.name = try self.text(v),
            // `[page /Kind ...]`, the page by its index.
            .array => |arr| if (arr.len > 0) {
                out.page = std.math.cast(usize, self.doc.resolve(arr[0]).asInt() orelse -1);
            },
            else => {},
        }
        return out;
    }

    /// The name of a file specification (7.11), or a string used as one.
    fn file(self: *Reader, o: ?Object) Allocator.Error![]const u8 {
        const v = self.doc.resolve(o orelse return "");
        if (v == .dict) {
            for ([_][]const u8{ "UF", "F", "Unix", "Mac", "DOS" }) |key| {
                const s = self.doc.get(v.dict, key) orelse continue;
                if (s == .string) return self.text(s);
            }
            return "";
        }
        return self.text(v);
    }

    /// A text string as UTF-8; empty for anything else, or past the budget.
    fn text(self: *Reader, o: ?Object) Allocator.Error![]const u8 {
        const v = o orelse return "";
        if (v != .string) return "";
        return write.listedText(self.a, v.string, &self.text_left);
    }

    /// A copy of `s`, or null past the budget.
    fn bytes(self: *Reader, s: []const u8) Allocator.Error!?[]const u8 {
        if (s.len > self.text_left) return null;
        self.text_left -= s.len;
        return try self.a.dupe(u8, s);
    }

    fn name(self: *Reader, s: []const u8) Allocator.Error![]const u8 {
        return try self.bytes(s) orelse "";
    }

    /// `/JS`: a text string, or a stream holding one (12.6.4.16). Empty when
    /// there is none, when it cannot be decoded, or past the budget.
    fn script(self: *Reader, o: ?Object) Allocator.Error![]const u8 {
        const given = o orelse return "";
        const num = numberOf(given);
        if (num != 0) if (self.scripts.get(num)) |s| return s;
        var out: []const u8 = "";
        switch (self.doc.resolve(given)) {
            .string => |s| out = try self.source(s),
            .stream => |st| {
                const data = self.doc.decodeStreamIn(self.a, st) catch |err| failed: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    break :failed null;
                };
                if (data) |result| out = try self.source(result.data);
            },
            else => {},
        }
        if (num != 0) try self.scripts.put(self.a, num, out);
        return out;
    }

    fn source(self: *Reader, raw: []const u8) Allocator.Error![]const u8 {
        // UTF-8 can be 3 bytes for 1 of PDFDocEncoding.
        if (raw.len > self.script_left) return "";
        const out = try write.textToUtf8(self.a, raw);
        self.script_left -|= out.len;
        return out;
    }

    fn boolean(self: *Reader, d: Dict, key: []const u8) ?bool {
        const v = self.doc.get(d, key) orelse return null;
        return if (v == .boolean) v.boolean else null;
    }

    fn flags(self: *Reader, d: Dict) u32 {
        const v = self.doc.getInt(d, "Flags") orelse 0;
        return @truncate(@as(u64, @bitCast(v)));
    }

    /// `T` of a Hide action or `Fields` of the form actions: a name, a
    /// reference, or an array of them.
    fn subjects(self: *Reader, o: ?Object) Allocator.Error![]const Subject {
        const given = o orelse return &.{};
        var out: std.ArrayList(Subject) = .empty;
        const v = self.doc.resolve(given);
        if (v == .array) {
            for (v.array) |item| {
                if (self.entries_left == 0) break;
                try self.subject(&out, item);
            }
        } else try self.subject(&out, given);
        return out.items;
    }

    fn subject(self: *Reader, out: *std.ArrayList(Subject), o: Object) Allocator.Error!void {
        if (self.entries_left == 0) return;
        self.entries_left -= 1;
        const v = self.doc.resolve(o);
        if (v == .string) {
            try out.append(self.a, .{ .name = try self.text(v) });
        } else if (v == .dict and o == .ref) try out.append(self.a, .{ .object = o.ref.num });
    }

    fn setLayers(self: *Reader, d: Dict) Allocator.Error!Action {
        var out: std.ArrayList(LayerChange) = .empty;
        const items = self.doc.getArray(d, "State") orelse &.{};
        var op: ?LayerChange.Op = null;
        for (items) |item| {
            if (self.entries_left == 0) break;
            self.entries_left -= 1;
            const v = self.doc.resolve(item);
            if (v == .name) {
                op = if (std.mem.eql(u8, v.name, "ON")) .on else if (std.mem.eql(u8, v.name, "OFF")) .off else if (std.mem.eql(u8, v.name, "Toggle")) .toggle else null;
            } else if (item == .ref) if (op) |current| try out.append(self.a, .{ .op = current, .layer = item.ref.num });
        }
        return .{ .set_layers = .{ .changes = out.items, .preserve_radio = self.boolean(d, "PreserveRB") orelse true } };
    }

    fn numberOf(o: ?Object) u32 {
        const v = o orelse return 0;
        return if (v == .ref) v.ref.num else 0;
    }
};
