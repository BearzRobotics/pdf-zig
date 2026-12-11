// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Sound, movies, renditions, 3D and rich media made from the standard's tables
//! (decision 0027, step A).

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Document = @import("document.zig").Document;
const pages = @import("pages.zig");
const media = @import("media.zig");
const buildFile = @import("interp_tests.zig").buildFile;

/// A one-page file: the page's annotations, and objects numbered from 4.
fn file(a: Allocator, annots: []const u8, extra: []const []const u8) ![]u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, "<< /Type /Catalog /Pages 2 0 R >>");
    try bodies.append(a, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [{s}] >>", .{annots}));
    try bodies.appendSlice(a, extra);
    return buildFile(a, bodies.items);
}

fn stream(a: Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

const Opened = struct {
    doc: Document,
    found: []const media.Media,

    fn open(self: *Opened, a: Allocator, bytes: []const u8) !void {
        self.doc = try Document.open(testing.allocator, bytes, .{});
        errdefer self.doc.deinit();
        const list = try pages.PageList.build(&self.doc);
        self.found = try media.list(a, &self.doc, pages.page(&self.doc, list, 0).?);
    }
};

fn expectData(a: Allocator, doc: *Document, item: media.Item, data: []const u8) !void {
    try testing.expectEqualStrings(data, try media.extract(a, doc, item, 1000));
}

test "media: a sound and a movie" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Opened = undefined;
    try o.open(a, try file(a, "4 0 R 6 0 R 8 0 R", &.{
        "<< /Subtype /Sound /Rect [0 0 10 20] /Contents (beep) /Sound 5 0 R >>",
        try stream(a, "/Type /Sound /R 8000 /C 2 /B 16 /E /Signed", "SAMPLES"),
        "<< /Subtype /Movie /Rect [0 0 9 9] /T (film) /Movie << /F 7 0 R /Aspect [4 3] /Rotate -90 /Poster true >> /A << /ShowControls true /Mode /Repeat /Volume 5 >> >>",
        "<< /Type /Filespec /F (clip.mov) /UF (clip.mov) >>",
        // Nothing here: no rectangle, and not media.
        "<< /Subtype /Sound >>",
    }));
    defer o.doc.deinit();
    try testing.expectEqual(2, o.found.len);

    const beep = o.found[0];
    try testing.expectEqual(media.Kind.sound, beep.kind);
    try testing.expectEqual(4, beep.num);
    try testing.expectEqual(20, beep.rect.y1);
    try testing.expectEqualStrings("beep", beep.title);
    const s = beep.sound.?;
    try testing.expectEqual(8000, s.rate);
    try testing.expectEqual(2, s.channels);
    try testing.expectEqual(16, s.bits);
    try testing.expectEqualStrings("Signed", s.encoding);
    try testing.expectEqual(1, beep.items.len);
    try expectData(a, &o.doc, beep.items[0], "SAMPLES");

    const film = o.found[1];
    try testing.expectEqualStrings("film", film.title);
    const m = film.movie.?;
    try testing.expectEqual([2]f64{ 4, 3 }, m.aspect.?);
    try testing.expectEqual(270, m.rotate);
    try testing.expect(m.poster_from_movie and m.controls);
    try testing.expectEqualStrings("Repeat", m.mode);
    try testing.expectEqual(1, m.volume);
    try testing.expectEqual(1, film.items.len);
    try testing.expectEqualStrings("clip.mov", film.items[0].external);
    try testing.expectEqual(null, film.items[0].stream);
    try testing.expectError(error.Undecodable, media.extract(a, &o.doc, film.items[0], 1000));
}

test "media: renditions of a screen, through selectors, sections and next actions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Opened = undefined;
    try o.open(a, try file(a, "4 0 R", &.{
        "<< /Subtype /Screen /Rect [0 0 9 9] /A << /S /JavaScript /JS (x) /Next 5 0 R >> /AA << /PO 11 0 R >> >>",
        // A selector holding itself.
        "<< /S /Rendition /R 6 0 R /Next [5 0 R] >>",
        // The last is the same content as 10 0 obj, written again.
        "<< /S /SR /R [6 0 R 7 0 R 10 0 R << /S /MR /C << /S /MCD /N (far) /D << /FS /URL /F (http://example.org/b) >> >> >>] >>",
        "<< /S /MR /N (low) /C << /S /MCS /D 8 0 R >> >>",
        "<< /S /MCD /CT (video/mp4) /D << /Type /Filespec /F (a.mp4) /EF << /F 9 0 R >> >> >>",
        try stream(a, "/Type /EmbeddedFile", "VIDEO"),
        "<< /S /MR /C << /S /MCD /N (far) /D << /FS /URL /F (http://example.org/b) >> >> >>",
        // Reached only from the additional actions: a clip whose stream names
        // another file.
        "<< /S /Rendition /R 12 0 R >>",
        "<< /S /MR /C << /S /MCD /N (open) /D 13 0 R >> >>",
        try stream(a, "/F (outside.mp4)", ""),
    }));
    defer o.doc.deinit();
    const items = o.found[0].items;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("open", items[2].name);
    try testing.expectEqualStrings("outside.mp4", items[2].external);
    try testing.expectEqual(null, items[2].stream);
    try testing.expectEqualStrings("low", items[0].name);
    try testing.expectEqualStrings("video/mp4", items[0].mime);
    try expectData(a, &o.doc, items[0], "VIDEO");
    try testing.expectError(error.TooLarge, media.extract(a, &o.doc, items[0], 4));
    try testing.expectEqualStrings("far", items[1].name);
    try testing.expectEqualStrings("http://example.org/b", items[1].external);
}

test "media: 3D with its default view, and rich media" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Opened = undefined;
    try o.open(a, try file(a, "4 0 R 7 0 R 8 0 R", &.{
        "<< /Subtype /3D /Rect [0 0 9 9] /3DD << /Type /3DRef /3DD 5 0 R >> /3DV /L >>",
        try stream(a, "/Type /3D /Subtype /U3D /VA [<< /XN (front) >> 6 0 R]", "MODEL"),
        "<< /IN (side) >>",
        "<< /Subtype /3D /Rect [0 0 9 9] /3DD 5 0 R >>",
        "<< /Subtype /RichMedia /Rect [0 0 9 9] /RichMediaContent << /Assets << /Kids [<< /Names [(m.swf) 9 0 R] >>] >> /Configurations [<< /Subtype /Flash >>] >> >>",
        "<< /Type /Filespec /F (m.swf) /EF << /F 10 0 R >> >>",
        try stream(a, "/Type /EmbeddedFile /Subtype /application#2Fx-shockwave-flash", "FLASH"),
    }));
    defer o.doc.deinit();
    try testing.expectEqual(3, o.found.len);
    try testing.expectEqualStrings("side", o.found[0].view);
    try testing.expectEqualStrings("U3D", o.found[0].items[0].mime);
    try expectData(a, &o.doc, o.found[0].items[0], "MODEL");
    // Without a choice, the first view.
    try testing.expectEqualStrings("front", o.found[1].view);
    const rich = o.found[2];
    try testing.expectEqualStrings("m.swf", rich.items[0].name);
    try testing.expectEqualStrings("application/x-shockwave-flash", rich.items[0].mime);
    try expectData(a, &o.doc, rich.items[0], "FLASH");
    try testing.expectEqual(1, rich.configurations.len);
    try testing.expectEqualStrings("Flash", rich.configurations[0]);
}

test "media: bad values give defaults, and every allocation failure is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try file(a, "4 0 R 6 0 R 7 0 R", &.{
        "<< /Subtype /Sound /Rect [0 0 9 9] /Sound 5 0 R >>",
        try stream(a, "/R -1 /C 100000 /B 0", "S"),
        "<< /Subtype /Movie /Rect [0 0 9 9] /Movie << /F (m) /Aspect [0 1] /Rotate 45 >> >>",
        "<< /Subtype /3D /Rect [0 0 9 9] /3DD (not a stream) >>",
    });
    var o: Opened = undefined;
    try o.open(a, bytes);
    defer o.doc.deinit();
    const s = o.found[0].sound.?;
    try testing.expectEqual(0, s.rate);
    try testing.expectEqual(1, s.channels);
    try testing.expectEqual(8, s.bits);
    try testing.expectEqualStrings("Raw", s.encoding);
    try testing.expectEqual(null, o.found[1].movie.?.aspect);
    try testing.expectEqual(0, o.found[1].movie.?.rotate);
    try testing.expectEqual(0, o.found[2].items.len);
    try testing.checkAllAllocationFailures(testing.allocator, listAll, .{bytes});
}

fn listAll(gpa: Allocator, bytes: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var doc = try Document.open(gpa, bytes, .{});
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    _ = try media.list(arena.allocator(), &doc, pages.page(&doc, list, 0) orelse return error.OutOfMemory);
}
