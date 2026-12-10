// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Bookmarks: rename, move and add under a parent (decision 0025, step A).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const pdf = @import("root.zig");
const outline = pdf.outline;
const it = @import("interp_tests.zig");

/// The update written out, as a new file.
fn commit(a: Allocator, upd: *pdf.write.Update) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(a, &out.writer);
    return out.written();
}

/// The tree as a string: each title, its children in parentheses, `/Count` in braces when it has one.
fn shape(a: Allocator, doc: *pdf.Document) ![]const u8 {
    const pl = try pdf.pages.PageList.build(doc);
    const items = try outline.read(a, doc, pl);
    var out: std.ArrayList(u8) = .empty;
    try shapeInto(a, &out, items);
    return out.items;
}

fn shapeInto(a: Allocator, out: *std.ArrayList(u8), items: []const outline.Item) !void {
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, item.title);
        if (item.children.len > 0) {
            try out.append(a, '(');
            try shapeInto(a, out, item.children);
            try out.append(a, ')');
        }
    }
}

/// Counts as the file says, in tree order, to see that they were kept right.
fn counts(a: Allocator, doc: *pdf.Document) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const cat = doc.catalog().?;
    const root = doc.getDict(cat, "Outlines").?;
    try out.print(a, "{d}", .{doc.getInt(root, "Count") orelse 0});
    var stack: std.ArrayList(pdf.object.Dict) = .empty;
    try stack.append(a, root);
    // Depth first, with a fixed shape: only the first few levels are needed.
    var queue: std.ArrayList(pdf.object.Dict) = .empty;
    try queue.append(a, root);
    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        var cursor = queue.items[i].get("First");
        while (cursor) |c| {
            const d = doc.resolve(c).asDict() orelse break;
            try out.print(a, " {d}", .{doc.getInt(d, "Count") orelse 0});
            try queue.append(a, d);
            cursor = d.get("Next");
        }
    }
    return out.items;
}

/// Every item's `/Parent`, `/Prev`, `/Next` and its parent's `/First` and `/Last` say what the tree is.
fn expectLinks(doc: *pdf.Document, parent: pdf.object.Ref, depth: usize) !void {
    try testing.expect(depth < 8);
    const pd = doc.resolve(.{ .ref = parent }).asDict().?;
    var cursor = pd.get("First");
    var prev: ?pdf.object.Ref = null;
    var last: ?pdf.object.Ref = null;
    while (cursor) |c| {
        const ref = c.ref;
        const d = doc.resolve(c).asDict().?;
        try testing.expectEqual(parent, d.get("Parent").?.ref);
        if (prev) |p| try testing.expectEqual(p, d.get("Prev").?.ref) else try testing.expect(d.get("Prev") == null);
        try expectLinks(doc, ref, depth + 1);
        prev = ref;
        last = ref;
        cursor = d.get("Next");
    }
    if (last) |l| try testing.expectEqual(l, pd.get("Last").?.ref) else try testing.expect(pd.get("Last") == null and pd.get("First") == null);
}

fn expectTree(doc: *pdf.Document) !void {
    const root = doc.catalog().?.get("Outlines").?.ref;
    try expectLinks(doc, root, 0);
}

fn base(a: Allocator) ![]u8 {
    return it.page(a, "0 g", "", &.{}, "");
}

/// A document with the tree  one(two three(four)) five.
fn tree(a: Allocator) !struct { bytes: []u8, nums: [5]u32 } {
    const bytes = try base(a);
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var upd = try pdf.write.Update.init(a, &doc);
    defer upd.deinit();
    const one = try outline.add(&upd, 3, "one", null);
    const five = try outline.addUnder(&upd, null, 3, "five", null);
    const two = try outline.addUnder(&upd, one.num, 3, "two", null);
    const three = try outline.addUnder(&upd, one.num, 3, "three", null);
    const four = try outline.addUnder(&upd, three.num, 3, "four", null);
    return .{ .bytes = try commit(a, &upd), .nums = .{ one.num, two.num, three.num, four.num, five.num } };
}

fn open(a: Allocator, bytes: []const u8) !pdf.Document {
    const doc = try pdf.Document.open(a, bytes, .{});
    return doc;
}

test "add under a parent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tree(a);
    try it.expectSoundFile(t.bytes);
    var doc = try open(a, t.bytes);
    try testing.expect(!doc.repaired);
    try expectTree(&doc);
    try testing.expectEqualStrings("one(two three(four)) five", try shape(a, &doc));
    // Counts, level by level: the root sees 5, `one` 3, `three` 1.
    try testing.expectEqualStrings("5 3 0 0 1 0", try counts(a, &doc));
}

test "rename keeps everything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tree(a);
    var doc = try open(a, t.bytes);
    var upd = try pdf.write.Update.init(a, &doc);
    try outline.rename(&upd, t.nums[3], "caf\u{e9}");
    try testing.expectError(error.NoSuchItem, outline.rename(&upd, 999, "x"));
    try testing.expectError(error.NoSuchItem, outline.rename(&upd, 1, "x")); // the catalog is no item
    const bytes = try commit(a, &upd);
    var doc2 = try open(a, bytes);
    try testing.expectEqualStrings("one(two three(caf\u{e9})) five", try shape(a, &doc2));
    try testing.expectEqualStrings("5 3 0 0 1 0", try counts(a, &doc2));
    const pl = try pdf.pages.PageList.build(&doc2);
    const items = try outline.read(a, &doc2, pl);
    try testing.expectEqual(@as(usize, 0), items[0].children[1].children[0].dest.?.page);
}

test "move: to the end, in front, up and down, with the counts right" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tree(a);
    const one, const two, const three, const four, const five = t.nums;
    const Step = struct { num: u32, parent: ?u32, before: ?u32, shape: []const u8, counts: []const u8 };
    const steps = [_]Step{
        // `two` under `five`.
        .{ .num = two, .parent = five, .before = null, .shape = "one(three(four)) five(two)", .counts = "5 2 1 1 0 0" },
        // `five` first at the top level, in front of `one`.
        .{ .num = five, .parent = null, .before = one, .shape = "five(two) one(three(four))", .counts = "5 1 2 0 1 0" },
        // `four` up to the top level, last.
        .{ .num = four, .parent = null, .before = null, .shape = "five(two) one(three) four", .counts = "5 1 1 0 0 0" },
        // `three` into `two`, which is below `five`: down two levels.
        .{ .num = three, .parent = two, .before = null, .shape = "five(two(three)) one four", .counts = "5 2 0 0 1 0" },
        // `one` in front of `five` again, last child of nothing: back to the top.
        .{ .num = one, .parent = null, .before = five, .shape = "one five(two(three)) four", .counts = "5 0 2 0 1 0" },
    };
    var bytes = t.bytes;
    for (steps) |s| {
        var doc = try open(a, bytes);
        var upd = try pdf.write.Update.init(a, &doc);
        try outline.move(&upd, s.num, s.parent, s.before);
        bytes = try commit(a, &upd);
        try it.expectSoundFile(bytes);
        var after = try open(a, bytes);
        try testing.expect(!after.repaired);
        try expectTree(&after);
        try testing.expectEqualStrings(s.shape, try shape(a, &after));
        try testing.expectEqualStrings(s.counts, try counts(a, &after));
    }
}

test "move refuses loops and places that are not there, and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tree(a);
    const one, const two, const three, const four, const five = t.nums;
    _ = two;
    var doc = try open(a, t.bytes);
    var upd = try pdf.write.Update.init(a, &doc);
    try testing.expectError(error.WouldLoop, outline.move(&upd, one, one, null));
    try testing.expectError(error.WouldLoop, outline.move(&upd, one, four, null));
    try testing.expectError(error.WouldLoop, outline.move(&upd, three, four, null));
    try testing.expectError(error.NoSuchItem, outline.move(&upd, 999, null, null));
    try testing.expectError(error.NoSuchItem, outline.move(&upd, one, 999, null));
    // `before` must be a child of the new parent.
    try testing.expectError(error.NoSuchItem, outline.move(&upd, five, one, four));
    try testing.expectError(error.NoSuchItem, outline.move(&upd, five, null, five));
    try testing.expectEqual(@as(usize, 0), upd.changed.count());
}

test "remove still keeps the counts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try tree(a);
    var doc = try open(a, t.bytes);
    var upd = try pdf.write.Update.init(a, &doc);
    try outline.remove(&upd, t.nums[2]);
    var after = try open(a, try commit(a, &upd));
    try expectTree(&after);
    try testing.expectEqualStrings("one(two) five", try shape(a, &after));
    try testing.expectEqualStrings("3 1 0 0", try counts(a, &after));
}

test "a hostile outline: loops and wrong links do not hang or write through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Objects 5..7: the root, an item whose /Next is itself, an item that is a page.
    const bytes = try it.pageIn(a, " /Outlines 5 0 R", "0 g", "", &.{
        "<< /Type /Outlines /First 6 0 R /Last 6 0 R /Count 1 >>",
        "<< /Title (loop) /Parent 5 0 R /Next 6 0 R /Prev 6 0 R /First 6 0 R /Last 6 0 R >>",
    }, "");
    // `pageIn` numbers its extras from 5.
    var doc = try open(a, bytes);
    var upd = try pdf.write.Update.init(a, &doc);
    _ = try outline.addUnder(&upd, 6, 3, "child", null);
    try outline.move(&upd, 6, null, null);
    try outline.rename(&upd, 6, "same");
    try testing.expectError(error.NoSuchItem, outline.move(&upd, 3, null, null)); // a page
}

test "every allocation failing in turn" {
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();
    const t = try tree(outer.allocator());
    const one, const two, const three, const four, const five = t.nums;
    _ = two;
    _ = five;
    var fail: usize = 0;
    while (fail < 400) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail, .resize_fail_index = 0 });
        var doc = pdf.Document.open(fa.allocator(), t.bytes, .{}) catch continue;
        defer doc.deinit();
        var upd = pdf.write.Update.init(fa.allocator(), &doc) catch continue;
        defer upd.deinit();
        const ok = blk: {
            outline.rename(&upd, four, "x") catch break :blk false;
            outline.move(&upd, three, null, one) catch break :blk false;
            _ = outline.addUnder(&upd, one, 3, "y", null) catch break :blk false;
            break :blk true;
        };
        if (!fa.has_induced_failure) {
            try testing.expect(ok);
            break;
        }
    }
}
