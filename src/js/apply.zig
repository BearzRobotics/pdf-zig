// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Writes what scripts changed into an update of the file (decision 0026,
//! step E).

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const session = @import("session.zig");

const Change = session.Change;

/// What the changes to one field add up to.
const State = struct {
    value: ?session.Value = null,
    formatted: ?[]const u8 = null,
    display: ?session.Display = null,
    hidden: ?bool = null,
    read_only: ?bool = null,
    required: ?bool = null,
};

/// Puts `changes`, in the order the session gave them, into `upd`. `fields` is
/// `pdf.form.fields` of the same document. A field marked read only is written
/// too, as a calculated total usually is. Written are the value (with its
/// formatted text only in the appearance), `display` and `hidden`, read only
/// and required; colours and list items are not. Gives the number of fields
/// whose value could not be written (too long for the field, no such choice or
/// state, no glyph for it).
///
/// The changes of one call to the session are only valid until the next: apply
/// each result, or copy what you keep.
pub fn apply(upd: *pdf.write.Update, fields: []const pdf.form.Field, changes: []const Change) (Allocator.Error || pdf.write.Error)!usize {
    const a = upd.allocator();
    var by_widget: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (fields, 0..) |f, i| for (f.widgets) |w| if (w.num != 0) try by_widget.put(a, w.num, i);

    var states: std.array_hash_map.Auto(usize, State) = .empty;
    for (changes) |c| {
        const at = by_widget.get(c.widget) orelse continue;
        const gop = try states.getOrPut(a, at);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const s = gop.value_ptr;
        if (c.value) |v| {
            s.value = v;
            // A later value without a format replaces an earlier formatted text.
            s.formatted = c.formatted;
        } else if (c.formatted) |text| s.formatted = text;
        if (c.display) |d| s.display = d;
        if (c.hidden) |h| s.hidden = h;
        if (c.read_only) |r| s.read_only = r;
        if (c.required) |r| s.required = r;
    }

    var unwritten: usize = 0;
    for (states.keys(), states.values()) |at, s| {
        var f = fields[at];
        // The script's word, not the user's.
        f.read_only = false;
        if (s.value) |value| {
            setValue(upd, f, value, s.formatted) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ReadOnly, error.WrongKind, error.NotAnOption, error.NotMultiSelect, error.MissingGlyph, error.FontNotForForms, error.BadFont, error.TooLong, error.NoSuchWidget, error.NoAppearanceState, error.DirectObject => unwritten += 1,
                else => |e| return e,
            };
        }
        if (s.read_only != null or s.required != null) try setFlags(upd, f, s);
        if (s.display != null or s.hidden != null) try setShown(upd, f, s);
    }
    return unwritten;
}

fn setValue(upd: *pdf.write.Update, f: pdf.form.Field, value: session.Value, formatted: ?[]const u8) pdf.form.Error!void {
    switch (f.kind) {
        .text, .combo => {
            const text = switch (value) {
                .text => |t| t,
                .many => return error.WrongKind,
            };
            if (formatted) |shown| try pdf.form.setTextShown(upd, f, text, shown, null) else try pdf.form.setText(upd, f, text);
        },
        .list => switch (value) {
            .text => |t| try pdf.form.setChoices(upd, f, if (t.len == 0) &.{} else &.{t}),
            .many => |m| try pdf.form.setChoices(upd, f, m),
        },
        .checkbox, .radio => {
            const state = switch (value) {
                .text => |t| t,
                .many => return error.WrongKind,
            };
            if (std.mem.eql(u8, state, "Off")) {
                // A radio group cannot be turned off.
                if (f.kind == .radio) return error.NoAppearanceState;
                return pdf.form.setChecked(upd, f, 0, false);
            }
            for (f.widgets, 0..) |w, i| if (std.mem.eql(u8, w.on_state, state)) return pdf.form.setChecked(upd, f, i, true);
            return error.NoAppearanceState;
        },
        .push_button, .signature, .unknown => return error.WrongKind,
    }
}

fn with(a: Allocator, d: pdf.Dict, key: []const u8, bits: i64, set: u32, clear: u32) Allocator.Error!pdf.Dict {
    const now: u32 = @truncate(@as(u64, @bitCast(bits)));
    return pdf.write.dictWith(a, d, key, .{ .integer = (now & ~clear) | set });
}

/// The read-only and required bits of `/Ff` (table 221).
fn setFlags(upd: *pdf.write.Update, f: pdf.form.Field, s: State) (Allocator.Error || pdf.write.Error)!void {
    if (f.num == 0) return;
    const d = upd.get(f.num).asDict() orelse return;
    var set: u32 = 0;
    var clear: u32 = 0;
    for ([_]struct { ?bool, u32 }{ .{ s.read_only, 1 }, .{ s.required, 2 } }) |flag| {
        const on = flag[0] orelse continue;
        if (on) set |= flag[1] else clear |= flag[1];
    }
    const held = pdf.form.inheritedIn(upd, d, "Ff");
    const bits = if (held) |v| v.asInt() orelse 0 else 0;
    try upd.set(f.num, .{ .dict = try with(upd.allocator(), d, "Ff", bits, set, clear) });
}

/// The widgets' annotation flags (table 165): Hidden 2, Print 4, NoView 32.
fn setShown(upd: *pdf.write.Update, f: pdf.form.Field, s: State) (Allocator.Error || pdf.write.Error)!void {
    var set: u32 = 0;
    var clear: u32 = 0;
    if (s.hidden) |h| {
        if (h) set |= 2 else clear |= 2;
    }
    if (s.display) |d| {
        const flags: struct { u32, u32 } = switch (d) {
            .visible => .{ 4, 2 | 32 },
            .hidden => .{ 2, 32 },
            .no_print => .{ 0, 2 | 4 | 32 },
            .no_view => .{ 4 | 32, 2 },
        };
        set |= flags[0];
        clear |= flags[1];
    }
    for (f.widgets) |w| {
        if (w.num == 0) continue;
        const d = upd.get(w.num).asDict() orelse continue;
        const bits = if (d.get("F")) |v| v.asInt() orelse 0 else 0;
        try upd.set(w.num, .{ .dict = try with(upd.allocator(), d, "F", bits, set, clear) });
    }
}
