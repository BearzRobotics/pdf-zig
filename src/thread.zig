// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Article threads (ISO 32000-1 12.4.3): the areas of pages that make up one
//! article, in reading order (decision 0027).

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const object = @import("object.zig");
const pages = @import("pages.zig");
const write = @import("write.zig");

const Document = document.Document;
const Dict = object.Dict;

/// Most threads listed.
pub const max_threads = 1000;
/// Most beads listed in all threads together.
pub const max_beads = 100_000;

pub const Bead = struct {
    /// The page's index, or null if the file names no page of the document.
    page: ?usize,
    /// In page space (y up).
    rect: pages.Rect,
};

pub const Thread = struct {
    /// From the thread's information dictionary, as UTF-8; empty if absent.
    title: []const u8 = "",
    author: []const u8 = "",
    subject: []const u8 = "",
    keywords: []const u8 = "",
    beads: []const Bead,
};

/// The threads of `doc`, allocated from `a`. A thread's walk ends at a bead
/// already listed, which is how its ring closes.
pub fn list(a: Allocator, doc: *Document, page_list: pages.PageList) Allocator.Error![]const Thread {
    const before = doc.oom_events;
    var out: std.ArrayList(Thread) = .empty;
    const cat = doc.catalog() orelse return out.items;
    const threads = doc.getArray(cat, "Threads") orelse return out.items;

    var numbers: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (page_list.entries, 0..) |e, i| if (e.num != 0) try numbers.put(a, e.num, i);

    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var text_left: usize = 1 << 20;
    var beads_left: usize = max_beads;
    for (threads) |entry| {
        if (out.items.len >= max_threads) break;
        const d = doc.resolve(entry).asDict() orelse continue;
        var beads: std.ArrayList(Bead) = .empty;
        var next = d.get("F");
        while (next) |at| {
            if (beads_left == 0) break;
            // A bead is an indirect object (table 161).
            if (at != .ref) break;
            if ((try seen.getOrPut(a, at.ref.num)).found_existing) break;
            const bead = doc.resolve(at).asDict() orelse break;
            beads_left -= 1;
            next = bead.get("N");
            const corners = doc.getArray(bead, "R") orelse continue;
            const page: ?usize = if (bead.get("P")) |p| (if (p == .ref) numbers.get(p.ref.num) else null) else null;
            try beads.append(a, .{ .page = page, .rect = pages.rectFrom(doc, corners) orelse continue });
        }
        var thread: Thread = .{ .beads = beads.items };
        if (doc.getDict(d, "I")) |info| {
            thread.title = try text(a, doc, info, "Title", &text_left);
            thread.author = try text(a, doc, info, "Author", &text_left);
            thread.subject = try text(a, doc, info, "Subject", &text_left);
            thread.keywords = try text(a, doc, info, "Keywords", &text_left);
        }
        try out.append(a, thread);
    }
    try doc.checkMemory(before);
    return out.items;
}

fn text(a: Allocator, doc: *Document, d: Dict, key: []const u8, left: *usize) Allocator.Error![]const u8 {
    const v = doc.get(d, key) orelse return "";
    return if (v == .string) write.listedText(a, v.string, left) else "";
}
