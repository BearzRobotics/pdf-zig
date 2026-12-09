// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Viewer requests: layout, mode, preferences and the opening action (decision 0024, B).

const std = @import("std");
const testing = std.testing;
const pdf = @import("root.zig");
const viewer = pdf.viewer;
const it = @import("interp_tests.zig");

fn read(a: std.mem.Allocator, catalog_extra: []const u8) !viewer.Viewer {
    const bytes = try it.pageIn(a, catalog_extra, "", "", &.{}, "");
    var doc = try pdf.Document.open(a, bytes, .{});
    const pl = try pdf.pages.PageList.build(&doc);
    return viewer.read(a, &doc, pl);
}

test "nothing asked: the standard's defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try read(arena.allocator(), "");
    try testing.expectEqual(viewer.Viewer{}, v);
}

test "layout, mode and the preferences" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try read(arena.allocator(), " /PageLayout /TwoColumnRight /PageMode /FullScreen /ViewerPreferences << " ++
        "/HideToolbar true /HideMenubar true /HideWindowUI true /FitWindow true /CenterWindow true /DisplayDocTitle true " ++
        "/NonFullScreenPageMode /UseThumbs /Direction /R2L /PrintScaling /None /Duplex /DuplexFlipLongEdge " ++
        "/PickTrayByPDFSize false /NumCopies 3 /PrintPageRange [1 1 5 9 1 2 0 1 1 0 (x) 1] >>");
    try testing.expectEqual(viewer.PageLayout.two_column_right, v.page_layout);
    try testing.expectEqual(viewer.PageMode.full_screen, v.page_mode);
    try testing.expect(v.hide_toolbar and v.hide_menubar and v.hide_window_ui and v.fit_window and v.center_window and v.display_doc_title);
    try testing.expectEqual(viewer.PageMode.use_thumbs, v.non_full_screen_page_mode);
    try testing.expectEqual(viewer.Direction.r2l, v.direction);
    try testing.expectEqual(viewer.PrintScaling.none, v.print_scaling);
    try testing.expectEqual(viewer.Duplex.flip_long_edge, v.duplex.?);
    try testing.expectEqual(false, v.pick_tray_by_pdf_size.?);
    try testing.expectEqual(@as(u8, 3), v.num_copies.?);
    // Only the first range lies within the one page.
    try testing.expectEqual(@as(usize, 1), v.print_page_ranges.len);
    try testing.expectEqual(viewer.Range{ .first = 0, .last = 0 }, v.print_page_ranges[0]);
}

test "duplex, each way" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const short = try read(a, " /ViewerPreferences << /Duplex /DuplexFlipShortEdge >>");
    try testing.expectEqual(viewer.Duplex.flip_short_edge, short.duplex.?);
    const simplex = try read(a, " /ViewerPreferences << /Duplex /Simplex >>");
    try testing.expectEqual(viewer.Duplex.simplex, simplex.duplex.?);
    try testing.expect((try read(a, " /ViewerPreferences << >>")).duplex == null);
}

test "values the standard does not name give the default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const v = try read(arena.allocator(), " /PageLayout /Spiral /PageMode /Wide /ViewerPreferences << " ++
        "/HideToolbar (yes) /NonFullScreenPageMode /FullScreen /Direction /TTB /PrintScaling /Fit /Duplex /Both /NumCopies 9 >>");
    try testing.expectEqual(viewer.Viewer{}, v);
    // /FullScreen and /UseAttachments belong to /PageMode alone.
    const w = try read(arena.allocator(), " /PageMode /UseAttachments /ViewerPreferences << /NumCopies 0 /NonFullScreenPageMode /UseAttachments >>");
    try testing.expectEqual(viewer.PageMode.use_attachments, w.page_mode);
    try testing.expectEqual(viewer.PageMode.use_none, w.non_full_screen_page_mode);
    try testing.expect(w.num_copies == null);
    // A catalog entry of the wrong type is nothing.
    const x = try read(arena.allocator(), " /PageLayout 5 /ViewerPreferences [1 2]");
    try testing.expectEqual(viewer.Viewer{}, x);
}

test "the opening action: a place, or what it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = try read(a, " /OpenAction [3 0 R /XYZ 5 60 0]");
    try testing.expectEqual(pdf.outline.Destination{ .page = 0, .x = 5, .y = 60 }, at.open.?.page);
    const goto = try read(a, " /OpenAction << /S /GoTo /D [3 0 R /FitH 40] >>");
    try testing.expectEqual(pdf.outline.Destination{ .page = 0, .y = 40 }, goto.open.?.page);
    const dict = try read(a, " /OpenAction << /D [3 0 R /Fit] >>");
    try testing.expectEqual(pdf.outline.Destination{ .page = 0 }, dict.open.?.page);
    const named = try read(a, " /OpenAction << /S /Named /N /LastPage >>");
    try testing.expectEqualStrings("LastPage", named.open.?.named);
    const js = try read(a, " /OpenAction << /S /JavaScript /JS (app.alert(1)) >>");
    try testing.expectEqualStrings("JavaScript", js.open.?.unsupported);
    const uri = try read(a, " /OpenAction << /S /URI /URI (https://example.org/) >>");
    try testing.expectEqualStrings("https://example.org/", uri.open.?.uri);
    const missing = try read(a, " /OpenAction [99 0 R /Fit]");
    try testing.expectEqualStrings("GoTo", missing.open.?.unsupported);
    const junk = try read(a, " /OpenAction 7");
    try testing.expectEqualStrings("", junk.open.?.unsupported);
    // A loop of references does not hang.
    const loop = try read(a, " /OpenAction << /S /GoTo /D << /D << /D 1 >> >> >>");
    try testing.expectEqualStrings("GoTo", loop.open.?.unsupported);
}

test "only so many page ranges are read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var ranges: std.ArrayList(u8) = .empty;
    for (0..100) |_| try ranges.appendSlice(a, "1 1 ");
    const catalog = try std.fmt.allocPrint(a, " /ViewerPreferences << /PrintPageRange [{s}] >>", .{ranges.items});
    const v = try read(a, catalog);
    try testing.expectEqual(@as(usize, viewer.max_ranges), v.print_page_ranges.len);
}

test "every allocation failing in turn" {
    var outer = std.heap.ArenaAllocator.init(testing.allocator);
    defer outer.deinit();
    const bytes = try it.pageIn(outer.allocator(), " /PageLayout /OneColumn /ViewerPreferences << /PrintPageRange [1 1] >> /OpenAction << /S /Launch /F (x) >>", "", "", &.{}, "");
    var fail: usize = 0;
    while (fail < 200) : (fail += 1) {
        var fa = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail, .resize_fail_index = 0 });
        var arena = std.heap.ArenaAllocator.init(fa.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        var doc = pdf.Document.open(fa.allocator(), bytes, .{}) catch continue;
        defer doc.deinit();
        const pl = pdf.pages.PageList.build(&doc) catch continue;
        if (viewer.read(a, &doc, pl)) |v| {
            if (!fa.has_induced_failure) {
                try testing.expectEqual(viewer.PageLayout.one_column, v.page_layout);
                break;
            }
        } else |_| {}
    }
}
