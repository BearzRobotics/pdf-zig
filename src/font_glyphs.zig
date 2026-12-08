// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The character of each glyph of an embedded font program, for text extraction from a
//! composite font that has no `/ToUnicode` (decision 0020). Read from the `cmap` table
//! backwards, then from the names of the `post` table or a CFF charset. The program is
//! untrusted: every read is bounds-checked and the work is bounded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const encoding = @import("encoding.zig");
const font_program = @import("font_program.zig");
const mac = @import("font_glyphs_mac.zig");

const max_glyphs = font_program.max_glyphs;
/// How many code points of `cmap` are looked at in all: all of Unicode, with a little for overlaps.
const max_steps = 0x110000 + 0x10000;

/// The text (UTF-8) of each glyph, by glyph number, "" where the program says none; or null if the
/// program is not one that can be read or says nothing at all. Memory comes from `a`.
pub fn unicodeOfGlyphs(a: Allocator, data: []const u8) Allocator.Error!?[]const []const u8 {
    if (data.len >= 4 and (std.mem.eql(u8, data[0..4], "\x00\x01\x00\x00") or std.mem.eql(u8, data[0..4], "true") or std.mem.eql(u8, data[0..4], "OTTO"))) {
        return sfnt(a, data);
    }
    // A bare CFF program: names only.
    if (data.len >= 4) {
        const names = (try font_program.cffNames(a, data)) orelse return null;
        const out = try a.alloc([]const u8, names.len);
        var seen = false;
        for (out, names) |*text, name| {
            text.* = try textOfName(a, name orelse "");
            if (text.len > 0) seen = true;
        }
        return if (seen) out else null;
    }
    return null;
}

fn u16At(d: []const u8, at: usize) ?u16 {
    if (at > d.len or d.len - at < 2) return null;
    return std.mem.readInt(u16, d[at..][0..2], .big);
}

fn u32At(d: []const u8, at: usize) ?u32 {
    if (at > d.len or d.len - at < 4) return null;
    return std.mem.readInt(u32, d[at..][0..4], .big);
}

/// A table of an sfnt: the bytes, or null.
fn table(data: []const u8, tag: *const [4]u8) ?[]const u8 {
    const count = u16At(data, 4) orelse return null;
    for (0..count) |i| {
        const at = 12 + i * 16;
        if (at + 16 > data.len) return null;
        if (!std.mem.eql(u8, data[at..][0..4], tag)) continue;
        const offset = u32At(data, at + 8) orelse return null;
        const length = u32At(data, at + 12) orelse return null;
        if (offset > data.len or length > data.len - offset) return null;
        return data[offset..][0..length];
    }
    return null;
}

/// The sort key of a character among those of one glyph: lower is better. Private use and
/// controls come last.
fn rank(c: u32) u32 {
    const poor = c < 0x20 or (c >= 0x7F and c < 0xA0) or (c >= 0xE000 and c <= 0xF8FF);
    return c | (if (poor) @as(u32, 1) << 31 else 0);
}

fn sfnt(a: Allocator, data: []const u8) Allocator.Error!?[]const []const u8 {
    var count: usize = 0;
    if (table(data, "maxp")) |maxp| count = u16At(maxp, 4) orelse 0;
    var cff_names: ?[]const ?[]const u8 = null;
    if (table(data, "CFF ")) |cff| {
        // The glyphs of a CID-keyed program are reached by CID through its charset, not by number.
        if (font_program.isCidKeyed(cff)) return null;
        cff_names = try font_program.cffNames(a, cff);
        if (count == 0) if (cff_names) |n| {
            count = n.len;
        };
    }

    // The best character of each glyph as a rank; all ones where there is none yet.
    const best = try a.alloc(u32, count);
    @memset(best, std.math.maxInt(u32));
    var seen = false;
    if (table(data, "cmap")) |cmap| seen = reverseCmap(cmap, best);

    const out = try a.alloc([]const u8, count);
    for (out, best, 0..) |*text, key, gid| {
        text.* = "";
        if (key != std.math.maxInt(u32)) {
            const c: u21 = @intCast(key & 0x7FFF_FFFF);
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch 0;
            text.* = try a.dupe(u8, buf[0..n]);
        } else if (cff_names) |names| {
            if (gid < names.len) text.* = try textOfName(a, names[gid] orelse "");
        }
    }
    // Names from `post`, for glyphs that the other tables leave without.
    if (table(data, "post")) |post| postNames(a, post, out);
    for (out) |t| {
        if (t.len > 0) seen = true;
    }
    return if (seen) out else null;
}

/// The text of a glyph name: a character, or the characters of a ligature, or "".
fn textOfName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (name.len == 0) return "";
    var buf: [64]u8 = undefined;
    if (encoding.textOfLigatureName(name, &buf)) |t| return a.dupe(u8, t);
    const u = encoding.unicodeOfName(name) orelse return "";
    const n = std.unicode.utf8Encode(u, buf[0..4]) catch return "";
    return a.dupe(u8, buf[0..n]);
}

/// `post` format 2: the name of each glyph, by an index into the Macintosh standard names and then
/// the names that follow in the table.
fn postNames(a: Allocator, post: []const u8, out: [][]const u8) void {
    if ((u32At(post, 0) orelse return) != 0x0002_0000) return;
    const n = u16At(post, 32) orelse return;
    const indexes = 34;
    // The Pascal strings follow the indexes.
    var strings: std.ArrayList([]const u8) = .empty;
    var at: usize = indexes + @as(usize, n) * 2;
    while (at < post.len and strings.items.len < max_glyphs) {
        const len = post[at];
        if (at + 1 + len > post.len) break;
        strings.append(a, post[at + 1 ..][0..len]) catch return;
        at += 1 + len;
    }
    for (out, 0..) |*text, gid| {
        if (text.len > 0 or gid >= n) continue;
        const index = u16At(post, indexes + gid * 2) orelse continue;
        if (index < mac.names.len) {
            text.* = textOfName(a, mac.names[index]) catch continue;
        } else if (index - mac.names.len < strings.items.len) {
            text.* = textOfName(a, strings.items[index - mac.names.len]) catch continue;
        }
    }
}

/// Walks the Unicode subtables of `cmap` and sets, for each glyph, the best character that maps
/// to it. True if seen glyph got one.
fn reverseCmap(cmap: []const u8, best: []u32) bool {
    const n = u16At(cmap, 2) orelse return false;
    var steps: usize = 0;
    var seen = false;
    for (0..n) |i| {
        const rec = 4 + i * 8;
        const platform = u16At(cmap, rec) orelse return seen;
        const enc = u16At(cmap, rec + 2) orelse return seen;
        const offset = u32At(cmap, rec + 4) orelse return seen;
        const unicode = platform == 0 or (platform == 3 and (enc == 1 or enc == 10));
        if (!unicode or offset >= cmap.len) continue;
        const sub = cmap[offset..];
        const format = u16At(sub, 0) orelse continue;
        // The order of subtables does not matter: the best character of a glyph is the lowest.
        if (format == 12) {
            if (walk12(sub, best, &steps)) seen = true;
        } else if (format == 4) {
            if (walk4(sub, best, &steps)) seen = true;
        }
    }
    return seen;
}

fn note(best: []u32, glyph: u32, c: u32) bool {
    if (glyph == 0 or glyph >= best.len) return false;
    const key = rank(c);
    if (key < best[glyph]) best[glyph] = key;
    return true;
}

fn walk12(sub: []const u8, best: []u32, steps: *usize) bool {
    const groups = u32At(sub, 12) orelse return false;
    var seen = false;
    for (0..groups) |g| {
        const at = 16 + g * 12;
        const start = u32At(sub, at) orelse return seen;
        const end = @min(u32At(sub, at + 4) orelse return seen, 0x10FFFF);
        const first = u32At(sub, at + 8) orelse return seen;
        var c = start;
        while (c <= end) : (c += 1) {
            if (steps.* >= max_steps) return seen;
            steps.* += 1;
            const glyph = @as(u64, first) + (c - start);
            if (glyph >= best.len) break;
            if (note(best, @intCast(glyph), c)) seen = true;
        }
    }
    return seen;
}

fn walk4(sub: []const u8, best: []u32, steps: *usize) bool {
    const segments: usize = (u16At(sub, 6) orelse return false) / 2;
    const ends = 14;
    const starts = ends + segments * 2 + 2;
    const deltas = starts + segments * 2;
    const ranges = deltas + segments * 2;
    var seen = false;
    for (0..segments) |s| {
        const end = u16At(sub, ends + s * 2) orelse return seen;
        const start = u16At(sub, starts + s * 2) orelse return seen;
        const delta = u16At(sub, deltas + s * 2) orelse return seen;
        const range = u16At(sub, ranges + s * 2) orelse return seen;
        var c: u32 = start;
        while (c <= end and c < 0xFFFF) : (c += 1) {
            if (steps.* >= max_steps) return seen;
            steps.* += 1;
            const code: u16 = @intCast(c);
            var glyph: u16 = undefined;
            if (range == 0) {
                glyph = code +% delta;
            } else {
                const at = ranges + s * 2 + range + @as(usize, code - start) * 2;
                const g = u16At(sub, at) orelse continue;
                if (g == 0) continue;
                glyph = g +% delta;
            }
            if (note(best, glyph, c)) seen = true;
        }
    }
    return seen;
}
