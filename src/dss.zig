// SPDX-License-Identifier: LGPL-2.0-or-later
//! The validation data a file carries for its signatures: the Document Security
//! Store (ETSI EN 319 142-1 V1.1.1, 5.4.2; not part of ISO 32000-1).
//!
//! **Nothing here is trusted or checked.** Certificates may only help to build
//! a chain; revocation data counts only after its own signature and dates are
//! verified. The store is usually added after signing, so no signature covers
//! it. `VRI`, which only sorts the same data by signature, is not read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");

const Document = document.Document;
const Dict = object.Dict;

/// Entries looked at in each of the three arrays.
pub const max_items = 1024;
/// The largest certificate, list or response taken, decoded.
pub const max_item_bytes = 8 << 20;
/// Decoding done for one store, whether or not its result is kept.
pub const max_total_bytes = 64 << 20;

pub const Store = struct {
    /// Each is meant to be one DER certificate, CRL or OCSP response.
    certificates: []const []const u8 = &.{},
    crls: []const []const u8 = &.{},
    ocsps: []const []const u8 = &.{},
    /// False if something the file lists was left out: too large, too many, or
    /// not a stream that can be read.
    complete: bool = true,
};

/// The store of `doc`, empty if it has none. A stream that several entries name
/// is taken once. Allocate from an arena; nothing borrows from the document.
pub fn read(a: Allocator, doc: *Document) Allocator.Error!Store {
    var store: Store = .{};
    const catalog = doc.catalog() orelse return store;
    const dss = doc.getDict(catalog, "DSS") orelse return store;

    var scratch = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
    defer scratch.deinit();
    var left: usize = max_total_bytes;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(doc.arena.child_allocator);

    const limit = doc.options.max_stream_bytes;
    doc.options.max_stream_bytes = @min(limit, max_item_bytes);
    defer doc.options.max_stream_bytes = limit;

    inline for (.{ .{ "Certs", "certificates" }, .{ "CRLs", "crls" }, .{ "OCSPs", "ocsps" } }) |pair| {
        var found: std.ArrayList([]const u8) = .empty;
        const items = doc.getArray(dss, pair[0]) orelse &.{};
        if (items.len > max_items) store.complete = false;
        for (items[0..@min(items.len, max_items)]) |item| {
            // Streams are always indirect objects.
            if (item != .ref) {
                store.complete = false;
                continue;
            }
            if ((try seen.getOrPut(doc.arena.child_allocator, item.ref.num)).found_existing) continue;
            const value = doc.resolve(item);
            if (value != .stream or left == 0) {
                store.complete = false;
                continue;
            }
            _ = scratch.reset(.retain_capacity);
            const decoded = doc.decodeStreamIn(scratch.allocator(), value.stream) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // How far it got is not known: count the most it could have.
                left -|= max_item_bytes;
                store.complete = false;
                continue;
            };
            const cost = @max(decoded.work, decoded.data.len);
            // An image codec left over means the bytes are not what is listed.
            if (cost > left or decoded.rest.len > 0 or decoded.data.len == 0 or decoded.data.len > max_item_bytes) {
                left -|= cost;
                store.complete = false;
                continue;
            }
            left -= cost;
            try found.append(a, try a.dupe(u8, decoded.data));
        }
        @field(store, pair[1]) = found.items;
    }
    try doc.checkMemory(0);
    return store;
}

// ---- tests -------------------------------------------------------------------------------------------

const testing = std.testing;
const buildFile = @import("interp_tests.zig").buildFile;

fn storeOf(a: Allocator, dss: []const u8, extra: []const []const u8) !Store {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(a, &.{
        try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{dss}),
        "<< /Type /Pages /Kids [] /Count 0 >>",
    });
    try bodies.appendSlice(a, extra);
    var doc = try Document.open(a, try buildFile(a, bodies.items), .{});
    return read(a, &doc);
}

fn stream(a: Allocator, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ data.len, data });
}

test "the three arrays are read, each stream once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try storeOf(a, "/DSS << /Certs [3 0 R 4 0 R 3 0 R] /CRLs [5 0 R] /OCSPs [6 0 R] /VRI << >> >>", &.{
        try stream(a, "first"), try stream(a, "second"), try stream(a, "a list"), try stream(a, "a response"),
    });
    try testing.expect(found.complete);
    try testing.expectEqual(@as(usize, 2), found.certificates.len);
    try testing.expectEqualStrings("second", found.certificates[1]);
    try testing.expectEqualStrings("a list", found.crls[0]);
    try testing.expectEqualStrings("a response", found.ocsps[0]);
    const none = try storeOf(a, "", &.{});
    try testing.expect(none.complete and none.certificates.len == 0);
}

test "what cannot be taken is left out and said to be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A string, a direct value, a missing object, an empty stream and a filter
    // that is not one of data.
    for ([_][]const u8{ "(no)", "7", "9 0 R", "3 0 R", "4 0 R" }) |entry| {
        const found = try storeOf(a, try std.fmt.allocPrint(a, "/DSS << /Certs [{s} 5 0 R] >>", .{entry}), &.{
            try stream(a, ""), "<< /Length 2 /Filter /DCTDecode >>\nstream\nxx\nendstream", try stream(a, "kept"),
        });
        errdefer std.debug.print("entry {s}\n", .{entry});
        try testing.expect(!found.complete);
        try testing.expectEqual(@as(usize, 1), found.certificates.len);
    }
    var many: std.ArrayList(u8) = .empty;
    for (0..max_items + 1) |_| try many.appendSlice(a, "3 0 R ");
    const crowd = try storeOf(a, try std.fmt.allocPrint(a, "/DSS << /CRLs [{s}] >>", .{many.items}), &.{try stream(a, "one")});
    try testing.expect(!crowd.complete);
    try testing.expectEqual(@as(usize, 1), crowd.crls.len);
}

test "large and many streams stay within the budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, max_item_bytes + 1);
    @memset(big, 'x');
    const too_big = try storeOf(a, "/DSS << /Certs [3 0 R] >>", &.{try stream(a, big)});
    try testing.expect(!too_big.complete and too_big.certificates.len == 0);

    // Twelve streams of 7 MiB each are more than one store may decode.
    const each = try stream(a, big[0 .. 7 << 20]);
    var bodies: std.ArrayList([]const u8) = .empty;
    var refs: std.ArrayList(u8) = .empty;
    for (0..12) |i| {
        try bodies.append(a, each);
        try refs.print(a, "{d} 0 R ", .{i + 3});
    }
    const found = try storeOf(a, try std.fmt.allocPrint(a, "/DSS << /Certs [{s}] >>", .{refs.items}), bodies.items);
    try testing.expect(!found.complete);
    try testing.expectEqual(@as(usize, max_total_bytes / (7 << 20)), found.certificates.len);
}

fn readOnce(gpa: Allocator, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    _ = try read(arena.allocator(), &doc);
}

test "reading the store survives every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /DSS << /Certs [3 0 R] /CRLs [3 0 R] >> >>",
        "<< /Type /Pages /Kids [] /Count 0 >>",
        try stream(a, "one"),
    });
    try testing.checkAllAllocationFailures(testing.allocator, readOnce, .{bytes});
}
