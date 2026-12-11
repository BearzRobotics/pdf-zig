// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Transitions, thumbnails, article threads and portfolios made from the
//! standard's tables (decision 0027, step B).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const image = @import("image.zig");
const pages = @import("pages.zig");
const portfolio = @import("portfolio.zig");
const thread = @import("thread.zig");
const buildFile = @import("interp_tests.zig").buildFile;

/// Two pages (objects 3 and 4), extra catalog and first-page entries, and
/// objects numbered from 5.
fn file(a: Allocator, catalog: []const u8, page: []const u8, extra: []const []const u8) ![]u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{catalog}));
    try bodies.append(a, "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>");
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] {s} >>", .{page}));
    try bodies.append(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>");
    try bodies.appendSlice(a, extra);
    return buildFile(a, bodies.items);
}

test "small: a page's transition, display time and thumbnail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try file(
        a,
        "",
        "/Dur 2.5 /Trans << /S /Fly /D 3 /Dm /V /M /O /Di /None /SS 0.5 /B true >> /Thumb 5 0 R",
        &.{"<< /Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Length 2 >>\nstream\nAz\nendstream"},
    ), .{});
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    const first = pages.page(&doc, list, 0).?;

    const p = pages.presentation(&doc, first);
    try testing.expectEqual(2.5, p.display_time.?);
    const t = p.transition.?;
    try testing.expectEqual(pages.Transition.Style.fly, t.style);
    try testing.expectEqual(3, t.duration);
    try testing.expect(t.vertical and t.outward and t.opaque_area);
    try testing.expectEqual(null, t.direction);
    try testing.expectEqual(0.5, t.scale);

    const thumb = (try image.thumbnail(&doc, first)).?;
    const px = (try image.decode(&doc, a, thumb)).pixels;
    try testing.expectEqual(2, px.width);
    try testing.expectEqualSlices(u8, &.{ 'A', 'A', 'A', 255, 'z', 'z', 'z', 255 }, px.rgba);

    const second = pages.page(&doc, list, 1).?;
    try testing.expectEqual(null, pages.presentation(&doc, second).transition);
    try testing.expectEqual(null, pages.presentation(&doc, second).display_time);
    try testing.expectEqual(null, try image.thumbnail(&doc, second));
}

test "small: transition defaults and values that cannot be" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try file(a, "", "/Dur -1 /Trans << /S /Nonsense /D -2 /Di 100 >>", &.{}), .{});
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    const p = pages.presentation(&doc, pages.page(&doc, list, 0).?);
    try testing.expectEqual(null, p.display_time);
    try testing.expectEqual(pages.Transition{}, p.transition.?);
}

test "small: article threads, whose ring ends the walk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try file(a, "/Threads [5 0 R 9 0 R]", "", &.{
        "<< /F 6 0 R /I << /Title (News) /Author (A) /Subject (S) /Keywords (k) >> >>",
        "<< /T 5 0 R /N 7 0 R /P 3 0 R /R [10 20 30 40] >>",
        "<< /N 8 0 R /P 4 0 R /R [1 2 3 4] >>",
        "<< /N 6 0 R /P 99 0 R /R [5 5 6 6] >>",
        // A thread that runs into another's beads.
        "<< /F 7 0 R >>",
    }), .{});
    defer doc.deinit();
    const found = try thread.list(a, &doc, try pages.PageList.build(&doc));
    try testing.expectEqual(2, found.len);
    try testing.expectEqualStrings("News", found[0].title);
    try testing.expectEqualStrings("A", found[0].author);
    try testing.expectEqualStrings("S", found[0].subject);
    try testing.expectEqualStrings("k", found[0].keywords);
    try testing.expectEqual(3, found[0].beads.len);
    try testing.expectEqual(0, found[0].beads[0].page.?);
    try testing.expectEqual(40, found[0].beads[0].rect.y1);
    try testing.expectEqual(1, found[0].beads[1].page.?);
    try testing.expectEqual(null, found[0].beads[2].page);
    try testing.expectEqual(0, found[1].beads.len);
}

test "small: a portfolio's columns, sort order and values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try file(a, "/Collection 5 0 R /Names << /EmbeddedFiles << /Names [(one) 6 0 R (two) 7 0 R] >> >>", "", &.{
        "<< /View /T /D (two) /Sort << /S [/Num /Title] /A [false] >> /Schema <<" ++
            " /Title << /Subtype /S /N (Name) >>" ++
            " /Num << /Subtype /N /N (Number) /O 2 /V false >>" ++
            " /Size << /Subtype /Size /N (Bytes) /O 1 /E true >>" ++
            " /Odd << /Subtype /Wrong /N (x) >> >> >>",
        "<< /Type /Filespec /F (one) /CI << /Title (First) /Num << /D 7 /P (No. ) >> >> >>",
        "<< /Type /Filespec /F (two) >>",
    }), .{});
    defer doc.deinit();
    const p = (try portfolio.read(a, &doc)).?;
    try testing.expectEqual(portfolio.View.tile, p.view);
    try testing.expectEqualStrings("two", p.initial);
    try testing.expectEqual(3, p.columns.len);
    try testing.expectEqualStrings("Bytes", p.columns[0].name);
    try testing.expect(p.columns[0].editable and p.columns[0].visible);
    try testing.expectEqual(portfolio.Kind.number, p.columns[1].kind);
    try testing.expect(!p.columns[1].visible);
    try testing.expectEqualStrings("Title", p.columns[2].key);
    try testing.expectEqual(2, p.sort.len);
    try testing.expectEqualStrings("Num", p.sort[0].key);
    try testing.expect(!p.sort[0].ascending and p.sort[1].ascending);
    try testing.expectEqual(1, p.entries.len);
    try testing.expectEqualStrings("one", p.entries[0].file);
    try testing.expectEqualStrings("No. 7", p.entries[0].values[0].text);
    try testing.expectEqualStrings("First", p.entries[0].values[1].text);
}

fn readSmall(gpa: Allocator, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    const threads = try thread.list(a, &doc, list);
    const p = try portfolio.read(a, &doc);
    const thumb = try image.thumbnail(&doc, pages.page(&doc, list, 0) orelse return error.OutOfMemory);
    try testing.expectEqual(1, threads.len);
    try testing.expectEqual(1, p.?.entries.len);
    try testing.expect(thumb != null);
}

test "small: allocation failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try file(a, "/Threads [5 0 R] /Collection << /Schema << /T << /Subtype /S /N (n) >> >> >> /Names << /EmbeddedFiles << /Names [(one) 7 0 R] >> >>", "/Thumb 8 0 R", &.{
        "<< /F 6 0 R /I << /Title (t) >> >>",
        "<< /N 6 0 R /P 3 0 R /R [1 1 2 2] >>",
        "<< /Type /Filespec /CI << /T (v) >> >>",
        "<< /Width 1 /Height 1 /ColorSpace [/Indexed /DeviceRGB 0 (abc)] /BitsPerComponent 8 /Length 1 >>\nstream\n0\nendstream",
    });
    try testing.checkAllAllocationFailures(testing.allocator, readSmall, .{bytes});
}
