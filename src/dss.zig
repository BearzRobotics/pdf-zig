// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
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
const write = @import("write.zig");

const Document = document.Document;
const Dict = object.Dict;
const Object = object.Object;
const Io = std.Io;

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
    return readNumbered(a, doc, null);
}

/// `read`, and with `numbers` the object number of each item taken, in the
/// order of the three arrays of the result.
fn readNumbered(a: Allocator, doc: *Document, numbers: ?*[3][]const u32) Allocator.Error!Store {
    var store: Store = .{};
    if (numbers) |out| out.* = .{ &.{}, &.{}, &.{} };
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
        var taken: std.ArrayList(u32) = .empty;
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
            try taken.append(a, item.ref.num);
        }
        @field(store, pair[1]) = found.items;
        if (numbers) |out| out[if (std.mem.eql(u8, pair[0], "Certs")) 0 else if (std.mem.eql(u8, pair[0], "CRLs")) 1 else 2] = taken.items;
    }
    try doc.checkMemory(0);
    return store;
}

// ---- adding ------------------------------------------------------------------------------------------

/// What `add` writes.
pub const Addition = struct {
    /// DER certificates, CRLs and OCSP responses (a whole `OCSPResponse`, as
    /// `read` gives them). **None is checked here**: the caller has.
    certificates: []const []const u8 = &.{},
    crls: []const []const u8 = &.{},
    ocsps: []const []const u8 = &.{},
    /// The `/Contents` of the signature the data is for, as the signature holds
    /// them (not hex). With it, a `VRI` entry names this data, whether it was
    /// added now or was in the store already.
    vri_for: ?[]const u8 = null,
};

pub const AddError = write.Error || error{
    /// The store would pass `max_items`, `max_item_bytes` or `max_total_bytes`,
    /// or an item is empty.
    TooLarge,
    /// The file's `DSS`, or something it holds, is not what the standard says,
    /// so that adding to it could lose what is there.
    DamagedStore,
};

/// Writes the file of `doc` followed by an update that adds `addition` to its
/// Document Security Store (ETSI EN 319 142-1, 5.4.2): each item as a stream,
/// appended to the arrays of the store. **What the store holds is kept**, whether
/// or not `read` could take it, and an item that is in it already (the same
/// bytes) is not written again. It fails writing nothing.
///
/// The update is not covered by a signature and is not limited by `DocMDP`.
pub fn add(gpa: Allocator, doc: *Document, addition: Addition, w: *Io.Writer) AddError!void {
    var upd = try write.Update.init(gpa, doc);
    defer upd.deinit();
    const a = upd.allocator();

    const root = doc.trailer.get("Root") orelse return error.DamagedStore;
    if (root != .ref) return error.DamagedStore;
    const catalog_num = root.ref.num;
    const catalog = upd.get(catalog_num).asDict() orelse return error.DamagedStore;
    const dss = try slotOf(&upd, catalog.get("DSS"));

    var numbers: [3][]const u32 = undefined;
    const held = try readNumbered(a, doc, &numbers);
    const have = [3][]const []const u8{ held.certificates, held.crls, held.ocsps };
    const given = [3][]const []const u8{ addition.certificates, addition.crls, addition.ocsps };
    const names = [3][]const u8{ "Certs", "CRLs", "OCSPs" };
    const vri_names = [3][]const u8{ "Cert", "CRL", "OCSP" };

    var total: usize = 0;
    for (have) |list| for (list) |item| {
        total += item.len;
    };
    // New streams, and every stream the data is in (for `VRI`), of each kind.
    var fresh: [3]std.ArrayList(Object) = .{ .empty, .empty, .empty };
    var named: [3]std.ArrayList(Object) = .{ .empty, .empty, .empty };
    for (given, 0..) |items, kind| {
        var written: std.ArrayList([]const u8) = .empty;
        for (items) |item| {
            if (item.len == 0 or item.len > max_item_bytes) return error.TooLarge;
            const ref: Object = ref: {
                for (have[kind], numbers[kind]) |old, num| {
                    if (std.mem.eql(u8, old, item)) break :ref .{ .ref = upd.refTo(num) };
                }
                for (written.items, fresh[kind].items) |earlier, made| {
                    if (std.mem.eql(u8, earlier, item)) break :ref made;
                }
                total += item.len;
                if (total > max_total_bytes) return error.TooLarge;
                const made: Object = .{ .ref = try upd.add(.{ .stream = .{ .dict = .{}, .data = item } }) };
                try written.append(a, item);
                try fresh[kind].append(a, made);
                break :ref made;
            };
            try named[kind].append(a, ref);
        }
    }

    var dict = dss.dict;
    for (names, 0..) |name, kind| {
        if (fresh[kind].items.len == 0) continue;
        dict = try write.dictWith(a, dict, name, try appendRefs(&upd, dict.get(name), fresh[kind].items));
    }
    if (addition.vri_for) |contents| {
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        std.crypto.hash.Sha1.hash(contents, &digest, .{});
        const key = std.fmt.bytesToHex(digest, .upper);
        const all = try slotOf(&upd, dict.get("VRI"));
        var entry = try slotOf(&upd, all.dict.get(&key));
        for (vri_names, 0..) |name, kind| {
            if (named[kind].items.len == 0) continue;
            entry.dict = try write.dictWith(a, entry.dict, name, try appendRefs(&upd, entry.dict.get(name), named[kind].items));
        }
        const placed = try place(&upd, entry);
        const listed = try place(&upd, .{ .num = all.num, .dict = try write.dictWith(a, all.dict, &key, placed) });
        dict = try write.dictWith(a, dict, "VRI", listed);
    }
    // The file as it was, if there is nothing to say.
    if (upd.changed.count() == 0 and addition.vri_for == null) return upd.write(gpa, w);
    const placed = try place(&upd, .{ .num = dss.num, .dict = dict });
    if (dss.num == null) try upd.set(catalog_num, .{ .dict = try write.dictWith(a, catalog, "DSS", placed) });
    try upd.write(gpa, w);
}

/// A dictionary of the file, and the object it is if it is one.
const Slot = struct { num: ?u32, dict: Dict };

fn slotOf(upd: *write.Update, value: ?Object) error{DamagedStore}!Slot {
    const v = value orelse return .{ .num = null, .dict = .{} };
    if (v == .null) return .{ .num = null, .dict = .{} };
    if (v == .ref) return .{ .num = v.ref.num, .dict = upd.get(v.ref.num).asDict() orelse return error.DamagedStore };
    return .{ .num = null, .dict = v.asDict() orelse return error.DamagedStore };
}

/// Stores `slot` where it was: as its own object, or to be put in its holder.
fn place(upd: *write.Update, slot: Slot) write.Error!Object {
    if (slot.num) |num| {
        try upd.set(num, .{ .dict = slot.dict });
        return .{ .ref = upd.refTo(num) };
    }
    return .{ .dict = slot.dict };
}

/// The array `value` (direct, indirect or missing) with `refs` added after what it
/// has, as the value to put in its holder. Entries it has already are left alone.
fn appendRefs(upd: *write.Update, value: ?Object, refs: []const Object) AddError!Object {
    const a = upd.allocator();
    var num: ?u32 = null;
    var items: []const Object = &.{};
    if (value) |v| if (v != .null) {
        if (v == .ref) {
            num = v.ref.num;
            items = upd.get(v.ref.num).asArray() orelse return error.DamagedStore;
        } else items = v.asArray() orelse return error.DamagedStore;
    };
    var out: std.ArrayList(Object) = .empty;
    try out.appendSlice(a, items);
    for (refs) |ref| {
        const there = for (items) |item| {
            if (item == .ref and item.ref.num == ref.ref.num) break true;
        } else false;
        if (!there) try out.append(a, ref);
    }
    if (out.items.len > max_items) return error.TooLarge;
    if (num) |n| {
        try upd.set(n, .{ .array = out.items });
        return .{ .ref = upd.refTo(n) };
    }
    return .{ .array = out.items };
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

// ---- tests of adding ---------------------------------------------------------------------------------

fn added(gpa: Allocator, bytes: []const u8, addition: Addition) ![]u8 {
    var doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try add(gpa, &doc, addition, &out.writer);
    return out.toOwnedSlice();
}

fn withStore(a: Allocator, dss: []const u8, extra: []const []const u8) ![]u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.appendSlice(a, &.{
        try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{dss}),
        "<< /Type /Pages /Kids [] /Count 0 >>",
    });
    try bodies.appendSlice(a, extra);
    return buildFile(a, bodies.items);
}

fn storeAfter(a: Allocator, bytes: []const u8) !Store {
    var doc = try Document.open(a, bytes, .{});
    return read(a, &doc);
}

test "a store is made, and the file before it is untouched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try withStore(a, "", &.{});
    const after = try added(a, before, .{ .certificates = &.{ "cert one", "cert two" }, .crls = &.{"a list"}, .ocsps = &.{"a response"} });
    try testing.expect(std.mem.startsWith(u8, after, before));
    const found = try storeAfter(a, after);
    try testing.expect(found.complete);
    try testing.expectEqual(@as(usize, 2), found.certificates.len);
    try testing.expectEqualStrings("cert one", found.certificates[0]);
    try testing.expectEqualStrings("cert two", found.certificates[1]);
    try testing.expectEqualStrings("a list", found.crls[0]);
    try testing.expectEqualStrings("a response", found.ocsps[0]);
}

test "what the store holds is kept and what it holds again is not written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The store is an object, Certs is an object, CRLs is direct, and something
    // is there that is not a stream.
    const before = try withStore(a, "/DSS 3 0 R", &.{
        "<< /Type /DSS /Certs 4 0 R /CRLs [5 0 R (odd)] /Other (kept) >>",
        "[6 0 R]",
        try stream(a, "old list"),
        try stream(a, "old cert"),
    });
    const after = try added(a, before, .{
        .certificates = &.{ "old cert", "new cert", "new cert" },
        .crls = &.{ "old list", "new list" },
        .ocsps = &.{"new response"},
    });
    const found = try storeAfter(a, after);
    try testing.expectEqual(@as(usize, 2), found.certificates.len);
    try testing.expectEqualStrings("old cert", found.certificates[0]);
    try testing.expectEqualStrings("new cert", found.certificates[1]);
    try testing.expectEqual(@as(usize, 2), found.crls.len);
    try testing.expectEqualStrings("old list", found.crls[0]);
    try testing.expectEqualStrings("new list", found.crls[1]);
    try testing.expectEqualStrings("new response", found.ocsps[0]);
    // Three streams were written: not the two that were there, not the one twice.
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, after[before.len..], "endstream"));
    var doc = try Document.open(a, after, .{});
    // What was not understood is as it was.
    const dss = doc.getObject(3).asDict().?;
    try testing.expectEqualStrings("kept", dss.get("Other").?.string);
    const crls = doc.getArray(dss, "CRLs").?;
    try testing.expectEqualStrings("odd", crls[1].string);
}

test "a second addition of the same data writes no streams" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try added(a, try withStore(a, "", &.{}), .{ .certificates = &.{"cert"} });
    const second = try added(a, first, .{ .certificates = &.{"cert"} });
    try testing.expectEqualStrings(first, second);
    const found = try storeAfter(a, second);
    try testing.expectEqual(@as(usize, 1), found.certificates.len);
    // Nothing at all to add: the file as it was.
    const same = try added(a, first, .{});
    try testing.expectEqualStrings(first, same);
}

test "VRI is keyed by the SHA-1 of the signature, and kept up" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const contents = "signature bytes";
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(contents, &digest, .{});
    const key = std.fmt.bytesToHex(digest, .upper);

    const base = try withStore(a, "", &.{});
    const one = try added(a, base, .{ .certificates = &.{"cert"}, .ocsps = &.{"response"}, .vri_for = contents });
    var doc = try Document.open(a, one, .{});
    const dss = doc.getDict(doc.catalog().?, "DSS").?;
    const vri = doc.getDict(doc.getDict(dss, "VRI").?, &key).?;
    const certs = doc.getArray(dss, "Certs").?;
    try testing.expectEqual(@as(usize, 1), doc.getArray(vri, "Cert").?.len);
    try testing.expectEqual(certs[0].ref.num, doc.getArray(vri, "Cert").?[0].ref.num);
    try testing.expectEqual(@as(usize, 1), doc.getArray(vri, "OCSP").?.len);
    try testing.expect(vri.get("CRL") == null);

    // The same signature again, with data the store has and a list it has not.
    const two = try added(a, one, .{ .certificates = &.{"cert two"}, .crls = &.{"list"}, .vri_for = contents });
    var again = try Document.open(a, two, .{});
    const dss2 = again.getDict(again.catalog().?, "DSS").?;
    const vri2 = again.getDict(again.getDict(dss2, "VRI").?, &key).?;
    try testing.expectEqual(@as(usize, 2), again.getArray(vri2, "Cert").?.len);
    try testing.expectEqual(@as(usize, 1), again.getArray(vri2, "CRL").?.len);
    try testing.expectEqual(@as(usize, 1), again.getArray(vri2, "OCSP").?.len);
    // Another signature has an entry of its own.
    const three = try added(a, two, .{ .certificates = &.{"cert"}, .vri_for = "someone else" });
    var third = try Document.open(a, three, .{});
    const vri3 = third.getDict(third.getDict(third.getDict(third.catalog().?, "DSS").?, "VRI").?, &key);
    try testing.expect(vri3 != null);
    try testing.expectEqual(@as(usize, 2), third.getDict(third.getDict(third.catalog().?, "DSS").?, "VRI").?.entries.len);
}

test "a null store is no store" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const after = try added(a, try withStore(a, "/DSS null", &.{}), .{ .certificates = &.{"cert"} });
    const found = try storeAfter(a, after);
    try testing.expectEqual(@as(usize, 1), found.certificates.len);
}

test "a store that would pass a limit is refused and nothing is written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try withStore(a, "", &.{});
    const big = try a.alloc(u8, max_item_bytes + 1);
    @memset(big, 'x');
    var out: Io.Writer.Allocating = .init(a);
    var doc = try Document.open(a, base, .{});
    try testing.expectError(error.TooLarge, add(a, &doc, .{ .certificates = &.{big} }, &out.writer));
    try testing.expectError(error.TooLarge, add(a, &doc, .{ .crls = &.{""} }, &out.writer));
    // More than the budget, in items that each fit.
    const seven = big[0 .. 7 << 20];
    var many: std.ArrayList([]const u8) = .empty;
    for (0..10) |i| {
        const copy = try a.dupe(u8, seven);
        copy[0] = @intCast(i);
        try many.append(a, copy);
    }
    try testing.expectError(error.TooLarge, add(a, &doc, .{ .ocsps = many.items }, &out.writer));
    // One more than an array may hold.
    var crowd: std.ArrayList([]const u8) = .empty;
    for (0..max_items + 1) |i| try crowd.append(a, try std.fmt.allocPrint(a, "item {d}", .{i}));
    try testing.expectError(error.TooLarge, add(a, &doc, .{ .certificates = crowd.items }, &out.writer));
    try testing.expectEqual(@as(usize, 0), out.written().len);
    // The largest that fits does.
    _ = try added(a, base, .{ .certificates = crowd.items[0..max_items] });
    // The room a store has left counts, as what it already holds does.
    const full = try added(a, base, .{ .certificates = crowd.items[0..max_items] });
    var held = try Document.open(a, full, .{});
    try testing.expectError(error.TooLarge, add(a, &held, .{ .certificates = &.{"one more"} }, &out.writer));
    try testing.expectEqual(@as(usize, 0), out.written().len);
}

test "a store that is an object of another kind is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "7", "(text)", "[1 2]" }) |body| {
        const base = try withStore(a, "/DSS 3 0 R", &.{body});
        var out: Io.Writer.Allocating = .init(a);
        var doc = try Document.open(a, base, .{});
        try testing.expectError(error.DamagedStore, add(a, &doc, .{ .certificates = &.{"c"} }, &out.writer));
        try testing.expectEqual(@as(usize, 0), out.written().len);
    }
}

test "what the store holds counts against its budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Nine streams of 7 MiB are within it; two more MiB are not.
    const seven = try a.alloc(u8, 7 << 20);
    var bodies: std.ArrayList([]const u8) = .empty;
    var refs: std.ArrayList(u8) = .empty;
    for (0..9) |i| {
        @memset(seven, @intCast('a' + i));
        try bodies.append(a, try stream(a, seven));
        try refs.print(a, "{d} 0 R ", .{i + 3});
    }
    const base = try withStore(a, try std.fmt.allocPrint(a, "/DSS << /Certs [{s}] >>", .{refs.items}), bodies.items);
    const two = try a.alloc(u8, 2 << 20);
    @memset(two, 'z');
    var out: Io.Writer.Allocating = .init(a);
    var doc = try Document.open(a, base, .{});
    try testing.expectError(error.TooLarge, add(a, &doc, .{ .crls = &.{two} }, &out.writer));
    try testing.expectEqual(@as(usize, 0), out.written().len);
    // One MiB fits.
    _ = try added(a, base, .{ .crls = &.{two[0 .. 1 << 20]} });
}

test "a store that is not one is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "/DSS (no)", "/DSS << /Certs 7 >>", "/DSS << /CRLs (no) >>", "/DSS << /OCSPs 9 0 R >>", "/DSS << /Certs [] /VRI 3 >>" }) |dss| {
        const base = try withStore(a, dss, &.{});
        var out: Io.Writer.Allocating = .init(a);
        var doc = try Document.open(a, base, .{});
        errdefer std.debug.print("store {s}\n", .{dss});
        try testing.expectError(error.DamagedStore, add(a, &doc, .{ .certificates = &.{"c"}, .crls = &.{"l"}, .ocsps = &.{"o"}, .vri_for = "s" }, &out.writer));
        try testing.expectEqual(@as(usize, 0), out.written().len);
    }
}

fn addOnce(gpa: Allocator, bytes: []const u8) !void {
    // Failing to grow the output is a failure to write, which here means memory.
    const out = added(gpa, bytes, .{ .certificates = &.{ "a", "b" }, .crls = &.{"c"}, .vri_for = "s" }) catch |err| {
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
    gpa.free(out);
}

test "adding survives every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try withStore(a, "/DSS << /Certs [3 0 R] >>", &.{try stream(a, "a")});
    try testing.checkAllAllocationFailures(testing.allocator, addOnce, .{bytes});
}
