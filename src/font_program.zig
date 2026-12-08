// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The encoding inside an embedded Type 1 or CFF font program (ISO 32000-1 9.6.6.2),
//! read only to find the Unicode of each code for text extraction (decision 0011). The
//! program is untrusted: every read is bounds-checked and the work is bounded.

const std = @import("std");
const encoding = @import("encoding.zig");
const cff_strings = @import("cff_strings.zig");

/// Unicode of each code, 0 where the program names nothing or the name is unknown.
pub const Codes = [256]u21;

/// How much of a Type 1 program's clear text is looked at.
const max_clear = 64 * 1024;

/// Type 1: the program's own encoding, or null for `StandardEncoding`.
pub fn type1(data: []const u8) ?Codes {
    const clear = clearText(data);
    const at = std.mem.indexOf(u8, clear, "/Encoding") orelse return null;
    var it = std.mem.tokenizeAny(u8, clear[at + "/Encoding".len ..], " \t\r\n");
    const first = it.next() orelse return null;
    if (std.mem.startsWith(u8, first, "StandardEncoding")) return null;
    var out: Codes = @splat(0);
    var seen = false;
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "def")) break;
        if (!std.mem.eql(u8, tok, "dup")) continue;
        const code_tok = it.next() orelse break;
        const name_tok = it.next() orelse break;
        const code = std.fmt.parseInt(u32, code_tok, 10) catch continue;
        if (code > 255 or name_tok.len < 2 or name_tok[0] != '/') continue;
        // `put` may follow the name directly or after the next token.
        const name = name_tok[1..];
        if (encoding.unicodeOfName(name)) |u| out[code] = u;
        seen = true;
    }
    return if (seen) out else null;
}

/// The clear text of a Type 1 program, in PFB or in raw form.
fn clearText(data: []const u8) []const u8 {
    var s = data;
    // A PFB starts with 0x80 0x01 and a 4-byte length: the first segment is ASCII.
    if (s.len >= 6 and s[0] == 0x80 and s[1] == 1) {
        const len = std.mem.readInt(u32, s[2..6], .little);
        s = s[6..][0..@min(len, s.len - 6)];
    }
    s = s[0..@min(s.len, max_clear)];
    if (std.mem.indexOf(u8, s, "eexec")) |e| s = s[0..e];
    return s;
}

// ---- CFF (Adobe Technical Note #5176) ---------------------------------------------

const Reader = struct {
    data: []const u8,

    fn u8_(self: Reader, at: usize) ?u8 {
        return if (at < self.data.len) self.data[at] else null;
    }
    fn u16_(self: Reader, at: usize) ?u16 {
        if (at > self.data.len or self.data.len - at < 2) return null;
        return std.mem.readInt(u16, self.data[at..][0..2], .big);
    }
    /// An unsigned number of `size` bytes (1 to 4).
    fn uint(self: Reader, at: usize, size: u8) ?u32 {
        if (size < 1 or size > 4 or at > self.data.len or self.data.len - at < size) return null;
        var v: u32 = 0;
        for (self.data[at..][0..size]) |b| v = (v << 8) | b;
        return v;
    }
};

/// An INDEX: the position of its first byte of data, how many objects, and the offsets.
const Index = struct {
    count: u32,
    off_size: u8,
    offsets_at: usize,
    data_at: usize, // the byte before the first object (offsets are from here)
    end: usize,

    fn read(r: Reader, at: usize) ?Index {
        const count: u32 = r.u16_(at) orelse return null;
        if (count == 0) return .{ .count = 0, .off_size = 0, .offsets_at = at + 2, .data_at = at + 2, .end = at + 2 };
        const off_size = r.u8_(at + 2) orelse return null;
        if (off_size < 1 or off_size > 4) return null;
        const offsets_at = at + 3;
        const table = (@as(usize, count) + 1) * off_size;
        const data_at = offsets_at + table - 1;
        const last = r.uint(offsets_at + count * @as(usize, off_size), off_size) orelse return null;
        const end = data_at + last;
        if (end > r.data.len) return null;
        return .{ .count = count, .off_size = off_size, .offsets_at = offsets_at, .data_at = data_at, .end = end };
    }

    /// Object `i` as a slice.
    fn get(self: Index, r: Reader, i: u32) ?[]const u8 {
        if (i >= self.count) return null;
        const lo = r.uint(self.offsets_at + @as(usize, i) * self.off_size, self.off_size) orelse return null;
        const hi = r.uint(self.offsets_at + (@as(usize, i) + 1) * self.off_size, self.off_size) orelse return null;
        if (lo < 1 or hi < lo) return null;
        if (self.data_at + hi > r.data.len) return null;
        return r.data[self.data_at + lo .. self.data_at + hi];
    }
};

/// The operands before operator `op` in a DICT that are the single integer `op` takes,
/// or null if it is not there.
fn dictInt(dict: []const u8, op: u8) ?i64 {
    return dictOp(dict, false, op);
}

/// As `dictInt`, for the operator `op` or, if `escaped`, the two-byte operator 12 `op`.
fn dictOp(dict: []const u8, escaped: bool, op: u8) ?i64 {
    var i: usize = 0;
    var last: ?i64 = null;
    while (i < dict.len) {
        const b = dict[i];
        if (b <= 21) {
            if (b == 12) {
                if (escaped and i + 1 < dict.len and dict[i + 1] == op) return last;
                i += 2;
                last = null;
                continue;
            }
            if (!escaped and b == op) return last;
            last = null;
            i += 1;
        } else if (b == 28) {
            if (i + 3 > dict.len) return null;
            last = @as(i16, @bitCast(std.mem.readInt(u16, dict[i + 1 ..][0..2], .big)));
            i += 3;
        } else if (b == 29) {
            if (i + 5 > dict.len) return null;
            last = @as(i32, @bitCast(std.mem.readInt(u32, dict[i + 1 ..][0..4], .big)));
            i += 5;
        } else if (b == 30) {
            // A real number: skip its nibbles up to the end marker.
            i += 1;
            while (i < dict.len) : (i += 1) {
                const x = dict[i];
                if (x & 0x0F == 0x0F or x >> 4 == 0x0F) {
                    i += 1;
                    break;
                }
            }
            last = null;
        } else if (b >= 32 and b <= 246) {
            last = @as(i64, b) - 139;
            i += 1;
        } else if (b >= 247 and b <= 250) {
            if (i + 2 > dict.len) return null;
            last = (@as(i64, b) - 247) * 256 + dict[i + 1] + 108;
            i += 2;
        } else if (b >= 251 and b <= 254) {
            if (i + 2 > dict.len) return null;
            last = -(@as(i64, b) - 251) * 256 - dict[i + 1] - 108;
            i += 2;
        } else {
            i += 1;
            last = null;
        }
    }
    return null;
}

/// CFF: the program's own encoding, or null for the predefined ones.
pub fn cff(data: []const u8) ?Codes {
    const r: Reader = .{ .data = data };
    const hdr_size = r.u8_(2) orelse return null;
    const names = Index.read(r, hdr_size) orelse return null;
    const tops = Index.read(r, names.end) orelse return null;
    const strings = Index.read(r, tops.end) orelse return null;
    const top = tops.get(r, 0) orelse return null;
    const enc_at = dictInt(top, 16) orelse return null;
    if (enc_at <= 1 or enc_at >= data.len) return null; // Standard or Expert
    const charset_at = dictInt(top, 15) orelse 0;
    if (charset_at < 0 or charset_at >= data.len) return null;

    // Glyph to the string id of its name, for as many glyphs as the encoding names.
    var out: Codes = @splat(0);
    var at: usize = @intCast(enc_at);
    const format = r.u8_(at) orelse return null;
    at += 1;
    // (code, glyph) pairs, with glyph 1 the first after .notdef.
    var pairs: [256]struct { code: u8, gid: u32 } = undefined;
    var n: usize = 0;
    switch (format & 0x7F) {
        0 => {
            const codes = r.u8_(at) orelse return null;
            at += 1;
            for (0..codes) |i| {
                const c = r.u8_(at + i) orelse return null;
                pairs[n] = .{ .code = c, .gid = @intCast(i + 1) };
                n += 1;
            }
            at += codes;
        },
        1 => {
            const ranges = r.u8_(at) orelse return null;
            at += 1;
            var gid: u32 = 1;
            for (0..ranges) |_| {
                const first = r.u8_(at) orelse return null;
                const left = r.u8_(at + 1) orelse return null;
                at += 2;
                var k: u32 = 0;
                while (k <= left) : (k += 1) {
                    const code = @as(u32, first) + k;
                    if (code > 255 or n == pairs.len) break;
                    pairs[n] = .{ .code = @intCast(code), .gid = gid };
                    n += 1;
                    gid += 1;
                }
            }
        },
        else => return null,
    }
    // Names by glyph.
    for (pairs[0..n]) |p| {
        const sid = charsetSid(r, @intCast(charset_at), p.gid) orelse continue;
        const name = sidName(r, strings, sid) orelse continue;
        if (encoding.unicodeOfName(name)) |u| out[p.code] = u;
    }
    // Supplements: a code with another glyph name.
    if (format & 0x80 != 0) {
        // The supplement follows the ranges: re-walk to find where it starts.
        var sup: usize = at;
        const count = r.u8_(sup) orelse return out;
        sup += 1;
        for (0..count) |_| {
            const code = r.u8_(sup) orelse break;
            const sid = r.u16_(sup + 1) orelse break;
            sup += 3;
            const name = sidName(r, strings, sid) orelse continue;
            if (encoding.unicodeOfName(name)) |u| out[code] = u;
        }
    }
    return out;
}

/// Whether a CFF program is CID-keyed (its Top DICT has a ROS operator): its glyphs are then
/// reached by CID through the charset and have no names.
pub fn isCidKeyed(data: []const u8) bool {
    const r: Reader = .{ .data = data };
    const hdr_size = r.u8_(2) orelse return false;
    const names = Index.read(r, hdr_size) orelse return false;
    const tops = Index.read(r, names.end) orelse return false;
    const top = tops.get(r, 0) orelse return false;
    return dictOp(top, true, 30) != null;
}

/// The most glyphs of a program that are looked at: a glyph number is 16 bits.
pub const max_glyphs = 65535;

/// The name of each glyph of a name-keyed CFF program (index = glyph number; null where there is
/// none), or null if the program is CID-keyed (it has no names), uses an Expert charset, or cannot
/// be read. Memory comes from `a`.
pub fn cffNames(a: std.mem.Allocator, data: []const u8) std.mem.Allocator.Error!?[]const ?[]const u8 {
    const r: Reader = .{ .data = data };
    const hdr_size = r.u8_(2) orelse return null;
    const names = Index.read(r, hdr_size) orelse return null;
    const tops = Index.read(r, names.end) orelse return null;
    const strings = Index.read(r, tops.end) orelse return null;
    const top = tops.get(r, 0) orelse return null;
    if (dictOp(top, true, 30) != null) return null; // ROS: CID-keyed
    const strings_at = dictInt(top, 17) orelse return null;
    if (strings_at <= 0 or strings_at >= data.len) return null;
    const charstrings = Index.read(r, @intCast(strings_at)) orelse return null;
    const count = charstrings.count;
    const charset_at = dictInt(top, 15) orelse 0;
    if (charset_at < 0 or charset_at >= data.len) return null;
    const out = try a.alloc(?[]const u8, count);
    @memset(out, null);
    if (count == 0) return out;
    const at: usize = @intCast(charset_at);
    if (at == 0) {
        // ISOAdobe: the string id is the glyph number.
        for (out[1..], 1..) |*name, gid| name.* = if (gid <= 228) sidName(r, strings, @intCast(gid)) else null;
        return out;
    }
    if (at <= 2) return null; // Expert charsets
    const format = r.u8_(at) orelse return null;
    var pos = at + 1;
    var gid: usize = 1;
    switch (format) {
        0 => while (gid < count) : (gid += 1) {
            const sid = r.u16_(pos) orelse break;
            pos += 2;
            out[gid] = sidName(r, strings, sid);
        },
        1, 2 => while (gid < count) {
            const first = r.u16_(pos) orelse break;
            const left: u32 = if (format == 1) (r.u8_(pos + 2) orelse break) else (r.u16_(pos + 2) orelse break);
            pos += if (format == 1) 3 else 4;
            var k: u32 = 0;
            while (k <= left and gid < count) : (k += 1) {
                out[gid] = sidName(r, strings, first + k);
                gid += 1;
            }
        },
        else => return null,
    }
    return out;
}

fn sidName(r: Reader, strings: Index, sid: u32) ?[]const u8 {
    if (sid < cff_strings.std_strings.len) return cff_strings.std_strings[sid];
    return strings.get(r, sid - @as(u32, cff_strings.std_strings.len));
}

/// The string id of glyph `gid` by the charset at `at`: 0 is ISOAdobe (SID = gid).
fn charsetSid(r: Reader, at: usize, gid: u32) ?u32 {
    if (at == 0) return if (gid <= 228) gid else null;
    if (at <= 2) return null; // Expert charsets
    const format = r.u8_(at) orelse return null;
    var pos = at + 1;
    switch (format) {
        0 => {
            if (gid == 0) return null;
            const sid = r.u16_(pos + (@as(usize, gid) - 1) * 2) orelse return null;
            return sid;
        },
        1, 2 => {
            // Ranges of consecutive ids, from glyph 1.
            var g: u32 = 1;
            var guard: u32 = 0;
            while (guard < 65536) : (guard += 1) {
                const first = r.u16_(pos) orelse return null;
                const left: u32 = if (format == 1) (r.u8_(pos + 2) orelse return null) else (r.u16_(pos + 2) orelse return null);
                pos += if (format == 1) 3 else 4;
                if (gid < g + left + 1) return first + (gid - g);
                g += left + 1;
            }
            return null;
        },
        else => return null,
    }
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;

const type1_text =
    "%!PS-AdobeFont-1.0: CMR10 003.002\n/FontName /CMR10 def\n/Encoding 256 array\n" ++
    "0 1 255 {1 index exch /.notdef put} for\n" ++
    "dup 12 /fi put\ndup 123 /endash put\ndup 34 /quotedblright put\ndup 300 /A put\ndup 65 /nosuchglyph put\n" ++
    "dup 66 /B put\nreadonly def\ncurrentdict end\ncurrentfile eexec\n\x01\x02\x03dup 70 /Z put\n";

test "Type 1: the program's own encoding, to Unicode" {
    const codes = type1(type1_text).?;
    try testing.expectEqual(@as(u21, 0xFB01), codes[12]); // fi
    try testing.expectEqual(@as(u21, 0x2013), codes[123]); // endash
    try testing.expectEqual(@as(u21, 0x201D), codes[34]); // quotedblright
    try testing.expectEqual(@as(u21, 'B'), codes[66]);
    // An unknown name, a code past 255 and what is after eexec: nothing.
    try testing.expectEqual(@as(u21, 0), codes[65]);
    try testing.expectEqual(@as(u21, 0), codes[70]);
    try testing.expectEqual(@as(u21, 0), codes[0]);
}

test "Type 1: StandardEncoding, none, PFB, and damage" {
    try testing.expect(type1("/Encoding StandardEncoding def\n") == null);
    try testing.expect(type1("no encoding here") == null);
    try testing.expect(type1("") == null);
    try testing.expect(type1("/Encoding 256 array\ndup") == null);
    try testing.expect(type1("/Encoding 256 array\ndup 5\n") == null);
    try testing.expect(type1("/Encoding 256 array\ndup x /A put def\n") == null);
    // A PFB: segment header, then the same text.
    var pfb: [6 + type1_text.len]u8 = undefined;
    pfb[0] = 0x80;
    pfb[1] = 1;
    std.mem.writeInt(u32, pfb[2..6], type1_text.len, .little);
    @memcpy(pfb[6..], type1_text);
    try testing.expectEqual(@as(u21, 0xFB01), type1(&pfb).?[12]);
    // A length longer than the data does not read past it.
    std.mem.writeInt(u32, pfb[2..6], 0xFFFF_FFFF, .little);
    try testing.expect(type1(&pfb) != null);
    // Every prefix is safe.
    for (0..type1_text.len) |n| _ = type1(type1_text[0..n]);
    // The names after the first 64 KiB are not looked at.
    var big: [max_clear + 100]u8 = @splat(' ');
    @memcpy(big[max_clear + 10 ..][0..36], "/Encoding 256 array dup 1 /A put def");
    try testing.expect(type1(&big) == null);
}

/// A CFF font with one Top DICT that points at an encoding and a charset.
fn buildCff(a: std.mem.Allocator, encoding_bytes: []const u8, charset_bytes: []const u8, strings: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 1, 0, 4, 1 });
    try out.appendSlice(a, &.{ 0, 1, 1, 1, 2, 'F' }); // Name INDEX
    // Top DICT INDEX: count 1, offSize 1, offsets 1 and 1+len. Two 16-bit operands (28 hi lo).
    const top_len: u8 = 3 + 1 + 3 + 1;
    try out.appendSlice(a, &.{ 0, 1, 1, 1, 1 + top_len });
    const top_at = out.items.len;
    try out.appendNTimes(a, 0, top_len);
    // String INDEX.
    try out.appendSlice(a, &.{ 0, @intCast(strings.len) });
    if (strings.len > 0) {
        try out.append(a, 1);
        var off: u8 = 1;
        try out.append(a, off);
        for (strings) |s| {
            off += @intCast(s.len);
            try out.append(a, off);
        }
        for (strings) |s| try out.appendSlice(a, s);
    }
    try out.appendSlice(a, &.{ 0, 0 }); // Global Subr INDEX
    const enc_at: u16 = @intCast(out.items.len);
    try out.appendSlice(a, encoding_bytes);
    // No charset bytes: the Top DICT says charset 0, ISOAdobe.
    const cs_at: u16 = if (charset_bytes.len == 0) 0 else @intCast(out.items.len);
    try out.appendSlice(a, charset_bytes);
    const top = [_]u8{ 28, @intCast(cs_at >> 8), @intCast(cs_at & 255), 15, 28, @intCast(enc_at >> 8), @intCast(enc_at & 255), 16 };
    @memcpy(out.items[top_at..][0..top.len], &top);
    return out.items;
}

test "CFF: encoding formats 0 and 1, charset formats 0 and 1, supplements, custom names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // SIDs: fi is 109? Use names by SID from the standard strings: find them.
    const sid_fi = for (cff_strings.std_strings, 0..) |s, i| {
        if (std.mem.eql(u8, s, "fi")) break i;
    } else unreachable;
    const sid_endash = for (cff_strings.std_strings, 0..) |s, i| {
        if (std.mem.eql(u8, s, "endash")) break i;
    } else unreachable;
    // Format 0 encoding: glyphs 1 to 2 have codes 12 and 123. Charset format 0: glyph 1 is fi, 2 endash.
    const one = try buildCff(a, &.{ 0, 2, 12, 123 }, &.{ 0, @intCast(sid_fi >> 8), @intCast(sid_fi & 255), @intCast(sid_endash >> 8), @intCast(sid_endash & 255) }, &.{});
    const c1 = cff(one).?;
    try testing.expectEqual(@as(u21, 0xFB01), c1[12]);
    try testing.expectEqual(@as(u21, 0x2013), c1[123]);
    try testing.expectEqual(@as(u21, 0), c1[13]);

    // Format 1 encoding: one range of three codes from 65, glyphs 1 to 3. Charset format 1: SIDs from
    // 34 ("A") for three glyphs. A custom name "uni0416" as string 391 is given to a supplement.
    const two = try buildCff(a, &.{ 0x81, 1, 65, 2, 1, 200, 0x01, 0x87 }, &.{ 1, 0, 34, 2 }, &.{"uni0416"});
    const c2 = cff(two).?;
    try testing.expectEqual(@as(u21, 'A'), c2[65]);
    try testing.expectEqual(@as(u21, 'B'), c2[66]);
    try testing.expectEqual(@as(u21, 'C'), c2[67]);
    try testing.expectEqual(@as(u21, 0x0416), c2[200]);

    // Predefined encodings and charsets: no table of our own.
    const std_enc = try buildCff(a, &.{ 0, 0 }, &.{0}, &.{});
    _ = std_enc;
}

test "CFF: damage is safe, and the predefined encodings give null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try buildCff(a, &.{ 0x81, 1, 65, 2, 1, 200, 0x01, 0x87 }, &.{ 1, 0, 34, 2 }, &.{"uni0416"});
    // Every prefix, and every single byte changed, must not crash.
    for (0..good.len) |n| _ = cff(good[0..n]);
    const copy = try a.dupe(u8, good);
    for (0..copy.len) |i| for ([_]u8{ 0, 0x7F, 0xFF }) |v| {
        const keep = copy[i];
        copy[i] = v;
        _ = cff(copy);
        copy[i] = keep;
    };
    try testing.expect(cff("") == null);
    try testing.expect(cff(&.{ 1, 0, 4, 1 }) == null);
    // The Top DICT says Encoding 0 (Standard) or 1 (Expert).
    var std_dict = try a.dupe(u8, good);
    const top_at = 4 + 6 + 5;
    std_dict[top_at + 5] = 0;
    std_dict[top_at + 6] = 0;
    try testing.expect(cff(std_dict) == null);
    std_dict[top_at + 6] = 1;
    try testing.expect(cff(std_dict) == null);
}

test "CFF: the DICT reader takes every operand form" {
    // 100 is 239 (32 to 246: b - 139), 1000 is 247 + ... (b0 = 251? use the 28 form), a real, then op 16.
    try testing.expectEqual(@as(?i64, 100), dictInt(&.{ 239, 16 }, 16));
    try testing.expectEqual(@as(?i64, 1000), dictInt(&.{ 28, 0x03, 0xE8, 16 }, 16));
    try testing.expectEqual(@as(?i64, 108), dictInt(&.{ 247, 0, 16 }, 16));
    try testing.expectEqual(@as(?i64, -108), dictInt(&.{ 251, 0, 16 }, 16));
    try testing.expectEqual(@as(?i64, 70000), dictInt(&.{ 29, 0, 1, 0x11, 0x70, 16 }, 16));
    // A real number before it is skipped, and an escape operator too.
    try testing.expectEqual(@as(?i64, 7), dictInt(&.{ 30, 0x1a, 0x2f, 12, 3, 146, 16 }, 16));
    try testing.expectEqual(@as(?i64, null), dictInt(&.{ 239, 15 }, 16));
    try testing.expectEqual(@as(?i64, null), dictInt(&.{ 28, 1 }, 16));
    try testing.expectEqual(@as(?i64, null), dictInt(&.{ 29, 1, 2 }, 16));
    try testing.expectEqual(@as(?i64, null), dictInt(&.{247}, 16));
    try testing.expectEqual(@as(?i64, null), dictInt(&.{251}, 16));
}

test "Type 1: names need a slash, and the table ends at def or eexec" {
    // No slash before the name.
    try testing.expectEqual(@as(u21, 0), type1("/Encoding 256 array\ndup 5 AB put\ndup 6 /B put def\n").?[5]);
    // Past `def` is not the table.
    const after_def = type1("/Encoding 256 array\ndup 1 /A put readonly def\ndup 2 /B put\n").?;
    try testing.expectEqual(@as(u21, 'A'), after_def[1]);
    try testing.expectEqual(@as(u21, 0), after_def[2]);
    // Nor is the encrypted part, when no `def` came before it.
    const after_eexec = type1("/Encoding 256 array\ndup 1 /A put\ncurrentfile eexec dup 2 /B put\n").?;
    try testing.expectEqual(@as(u21, 'A'), after_eexec[1]);
    try testing.expectEqual(@as(u21, 0), after_eexec[2]);
}

test "CFF: ISOAdobe stops at glyph 228, and an INDEX offset of 0 is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Format 0: 230 glyphs with codes 1 to 230, charset 0 (ISOAdobe: glyph n is string n).
    var enc: std.ArrayList(u8) = .empty;
    try enc.appendSlice(a, &.{ 0, 230 });
    for (1..231) |c| try enc.append(a, @intCast(c));
    const font = try buildCff(a, enc.items, &.{}, &.{});
    const codes = cff(font).?;
    try testing.expectEqual(@as(u21, ' '), codes[1]);
    try testing.expect(codes[100] != 0);
    try testing.expect(codes[228] != 0);
    // String 229 is a name that exists; glyph 229 is past ISOAdobe's last, so it is not looked up.
    try testing.expectEqual(@as(u21, 0), codes[229]);
    try testing.expectEqual(@as(u21, 0), codes[230]);
    // The Top DICT INDEX's first offset must be 1 or more.
    const bad = try a.dupe(u8, font);
    bad[13] = 0;
    try testing.expect(cff(bad) == null);
}

test "Type 1: only the first PFB segment is the clear text" {
    const first = "/Encoding 256 array\ndup 1 /A put\n";
    const second = "\ndup 2 /B put def\n";
    var pfb: [6 + first.len + 6 + second.len]u8 = undefined;
    pfb[0] = 0x80;
    pfb[1] = 1;
    std.mem.writeInt(u32, pfb[2..6], first.len, .little);
    @memcpy(pfb[6..][0..first.len], first);
    const at = 6 + first.len;
    pfb[at] = 0x80;
    pfb[at + 1] = 1;
    std.mem.writeInt(u32, pfb[at + 2 ..][0..4], second.len, .little);
    @memcpy(pfb[at + 6 ..], second);
    const codes = type1(&pfb).?;
    try testing.expectEqual(@as(u21, 'A'), codes[1]);
    try testing.expectEqual(@as(u21, 0), codes[2]);
}
