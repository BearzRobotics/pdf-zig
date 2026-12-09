// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! What the file asks of a viewer when it is opened: the page layout and mode
//! (ISO 32000-1:2008, 7.7.2), the viewer preferences (12.2) and the opening
//! action (7.7.2, `/OpenAction`).
//!
//! These are requests, not rules. Nothing here runs an action: the opening
//! action is given as a place in the file or as the kind of action it is, and
//! a viewer decides what to do. A value that is not one the standard names
//! gives the standard's default, and nothing fails.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const outline = @import("outline.zig");
const link = @import("link.zig");

const Dict = object.Dict;
const Document = document.Document;

/// Ranges kept from `/PrintPageRange`, and the longest array read.
pub const max_ranges = 64;

pub const PageLayout = enum { single_page, one_column, two_column_left, two_column_right, two_page_left, two_page_right };
pub const PageMode = enum { use_none, use_outlines, use_thumbs, full_screen, use_oc, use_attachments };
pub const Direction = enum { l2r, r2l };
pub const PrintScaling = enum { app_default, none };
pub const Duplex = enum { simplex, flip_short_edge, flip_long_edge };

/// A range of pages to print, 0-based and inclusive.
pub const Range = struct { first: usize, last: usize };

pub const Viewer = struct {
    page_layout: PageLayout = .single_page,
    page_mode: PageMode = .use_none,
    hide_toolbar: bool = false,
    hide_menubar: bool = false,
    hide_window_ui: bool = false,
    fit_window: bool = false,
    center_window: bool = false,
    display_doc_title: bool = false,
    /// The mode to leave full-screen for; only `/UseNone`, `/UseOutlines`,
    /// `/UseThumbs` and `/UseOC` are allowed.
    non_full_screen_page_mode: PageMode = .use_none,
    /// Reading direction, for a viewer that lays out pages side by side.
    direction: Direction = .l2r,
    print_scaling: PrintScaling = .app_default,
    duplex: ?Duplex = null,
    pick_tray_by_pdf_size: ?bool = null,
    /// 1 to 5 when the file gives a count in that range.
    num_copies: ?u8 = null,
    /// Ranges inside the document; those that are not are dropped.
    print_page_ranges: []const Range = &.{},
    /// Where the file asks to be opened, or the action it asks for.
    open: ?link.Target = null,
};

/// The requests of `doc`, allocated from `a` (use an arena).
pub fn read(a: Allocator, doc: *Document, page_list: pages.PageList) Allocator.Error!Viewer {
    var out: Viewer = .{};
    const oom_before = doc.oom_events;
    const cat = doc.catalog() orelse return out;
    if (doc.getName(cat, "PageLayout")) |n| out.page_layout = layoutOf(n);
    if (doc.getName(cat, "PageMode")) |n| out.page_mode = modeOf(n, true);
    if (doc.getDict(cat, "ViewerPreferences")) |vp| {
        out.hide_toolbar = flag(doc, vp, "HideToolbar") orelse false;
        out.hide_menubar = flag(doc, vp, "HideMenubar") orelse false;
        out.hide_window_ui = flag(doc, vp, "HideWindowUI") orelse false;
        out.fit_window = flag(doc, vp, "FitWindow") orelse false;
        out.center_window = flag(doc, vp, "CenterWindow") orelse false;
        out.display_doc_title = flag(doc, vp, "DisplayDocTitle") orelse false;
        if (doc.getName(vp, "NonFullScreenPageMode")) |n| out.non_full_screen_page_mode = modeOf(n, false);
        if (doc.getName(vp, "Direction")) |n| {
            if (std.mem.eql(u8, n, "R2L")) out.direction = .r2l;
        }
        if (doc.getName(vp, "PrintScaling")) |n| {
            if (std.mem.eql(u8, n, "None")) out.print_scaling = .none;
        }
        if (doc.getName(vp, "Duplex")) |n| {
            if (std.mem.eql(u8, n, "Simplex")) out.duplex = .simplex;
            if (std.mem.eql(u8, n, "DuplexFlipShortEdge")) out.duplex = .flip_short_edge;
            if (std.mem.eql(u8, n, "DuplexFlipLongEdge")) out.duplex = .flip_long_edge;
        }
        out.pick_tray_by_pdf_size = flag(doc, vp, "PickTrayByPDFSize");
        if (doc.getInt(vp, "NumCopies")) |n| {
            if (n >= 1 and n <= 5) out.num_copies = @intCast(n);
        }
        if (doc.getArray(vp, "PrintPageRange")) |arr| {
            var ranges: std.ArrayList(Range) = .empty;
            errdefer ranges.deinit(a);
            var i: usize = 0;
            while (i + 1 < arr.len and i < 2 * max_ranges) : (i += 2) {
                const first = doc.resolve(arr[i]);
                const last = doc.resolve(arr[i + 1]);
                if (first != .integer or last != .integer) continue;
                // The file counts from 1.
                if (first.integer < 1 or last.integer < first.integer or last.integer > page_list.entries.len) continue;
                try ranges.append(a, .{ .first = @intCast(first.integer - 1), .last = @intCast(last.integer - 1) });
            }
            out.print_page_ranges = try ranges.toOwnedSlice(a);
        }
    }
    if (cat.get("OpenAction")) |action| {
        var work: outline.Work = .{ .index_allocator = doc.arena.child_allocator };
        defer work.deinit();
        out.open = try link.objectTarget(a, doc, page_list, action, &work);
    }
    try doc.checkMemory(oom_before);
    return out;
}

fn layoutOf(n: []const u8) PageLayout {
    const eql = std.mem.eql;
    if (eql(u8, n, "OneColumn")) return .one_column;
    if (eql(u8, n, "TwoColumnLeft")) return .two_column_left;
    if (eql(u8, n, "TwoColumnRight")) return .two_column_right;
    if (eql(u8, n, "TwoPageLeft")) return .two_page_left;
    if (eql(u8, n, "TwoPageRight")) return .two_page_right;
    return .single_page;
}

/// `full` allows the modes that only `/PageMode` has.
fn modeOf(n: []const u8, full: bool) PageMode {
    const eql = std.mem.eql;
    if (eql(u8, n, "UseOutlines")) return .use_outlines;
    if (eql(u8, n, "UseThumbs")) return .use_thumbs;
    if (eql(u8, n, "UseOC")) return .use_oc;
    if (full and eql(u8, n, "FullScreen")) return .full_screen;
    if (full and eql(u8, n, "UseAttachments")) return .use_attachments;
    return .use_none;
}

fn flag(doc: *Document, d: Dict, key: []const u8) ?bool {
    const v = doc.get(d, key) orelse return null;
    return if (v == .boolean) v.boolean else null;
}
