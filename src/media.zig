// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The sound, video and 3D content of a page (ISO 32000-1 chapter 13, rich
//! media as in ISO 32000-2 13.7): `list` finds the annotations that hold it,
//! `extract` gives the bytes of one of their streams (decision 0027).
//!
//! **pdf-zig plays and draws none of it, and opens and fetches nothing.** The
//! data is whatever the file says it is: a content type, a name and a sampling
//! rate are the document's claims. A name given for a file that is not embedded
//! is text, not a path to follow.

const std = @import("std");
const Allocator = std.mem.Allocator;
const attachments = @import("attachments.zig");
const document = @import("document.zig");
const object = @import("object.zig");
const pages = @import("pages.zig");
const write = @import("write.zig");

const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// Most media annotations listed for a page.
pub const max_media = 1000;
/// Most streams and names listed for one annotation.
pub const max_items = 256;
/// Most actions and renditions looked at for one screen annotation.
const max_nodes = 1000;
const max_depth = 16;

pub const Kind = enum { sound, movie, screen, three_d, rich_media };

/// One piece of content: embedded (`stream`) or only named (`external`).
pub const Item = struct {
    /// The clip's, file's or asset's name (UTF-8), or empty.
    name: []const u8 = "",
    /// The content type the file claims, or empty.
    mime: []const u8 = "",
    /// For `extract`.
    stream: ?object.Stream = null,
    /// A file name or address that is not embedded.
    external: []const u8 = "",
};

/// How the samples of a sound are stored (table 294). Values the file gives
/// that cannot be are replaced by the default.
pub const Sound = struct {
    rate: f64,
    channels: u32 = 1,
    bits: u32 = 8,
    /// `Raw`, `Signed`, `muLaw` or `ALaw`, or what else the file says.
    encoding: []const u8 = "Raw",
    /// A further compression named by the file (`CO`), or empty.
    compression: []const u8 = "",
};

/// The movie dictionary and how it is to be started (tables 295 to 297).
pub const Movie = struct {
    aspect: ?[2]f64 = null,
    /// Clockwise, in degrees.
    rotate: i32 = 0,
    /// The poster image, or null with `poster_from_movie` for its first frame.
    poster: ?object.Stream = null,
    poster_from_movie: bool = false,
    controls: bool = false,
    /// `Once`, `Open`, `Repeat` or `Palindrome`.
    mode: []const u8 = "Once",
    rate: f64 = 1,
    volume: f64 = 1,
};

pub const Media = struct {
    /// The annotation's object number (0 if it is a direct object).
    num: u32,
    /// In page space (y up).
    rect: pages.Rect,
    kind: Kind,
    /// `/T`, else `/Contents`, as UTF-8.
    title: []const u8 = "",
    items: []const Item = &.{},
    sound: ?Sound = null,
    movie: ?Movie = null,
    /// 3D: the default view's name, or empty.
    view: []const u8 = "",
    /// Rich media: each configuration's type (`3D`, `Sound`, `Video`, `Flash`).
    configurations: []const []const u8 = &.{},
};

fn same(x: Item, y: Item) bool {
    const eql = std.mem.eql;
    if (!eql(u8, x.name, y.name) or !eql(u8, x.mime, y.mime) or !eql(u8, x.external, y.external)) return false;
    const a = x.stream orelse return y.stream == null;
    const b = y.stream orelse return false;
    return a.data.ptr == b.data.ptr and a.data.len == b.data.len;
}

const List = struct {
    a: Allocator,
    doc: *Document,
    /// What is left for the text of names.
    left: usize = 1 << 20,
    items: std.ArrayList(Item) = .empty,
    visited: usize = 0,
    /// The rendition objects already walked: a selector may list itself.
    renditions: std.ArrayList(u32) = .empty,

    fn add(self: *List, item: Item) Allocator.Error!void {
        if (self.items.items.len >= max_items) return;
        // A rendition may be reached twice.
        for (self.items.items) |have| if (same(have, item)) return;
        try self.items.append(self.a, item);
    }

    fn text(self: *List, o: ?Object) Allocator.Error![]const u8 {
        const v = o orelse return "";
        return switch (self.doc.resolve(v)) {
            .string => |s| write.listedText(self.a, s, &self.left),
            .name => |n| self.name(n),
            else => "",
        };
    }

    fn name(self: *List, n: []const u8) Allocator.Error![]const u8 {
        if (n.len > 255 or n.len > self.left or !std.unicode.utf8ValidateSlice(n)) return "";
        self.left -= n.len;
        return self.a.dupe(u8, n);
    }

    /// A file specification (7.11) or a stream, as an item.
    fn file(self: *List, o: Object, label: []const u8, mime: []const u8) Allocator.Error!void {
        const v = self.doc.resolve(o);
        var item: Item = .{ .name = label, .mime = mime };
        switch (v) {
            .stream => |s| {
                // A stream whose data is in another file.
                if (s.dict.get("F")) |outside| item.external = try self.fileName(outside) else item.stream = s;
                if (item.mime.len == 0) item.mime = try self.name(self.doc.getName(s.dict, "Subtype") orelse "");
            },
            .string => item.external = try self.text(v),
            .dict => |d| {
                if (item.name.len == 0) item.name = try self.fileName(v);
                if (attachments.embeddedStream(self.doc, d)) |s| {
                    item.stream = s;
                    if (item.mime.len == 0) item.mime = try self.name(self.doc.getName(s.dict, "Subtype") orelse "");
                } else item.external = try self.fileName(v);
            },
            else => return,
        }
        if (item.stream == null and item.external.len == 0) return;
        try self.add(item);
    }

    fn fileName(self: *List, o: Object) Allocator.Error![]const u8 {
        const v = self.doc.resolve(o);
        const d = v.asDict() orelse return self.text(v);
        for ([_][]const u8{ "UF", "F" }) |key| {
            const s = try self.text(d.get(key));
            if (s.len > 0) return s;
        }
        return "";
    }

    fn number(self: *List, d: Dict, key: []const u8, default: f64) f64 {
        const v = self.doc.getNum(d, key) orelse return default;
        return if (std.math.isFinite(v)) v else default;
    }

    fn count(self: *List, d: Dict, key: []const u8, default: u32, most: u32) u32 {
        const v = self.doc.getInt(d, key) orelse return default;
        return if (v >= 1 and v <= most) @intCast(v) else default;
    }

    fn sound(self: *List, o: Object, m: *Media) Allocator.Error!void {
        const v = self.doc.resolve(o);
        if (v != .stream) return;
        const d = v.stream.dict;
        const encoding = try self.name(self.doc.getName(d, "E") orelse "");
        const rate = self.number(d, "R", 0);
        m.sound = .{
            .rate = if (rate > 0) rate else 0,
            .channels = self.count(d, "C", 1, 64),
            .bits = self.count(d, "B", 8, 64),
            .encoding = if (encoding.len > 0) encoding else "Raw",
            .compression = try self.name(self.doc.getName(d, "CO") orelse ""),
        };
        try self.file(v, "", "");
    }

    fn movie(self: *List, annot: Dict, m: *Media) Allocator.Error!void {
        const d = self.doc.getDict(annot, "Movie") orelse return;
        var out: Movie = .{};
        if (self.doc.getArray(d, "Aspect")) |pair| if (pair.len == 2) {
            const w = self.doc.resolve(pair[0]).asNum() orelse 0;
            const h = self.doc.resolve(pair[1]).asNum() orelse 0;
            if (w > 0 and h > 0 and std.math.isFinite(w) and std.math.isFinite(h)) out.aspect = .{ w, h };
        };
        if (self.doc.getInt(d, "Rotate")) |r| if (@mod(r, 90) == 0) {
            out.rotate = @intCast(@mod(r, 360));
        };
        if (self.doc.get(d, "Poster")) |p| switch (p) {
            .stream => |s| out.poster = s,
            .boolean => |b| out.poster_from_movie = b,
            else => {},
        };
        if (self.doc.getDict(annot, "A")) |start| {
            if (self.doc.get(start, "ShowControls")) |v| out.controls = v == .boolean and v.boolean;
            const mode = try self.name(self.doc.getName(start, "Mode") orelse "");
            if (mode.len > 0) out.mode = mode;
            out.rate = self.number(start, "Rate", 1);
            out.volume = std.math.clamp(self.number(start, "Volume", 1), -1, 1);
        }
        m.movie = out;
        if (d.get("F")) |f| try self.file(f, "", "");
    }

    /// The renditions of the rendition actions in `action` and what follows it.
    fn actions(self: *List, action: Object, depth: usize) Allocator.Error!void {
        self.visited += 1;
        if (depth > max_depth or self.visited > max_nodes) return;
        const v = self.doc.resolve(action);
        if (v == .array) {
            for (v.array) |next| {
                if (self.visited > max_nodes) return;
                try self.actions(next, depth + 1);
            }
            return;
        }
        const d = v.asDict() orelse return;
        if (std.mem.eql(u8, self.doc.getName(d, "S") orelse "", "Rendition")) {
            if (d.get("R")) |r| try self.rendition(r, depth + 1);
        }
        if (d.get("Next")) |next| try self.actions(next, depth + 1);
    }

    /// A media rendition, or a selector of several (13.2.3).
    fn rendition(self: *List, o: Object, depth: usize) Allocator.Error!void {
        self.visited += 1;
        if (depth > max_depth or self.visited > max_nodes) return;
        if (o == .ref) {
            if (std.mem.indexOfScalar(u32, self.renditions.items, o.ref.num) != null) return;
            try self.renditions.append(self.a, o.ref.num);
        }
        const d = self.doc.resolve(o).asDict() orelse return;
        const kind = self.doc.getName(d, "S") orelse return;
        if (std.mem.eql(u8, kind, "SR")) {
            for (self.doc.getArray(d, "R") orelse &.{}) |next| {
                if (self.visited > max_nodes) return;
                try self.rendition(next, depth + 1);
            }
        } else if (std.mem.eql(u8, kind, "MR")) {
            const label = try self.text(d.get("N"));
            if (d.get("C")) |c| try self.clip(c, label, depth + 1);
        }
    }

    /// A media clip: its data, or a section of another clip (13.2.4).
    fn clip(self: *List, o: Object, label: []const u8, depth: usize) Allocator.Error!void {
        self.visited += 1;
        if (depth > max_depth or self.visited > max_nodes) return;
        const d = self.doc.resolve(o).asDict() orelse return;
        const data = d.get("D") orelse return;
        const kind = self.doc.getName(d, "S") orelse return;
        if (std.mem.eql(u8, kind, "MCS")) return self.clip(data, label, depth + 1);
        if (!std.mem.eql(u8, kind, "MCD")) return;
        const own = try self.text(d.get("N"));
        // A content type is a string here.
        const mime = try self.text(d.get("CT"));
        try self.file(data, if (own.len > 0) own else label, mime);
    }

    fn threeD(self: *List, annot: Dict, m: *Media) Allocator.Error!void {
        var v = self.doc.get(annot, "3DD") orelse return;
        // A reference dictionary lets several annotations share one stream.
        if (v == .dict) v = self.doc.get(v.dict, "3DD") orelse return;
        if (v != .stream) return;
        const stream = v.stream;
        try self.file(v, "", "");
        m.view = try self.viewName(annot.get("3DV"), stream.dict);
    }

    /// The default view (13.6.2): the annotation's `3DV`, else the stream's `DV`.
    fn viewName(self: *List, chosen: ?Object, stream: Dict) Allocator.Error![]const u8 {
        const views = self.doc.getArray(stream, "VA") orelse &.{};
        var pick = self.doc.resolve(chosen orelse stream.get("DV") orelse .{ .integer = 0 });
        // `D` is the stream's default view.
        if (pick == .name and std.mem.eql(u8, pick.name, "D")) pick = self.doc.resolve(stream.get("DV") orelse .{ .integer = 0 });
        const view: ?Dict = switch (pick) {
            .dict => |d| d,
            .integer => |n| if (n >= 0 and n < views.len) self.doc.resolve(views[@intCast(n)]).asDict() else null,
            .name => |n| blk: {
                if (views.len == 0) break :blk null;
                if (std.mem.eql(u8, n, "F")) break :blk self.doc.resolve(views[0]).asDict();
                if (std.mem.eql(u8, n, "L")) break :blk self.doc.resolve(views[views.len - 1]).asDict();
                break :blk null;
            },
            .string => |s| return write.listedText(self.a, s, &self.left),
            else => null,
        };
        const d = view orelse return "";
        const external = try self.text(d.get("XN"));
        return if (external.len > 0) external else self.text(d.get("IN"));
    }

    fn richMedia(self: *List, annot: Dict, m: *Media) Allocator.Error!void {
        const content = self.doc.getDict(annot, "RichMediaContent") orelse return;
        if (self.doc.getDict(content, "Assets")) |root| {
            var found: std.ArrayList(attachments.Entry) = .empty;
            try attachments.treeEntries(self.a, self.doc, root, &found, &self.left);
            for (found.items) |e| {
                if (self.items.items.len >= max_items) break;
                try self.file(e.value, e.key, "");
            }
        }
        var kinds: std.ArrayList([]const u8) = .empty;
        for (self.doc.getArray(content, "Configurations") orelse &.{}) |item| {
            if (kinds.items.len >= max_items) break;
            const d = self.doc.resolve(item).asDict() orelse continue;
            try kinds.append(self.a, try self.name(self.doc.getName(d, "Subtype") orelse ""));
        }
        m.configurations = kinds.items;
    }
};

fn kindOf(subtype: []const u8) ?Kind {
    const kinds = [_]struct { []const u8, Kind }{
        .{ "Sound", .sound },
        .{ "Movie", .movie },
        .{ "Screen", .screen },
        .{ "3D", .three_d },
        .{ "RichMedia", .rich_media },
    };
    for (kinds) |k| if (std.mem.eql(u8, subtype, k[0])) return k[1];
    return null;
}

/// The media annotations of `page`, in the order of its `Annots`. Allocated
/// from `a`.
pub fn list(a: Allocator, doc: *Document, page: pages.Page) Allocator.Error![]const Media {
    const before = doc.oom_events;
    var out: std.ArrayList(Media) = .empty;
    var l: List = .{ .a = a, .doc = doc };
    for (doc.getArray(page.dict, "Annots") orelse &.{}) |entry| {
        if (out.items.len >= max_media) break;
        const annot = doc.resolve(entry).asDict() orelse continue;
        const kind = kindOf(doc.getName(annot, "Subtype") orelse "") orelse continue;
        const corners = doc.getArray(annot, "Rect") orelse continue;
        var m: Media = .{
            .num = if (entry == .ref) entry.ref.num else 0,
            .rect = pages.rectFrom(doc, corners) orelse continue,
            .kind = kind,
        };
        m.title = try l.text(annot.get("T"));
        if (m.title.len == 0) m.title = try l.text(annot.get("Contents"));
        l.items = .empty;
        l.visited = 0;
        l.renditions = .empty;
        switch (kind) {
            .sound => if (annot.get("Sound")) |s| try l.sound(s, &m),
            .movie => try l.movie(annot, &m),
            .screen => {
                if (annot.get("A")) |action| try l.actions(action, 0);
                if (doc.getDict(annot, "AA")) |aa| for (aa.entries) |e| try l.actions(e.value, 0);
            },
            .three_d => try l.threeD(annot, &m),
            .rich_media => try l.richMedia(annot, &m),
        }
        m.items = l.items.items;
        try out.append(a, m);
    }
    try doc.checkMemory(before);
    return out.items;
}

pub const ExtractError = attachments.ExtractError;

/// The bytes of a stream, decoded, allocated from `a`; more than `max_bytes`
/// is `error.TooLarge`. An item without a stream is `error.Undecodable`.
pub fn extract(a: Allocator, doc: *Document, item: Item, max_bytes: usize) ExtractError![]const u8 {
    const stream = item.stream orelse return error.Undecodable;
    const data = doc.streamDataIn(a, stream) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Undecodable,
    };
    if (data.len > max_bytes) return error.TooLarge;
    return data;
}

test {
    _ = @import("media_tests.zig");
}
