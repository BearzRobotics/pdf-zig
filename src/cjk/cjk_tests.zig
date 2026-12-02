// SPDX-License-Identifier: LGPL-2.0-or-later
//! `pdf_cjk` against the files it was made from: every CMap of table 118, with
//! those that it adds to, must give the same CID for the same code as parsing
//! Adobe's text does. Run with `zig build test -Dcjk=true`.

const std = @import("std");
const testing = std.testing;
const pdf = @import("pdf");
const cjk = @import("pdf_cjk");
const names = @import("names.zig");
const options = @import("build_options");
const cmap = pdf.cmap;

const collections = [_][]const u8{ "Adobe-Japan1-7", "Adobe-GB1-6", "Adobe-CNS1-7", "Adobe-Korea1-2", "Adobe-KR-9" };

/// Adobe's text of a CMap, parsed.
fn source(a: std.mem.Allocator, name: []const u8) !cmap.CMap {
    for (collections) |collection| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}/CMap/{s}", .{ options.cmap_resources, collection, name });
        const text = std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(16 << 20)) catch continue;
        return cmap.parse(a, text);
    }
    return error.NotFound;
}

/// The CID of `code` by Adobe's text alone: the CMap, then those it adds to.
fn reference(a: std.mem.Allocator, name: []const u8, code: u32, bytes: u8, cache: *std.StringHashMapUnmanaged(cmap.CMap)) !?u32 {
    var at = name;
    for (0..cmap.max_chain + 1) |_| {
        const m = cache.get(at) orelse blk: {
            const parsed = try source(a, at);
            try cache.put(a, at, parsed);
            break :blk parsed;
        };
        if (m.cid(code, bytes)) |c| return if (c > 65535) null else c;
        if (m.use.len == 0) return null;
        at = m.use;
    }
    return null;
}

test "every name of table 118 is there, and the vertical ones say so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider = cjk.provider();
    for (names.table118) |name| {
        const packed_map = provider.find(name) orelse {
            std.debug.print("missing: {s}\n", .{name});
            return error.MissingName;
        };
        const vertical = name[name.len - 1] == 'V';
        try testing.expectEqual(@as(u8, if (vertical) 1 else 0), packed_map.wmode);
        // Whatever it adds to is there too, and it has a code space.
        const m = try cmap.resolve(a, .{ .fixed = packed_map }, provider);
        try testing.expect(!m.missing);
        try testing.expect(m.spaces.len > 0);
    }
    try testing.expect(cjk.count() >= names.table118.len);
    try testing.expect(provider.find("Identity-H") == null);
    try testing.expect(provider.find("") == null);
    try testing.expect(provider.find("90ms-RKSJ") == null);
    try testing.expect(std.mem.indexOf(u8, cjk.notice(), "Adobe") != null);
}

test "spot checks from Adobe's files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider = cjk.provider();
    const Check = struct { []const u8, u32, u8, ?u32 };
    for ([_]Check{
        .{ "90ms-RKSJ-H", 0x20, 1, 231 },
        .{ "90ms-RKSJ-H", 0x8140, 2, 633 },
        .{ "90ms-RKSJ-H", 0x817E, 2, 633 + 0x3E },
        .{ "UniJIS-UCS2-H", 0x0020, 2, 1 },
        .{ "UniJIS-UCS2-H", 0x3000, 2, 633 },
        .{ "UniJIS-UCS2-H", 0x4E00, 2, 1200 },
        // The vertical map adds to the horizontal: what it does not say is the same.
        .{ "UniJIS-UCS2-V", 0x4E00, 2, 1200 },
        .{ "V", 0x2121, 2, 633 },
        .{ "H", 0x2121, 2, 633 },
        .{ "GBK2K-H", 0xA1A1, 2, 96 },
    }) |c| {
        const m = try cmap.resolve(a, .{ .fixed = provider.find(c[0]).? }, provider);
        try testing.expectEqual(c[3], m.cid(c[1], c[2]));
    }
    // A vertical map gives other CIDs to some codes.
    const h = try cmap.resolve(a, .{ .fixed = provider.find("UniJIS-UCS2-H").? }, provider);
    const v = try cmap.resolve(a, .{ .fixed = provider.find("UniJIS-UCS2-V").? }, provider);
    var different: usize = 0;
    for (0..0x10000) |code| {
        if (h.cid(@intCast(code), 2) != v.cid(@intCast(code), 2)) different += 1;
    }
    try testing.expect(different > 10 and different < 500);
}

test "the data gives the CID that Adobe's text gives, for every code" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const provider = cjk.provider();
    var cache: std.StringHashMapUnmanaged(cmap.CMap) = .empty;
    var compared: usize = 0;
    for (names.table118) |name| {
        const m = try cmap.resolve(a, .{ .fixed = provider.find(name).? }, provider);
        // All one- and two-byte codes.
        for (0..0x100) |code| {
            try testing.expectEqual(try reference(a, name, @intCast(code), 1, &cache), m.cid(@intCast(code), 1));
        }
        for (0..0x10000) |code| {
            try testing.expectEqual(try reference(a, name, @intCast(code), 2, &cache), m.cid(@intCast(code), 2));
        }
        compared += 0x10100;
        // And the codes of the longer lengths, at the ends of every range and next to them.
        var at: []const u8 = name;
        for (0..cmap.max_chain + 1) |_| {
            const parsed = cache.get(at).?;
            for (parsed.ranges) |r| {
                if (r.bytes < 3) continue;
                for ([_]u32{ r.lo -| 1, r.lo, r.lo +| 1, r.hi -| 1, r.hi, r.hi +| 1 }) |code| {
                    try testing.expectEqual(try reference(a, name, code, r.bytes, &cache), m.cid(code, r.bytes));
                    compared += 1;
                }
            }
            if (parsed.use.len == 0) break;
            at = parsed.use;
        }
    }
    try testing.expect(compared > names.table118.len * 0x10000);
}

test "lookups of the wrong length or of nothing do not fail" {
    const provider = cjk.provider();
    const m = provider.find("90ms-RKSJ-H").?;
    try testing.expectEqual(@as(?u32, null), m.cid(0, 0));
    try testing.expectEqual(@as(?u32, null), m.cid(0x20, 5));
    try testing.expectEqual(@as(?u32, null), m.cid(0xFFFF_FFFF, 4));
    try testing.expectEqual(@as(?u32, null), m.cid(0x20, 2));
}
