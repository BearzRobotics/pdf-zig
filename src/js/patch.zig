// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Run by the build: writes QuickJS-ng's `quickjs.c` with the fixes below
//! (decision 0026). Each must be found exactly once, so that another release
//! does not build unpatched without anyone looking.
//!
//!     patch IN OUT

const std = @import("std");

const Fix = struct { why: []const u8, old: []const u8, new: []const u8 };

const fixes = [_]Fix{
    .{
        .why = "resolve_labels moves bytes of a buffer that an allocation failure cut short",
        .old = "    patch_offsets = 0;\n    for (i = 0, jp = s->jump_slots; i < s->jump_count; i++, jp++) {",
        .new = "    patch_offsets = 0;\n    for (i = 0, jp = s->jump_slots; !dbuf_error(&bc_out) && i < s->jump_count; i++, jp++) {",
    },
    .{
        .why = "resolve_labels writes jump targets past the end of that buffer",
        .old = "                    re_next = re->next;\n                    switch (re->size) {\n                    case 4:\n                        put_u32(bc_out.buf + re->addr, diff);",
        .new = "                    re_next = re->next;\n                    switch (dbuf_error(&bc_out) ? 0 : re->size) {\n                    case 4:\n                        put_u32(bc_out.buf + re->addr, diff);",
    },
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    var source: []const u8 = try cwd.readFileAlloc(init.io, args[1], a, .limited(16 << 20));
    for (fixes) |f| {
        const found = std.mem.count(u8, source, f.old);
        if (found != 1) {
            std.debug.print("patch: found {d} times, not once: {s}\n", .{ found, f.why });
            std.process.exit(1);
        }
        source = try std.mem.replaceOwned(u8, a, source, f.old, f.new);
    }
    try cwd.writeFile(init.io, .{ .sub_path = args[2], .data = source });
}
