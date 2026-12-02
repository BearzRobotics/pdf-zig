// SPDX-License-Identifier: LGPL-2.0-or-later
//! `pdf_cjk`: the predefined CMaps of Chinese, Japanese and Korean fonts
//! (ISO 32000-1 table 118), as a `pdf.cmap.Provider` (decision 0010).
//!
//! The data is made when the module is built (`-Dcjk=true`), from Adobe's
//! `cmap-resources` by `generate.zig`. **It is Adobe's, under BSD-3-Clause:** a
//! program that includes it must carry `notice()` with it (in its
//! documentation or in what it shows of its licences).
//!
//!     const cjk = @import("pdf_cjk");
//!     var doc = try pdf.Document.open(gpa, bytes, .{ .cmaps = cjk.provider() });

const std = @import("std");
const builtin = @import("builtin");
const pdf = @import("pdf");
const cmap = pdf.cmap;

comptime {
    // The runs are used as they lie in the data.
    if (builtin.cpu.arch.endian() != .little) @compileError("pdf_cjk's data is little-endian");
}

const data = @embedFile("cjk.bin");

/// Never read: the provider has no state.
var no_state: u8 = 0;

const vtable: cmap.Provider.VTable = .{ .name = "pdf_cjk", .find = find };

pub fn provider() cmap.Provider {
    return .{ .ptr = &no_state, .vtable = &vtable };
}

/// A reader of the data, which stops at its end.
const Reader = struct {
    pos: usize,

    fn int(self: *Reader, comptime T: type) ?T {
        const size = @divExact(@bitSizeOf(T), 8);
        if (data.len - self.pos < size) return null;
        defer self.pos += size;
        return std.mem.readInt(T, data[self.pos..][0..size], .little);
    }

    fn bytes(self: *Reader, n: usize) ?[]const u8 {
        if (data.len - self.pos < n) return null;
        defer self.pos += n;
        return data[self.pos..][0..n];
    }

    fn items(self: *Reader, comptime T: type, n: usize) ?[]align(1) const T {
        const taken = self.bytes(std.math.mul(usize, n, @sizeOf(T)) catch return null) orelse return null;
        return @as([*]align(1) const T, @ptrCast(taken.ptr))[0..n];
    }
};

/// Adobe's licence text for the data.
pub fn notice() []const u8 {
    var r: Reader = .{ .pos = 8 };
    const length = r.int(u32) orelse return "";
    return r.bytes(length) orelse "";
}

/// The number of CMaps.
pub fn count() usize {
    var r: Reader = .{ .pos = 8 };
    const length = r.int(u32) orelse return 0;
    r.pos += length;
    return r.int(u32) orelse 0;
}

fn find(_: *anyopaque, name: []const u8) ?cmap.Packed {
    var r: Reader = .{ .pos = 8 };
    const length = r.int(u32) orelse return null;
    r.pos += length;
    const n = r.int(u32) orelse return null;
    var offset: ?u32 = null;
    for (0..n) |_| {
        const len = r.int(u8) orelse return null;
        const entry = r.bytes(len) orelse return null;
        const at = r.int(u32) orelse return null;
        if (std.mem.eql(u8, entry, name)) offset = at;
    }
    r = .{ .pos = offset orelse return null };
    const use_len = r.int(u8) orelse return null;
    const use = r.bytes(use_len) orelse return null;
    const wmode = r.int(u8) orelse return null;
    const n_spaces = r.int(u32) orelse return null;
    const spaces = r.items(cmap.PackedSpace, n_spaces) orelse return null;
    var out: cmap.Packed = .{ .use = use, .wmode = wmode, .spaces = spaces };
    for (&out.runs) |*of_length| {
        const runs = r.int(u32) orelse return null;
        of_length.* = r.items(cmap.PackedRun, runs) orelse return null;
    }
    return out;
}
