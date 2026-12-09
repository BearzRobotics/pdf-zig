// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Optional content, the layers of a document (ISO 32000-1:2008, 8.11): the
//! groups, their usage, the order and radio-button groups a viewer shows, and
//! the rules that decide what is visible (`/OCMD` policies, visibility
//! expressions, automatic usage states). Decision 0024, step C.
//!
//! Reading changes nothing. A viewer's own choices are kept by the renderer
//! for the session (`Renderer.setLayer`); the file is never written.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const write = @import("write.zig");

const Dict = object.Dict;
const Object = object.Object;
const Document = document.Document;

/// Most groups, order entries and radio-button members read, most
/// visibility-expression nodes evaluated for one test, and deepest nesting.
pub const max_layers = 4096;
pub const max_order = 4096;
pub const max_groups = 256;
pub const max_expression = 1024;
pub const max_depth = 16;

/// What applies when a group's usage is used to decide its state (8.11.4.4).
pub const Event = enum { view, print, export_ };

/// Object numbers of the groups that are off.
pub const Off = std.AutoHashMapUnmanaged(u32, void);

pub const Intent = enum { view, design, all };

/// A group's usage: what its `/Usage` dictionary says for each purpose, when it says.
pub const Usage = struct {
    view: ?bool = null,
    print: ?bool = null,
    export_: ?bool = null,
};

pub const Layer = struct {
    /// Object number of the group (what `setLayer` takes).
    num: u32,
    /// UTF-8.
    name: []const u8,
    intent: Intent,
    /// On in the default configuration (before any automatic rule).
    on: bool,
    /// The default configuration lists it as locked: a viewer should not let it be toggled.
    locked: bool,
    usage: Usage,
};

/// An entry of the order (`/Order`): a group, a label, or both with what is nested below.
pub const Node = struct {
    layer: ?u32 = null,
    label: ?[]const u8 = null,
    children: []const Node = &.{},
};

pub const Layers = struct {
    layers: []const Layer = &.{},
    /// The order the file gives for showing them; empty when it gives none.
    order: []const Node = &.{},
    /// Sets of groups of which at most one is on (`/RBGroups`), by object number.
    radio_groups: []const []const u32 = &.{},
};

/// The groups of `doc` and how the file arranges them. Allocated from `a` (use an arena).
pub fn list(a: Allocator, doc: *Document) Allocator.Error!Layers {
    const oom_before = doc.oom_events;
    const props = properties(doc) orelse return .{};
    const config = doc.getDict(props, "D");
    var off: Off = .empty;
    defer off.deinit(a);
    try offGroups(a, doc, null, &off);
    var locked: Off = .empty;
    defer locked.deinit(a);
    if (config) |d| if (doc.getArray(d, "Locked")) |arr| for (arr[0..@min(arr.len, max_layers)]) |g| {
        if (g == .ref) try locked.put(a, g.ref.num, {});
    };
    var text_left: usize = write.max_listed_bytes;
    var out: std.ArrayList(Layer) = .empty;
    errdefer out.deinit(a);
    if (doc.getArray(props, "OCGs")) |all| for (all[0..@min(all.len, max_layers)]) |g| {
        if (g != .ref) continue;
        const d = doc.resolve(g).asDict() orelse continue;
        const name_raw = if (doc.get(d, "Name")) |n| (if (n == .string) n.string else "") else "";
        try out.append(a, .{
            .num = g.ref.num,
            .name = try write.listedText(a, name_raw, &text_left),
            .intent = intentOf(doc, d),
            .on = !off.contains(g.ref.num),
            .locked = locked.contains(g.ref.num),
            .usage = usageOf(doc, d),
        });
    };
    var budget: usize = max_order;
    const order = if (config) |d| (if (doc.getArray(d, "Order")) |arr| try orderOf(a, doc, arr, 0, &budget, &text_left) else &.{}) else &.{};
    var groups: std.ArrayList([]const u32) = .empty;
    errdefer groups.deinit(a);
    if (config) |d| if (doc.getArray(d, "RBGroups")) |arr| for (arr[0..@min(arr.len, max_groups)]) |one| {
        const members = doc.resolve(one).asArray() orelse continue;
        var nums: std.ArrayList(u32) = .empty;
        errdefer nums.deinit(a);
        for (members[0..@min(members.len, max_layers)]) |m| if (m == .ref) try nums.append(a, m.ref.num);
        try groups.append(a, try nums.toOwnedSlice(a));
    };
    try doc.checkMemory(oom_before);
    return .{ .layers = try out.toOwnedSlice(a), .order = order, .radio_groups = try groups.toOwnedSlice(a) };
}

fn properties(doc: *Document) ?Dict {
    const cat = doc.catalog() orelse return null;
    return doc.getDict(cat, "OCProperties");
}

fn intentOf(doc: *Document, d: Dict) Intent {
    const v = if (doc.get(d, "Intent")) |i| i else return .view;
    var design = false;
    var view = false;
    switch (v) {
        .name => |n| {
            if (std.mem.eql(u8, n, "All")) return .all;
            design = std.mem.eql(u8, n, "Design");
            view = !design;
        },
        .array => |arr| for (arr[0..@min(arr.len, 8)]) |e| {
            const r = doc.resolve(e);
            if (r != .name) continue;
            if (std.mem.eql(u8, r.name, "All")) return .all;
            if (std.mem.eql(u8, r.name, "Design")) design = true;
            if (std.mem.eql(u8, r.name, "View")) view = true;
        },
        else => return .view,
    }
    if (design and view) return .all;
    return if (design) .design else .view;
}

fn stateOf(doc: *Document, usage: Dict, category: []const u8, key: []const u8) ?bool {
    const sub = doc.getDict(usage, category) orelse return null;
    const s = doc.getName(sub, key) orelse return null;
    if (std.mem.eql(u8, s, "ON")) return true;
    if (std.mem.eql(u8, s, "OFF")) return false;
    return null;
}

fn usageOf(doc: *Document, group: Dict) Usage {
    const u = doc.getDict(group, "Usage") orelse return .{};
    return .{
        .view = stateOf(doc, u, "View", "ViewState"),
        .print = stateOf(doc, u, "Print", "PrintState"),
        .export_ = stateOf(doc, u, "Export", "ExportState"),
    };
}

fn orderOf(a: Allocator, doc: *Document, arr: []const Object, depth: usize, budget: *usize, text_left: *usize) Allocator.Error![]const Node {
    if (depth >= max_depth) return &.{};
    var out: std.ArrayList(Node) = .empty;
    errdefer out.deinit(a);
    for (arr) |item| {
        if (budget.* == 0) break;
        budget.* -= 1;
        const o = doc.resolve(item);
        switch (o) {
            .string => |s| try out.append(a, .{ .label = try write.listedText(a, s, text_left) }),
            .array => |inner| {
                // `[(label) a b]` is a labelled set; `[a b]` after a group is what is below it.
                if (inner.len > 0 and doc.resolve(inner[0]) == .string) {
                    try out.append(a, .{
                        .label = try write.listedText(a, doc.resolve(inner[0]).string, text_left),
                        .children = try orderOf(a, doc, inner[1..], depth + 1, budget, text_left),
                    });
                } else if (out.items.len > 0 and out.items[out.items.len - 1].children.len == 0 and out.items[out.items.len - 1].layer != null) {
                    out.items[out.items.len - 1].children = try orderOf(a, doc, inner, depth + 1, budget, text_left);
                } else {
                    try out.append(a, .{ .children = try orderOf(a, doc, inner, depth + 1, budget, text_left) });
                }
            },
            else => if (item == .ref and o == .dict) try out.append(a, .{ .layer = item.ref.num }),
        }
    }
    return out.toOwnedSlice(a);
}

/// Puts into `out` the groups that are off in the default configuration (8.11.4.3):
/// its `/BaseState`, `/ON` and `/OFF`, then, for `event`, the usage rules of
/// its `/AS` (8.11.4.4). Without an event no automatic rule applies.
pub fn offGroups(a: Allocator, doc: *Document, event: ?Event, out: *Off) Allocator.Error!void {
    const props = properties(doc) orelse return;
    const d = doc.getDict(props, "D") orelse return;
    const base_off = if (doc.getName(d, "BaseState")) |b| std.mem.eql(u8, b, "OFF") else false;
    if (base_off) {
        if (doc.getArray(props, "OCGs")) |all| for (all[0..@min(all.len, max_layers)]) |g| if (g == .ref) {
            try out.put(a, g.ref.num, {});
        };
        if (doc.getArray(d, "ON")) |on| for (on[0..@min(on.len, max_layers)]) |g| if (g == .ref) {
            _ = out.remove(g.ref.num);
        };
    } else if (doc.getArray(d, "OFF")) |off| for (off[0..@min(off.len, max_layers)]) |g| if (g == .ref) {
        try out.put(a, g.ref.num, {});
    };
    const ev = event orelse return;
    const rules = doc.getArray(d, "AS") orelse return;
    const wanted = switch (ev) {
        .view => "View",
        .print => "Print",
        .export_ => "Export",
    };
    for (rules[0..@min(rules.len, max_groups)]) |rule| {
        const r = doc.resolve(rule).asDict() orelse continue;
        const name = doc.getName(r, "Event") orelse continue;
        if (!std.mem.eql(u8, name, wanted)) continue;
        const groups = doc.getArray(r, "OCGs") orelse continue;
        const categories = doc.getArray(r, "Category") orelse continue;
        for (groups[0..@min(groups.len, max_layers)]) |g| {
            if (g != .ref) continue;
            const gd = doc.resolve(g).asDict() orelse continue;
            const usage = doc.getDict(gd, "Usage") orelse continue;
            var any_on = false;
            var any_off = false;
            for (categories[0..@min(categories.len, 8)]) |c| {
                const cn = doc.resolve(c);
                if (cn != .name) continue;
                const key = if (std.mem.eql(u8, cn.name, "View")) "ViewState" else if (std.mem.eql(u8, cn.name, "Print")) "PrintState" else if (std.mem.eql(u8, cn.name, "Export")) "ExportState" else continue;
                if (stateOf(doc, usage, cn.name, key)) |on| {
                    if (on) any_on = true else any_off = true;
                }
            }
            // One purpose saying off is enough.
            if (any_off) {
                try out.put(a, g.ref.num, {});
            } else if (any_on) _ = out.remove(g.ref.num);
        }
    }
}

/// True if the optional-content entry `oc` (a group or a membership dictionary)
/// hides content, given the groups that are `off`.
pub fn hides(doc: *Document, oc: Object, off: *const Off) bool {
    if (oc == .ref) if (off.contains(oc.ref.num)) return true;
    const d = doc.resolve(oc).asDict() orelse return false;
    const ty = doc.getName(d, "Type") orelse return false;
    if (!std.mem.eql(u8, ty, "OCMD")) return false;
    // A visibility expression takes the place of `/OCGs` and `/P` (8.11.2.2).
    if (d.get("VE")) |ve| if (doc.resolve(ve) == .array) {
        var budget: usize = max_expression;
        return !evaluate(doc, ve, off, 0, &budget);
    };
    var groups = d.get("OCGs") orelse return false;
    // `/OCGs` is one group or an array of them, either of which may be given by reference.
    if (doc.resolve(groups) == .array) groups = doc.resolve(groups);
    var any_on = false;
    var any_off = false;
    var count: usize = 0;
    switch (groups) {
        .ref => {
            count = 1;
            if (off.contains(groups.ref.num)) any_off = true else any_on = true;
        },
        .array => |arr| for (arr) |g| {
            count += 1;
            if (g == .ref and off.contains(g.ref.num)) any_off = true else any_on = true;
        },
        else => {},
    }
    if (count == 0) return false;
    const policy = doc.getName(d, "P") orelse "AnyOn";
    const visible = if (std.mem.eql(u8, policy, "AllOn")) !any_off else if (std.mem.eql(u8, policy, "AnyOff")) any_off else if (std.mem.eql(u8, policy, "AllOff")) !any_on else any_on;
    return !visible;
}

/// A visibility expression: `[/And a b ...]`, `[/Or ...]` or `[/Not a]`, whose
/// operands are groups or expressions. Anything that cannot be read, or that
/// is too deep or too large, counts as visible.
fn evaluate(doc: *Document, o: Object, off: *const Off, depth: usize, budget: *usize) bool {
    if (budget.* == 0 or depth >= max_depth) return true;
    budget.* -= 1;
    const r = doc.resolve(o);
    if (r != .array) {
        if (o == .ref and r == .dict) return !off.contains(o.ref.num);
        return true;
    }
    const arr = r.array;
    if (arr.len == 0) return true;
    const op = doc.resolve(arr[0]);
    if (op != .name) return true;
    const rest = arr[1..];
    if (std.mem.eql(u8, op.name, "Not")) {
        if (rest.len == 0) return true;
        return !evaluate(doc, rest[0], off, depth + 1, budget);
    }
    if (std.mem.eql(u8, op.name, "And")) {
        for (rest) |x| if (!evaluate(doc, x, off, depth + 1, budget)) return false;
        return true;
    }
    if (std.mem.eql(u8, op.name, "Or")) {
        if (rest.len == 0) return true;
        for (rest) |x| if (evaluate(doc, x, off, depth + 1, budget)) return true;
        return false;
    }
    return true;
}
