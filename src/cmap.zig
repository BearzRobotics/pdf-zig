// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! CMap programs (ISO 32000-1:2008, 9.7.5 and 9.10.3): `/ToUnicode` maps from
//! character codes to Unicode text, and embedded CID maps from codes to CIDs.
//!
//! Only the operators that carry data are read: `codespacerange`, `bfchar`,
//! `bfrange`, `cidchar`, `cidrange` and `notdefrange` (ignored), the name that
//! `usecmap` takes and `/WMode`. `Identity-H` and `Identity-V` are handled by
//! the caller.
//!
//! **The predefined CMaps** of ISO 32000-1 table 118 are data that pdf-zig does
//! not hold itself: a program passes a `Provider` (decision 0010; `pdf_cjk` is
//! one), which gives them as `Packed`, static and sorted, so that a lookup
//! allocates nothing. A `Mapping` puts a CMap and those it `usecmap`s together.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const spans_mod = @import("spans.zig");

pub const CodeSpace = struct { lo: u32, hi: u32, bytes: u8 };

/// How many bytes the next code at `s` takes, from these code space ranges
/// (9.7.6.2), or `default` if there are none.
pub fn codeLengthIn(spaces: []const CodeSpace, s: []const u8, default: u8) u8 {
    if (spaces.len == 0) return @min(default, @as(u8, @intCast(@min(s.len, 255))));
    var best: u8 = 0;
    var best_matched: usize = 0;
    for (spaces) |sp| {
        // Each byte lies within the range of the bytes at its place
        // (9.7.6.2): <8140> <9FFC> does not take 82 20.
        var matched: usize = 0;
        while (matched < sp.bytes and matched < s.len) : (matched += 1) {
            const shift: u5 = @intCast(8 * (sp.bytes - 1 - matched));
            const lo: u8 = @truncate(sp.lo >> shift);
            const hi: u8 = @truncate(sp.hi >> shift);
            if (s[matched] < lo or s[matched] > hi) break;
        }
        if (matched == sp.bytes) return sp.bytes;
        // No valid code so far. The one to consume is as long as those of
        // the range that matches the most bytes, the shortest of equals;
        // with no byte matching, that is the shortest of all (9.7.6.3).
        if (best == 0 or matched > best_matched or (matched == best_matched and sp.bytes < best)) {
            best = sp.bytes;
            best_matched = matched;
        }
    }
    return @min(best, @as(u8, @intCast(@min(s.len, 255))));
}

/// A run of codes `lo..=hi` of `bytes` bytes. For a Unicode map `dst` is the
/// UTF-16 text of code `first`; later codes add to its last unit. For a CID map
/// `dst` holds the CID of `first`. Parsed maps hold disjoint runs: where one
/// definition overrides part of another, the other is split around it.
const Range = struct {
    lo: u32,
    hi: u32,
    /// Bytes in the source code (for sorting and lookups of different lengths).
    bytes: u8,
    dst: []const u16,
    /// The code the definition starts at, which `dst` belongs to.
    first: u32 = 0,
};

pub const CMap = struct {
    spaces: []const CodeSpace = &.{},
    ranges: []const Range = &.{},
    /// The name of the CMap that this one adds to (`usecmap`), or empty.
    use: []const u8 = "",
    /// `/WMode`: 1 for vertical writing.
    wmode: u8 = 0,

    /// Largest number of entries read from one CMap.
    pub const max_entries = 1 << 20;
    /// Most code space ranges kept. Every shown glyph is checked against them;
    /// real CMaps have a handful.
    pub const max_spaces = 256;

    /// How many bytes the next code at `s` takes: from the code space ranges
    /// (9.7.6.2), or `default` if none matches.
    pub fn codeLength(self: CMap, s: []const u8, default: u8) u8 {
        return codeLengthIn(self.spaces, s, default);
    }

    fn find(self: CMap, code: u32, bytes: u8) ?*const Range {
        // Disjoint and sorted by (bytes, lo): only the last range starting at
        // or before the code can hold it.
        var lo: usize = 0;
        var hi: usize = self.ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const r = self.ranges[mid];
            if (r.bytes < bytes or (r.bytes == bytes and r.lo <= code)) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const r = &self.ranges[lo - 1];
        return if (r.bytes == bytes and code <= r.hi) r else null;
    }

    /// CID of `code` (a CID map), or null.
    pub fn cid(self: CMap, code: u32, bytes: u8) ?u32 {
        const r = self.find(code, bytes) orelse return null;
        // Empty only for a text entry that does not belong in a CID map.
        if (r.dst.len == 0) return null;
        return @as(u32, r.dst[0]) +| (code - r.first);
    }

    /// Like `find`, but if there is no entry for a code of this length, one of
    /// another length with the same value: many files write two-byte keys in
    /// the `/ToUnicode` of a one-byte font, and other readers accept them.
    fn findAnyLength(self: CMap, code: u32, bytes: u8) ?*const Range {
        if (self.find(code, bytes)) |r| return r;
        for (1..5) |other| {
            if (other == bytes) continue;
            if (self.find(code, @intCast(other))) |r| return r;
        }
        return null;
    }

    /// Appends the Unicode text of `code` (a ToUnicode map) as UTF-8 to `out`.
    /// Returns false if the map has no entry.
    pub fn unicode(self: CMap, a: Allocator, code: u32, bytes: u8, out: *std.ArrayList(u8)) Allocator.Error!bool {
        const r = self.findAnyLength(code, bytes) orelse return false;
        // The units are numbers as parsed, so this works on either byte order.
        var i: usize = 0;
        while (i < r.dst.len) : (i += 1) {
            var unit = r.dst[i];
            // In a range, the offset is added to the last unit, which wraps.
            if (i + 1 == r.dst.len) unit +%= @truncate(code - r.first);
            var cp: u21 = unit;
            if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < r.dst.len) {
                var low = r.dst[i + 1];
                if (i + 2 == r.dst.len) low +%= @truncate(code - r.first);
                if (low >= 0xDC00 and low < 0xE000) {
                    cp = 0x10000 + (@as(u21, unit - 0xD800) << 10) + (low - 0xDC00);
                    i += 1;
                }
            }
            // Half a surrogate pair is no character.
            if (cp >= 0xD800 and cp < 0xE000) cp = 0xFFFD;
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(a, buf[0..len]);
        }
        return true;
    }
};

fn hexValue(s: []const u8) u32 {
    var v: u32 = 0;
    for (s) |b| v = (v << 8) | b;
    return v;
}

fn utf16Of(a: Allocator, s: []const u8) Allocator.Error![]const u16 {
    const n = s.len / 2;
    // A single byte is one unit; an empty string is no text.
    if (s.len == 1) return a.dupe(u16, &.{s[0]});
    const out = try a.alloc(u16, n);
    for (0..n) |i| out[i] = (@as(u16, s[2 * i]) << 8) | s[2 * i + 1];
    return out;
}

/// Parses CMap program text. Allocations come from `a` (use an arena).
pub fn parse(a: Allocator, src: []const u8) Allocator.Error!CMap {
    var p = object.Parser.init(a, src, 0);
    var spaces: std.ArrayList(CodeSpace) = .empty;
    var ranges: std.ArrayList(Range) = .empty;
    var section: enum { none, space, bfchar, bfrange, cidchar, cidrange } = .none;
    var pending: [3]object.Object = undefined;
    var npending: usize = 0;
    // The last name outside a section, which `usecmap` takes, and `/WMode`'s number.
    var last_name: []const u8 = "";
    var use: []const u8 = "";
    var wmode: u8 = 0;
    var wmode_next = false;

    while (true) {
        p.skipWs();
        if (p.atEnd()) break;
        const c = p.src[p.pos];
        if (c == '/' or c == '(' or c == '<' or c == '[' or c == '+' or c == '-' or c == '.' or (c >= '0' and c <= '9')) {
            const start = p.pos;
            const o = p.parseObject() catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // Go on from where reading failed, past the rest of a broken
                // word: retrying from every byte costs the square of its length.
                p.pos = @max(p.pos, start + 1);
                if (object.isRegular(c)) while (p.pos < p.src.len and object.isRegular(p.src[p.pos])) {
                    p.pos += 1;
                };
                continue;
            };
            if (section == .none) {
                switch (o) {
                    .name => |n| {
                        last_name = n;
                        wmode_next = std.mem.eql(u8, n, "WMode");
                    },
                    .integer => |v| {
                        if (wmode_next) wmode = if (v == 1) 1 else 0;
                        wmode_next = false;
                    },
                    else => wmode_next = false,
                }
                continue;
            }
            // `[ ... ]` arrays appear as the destination of bfrange.
            pending[npending % 3] = o;
            npending += 1;
            const need: usize = switch (section) {
                .space => 2,
                .bfchar, .cidchar => 2,
                .bfrange, .cidrange => 3,
                .none => 3,
            };
            if (npending == need) {
                npending = 0;
                if (ranges.items.len >= CMap.max_entries) continue;
                switch (section) {
                    .space => if (spaces.items.len < CMap.max_spaces and pending[0] == .string and pending[1] == .string and pending[0].string.len <= 4)
                        try spaces.append(a, .{ .lo = hexValue(pending[0].string), .hi = hexValue(pending[1].string), .bytes = @intCast(pending[0].string.len) }),
                    .bfchar => if (pending[0] == .string and pending[1] == .string and pending[0].string.len <= 4) {
                        const code = hexValue(pending[0].string);
                        try ranges.append(a, .{ .lo = code, .hi = code, .bytes = @intCast(pending[0].string.len), .dst = try utf16Of(a, pending[1].string) });
                    },
                    .bfrange => if (pending[0] == .string and pending[1] == .string and pending[0].string.len <= 4 and pending[1].string.len <= 4) {
                        const lo = hexValue(pending[0].string);
                        const hi = hexValue(pending[1].string);
                        const bytes: u8 = @intCast(pending[0].string.len);
                        switch (pending[2]) {
                            .string => |d| if (hi >= lo) try ranges.append(a, .{ .lo = lo, .hi = hi, .bytes = bytes, .dst = try utf16Of(a, d) }),
                            .array => |arr| for (arr, 0..) |item, i| {
                                if (ranges.items.len >= CMap.max_entries) break;
                                if (item != .string or lo + i > hi) continue;
                                try ranges.append(a, .{ .lo = @intCast(lo + i), .hi = @intCast(lo + i), .bytes = bytes, .dst = try utf16Of(a, item.string) });
                            },
                            else => {},
                        }
                    },
                    .cidchar => if (pending[0] == .string and pending[1] == .integer and pending[0].string.len <= 4) {
                        const code = hexValue(pending[0].string);
                        const dst = try a.alloc(u16, 1);
                        dst[0] = @intCast(std.math.clamp(pending[1].integer, 0, 65535));
                        try ranges.append(a, .{ .lo = code, .hi = code, .bytes = @intCast(pending[0].string.len), .dst = dst });
                    },
                    .cidrange => if (pending[0] == .string and pending[1] == .string and pending[2] == .integer and pending[0].string.len <= 4 and pending[1].string.len <= 4) {
                        const dst = try a.alloc(u16, 1);
                        dst[0] = @intCast(std.math.clamp(pending[2].integer, 0, 65535));
                        try ranges.append(a, .{ .lo = hexValue(pending[0].string), .hi = hexValue(pending[1].string), .bytes = @intCast(pending[0].string.len), .dst = dst });
                    },
                    .none => {},
                }
            }
            continue;
        }
        if (!object.isRegular(c)) {
            p.pos += 1;
            continue;
        }
        const start = p.pos;
        while (p.pos < p.src.len and object.isRegular(p.src[p.pos])) p.pos += 1;
        const word = p.src[start..p.pos];
        npending = 0;
        if (std.mem.eql(u8, word, "usecmap")) use = last_name;
        if (std.mem.eql(u8, word, "begincodespacerange")) section = .space;
        if (std.mem.eql(u8, word, "beginbfchar")) section = .bfchar;
        if (std.mem.eql(u8, word, "beginbfrange")) section = .bfrange;
        if (std.mem.eql(u8, word, "begincidchar")) section = .cidchar;
        if (std.mem.eql(u8, word, "begincidrange")) section = .cidrange;
        if (std.mem.startsWith(u8, word, "end")) section = .none;
        if (std.mem.eql(u8, word, "beginnotdefchar") or std.mem.eql(u8, word, "beginnotdefrange")) section = .none;
    }
    return .{ .spaces = spaces.items, .ranges = try disjointRanges(a, ranges.items), .use = use, .wmode = wmode };
}

/// The ranges as `find` needs them: sorted by code length, and within one
/// length disjoint, later definitions replacing earlier ones.
fn disjointRanges(a: Allocator, defined: []const Range) Allocator.Error![]const Range {
    var out: std.ArrayList(Range) = .empty;
    var of_length: std.ArrayList(spans_mod.Span) = .empty;
    for (0..5) |bytes| {
        of_length.clearRetainingCapacity();
        for (defined, 0..) |r, i| {
            if (r.bytes == bytes) try of_length.append(a, .{ .lo = r.lo, .hi = r.hi, .source = @intCast(i) });
        }
        for (try spans_mod.disjoint(a, of_length.items)) |span| {
            const r = defined[span.source];
            try out.append(a, .{ .lo = span.lo, .hi = span.hi, .bytes = r.bytes, .dst = r.dst, .first = r.lo });
        }
    }
    return out.items;
}

/// The predefined CMaps are data that a program or module keeps: a
/// `Provider` answers "the CMap of this name" (table 118), or null. **What it
/// returns must outlive every document.**
pub const Provider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Names the provider in reports. It must outlive them.
        name: []const u8,
        find: *const fn (ptr: *anyopaque, name: []const u8) ?Packed,
        /// The Unicode text (UTF-8) of a CID of the collection `Adobe-<ordering>`
        /// (`Japan1`, `GB1`, `CNS1`, `Korea1` or `KR`), or null: 9.10.2's
        /// `Adobe-<ordering>-UCS2`. The text must outlive every document.
        unicode: *const fn (ptr: *anyopaque, ordering: []const u8, cid: u32) ?[]const u8 = noUnicode,
    };

    fn noUnicode(_: *anyopaque, _: []const u8, _: u32) ?[]const u8 {
        return null;
    }

    pub fn unicode(self: Provider, ordering: []const u8, cid: u32) ?[]const u8 {
        return self.vtable.unicode(self.ptr, ordering, cid);
    }

    pub fn find(self: Provider, name: []const u8) ?Packed {
        return self.vtable.find(self.ptr, name);
    }
};

/// A code space range as stored: `bytes` bytes, bytes in `lo` to `hi` each.
pub const PackedSpace = extern struct { lo: u32, hi: u32, bytes: u32 };

/// A run of codes `lo` to `lo + span`, of CIDs from `cid` on.
pub const PackedRun = extern struct { lo: u32, span: u16, cid: u16 };

/// A CID map held as static, sorted data, so that lookups allocate nothing.
pub const Packed = struct {
    /// The CMap that this one adds to, by name, or empty (`usecmap`).
    use: []const u8 = "",
    wmode: u8 = 0,
    spaces: []align(1) const PackedSpace = &.{},
    /// The runs of codes of 1, 2, 3 and 4 bytes, each sorted by `lo` and disjoint.
    runs: [4][]align(1) const PackedRun = .{ &.{}, &.{}, &.{}, &.{} },

    pub fn cid(self: Packed, code: u32, bytes: u8) ?u32 {
        if (bytes < 1 or bytes > 4) return null;
        const runs = self.runs[bytes - 1];
        // The last run starting at or before the code.
        var lo: usize = 0;
        var hi: usize = runs.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (runs[mid].lo <= code) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        const run = runs[lo - 1];
        const offset = code - run.lo;
        if (offset > run.span) return null;
        return @as(u32, run.cid) + offset;
    }
};

/// The CID runs of a parsed CID map, one slice for each code length of 1 to 4,
/// for a `Packed`: adjacent codes with adjacent CIDs are one run, and a run
/// that is too long for a `u16` span is cut. For a tool that makes the data.
pub fn pack(a: Allocator, m: CMap) Allocator.Error![4][]PackedRun {
    var out: [4]std.ArrayList(PackedRun) = .{ .empty, .empty, .empty, .empty };
    for (m.ranges) |r| {
        if (r.bytes < 1 or r.bytes > 4 or r.dst.len == 0) continue;
        const list = &out[r.bytes - 1];
        // The CID of the first code of this piece, and its end: no CID is past 65535.
        var code: u64 = r.lo;
        var cid: u64 = @as(u64, r.dst[0]) + (r.lo - r.first);
        while (code <= r.hi and cid <= 65535) {
            const room = @min(@as(u64, r.hi) - code, 65535 - cid);
            const span: u64 = @min(room, 65535);
            const next: PackedRun = .{ .lo = @intCast(code), .span = @intCast(span), .cid = @intCast(cid) };
            if (list.items.len > 0) {
                const last = &list.items[list.items.len - 1];
                const end = @as(u64, last.lo) + last.span;
                // CIDs end at 65535, so a merged span cannot pass it.
                if (end + 1 == next.lo and @as(u64, last.cid) + last.span + 1 == next.cid) {
                    last.span += next.span + 1;
                    code += span + 1;
                    cid += span + 1;
                    continue;
                }
            }
            try list.append(a, next);
            code += span + 1;
            cid += span + 1;
        }
    }
    return .{ out[0].items, out[1].items, out[2].items, out[3].items };
}

/// The code space ranges of a parsed CMap, as stored in a `Packed`.
pub fn packSpaces(a: Allocator, m: CMap) Allocator.Error![]PackedSpace {
    const out = try a.alloc(PackedSpace, m.spaces.len);
    for (m.spaces, out) |sp, *slot| slot.* = .{ .lo = sp.lo, .hi = sp.hi, .bytes = sp.bytes };
    return out;
}

/// One of the CMaps of a `Mapping`.
pub const Layer = union(enum) {
    parsed: CMap,
    fixed: Packed,

    fn cid(self: Layer, code: u32, bytes: u8) ?u32 {
        return switch (self) {
            .parsed => |m| m.cid(code, bytes),
            .fixed => |m| m.cid(code, bytes),
        };
    }
};

/// A CMap with the ones it adds to: the first layer that has an entry wins
/// (`usecmap`), and the code space is that of them all.
pub const Mapping = struct {
    layers: []const Layer,
    spaces: []const CodeSpace,
    /// 1 if the first CMap writes vertically.
    wmode: u8 = 0,
    /// A CMap that this one adds to could not be found.
    missing: bool = false,

    pub fn codeLength(self: Mapping, s: []const u8, default: u8) u8 {
        return codeLengthIn(self.spaces, s, default);
    }

    pub fn cid(self: Mapping, code: u32, bytes: u8) ?u32 {
        for (self.layers) |layer| if (layer.cid(code, bytes)) |c| return c;
        return null;
    }
};

/// How many CMaps `usecmap` may chain.
pub const max_chain = 8;

/// `first` with the CMaps it adds to, found through `provider`. A name that
/// cannot be found, or a chain that is too long or loops, ends it with
/// `missing` set.
pub fn resolve(a: Allocator, first: Layer, provider: ?Provider) Allocator.Error!Mapping {
    var layers: std.ArrayList(Layer) = .empty;
    var spaces: std.ArrayList(CodeSpace) = .empty;
    var missing = false;
    var current = first;
    var names: [max_chain][]const u8 = undefined;
    var seen: usize = 0;
    while (true) {
        try layers.append(a, current);
        switch (current) {
            .parsed => |m| try spaces.appendSlice(a, m.spaces),
            .fixed => |m| for (m.spaces) |sp| {
                if (sp.bytes < 1 or sp.bytes > 4) continue;
                try spaces.append(a, .{ .lo = sp.lo, .hi = sp.hi, .bytes = @intCast(sp.bytes) });
            },
        }
        const use = switch (current) {
            .parsed => |m| m.use,
            .fixed => |m| m.use,
        };
        if (use.len == 0) break;
        // Not twice, and not without end.
        var again = false;
        for (names[0..seen]) |name| if (std.mem.eql(u8, name, use)) {
            again = true;
        };
        if (again or seen == max_chain) {
            missing = true;
            break;
        }
        names[seen] = use;
        seen += 1;
        const next = (provider orelse {
            missing = true;
            break;
        }).find(use) orelse {
            missing = true;
            break;
        };
        current = .{ .fixed = next };
    }
    const wmode: u8 = switch (first) {
        .parsed => |m| m.wmode,
        .fixed => |m| m.wmode,
    };
    return .{ .layers = layers.items, .spaces = spaces.items, .wmode = wmode, .missing = missing };
}

test "ToUnicode: bfchar, bfrange, array form, ligature text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\/CIDInit /ProcSet findresource begin 12 dict begin begincmap
        \\1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\2 beginbfchar
        \\<0003> <0020>
        \\<0010> <00660069>
        \\endbfchar
        \\2 beginbfrange
        \\<0020> <0025> <0041>
        \\<0030> <0032> [<0058> <0059> <005A>]
        \\endbfrange
        \\endcmap
    ;
    const m = try parse(a, src);
    var out: std.ArrayList(u8) = .empty;
    try std.testing.expect(try m.unicode(a, 3, 2, &out));
    try std.testing.expectEqualStrings(" ", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(try m.unicode(a, 0x10, 2, &out));
    try std.testing.expectEqualStrings("fi", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(try m.unicode(a, 0x22, 2, &out)); // 0x41 + 2
    try std.testing.expectEqualStrings("C", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(try m.unicode(a, 0x31, 2, &out));
    try std.testing.expectEqualStrings("Y", out.items);
    try std.testing.expect(!(try m.unicode(a, 0x99, 2, &out)));
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x00\x03", 1));
}

test "ToUnicode: one-byte codes and non-BMP text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a, "1 begincodespacerange <00> <FF> endcodespacerange 2 beginbfchar <41> <D83DDE00> <42> <00E9> endbfchar");
    var out: std.ArrayList(u8) = .empty;
    try std.testing.expect(try m.unicode(a, 0x41, 1, &out));
    try std.testing.expectEqualStrings("\u{1F600}", out.items);
    out.clearRetainingCapacity();
    try std.testing.expect(try m.unicode(a, 0x42, 1, &out));
    try std.testing.expectEqualStrings("\u{E9}", out.items);
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x41", 2));
}

test "CID maps: cidchar and cidrange, mixed code lengths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a,
        \\2 begincodespacerange <00> <7F> <8000> <FFFF> endcodespacerange
        \\1 begincidchar <20> 1 endcidchar
        \\2 begincidrange <8140> <817E> 633 <8200> <8210> 1000 endcidrange
    );
    try std.testing.expectEqual(@as(?u32, 1), m.cid(0x20, 1));
    try std.testing.expectEqual(@as(?u32, 633), m.cid(0x8140, 2));
    try std.testing.expectEqual(@as(?u32, 635), m.cid(0x8142, 2));
    try std.testing.expectEqual(@as(?u32, 1005), m.cid(0x8205, 2));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x8300, 2));
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x20\x00", 2));
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x81\x40", 2));
}

test "later definitions override earlier ones; damaged text is tolerated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a, "1 beginbfchar <41> <0058> endbfchar 1 beginbfchar <41> <0059> endbfchar");
    var out: std.ArrayList(u8) = .empty;
    _ = try m.unicode(a, 0x41, 1, &out);
    try std.testing.expect(out.items.len == 1); // one of the two; deterministic
    var prng = std.Random.DefaultPrng.init(3);
    const rnd = prng.random();
    var buf: [200]u8 = undefined;
    for (0..300) |_| {
        for (&buf) |*b| b.* = rnd.int(u8);
        const mm = try parse(a, &buf);
        _ = mm.cid(1, 1);
        out.clearRetainingCapacity();
        _ = try mm.unicode(a, 1, 1, &out);
    }
}

test "ranges wider than their destination type do not overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cids = try parse(a, "1 begincidrange <00000000> <FFFFFFFF> 65535 endcidrange");
    try std.testing.expectEqual(@as(?u32, 65535), cids.cid(0, 4));
    try std.testing.expectEqual(@as(?u32, 0xFFFFFFFF), cids.cid(0xFFFFFFFF, 4));
    const text = try parse(a, "1 beginbfrange <000000> <FFFFFF> <0041> endbfrange");
    var out: std.ArrayList(u8) = .empty;
    try std.testing.expect(try text.unicode(a, 0x010000, 3, &out)); // wraps within one UTF-16 unit
    try std.testing.expectEqualStrings("A", out.items);
    // An upper bound longer than the lower one is not a range.
    const bad = try parse(a, "1 beginbfrange <0041> <FF00000041> <0041> endbfrange 1 begincidrange <0041> <FF00000041> 7 endcidrange");
    try std.testing.expectEqual(@as(usize, 0), bad.ranges.len);
}

test "long malformed tokens and endless codespace ranges stay cheap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Retrying from every byte of these would take minutes.
    for ([_]u8{ '1', '(', '[' }) |c| {
        const src = try a.alloc(u8, 1 << 20);
        @memset(src, c);
        src[src.len - 1] = 'a';
        _ = try parse(a, src);
    }
    // Damage does not hide what follows it.
    const after = try parse(a, "123abc 1 beginbfchar <41> <0042> endbfchar");
    try std.testing.expectEqual(@as(usize, 1), after.ranges.len);
    var spaces: std.ArrayList(u8) = .empty;
    try spaces.appendSlice(a, "1 begincodespacerange ");
    for (0..10_000) |_| try spaces.appendSlice(a, "<00> <01> ");
    const many = try parse(a, spaces.items);
    try std.testing.expectEqual(@as(usize, CMap.max_spaces), many.spaces.len);
}

test "of many repeated definitions the last one wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "0058", "0059" }) |text| {
        try src.appendSlice(a, "200 beginbfchar ");
        for (0..200) |code| try src.print(a, "<{x:0>2}> <{s}> ", .{ code, text });
        try src.appendSlice(a, "endbfchar ");
    }
    const m = try parse(a, src.items);
    for (0..200) |code| {
        var out: std.ArrayList(u8) = .empty;
        try std.testing.expect(try m.unicode(a, @intCast(code), 1, &out));
        try std.testing.expectEqualStrings("Y", out.items);
    }
}

test "a range is found behind any number of ranges inside it, and later ones override" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "1 beginbfrange <0000> <00FF> <0041> endbfrange ");
    for (1..30) |code| try src.print(a, "1 beginbfchar <{x:0>4}> <002A> endbfchar ", .{code});
    // A later range covers an earlier single code.
    try src.appendSlice(a, "1 beginbfchar <0080> <002B> endbfchar 1 beginbfrange <007F> <0081> <0061> endbfrange");
    const m = try parse(a, src.items);
    const want = [_]struct { u32, []const u8 }{ .{ 0, "A" }, .{ 1, "*" }, .{ 29, "*" }, .{ 0x20, "a" }, .{ 0x7E, "\u{bf}" }, .{ 0x7F, "a" }, .{ 0x80, "b" }, .{ 0x81, "c" }, .{ 0x82, "\u{c3}" }, .{ 0xFF, "\u{140}" } };
    for (want) |w| {
        var out: std.ArrayList(u8) = .empty;
        try std.testing.expect(try m.unicode(a, w[0], 2, &out));
        try std.testing.expectEqualStrings(w[1], out.items);
    }
    var out: std.ArrayList(u8) = .empty;
    try std.testing.expect(!try m.unicode(a, 0x100, 2, &out));
    const cids = try parse(a, "1 begincidrange <0000> <FFFF> 100 endcidrange 3 begincidchar <0001> 7 <0002> 8 <0003> 9 endcidchar");
    try std.testing.expectEqual(@as(?u32, 7), cids.cid(1, 2));
    try std.testing.expectEqual(@as(?u32, 150), cids.cid(50, 2));
}

test "ToUnicode destinations: long, unpaired surrogate, empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var long: std.ArrayList(u8) = .empty;
    for (0..24) |i| try long.print(a, "{x:0>4}", .{'a' + i});
    const m = try parse(a, try std.fmt.allocPrint(a, "4 beginbfchar <01> <{s}> <02> <0041D800> <03> <> <04> <D83DDE00> endbfchar 1 beginbfrange <10> <11> <D800> endbfrange", .{long.items}));
    const want = [_]struct { u32, []const u8 }{
        .{ 1, "abcdefghijklmnopqrstuvwx" },
        // The half pair is replaced; what came before it stays.
        .{ 2, "A\u{FFFD}" },
        .{ 3, "" },
        .{ 4, "\u{1F600}" },
        .{ 0x10, "\u{FFFD}" },
    };
    for (want) |w| {
        var out: std.ArrayList(u8) = .empty;
        try std.testing.expect(try m.unicode(a, w[0], 1, &out));
        try std.testing.expectEqualStrings(w[1], out.items);
    }
}

test "an empty text entry in a CID map is not a CID" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "1 beginbfchar <41> <> endbfchar");
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x41, 1));
}

test "code space ranges are matched byte by byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "2 begincodespacerange <8140> <9FFC> <00> <80> endcodespacerange");
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x81\x40", 2));
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x9f\xfc", 2));
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x41\x40", 2));
    // 0x8220 lies between the two numbers, but 0x20 is below 0x40, so it is no
    // valid code. Its first byte begins the two-byte range, whose length it
    // therefore takes (9.7.6.3, b).
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x82\x20", 2));
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x82", 2));
    // A first byte that begins no range takes the shortest length (a).
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\xa0\x40", 2));
}

test "an invalid code takes the length of the range it matches furthest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "4 begincodespacerange <00> <20> <8000> <80ff> <813000> <8130ff> <90000000> <90ffffff> endcodespacerange");
    // Two bytes match the three-byte range, one the two-byte range.
    try std.testing.expectEqual(@as(u8, 3), m.codeLength("\x81\x30\x00\x00", 2));
    // No more is taken than the string has left.
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x81\x30", 2));
    // Only the first byte of <813000> matches.
    try std.testing.expectEqual(@as(u8, 3), m.codeLength("\x81\x99\x00\x00", 2));
    // Nothing begins with 0x50: the shortest.
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x50\x00\x00\x00", 2));
    // Equal partial matches: the shorter codes.
    const tie = try parse(arena.allocator(), "2 begincodespacerange <813000> <8130ff> <8140> <81ff> endcodespacerange");
    try std.testing.expectEqual(@as(u8, 2), tie.codeLength("\x81\x00\x00", 2));
}

test "random programs made of real operators are parsed and looked up safely" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = [_][]const u8{ "begincodespacerange", "endcodespacerange", "beginbfchar", "endbfchar", "beginbfrange", "endbfrange", "begincidchar", "endcidchar", "begincidrange", "endcidrange", "usecmap", "[", "]", "<>", "<00>", "<FF>", "<0000>", "<FFFF>", "<00000000>", "<FFFFFFFF>", "<D800>", "<DFFF0041>", "0", "65535", "-1", "99999999999999999999", "/Name", "(" };
    var prng = std.Random.DefaultPrng.init(21);
    const rnd = prng.random();
    var src: std.ArrayList(u8) = .empty;
    var mapped: usize = 0;
    for (0..3000) |_| {
        src.clearRetainingCapacity();
        for (0..rnd.uintLessThan(usize, 40)) |_| {
            // Mostly operands, so that complete entries are common.
            if (rnd.boolean()) {
                try src.print(a, "<{x:0>2}{x:0>2}> ", .{ rnd.int(u8) % 3, rnd.int(u8) });
            } else try src.print(a, "{s} ", .{words[rnd.uintLessThan(usize, words.len)]});
        }
        const m = try parse(a, src.items);
        for ([_]u32{ 0, 1, 0x41, 0xFF, 0x100, 0xFFFF, 0xFFFFFFFF, rnd.int(u32), rnd.int(u8) }) |code| {
            for (1..5) |bytes| {
                _ = m.cid(code, @intCast(bytes));
                var out: std.ArrayList(u8) = .empty;
                mapped += @intFromBool(try m.unicode(a, code, @intCast(bytes), &out));
                try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
            }
        }
        _ = m.codeLength("\x01\x02\x03\x04", 2);
    }
    // The programs do define something.
    try std.testing.expect(mapped > 100);
}

const TestProvider = struct {
    maps: []const struct { name: []const u8, map: Packed },

    fn find(ptr: *anyopaque, name: []const u8) ?Packed {
        const self: *TestProvider = @ptrCast(@alignCast(ptr));
        for (self.maps) |m| if (std.mem.eql(u8, m.name, name)) return m.map;
        return null;
    }

    fn provider(self: *TestProvider) Provider {
        return .{ .ptr = self, .vtable = &.{ .name = "test", .find = find } };
    }
};

test "usecmap and WMode are read from a CMap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a, "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /Base-H usecmap /CMapName /X def /WMode 1 def 1 begincidchar <41> 7 endcidchar endcmap");
    try std.testing.expectEqualStrings("Base-H", m.use);
    try std.testing.expectEqual(@as(u8, 1), m.wmode);
    const plain = try parse(a, "/WMode 0 def 1 begincidchar <41> 7 endcidchar");
    try std.testing.expectEqualStrings("", plain.use);
    try std.testing.expectEqual(@as(u8, 0), plain.wmode);
    // A name before the word is the one taken, and WMode takes only its number.
    const odd = try parse(a, "/Other (x) /Real usecmap /WMode (y) 1");
    try std.testing.expectEqualStrings("Real", odd.use);
    try std.testing.expectEqual(@as(u8, 0), odd.wmode);
}

test "static CMaps: runs of codes, mixed lengths, and a CMap added to another" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A base: one-byte 20 to 7E from CID 1, and two-byte 8140 to 817E from 633.
    const base_spaces = [_]PackedSpace{ .{ .lo = 0x00, .hi = 0x80, .bytes = 1 }, .{ .lo = 0x8140, .hi = 0xFEFE, .bytes = 2 } };
    const base_one = [_]PackedRun{.{ .lo = 0x20, .span = 0x5E, .cid = 1 }};
    const base_two = [_]PackedRun{ .{ .lo = 0x8140, .span = 0x3E, .cid = 633 }, .{ .lo = 0x8200, .span = 16, .cid = 1000 } };
    var base_runs: [4][]align(1) const PackedRun = .{ &base_one, &base_two, &.{}, &.{} };
    _ = &base_runs;
    // A vertical one: a different CID for 0x8141, and nothing else.
    const over_two = [_]PackedRun{.{ .lo = 0x8141, .span = 0, .cid = 7791 }};
    var provider: TestProvider = .{ .maps = &.{.{ .name = "Base-H", .map = .{ .spaces = &base_spaces, .runs = .{ &base_one, &base_two, &.{}, &.{} } } }} };
    const over: Packed = .{ .use = "Base-H", .wmode = 1, .runs = .{ &.{}, &over_two, &.{}, &.{} } };
    const m = try resolve(a, .{ .fixed = over }, provider.provider());
    try std.testing.expect(!m.missing);
    try std.testing.expectEqual(@as(u8, 1), m.wmode);
    try std.testing.expectEqual(@as(usize, 2), m.layers.len);
    // The first layer wins.
    try std.testing.expectEqual(@as(?u32, 7791), m.cid(0x8141, 2));
    try std.testing.expectEqual(@as(?u32, 633), m.cid(0x8140, 2));
    try std.testing.expectEqual(@as(?u32, 635), m.cid(0x8142, 2));
    try std.testing.expectEqual(@as(?u32, 1016), m.cid(0x8210, 2));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x8211, 2));
    try std.testing.expectEqual(@as(?u32, 1), m.cid(0x20, 1));
    try std.testing.expectEqual(@as(?u32, 0x5F), m.cid(0x7E, 1));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x7F, 1));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x20, 2));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x20, 5));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0x20, 0));
    // The code space is the base's, and the string is cut where it says.
    try std.testing.expectEqual(@as(u8, 1), m.codeLength("\x41\x42", 2));
    try std.testing.expectEqual(@as(u8, 2), m.codeLength("\x81\x41", 2));
    // A parsed CMap in front of a static one.
    const parsed = try parse(a, "/Base-H usecmap 1 begincidchar <8142> 9000 endcidchar");
    const both = try resolve(a, .{ .parsed = parsed }, provider.provider());
    try std.testing.expectEqual(@as(?u32, 9000), both.cid(0x8142, 2));
    try std.testing.expectEqual(@as(?u32, 633), both.cid(0x8140, 2));
}

test "a CMap that cannot be completed is marked, and chains are bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // No provider, an unknown name, a loop, and a chain of nine.
    const named = try parse(a, "/Nowhere usecmap 1 begincidchar <41> 7 endcidchar");
    const none = try resolve(a, .{ .parsed = named }, null);
    try std.testing.expect(none.missing);
    try std.testing.expectEqual(@as(?u32, 7), none.cid(0x41, 1));
    var empty: TestProvider = .{ .maps = &.{} };
    try std.testing.expect((try resolve(a, .{ .parsed = named }, empty.provider())).missing);

    var loop: TestProvider = .{ .maps = &.{ .{ .name = "A", .map = .{ .use = "B" } }, .{ .name = "B", .map = .{ .use = "A" } } } };
    const looping = try resolve(a, .{ .fixed = .{ .use = "A" } }, loop.provider());
    try std.testing.expect(looping.missing);
    try std.testing.expectEqual(@as(usize, 3), looping.layers.len);

    var chain: TestProvider = .{ .maps = &.{
        .{ .name = "M1", .map = .{ .use = "M2" } }, .{ .name = "M2", .map = .{ .use = "M3" } },
        .{ .name = "M3", .map = .{ .use = "M4" } }, .{ .name = "M4", .map = .{ .use = "M5" } },
        .{ .name = "M5", .map = .{ .use = "M6" } }, .{ .name = "M6", .map = .{ .use = "M7" } },
        .{ .name = "M7", .map = .{ .use = "M8" } }, .{ .name = "M8", .map = .{ .use = "M9" } },
        .{ .name = "M9", .map = .{} },
    } };
    // The first and eight more: M9 is the ninth, past the limit.
    const long = try resolve(a, .{ .fixed = .{ .use = "M1" } }, chain.provider());
    try std.testing.expect(long.missing);
    try std.testing.expectEqual(@as(usize, max_chain + 1), long.layers.len);
    // Seven are fine: the chain ends at M8's end.
    const fits = try resolve(a, .{ .fixed = .{ .use = "M3" } }, chain.provider());
    try std.testing.expect(!fits.missing);
}

test "a static CMap's runs are bounded by their span" {
    const run = [_]PackedRun{.{ .lo = 0xFFFF_FF00, .span = 0xFFFF, .cid = 0xFFFF }};
    const m: Packed = .{ .runs = .{ &.{}, &.{}, &.{}, &run } };
    // The end of the code range and of the CID range do not overflow.
    try std.testing.expectEqual(@as(?u32, 0xFFFF + 0xFF), m.cid(0xFFFF_FFFF, 4));
    try std.testing.expectEqual(@as(?u32, 0xFFFF), m.cid(0xFFFF_FF00, 4));
    try std.testing.expectEqual(@as(?u32, null), m.cid(0xFFFF_FEFF, 4));
}

test "packing a CID map keeps every code's CID, and merges neighbours" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a,
        \\2 begincodespacerange <00> <7F> <8140> <FEFE> endcodespacerange
        \\3 begincidrange <20> <40> 1 <41> <5A> 34 <5C> <7E> 100 endcidrange
        \\2 begincidchar <8140> 633 <8141> 634 endcidchar
        \\2 begincidrange <8142> <817E> 635 <8200> <9FFF> 60000 endcidrange
        \\1 begincidrange <01020300> <010203FF> 300 endcidrange
        \\1 begincidchar <0000> 9 endcidchar
    );
    const runs = try pack(a, m);
    const packed_map: Packed = .{ .runs = .{ runs[0], runs[1], runs[2], runs[3] } };
    // 20 to 5A is one run (5C to 7E the other), and 0000, 8140 to 817E and 8200 on
    // make three of two bytes: the neighbours were merged.
    try std.testing.expectEqual(@as(usize, 2), runs[0].len);
    try std.testing.expectEqual(@as(usize, 3), runs[1].len);
    // Every code of every length agrees with the map it came from.
    for (0..0x100) |code| try std.testing.expectEqual(m.cid(@intCast(code), 1), packed_map.cid(@intCast(code), 1));
    for (0..0x10000) |code| {
        // The parsed map can say CIDs past 65535, where no glyph is; the packed one does not.
        const want = m.cid(@intCast(code), 2);
        try std.testing.expectEqual(if (want != null and want.? > 65535) null else want, packed_map.cid(@intCast(code), 2));
    }
    for (0x01020200..0x01020400) |code| try std.testing.expectEqual(m.cid(@intCast(code), 4), packed_map.cid(@intCast(code), 4));
    // The 2-byte run of CIDs from 60000 stops at 65535, where a CID ends.
    try std.testing.expectEqual(@as(?u32, 65535), packed_map.cid(0x8200 + 5535, 2));
    try std.testing.expectEqual(@as(?u32, null), packed_map.cid(0x8200 + 5536, 2));
    const sp = try packSpaces(a, m);
    try std.testing.expectEqual(@as(usize, 2), sp.len);
    try std.testing.expectEqual(@as(u32, 2), sp[1].bytes);
}

test "a long range is cut into spans, and still agrees" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try parse(a, "1 begincidrange <00000000> <0003FFFF> 0 endcidrange");
    const runs = try pack(a, m);
    const packed_map: Packed = .{ .runs = .{ runs[0], runs[1], runs[2], runs[3] } };
    // CIDs end at 65535, so only the first 65536 codes have one.
    try std.testing.expectEqual(@as(usize, 1), runs[3].len);
    for ([_]u32{ 0, 1, 255, 65535 }) |code| try std.testing.expectEqual(m.cid(code, 4), packed_map.cid(code, 4));
    try std.testing.expectEqual(@as(?u32, null), packed_map.cid(65536, 4));
}

test "WMode other than 1 is horizontal, and adjacent codes with other CIDs are not merged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "/WMode 2 def", "/WMode 255 def", "/WMode -1 def", "/WMode 99999999999 def" }) |text| {
        try std.testing.expectEqual(@as(u8, 0), (try parse(a, text)).wmode);
    }
    try std.testing.expectEqual(@as(u8, 1), (try parse(a, "/WMode 1 def")).wmode);
    const m = try parse(a, "2 begincidrange <41> <42> 1 <43> <44> 100 endcidrange");
    const runs = try pack(a, m);
    try std.testing.expectEqual(@as(usize, 2), runs[0].len);
    const packed_map: Packed = .{ .runs = .{ runs[0], &.{}, &.{}, &.{} } };
    try std.testing.expectEqual(@as(?u32, 2), packed_map.cid(0x42, 1));
    try std.testing.expectEqual(@as(?u32, 100), packed_map.cid(0x43, 1));
}
