// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Makes the data of `pdf_cjk` (decision 0010): the predefined CMaps of ISO
//! 32000-1 table 118, and those they `usecmap`, read from Adobe's
//! `cmap-resources` (BSD-3-Clause) and packed as `cmap.Packed` wants them.
//!
//!     generate CMAP_RESOURCES_DIR MAPPING_RESOURCES_DIR OUTPUT
//!
//! The format of OUTPUT, all numbers little-endian:
//!
//!     "PZCM", u32 version (2), u32 offset of the Unicode section,
//!     u32 notice length and Adobe's licence texts,
//!     u32 number of maps, and for each, sorted by name:
//!         u8 name length, name, u32 offset of its body from the start of the file,
//!     and each body:
//!         u8 length of the name of the CMap it adds to, that name, u8 WMode,
//!         u32 number of code space ranges and each as three u32 (lo, hi, bytes),
//!         for the code lengths 1 to 4: u32 number of runs, and each as
//!         u32 first code, u16 span, u16 first CID,
//!     and at the Unicode section (the CID to Unicode CMaps of 9.10.2):
//!         u32 number of collections, and for each u8 length of the ordering, the
//!         ordering (Japan1, GB1, CNS1, Korea1, KR), u32 offset of its body from the
//!         start of the file; each body: u32 number of CIDs n, u32 offsets[n + 1]
//!         into the UTF-8 text that follows (an empty one has no Unicode), u32 length
//!         of that text, and the text.

const std = @import("std");
const cmap = @import("cmap");

const names = @import("names.zig").table118;

/// Where each collection's CMaps are in the release.
const unicode_orderings = [_][]const u8{ "Japan1", "GB1", "CNS1", "Korea1", "KR" };

const collections = [_][]const u8{ "Adobe-Japan1-7", "Adobe-GB1-6", "Adobe-CNS1-7", "Adobe-Korea1-2", "Adobe-KR-9" };

const max_file_bytes = 16 << 20;

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) {
        std.debug.print("usage: generate CMAP_RESOURCES_DIR MAPPING_RESOURCES_DIR OUTPUT\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const notice_cmaps = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/LICENSE.md", .{args[1]}), a, .limited(1 << 20));
    const notice_mapping = try cwd.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/LICENSE.txt", .{args[2]}), a, .limited(1 << 20));
    const notice = try std.fmt.allocPrint(a, "{s}\n\n----\n\n{s}", .{ notice_cmaps, notice_mapping });

    var maps: std.StringArrayHashMapUnmanaged(cmap.CMap) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.appendSlice(a, &names);
    while (queue.pop()) |name| {
        if (maps.contains(name)) continue;
        const text = find(a, io, args[1], name) orelse {
            std.debug.print("generate: {s} is not in {s}\n", .{ name, args[1] });
            return 1;
        };
        const parsed = try cmap.parse(a, text);
        if (name.len > 255 or parsed.use.len > 255) return error.NameTooLong;
        try maps.put(a, name, parsed);
        if (parsed.use.len > 0) try queue.append(a, parsed.use);
    }
    const Order = struct {
        keys: []const []const u8,

        pub fn lessThan(self: @This(), x: usize, y: usize) bool {
            return std.mem.lessThan(u8, self.keys[x], self.keys[y]);
        }
    };
    maps.sort(Order{ .keys = maps.keys() });

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "PZCM");
    try int(a, &out, u32, 2);
    const unicode_offset_at = out.items.len;
    try int(a, &out, u32, 0);
    try int(a, &out, u32, @intCast(notice.len));
    try out.appendSlice(a, notice);
    try int(a, &out, u32, @intCast(maps.count()));
    // The index, whose offsets are known once its length is.
    var index_size: usize = 0;
    for (maps.keys()) |name| index_size += 1 + name.len + 4;
    var body: std.ArrayList(u8) = .empty;
    const body_start = out.items.len + index_size;
    for (maps.keys()) |name| {
        const m = maps.get(name).?;
        try out.append(a, @intCast(name.len));
        try out.appendSlice(a, name);
        try int(a, &out, u32, @intCast(body_start + body.items.len));
        try body.append(a, @intCast(m.use.len));
        try body.appendSlice(a, m.use);
        try body.append(a, m.wmode);
        const spaces = try cmap.packSpaces(a, m);
        try int(a, &body, u32, @intCast(spaces.len));
        for (spaces) |sp| for ([_]u32{ sp.lo, sp.hi, sp.bytes }) |v| try int(a, &body, u32, v);
        const runs = try cmap.pack(a, m);
        for (runs) |of_length| {
            try int(a, &body, u32, @intCast(of_length.len));
            for (of_length) |run| {
                try int(a, &body, u32, run.lo);
                try int(a, &body, u16, run.span);
                try int(a, &body, u16, run.cid);
            }
        }
    }
    try out.appendSlice(a, body.items);

    // The Unicode section.
    std.mem.writeInt(u32, out.items[unicode_offset_at..][0..4], @intCast(out.items.len), .little);
    try int(a, &out, u32, unicode_orderings.len);
    var uindex_size: usize = 0;
    for (unicode_orderings) |o| uindex_size += 1 + o.len + 4;
    var ubodies: std.ArrayList(u8) = .empty;
    const ubody_start = out.items.len + uindex_size;
    for (unicode_orderings) |ordering| {
        try out.append(a, @intCast(ordering.len));
        try out.appendSlice(a, ordering);
        try int(a, &out, u32, @intCast(ubody_start + ubodies.items.len));
        const path = try std.fmt.allocPrint(a, "{s}/pdf2unicode/Adobe-{s}-UCS2", .{ args[2], ordering });
        const text = try cwd.readFileAlloc(io, path, a, .limited(max_file_bytes));
        const m = try cmap.parse(a, text);
        // The CMap is from CIDs (two bytes) to UTF-16.
        var texts: std.ArrayList(u8) = .empty;
        var offsets: std.ArrayList(u32) = .empty;
        var tmp: std.ArrayList(u8) = .empty;
        for (0..65536) |cid| {
            try offsets.append(a, @intCast(texts.items.len));
            tmp.clearRetainingCapacity();
            if (try m.unicode(a, @intCast(cid), 2, &tmp)) try texts.appendSlice(a, tmp.items);
        }
        // Cut the table where the last CID with text is.
        var n: usize = 65536;
        while (n > 0 and offsets.items[n - 1] == texts.items.len) n -= 1;
        try offsets.append(a, @intCast(texts.items.len));
        try int(a, &ubodies, u32, @intCast(n));
        for (offsets.items[0..n]) |o| try int(a, &ubodies, u32, o);
        try int(a, &ubodies, u32, @intCast(texts.items.len));
        try int(a, &ubodies, u32, @intCast(texts.items.len));
        try ubodies.appendSlice(a, texts.items);
    }
    try out.appendSlice(a, ubodies.items);
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = out.items });
    std.debug.print("generate: {d} CMaps, {d} bytes\n", .{ maps.count(), out.items.len });
    return 0;
}

fn find(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?[]const u8 {
    for (collections) |collection| {
        const path = std.fmt.allocPrint(a, "{s}/{s}/CMap/{s}", .{ dir, collection, name }) catch return null;
        return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes)) catch continue;
    }
    return null;
}

fn int(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(a, &bytes);
}
