// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Interactive forms (ISO 32000-1:2008, 12.7, "AcroForm"): finding the fields of
//! a document and filling them in.
//!
//! Filling goes through `write.Update`, so the original bytes stay and a filled
//! form is the same file with one more revision. A filled text field gets a
//! new appearance stream, so every viewer shows the value; the field's `/V` is
//! set for programs that read the data.
//!
//! Limits, stated so they are not a surprise:
//! - A generated appearance encodes the text in WinAnsi with Helvetica metrics
//!   (or the font the field's default appearance names, if it is a standard
//!   font): characters outside WinAnsi become `?` in the drawn text. `/V`
//!   keeps the full text.
//! - Text is wrapped at spaces for multi-line fields, never shrunk to fit.
//! - Signature fields are listed, not filled. XFA forms are not read.
//! - Calculation, validation and format scripts are not run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const encoding = @import("encoding.zig");
const font_mod = @import("font.zig");
const content_mod = @import("content.zig");
const std14 = @import("std14.zig");
const write = @import("write.zig");
const draw = @import("draw.zig");
const truetype = @import("truetype.zig");
const font_embed = @import("font_embed.zig");
const appearance = @import("appearance.zig");

const Object = object.Object;
const Dict = object.Dict;
const Ref = object.Ref;
const Document = document.Document;
const Update = write.Update;

pub const max_depth = 16;
pub const max_fields = 50_000;

pub const Kind = enum { text, checkbox, radio, push_button, combo, list, signature, unknown };

/// Field flags `/Ff` (table 221, 226, 228, 230).
const ff_read_only: u32 = 1 << 0;
const ff_required: u32 = 1 << 1;
const ff_multiline: u32 = 1 << 12;
const ff_password: u32 = 1 << 13;
const ff_radio: u32 = 1 << 15;
const ff_push_button: u32 = 1 << 16;
const ff_combo: u32 = 1 << 17;
const ff_edit: u32 = 1 << 18;
const ff_multi_select: u32 = 1 << 21;
const ff_file_select: u32 = 1 << 20;
const ff_comb: u32 = 1 << 24;

/// One place a field is drawn.
pub const Widget = struct {
    /// Object number of the widget annotation (the field itself when merged).
    num: u32,
    /// Page index, when known.
    page: ?usize,
    /// In user space.
    rect: pages.Rect,
    /// Name of the "on" appearance state of a check box or radio button; empty otherwise.
    on_state: []const u8,
    /// A check box or radio button is on in this widget.
    on: bool,
};

pub const Field = struct {
    /// Object number of the field dictionary.
    num: u32,
    /// The fully qualified name, parts joined with `.`.
    name: []const u8,
    kind: Kind,
    /// The value as text (UTF-8): the string of a text or choice field, the
    /// selected export name of a radio group, "Off" or the on state of a check box.
    value: []const u8,
    read_only: bool,
    required: bool,
    multiline: bool,
    password: bool,
    max_len: ?u32,
    /// The text is laid out in `max_len` equal cells.
    comb: bool,
    /// Choices of a combo or list box (display text).
    options: []const []const u8,
    /// The export value of each choice, which is what `value` and `/V` hold. It
    /// is the display text unless the file gives them apart.
    exports: []const []const u8,
    /// A combo box that also takes text that is not one of its choices.
    editable: bool,
    /// A list box in which more than one choice can be selected.
    multi_select: bool,
    /// The export values selected in a choice field. `value` is the first.
    selected: []const []const u8,
    widgets: []const Widget,
};

const Inherited = struct {
    ft: ?[]const u8 = null,
    ff: ?u32 = null,
    v: ?Object = null,
    da: ?[]const u8 = null,
    q: ?i64 = null,
    max_len: ?i64 = null,
    opt: ?[]const Object = null,
};

/// The fields of `doc`, in tree order. Strings are allocated from `a` (use an arena).
pub fn fields(a: Allocator, doc: *Document, list: pages.PageList) Allocator.Error![]Field {
    var out: std.ArrayList(Field) = .empty;
    errdefer out.deinit(a);
    const cat = doc.catalog() orelse return out.toOwnedSlice(a);
    const form = doc.getDict(cat, "AcroForm") orelse return out.toOwnedSlice(a);
    const roots = doc.getArray(form, "Fields") orelse return out.toOwnedSlice(a);

    // Which page each widget is on: from the pages' /Annots arrays.
    var where: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer where.deinit(a);
    for (list.entries, 0..) |_, i| {
        const p = pages.page(doc, list, i) orelse continue;
        const annots = doc.getArray(p.dict, "Annots") orelse continue;
        for (annots) |it| if (it == .ref) try where.put(a, it.ref.num, i);
    }

    var ctx: Walk = .{ .a = a, .doc = doc, .list = list, .where = &where, .out = &out };
    defer ctx.seen.deinit(a);
    for (roots) |r| try ctx.visit(r, "", .{}, 0);
    return out.toOwnedSlice(a);
}

const Walk = struct {
    a: Allocator,
    doc: *Document,
    list: pages.PageList,
    where: *std.AutoHashMapUnmanaged(u32, usize),
    out: *std.ArrayList(Field),
    /// Field nodes and `/Kids` arrays already walked, by object number, and the
    /// number of nodes walked. A field has one parent, so nothing is lost by
    /// walking an object once, and a damaged tree cannot grow exponentially.
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    visited: usize = 0,
    /// What the listing may still copy (`write.max_listed_bytes`).
    left: usize = write.max_listed_bytes,

    fn visit(self: *Walk, node: Object, parent_name: []const u8, inh_in: Inherited, depth: usize) Allocator.Error!void {
        if (depth > max_depth or self.out.items.len >= max_fields or self.visited >= 4 * max_fields) return;
        self.visited += 1;
        if (node == .ref) if ((try self.seen.getOrPut(self.a, node.ref.num)).found_existing) return;
        const doc = self.doc;
        const d = doc.resolve(node).asDict() orelse return;
        var inh = inh_in;
        if (doc.getName(d, "FT")) |v| inh.ft = v;
        if (doc.getInt(d, "Ff")) |v| inh.ff = @intCast(@as(u64, @bitCast(v)) & 0xFFFFFFFF);
        if (doc.get(d, "V")) |v| inh.v = v;
        if (doc.get(d, "DA")) |v| if (v == .string) {
            inh.da = v.string;
        };
        if (doc.getInt(d, "Q")) |v| inh.q = v;
        if (doc.getInt(d, "MaxLen")) |v| inh.max_len = v;
        if (doc.getArray(d, "Opt")) |v| inh.opt = v;

        var name = parent_name;
        if (doc.get(d, "T")) |t| if (t == .string) {
            const part = try write.textToUtf8(self.a, t.string);
            name = if (parent_name.len == 0) part else try std.fmt.allocPrint(self.a, "{s}.{s}", .{ parent_name, part });
        };

        const kids = doc.getArray(d, "Kids");
        // A node is a group when any kid is itself a named field; otherwise the kids are its widgets.
        var group = false;
        if (kids) |ks| for (ks) |k| {
            const kd = doc.resolve(k).asDict() orelse continue;
            if (kd.get("T") != null) group = true;
        };
        if (group) {
            if (d.get("Kids").? == .ref) if ((try self.seen.getOrPut(self.a, d.get("Kids").?.ref.num)).found_existing) return;
            for (kids.?) |k| try self.visit(k, name, inh, depth + 1);
            return;
        }
        try self.terminal(node, d, name, inh, kids);
    }

    fn terminal(self: *Walk, node: Object, d: Dict, name: []const u8, inh: Inherited, kids: ?[]const Object) Allocator.Error!void {
        const doc = self.doc;
        const a = self.a;
        const ff: u32 = inh.ff orelse 0;
        const kind: Kind = if (inh.ft) |ft| blk: {
            if (std.mem.eql(u8, ft, "Tx")) break :blk .text;
            if (std.mem.eql(u8, ft, "Sig")) break :blk .signature;
            if (std.mem.eql(u8, ft, "Ch")) break :blk if (ff & ff_combo != 0) Kind.combo else Kind.list;
            if (std.mem.eql(u8, ft, "Btn")) break :blk if (ff & ff_push_button != 0) Kind.push_button else if (ff & ff_radio != 0) Kind.radio else Kind.checkbox;
            break :blk .unknown;
        } else .unknown;

        var widgets: std.ArrayList(Widget) = .empty;
        if (kids) |ks| {
            for (ks) |k| try self.addWidget(&widgets, k);
        } else try self.addWidget(&widgets, node);

        var value: []const u8 = "";
        var selected: std.ArrayList([]const u8) = .empty;
        if (inh.v) |v| switch (doc.resolve(v)) {
            .string => |s| {
                value = try write.listedText(a, s, &self.left);
                if (kind == .combo or kind == .list) try selected.append(a, value);
            },
            .name => |n| value = try a.dupe(u8, n),
            // Several selected entries of a list box.
            .array => |items| if (kind == .combo or kind == .list) {
                for (items) |item| {
                    if (self.left < 64) break;
                    self.left -= 64;
                    const s = doc.resolve(item);
                    if (s == .string) try selected.append(a, try write.listedText(a, s.string, &self.left));
                }
                if (selected.items.len > 0) value = selected.items[0];
            },
            else => {},
        };

        // One entry per element of /Opt, so that indices stay those of the file.
        var options: std.ArrayList([]const u8) = .empty;
        var exports: std.ArrayList([]const u8) = .empty;
        if (inh.opt) |opt| for (opt) |o| {
            // Each entry costs something, however short its text.
            if (self.left < 64) break;
            self.left -= 64;
            var shown: []const u8 = "";
            var exported: []const u8 = "";
            switch (doc.resolve(o)) {
                .string => |s| {
                    shown = try write.listedText(a, s, &self.left);
                    exported = shown;
                },
                // [export display]
                .array => |pair| if (pair.len == 2) {
                    const first = doc.resolve(pair[0]);
                    const second = doc.resolve(pair[1]);
                    if (first == .string) exported = try write.listedText(a, first.string, &self.left);
                    if (second == .string) shown = try write.listedText(a, second.string, &self.left);
                },
                else => {},
            }
            try options.append(a, shown);
            try exports.append(a, exported);
        };

        const max_len: ?u32 = if (inh.max_len) |m| (if (m > 0 and m < 1 << 24) @as(?u32, @intCast(m)) else null) else null;
        try self.out.append(a, .{
            .num = if (node == .ref) node.ref.num else 0,
            .name = name,
            .kind = kind,
            .value = value,
            .read_only = ff & ff_read_only != 0,
            .required = ff & ff_required != 0,
            .multiline = ff & ff_multiline != 0,
            .password = ff & ff_password != 0,
            .max_len = max_len,
            // Comb counts only with /MaxLen and none of these flags (table 228).
            .comb = kind == .text and max_len != null and ff & ff_comb != 0 and ff & (ff_multiline | ff_password | ff_file_select) == 0,
            .options = try options.toOwnedSlice(a),
            .exports = try exports.toOwnedSlice(a),
            .editable = ff & ff_edit != 0,
            .multi_select = kind == .list and ff & ff_multi_select != 0,
            .selected = try selected.toOwnedSlice(a),
            .widgets = try widgets.toOwnedSlice(a),
        });
        _ = d;
    }

    fn addWidget(self: *Walk, widgets: *std.ArrayList(Widget), node: Object) Allocator.Error!void {
        const doc = self.doc;
        const wd = doc.resolve(node).asDict() orelse return;
        // A widget without a usable rectangle stays in the list, with an empty
        // one, so that button numbers and states are not shifted.
        var v: [4]f64 = @splat(0);
        if (doc.getArray(wd, "Rect")) |arr| if (arr.len >= 4) for (0..4) |i| {
            v[i] = doc.resolve(arr[i]).asNum() orelse 0;
        };
        const num: u32 = if (node == .ref) node.ref.num else 0;

        // The "on" state is the name in the normal appearance that is not Off.
        var on_state: []const u8 = "";
        // `/N` names states only when it is a dictionary of streams. A single
        // appearance stream has a dictionary too, whose keys are not states.
        if (doc.getDict(wd, "AP")) |ap| if (doc.get(ap, "N")) |normal| if (normal == .dict) {
            for (normal.dict.entries) |e| if (!std.mem.eql(u8, e.key, "Off")) {
                on_state = try self.a.dupe(u8, e.key);
                break;
            };
        };
        const state = doc.getName(wd, "AS") orelse "Off";
        try widgets.append(self.a, .{
            .num = num,
            .page = self.where.get(num),
            .rect = .{ .x0 = @min(v[0], v[2]), .y0 = @min(v[1], v[3]), .x1 = @max(v[0], v[2]), .y1 = @max(v[1], v[3]) },
            .on_state = on_state,
            .on = !std.mem.eql(u8, state, "Off"),
        });
    }
};

// ---- filling ---------------------------------------------------------------------------------------

pub const Error = write.Error || error{ ReadOnly, WrongKind, NotAnOption, NotMultiSelect, MissingGlyph, FontNotForForms, BadFont, TooLong, NoSuchWidget, NoAppearanceState, DirectObject };

/// A widget written directly inside another object cannot be rewritten, and
/// would go on showing the old value.
fn requireIndirectWidgets(field: Field) Error!void {
    for (field.widgets) |w| if (w.num == 0) return error.DirectObject;
}

/// An embedded TrueType font to fill fields and write text boxes with, in place
/// of WinAnsi Helvetica. One `draw.Embedder` serves a whole update (a
/// `draw.Stamp` has one, `stamp.fonts_embedded`); call its `finish` before the
/// update is written.
///
/// The font draws the appearances. The field keeps its own default font, so a
/// program that edits the field later writes with that, and only what that font
/// has. A character the embedded font lacks is `error.MissingGlyph`. A font
/// whose `fsType` allows only preview and print is `error.FontNotForForms`.
pub const Typeface = struct {
    embedder: *draw.Embedder,
    font: *const truetype.Font,

    pub fn check(self: Typeface) error{FontNotForForms}!void {
        if (self.font.permission == .preview_and_print) return error.FontNotForForms;
    }

    /// Every character of `text` has a glyph; line breaks and tabs are not
    /// characters to draw.
    pub fn requireCovers(self: Typeface, a: Allocator, text: []const u8) (Allocator.Error || error{MissingGlyph})!void {
        _ = try paragraphs(a, .{ .embedded = self.font }, text);
    }

    /// The name and reference under which an appearance writes with the font,
    /// after counting the glyphs that `texts` need.
    pub fn prepare(self: Typeface, a: Allocator, texts: []const []const u8) (Allocator.Error || error{ MissingGlyph, TooManyObjects })!Object {
        var use: draw.EmbeddedUse = .{ .font = self.font };
        for (texts) |text| for (try paragraphs(a, .{ .embedded = self.font }, text)) |para| for (para) |unit| {
            const gop = try use.used.getOrPut(a, unit.code);
            var buffer: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(unit.char, &buffer) catch unreachable;
            if (!gop.found_existing or font_embed.preferred(buffer[0..n], gop.value_ptr.*)) gop.value_ptr.* = try a.dupe(u8, buffer[0..n]);
        };
        const ref = try self.embedder.refFor(self.font);
        try self.embedder.note(a, &use);
        return .{ .ref = ref };
    }
};

/// The name an appearance gives an embedded font.
pub const embedded_name = "PzE";

/// Sets the text of a text field or an editable combo box. The value of a
/// password field is not stored: it is only shown, masked, in the appearance.
pub fn setText(upd: *Update, field: Field, value: []const u8) Error!void {
    return fillText(upd, field, value, null, null);
}

/// `setText`, drawn with an embedded font.
pub fn setTextWith(upd: *Update, field: Field, value: []const u8, typeface: Typeface) Error!void {
    return fillText(upd, field, value, null, typeface);
}

/// `setText` for a value shown in another form, as a format script gives it
/// (12.6.3): `/V` gets `value` and the appearance shows `shown`. A password
/// field shows its value, masked.
pub fn setTextShown(upd: *Update, field: Field, value: []const u8, shown: []const u8, typeface: ?Typeface) Error!void {
    return fillText(upd, field, value, shown, typeface);
}

fn fillText(upd: *Update, field: Field, value: []const u8, shown: ?[]const u8, typeface: ?Typeface) Error!void {
    if (field.read_only) return error.ReadOnly;
    if (field.kind != .text and field.kind != .combo) return error.WrongKind;
    if (field.num == 0) return error.DirectObject;
    try requireIndirectWidgets(field);
    const a = upd.allocator();
    if (field.kind == .combo) {
        if (optionIndex(field, value)) |i| return storeText(upd, field, field.exports[i], shown orelse field.options[i], typeface);
        // A combo box without choices cannot restrict anything.
        if (!field.editable and field.options.len > 0) return error.NotAnOption;
    }

    const text = try cleanText(a, value, field.multiline);
    if (field.max_len) |m| {
        const count = std.unicode.utf8CountCodepoints(text) catch text.len;
        if (count > m) return error.TooLong;
    }
    const drawn = if (shown) |s| if (field.password) text else try cleanText(a, s, field.multiline) else text;
    return storeText(upd, field, text, drawn, typeface);
}

/// A single-line field has no line breaks; control characters are dropped.
fn cleanText(a: Allocator, value: []const u8, multiline: bool) Allocator.Error![]const u8 {
    var clean: std.ArrayList(u8) = .empty;
    for (value, 0..) |c, i| {
        // CR LF is one break; the LF stands for both.
        if (c == '\r' and i + 1 < value.len and value[i + 1] == '\n') continue;
        if (c == '\n' or c == '\r') {
            try clean.append(a, if (multiline) '\n' else ' ');
        } else if (c >= 0x20 or c == '\t') try clean.append(a, c);
    }
    return clean.items;
}

/// The choice that `choice` names, by its export value or its display text.
fn optionIndex(field: Field, choice: []const u8) ?usize {
    for (field.exports, 0..) |exported, i| if (std.mem.eql(u8, exported, choice)) return i;
    for (field.options, 0..) |shown, i| if (std.mem.eql(u8, shown, choice)) return i;
    return null;
}

/// Writes `value` to `/V` and gives every widget an appearance showing `shown`.
fn storeText(upd: *Update, field: Field, value: []const u8, shown: []const u8, typeface: ?Typeface) Error!void {
    const a = upd.allocator();
    const drawn = try shownText(a, shown, field.password);
    // Refused before anything changes.
    if (typeface) |t| {
        try t.check();
        try t.requireCovers(a, drawn);
    }
    var fd = upd.get(field.num).asDict() orelse return error.DirectObject;
    // A password is never put in the file, where an incremental update would
    // keep it for good: the note on this flag in table 228 (12.7.4.3) says
    // readers should never store it. Only its masked appearance is written.
    fd = if (field.password) try write.dictWithout(a, fd, "V") else try write.dictWith(a, fd, "V", .{ .string = try write.textString(a, value) });
    // Selected indices would disagree with the new value.
    fd = try write.dictWithout(a, fd, "I");
    // A rich text value would still say what the field said before.
    fd = try write.dictWithout(a, fd, "RV");
    try upd.set(field.num, .{ .dict = fd });

    var da = try defaultAppearance(upd, fd, try toWinAnsi(a, drawn));
    var face: Face = .win_ansi;
    if (typeface) |t| {
        da.font = try t.prepare(a, &.{drawn});
        da.font_name = embedded_name;
        face = .{ .embedded = t.font };
        try settleAppearances(upd, t);
    }
    for (field.widgets) |w| {
        if (w.rect.width() <= 0 or w.rect.height() <= 0) continue;
        const wd = upd.get(w.num).asDict() orelse continue;
        const ap = try textAppearance(upd, w.rect, try widgetStyle(upd.doc, a, wd), shown, .{
            .multiline = field.multiline,
            .password = field.password,
            .cells = if (field.comb) field.max_len else null,
        }, da, face);
        try upd.set(w.num, .{ .dict = try withNormalAppearance(upd, wd, ap) });
    }
}

/// Turns a check box on or off, or selects radio button `widget` of a group.
/// For a radio group `on` is ignored: the chosen widget is on and the rest are off.
pub fn setChecked(upd: *Update, field: Field, widget: usize, on: bool) Error!void {
    if (field.read_only) return error.ReadOnly;
    if (field.kind != .checkbox and field.kind != .radio) return error.WrongKind;
    if (field.num == 0) return error.DirectObject;
    if (widget >= field.widgets.len) return error.NoSuchWidget;
    try requireIndirectWidgets(field);
    const a = upd.allocator();

    var chosen: []const u8 = "Off";
    switch (field.kind) {
        .checkbox => {
            if (on) {
                chosen = field.widgets[widget].on_state;
                if (chosen.len == 0) return error.NoAppearanceState;
            }
        },
        else => {
            chosen = field.widgets[widget].on_state;
            if (chosen.len == 0) return error.NoAppearanceState;
        },
    }
    var fd = upd.get(field.num).asDict() orelse return error.DirectObject;
    fd = try write.dictWith(a, fd, "V", .{ .name = try a.dupe(u8, chosen) });
    // A merged field/widget keeps /AS in the same dictionary.
    for (field.widgets, 0..) |w, i| {
        const state: []const u8 = if (field.kind == .radio)
            (if (i == widget) w.on_state else "Off")
            // Check boxes that share the chosen state go on together.
        else if (on and std.mem.eql(u8, w.on_state, chosen)) w.on_state else "Off";
        if (w.num == field.num) {
            fd = try write.dictWith(a, fd, "AS", .{ .name = try a.dupe(u8, state) });
        } else if (w.num != 0) {
            const wd = upd.get(w.num).asDict() orelse continue;
            try upd.set(w.num, .{ .dict = try write.dictWith(a, wd, "AS", .{ .name = try a.dupe(u8, state) }) });
        }
    }
    try upd.set(field.num, .{ .dict = fd });
}

/// Picks `choice`, given as an export value or as display text, in a combo or
/// list box; only an editable combo box takes anything else. `/V` gets the
/// export value. In a list box it replaces the whole selection.
pub fn setChoice(upd: *Update, field: Field, choice: []const u8) Error!void {
    if (field.read_only) return error.ReadOnly;
    if (field.kind != .combo and field.kind != .list) return error.WrongKind;
    if (field.kind == .combo) return setText(upd, field, choice);
    return selectChoices(upd, field, &.{choice}, null);
}

/// Selects exactly `choices` (export values or display texts) in a list box and
/// draws it; none clears it. More than one needs `Field.multi_select`.
pub fn setChoices(upd: *Update, field: Field, choices: []const []const u8) Error!void {
    return selectChoices(upd, field, choices, null);
}

/// `setChoices`, with the list drawn in an embedded font. (A combo box takes
/// `setTextWith`.) The font must have every entry that shows.
pub fn setChoicesWith(upd: *Update, field: Field, choices: []const []const u8, typeface: Typeface) Error!void {
    return selectChoices(upd, field, choices, typeface);
}

fn selectChoices(upd: *Update, field: Field, choices: []const []const u8, typeface: ?Typeface) Error!void {
    if (field.read_only) return error.ReadOnly;
    if (field.kind != .list) return error.WrongKind;
    if (field.num == 0) return error.DirectObject;
    try requireIndirectWidgets(field);
    const a = upd.allocator();

    // The chosen entries by index, in order and each once. A list box without
    // entries takes the text as it is.
    var indices: std.ArrayList(usize) = .empty;
    var values: std.ArrayList([]const u8) = .empty;
    if (field.options.len > 0) {
        const chosen = try a.alloc(bool, field.options.len);
        @memset(chosen, false);
        for (choices) |choice| chosen[optionIndex(field, choice) orelse return error.NotAnOption] = true;
        for (chosen, 0..) |is_chosen, i| {
            if (!is_chosen) continue;
            try indices.append(a, i);
            try values.append(a, field.exports[i]);
        }
    } else try values.appendSlice(a, choices);
    if (values.items.len > 1 and !field.multi_select) return error.NotMultiSelect;
    if (typeface) |t| {
        try t.check();
        for (field.options) |shown| try t.requireCovers(a, shown);
    }

    var fd = upd.get(field.num).asDict() orelse return error.DirectObject;
    const strings = try a.alloc(Object, values.items.len);
    for (values.items, strings) |v, *out| out.* = .{ .string = try write.textString(a, v) };
    fd = switch (strings.len) {
        0 => try write.dictWithout(a, fd, "V"),
        1 => try write.dictWith(a, fd, "V", strings[0]),
        else => try write.dictWith(a, fd, "V", .{ .array = strings }),
    };
    // `/I`, the selected indices, tells apart entries with one export value
    // (table 231); without several choices it could only disagree.
    if (field.multi_select and indices.items.len > 0) {
        const numbers = try a.alloc(Object, indices.items.len);
        for (indices.items, numbers) |i, *out| out.* = .{ .integer = @intCast(i) };
        fd = try write.dictWith(a, fd, "I", .{ .array = numbers });
    } else fd = try write.dictWithout(a, fd, "I");

    // The list is scrolled so that the first selected entry shows.
    var top: usize = 0;
    if (inheritedIn(upd, fd, "TI")) |v| top = std.math.cast(usize, v.asInt() orelse 0) orelse 0;
    top = @min(top, field.options.len -| 1);
    if (indices.items.len > 0 and field.widgets.len > 0) {
        // What fits depends on the font size the field asks for, and a widget
        // turned a quarter has its width for a height.
        const size = (try findDefaultAppearance(a, upd.doc, fd, "")).size;
        const widget = field.widgets[0];
        const turn = if (upd.get(widget.num).asDict()) |wd| (try widgetStyle(upd.doc, a, wd)).rotate else 0;
        const shown = listCapacity(if (turn == 90 or turn == 270) widget.rect.width() else widget.rect.height(), size);
        const first = indices.items[0];
        if (first < top or first >= top + shown) top = first;
    }
    fd = try write.dictWith(a, fd, "TI", .{ .integer = @intCast(top) });
    try upd.set(field.num, .{ .dict = fd });

    var rows: std.ArrayList(ListRow) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var all: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    for (field.options, 0..) |shown, i| {
        while (next < indices.items.len and indices.items[next] < i) next += 1;
        if (i < top or rows.items.len >= max_list_rows) continue;
        try all.appendSlice(a, try toWinAnsi(a, shown));
        try texts.append(a, shown);
        try rows.append(a, .{ .text = shown, .selected = next < indices.items.len and indices.items[next] == i });
    }
    var da = try defaultAppearance(upd, fd, all.items);
    var face: Face = .win_ansi;
    if (typeface) |t| {
        da.font = try t.prepare(a, texts.items);
        da.font_name = embedded_name;
        face = .{ .embedded = t.font };
        try settleAppearances(upd, t);
    }
    for (field.widgets) |w| {
        if (w.rect.width() <= 0 or w.rect.height() <= 0) continue;
        const wd = upd.get(w.num).asDict() orelse continue;
        const ap = try upd.add(.{ .stream = try listForm(a, w.rect, try widgetStyle(upd.doc, a, wd), rows.items, da, face) });
        // A merged field and widget is the dictionary written above.
        try upd.set(w.num, .{ .dict = try withNormalAppearance(upd, wd, ap) });
    }
}

/// `key` of field `d` or of the fields above it, as the update has them.
pub fn inheritedIn(upd: *Update, d: Dict, key: []const u8) ?Object {
    var cur = d;
    for (0..max_depth) |_| {
        if (cur.get(key)) |v| {
            const value = if (v == .ref) upd.get(v.ref.num) else v;
            return if (value == .null) null else value;
        }
        const parent = cur.get("Parent") orelse return null;
        cur = (if (parent == .ref) upd.get(parent.ref.num) else parent).asDict() orelse return null;
    }
    return null;
}

/// Gives a field its default value, `/DV`, or no value when it has none, as
/// resetting a form does (12.7.5.3). Push buttons and signatures have nothing
/// to reset.
pub fn reset(upd: *Update, field: Field) Error!void {
    return restoreDefault(upd, field, null);
}

/// `reset`, with text and lists drawn in an embedded font.
pub fn resetWith(upd: *Update, field: Field, typeface: Typeface) Error!void {
    return restoreDefault(upd, field, typeface);
}

fn restoreDefault(upd: *Update, field: Field, typeface: ?Typeface) Error!void {
    if (field.read_only) return error.ReadOnly;
    if (field.num == 0) return error.DirectObject;
    try requireIndirectWidgets(field);
    const a = upd.allocator();
    var fd = upd.get(field.num).asDict() orelse return error.DirectObject;
    const default: Object = inheritedIn(upd, fd, "DV") orelse .null;
    switch (field.kind) {
        .text, .combo => {
            const value: []const u8 = if (default == .string) try write.textToUtf8(a, default.string) else "";
            var shown = value;
            if (field.kind == .combo) if (optionIndex(field, value)) |i| {
                shown = field.options[i];
            };
            try storeText(upd, field, value, shown, typeface);
            if (default == .null) {
                fd = upd.get(field.num).asDict() orelse return error.DirectObject;
                try upd.set(field.num, .{ .dict = try write.dictWithout(a, fd, "V") });
            }
        },
        .list => {
            var choices: std.ArrayList([]const u8) = .empty;
            const items: []const Object = if (default == .array) default.array else &.{default};
            for (items) |item| {
                const o = if (item == .ref) upd.get(item.ref.num) else item;
                if (o != .string) continue;
                const text = try write.textToUtf8(a, o.string);
                // A default that is not an entry cannot be selected.
                if (field.options.len > 0 and optionIndex(field, text) == null) continue;
                if (choices.items.len == 1 and !field.multi_select) break;
                try choices.append(a, text);
            }
            try selectChoices(upd, field, choices.items, typeface);
        },
        .checkbox, .radio => {
            const state: []const u8 = default.asName() orelse "Off";
            fd = if (default == .null) try write.dictWithout(a, fd, "V") else try write.dictWith(a, fd, "V", .{ .name = try a.dupe(u8, state) });
            for (field.widgets) |w| {
                const on = !std.mem.eql(u8, state, "Off") and std.mem.eql(u8, w.on_state, state);
                const shows: Object = .{ .name = try a.dupe(u8, if (on) state else "Off") };
                if (w.num == field.num) {
                    fd = try write.dictWith(a, fd, "AS", shows);
                } else {
                    const wd = upd.get(w.num).asDict() orelse continue;
                    try upd.set(w.num, .{ .dict = try write.dictWith(a, wd, "AS", shows) });
                }
            }
            try upd.set(field.num, .{ .dict = fd });
        },
        else => return error.WrongKind,
    }
}

/// A form that asks readers to make appearances (`NeedAppearances`) would have
/// them redraw a field in its own font, losing what an embedded font was needed
/// for. Before that is turned off, the other widgets that relied on it are
/// given appearances as they would be shown: text and choice fields with a
/// value, and every widget without a drawing of its own.
///
/// A widget whose text WinAnsi lacks is drawn with `typeface` if that has it.
/// If not, the widget is left as it is and **the flag stays on**, rather than
/// replace what a reader can show with question marks.
fn settleAppearances(upd: *Update, typeface: Typeface) Error!void {
    const a = upd.allocator();
    const root = upd.doc.trailer.get("Root") orelse return;
    if (root != .ref) return;
    const cat = upd.get(root.ref.num).asDict() orelse return;
    const acro_value = cat.get("AcroForm") orelse return;
    const acro = (if (acro_value == .ref) upd.get(acro_value.ref.num) else acro_value).asDict() orelse return;
    const need = acro.get("NeedAppearances") orelse return;
    const flag = if (need == .ref) upd.get(need.ref.num) else need;
    if (flag != .boolean or !flag.boolean) return;

    var left_to_reader = false;
    const list = try pages.PageList.build(upd.doc);
    for (try fields(a, upd.doc, list)) |field| {
        const writes = field.kind == .text or field.kind == .combo or field.kind == .list;
        for (field.widgets) |w| {
            // What this update has written is up to date.
            if (w.num == 0 or upd.changed.contains(w.num)) continue;
            if (w.rect.width() <= 0 or w.rect.height() <= 0) continue;
            const wd = upd.get(w.num).asDict() orelse continue;
            const now = try appearance.effective(upd, wd);
            const drawn = hasDrawing(upd.doc, wd);
            if (writes) {
                if (drawn and !appearance.isStale(upd.doc, now)) continue;
            } else if (drawn) continue;
            if (field.kind == .checkbox or field.kind == .radio) {
                try storeButtonStates(upd, field, w, wd);
                continue;
            }
            const loss = try appearance.textLoss(a, upd.doc, now, w.rect);
            const made = switch (loss) {
                .none => try appearance.make(a, upd.doc, now, "Widget", w.rect, 0) orelse continue,
                .font => try appearance.makeEmbedded(a, upd.doc, now, w.rect, typeface) orelse {
                    left_to_reader = true;
                    continue;
                },
                .other => {
                    left_to_reader = true;
                    continue;
                },
            };
            const ap = try upd.add(.{ .stream = try ownFonts(upd, made) });
            try upd.set(w.num, .{ .dict = try withNormalAppearance(upd, wd, ap) });
        }
    }
    if (left_to_reader) return;
    const off = try write.dictWith(a, acro, "NeedAppearances", .{ .boolean = false });
    if (acro_value == .ref) {
        try upd.set(acro_value.ref.num, .{ .dict = off });
    } else try upd.set(root.ref.num, .{ .dict = try write.dictWith(a, cat, "AcroForm", .{ .dict = off }) });
}

/// Whether widget `wd` has a normal appearance that draws: a stream, or a
/// dictionary of states of which one is.
fn hasDrawing(doc: *Document, wd: Dict) bool {
    const normal = doc.get(doc.getDict(wd, "AP") orelse return false, "N") orelse return false;
    return normal == .stream or (normal == .dict and appearance.anyDrawing(doc, normal.dict));
}

/// Stores both states of a check box or radio button that has no drawing, so
/// that it shows as it did and can still be turned on and off.
fn storeButtonStates(upd: *Update, field: Field, widget: Widget, wd: Dict) Error!void {
    const a = upd.allocator();
    // The state's own name where there is one.
    const on: []const u8 = if (widget.on_state.len > 0) widget.on_state else on: {
        const as = if (upd.doc.getName(wd, "AS")) |s| (if (std.mem.eql(u8, s, "Off")) null else s) else null;
        break :on as orelse "Yes";
    };
    var states: [2]object.Entry = undefined;
    var shown = upd.doc.getName(wd, "AS");
    for ([_][]const u8{ "Off", on }, &states) |state, *entry| {
        const as_state = try write.dictWith(a, wd, "AS", .{ .name = state });
        const made = try appearance.make(a, upd.doc, as_state, "Widget", widget.rect, 0) orelse return;
        entry.* = .{ .key = try a.dupe(u8, state), .value = .{ .ref = try upd.add(.{ .stream = try ownFonts(upd, made) }) } };
    }
    // Without a state of its own, a check box shows the field's value, as it is
    // drawn; a radio group's value does not say which button is meant.
    if (shown == null) shown = if (field.kind == .checkbox and field.value.len > 0 and !std.mem.eql(u8, field.value, "Off")) on else "Off";
    const normal = try write.makeDict(a, &.{.{ "N", .{ .dict = .{ .entries = try a.dupe(object.Entry, &states) } } }});
    var changed = try write.dictWith(a, wd, "AP", .{ .dict = normal });
    changed = try write.dictWith(a, changed, "AS", .{ .name = try a.dupe(u8, shown.?) });
    try upd.set(widget.num, .{ .dict = changed });
}

/// An appearance made in memory names Helvetica as a dictionary of the program;
/// in a file it is an object.
fn ownFonts(upd: *Update, made: object.Stream) Error!object.Stream {
    const a = upd.allocator();
    const res = (made.dict.get("Resources") orelse return made).asDict() orelse return made;
    const font_map = (res.get("Font") orelse return made).asDict() orelse return made;
    const entries = try a.dupe(object.Entry, font_map.entries);
    for (entries) |*e| if (e.value == .dict) {
        // Added first: writing `.{ .ref = try upd.add(e.value) }` into
        // `e.value` can change it while `add` is still reading it.
        const font = e.value;
        const ref = try upd.add(font);
        e.value = .{ .ref = ref };
    };
    var out = made;
    out.dict = try write.dictWith(a, made.dict, "Resources", .{ .dict = try write.dictWith(a, res, "Font", .{ .dict = .{ .entries = entries } }) });
    return out;
}

/// Sets `/NeedAppearances true` in the AcroForm dictionary.
pub fn setNeedAppearances(upd: *Update) Error!void {
    const a = upd.allocator();
    const root = upd.doc.trailer.get("Root") orelse return;
    if (root != .ref) return;
    const cat = upd.get(root.ref.num).asDict() orelse return;
    const form = cat.get("AcroForm") orelse return;
    if (form == .ref) {
        const fd = upd.get(form.ref.num).asDict() orelse return;
        try upd.set(form.ref.num, .{ .dict = try write.dictWith(a, fd, "NeedAppearances", .{ .boolean = true }) });
    } else if (form.asDict()) |fd| {
        const nf = try write.dictWith(a, fd, "NeedAppearances", .{ .boolean = true });
        try upd.set(root.ref.num, .{ .dict = try write.dictWith(a, cat, "AcroForm", .{ .dict = nf }) });
    }
}

// ---- appearance streams ----------------------------------------------------------------------------

const DefaultAppearance = struct {
    font_name: []const u8 = "Helv",
    size: f64 = 0,
    color_ops: []const u8 = "0 g",
    quad: i64 = 0,
    /// A reference to a font of the document, or `helvetica`.
    font: Object,
};

/// Helvetica in WinAnsi, for appearances made in memory. A constant of the
/// program: the renderer caches fonts by the address of a direct dictionary.
pub const helvetica: Object = .{ .dict = .{ .entries = &.{
    .{ .key = "Type", .value = .{ .name = "Font" } },
    .{ .key = "Subtype", .value = .{ .name = "Type1" } },
    .{ .key = "BaseFont", .value = .{ .name = "Helvetica" } },
    .{ .key = "Encoding", .value = .{ .name = "WinAnsiEncoding" } },
} } };

/// What a default appearance string (12.7.3.3) says.
pub const ParsedDa = struct {
    font_name: []const u8 = "Helv",
    /// 0 asks for a size chosen to fit.
    size: f64 = 0,
    /// The operator that sets the fill colour, `0 g` if the string has none.
    color_ops: []const u8 = "0 g",
};

/// Reads the font, size and fill colour of a `/DA` string. Allocated from `a`.
pub fn parseDa(a: Allocator, da_text: []const u8) Allocator.Error!ParsedDa {
    var out: ParsedDa = .{};
    // The string is a piece of content stream, and is read as one: only the
    // values taken from it, checked, are written out again.
    var scanner = content_mod.Scanner.init(a, da_text);
    while (try scanner.next()) |op| {
        const n = op.operands.len;
        if (std.mem.eql(u8, op.name, "Tf")) {
            if (n < 2) continue;
            out.font_name = try a.dupe(u8, op.operands[n - 2].asName() orelse continue);
            const size = op.operands[n - 1].asNum() orelse 0;
            out.size = if (size > 0 and size <= 10_000) size else 0;
            continue;
        }
        const components: usize = if (std.mem.eql(u8, op.name, "g")) 1 else if (std.mem.eql(u8, op.name, "rg")) 3 else if (std.mem.eql(u8, op.name, "k")) 4 else continue;
        if (n < components) continue;
        var text: std.ArrayList(u8) = .empty;
        for (op.operands[n - components ..]) |operand| {
            const v = operand.asNum() orelse break;
            if (!std.math.isFinite(v)) break;
            try text.print(a, "{d} ", .{std.math.clamp(v, 0, 1)});
        } else {
            try text.appendSlice(a, op.name);
            out.color_ops = text.items;
        }
    }
    return out;
}

/// Whether a field's appearance can write the WinAnsi `bytes` with this font:
/// a font of one byte per character that has each of them where WinAnsi has
/// it. An embedded subset may lack glyphs, and the symbol fonts have no text.
fn drawsWinAnsi(doc: *Document, font_dict: Dict, bytes: []const u8) Allocator.Error!bool {
    const loaded = try font_mod.Font.load(doc, font_dict, 0);
    if (loaded.subtype != .type1 and loaded.subtype != .truetype) return false;
    for ([_][]const u8{ "Symbol", "ZapfDingbats" }) |symbols| {
        if (std.mem.eql(u8, loaded.base_font, symbols)) return false;
    }
    if (loaded.program.kind != .none) {
        const name = doc.getName(font_dict, "BaseFont") orelse "";
        if (name.len != loaded.base_font.len) return false; // a subset prefix was removed
    }
    for (bytes) |b| {
        if (b == '\n') continue;
        if (loaded.unicode[b] != encoding.unicodeOf(.win_ansi, b)) return false;
    }
    return true;
}

/// Reads `/DA` and `/Q` of the field and finds a font for the WinAnsi `bytes`
/// the appearance will show: the document's, else `helvetica`. Allocated from `a`.
pub fn findDefaultAppearance(a: Allocator, doc: *Document, fd: Dict, bytes: []const u8) Allocator.Error!DefaultAppearance {
    var da_text: []const u8 = "/Helv 0 Tf 0 g";
    var quad: i64 = 0;
    // /DA and /Q may be inherited from a parent or the AcroForm; look up the chain.
    var cur: ?Dict = fd;
    var hops: usize = 0;
    var found_da = false;
    var found_q = false;
    while (cur) |c| : (hops += 1) {
        if (hops > max_depth) break;
        if (!found_da) if (doc.get(c, "DA")) |v| if (v == .string) {
            da_text = v.string;
            found_da = true;
        };
        if (!found_q) if (doc.getInt(c, "Q")) |v| {
            quad = v;
            found_q = true;
        };
        cur = doc.getDict(c, "Parent");
    }
    const cat = doc.catalog();
    const form = if (cat) |c| doc.getDict(c, "AcroForm") else null;
    if (form) |f| {
        if (!found_da) if (doc.get(f, "DA")) |v| if (v == .string) {
            da_text = v.string;
        };
        if (!found_q) quad = doc.getInt(f, "Q") orelse 0;
    }

    const parsed = try parseDa(a, da_text);
    var out: DefaultAppearance = .{ .font = undefined, .quad = quad, .font_name = parsed.font_name, .size = parsed.size, .color_ops = parsed.color_ops };

    // The font: the one /DA names in the form's default resources if it can
    // write the text, else a new Helvetica.
    var font_ref: ?Ref = null;
    if (form) |f| if (doc.getDict(f, "DR")) |dr| if (doc.getDict(dr, "Font")) |fonts| {
        if (fonts.get(out.font_name)) |fo| if (fo == .ref) if (doc.resolve(fo).asDict()) |font_dict| {
            if (try drawsWinAnsi(doc, font_dict, bytes)) font_ref = fo.ref;
        };
    };
    out.font = if (font_ref) |r| .{ .ref = r } else helvetica;
    return out;
}

/// `findDefaultAppearance` for a file being filled, where Helvetica has to be
/// an object of the file.
fn defaultAppearance(upd: *Update, fd: Dict, bytes: []const u8) Error!DefaultAppearance {
    var out = try findDefaultAppearance(upd.allocator(), upd.doc, fd, bytes);
    if (out.font != .ref) out.font = .{ .ref = try upd.add(helvetica) };
    return out;
}

/// The width of Unicode character `u` in Helvetica, in 1/1000 em.
fn helveticaWidth(u: u21) u16 {
    for (std14.fonts) |f| {
        if (!std.mem.eql(u8, f.name, "Helvetica")) continue;
        for (encoding.names, 0..) |n, i| {
            if (n[1] == u and i < f.widths.len) return f.widths[i];
        }
    }
    return 556;
}

/// The WinAnsi byte for `u`, or `?`.
fn winAnsiByte(u: u21) u8 {
    if (u >= 0x20 and u < 0x7F) return @intCast(u);
    if (u >= 0xA0 and u <= 0xFF) return @intCast(u);
    var c: u16 = 0x80;
    while (c < 0xA0) : (c += 1) {
        if (encoding.unicodeOf(.win_ansi, @intCast(c)) == u) return @intCast(c);
    }
    return '?';
}

/// Whether `toWinAnsi` keeps every character of `utf8`, so that nothing becomes
/// `?`.
pub fn winAnsiCovers(utf8: []const u8) bool {
    var view = std.unicode.Utf8View.init(utf8) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        '\r', '\n', '\t', '?' => {},
        else => if (winAnsiByte(c) == '?') return false,
    };
    return true;
}

/// UTF-8 text as WinAnsi bytes. Line breaks are kept as `\n` (CR LF and a
/// lone CR become one), so the appearance can split the text into lines;
/// a tab becomes a space.
pub fn toWinAnsi(a: Allocator, utf8: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var view = std.unicode.Utf8View.init(utf8) catch {
        for (utf8) |c| try out.append(a, if (c == '\n' or (c >= 0x20 and c < 0x80)) c else '?');
        return out.toOwnedSlice(a);
    };
    var it = view.iterator();
    var prev_cr = false;
    while (it.nextCodepoint()) |cp| {
        const was_cr = prev_cr;
        prev_cr = cp == '\r';
        switch (cp) {
            '\r' => try out.append(a, '\n'),
            '\n' => if (!was_cr) try out.append(a, '\n'),
            '\t' => try out.append(a, ' '),
            else => try out.append(a, winAnsiByte(cp)),
        }
    }
    return out.toOwnedSlice(a);
}

test "line breaks survive the WinAnsi conversion, so multi-line fields break" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const out = try toWinAnsi(arena.allocator(), "Jos\u{e9} Doe\r\n12 Main\rSt\tA\nB");
    try std.testing.expectEqualStrings("Jos\xe9 Doe\n12 Main\nSt A\nB", out);
}

/// Width of WinAnsi `bytes` in Helvetica at `size` points.
pub fn textWidth(bytes: []const u8, size: f64) f64 {
    var w: f64 = 0;
    for (bytes) |b| w += @as(f64, @floatFromInt(byte_widths[b]));
    return w * size / 1000.0;
}

/// The Helvetica width of every WinAnsi byte, in 1/1000 em.
const byte_widths = blk: {
    @setEvalBranchQuota(2_000_000);
    var out: [256]u16 = undefined;
    for (&out, 0..) |*w, b| w.* = helveticaWidth(encoding.unicodeOf(.win_ansi, b));
    break :blk out;
};

/// How the text of an appearance is written.
pub const Face = union(enum) {
    /// WinAnsi, with the font that `/DA` or `helvetica` gives and Helvetica's
    /// widths: other characters become `?`.
    win_ansi,
    /// An embedded font, named by `DefaultAppearance.font`; codes are glyphs.
    embedded: *const truetype.Font,
};

/// One character as it will be written.
pub const Unit = struct {
    /// The WinAnsi byte, or the glyph.
    code: u16,
    /// In 1/1000 em.
    width: f64,
    /// The character, for the font's record of what its glyphs stand for.
    char: u21,
};

/// `utf8` as it will be written: a list of paragraphs, split at line breaks (CR
/// LF and a lone CR count once), a tab becoming a space. With an embedded font
/// a character it lacks is `error.MissingGlyph`.
pub fn paragraphs(a: Allocator, face: Face, utf8: []const u8) (Allocator.Error || error{MissingGlyph})![]const []const Unit {
    var out: std.ArrayList([]const Unit) = .empty;
    var line: std.ArrayList(Unit) = .empty;
    switch (face) {
        .win_ansi => for (try toWinAnsi(a, utf8)) |byte| {
            if (byte == '\n') {
                try out.append(a, try line.toOwnedSlice(a));
            } else try line.append(a, .{ .code = byte, .width = @floatFromInt(byte_widths[byte]), .char = 0 });
        },
        .embedded => |font| {
            // Text that is not UTF-8 has nothing the font can be said to lack.
            var view = std.unicode.Utf8View.init(utf8) catch return error.MissingGlyph;
            var it = view.iterator();
            var after_cr = false;
            while (it.nextCodepoint()) |c| {
                const was_cr = after_cr;
                after_cr = c == '\r';
                if (c == '\n' and was_cr) continue;
                if (c == '\n' or c == '\r') {
                    try out.append(a, try line.toOwnedSlice(a));
                    continue;
                }
                const char: u21 = if (c == '\t') ' ' else c;
                const glyph = font.glyphFor(char) orelse return error.MissingGlyph;
                try line.append(a, .{ .code = glyph, .width = font.width(glyph), .char = char });
            }
        },
    }
    try out.append(a, try line.toOwnedSlice(a));
    return out.toOwnedSlice(a);
}

/// The width of `units` at `size` points.
pub fn unitsWidth(units: []const Unit, size: f64) f64 {
    var w: f64 = 0;
    for (units) |u| w += u.width;
    return w * size / 1000.0;
}

/// Appends `para`, a paragraph, cut into lines no wider than `width` at `size`
/// points: at spaces, or within a word that is too wide.
pub fn wrapLine(a: Allocator, lines: *std.ArrayList([]const Unit), para: []const Unit, width: f64, size: f64) Allocator.Error!void {
    const isSpace = struct {
        fn of(u: Unit) bool {
            // WinAnsi units carry no character: their space is code 32.
            return u.char == ' ' or (u.char == 0 and u.code == ' ');
        }
    }.of;
    var start: usize = 0;
    var last_space: ?usize = null;
    // The width of para[start..i] in 1/1000 em, kept as the line grows.
    var total: f64 = 0;
    var i: usize = 0;
    while (i < para.len) : (i += 1) {
        if (isSpace(para[i])) last_space = i;
        total += para[i].width;
        if (total * size / 1000.0 <= width or i == start) continue;
        const cut = last_space orelse i;
        const brk = if (cut > start) cut else i;
        try lines.append(a, para[start..brk]);
        start = if (isSpace(para[brk])) brk + 1 else brk;
        last_space = null;
        // Measure the new line from its start.
        total = 0;
        i = start;
        if (i < para.len) total = para[i].width;
        if (i < para.len and isSpace(para[i])) last_space = i;
    }
    try lines.append(a, para[start..]);
}

/// Appends `units` as the string operand of a show operator.
pub fn appendString(a: Allocator, content: *std.ArrayList(u8), face: Face, units: []const Unit) Allocator.Error!void {
    switch (face) {
        .win_ansi => {
            const bytes = try a.alloc(u8, units.len);
            for (units, bytes) |u, *b| b.* = @intCast(u.code);
            var w: std.Io.Writer.Allocating = .fromArrayList(a, content);
            defer content.* = w.toArrayList();
            write.writeString(&w.writer, bytes) catch return error.OutOfMemory;
        },
        .embedded => {
            try content.append(a, '<');
            for (units) |u| try content.print(a, "{X:0>4}", .{u.code});
            try content.append(a, '>');
        },
    }
}

/// What a field shows for `value`: a password field shows one `*` per character.
fn shownText(a: Allocator, value: []const u8, password: bool) Allocator.Error![]const u8 {
    if (!password) return value;
    const stars = try a.alloc(u8, std.unicode.utf8CountCodepoints(value) catch value.len);
    @memset(stars, '*');
    return stars;
}

/// What a widget says about how it is drawn: `/MK` and its border.
pub const WidgetStyle = struct {
    /// `/MK /R`: the content is turned this far counterclockwise.
    rotate: u16 = 0,
    /// Operators setting the fill and stroke colour of the background and border.
    background: ?[]const u8 = null,
    border: ?[]const u8 = null,
    border_width: f64 = 1,
    /// `/BS /S` (12.5.4, decision 0014).
    border_style: BorderStyle = .solid,
    /// `/BS /D`: the dash pattern of a dashed border.
    border_dash: []const f64 = &.{3},
    /// Operators filling the light and the dark band of a beveled or inset border.
    border_light: ?[]const u8 = null,
    border_dark: ?[]const u8 = null,
};

pub const BorderStyle = enum { solid, dashed, beveled, inset, underline };

/// Longest dash pattern that is read.
const max_dash = 8;

pub fn widgetStyle(doc: *Document, a: Allocator, wd: Dict) Allocator.Error!WidgetStyle {
    var style: WidgetStyle = .{};
    if (doc.getDict(wd, "MK")) |mk| {
        const turn = @mod(doc.getInt(mk, "R") orelse 0, 360);
        if (turn == 90 or turn == 180 or turn == 270) style.rotate = @intCast(turn);
        if (doc.getArray(mk, "BG")) |c| style.background = try colorOperator(doc, a, c, .{ "g", "rg", "k" });
        if (doc.getArray(mk, "BC")) |c| {
            style.border = try colorOperator(doc, a, c, .{ "G", "RG", "K" });
            style.border_light = try shadeOperator(doc, a, c, true);
            style.border_dark = try shadeOperator(doc, a, c, false);
        }
    }
    if (doc.getDict(wd, "BS")) |bs| {
        if (doc.getName(bs, "S")) |name| if (name.len > 0) {
            style.border_style = switch (name[0]) {
                'D' => .dashed,
                'B' => .beveled,
                'I' => .inset,
                'U' => .underline,
                else => .solid,
            };
        };
        if (doc.getArray(bs, "D")) |d| style.border_dash = try dashOf(doc, a, d) orelse style.border_dash;
    } else if (doc.getArray(wd, "Border")) |b| if (b.len >= 4) {
        // The old form `[h v w [dash]]` (12.5.2).
        if (doc.resolve(b[3]).asArray()) |d| {
            style.border_style = .dashed;
            style.border_dash = try dashOf(doc, a, d) orelse style.border_dash;
        }
    };
    var width: ?f64 = null;
    if (doc.getDict(wd, "BS")) |bs| width = doc.getNum(bs, "W");
    if (width == null) if (doc.getArray(wd, "Border")) |b| if (b.len >= 3) {
        width = doc.resolve(b[2]).asNum();
    };
    if (width) |w| style.border_width = if (w > 0 and w <= 100) w else 0;
    return style;
}

/// A dash pattern of up to `max_dash` positive finite numbers, or null.
fn dashOf(doc: *Document, a: Allocator, d: []const Object) Allocator.Error!?[]const f64 {
    if (d.len == 0 or d.len > max_dash) return null;
    const out = try a.alloc(f64, d.len);
    for (d, out) |item, *slot| {
        const v = doc.resolve(item).asNum() orelse return null;
        if (!std.math.isFinite(v) or v <= 0 or v > 1000) return null;
        slot.* = v;
    }
    return out;
}

/// The fill operator for the light (or dark) band of a beveled or inset border drawn in the `/MK`
/// colour `c`: gray and RGB components are `(c + 1) / 2` for light and `c / 2` for dark; CMYK,
/// where more ink is darker, the other way round.
fn shadeOperator(doc: *Document, a: Allocator, c: []const Object, light: bool) Allocator.Error!?[]const u8 {
    const name: []const u8 = switch (c.len) {
        1 => "g",
        3 => "rg",
        4 => "k",
        else => return null,
    };
    const lighten = light != (c.len == 4);
    var out: std.ArrayList(u8) = .empty;
    for (c) |item| {
        const v = std.math.clamp(doc.resolve(item).asNum() orelse return null, 0, 1);
        const shaded = if (lighten) (v + 1) / 2 else v / 2;
        try out.print(a, "{d:.3} ", .{shaded});
    }
    try out.appendSlice(a, name);
    return out.items;
}

/// The operator for an `/MK` colour of 1, 3 or 4 components; null for none.
fn colorOperator(doc: *Document, a: Allocator, c: []const Object, names: [3][]const u8) Allocator.Error!?[]const u8 {
    const which: usize = switch (c.len) {
        1 => 0,
        3 => 1,
        4 => 2,
        else => return null,
    };
    var out: std.ArrayList(u8) = .empty;
    for (c) |item| {
        const v = doc.resolve(item).asNum() orelse return null;
        if (!std.math.isFinite(v)) return null;
        try out.print(a, "{d} ", .{std.math.clamp(v, 0, 1)});
    }
    try out.appendSlice(a, names[which]);
    return out.items;
}

/// A form XObject that draws `value` inside `rect` (placed at the widget's size).
/// Shows `text` after moving by `dx`, `dy` from where the last such move left
/// off: `Td` is relative to the previous line's start.
fn showAt(a: Allocator, content: *std.ArrayList(u8), face: Face, units: []const Unit, dx: f64, dy: f64) Allocator.Error!void {
    try content.print(a, "{d:.2} {d:.2} Td\n", .{ dx, dy });
    try appendString(a, content, face, units);
    try content.appendSlice(a, " Tj\n");
}

/// How a field's text is arranged.
pub const TextLayout = struct {
    multiline: bool = false,
    password: bool = false,
    /// The number of cells of a comb field.
    cells: ?u32 = null,
};

fn textAppearance(upd: *Update, rect: pages.Rect, style: WidgetStyle, value: []const u8, layout: TextLayout, da: DefaultAppearance, face: Face) Error!Ref {
    return upd.add(.{ .stream = try textForm(upd.allocator(), rect, style, value, layout, da, face) });
}

/// The appearance of a text field showing `value` in `rect`, as a form XObject
/// allocated from `a`.
pub fn textForm(a: Allocator, rect: pages.Rect, style: WidgetStyle, value: []const u8, layout: TextLayout, da: DefaultAppearance, face: Face) (Allocator.Error || error{MissingGlyph})!object.Stream {
    const multiline = layout.multiline;
    // Width and height of the content, which a turned widget swaps.
    const sideways = style.rotate == 90 or style.rotate == 270;
    const w = if (sideways) rect.height() else rect.width();
    const h = if (sideways) rect.width() else rect.height();
    // A border takes its width off the room for text, then 2 points of margin, as Poppler
    // leaves it (decision 0015); with no border drawn, the margin alone.
    const inset: f64 = if (style.border != null and style.border_width > 0) style.border_width else 0;
    const pad = 2.0 + inset;

    const paras = try paragraphs(a, face, try shownText(a, value, layout.password));
    const cell: f64 = if (layout.cells) |n| w / @as(f64, @floatFromInt(n)) else 0;
    var size: f64 = if (da.size > 0) da.size else if (multiline) 12 else std.math.clamp(h - 2 * pad, 4, 12);
    // An automatic size must also let the widest character fit its cell.
    if (layout.cells != null and da.size <= 0) {
        for (paras) |para| for (para) |unit| {
            const width = unit.width / 1000;
            if (width * size > cell) size = @max(4, cell / width);
        };
    }

    // Lines: explicit breaks, and for multi-line fields a wrap at spaces.
    var lines: std.ArrayList([]const Unit) = .empty;
    for (paras) |para| {
        if (!multiline) {
            try lines.append(a, para);
            continue;
        }
        try wrapLine(a, &lines, para, w - 2 * pad, size);
    }

    var content: std.ArrayList(u8) = .empty;
    var font_name: std.Io.Writer.Allocating = .init(a);
    write.writeName(&font_name.writer, da.font_name) catch return error.OutOfMemory;
    try drawFrame(a, &content, style, w, h);
    // The border's colour also separates the cells of a comb field.
    if (layout.cells) |n| if (style.border) |paint_op| if (style.border_width > 0 and n <= max_comb_lines) {
        try content.print(a, "q {s} {d:.2} w\n", .{ paint_op, style.border_width });
        for (1..n) |i| {
            const x = cell * @as(f64, @floatFromInt(i));
            try content.print(a, "{d:.2} 0 m {d:.2} {d:.2} l S\n", .{ x, x, h });
        }
        try content.appendSlice(a, "Q\n");
    };
    try content.print(a, "/Tx BMC\nq\n{d:.2} {d:.2} {d:.2} {d:.2} re W n\nBT\n{s}\n{s} {d:.2} Tf\n", .{ @max(inset, 1), @max(inset, 1), w - 2 * @max(inset, 1), h - 2 * @max(inset, 1), da.color_ops, font_name.written(), size });
    const leading = size * 1.15;
    // The first baseline: vertically centred for one line, from the top for several.
    // (Poppler starts the first line 2 points below the top whatever the border: so does this.)
    var y: f64 = if (multiline) h - 2.0 - size else (h - size) / 2 + size * 0.22;
    var prev_x: f64 = 0;
    var prev_y: f64 = 0;
    if (layout.cells) |n| {
        // One character, centred, in each cell; /Q says which cells are used.
        // A comb field has no line breaks.
        const first_line = paras[0];
        const used = @min(first_line.len, n);
        const first: usize = switch (da.quad) {
            1 => (n - used) / 2,
            2 => n - used,
            else => 0,
        };
        for (0..used) |i| {
            const one = first_line[i..][0..1];
            // Rounded as it will be written, so that the relative moves of many
            // cells do not add their rounding errors up.
            const x = @round((cell * (@as(f64, @floatFromInt(first + i)) + 0.5) - unitsWidth(one, size) / 2) * 100) / 100;
            try showAt(a, &content, face, one, x - prev_x, y - prev_y);
            prev_x = x;
            prev_y = y;
        }
    } else for (lines.items) |line| {
        const lw = unitsWidth(line, size);
        const x: f64 = switch (da.quad) {
            1 => @max(pad, (w - lw) / 2),
            2 => @max(pad, w - pad - lw),
            else => pad,
        };
        try showAt(a, &content, face, line, x - prev_x, y - prev_y);
        prev_x = x;
        prev_y = y;
        y -= leading;
    }
    try content.appendSlice(a, "ET\nQ\nEMC\n");

    return textAreaForm(a, w, h, style.rotate, content.items, da);
}

/// A widget's background and border, in the `w` by `h` of its content.
fn drawFrame(a: Allocator, content: *std.ArrayList(u8), style: WidgetStyle, w: f64, h: f64) Allocator.Error!void {
    if (style.background) |paint_op| try content.print(a, "q {s} 0 0 {d:.2} {d:.2} re f Q\n", .{ paint_op, w, h });
    try drawBorder(a, content, style, w, h);
}

/// The border of a widget in its `w` by `h`, in its style (decision 0014).
pub fn drawBorder(a: Allocator, content: *std.ArrayList(u8), style: WidgetStyle, w: f64, h: f64) Allocator.Error!void {
    const paint_op = style.border orelse return;
    const bw = style.border_width;
    if (bw <= 0) return;
    switch (style.border_style) {
        .solid => try content.print(a, "q {s} {d:.2} w {d:.2} {d:.2} {d:.2} {d:.2} re S Q\n", .{ paint_op, bw, bw / 2, bw / 2, w - bw, h - bw }),
        .dashed => {
            try content.print(a, "q {s} {d:.2} w [", .{ paint_op, bw });
            for (style.border_dash) |d| try content.print(a, "{d:.2} ", .{d});
            try content.print(a, "] 0 d {d:.2} {d:.2} {d:.2} {d:.2} re S Q\n", .{ bw / 2, bw / 2, w - bw, h - bw });
        },
        .underline => try content.print(a, "q {s} {d:.2} w 0 {d:.2} m {d:.2} {d:.2} l S Q\n", .{ paint_op, bw, bw / 2, w, bw / 2 }),
        .beveled, .inset => {
            const light = style.border_light orelse return;
            const dark = style.border_dark orelse return;
            // Beveled: light above and to the left, dark below and to the right; inset the
            // other way. Four trapezoids with 45 degree corners.
            const top_left = if (style.border_style == .beveled) light else dark;
            const bottom_right = if (style.border_style == .beveled) dark else light;
            try content.print(a, "q {s} 0 {d:.2} m {d:.2} {d:.2} l {d:.2} {d:.2} l {d:.2} {d:.2} l f ", .{ top_left, h, w, h, w - bw, h - bw, bw, h - bw });
            try content.print(a, "0 0 m 0 {d:.2} l {d:.2} {d:.2} l {d:.2} {d:.2} l f Q\n", .{ h, bw, h - bw, bw, bw });
            try content.print(a, "q {s} 0 0 m {d:.2} 0 l {d:.2} {d:.2} l {d:.2} {d:.2} l f ", .{ bottom_right, w, w - bw, bw, bw, bw });
            try content.print(a, "{d:.2} 0 m {d:.2} {d:.2} l {d:.2} {d:.2} l {d:.2} {d:.2} l f Q\n", .{ w, w, h, w - bw, h - bw, w - bw, bw });
        },
    }
}

/// The form XObject of a widget that writes with `da`'s font, turned as the
/// widget says.
fn textAreaForm(a: Allocator, w: f64, h: f64, rotate: u16, content: []const u8, da: DefaultAppearance) Allocator.Error!object.Stream {
    const fonts = try write.makeDict(a, &.{.{ da.font_name, da.font }});
    const res = try write.makeDict(a, &.{.{ "Font", .{ .dict = fonts } }});
    const dict = try write.makeDict(a, &.{
        .{ "Type", .{ .name = "XObject" } },
        .{ "Subtype", .{ .name = "Form" } },
        .{ "BBox", try write.numbers(a, &.{ 0, 0, w, h }) },
        // The turn; viewers fit the turned box onto the widget's rectangle.
        .{ "Matrix", try write.numbers(a, &switch (rotate) {
            90 => [6]f64{ 0, 1, -1, 0, h, 0 },
            180 => [6]f64{ -1, 0, 0, -1, w, h },
            270 => [6]f64{ 0, -1, 1, 0, 0, w },
            else => [6]f64{ 1, 0, 0, 1, 0, 0 },
        }) },
        .{ "Resources", .{ .dict = res } },
    });
    return .{ .dict = dict, .data = content };
}

/// An entry of a list box as drawn.
pub const ListRow = struct { text: []const u8, selected: bool };

/// Most entries of a list box that are drawn.
pub const max_list_rows = 500;
/// Most cells of a comb field between which lines are drawn.
const max_comb_lines = 1000;

fn listSize(h: f64, da_size: f64) f64 {
    return if (da_size > 0) da_size else std.math.clamp(h / 2, 4, 12);
}

/// How many entries show whole in a list box of height `h`, with the size its
/// `/DA` gives (0 for an automatic one).
pub fn listCapacity(h: f64, da_size: f64) usize {
    const rows = @floor(@max(h - 2, 0) / (listSize(h, da_size) * 1.25));
    return if (rows >= 1 and rows < 1e6) @intFromFloat(rows) else 1;
}

/// The appearance of a list box whose visible entries, from the top, are
/// `rows`, as a form XObject allocated from `a`.
pub fn listForm(a: Allocator, rect: pages.Rect, style: WidgetStyle, rows: []const ListRow, da: DefaultAppearance, face: Face) (Allocator.Error || error{MissingGlyph})!object.Stream {
    const sideways = style.rotate == 90 or style.rotate == 270;
    const w = if (sideways) rect.height() else rect.width();
    const h = if (sideways) rect.width() else rect.height();
    const size = listSize(h, da.size);
    const leading = size * 1.25;
    var content: std.ArrayList(u8) = .empty;
    try drawFrame(a, &content, style, w, h);
    var font_name: std.Io.Writer.Allocating = .init(a);
    write.writeName(&font_name.writer, da.font_name) catch return error.OutOfMemory;
    try content.print(a, "/Tx BMC\nq\n1 1 {d:.2} {d:.2} re W n\n", .{ @max(w - 2, 0), @max(h - 2, 0) });
    var y = h - 1 - leading;
    for (rows) |row| {
        if (y <= -leading) break;
        if (row.selected) try content.print(a, "q 0.6 0.757 0.855 rg 1 {d:.2} {d:.2} {d:.2} re f Q\n", .{ y, @max(w - 2, 0), leading });
        try content.print(a, "BT {s} {s} {d:.2} Tf 3 {d:.2} Td ", .{ da.color_ops, font_name.written(), size, y + size * 0.3 });
        // A line break in an entry would end it.
        const text = (try paragraphs(a, face, row.text))[0];
        try appendString(a, &content, face, text);
        try content.appendSlice(a, " Tj ET\n");
        y -= leading;
    }
    try content.appendSlice(a, "Q\nEMC\n");
    return textAreaForm(a, w, h, style.rotate, content.items, da);
}

/// `wd` with `/AP << /N ref >>`.
fn withNormalAppearance(upd: *Update, wd: Dict, ap: Ref) Allocator.Error!Dict {
    const a = upd.allocator();
    const ap_dict = try write.makeDict(a, &.{.{ "N", .{ .ref = ap } }});
    return write.dictWith(a, wd, "AP", .{ .dict = ap_dict });
}

// ---- tests -------------------------------------------------------------------------------------------

const testing = std.testing;
const Io = std.Io;
const interp = @import("interp.zig");

/// A one-page form: 1 catalog, 2 pages, 3 page, 4 text field (merged widget), 5 check box,
/// 6 and 7 the check box's appearances, 8 radio group with widgets 9 and 10, 11 a field
/// group "person" with a child "name" (12).
fn formFile(aa: Allocator) ![]u8 {
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 8 0 R 11 0 R] /DA (/Helv 0 Tf 0 g) >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R 5 0 R 9 0 R 10 0 R 12 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (city) /V (Oslo) /Rect [10 150 110 170] /MaxLen 12 /P 3 0 R >>",
        "<< /Type /Annot /Subtype /Widget /FT /Btn /T (agree) /V /Off /AS /Off /Rect [10 100 30 120] /AP << /N << /Yes 6 0 R /Off 7 0 R >> >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length 7 >>\nstream\n0 0 5 5 re\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 20 20] /Length 1 >>\nstream\n \nendstream",
        "<< /FT /Btn /Ff 32768 /T (size) /V /Off /Kids [9 0 R 10 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /AS /Off /Rect [10 60 30 80] /AP << /N << /S 6 0 R /Off 7 0 R >> >> >>",
        "<< /Type /Annot /Subtype /Widget /Parent 8 0 R /AS /Off /Rect [50 60 70 80] /AP << /N << /L 6 0 R /Off 7 0 R >> >> >>",
        "<< /T (person) /Kids [12 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /Parent 11 0 R /FT /Tx /Ff 4096 /T (notes) /Rect [10 10 150 50] /Q 0 >>",
    };
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(aa, "%PDF-1.7\n");
    var offs: [bodies.len]usize = undefined;
    for (bodies, 0..) |b, i| {
        offs[i] = file.items.len;
        try file.print(aa, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, b });
    }
    const xpos = file.items.len;
    try file.print(aa, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offs) |o| try file.print(aa, "{d:0>10} 00000 n \n", .{o});
    try file.print(aa, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ bodies.len + 1, xpos });
    return file.items;
}

fn findField(all: []const Field, name: []const u8) ?Field {
    for (all) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

test "fields: names, kinds, values, widgets and pages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var doc = try Document.open(testing.allocator, try formFile(aa), .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(aa, &doc, pl);
    try testing.expectEqual(@as(usize, 4), all.len);

    const city = findField(all, "city").?;
    try testing.expectEqual(Kind.text, city.kind);
    try testing.expectEqualStrings("Oslo", city.value);
    try testing.expectEqual(@as(?u32, 12), city.max_len);
    try testing.expectEqual(@as(?usize, 0), city.widgets[0].page);

    const agree = findField(all, "agree").?;
    try testing.expectEqual(Kind.checkbox, agree.kind);
    try testing.expectEqualStrings("Yes", agree.widgets[0].on_state);
    try testing.expect(!agree.widgets[0].on);

    const size = findField(all, "size").?;
    try testing.expectEqual(Kind.radio, size.kind);
    try testing.expectEqual(@as(usize, 2), size.widgets.len);
    try testing.expectEqualStrings("L", size.widgets[1].on_state);

    // A field inside a group has the group's name as its prefix; flags and type are its own.
    const notes = findField(all, "person.notes").?;
    try testing.expectEqual(Kind.text, notes.kind);
    try testing.expect(notes.multiline);
}

test "filling a text field, a check box and a radio group, then reading and drawing the result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const bytes = try formFile(aa);
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(aa, &doc, pl);

    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, findField(all, "city").?, "Bergen \u{e9}");
    try setText(&upd, findField(all, "person.notes").?, "one two three four five six seven eight nine ten eleven twelve");
    try setChecked(&upd, findField(all, "agree").?, 0, true);
    try setChecked(&upd, findField(all, "size").?, 1, true);
    try testing.expectError(error.TooLong, setText(&upd, findField(all, "city").?, "this is much too long"));
    try testing.expectError(error.WrongKind, setText(&upd, findField(all, "agree").?, "x"));

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);

    try @import("interp_tests.zig").expectSoundFile(out.written());
    var doc2 = try Document.open(testing.allocator, out.written(), .{});
    defer doc2.deinit();
    try testing.expect(!doc2.repaired);
    const pl2 = try pages.PageList.build(&doc2);
    const after = try fields(aa, &doc2, pl2);
    try testing.expectEqualStrings("Bergen \u{e9}", findField(after, "city").?.value);
    try testing.expect(findField(after, "agree").?.widgets[0].on);
    try testing.expectEqualStrings("Yes", findField(after, "agree").?.value);
    const size = findField(after, "size").?;
    try testing.expectEqualStrings("L", size.value);
    try testing.expect(!size.widgets[0].on);
    try testing.expect(size.widgets[1].on);

    // The page draws the typed text through the new appearance streams.
    const page = pages.page(&doc2, pl2, 0).?;
    var rend = interp.Renderer.init(&doc2, .{});
    defer rend.deinit();
    var dl = try rend.render(testing.allocator, page);
    defer dl.deinit();
    const lay = try @import("text.zig").layout(testing.allocator, &dl);
    var lay_mut = lay;
    defer lay_mut.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, lay.text, "Bergen") != null);
    // The long note wrapped onto several lines.
    try testing.expect(std.mem.count(u8, lay.text, "\n") >= 3);
}

test "read-only fields refuse and a signature is not filled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var doc = try Document.open(testing.allocator, try formFile(aa), .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    var all = try fields(aa, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    var f = findField(all, "city").?;
    f.read_only = true;
    try testing.expectError(error.ReadOnly, setText(&upd, f, "x"));
    f.kind = .signature;
    f.read_only = false;
    try testing.expectError(error.WrongKind, setText(&upd, f, "x"));
    _ = &all;
}

test "a field tree that names its nodes many times is walked once" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Referenced kids, and direct kids that share a /Kids array.
    for ([_][2][]const u8{
        .{ "<< /T (a) /Kids [4 0 R 4 0 R 4 0 R 4 0 R] >>", "null" },
        .{ "<< /T (a) /Kids 5 0 R >>", "[ << /T (b) /Kids 5 0 R >> << /T (c) /Kids 5 0 R >> << /T (d) /FT /Tx >> ]" },
    }) |case| {
        const bytes = try tests.buildFile(arena.allocator(), &.{
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R >>",
            case[0],
            case[1],
        });
        var doc = try Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const pl = try pages.PageList.build(&doc);
        const all = try fields(arena.allocator(), &doc, pl);
        try testing.expect(all.len <= 1);
    }
}

/// Fills a field whose `/DA` font is `font`, and returns the base font of the
/// font the new appearance uses and the text drawn on the page.
fn fillWithFont(arena: Allocator, font: []const u8, value: []const u8) !struct { used_form_font: bool, drawn: []const u8 } {
    const tests = @import("interp_tests.zig");
    const bytes = try tests.buildFile(arena, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /DR << /Font << /F0 5 0 R >> >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (f) /Rect [10 100 190 160] /DA (/F0 12 Tf 0 g) >>",
        font,
        "<< /Type /Font /Subtype /CIDFontType2 /BaseFont /Helvetica >>",
        "<< /Type /FontDescriptor /FontName /ABCDEF+Some /Flags 32 /FontFile2 8 0 R >>",
        "<< /Length 0 >>\nstream\n\nendstream",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(arena, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, all[0], value);
    const ap = upd.get(upd.get(4).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    const fonts = ap.dict.get("Resources").?.dict.get("Font").?.dict;
    try testing.expectEqual(@as(usize, 1), fonts.entries.len);
    const used = fonts.entries[0].value.ref.num == 5;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);
    var doc2 = try Document.open(testing.allocator, out.written(), .{});
    defer doc2.deinit();
    const pl2 = try pages.PageList.build(&doc2);
    var rend = interp.Renderer.init(&doc2, .{});
    defer rend.deinit();
    var dl = try rend.render(testing.allocator, pages.page(&doc2, pl2, 0).?);
    defer dl.deinit();
    const drawn = try @import("text.zig").extract(arena, &dl, .reading);
    return .{ .used_form_font = used, .drawn = std.mem.trim(u8, drawn, "\n") };
}

test "the form's font is used only if it draws the bytes written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { font: []const u8, value: []const u8, keep: bool }{
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>", .value = "caf\u{e9}", .keep = true },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>", .value = "plain words", .keep = true },
        .{ .font = "<< /Type /Font /Subtype /TrueType /BaseFont /Arial >>", .value = "caf\u{e9}", .keep = true },
        .{ .font = "<< /Type /Font /Subtype /Type0 /BaseFont /Helvetica /Encoding /Identity-H /DescendantFonts [6 0 R] >>", .value = "Hello World", .keep = false },
        // Differences that move a letter the text uses, and one it does not use.
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [72 /bullet] >> >>", .value = "Hello", .keep = false },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding << /BaseEncoding /WinAnsiEncoding /Differences [1 /bullet] >> >>", .value = "Hello", .keep = true },
        // Without an encoding a Type 1 font lacks the accented letter.
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>", .value = "caf\u{e9}", .keep = false },
        .{ .font = "<< /Type /Font /Subtype /TrueType /BaseFont /ABCDEF+Some /Encoding /WinAnsiEncoding /FontDescriptor 7 0 R >>", .value = "Hello", .keep = false },
        .{ .font = "<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats >>", .value = "Hello", .keep = false },
    };
    for (cases) |c| {
        const got = try fillWithFont(a, c.font, c.value);
        try testing.expectEqual(c.keep, got.used_form_font);
        if (!c.keep) try testing.expectEqualStrings(c.value, got.drawn);
    }
}

test "a password field's value is not stored in the file" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try tests.buildFile(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (pw) /Ff 8192 /Rect [10 10 190 30] /V (old) /RV (old rich) >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(arena.allocator(), &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, all[0], "hunter2");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);
    const added = out.written()[bytes.len..];
    try testing.expect(std.mem.indexOf(u8, added, "hunter2") == null);
    try testing.expect(std.mem.indexOf(u8, added, "68756e74657232") == null);
    try testing.expect(std.mem.indexOf(u8, added, "(*******) Tj") != null);
    var doc2 = try Document.open(testing.allocator, out.written(), .{});
    defer doc2.deinit();
    const widget = doc2.getObject(4).asDict().?;
    try testing.expect(widget.get("V") == null and widget.get("RV") == null);
}

test "setText counts and keeps CR LF as one line break" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { flags: []const u8, want: []const u8 }{
        .{ .flags = "/Ff 4096", .want = "a\nb\nc\nd" },
        .{ .flags = "", .want = "a b c d" },
    }) |case| {
        const bytes = try tests.buildFile(arena.allocator(), &.{
            "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>",
            try std.fmt.allocPrint(arena.allocator(), "<< /Type /Annot /Subtype /Widget /FT /Tx /T (f) {s} /MaxLen 7 /Rect [10 10 190 90] >>", .{case.flags}),
        });
        var doc = try Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const pl = try pages.PageList.build(&doc);
        const all = try fields(arena.allocator(), &doc, pl);
        var upd = try Update.init(testing.allocator, &doc);
        defer upd.deinit();
        try setText(&upd, all[0], "a\r\nb\rc\nd");
        try testing.expectEqualStrings(case.want, upd.get(4).asDict().?.get("V").?.string);
    }
}

test "choice fields: export values are stored, display text is shown" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const widget = "<< /Type /Annot /Subtype /Widget /FT /Ch /T ({s}) /Ff {d} /Rect [10 10 190 30] /V (NO) /I [0] /Opt [[(NO) (Norway)] [(SE) (Sweden)] (Plain)] >>";
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Annots [4 0 R 5 0 R 6 0 R] >>",
        try std.fmt.allocPrint(a, widget, .{ "list", 0 }),
        try std.fmt.allocPrint(a, widget, .{ "combo", 1 << 17 }),
        try std.fmt.allocPrint(a, widget, .{ "editable", (1 << 17) | (1 << 18) }),
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    const list = findField(all, "list").?;
    try testing.expectEqualStrings("Sweden", list.options[1]);
    try testing.expectEqualStrings("SE", list.exports[1]);
    try testing.expectEqualStrings("Plain", list.exports[2]);

    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    for ([_][]const u8{ "list", "combo", "editable" }) |name| {
        const f = findField(all, name).?;
        // By display text or by export value; /V gets the export value.
        for ([_][]const u8{ "Sweden", "SE" }) |choice| {
            try setChoice(&upd, f, choice);
            const d = upd.get(f.num).asDict().?;
            try testing.expectEqualStrings("SE", d.get("V").?.string);
            try testing.expect(d.get("I") == null);
        }
    }
    // A list box is drawn with its entries, so every viewer shows the choice.
    const drawn = upd.get(upd.get(4).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    // It is one row high, so it is scrolled to the selected entry.
    for ([_][]const u8{ "(Sweden) Tj", "0.6 0.757 0.855 rg" }) |want| {
        try testing.expect(std.mem.indexOf(u8, drawn.data, want) != null);
    }
    try testing.expect(std.mem.indexOf(u8, drawn.data, "(Norway) Tj") == null);
    // The combo shows what the user picked.
    const ap = upd.get(upd.get(5).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    try testing.expect(std.mem.indexOf(u8, ap.data, "(Sweden) Tj") != null);
    // Only an editable combo takes other text.
    try testing.expectError(error.NotAnOption, setChoice(&upd, findField(all, "list").?, "Atlantis"));
    try testing.expectError(error.NotAnOption, setText(&upd, findField(all, "combo").?, "Atlantis"));
    try setText(&upd, findField(all, "editable").?, "Atlantis");
    try testing.expectEqualStrings("Atlantis", upd.get(6).asDict().?.get("V").?.string);
    try testing.expect(upd.get(6).asDict().?.get("I") == null);
}

test "a /DA string cannot put operators or bad numbers into an appearance" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Form feed and NUL are white space, so the "name" ends at the first one.
    const injected = try parseDa(a, "/X\x0c0\x000\x0c200\x0c200\x0cre\x0cf 12 Tf 0 g");
    // Read as content, the Tf is left without a font: the defaults apply.
    try testing.expectEqualStrings("Helv", injected.font_name);
    try testing.expectEqual(@as(f64, 0), injected.size);
    try testing.expectEqualStrings("0 g", injected.color_ops);
    const huge: [400]u8 = @splat('9');
    const bad = try parseDa(a, try std.fmt.allocPrint(a, "/Helv {s} Tf {s} g", .{ &huge, &huge }));
    try testing.expectEqual(@as(f64, 0), bad.size);
    try testing.expectEqualStrings("0 g", bad.color_ops);
    for ([_][]const u8{ "/Helv 1e999 Tf nan g", "/Helv 0x10 Tf inf inf inf rg", "/Helv -5 Tf" }) |da| {
        const p = try parseDa(a, da);
        try testing.expect(p.size == 0);
        try testing.expectEqualStrings("0 g", p.color_ops);
    }
    const ordinary = try parseDa(a, "0.5 0 1 rg /Arial#20Bold 9.5 Tf");
    try testing.expectEqualStrings("Arial Bold", ordinary.font_name);
    try testing.expectEqual(@as(f64, 9.5), ordinary.size);
    try testing.expectEqualStrings("0.5 0 1 rg", ordinary.color_ops);
    const cmyk = try parseDa(a, "/F 8 Tf 0 0 0 2 k");
    try testing.expectEqualStrings("0 0 0 1 k", cmyk.color_ops);
    // The name is escaped again where it is written, and matches its resource.
    const got = try fillWithFont(a, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>", "x");
    try testing.expect(got.used_form_font);
}

test "a font name needing escapes is found and written correctly" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try tests.buildFile(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /DR << /Font << /Arial#20Bold 5 0 R >> >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Widget /FT /Tx /T (f) /Rect [10 10 190 30] /DA (/Arial#20Bold 12 Tf 0 g) >>",
        "<< /Type /Font /Subtype /TrueType /BaseFont /Arial >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(arena.allocator(), &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, all[0], "hi");
    const ap = upd.get(upd.get(4).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    try testing.expect(std.mem.indexOf(u8, ap.data, "/Arial#20Bold 12.00 Tf") != null);
    try testing.expectEqual(@as(u32, 5), ap.dict.get("Resources").?.dict.get("Font").?.dict.get("Arial Bold").?.ref.num);
}

test "check boxes: only those with the chosen on state are turned on" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 8 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /FT /Btn /T (multi) /Kids [5 0 R 6 0 R 7 0 R] >>",
        "<< /Subtype /Widget /Parent 4 0 R /Rect [0 0 9 9] /AP << /N << /A 9 0 R /Off 9 0 R >> >> >>",
        "<< /Subtype /Widget /Parent 4 0 R /Rect [0 0 9 9] /AP << /N << /B 9 0 R /Off 9 0 R >> >> >>",
        "<< /Subtype /Widget /Parent 4 0 R /Rect [0 0 9 9] /AP << /N << /A 9 0 R /Off 9 0 R >> >> >>",
        "<< /Subtype /Widget /FT /Btn /T (single) /Rect [0 0 9 9] /AP << /N 9 0 R >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Length 0 >>\nstream\n\nendstream",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setChecked(&upd, findField(all, "multi").?, 0, true);
    // The boxes that share the on state go on together; the other stays off.
    for ([_]struct { u32, []const u8 }{ .{ 5, "A" }, .{ 6, "Off" }, .{ 7, "A" } }) |want| {
        try testing.expectEqualStrings(want[1], upd.get(want[0]).asDict().?.get("AS").?.name);
    }
}

test "a widget whose normal appearance is a single stream has no on state" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Subtype /Widget /FT /Btn /T (single) /Rect [0 0 9 9] /AP << /N 5 0 R >> >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 9 9] /Length 0 >>\nstream\n\nendstream",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try testing.expectEqualStrings("", all[0].widgets[0].on_state);
    try testing.expectError(error.NoAppearanceState, setChecked(&upd, all[0], 0, true));
}

test "a filled field keeps the widget's background, border and rotation" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >>",
        "<< /Subtype /Widget /FT /Tx /T (f) /Rect [20 20 50 180] /MK << /R 90 /BG [1 1 0] /BC [0 0 1] >> /BS << /W 2 >> >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, all[0], "sideways text");
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try upd.write(testing.allocator, &out.writer);
    var doc2 = try Document.open(testing.allocator, out.written(), .{});
    defer doc2.deinit();
    const pl2 = try pages.PageList.build(&doc2);
    var rend = interp.Renderer.init(&doc2, .{});
    defer rend.deinit();
    var dl = try rend.render(testing.allocator, pages.page(&doc2, pl2, 0).?);
    defer dl.deinit();
    var yellow = false;
    var blue_border = false;
    for (dl.commands) |c| switch (c) {
        .fill => |f| yellow = yellow or (f.paint.color.r == 1 and f.paint.color.g == 1 and f.paint.color.b == 0),
        .stroke => |s| blue_border = blue_border or (s.paint.color.b == 1 and s.paint.color.r == 0 and s.style.width == 2),
        .text => |t| {
            // Written along the widget's long side, reading upwards, inside it.
            const m = t.tm.mul(t.ctm);
            try testing.expectApproxEqAbs(@as(f64, 0), m.a, 1e-9);
            try testing.expect(m.b > 0);
            try testing.expect(m.e > 20 and m.e < 50 and m.f >= 20 and m.f < 40);
        },
        else => {},
    };
    try testing.expect(yellow and blue_border);
}

test "a comb field puts each character in its own cell" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Five cells of 30 units. Comb is bit 25; the second field is also
    // multi-line, and the third has no /MaxLen, so neither is a comb.
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R 5 0 R 6 0 R] >>",
        "<< /Subtype /Widget /FT /Tx /T (left) /Ff 16777216 /MaxLen 5 /Rect [10 100 160 120] /DA (/Helv 10 Tf 0 g) >>",
        "<< /Subtype /Widget /FT /Tx /T (lines) /Ff 16781312 /MaxLen 5 /Rect [10 60 160 80] >>",
        "<< /Subtype /Widget /FT /Tx /T (open) /Ff 16777216 /Rect [10 20 160 40] >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const all = try fields(a, &doc, try pages.PageList.build(&doc));
    try testing.expect(all[0].comb and !all[1].comb and !all[2].comb);
    // For each alignment (/Q), the cells that "AiW" takes.
    for ([_]struct { q: i64, first: f64 }{ .{ .q = 0, .first = 0 }, .{ .q = 1, .first = 1 }, .{ .q = 2, .first = 2 } }) |case| {
        var upd = try Update.init(testing.allocator, &doc);
        defer upd.deinit();
        var fd = upd.get(4).asDict().?;
        fd = try write.dictWith(upd.allocator(), fd, "Q", .{ .integer = case.q });
        try upd.set(4, .{ .dict = fd });
        try setText(&upd, all[0], "AiW");
        const ap = upd.get(4).asDict().?.get("AP").?.asDict().?;
        const content = upd.get(ap.get("N").?.ref.num).stream.data;
        // Follow the Td moves and note where each one-character string starts.
        var x: f64 = 0;
        var count: usize = 0;
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            if (std.mem.endsWith(u8, line, " Td")) {
                x += try std.fmt.parseFloat(f64, line[0..std.mem.indexOfScalar(u8, line, ' ').?]);
            } else if (std.mem.endsWith(u8, line, " Tj")) {
                try testing.expectEqual(@as(usize, "(A) Tj".len), line.len);
                // Each is centred in its cell.
                const centre = x + textWidth(line[1..2], 10) / 2;
                try testing.expectApproxEqAbs((case.first + @as(f64, @floatFromInt(count)) + 0.5) * 30, centre, 0.02);
                count += 1;
            }
        }
        try testing.expectEqual(@as(usize, 3), count);
    }
}

test "wrapping a very long line takes linear time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, 200_000);
    @memset(long, 'i');
    const plain = struct {
        fn units(from: Allocator, text: []const u8) ![]const Unit {
            return (try paragraphs(from, .win_ansi, text))[0];
        }
        fn expectLine(from: Allocator, want: []const u8, line: []const Unit) !void {
            var out: std.ArrayList(u8) = .empty;
            for (line) |u| try out.append(from, @intCast(u.code));
            try testing.expectEqualStrings(want, out.items);
        }
    };
    var lines: std.ArrayList([]const Unit) = .empty;
    // One line as wide as all of it: re-measuring per character takes minutes.
    try wrapLine(a, &lines, try plain.units(a, long), 1e12, 10);
    try testing.expectEqual(@as(usize, 1), lines.items.len);
    lines.clearRetainingCapacity();
    try wrapLine(a, &lines, try plain.units(a, "aaa bbb ccc"), textWidth("aaa bbb", 10), 10);
    try testing.expectEqual(@as(usize, 2), lines.items.len);
    try plain.expectLine(a, "aaa bbb", lines.items[0]);
    try plain.expectLine(a, "ccc", lines.items[1]);
    lines.clearRetainingCapacity();
    // A word wider than the line is cut where it must be.
    try wrapLine(a, &lines, try plain.units(a, "abcdefgh"), textWidth("abc", 10), 10);
    try testing.expect(lines.items.len > 1);
}

test "widgets that cannot be updated are reported, and keep their place" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 7 0 R 8 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        // A radio group whose first button has no rectangle.
        "<< /FT /Btn /Ff 32768 /T (radio) /Kids [5 0 R 6 0 R] >>",
        "<< /Subtype /Widget /Parent 4 0 R /AP << /N << /A null /Off null >> >> >>",
        "<< /Subtype /Widget /Parent 4 0 R /Rect [0 0 9 9] /AP << /N << /B null /Off null >> >> >>",
        // A text field with a widget written directly in /Kids.
        "<< /FT /Tx /T (direct) /Kids [<< /Subtype /Widget /Rect [0 0 90 20] >>] >>",
        "<< /FT /Ch /T (list) /Rect [0 0 90 90] /Subtype /Widget /Opt [(a) (b)] /AP << /N 9 0 R >> >>",
        "<< /Subtype /Form /BBox [0 0 9 9] /Length 0 >>\nstream\n\nendstream",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    const radio = findField(all, "radio").?;
    try testing.expectEqual(@as(usize, 2), radio.widgets.len);
    try testing.expectEqualStrings("B", radio.widgets[1].on_state);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setChecked(&upd, radio, 1, true);
    try testing.expectEqualStrings("Off", upd.get(5).asDict().?.get("AS").?.name);
    try testing.expectEqualStrings("B", upd.get(6).asDict().?.get("AS").?.name);
    const before = upd.changed.count();
    try testing.expectError(error.DirectObject, setText(&upd, findField(all, "direct").?, "x"));
    try testing.expectEqual(before, upd.changed.count());
    // A list box's old appearance is replaced by one showing the new selection.
    try setChoice(&upd, findField(all, "list").?, "b");
    try testing.expect(upd.get(8).asDict().?.get("AP").?.dict.get("N").?.ref.num != 9);
}

/// Writes `upd` and opens the result. Everything lives in `a`, an arena.
fn reopened(a: Allocator, upd: *Update) !struct { doc: *Document, fields: []const Field, text: []const u8 } {
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(testing.allocator, &out.writer);
    const doc = try a.create(Document);
    doc.* = try Document.open(a, out.written(), .{});
    const pl = try pages.PageList.build(doc);
    var renderer = @import("interp.zig").Renderer.init(doc, .{ .generate_appearances = false });
    var dl = try renderer.render(a, pages.page(doc, pl, 0).?);
    return .{ .doc = doc, .fields = try fields(a, doc, pl), .text = try @import("text.zig").extract(a, &dl, .reading) };
}

test "list boxes take several choices, are drawn, and scroll to the first" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Room for three rows of eight entries; multi-select is bit 22.
    const list = "<< /Type /Annot /Subtype /Widget /FT /Ch /T ({s}) /Ff {d} /Rect [10 10 190 55] /Opt [(a) (b) (c) (d) (e) (f) [(g7) (gee)] (h)] >>";
    var doc = try Document.open(testing.allocator, try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >>",
        try std.fmt.allocPrint(a, list, .{ "many", 1 << 21 }),
        try std.fmt.allocPrint(a, list, .{ "single", 0 }),
    }), .{});
    defer doc.deinit();
    const all = try fields(a, &doc, try pages.PageList.build(&doc));
    const many = findField(all, "many").?;
    try testing.expect(many.multi_select and !findField(all, "single").?.multi_select);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try testing.expectError(error.NotMultiSelect, setChoices(&upd, findField(all, "single").?, &.{ "a", "b" }));
    try testing.expectError(error.NotAnOption, setChoices(&upd, many, &.{ "a", "z" }));
    try testing.expectError(error.WrongKind, setChoices(&upd, Field{ .num = 4, .name = "", .kind = .text, .value = "", .read_only = false, .required = false, .multiline = false, .password = false, .max_len = null, .comb = false, .options = &.{}, .exports = &.{}, .editable = false, .multi_select = false, .selected = &.{}, .widgets = &.{} }, &.{"a"}));
    try testing.expectEqual(@as(usize, 0), upd.changed.count());

    // Given out of order and twice, by text and by export value.
    try setChoices(&upd, many, &.{ "gee", "f", "g7" });
    var saved = try reopened(a, &upd);
    const after = findField(saved.fields, "many").?;
    try testing.expectEqual(@as(usize, 2), after.selected.len);
    try testing.expectEqualStrings("f", after.selected[0]);
    try testing.expectEqualStrings("g7", after.selected[1]);
    try testing.expectEqualStrings("f", after.value);
    const d = saved.doc.getObject(4).asDict().?;
    try testing.expectEqual(@as(i64, 5), saved.doc.getArray(d, "I").?[0].integer);
    try testing.expectEqual(@as(i64, 6), saved.doc.getArray(d, "I").?[1].integer);
    // "f" was out of sight, so the list starts there.
    try testing.expectEqual(@as(i64, 5), saved.doc.getInt(d, "TI").?);
    try testing.expectEqualStrings("f\ngee\nh\n", saved.text);

    // No choice clears it.
    try setChoices(&upd, many, &.{});
    saved = try reopened(a, &upd);
    try testing.expectEqual(@as(usize, 0), findField(saved.fields, "many").?.selected.len);
    try testing.expect(saved.doc.getObject(4).asDict().?.get("V") == null);
    try testing.expect(saved.doc.getObject(4).asDict().?.get("I") == null);
}

test "a list scrolls only when the selection would not show at the field's font size" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 60 units high: four rows at 10 points, three at the automatic size of 12.
    // Turned a quarter, the 60 units are the width.
    const list = "<< /Type /Annot /Subtype /Widget /FT /Ch /T ({s}) /Rect [{s}] {s} /Opt [(a) (b) (c) (d) (e)] >>";
    var doc = try Document.open(testing.allocator, try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>",
        try std.fmt.allocPrint(a, list, .{ "sized", "0 0 100 60", "/DA (/Helv 10 Tf 0 g)" }),
        try std.fmt.allocPrint(a, list, .{ "auto", "0 0 100 60", "" }),
        try std.fmt.allocPrint(a, list, .{ "turned", "0 0 60 100", "/DA (/Helv 10 Tf 0 g) /MK << /R 90 >>" }),
    }), .{});
    defer doc.deinit();
    const all = try fields(a, &doc, try pages.PageList.build(&doc));
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    for ([_]struct { []const u8, i64 }{ .{ "sized", 0 }, .{ "auto", 3 }, .{ "turned", 0 } }) |c| {
        const field = findField(all, c[0]).?;
        try setChoice(&upd, field, "d");
        try testing.expectEqual(c[1], upd.get(field.num).asDict().?.get("TI").?.integer);
    }
}

test "reset gives each kind of field its default value, or none" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const widget = "/Type /Annot /Subtype /Widget /Rect [10 {d} 190 {d}]";
    var doc = try Document.open(testing.allocator, try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R 6 0 R 7 0 R 8 0 R 9 0 R] >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R 5 0 R 8 0 R] >>",
        try std.fmt.allocPrint(a, "<< " ++ widget ++ " /FT /Tx /T (text) /V (changed) /DV (standard) >>", .{ 10, 30 }),
        try std.fmt.allocPrint(a, "<< " ++ widget ++ " /FT /Tx /T (blank) /V (typed) >>", .{ 40, 60 }),
        "<< /FT /Btn /T (box) /V /Off /DV /Yes /AS /Off /Subtype /Widget /Rect [0 0 9 9] /AP << /N << /Yes null /Off null >> >> >>",
        "<< /FT /Ch /Ff 2097152 /T (list) /V (c) /DV [(a) (nowhere) (b)] /Subtype /Widget /Rect [0 0 90 90] /Opt [(a) (b) (c)] >>",
        try std.fmt.allocPrint(a, "<< " ++ widget ++ " /FT /Ch /Ff 131072 /T (combo) /V (y) /DV (x) /Opt [[(x) (Ex)] [(y) (Why)]] >>", .{ 70, 90 }),
        "<< /FT /Btn /Ff 65536 /T (push) >>",
    }), .{});
    defer doc.deinit();
    const all = try fields(a, &doc, try pages.PageList.build(&doc));
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try testing.expectError(error.WrongKind, reset(&upd, findField(all, "push").?));
    for ([_][]const u8{ "text", "blank", "box", "list", "combo" }) |name| try reset(&upd, findField(all, name).?);
    const saved = try reopened(a, &upd);
    try testing.expectEqualStrings("standard", findField(saved.fields, "text").?.value);
    try testing.expectEqualStrings("", findField(saved.fields, "blank").?.value);
    try testing.expect(saved.doc.getObject(5).asDict().?.get("V") == null);
    try testing.expect(findField(saved.fields, "box").?.widgets[0].on);
    try testing.expectEqualStrings("Yes", findField(saved.fields, "box").?.value);
    try testing.expectEqual(@as(usize, 2), findField(saved.fields, "list").?.selected.len);
    try testing.expectEqualStrings("x", findField(saved.fields, "combo").?.value);
    // The page draws the new values: the old ones are gone.
    try testing.expectEqualStrings("Ex\nstandard\n", saved.text);
}

test "a comb field with a border colour has lines between its cells" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rect: pages.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 20 };
    const da: DefaultAppearance = .{ .font = helvetica };
    const lined = try textForm(a, rect, .{ .border = "0 G" }, "12", .{ .cells = 4 }, da, .win_ansi);
    for ([_][]const u8{ "25.00 0 m 25.00 20.00 l S", "50.00 0 m", "75.00 0 m" }) |want| try testing.expect(std.mem.indexOf(u8, lined.data, want) != null);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, lined.data, " l S"));
    for ([_]WidgetStyle{ .{}, .{ .border = "0 G", .border_width = 0 } }) |style| {
        const plain = try textForm(a, rect, style, "12", .{ .cells = 4 }, da, .win_ansi);
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, plain.data, " l S"));
    }
}

test "toWinAnsi returns memory the caller can free, also when it fails" {
    // testing.allocator checks the size of every free.
    const out = try toWinAnsi(testing.allocator, "caf\u{e9} and more text to make the list grow past its length");
    testing.allocator.free(out);
    const invalid = try toWinAnsi(testing.allocator, "bad \xff utf-8");
    testing.allocator.free(invalid);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(a: Allocator) !void {
            a.free(try toWinAnsi(a, "some text\r\nthat needs several allocations to be converted into bytes"));
        }
    }.run, .{});
}

test "listing items that share one large object has a total bound" {
    const max_listed_bytes = write.max_listed_bytes;
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 200 fields, annotations and bookmarks sharing one string of 1 MiB.
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, 'x');
    var annots: std.ArrayList(u8) = .empty;
    var field_refs: std.ArrayList(u8) = .empty;
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(a, &.{ "", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>", "", try std.fmt.allocPrint(a, "({s})", .{big}), "<< /First 6 0 R >>" });
    const count = 200;
    for (0..count) |i| {
        const num = 6 + i;
        try annots.print(a, "{d} 0 R ", .{num});
        try field_refs.print(a, "{d} 0 R ", .{num});
        const next = if (i + 1 < count) try std.fmt.allocPrint(a, "/Next {d} 0 R", .{num + 1}) else "";
        try bodies.append(a, try std.fmt.allocPrint(a, "<< /Subtype /Widget /FT /Tx /T (f{d}) /Rect [0 0 1 1] /V 4 0 R /Contents 4 0 R /Title 4 0 R /Parent 5 0 R {s} >>", .{ i, next }));
    }
    bodies.items[0] = try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /AcroForm << /Fields [{s}] >> >>", .{field_refs.items});
    bodies.items[2] = try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /Annots [{s}] >>", .{annots.items});
    var doc = try Document.open(testing.allocator, try tests.buildFile(a, bodies.items), .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);

    var total: usize = 0;
    for (try fields(a, &doc, pl)) |f| total += f.value.len;
    try testing.expect(total > 0 and total <= max_listed_bytes);
    total = 0;
    for (try @import("annot.zig").list(a, &doc, pages.page(&doc, pl, 0).?)) |n| total += n.contents.len;
    try testing.expect(total > 0 and total <= @import("write.zig").max_listed_bytes);
    total = 0;
    for (try @import("outline.zig").read(a, &doc, pl)) |item| total += item.title.len;
    try testing.expect(total > 0 and total <= @import("write.zig").max_listed_bytes);
}

test "check boxes go off again, radio buttons switch, and separate widgets are drawn" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var doc = try Document.open(testing.allocator, try formFile(aa), .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(aa, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    const agree = findField(all, "agree").?;
    try setChecked(&upd, agree, 0, true);
    try setChecked(&upd, agree, 0, false);
    const box = upd.get(agree.num).asDict().?;
    try testing.expectEqualStrings("Off", box.get("V").?.name);
    try testing.expectEqualStrings("Off", box.get("AS").?.name);
    const size = findField(all, "size").?;
    try setChecked(&upd, size, 0, true);
    try setChecked(&upd, size, 1, true);
    try testing.expectEqualStrings("L", upd.get(size.num).asDict().?.get("V").?.name);
    try testing.expectEqualStrings("Off", upd.get(9).asDict().?.get("AS").?.name);
    try testing.expectEqualStrings("L", upd.get(10).asDict().?.get("AS").?.name);
}

test "appearances follow /DA, /Q and /DR, with separate widgets and masked passwords" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 6 0 R 7 0 R] /DR << /Font << /Ti 8 0 R >> >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        // A field whose widget is an object of its own; centred, blue, 9 point Times.
        "<< /FT /Tx /T (centred) /DA (/Ti 9 Tf 0 0 1 rg) /Q 1 /Kids [5 0 R] >>",
        "<< /Subtype /Widget /Parent 4 0 R /Rect [0 0 100 20] >>",
        "<< /Subtype /Widget /FT /Tx /Ff 8192 /T (secret) /Rect [0 30 100 50] >>",
        "<< /Subtype /Widget /FT /Sig /T (signed) /Rect [0 60 100 80] >>",
        "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const all = try fields(a, &doc, pl);
    var upd = try Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try setText(&upd, findField(all, "centred").?, "mid");
    try testing.expect(!upd.changed.contains(6));
    const ap = upd.get(upd.get(5).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    try testing.expect(std.mem.indexOf(u8, ap.data, "0 0 1 rg") != null);
    try testing.expect(std.mem.indexOf(u8, ap.data, "/Ti 9.00 Tf") != null);
    try testing.expectEqual(@as(u32, 8), ap.dict.get("Resources").?.dict.get("Font").?.dict.get("Ti").?.ref.num);
    // Centred: the line starts near the middle of the 100 point box.
    const before_td = ap.data[0..std.mem.indexOf(u8, ap.data, " Td").?];
    const line = before_td[std.mem.lastIndexOfScalar(u8, before_td, '\n').? + 1 ..];
    const x = try std.fmt.parseFloat(f64, line[0..std.mem.indexOfScalar(u8, line, ' ').?]);
    try testing.expect(x > 35 and x < 50);
    try setText(&upd, findField(all, "secret").?, "pass");
    const masked = upd.get(upd.get(6).asDict().?.get("AP").?.dict.get("N").?.ref.num).stream;
    try testing.expect(std.mem.indexOf(u8, masked.data, "(****) Tj") != null);
    // A real signature field is listed and refuses every kind of filling.
    const signed = findField(all, "signed").?;
    try testing.expectEqual(Kind.signature, signed.kind);
    try testing.expectError(error.WrongKind, setText(&upd, signed, "x"));
    try testing.expectError(error.WrongKind, setChecked(&upd, signed, 0, true));
    try testing.expectError(error.WrongKind, setChoice(&upd, signed, "x"));
}

test "setNeedAppearances writes to a direct or an indirect /AcroForm" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "<< /Fields [] >>", "null" }, .{ "4 0 R", "<< /Fields [] >>" } }) |case| {
        const bytes = try tests.buildFile(arena.allocator(), &.{
            try std.fmt.allocPrint(arena.allocator(), "<< /Type /Catalog /Pages 2 0 R /AcroForm {s} >>", .{case[0]}),
            "<< /Type /Pages /Kids [3 0 R] >>",
            "<< /Type /Page >>",
            case[1],
        });
        var doc = try Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        var upd = try Update.init(testing.allocator, &doc);
        defer upd.deinit();
        try setNeedAppearances(&upd);
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try upd.write(testing.allocator, &out.writer);
        var doc2 = try Document.open(testing.allocator, out.written(), .{});
        defer doc2.deinit();
        const form = doc2.getDict(doc2.catalog().?, "AcroForm").?;
        try testing.expect(form.get("NeedAppearances").?.boolean);
        try testing.expect(form.has("Fields"));
    }
}

/// The first `x y Td` of an appearance stream.
fn firstTd(data: []const u8) ?[2]f64 {
    const at = std.mem.indexOf(u8, data, " Td") orelse return null;
    var it = std.mem.splitBackwardsScalar(u8, data[0..at], '\n');
    const line = it.first();
    var parts = std.mem.tokenizeScalar(u8, line, ' ');
    const x = std.fmt.parseFloat(f64, parts.next() orelse return null) catch return null;
    const y = std.fmt.parseFloat(f64, parts.next() orelse return null) catch return null;
    return .{ x, y };
}

test "text starts after the border and a margin of 2 points, and is clipped inside the border" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rect: pages.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 30 };
    const da: DefaultAppearance = .{ .font = helvetica, .size = 12 };
    const Case = struct { WidgetStyle, f64, []const u8 };
    for ([_]Case{
        // No border colour: the margin alone, and a clip inset of 1.
        .{ .{}, 2, "1.00 1.00 98.00 28.00 re W n" },
        .{ .{ .border_width = 4 }, 2, "1.00 1.00 98.00 28.00 re W n" },
        // A border of width 0 is none.
        .{ .{ .border = "0 G", .border_width = 0 }, 2, "1.00 1.00 98.00 28.00 re W n" },
        .{ .{ .border = "0 G", .border_width = 1 }, 3, "1.00 1.00 98.00 28.00 re W n" },
        .{ .{ .border = "0 G", .border_width = 4 }, 6, "4.00 4.00 92.00 22.00 re W n" },
        .{ .{ .border = "0 G", .border_width = 2.5, .border_style = .beveled }, 4.5, "2.50 2.50 95.00 25.00 re W n" },
    }) |c| {
        const ap = try textForm(a, rect, c[0], "A", .{}, da, .win_ansi);
        try testing.expect(std.mem.indexOf(u8, ap.data, c[2]) != null);
        const td = firstTd(ap.data).?;
        try testing.expectApproxEqAbs(c[1], td[0], 0.01);
    }
}

test "text on the right and in the middle keeps the same room from the border" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rect: pages.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 100, .y1 = 30 };
    const style: WidgetStyle = .{ .border = "0 G", .border_width = 4 };
    const left = (firstTd((try textForm(a, rect, style, "A", .{}, .{ .font = helvetica, .size = 12, .quad = 0 }, .win_ansi)).data)).?;
    const right = (firstTd((try textForm(a, rect, style, "A", .{}, .{ .font = helvetica, .size = 12, .quad = 2 }, .win_ansi)).data)).?;
    const middle = (firstTd((try textForm(a, rect, style, "A", .{}, .{ .font = helvetica, .size = 12, .quad = 1 }, .win_ansi)).data)).?;
    // "A" in Helvetica is 0.667 em: 8.004 points at 12.
    try testing.expectApproxEqAbs(@as(f64, 100 - 6 - 8.004), right[0], 0.02);
    try testing.expectApproxEqAbs(@as(f64, 45.998), middle[0], 0.02);
    try testing.expectApproxEqAbs(@as(f64, 6), left[0], 0.01);
    // A line wider than the box starts at the margin, not outside it.
    const wide = (firstTd((try textForm(a, rect, style, "AAAAAAAAAAAAAAAAAAAAAAAA", .{}, .{ .font = helvetica, .size = 12, .quad = 1 }, .win_ansi)).data)).?;
    try testing.expectApproxEqAbs(@as(f64, 6), wide[0], 0.01);
}

test "multi-line text starts 2 points below the top, whatever the border, and wraps inside it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rect: pages.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 60, .y1 = 40 };
    const da: DefaultAppearance = .{ .font = helvetica, .size = 10 };
    const plain = try textForm(a, rect, .{}, "ab cd ef gh ij kl mn", .{ .multiline = true }, da, .win_ansi);
    const thick = try textForm(a, rect, .{ .border = "0 G", .border_width = 6 }, "ab cd ef gh ij kl mn", .{ .multiline = true }, da, .win_ansi);
    // The first baseline is h - 2 - size = 28 both times.
    try testing.expectApproxEqAbs(@as(f64, 28), firstTd(plain.data).?[1], 0.01);
    try testing.expectApproxEqAbs(@as(f64, 28), firstTd(thick.data).?[1], 0.01);
    // The thick border leaves less width, so the text has more lines.
    try testing.expect(std.mem.count(u8, thick.data, " Td") > std.mem.count(u8, plain.data, " Td"));
}
