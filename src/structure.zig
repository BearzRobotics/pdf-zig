// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The logical structure of a tagged PDF (ISO 32000-1:2008, 14.7 and 14.8;
//! decision 0030).
//!
//! `read` gives the structure tree of a document: elements with their types,
//! text properties and attributes, and in order their children, which are
//! elements or marked content of pages (found in a page's display list by
//! `Text.mcid`) or objects (annotations and XObjects). Reading is bounded:
//! each element is visited once, nesting stops at `max_depth`, the tree at
//! `max_elements`; what is left out is reported in `Tree.truncated`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const write = @import("write.zig");
const display = @import("display.zig");

const Object = object.Object;
const Dict = object.Dict;
const Document = document.Document;

pub const max_depth = 64;
pub const max_elements = 200_000;
pub const max_kids = 100_000;
/// Longest text property kept, in bytes of the file's string.
const max_text = 1 << 16;
/// How far `/RoleMap` is followed from a type.
const max_role_steps = 8;

/// Marked content of a page.
pub const Content = struct {
    /// The page, by index, if the structure says which and it is in the list.
    page: ?usize,
    mcid: u32,
    /// The form XObject (object number) whose stream holds it, 0 for the page's own.
    stream: u32,
};

/// An annotation or XObject that is part of the structure.
pub const Referenced = struct {
    num: u32,
    page: ?usize,
};

pub const Kid = union(enum) {
    element: *Element,
    content: Content,
    object: Referenced,
};

pub const Element = struct {
    /// The type as written (`/S`).
    kind: []const u8,
    /// The standard type it stands for after `/RoleMap`, or `kind` if it is one
    /// or the map does not lead to one.
    standard: []const u8,
    /// Object number, 0 for a dictionary inside another.
    num: u32 = 0,
    id: []const u8 = "",
    title: []const u8 = "",
    /// UTF-8, like the other texts; `lang` as written (a language tag).
    lang: []const u8 = "",
    alt: []const u8 = "",
    actual_text: []const u8 = "",
    expansion: []const u8 = "",
    /// The page of `/Pg`, or of the nearest element above that has one.
    page: ?usize = null,
    /// The attribute dictionaries (`/A`, then those of its classes `/C` from
    /// the class map), in the order of the file.
    attributes: []const Dict = &.{},
    parent: ?*const Element = null,
    kids: []const Kid = &.{},

    /// The first of the attribute dictionaries of `owner` (such as `Layout`,
    /// `List`, `Table`) that has `key`.
    pub fn attribute(self: *const Element, doc: *Document, owner: []const u8, key: []const u8) ?Object {
        for (self.attributes) |d| {
            if (!std.mem.eql(u8, doc.getName(d, "O") orelse "", owner)) continue;
            if (doc.get(d, key)) |v| return v;
        }
        return null;
    }
};

pub const Tree = struct {
    /// The structure tree root, as an element of type `StructTreeRoot`.
    root: *Element,
    /// `/MarkInfo`: `/Marked`, `/Suspects` and `/UserProperties`.
    marked: bool,
    suspects: bool,
    user_properties: bool,
    /// Elements read.
    count: usize,
    /// Some elements were left out: past a limit.
    truncated: bool,
};

/// The standard structure types (14.8.4 and those PDF 2.0 adds).
const standard_types = [_][]const u8{
    "Document", "Part",  "Art",   "Sect",   "Div",   "BlockQuote", "Caption",          "TOC",     "TOCI",  "Index", "NonStruct", "Private",
    "P",        "H",     "H1",    "H2",     "H3",    "H4",         "H5",               "H6",      "L",     "LI",    "Lbl",       "LBody",
    "Table",    "TR",    "TH",    "TD",     "THead", "TBody",      "TFoot",            "Span",    "Quote", "Note",  "Reference", "BibEntry",
    "Code",     "Link",  "Annot", "Ruby",   "RB",    "RT",         "RP",               "Warichu", "WT",    "WP",    "Figure",    "Formula",
    "Form",     "Aside", "Title", "FENote", "Sub",   "Artifact",   "DocumentFragment",
};

pub fn isStandard(kind: []const u8) bool {
    for (standard_types) |t| if (std.mem.eql(u8, t, kind)) return true;
    return false;
}

const State = struct {
    a: Allocator,
    doc: *Document,
    role_map: ?Dict,
    class_map: ?Dict,
    page_of: std.AutoHashMapUnmanaged(u32, usize),
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,
    count: usize = 0,
    truncated: bool = false,
};

/// Whether the catalog's `/MarkInfo` says the file is tagged: `/Marked true`.
pub fn isTagged(doc: *Document) bool {
    const cat = doc.catalog() orelse return false;
    const info = doc.getDict(cat, "MarkInfo") orelse return false;
    return flag(doc, info, "Marked");
}

fn flag(doc: *Document, d: Dict, key: []const u8) bool {
    const v = doc.get(d, key) orelse return false;
    return v == .boolean and v.boolean;
}

/// The structure tree of `doc`, from `a` (use an arena), or null if the file
/// has none.
pub fn read(a: Allocator, doc: *Document, list: pages.PageList) Allocator.Error!?Tree {
    const cat = doc.catalog() orelse return null;
    const root_dict = doc.getDict(cat, "StructTreeRoot") orelse return null;
    var st: State = .{
        .a = a,
        .doc = doc,
        .role_map = doc.getDict(root_dict, "RoleMap"),
        .class_map = doc.getDict(root_dict, "ClassMap"),
        .page_of = .empty,
    };
    defer st.page_of.deinit(a);
    defer st.seen.deinit(a);
    for (list.entries, 0..) |e, i| {
        const gop = try st.page_of.getOrPut(a, e.num);
        if (!gop.found_existing) gop.value_ptr.* = i;
    }
    const root = try a.create(Element);
    root.* = .{ .kind = "StructTreeRoot", .standard = "StructTreeRoot" };
    var top: std.ArrayList(Kid) = .empty;
    if (root_dict.get("K")) |k| try kids(&st, &top, k, root, 0);
    root.kids = try top.toOwnedSlice(a);
    const info = doc.getDict(cat, "MarkInfo");
    return .{
        .root = root,
        .marked = if (info) |i| flag(doc, i, "Marked") else false,
        .suspects = if (info) |i| flag(doc, i, "Suspects") else false,
        .user_properties = if (info) |i| flag(doc, i, "UserProperties") else false,
        .count = st.count,
        .truncated = st.truncated,
    };
}

fn pageOf(st: *State, raw: ?Object) ?usize {
    const r = raw orelse return null;
    if (r != .ref) return null;
    return st.page_of.get(r.ref.num);
}

fn textOf(st: *State, d: Dict, key: []const u8) Allocator.Error![]const u8 {
    const v = st.doc.get(d, key) orelse return "";
    if (v != .string or v.string.len > max_text) return "";
    return write.textToUtf8(st.a, v.string);
}

fn name(st: *State, d: Dict, key: []const u8) []const u8 {
    return st.doc.getName(d, key) orelse "";
}

/// The standard type that `kind` stands for.
fn standardOf(st: *State, kind: []const u8) []const u8 {
    var at = kind;
    var steps: usize = 0;
    while (steps < max_role_steps and !isStandard(at)) : (steps += 1) {
        const map = st.role_map orelse return kind;
        const next = st.doc.getName(map, at) orelse return kind;
        at = next;
    }
    return if (isStandard(at)) at else kind;
}

/// The children given by `k` (a child or an array of them) of `parent`.
fn kids(st: *State, out: *std.ArrayList(Kid), k: Object, parent: *Element, depth: usize) Allocator.Error!void {
    const resolved = st.doc.resolve(k);
    if (resolved == .array) {
        for (resolved.array) |item| {
            if (out.items.len >= max_kids) {
                st.truncated = true;
                return;
            }
            try kid(st, out, item, parent, depth);
        }
    } else try kid(st, out, k, parent, depth);
}

fn kid(st: *State, out: *std.ArrayList(Kid), k: Object, parent: *Element, depth: usize) Allocator.Error!void {
    const v = st.doc.resolve(k);
    switch (v) {
        .integer => |n| {
            if (n >= 0 and n <= std.math.maxInt(u32)) try out.append(st.a, .{ .content = .{ .page = parent.page, .mcid = @intCast(n), .stream = 0 } });
        },
        .dict => |d| {
            const kind = name(st, d, "Type");
            if (std.mem.eql(u8, kind, "MCR")) {
                const n = st.doc.getInt(d, "MCID") orelse return;
                if (n < 0 or n > std.math.maxInt(u32)) return;
                const stm = d.get("Stm");
                try out.append(st.a, .{ .content = .{
                    .page = pageOf(st, d.get("Pg")) orelse parent.page,
                    .mcid = @intCast(n),
                    .stream = if (stm) |s| (if (s == .ref) s.ref.num else 0) else 0,
                } });
            } else if (std.mem.eql(u8, kind, "OBJR")) {
                const o = d.get("Obj") orelse return;
                if (o != .ref) return;
                try out.append(st.a, .{ .object = .{ .num = o.ref.num, .page = pageOf(st, d.get("Pg")) orelse parent.page } });
            } else {
                // An element has a type: a dictionary without one is not part of the tree.
                if (name(st, d, "S").len == 0) return;
                if (depth >= max_depth or st.count >= max_elements) {
                    st.truncated = true;
                    return;
                }
                // Each element once: a loop through `/K` ends here.
                var num: u32 = 0;
                if (k == .ref) {
                    num = k.ref.num;
                    const gop = try st.seen.getOrPut(st.a, num);
                    if (gop.found_existing) return;
                }
                st.count += 1;
                const e = try element(st, d, num, parent, depth);
                try out.append(st.a, .{ .element = e });
            }
        },
        else => {},
    }
}

fn element(st: *State, d: Dict, num: u32, parent: *Element, depth: usize) Allocator.Error!*Element {
    const written = name(st, d, "S");
    const e = try st.a.create(Element);
    e.* = .{
        .kind = try st.a.dupe(u8, written),
        .standard = "",
        .num = num,
        .id = try textOf(st, d, "ID"),
        .title = try textOf(st, d, "T"),
        .lang = try textOf(st, d, "Lang"),
        .alt = try textOf(st, d, "Alt"),
        .actual_text = try textOf(st, d, "ActualText"),
        .expansion = try textOf(st, d, "E"),
        .page = pageOf(st, d.get("Pg")) orelse parent.page,
        .parent = parent,
    };
    e.standard = standardOf(st, e.kind);
    e.attributes = try attributes(st, d);
    var out: std.ArrayList(Kid) = .empty;
    if (d.get("K")) |k| try kids(st, &out, k, e, depth + 1);
    e.kids = try out.toOwnedSlice(st.a);
    return e;
}

/// `/A` and the classes of `/C`.
fn attributes(st: *State, d: Dict) Allocator.Error![]const Dict {
    var out: std.ArrayList(Dict) = .empty;
    if (d.get("A")) |a| try collect(st, &out, a);
    if (st.class_map) |map| if (d.get("C")) |c| {
        const r = st.doc.resolve(c);
        switch (r) {
            .name => |n| if (map.get(n)) |v| try collect(st, &out, v),
            .array => |arr| for (arr) |item| {
                if (st.doc.resolve(item).asName()) |n| if (map.get(n)) |v| try collect(st, &out, v);
            },
            else => {},
        }
    };
    return out.toOwnedSlice(st.a);
}

fn collect(st: *State, out: *std.ArrayList(Dict), o: Object) Allocator.Error!void {
    const r = st.doc.resolve(o);
    switch (r) {
        .dict => |d| try out.append(st.a, d),
        // Revision numbers follow the dictionaries of an array.
        .array => |arr| for (arr) |item| {
            if (out.items.len >= 64) return;
            if (st.doc.resolve(item).asDict()) |d| try out.append(st.a, d);
        },
        else => {},
    }
}

// -- Reading order --------------------------------------------------------------

/// One thing to read, in order.
pub const Piece = union(enum) {
    /// A text run of the page's display list (a command index), read under
    /// the element whose marked content it is.
    run: struct { element: *const Element, command: usize },
    /// What an element with `/Alt` stands for, where it holds no text: a figure.
    alt: *const Element,
    /// An element's `/ActualText`, in place of what is under it.
    actual: *const Element,
};

pub const Reading = struct {
    pieces: []const Piece,
    /// Text runs of the page that are neither artifacts nor reached from the
    /// tree: the tags are partial when this is not 0.
    uncovered: usize,
};

fn runsOf(runs: *const std.AutoHashMapUnmanaged(u64, std.ArrayList(usize)), owner: u32, mcid: u32) []const usize {
    const key = @as(u64, owner) << 32 | mcid;
    return if (runs.getPtr(key)) |l| l.items else &.{};
}

/// The text runs of page `page` of `tree` in reading order, from the page's
/// display list `list`.
pub fn order(a: Allocator, tree: Tree, page: usize, list: *const display.DisplayList) Allocator.Error!Reading {
    var runs: std.AutoHashMapUnmanaged(u64, std.ArrayList(usize)) = .empty;
    defer {
        var it = runs.valueIterator();
        while (it.next()) |l| l.deinit(a);
        runs.deinit(a);
    }
    var total: usize = 0;
    for (list.commands, 0..) |c, i| {
        if (c != .text) continue;
        const t = c.text;
        if (t.artifact or !hasText(t)) continue;
        total += 1;
        if (t.mcid < 0) continue;
        const gop = try runs.getOrPut(a, @as(u64, t.owner) << 32 | @as(u32, @intCast(t.mcid)));
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, i);
    }
    var walk: Walk = .{ .a = a, .page = page, .runs = &runs };
    try walk.element(tree.root, 0);
    return .{ .pieces = try walk.out.toOwnedSlice(a), .uncovered = total -| walk.reached };
}

fn hasText(t: display.Text) bool {
    for (t.glyphs) |g| if (g.meaning().len > 0) return true;
    return false;
}

const Walk = struct {
    a: Allocator,
    page: usize,
    runs: *const std.AutoHashMapUnmanaged(u64, std.ArrayList(usize)),
    out: std.ArrayList(Piece) = .empty,
    /// Runs given so far; each run once, whichever element asks.
    reached: usize = 0,
    given: std.AutoHashMapUnmanaged(usize, void) = .empty,

    /// Gives the pieces of `e`: false if it had none on this page.
    fn element(self: *Walk, e: *const Element, depth: usize) Allocator.Error!void {
        if (depth > max_depth + 1) return;
        const before = self.out.items.len;
        const reached_before = self.reached;
        // An `ActualText` stands for all that is under it on this page.
        if (e.actual_text.len > 0 and self.touches(e, 0)) {
            try self.out.append(self.a, .{ .actual = e });
            try self.consume(e, 0);
            return;
        }
        for (e.kids) |k| switch (k) {
            .element => |child| try self.element(child, depth + 1),
            .content => |c| {
                if (c.page == null or c.page.? != self.page) continue;
                for (runsOf(self.runs, c.stream, c.mcid)) |command| {
                    const gop = try self.given.getOrPut(self.a, command);
                    if (gop.found_existing) continue;
                    self.reached += 1;
                    try self.out.append(self.a, .{ .run = .{ .element = e, .command = command } });
                }
            },
            .object => {},
        };
        // A figure that gave no text of its own is read through its description.
        if (e.alt.len > 0 and self.out.items.len == before and self.reached == reached_before and self.touches(e, 0)) {
            try self.out.append(self.a, .{ .alt = e });
        }
    }

    /// Whether `e` holds content of this page.
    fn touches(self: *Walk, e: *const Element, depth: usize) bool {
        if (depth > max_depth + 1) return false;
        for (e.kids) |k| switch (k) {
            .element => |child| if (self.touches(child, depth + 1)) return true,
            .content => |c| if (c.page != null and c.page.? == self.page) return true,
            .object => |o| if (o.page != null and o.page.? == self.page) return true,
        };
        return false;
    }

    /// Counts the runs under `e` as reached, without giving them.
    fn consume(self: *Walk, e: *const Element, depth: usize) Allocator.Error!void {
        if (depth > max_depth + 1) return;
        for (e.kids) |k| switch (k) {
            .element => |child| try self.consume(child, depth + 1),
            .content => |c| {
                if (c.page == null or c.page.? != self.page) continue;
                for (runsOf(self.runs, c.stream, c.mcid)) |command| {
                    const gop = try self.given.getOrPut(self.a, command);
                    if (!gop.found_existing) self.reached += 1;
                }
            },
            .object => {},
        };
    }
};

/// Standard types that start a new block of text.
fn isBlock(kind: []const u8) bool {
    for ([_][]const u8{
        "P",       "H",          "H1",  "H2",   "H3",   "H4",     "H5",    "H6",       "L",      "LI",      "Table", "TR",    "TH",    "TD", "THead", "TBody", "TFoot",
        "Caption", "BlockQuote", "TOC", "TOCI", "Note", "FENote", "Index", "BibEntry", "Figure", "Formula", "Form",  "Title", "Aside",
    }) |t| if (std.mem.eql(u8, t, kind)) return true;
    return false;
}

fn isCell(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "TD") or std.mem.eql(u8, kind, "TH");
}

/// The nearest element at or above `e` for which `pred` holds.
fn above(e: ?*const Element, pred: *const fn ([]const u8) bool) ?*const Element {
    var at = e;
    while (at) |x| : (at = x.parent) if (pred(x.standard)) return x;
    return null;
}

fn elementOf(p: Piece) *const Element {
    return switch (p) {
        .run => |r| r.element,
        .alt => |e| e,
        .actual => |e| e,
    };
}

/// The page's text in the tagged order: one line for each block (a paragraph,
/// a heading, a list item, a table row's cells joined by tabs), an element's
/// `/ActualText` where it has one, a figure's `/Alt` where it has no text.
pub fn text(a: Allocator, reading: Reading, list: *const display.DisplayList) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var previous: ?Piece = null;
    var previous_end: ?[2]f64 = null;
    for (reading.pieces) |piece| {
        const start = out.items.len;
        var origin: ?[2]f64 = null;
        var end: ?[2]f64 = null;
        var size: f64 = 0;
        switch (piece) {
            .run => |r| {
                const t = list.commands[r.command].text;
                for (t.glyphs) |g| try out.appendSlice(a, g.meaning());
                const m = t.tm.mul(t.ctm);
                size = t.size * @abs(m.d);
                if (!t.vertical and t.glyphs.len > 0) {
                    const last = t.glyphs[t.glyphs.len - 1];
                    const span = last.x + last.advance * t.size * t.h_scale;
                    origin = .{ m.e, m.f };
                    end = .{ m.a * span + m.e, m.b * span + m.f };
                }
            },
            .alt => |e| try out.appendSlice(a, e.alt),
            .actual => |e| try out.appendSlice(a, e.actual_text),
        }
        if (out.items.len == start) continue;
        if (previous) |prev| {
            var separator = separate(prev, piece, previous_end, origin, size);
            // Not twice: the text already has the space.
            if (std.mem.eql(u8, separator, " ") and start > 0 and (std.ascii.isWhitespace(out.items[start - 1]) or std.ascii.isWhitespace(out.items[start]))) separator = "";
            if (separator.len > 0) try out.insertSlice(a, start, separator);
        }
        previous = piece;
        previous_end = end;
    }
    if (out.items.len > 0) try out.append(a, '\n');
    return out.toOwnedSlice(a);
}

/// What goes between two pieces: a break between blocks, a tab between table
/// cells, a space between runs of a block unless they run together.
fn separate(prev: Piece, next: Piece, previous_end: ?[2]f64, origin: ?[2]f64, size: f64) []const u8 {
    const block_a = above(elementOf(prev), isBlock);
    const block_b = above(elementOf(next), isBlock);
    if (block_a != block_b or prev != .run or next != .run) {
        const cell_a = above(elementOf(prev), isCell);
        const cell_b = above(elementOf(next), isCell);
        if (cell_a != null and cell_b != null and cell_a != cell_b and cell_a.?.parent == cell_b.?.parent) return "\t";
        return "\n";
    }
    // The same block: as the glyphs follow one another on the line.
    if (previous_end) |pe| if (origin) |o| {
        if (@abs(o[1] - pe[1]) < 0.3 * size and @abs(o[0] - pe[0]) < 0.2 * size) return "";
    };
    return " ";
}
