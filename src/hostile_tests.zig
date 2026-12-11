// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The readers of actions, media and the small items (decisions 0026 and 0027)
//! on damaged files. The damage is drawn from a fixed seed, so a failure comes
//! back. Errors are fine; a crash, a leak or a walk without end is not.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const action = @import("action.zig");
const Document = @import("document.zig").Document;
const image = @import("image.zig");
const media = @import("media.zig");
const pages = @import("pages.zig");
const portfolio = @import("portfolio.zig");
const thread = @import("thread.zig");
const buildFile = @import("interp_tests.zig").buildFile;

/// One of everything the readers look at.
fn everything(a: Allocator) ![]u8 {
    return buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R /OpenAction 4 0 R /Threads [11 0 R] /Collection 13 0 R" ++
            " /Names << /JavaScript << /Names [(a) 4 0 R] >> /EmbeddedFiles << /Names [(one) 14 0 R] >> >> >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [5 0 R 7 0 R 8 0 R 9 0 R 10 0 R]" ++
            " /AA << /O 4 0 R >> /Dur 2 /Trans << /S /Fly /Di 90 >> /Thumb 15 0 R >>",
        "<< /S /JavaScript /JS (x) /Next [5 0 R << /S /GoTo /D [3 0 R /Fit] >> 4 0 R] >>",
        "<< /Subtype /Screen /Rect [0 0 9 9] /A << /S /Rendition /R 6 0 R >> /AA << /PO 4 0 R >> >>",
        "<< /S /SR /R [6 0 R << /S /MR /C << /S /MCS /D << /S /MCD /D 14 0 R >> >> >>] >>",
        "<< /Subtype /Movie /Rect [0 0 9 9] /Movie << /F (m) /Aspect [4 3] >> /A << /Volume 1 >> >>",
        "<< /Subtype /3D /Rect [0 0 9 9] /3DD 15 0 R /3DV /F /Parent 8 0 R >>",
        "<< /Subtype /RichMedia /Rect [0 0 9 9] /RichMediaContent << /Assets << /Names [(k) 14 0 R] >> /Configurations [<< /Subtype /3D >>] >> >>",
        "<< /Subtype /Sound /Rect [0 0 9 9] /Sound 15 0 R /A << /S /Named /N /NextPage >> >>",
        "<< /F 12 0 R /I << /Title (t) >> >>",
        "<< /N 12 0 R /P 3 0 R /R [1 1 2 2] >>",
        "<< /Schema << /T << /Subtype /S /N (n) /O 1 >> >> /Sort << /S [/T] /A [true] >> /D (one) >>",
        "<< /Type /Filespec /F (f) /EF << /F 15 0 R >> /CI << /T << /D 1 /P (p) >> >> >>",
        "<< /Width 1 /Height 1 /ColorSpace [/Indexed /DeviceRGB 0 (abc)] /BitsPerComponent 8 /Length 1 >>\nstream\n0\nendstream",
    });
}

/// Every reader on one file. Only running out of memory is passed on.
fn readAll(gpa: Allocator, bytes: []const u8) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = Document.open(gpa, bytes, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {},
    };
    defer doc.deinit();
    const list = try pages.PageList.build(&doc);
    _ = try thread.list(a, &doc, list);
    _ = try portfolio.read(a, &doc);

    var reader = action.Reader.init(a, &doc, list);
    defer reader.deinit();
    _ = try reader.catalogActions();
    _ = try reader.documentScripts();
    for (0..@min(list.entries.len, 4)) |index| {
        const page = pages.page(&doc, list, index) orelse continue;
        _ = pages.presentation(&doc, page);
        if (try image.thumbnail(&doc, page)) |thumb| {
            _ = image.decode(&doc, a, thumb) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        _ = try reader.pageActions(page);
        for (doc.getArray(page.dict, "Annots") orelse &.{}) |entry| {
            if (doc.resolve(entry).asDict()) |d| _ = try reader.actionsOf(d);
        }
        for (try media.list(a, &doc, page)) |m| for (m.items) |item| {
            _ = media.extract(a, &doc, item, 1000) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }
}

test "hostile: actions, media and the small items on damaged files" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try everything(a);
    try readAll(testing.allocator, good);

    var prng: std.Random.DefaultPrng = .init(0x0027);
    const random = prng.random();
    // What changes the shape of an object, not only a value in it.
    const pieces = [_][]const u8{
        " 0 R",      "<<",   ">>",    "[",     "]",     "(",      ")",     "/",     " ",       "null", "true", "-1",
        "999999999", "1e99", "3 0 R", "4 0 R", "6 0 R", "12 0 R", "/Next", "/Kids", "/Parent",
    };
    const body = try a.alloc(u8, good.len);
    // A number no one expects, written over each number in turn.
    for ([_][]const u8{ "-1", "0 ", "999999999" }) |number| {
        for (1..good.len - number.len) |at| {
            if (good[at - 1] != ' ' or !std.ascii.isDigit(good[at])) continue;
            @memcpy(body, good);
            @memcpy(body[at..][0..number.len], number);
            try readAll(testing.allocator, body);
        }
    }
    for (0..3000) |_| {
        @memcpy(body, good);
        // In place, so that the table still finds the objects.
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            const at = random.uintLessThan(usize, body.len - piece.len);
            @memcpy(body[at..][0..piece.len], piece);
        }
        try readAll(testing.allocator, body);
    }
}
