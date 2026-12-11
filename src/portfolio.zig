// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Portfolios (ISO 32000-1 12.3.5): how a file asks for its attachments to be
//! shown (decision 0027). The files themselves are listed by `attachments`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const attachments = @import("attachments.zig");
const document = @import("document.zig");
const object = @import("object.zig");
const write = @import("write.zig");

const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// Most columns, and most sort keys.
pub const max_fields = 256;
/// Most column values listed for all files together.
pub const max_values = 100_000;

pub const View = enum { details, tile, hidden };

/// What a column holds (table 157). The first three are the document's own
/// values (see `Entry`); the others are properties of the embedded file.
pub const Kind = enum { text, date, number, file_name, description, mod_date, creation_date, size, compressed_size };

pub const Column = struct {
    /// The schema's key, which sort keys and values refer to.
    key: []const u8,
    /// The heading (UTF-8).
    name: []const u8,
    kind: Kind,
    /// The position the file asks for, if it gives one.
    order: ?i64 = null,
    visible: bool = true,
    editable: bool = false,
};

pub const Sort = struct { key: []const u8, ascending: bool = true };

pub const Value = struct {
    /// The column's key.
    key: []const u8,
    /// As UTF-8; a number is written in decimal, and a prefix is put first.
    text: []const u8,
};

/// A file's own column values, from its collection item (7.11.6).
pub const Entry = struct {
    /// The key in the embedded files, as `attachments` names it.
    file: []const u8,
    values: []const Value,
};

pub const Portfolio = struct {
    view: View = .details,
    /// The key of the embedded file to show first, or empty.
    initial: []const u8 = "",
    /// In the order of `order`, those without one last.
    columns: []const Column = &.{},
    sort: []const Sort = &.{},
    entries: []const Entry = &.{},
};

/// The portfolio of `doc`, or null if it has no `Collection`. Allocated from
/// `a`.
pub fn read(a: Allocator, doc: *Document) Allocator.Error!?Portfolio {
    const before = doc.oom_events;
    const cat = doc.catalog() orelse return null;
    const collection = doc.getDict(cat, "Collection") orelse {
        try doc.checkMemory(before);
        return null;
    };
    var r: Reader = .{ .a = a, .doc = doc };
    var out: Portfolio = .{};
    if (doc.getName(collection, "View")) |v| {
        if (std.mem.eql(u8, v, "T")) out.view = .tile;
        if (std.mem.eql(u8, v, "H")) out.view = .hidden;
    }
    out.initial = try r.text(doc.get(collection, "D"));
    if (doc.getDict(collection, "Schema")) |schema| out.columns = try r.columns(schema);
    if (doc.getDict(collection, "Sort")) |sort| out.sort = try r.sort(sort);
    out.entries = try r.entries(out.columns);
    try doc.checkMemory(before);
    return out;
}

const Reader = struct {
    a: Allocator,
    doc: *Document,
    /// What is left for the text read.
    left: usize = 4 << 20,

    fn text(self: *Reader, o: ?Object) Allocator.Error![]const u8 {
        const v = o orelse return "";
        return switch (self.doc.resolve(v)) {
            .string => |s| write.listedText(self.a, s, &self.left),
            .name => |n| self.name(n),
            else => "",
        };
    }

    fn name(self: *Reader, n: []const u8) Allocator.Error![]const u8 {
        if (n.len > 255 or n.len > self.left or !std.unicode.utf8ValidateSlice(n)) return "";
        self.left -= n.len;
        return self.a.dupe(u8, n);
    }

    fn flag(self: *Reader, d: Dict, key: []const u8, default: bool) bool {
        const v = self.doc.get(d, key) orelse return default;
        return if (v == .boolean) v.boolean else default;
    }

    fn columns(self: *Reader, schema: Dict) Allocator.Error![]const Column {
        const kinds = [_]struct { []const u8, Kind }{
            .{ "S", .text },                         .{ "D", .date },
            .{ "N", .number },                       .{ "F", .file_name },
            .{ "Desc", .description },               .{ "ModDate", .mod_date },
            .{ "CreationDate", .creation_date },     .{ "Size", .size },
            .{ "CompressedSize", .compressed_size },
        };
        var out: std.ArrayList(Column) = .empty;
        for (schema.entries) |e| {
            if (out.items.len >= max_fields) break;
            const d = self.doc.resolve(e.value).asDict() orelse continue;
            const subtype = self.doc.getName(d, "Subtype") orelse continue;
            const kind = for (kinds) |k| {
                if (std.mem.eql(u8, subtype, k[0])) break k[1];
            } else continue;
            const key = try self.name(e.key);
            if (key.len == 0) continue;
            try out.append(self.a, .{
                .key = key,
                .name = try self.text(d.get("N")),
                .kind = kind,
                .order = self.doc.getInt(d, "O"),
                .visible = self.flag(d, "V", true),
                .editable = self.flag(d, "E", false),
            });
        }
        std.mem.sort(Column, out.items, {}, before);
        return out.items;
    }

    fn before(_: void, x: Column, y: Column) bool {
        const a = x.order orelse return false;
        const b = y.order orelse return true;
        return a < b;
    }

    /// `S` is a key or an array of them, `A` a flag or an array of flags.
    fn sort(self: *Reader, d: Dict) Allocator.Error![]const Sort {
        var out: std.ArrayList(Sort) = .empty;
        const keys = self.doc.get(d, "S") orelse return out.items;
        const ascending = self.doc.get(d, "A") orelse Object{ .boolean = true };
        const n = if (keys == .array) @min(keys.array.len, max_fields) else 1;
        for (0..n) |i| {
            const key = try self.text(if (keys == .array) keys.array[i] else keys);
            if (key.len == 0) continue;
            const flag_at: Object = if (ascending != .array) ascending else if (i < ascending.array.len) self.doc.resolve(ascending.array[i]) else .{ .boolean = true };
            try out.append(self.a, .{ .key = key, .ascending = flag_at != .boolean or flag_at.boolean });
        }
        return out.items;
    }

    fn entries(self: *Reader, cols: []const Column) Allocator.Error![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        var values_left: usize = max_values;
        for (try attachments.entries(self.a, self.doc, &self.left)) |file| {
            const spec = self.doc.resolve(file.value).asDict() orelse continue;
            const item = self.doc.getDict(spec, "CI") orelse continue;
            var values: std.ArrayList(Value) = .empty;
            for (cols) |c| {
                if (values_left == 0) break;
                const raw = self.doc.get(item, c.key) orelse continue;
                const shown = try self.value(raw);
                if (shown.len == 0) continue;
                values_left -= 1;
                try values.append(self.a, .{ .key = c.key, .text = shown });
            }
            if (values.items.len > 0) try out.append(self.a, .{ .file = file.key, .values = values.items });
        }
        return out.items;
    }

    /// A collection item's value, or its subitem of a value and a prefix.
    fn value(self: *Reader, o: Object) Allocator.Error![]const u8 {
        var prefix: []const u8 = "";
        var v = o;
        if (v == .dict) {
            prefix = try self.text(v.dict.get("P"));
            v = self.doc.get(v.dict, "D") orelse return prefix;
        }
        const body = switch (v) {
            .string => |s| try write.listedText(self.a, s, &self.left),
            .integer => |n| try std.fmt.allocPrint(self.a, "{d}", .{n}),
            .real => |n| if (std.math.isFinite(n) and @abs(n) < 1e18) try std.fmt.allocPrint(self.a, "{d}", .{n}) else "",
            else => "",
        };
        return if (prefix.len == 0) body else std.mem.concat(self.a, u8, &.{ prefix, body });
    }
};
