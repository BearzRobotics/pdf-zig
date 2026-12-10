// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The document outline, the "bookmarks" of a PDF (ISO 32000-1:2008, 12.3.3),
//! and destinations (12.3.2).
//!
//! `read` returns the whole tree. Reading is bounded: a node is visited once
//! (so loops end), nesting stops at `max_depth` and the tree at `max_items`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const write = @import("write.zig");

const Object = object.Object;
const Dict = object.Dict;
const Document = document.Document;

pub const max_depth = 32;
pub const max_items = 100_000;
/// Most name-tree nodes examined to resolve one named destination, and to
/// resolve all those of one outline.
const max_lookup_nodes = 100_000;
const max_outline_lookup_nodes = 4_000_000;
/// After this many nodes and names have been examined one lookup at a time,
/// the names are indexed, once, for the rest of the work.
const index_after = 1 << 18;

/// Where a bookmark or link goes.
pub const Destination = struct {
    /// Page index, 0-based.
    page: usize,
    /// Position on the page in user space, when the destination gives one.
    x: ?f64 = null,
    y: ?f64 = null,
};

pub const Item = struct {
    /// Object number of the outline item (what `remove` takes).
    num: u32,
    /// UTF-8.
    title: []const u8,
    dest: ?Destination,
    /// The file asks for the children to be shown at first.
    open: bool,
    children: []const Item,
};

/// The outline of `doc`, allocated from `a` (use an arena). Empty when there is none.
pub fn read(a: Allocator, doc: *Document, list: pages.PageList) Allocator.Error![]const Item {
    const cat = doc.catalog() orelse return &.{};
    const root = doc.getDict(cat, "Outlines") orelse return &.{};
    var budget: usize = max_items;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(a);
    var page_of: PageIndex = .empty;
    defer page_of.deinit(a);
    for (list.entries, 0..) |e, i| {
        const gop = try page_of.getOrPut(a, e.num);
        if (!gop.found_existing) gop.value_ptr.* = i;
    }
    var work: Work = .{ .page_of = &page_of, .index_allocator = doc.arena.child_allocator };
    defer work.deinit();
    return children(a, doc, list, root, 0, &budget, &seen, &work);
}

/// The items below `parent` (a dictionary with `/First`).
fn children(a: Allocator, doc: *Document, list: pages.PageList, parent: Dict, depth: usize, budget: *usize, seen: *std.AutoHashMapUnmanaged(u32, void), work: *Work) Allocator.Error![]const Item {
    if (depth >= max_depth) return &.{};
    var out: std.ArrayList(Item) = .empty;
    errdefer out.deinit(a);
    var cursor = parent.get("First");
    while (cursor) |c| {
        if (budget.* == 0) break;
        // Each node once: a /Next or /First that leads back ends the walk.
        if (c == .ref) {
            const gop = try seen.getOrPut(a, c.ref.num);
            if (gop.found_existing) break;
        }
        const d = doc.resolve(c).asDict() orelse break;
        budget.* -= 1;

        const title_raw = if (doc.get(d, "Title")) |t| (if (t == .string) t.string else "") else "";
        const count = doc.getInt(d, "Count") orelse 0;
        try out.append(a, .{
            .num = if (c == .ref) c.ref.num else 0,
            .title = try write.listedText(a, title_raw, &work.text_left),
            .dest = destinationWithin(doc, list, d, work),
            .open = count > 0,
            .children = if (d.get("First") != null) try children(a, doc, list, d, depth + 1, budget, seen, work) else &.{},
        });
        cursor = d.get("Next");
    }
    return out.toOwnedSlice(a);
}

/// The destination of an outline item or link: its `/Dest`, or the `/D` of a GoTo action `/A`.
pub fn destinationOf(a: Allocator, doc: *Document, list: pages.PageList, d: Dict) ?Destination {
    _ = a;
    var work: Work = .{ .lookups = max_lookup_nodes };
    return destinationWithin(doc, list, d, &work);
}

/// Page index by page object number.
pub const PageIndex = std.AutoHashMapUnmanaged(u32, usize);

/// What resolving destinations may still spend, and what it can reuse.
pub const Work = struct {
    lookups: usize = max_outline_lookup_nodes,
    text_left: usize = write.max_listed_bytes,
    page_of: ?*const PageIndex = null,
    /// With an allocator, work on many names is done through an index: looking
    /// each up in turn takes time in proportion to names times lookups.
    index_allocator: ?Allocator = null,
    index: ?NameIndex = null,
    /// Nodes and names examined by lookups so far.
    examined: usize = 0,

    pub fn deinit(self: *Work) void {
        if (self.index) |*index| index.deinit(self.index_allocator.?);
        self.index = null;
    }
};

/// Every named destination of a document.
const NameIndex = struct {
    /// The catalog's `/Dests` dictionary, for names.
    dests: std.StringHashMapUnmanaged(Object) = .empty,
    /// The `/Names /Dests` tree.
    tree: std.StringHashMapUnmanaged(Object) = .empty,

    fn deinit(self: *NameIndex, a: Allocator) void {
        self.dests.deinit(a);
        self.tree.deinit(a);
    }

    /// The first definition of a name counts, as when looking one up.
    fn build(a: Allocator, doc: *Document) Allocator.Error!NameIndex {
        var self: NameIndex = .{};
        errdefer self.deinit(a);
        const cat = doc.catalog() orelse return self;
        if (doc.getDict(cat, "Dests")) |dests| for (dests.entries) |e| {
            const gop = try self.dests.getOrPut(a, e.key);
            if (!gop.found_existing) gop.value_ptr.* = e.value;
        };
        const names = doc.getDict(cat, "Names") orelse return self;
        const root = doc.getDict(names, "Dests") orelse return self;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer seen.deinit(a);
        // Nodes and pairs together: shared arrays can repeat either.
        var budget: usize = max_outline_lookup_nodes;
        try self.add(a, doc, root, 0, &seen, &budget);
        return self;
    }

    fn add(self: *NameIndex, a: Allocator, doc: *Document, node: Dict, depth: usize, seen: *std.AutoHashMapUnmanaged(u32, void), budget: *usize) Allocator.Error!void {
        if (depth > 16 or budget.* == 0) return;
        budget.* -= 1;
        if (doc.getArray(node, "Names")) |pairs| {
            var i: usize = 0;
            while (i + 1 < pairs.len and budget.* > 0) : (i += 2) {
                budget.* -= 1;
                const k = doc.resolve(pairs[i]);
                if (k != .string) continue;
                const gop = try self.tree.getOrPut(a, k.string);
                if (!gop.found_existing) gop.value_ptr.* = pairs[i + 1];
            }
        }
        if (doc.getArray(node, "Kids")) |kids| for (kids) |kid| {
            if (budget.* == 0) break;
            if (kid == .ref and (try seen.getOrPut(a, kid.ref.num)).found_existing) continue;
            const kd = doc.resolve(kid).asDict() orelse continue;
            try self.add(a, doc, kd, depth + 1, seen, budget);
        };
    }
};

/// `destinationOf` within the limits of `work`.
pub fn destinationWithin(doc: *Document, list: pages.PageList, d: Dict, work: *Work) ?Destination {
    if (d.get("Dest")) |dest| return resolveDest(doc, list, dest, 0, work);
    const action = doc.getDict(d, "A") orelse return null;
    const kind = doc.getName(action, "S") orelse return null;
    if (!std.mem.eql(u8, kind, "GoTo")) return null;
    return resolveDest(doc, list, action.get("D") orelse return null, 0, work);
}

pub fn resolveDest(doc: *Document, list: pages.PageList, dest: Object, depth: usize, work: *Work) ?Destination {
    return fromArray(doc, list, destinationArray(doc, dest, depth, work) orelse return null, work);
}

/// The array `[page /Kind ...]` that `dest` stands for: itself, or what a name,
/// a string or a dictionary with `/D` leads to (12.3.2).
pub fn destinationArray(doc: *Document, dest: Object, depth: usize, work: *Work) ?[]const Object {
    if (depth > 4) return null;
    const o = doc.resolve(dest);
    switch (o) {
        .array => |arr| return arr,
        .dict => |d| return destinationArray(doc, d.get("D") orelse return null, depth + 1, work),
        .name, .string => |key| {
            const v = namedValue(doc, key, o == .name, work) orelse return null;
            return destinationArray(doc, v, depth + 1, work);
        },
        else => return null,
    }
}

/// What the named destination `key` is defined as: in the catalog's `/Dests`
/// dictionary (for a name), else in the `/Names /Dests` tree.
fn namedValue(doc: *Document, key: []const u8, is_name: bool, work: *Work) ?Object {
    if (work.index == null and work.examined >= index_after) {
        if (work.index_allocator) |a| {
            // Without memory for it, names go on being looked up one by one,
            // and the failure is reported by the caller's `checkMemory`.
            work.index = NameIndex.build(a, doc) catch |err| failed: {
                doc.noteError(err);
                break :failed null;
            };
        }
    }
    if (work.index) |*index| {
        if (is_name) if (index.dests.get(key)) |v| return v;
        return index.tree.get(key);
    }
    const cat = doc.catalog() orelse return null;
    if (is_name) if (doc.getDict(cat, "Dests")) |dests| {
        work.examined +|= dests.entries.len;
        if (dests.get(key)) |v| return v;
    };
    const names = doc.getDict(cat, "Names") orelse return null;
    const tree = doc.getDict(names, "Dests") orelse return null;
    var this: usize = @min(max_lookup_nodes, work.lookups);
    const allowed = this;
    const hit = lookupTree(doc, tree, key, 0, &this, &work.examined);
    work.lookups -= allowed - this;
    work.examined +|= allowed - this;
    return hit;
}

fn fromArray(doc: *Document, list: pages.PageList, arr: []const Object, work: *const Work) ?Destination {
    if (arr.len == 0) return null;
    const first = arr[0];
    var page_index: ?usize = null;
    if (first == .ref) {
        if (work.page_of) |map| {
            page_index = map.get(first.ref.num);
        } else for (list.entries, 0..) |e, i| if (e.num == first.ref.num) {
            page_index = i;
            break;
        };
    }
    const idx = page_index orelse return null;
    var out: Destination = .{ .page = idx };
    // [page /XYZ left top zoom]: the only form that says where on the page.
    if (arr.len >= 4 and doc.resolve(arr[1]) == .name and std.mem.eql(u8, doc.resolve(arr[1]).name, "XYZ")) {
        out.x = doc.resolve(arr[2]).asNum();
        out.y = doc.resolve(arr[3]).asNum();
    } else if (arr.len >= 3 and doc.resolve(arr[1]) == .name and std.mem.eql(u8, doc.resolve(arr[1]).name, "FitH")) {
        out.y = doc.resolve(arr[2]).asNum();
    }
    return out;
}

/// Looks `key` up in a name tree (7.9.6).
fn lookupTree(doc: *Document, node: Dict, key: []const u8, depth: usize, budget: *usize, examined: *usize) ?Object {
    // Depth alone allows (kids per node)^16 visits when nodes repeat.
    if (depth > 16 or budget.* == 0) return null;
    budget.* -= 1;
    if (doc.getArray(node, "Names")) |pairs| {
        var i: usize = 0;
        while (i + 1 < pairs.len) : (i += 2) {
            examined.* +|= 1;
            const k = doc.resolve(pairs[i]);
            if (k == .string and std.mem.eql(u8, k.string, key)) return pairs[i + 1];
        }
    }
    if (doc.getArray(node, "Kids")) |kids| for (kids) |kid| {
        if (budget.* == 0) break;
        const kd = doc.resolve(kid).asDict() orelse continue;
        // A kid with /Limits [low high] can be skipped when the key is outside it.
        if (doc.getArray(kd, "Limits")) |lim| if (lim.len == 2) {
            const lo = doc.resolve(lim[0]);
            const hi = doc.resolve(lim[1]);
            if (lo == .string and hi == .string and (std.mem.lessThan(u8, key, lo.string) or std.mem.lessThan(u8, hi.string, key))) {
                budget.* -= 1;
                continue;
            }
        };
        if (lookupTree(doc, kd, key, depth + 1, budget, examined)) |v| return v;
    };
    return null;
}

// ---- editing -------------------------------------------------------------------------------------

pub const EditError = write.Error || error{ NoCatalog, NoSuchItem, DirectPage, BadDestination, WouldLoop };

fn refOf(o: ?Object) ?object.Ref {
    const v = o orelse return null;
    return if (v == .ref) v.ref else null;
}

/// Appends a top-level bookmark that goes to page object `page_num` (`pages.Page.num`),
/// scrolled so that user-space height `top` is at the top of the window when given.
/// Creates the outline when the document has none.
pub fn add(upd: *write.Update, page_num: u32, title: []const u8, top: ?f64) EditError!object.Ref {
    if (page_num == 0) return error.DirectPage;
    if (top) |t| if (!(@abs(t) <= 1e7)) return error.BadDestination;
    const a = upd.allocator();
    const root_ref = refOf(upd.doc.trailer.get("Root")) orelse return error.NoCatalog;
    var cat = upd.get(root_ref.num).asDict() orelse return error.NoCatalog;

    const dest = try a.dupe(Object, &.{
        .{ .ref = upd.refTo(page_num) },
        .{ .name = "XYZ" },
        .null,
        if (top) |t| Object{ .real = t } else .null,
        .null,
    });
    const title_obj: Object = .{ .string = try write.textString(a, title) };

    // A root written directly in the catalog (not allowed, but read) becomes an
    // object, which its items can name as their parent.
    var existing = refOf(cat.get("Outlines"));
    if (existing == null) if (cat.get("Outlines")) |direct| if (direct.asDict()) |root| {
        const moved = try upd.add(direct);
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var cursor = try itemAt(upd, root.get("First"), &seen);
        while (cursor) |item| {
            const d = upd.get(item.num).asDict() orelse break;
            try upd.set(item.num, .{ .dict = try write.dictWith(a, d, "Parent", .{ .ref = moved }) });
            cursor = try itemAt(upd, d.get("Next"), &seen);
        }
        cat = try write.dictWith(a, cat, "Outlines", .{ .ref = moved });
        try upd.set(root_ref.num, .{ .dict = cat });
        existing = moved;
    };

    if (existing) |outlines| {
        var root = upd.get(outlines.num).asDict() orelse return error.NoCatalog;
        // The last item is found by walking the list: /Last may be stale,
        // missing or wrong, and following it would cut off or hide items.
        var last: ?object.Ref = null;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try seen.put(a, outlines.num, {});
        var cursor = try itemAt(upd, root.get("First"), &seen);
        while (cursor) |sibling| {
            last = sibling;
            const d = upd.get(sibling.num).asDict() orelse break;
            cursor = try itemAt(upd, d.get("Next"), &seen);
        }
        var entries: std.ArrayList(object.Entry) = .empty;
        try entries.append(a, .{ .key = "Title", .value = title_obj });
        try entries.append(a, .{ .key = "Parent", .value = .{ .ref = outlines } });
        if (last) |l| try entries.append(a, .{ .key = "Prev", .value = .{ .ref = l } });
        try entries.append(a, .{ .key = "Dest", .value = .{ .array = dest } });
        const item = try upd.add(.{ .dict = .{ .entries = entries.items } });
        if (last) |l| {
            const ld = upd.get(l.num).asDict() orelse return error.NoSuchItem;
            try upd.set(l.num, .{ .dict = try write.dictWith(a, ld, "Next", .{ .ref = item }) });
        }
        if (last == null) root = try write.dictWith(a, root, "First", .{ .ref = item });
        root = try write.dictWith(a, root, "Last", .{ .ref = item });
        try upd.set(outlines.num, .{ .dict = try recount(upd, root) });
        return item;
    }

    // No outline yet: the root and the first item refer to each other, so number the root first.
    const root = try upd.add(.null);
    const item = try upd.add(.{ .dict = try write.makeDict(a, &.{
        .{ "Title", title_obj },
        .{ "Parent", .{ .ref = root } },
        .{ "Dest", .{ .array = dest } },
    }) });
    try upd.set(root.num, .{ .dict = try write.makeDict(a, &.{
        .{ "Type", .{ .name = "Outlines" } },
        .{ "First", .{ .ref = item } },
        .{ "Last", .{ .ref = item } },
        .{ "Count", .{ .integer = 1 } },
    }) });
    cat = try write.dictWith(a, cat, "Outlines", .{ .ref = root });
    try upd.set(root_ref.num, .{ .dict = cat });
    return item;
}

/// Where an item sits in the tree, found by walking down from the root.
const Location = struct {
    /// The item or root that has the item as a child.
    parent: object.Ref,
    prev: ?object.Ref,
    item: object.Ref,
    next: ?object.Ref,
};

/// Whether `d` can be an outline item: it has a title and is not typed as one
/// of the other things a damaged or hostile `/First` or `/Next` might name.
fn isItem(d: Dict) bool {
    if (d.get("Type")) |t| if (t.asName()) |name| {
        for ([_][]const u8{ "Catalog", "Pages", "Page", "Annot" }) |other| {
            if (std.mem.eql(u8, name, other)) return false;
        }
    };
    return d.has("Title");
}

/// The item that `o` refers to, if it is one that has not been met before.
fn itemAt(upd: *write.Update, o: ?Object, seen: *std.AutoHashMapUnmanaged(u32, void)) Allocator.Error!?object.Ref {
    const ref = refOf(o) orelse return null;
    if (seen.contains(ref.num) or seen.count() >= max_items) return null;
    const d = upd.get(ref.num).asDict() orelse return null;
    if (!isItem(d)) return null;
    try seen.put(upd.allocator(), ref.num, {});
    return ref;
}

/// Finds item `num` among the descendants of `parent`, as `read` would list them.
fn locate(upd: *write.Update, parent: object.Ref, num: u32, depth: usize, seen: *std.AutoHashMapUnmanaged(u32, void)) Allocator.Error!?Location {
    if (depth >= max_depth) return null;
    const pd = upd.get(parent.num).asDict() orelse return null;
    var prev: ?object.Ref = null;
    var cursor = try itemAt(upd, pd.get("First"), seen);
    while (cursor) |item| {
        const d = upd.get(item.num).asDict() orelse break;
        if (item.num == num) {
            // Looked up before the walk goes on, so a /Next that loops back is not taken.
            return .{ .parent = parent, .prev = prev, .item = item, .next = try itemAt(upd, d.get("Next"), seen) };
        }
        if (try locate(upd, item, num, depth + 1, seen)) |found| return found;
        prev = item;
        cursor = try itemAt(upd, d.get("Next"), seen);
    }
    return null;
}

/// Removes outline item `num` and everything below it from the tree.
pub fn remove(upd: *write.Update, num: u32) EditError!void {
    const a = upd.allocator();
    const outlines = try outlineRoot(upd);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try seen.put(a, outlines.num, {});
    const at = try locate(upd, outlines, num, 0, &seen) orelse return error.NoSuchItem;
    try unlink(upd, at);
    try recountChain(upd, outlines, at.parent);
}

fn outlineRoot(upd: *write.Update) EditError!object.Ref {
    const root_ref = refOf(upd.doc.trailer.get("Root")) orelse return error.NoCatalog;
    const cat = upd.get(root_ref.num).asDict() orelse return error.NoCatalog;
    return refOf(cat.get("Outlines")) orelse error.NoSuchItem;
}

/// Takes the item out of its parent's list of children. The item's own entries
/// and the counts are left as they were.
fn unlink(upd: *write.Update, at: Location) EditError!void {
    const a = upd.allocator();
    const prev = at.prev;
    const next = at.next;
    if (prev) |p| {
        const pd = upd.get(p.num).asDict() orelse return error.NoSuchItem;
        try upd.set(p.num, .{ .dict = if (next) |n| try write.dictWith(a, pd, "Next", .{ .ref = n }) else try write.dictWithout(a, pd, "Next") });
    }
    if (next) |n| {
        const nd = upd.get(n.num).asDict() orelse return error.NoSuchItem;
        try upd.set(n.num, .{ .dict = if (prev) |p| try write.dictWith(a, nd, "Prev", .{ .ref = p }) else try write.dictWithout(a, nd, "Prev") });
    }
    var parent = upd.get(at.parent.num).asDict() orelse return error.NoSuchItem;
    if (prev == null) parent = if (next) |n| try write.dictWith(a, parent, "First", .{ .ref = n }) else try write.dictWithout(a, parent, "First");
    if (next == null) parent = if (prev) |p| try write.dictWith(a, parent, "Last", .{ .ref = p }) else try write.dictWithout(a, parent, "Last");
    try upd.set(at.parent.num, .{ .dict = parent });
}

/// Puts `item` (not in any list now) among the children of `parent`, in front
/// of the child `before`, or last when that is null.
fn link(upd: *write.Update, parent: object.Ref, item: object.Ref, before: ?u32) EditError!void {
    const a = upd.allocator();
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try seen.put(a, parent.num, {});
    var pd = upd.get(parent.num).asDict() orelse return error.NoSuchItem;
    var prev: ?object.Ref = null;
    var next: ?object.Ref = null;
    var found = before == null;
    var cursor = try itemAt(upd, pd.get("First"), &seen);
    while (cursor) |c| {
        if (before) |b| if (c.num == b) {
            next = c;
            found = true;
            break;
        };
        prev = c;
        const d = upd.get(c.num).asDict() orelse break;
        cursor = try itemAt(upd, d.get("Next"), &seen);
    }
    if (!found) return error.NoSuchItem;
    var id = upd.get(item.num).asDict() orelse return error.NoSuchItem;
    id = try write.dictWith(a, id, "Parent", .{ .ref = parent });
    id = if (prev) |p| try write.dictWith(a, id, "Prev", .{ .ref = p }) else try write.dictWithout(a, id, "Prev");
    id = if (next) |n| try write.dictWith(a, id, "Next", .{ .ref = n }) else try write.dictWithout(a, id, "Next");
    try upd.set(item.num, .{ .dict = id });
    if (prev) |p| {
        const pdict = upd.get(p.num).asDict() orelse return error.NoSuchItem;
        try upd.set(p.num, .{ .dict = try write.dictWith(a, pdict, "Next", .{ .ref = item }) });
    }
    if (next) |n| {
        const ndict = upd.get(n.num).asDict() orelse return error.NoSuchItem;
        try upd.set(n.num, .{ .dict = try write.dictWith(a, ndict, "Prev", .{ .ref = item }) });
    }
    if (prev == null) pd = try write.dictWith(a, pd, "First", .{ .ref = item });
    if (next == null) pd = try write.dictWith(a, pd, "Last", .{ .ref = item });
    try upd.set(parent.num, .{ .dict = pd });
}

/// Counts `start` again from its children, then each ancestor in turn up to
/// the root of the outline: every one counts its visible descendants.
fn recountChain(upd: *write.Update, outlines: object.Ref, start: object.Ref) EditError!void {
    const a = upd.allocator();
    const sd = upd.get(start.num).asDict() orelse return error.NoSuchItem;
    try upd.set(start.num, .{ .dict = try recount(upd, sd) });
    var child = start;
    var levels: usize = 0;
    while (child.num != outlines.num and levels < max_depth) : (levels += 1) {
        var walked: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try walked.put(a, outlines.num, {});
        const above = (try locate(upd, outlines, child.num, 0, &walked) orelse break).parent;
        const d = upd.get(above.num).asDict() orelse break;
        try upd.set(above.num, .{ .dict = try recount(upd, d) });
        child = above;
    }
}

/// Gives outline item `num` a new title.
pub fn rename(upd: *write.Update, num: u32, title: []const u8) EditError!void {
    const a = upd.allocator();
    const outlines = try outlineRoot(upd);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try seen.put(a, outlines.num, {});
    const at = try locate(upd, outlines, num, 0, &seen) orelse return error.NoSuchItem;
    const d = upd.get(at.item.num).asDict() orelse return error.NoSuchItem;
    try upd.set(num, .{ .dict = try write.dictWith(a, d, "Title", .{ .string = try write.textString(a, title) }) });
}

/// Moves item `num`, with everything below it, to be a child of `parent` (the
/// outline's top level when null), in front of its child `before` or last when
/// that is null. Moving an item into itself or below itself is refused.
pub fn move(upd: *write.Update, num: u32, parent: ?u32, before: ?u32) EditError!void {
    const a = upd.allocator();
    const outlines = try outlineRoot(upd);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try seen.put(a, outlines.num, {});
    const at = try locate(upd, outlines, num, 0, &seen) orelse return error.NoSuchItem;
    var target = outlines;
    if (parent) |pn| {
        if (pn == num) return error.WouldLoop;
        var s2: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try s2.put(a, outlines.num, {});
        target = (try locate(upd, outlines, pn, 0, &s2) orelse return error.NoSuchItem).item;
        // Below the item itself?
        var s3: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try s3.put(a, num, {});
        if (try locate(upd, at.item, pn, 0, &s3) != null) return error.WouldLoop;
    }
    // The place is checked before anything is changed.
    if (before) |b| {
        if (b == num) return error.NoSuchItem;
        var s4: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try s4.put(a, target.num, {});
        const td = upd.get(target.num).asDict() orelse return error.NoSuchItem;
        var cursor = try itemAt(upd, td.get("First"), &s4);
        var found = false;
        while (cursor) |c| {
            if (c.num == b) {
                found = true;
                break;
            }
            const d = upd.get(c.num).asDict() orelse break;
            cursor = try itemAt(upd, d.get("Next"), &s4);
        }
        if (!found) return error.NoSuchItem;
    }
    try unlink(upd, at);
    try link(upd, target, at.item, before);
    // Each call counts up to the root, so a node above both places is right after the second.
    try recountChain(upd, outlines, at.parent);
    try recountChain(upd, outlines, target);
}

/// Appends a bookmark like `add`, as the last child of outline item `parent`
/// (the top level when null).
pub fn addUnder(upd: *write.Update, parent: ?u32, page_num: u32, title: []const u8, top: ?f64) EditError!object.Ref {
    const pn = parent orelse return add(upd, page_num, title, top);
    if (page_num == 0) return error.DirectPage;
    if (top) |t| if (!(@abs(t) <= 1e7)) return error.BadDestination;
    const a = upd.allocator();
    const outlines = try outlineRoot(upd);
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    try seen.put(a, outlines.num, {});
    const at = try locate(upd, outlines, pn, 0, &seen) orelse return error.NoSuchItem;
    const dest = try a.dupe(Object, &.{
        .{ .ref = upd.refTo(page_num) },
        .{ .name = "XYZ" },
        .null,
        if (top) |t| Object{ .real = t } else .null,
        .null,
    });
    const item = try upd.add(.{ .dict = try write.makeDict(a, &.{
        .{ "Title", .{ .string = try write.textString(a, title) } },
        .{ "Parent", .{ .ref = at.item } },
        .{ "Dest", .{ .array = dest } },
    }) });
    try link(upd, at.item, item, null);
    try recountChain(upd, outlines, at.item);
    return item;
}

/// The `/Count` of `d`, direct or indirect.
fn countOf(upd: *write.Update, d: Dict) ?i64 {
    const v = d.get("Count") orelse return null;
    return switch (v) {
        .ref => |r| upd.get(r.num).asInt(),
        else => v.asInt(),
    };
}

/// `d` with `/Count` set from its children: the number of visible descendants
/// (open children count themselves and their own `/Count`). The sign of the old
/// count says whether `d` is open; no count means open for the root. The result
/// is at most `max_items`, whatever the counts in the file claim.
fn recount(upd: *write.Update, d: Dict) EditError!Dict {
    const a = upd.allocator();
    var n: i64 = 0;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var cursor = refOf(d.get("First"));
    while (cursor) |c| {
        if (seen.count() >= max_items or (try seen.getOrPut(a, c.num)).found_existing) break;
        const cd = upd.get(c.num).asDict() orelse break;
        const below = std.math.clamp(countOf(upd, cd) orelse 0, 0, max_items);
        n = @min(n + 1 + below, max_items);
        cursor = refOf(cd.get("Next"));
    }
    if (n == 0) return write.dictWithout(a, d, "Count");
    const closed = (countOf(upd, d) orelse 1) < 0;
    return write.dictWith(a, d, "Count", .{ .integer = if (closed) -n else n });
}

// ---- tests ---------------------------------------------------------------------------------------

const testing = std.testing;

test "outline: nesting, destinations, named destinations and loops" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    // Objects: 1 catalog, 2 pages, 3 and 4 pages, 5 outlines, 6 chapter, 7 section, 8 chapter two, 9 named.
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /Names << /Dests << /Names [(intro) [4 0 R /XYZ 10 90 0]] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /Type /Outlines /First 6 0 R /Last 8 0 R /Count 3 >>",
        "<< /Title (Chapter 1) /Parent 5 0 R /First 7 0 R /Last 7 0 R /Next 8 0 R /Count 1 /Dest [3 0 R /Fit] >>",
        "<< /Title <FEFF00E900E9> /Parent 6 0 R /Dest [4 0 R /XYZ 5 60 null] >>",
        // Chapter two goes by a named destination and its /Next loops back to chapter one.
        "<< /Title (Intro) /Parent 5 0 R /A << /S /GoTo /D (intro) >> /Next 6 0 R >>",
    };
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(aa, "%PDF-1.7\n");
    var offs: [bodies.len]usize = undefined;
    for (bodies, 0..) |b, i| {
        offs[i] = file.items.len;
        try file.print(aa, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, b });
    }
    const xpos = file.items.len;
    try file.print(aa, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offs) |o| try file.print(aa, "{d:0>10} 00000 n \n", .{o});
    try file.print(aa, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ bodies.len + 1, xpos });

    var doc = try Document.open(a, file.items, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    const items = try read(aa, &doc, pl);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("Chapter 1", items[0].title);
    try testing.expectEqual(@as(usize, 0), items[0].dest.?.page);
    try testing.expect(items[0].open);
    try testing.expectEqual(@as(usize, 1), items[0].children.len);
    try testing.expectEqualStrings("\u{e9}\u{e9}", items[0].children[0].title);
    try testing.expectEqual(@as(usize, 1), items[0].children[0].dest.?.page);
    try testing.expectEqual(@as(?f64, 5), items[0].children[0].dest.?.x);
    try testing.expectEqual(@as(?f64, 60), items[0].children[0].dest.?.y);
    // The named destination.
    try testing.expectEqualStrings("Intro", items[1].title);
    try testing.expectEqual(@as(usize, 1), items[1].dest.?.page);
    try testing.expectEqual(@as(?f64, 90), items[1].dest.?.y);
}

test "a document without an outline gives an empty list" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var doc = try Document.open(testing.allocator, try tests.page(arena.allocator(), "0 g", "", &.{}, ""), .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    try testing.expectEqual(@as(usize, 0), (try read(arena.allocator(), &doc, pl)).len);
}

test "bookmarks can be added to a document without an outline, and removed" {
    const tests = @import("interp_tests.zig");
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const bytes = try tests.page(aa, "0 g", "", &.{}, "");

    var doc = try Document.open(a, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(a, &doc);
    defer upd.deinit();
    _ = try add(&upd, 3, "caf\u{e9}", 80);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try upd.write(a, &out.writer);

    try @import("interp_tests.zig").expectSoundFile(out.written());
    var doc2 = try Document.open(a, out.written(), .{});
    defer doc2.deinit();
    try testing.expect(!doc2.repaired);
    const pl2 = try pages.PageList.build(&doc2);
    var items = try read(aa, &doc2, pl2);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("caf\u{e9}", items[0].title);
    try testing.expectEqual(@as(usize, 0), items[0].dest.?.page);
    try testing.expectEqual(@as(?f64, 80), items[0].dest.?.y);

    // A second and third bookmark join the list in order.
    var upd2 = try write.Update.init(a, &doc2);
    defer upd2.deinit();
    _ = try add(&upd2, 3, "two", null);
    _ = try add(&upd2, 3, "three", null);
    var out2: std.Io.Writer.Allocating = .init(a);
    defer out2.deinit();
    try upd2.write(a, &out2.writer);
    try @import("interp_tests.zig").expectSoundFile(out2.written());
    var doc3 = try Document.open(a, out2.written(), .{});
    defer doc3.deinit();
    const pl3 = try pages.PageList.build(&doc3);
    items = try read(aa, &doc3, pl3);
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("two", items[1].title);
    try testing.expectEqualStrings("three", items[2].title);

    // Remove the middle one, then the first.
    var upd3 = try write.Update.init(a, &doc3);
    defer upd3.deinit();
    try remove(&upd3, items[1].num);
    var out3: std.Io.Writer.Allocating = .init(a);
    defer out3.deinit();
    try upd3.write(a, &out3.writer);
    try @import("interp_tests.zig").expectSoundFile(out3.written());
    var doc4 = try Document.open(a, out3.written(), .{});
    defer doc4.deinit();
    const pl4 = try pages.PageList.build(&doc4);
    items = try read(aa, &doc4, pl4);
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("three", items[1].title);

    var upd4 = try write.Update.init(a, &doc4);
    defer upd4.deinit();
    try remove(&upd4, items[0].num);
    var out4: std.Io.Writer.Allocating = .init(a);
    defer out4.deinit();
    try upd4.write(a, &out4.writer);
    try @import("interp_tests.zig").expectSoundFile(out4.written());
    var doc5 = try Document.open(a, out4.written(), .{});
    defer doc5.deinit();
    const pl5 = try pages.PageList.build(&doc5);
    items = try read(aa, &doc5, pl5);
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("three", items[0].title);
}

test "remove refuses objects that are not items of the outline" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // A crafted /First names the page. Object 6 looks like an item but is not in the tree.
    const bytes = try tests.buildFile(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /First 3 0 R /Last 3 0 R >>",
        "<< /T (a form field) /Parent 4 0 R >>",
        "<< /Title (stray) /Parent 2 0 R >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    for ([_]u32{ 1, 2, 3, 4, 5, 6, 0, 99 }) |num| try testing.expectError(error.NoSuchItem, remove(&upd, num));
    try testing.expectEqual(@as(usize, 0), upd.changed.count());
}

test "remove takes the parent and the previous item from the tree, not from the item" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    // Items 5, 6, 7. Item 6 lies about its /Prev and /Parent.
    const bytes = try tests.buildFile(aa, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /Type /Outlines /First 5 0 R /Last 7 0 R /Count 3 >>",
        "<< /Title (one) /Parent 4 0 R /Next 6 0 R >>",
        "<< /Title (two) /Parent 2 0 R /Prev 3 0 R /Next 7 0 R >>",
        "<< /Title (three) /Parent 4 0 R /Prev 6 0 R >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try remove(&upd, 6);
    try testing.expect(!upd.changed.contains(2));
    try testing.expect(!upd.changed.contains(3));
    try testing.expectEqual(@as(u32, 7), upd.get(5).asDict().?.get("Next").?.ref.num);
    try testing.expectEqual(@as(u32, 5), upd.get(7).asDict().?.get("Prev").?.ref.num);
    try testing.expectEqual(@as(?i64, 2), upd.get(4).asDict().?.get("Count").?.asInt());
    // It is gone: a second call must not find it.
    try testing.expectError(error.NoSuchItem, remove(&upd, 6));
}

test "recount survives hostile /Count values and /Next loops" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try tests.buildFile(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /First 5 0 R /Last 6 0 R >>",
        "<< /Title (a) /Parent 4 0 R /Count 9223372036854775807 /Next 6 0 R >>",
        // An indirect /Count, and a /Next that loops back.
        "<< /Title (b) /Parent 4 0 R /Count 7 0 R /Next 5 0 R >>",
        "9223372036854775807",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    _ = try add(&upd, 3, "c", null);
    const count = upd.get(4).asDict().?.get("Count").?.asInt().?;
    try testing.expect(count >= 2 and count <= max_items);
}

test "name tree lookups are bounded however the tree repeats itself" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "<< /Kids [6 0 R 6 0 R 6 0 R 6 0 R 6 0 R 6 0 R 6 0 R 6 0 R] >>", "null" },
        // Direct kids sharing one array.
        .{ "<< /Kids 7 0 R >>", "[ << /Kids 7 0 R >> << /Kids 7 0 R >> << /Kids 7 0 R >> << /Kids 7 0 R >> ]" },
    }) |case| {
        const bytes = try tests.buildFile(a, &.{
            "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R /Names << /Dests 6 0 R >> >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R >>",
            "<< /First 5 0 R >>",
            "<< /Title (a) /Parent 4 0 R /Dest (zz) >>",
            case[0],
            case[1],
        });
        var doc = try Document.open(testing.allocator, bytes, .{});
        defer doc.deinit();
        const pl = try pages.PageList.build(&doc);
        const items = try read(a, &doc, pl);
        try testing.expectEqual(@as(usize, 1), items.len);
        try testing.expect(items[0].dest == null);
    }
}

/// Applies `edit` to a file and returns the bytes written.
fn edited(a: Allocator, bytes: []const u8, edit: *const fn (*write.Update) anyerror!void) ![]const u8 {
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try edit(&upd);
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(testing.allocator, &out.writer);
    try @import("interp_tests.zig").expectSoundFile(out.written());
    return out.written();
}

/// The titles of the top level and of the first item's children.
fn titles(a: Allocator, bytes: []const u8) ![]const u8 {
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pages.PageList.build(&doc);
    var out: std.ArrayList(u8) = .empty;
    for (try read(a, &doc, pl)) |item| try out.print(a, "{s},", .{item.title});
    return out.items;
}

fn addNew(upd: *write.Update) anyerror!void {
    _ = try add(upd, 3, "new", null);
}

test "add keeps the bookmarks of a direct /Outlines dictionary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try @import("interp_tests.zig").buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines << /First 4 0 R /Last 4 0 R /Count 1 >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /Title (old) >>",
    });
    const out = try edited(a, bytes, addNew);
    try testing.expectEqualStrings("old,new,", try titles(a, out));
    var doc = try Document.open(testing.allocator, out, .{});
    defer doc.deinit();
    const root = doc.catalog().?.get("Outlines").?.ref;
    try testing.expectEqual(root.num, doc.getObject(4).asDict().?.get("Parent").?.ref.num);
}

test "add appends after the real last bookmark, whatever /Last says" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "/First 5 0 R /Last 5 0 R", "/First 5 0 R", "/First 5 0 R /Last 3 0 R" }) |root| {
        const bytes = try @import("interp_tests.zig").buildFile(a, &.{
            "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R >>",
            try std.fmt.allocPrint(a, "<< {s} >>", .{root}),
            "<< /Title (one) /Parent 4 0 R /Next 6 0 R >>",
            "<< /Title (two) /Parent 4 0 R /Next 7 0 R >>",
            "<< /Title (three) /Parent 4 0 R >>",
        });
        const out = try edited(a, bytes, addNew);
        try testing.expectEqualStrings("one,two,three,new,", try titles(a, out));
        var doc = try Document.open(testing.allocator, out, .{});
        defer doc.deinit();
        try testing.expect(doc.getObject(3).asDict().?.get("Next") == null);
        try testing.expectEqual(@as(?i64, 4), doc.getObject(4).asDict().?.get("Count").?.asInt());
    }
}

test "remove updates the counts of all ancestors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // root > part (open) > chapter (open) > two sections
    const bytes = try @import("interp_tests.zig").buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R >>",
        "<< /First 5 0 R /Last 5 0 R /Count 4 >>",
        "<< /Title (part) /Parent 4 0 R /First 6 0 R /Last 6 0 R /Count 3 >>",
        "<< /Title (chapter) /Parent 5 0 R /First 7 0 R /Last 8 0 R /Count 2 >>",
        "<< /Title (s1) /Parent 6 0 R /Next 8 0 R >>",
        "<< /Title (s2) /Parent 6 0 R /Prev 7 0 R >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try remove(&upd, 7);
    for ([_]struct { u32, i64 }{ .{ 6, 1 }, .{ 5, 2 }, .{ 4, 3 } }) |want| {
        try testing.expectEqual(want[1], upd.get(want[0]).asDict().?.get("Count").?.asInt().?);
    }
    try remove(&upd, 8);
    try testing.expect(upd.get(6).asDict().?.get("Count") == null);
    try testing.expectEqual(@as(i64, 2), upd.get(4).asDict().?.get("Count").?.asInt().?);
    try testing.expectError(error.NoSuchItem, remove(&upd, 7));
}

test "reading: closed items, /FitH, the /Dests dictionary and a name tree with kids and limits" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 5 0 R /Dests << /old [4 0 R /Fit] >> /Names << /Dests << /Kids [10 0 R 11 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] >>",
        "<< /Type /Page >>",
        "<< /Type /Page >>",
        "<< /First 6 0 R /Last 8 0 R >>",
        "<< /Title (closed) /Parent 5 0 R /First 9 0 R /Last 9 0 R /Count -1 /Dest [4 0 R /FitH 70] /Next 7 0 R >>",
        "<< /Title (by name) /Parent 5 0 R /Dest /old /Next 8 0 R >>",
        "<< /Title (in tree) /Parent 5 0 R /Dest (peach) >>",
        "<< /Title (child) /Parent 6 0 R >>",
        // The wrong limits would hide the name; the right ones lead to it.
        "<< /Limits [(a) (c)] /Names [(apple) [3 0 R /Fit] (peach) [3 0 R /Fit]] >>",
        "<< /Limits [(m) (z)] /Names [(peach) [4 0 R /XYZ 1 2 0]] >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const items = try read(a, &doc, try pages.PageList.build(&doc));
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expect(!items[0].open);
    try testing.expectEqual(@as(usize, 1), items[0].children.len);
    try testing.expectEqual(@as(?f64, 70), items[0].dest.?.y);
    try testing.expect(items[0].dest.?.x == null);
    try testing.expectEqual(@as(usize, 1), items[1].dest.?.page);
    try testing.expectEqual(@as(usize, 1), items[2].dest.?.page);
    try testing.expectEqual(@as(?f64, 2), items[2].dest.?.y);
}

test "removing the last item updates /Last and /Prev, and a closed parent stays closed" {
    const tests = @import("interp_tests.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bytes = try tests.buildFile(arena.allocator(), &.{
        "<< /Type /Catalog /Pages 2 0 R /Outlines 4 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] >>",
        "<< /Type /Page >>",
        "<< /First 5 0 R /Last 5 0 R /Count 1 >>",
        "<< /Title (parent) /Parent 4 0 R /First 6 0 R /Last 8 0 R /Count -3 >>",
        "<< /Title (a) /Parent 5 0 R /Next 7 0 R >>",
        "<< /Title (b) /Parent 5 0 R /Prev 6 0 R /Next 8 0 R >>",
        "<< /Title (c) /Parent 5 0 R /Prev 7 0 R >>",
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    var upd = try write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    try remove(&upd, 8);
    const parent = upd.get(5).asDict().?;
    try testing.expectEqual(@as(u32, 7), parent.get("Last").?.ref.num);
    try testing.expect(upd.get(7).asDict().?.get("Next") == null);
    try testing.expectEqual(@as(i64, -2), parent.get("Count").?.asInt().?);
    try testing.expectEqual(@as(i64, 1), upd.get(4).asDict().?.get("Count").?.asInt().?);
}
