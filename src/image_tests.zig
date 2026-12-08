// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Image decoding on hand-built images.

const std = @import("std");
const pdf = @import("root.zig");
const it = @import("interp_tests.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;

/// A page that draws image object 5 (and 6, 7 as extra objects) and the pixels of
/// the first image command decoded.
fn imageBody(a: Allocator, dict: []const u8, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "<< /Type /XObject /Subtype /Image {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

fn decodeFirst(a: Allocator, objs: []const []const u8, fill: []const u8) !pdf.image.Pixels {
    const bytes = try it.page(a, try std.fmt.allocPrint(a, "{s} q 10 0 0 10 0 0 cm /Im0 Do Q", .{fill}), "/XObject << /Im0 5 0 R >>", objs, "");
    const r = try it.render(bytes);
    defer it.done(r);
    for (r.list.commands) |c| if (c == .image) {
        const res = try pdf.image.decode(&r.doc, a, c.image);
        switch (res) {
            .pixels => |p| return .{
                .width = p.width,
                .height = p.height,
                .rgba = try a.dupe(u8, p.rgba),
                // The codec's name is all that outlives the document.
                .pending_mask = if (p.pending_mask) |mask| .{ .codec = .{ .name = try a.dupe(u8, mask.codec.name), .data = "", .parms = .{} }, .dict = .{} } else null,
            },
            .codec => return error.TestUnexpectedResult,
        }
    };
    return error.TestUnexpectedResult;
}

test "RGB 8 bit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\x00\x00\x00\x00\xff")}, "");
    try testing.expectEqual(@as(u32, 2), px.width);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, px.rgba);
}

test "gray: 1 bit with /Decode inverted, and 16 bit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 4 pixels in one byte: 1 0 1 0 ; with Decode [1 0], 1 is black.
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 1 /Decode [1 0]", "\xa0")}, "");
    try testing.expectEqual(@as(u8, 0), px.rgba[0]);
    try testing.expectEqual(@as(u8, 255), px.rgba[4]);
    const p16 = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 16", "\xff\xff\x80\x00")}, "");
    try testing.expectEqual(@as(u8, 255), p16.rgba[0]);
    try testing.expect(p16.rgba[4] >= 127 and p16.rgba[4] <= 129);
}

test "Indexed 4 bit, and an index past the palette" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 3 /Height 1 /ColorSpace [/Indexed /DeviceRGB 1 <FF0000 0000FF>] /BitsPerComponent 4", "\x01\x50")}, "");
    // Nibbles 0, 1, 5: red, blue, and index 5 (past hival 1) uses the last entry, blue.
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px.rgba[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, px.rgba[4..8]);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, px.rgba[8..12]);
}

test "CMYK 8 bit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceCMYK /BitsPerComponent 8", "\x00\x00\x00\x00\x00\x00\x00\xff")}, "");
    try testing.expectEqual(@as(u8, 255), px.rgba[0]); // no ink: paper
    try testing.expect(px.rgba[4] < 60); // pure black ink
}

test "stencil masks paint in the fill colour" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 1 0 1 0: 0 bits are painted.
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 4 /Height 1 /ImageMask true", "\xa0")}, "1 0 0 rg");
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0 }, px.rgba[0..4]); // 1: not painted
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, px.rgba[4..8]); // 0: painted red
    const inv = try decodeFirst(a, &.{try imageBody(a, "/Width 4 /Height 1 /ImageMask true /Decode [1 0]", "\xa0")}, "0 0 1 rg");
    try testing.expectEqual(@as(u8, 255), inv.rgba[3]); // 1 is painted with Decode [1 0]
    try testing.expectEqual(@as(u8, 255), inv.rgba[2]);
}

test "colour key masking" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask [0 10]", "\x05\x80")}, "");
    try testing.expectEqual(@as(u8, 0), px.rgba[3]); // 5 is within 0..10: transparent
    try testing.expectEqual(@as(u8, 255), px.rgba[7]);
}

test "soft mask of another size gives an enlarged image" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{
        try imageBody(a, "/Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R", "\x10\x20\x30"),
        try imageBody(a, "/Width 2 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8", "\x00\x40\x80\xff"),
    }, "");
    try testing.expectEqual(@as(u32, 2), px.width);
    try testing.expectEqual(@as(u32, 2), px.height);
    try testing.expectEqualSlices(u8, &.{ 0x10, 0x20, 0x30 }, px.rgba[0..3]);
    try testing.expectEqual(@as(u8, 0), px.rgba[3]);
    try testing.expectEqual(@as(u8, 0x40), px.rgba[7]);
    try testing.expectEqual(@as(u8, 0xff), px.rgba[15]);
}

test "Separation with a tint transform" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Tint 0 is white, tint 1 is red (C0 [1 1 1] to C1 [1 0 0]).
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /BitsPerComponent 8 /ColorSpace [/Separation /Spot /DeviceRGB << /FunctionType 2 /Domain [0 1] /C0 [1 1 1] /C1 [1 0 0] /N 1 >>]", "\x00\xff")}, "");
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, px.rgba[0..3]);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, px.rgba[4..7]);
}

test "filters are applied; JPEG data is handed to the caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /ASCIIHexDecode", "00ff>")}, "");
    try testing.expectEqual(@as(u8, 0), px.rgba[0]);
    try testing.expectEqual(@as(u8, 255), px.rgba[4]);

    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", &.{try imageBody(a, "/Width 2 /Height 2 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode", "\xff\xd8JPEGDATA")}, "");
    const r = try it.render(bytes);
    defer it.done(r);
    {
        const c: pdf.display.Command = .{ .image = try onlyImage(r.list) };
        const res = try pdf.image.decode(&r.doc, a, c.image);
        try testing.expectEqualStrings("DCTDecode", res.codec.name);
        try testing.expectEqualStrings("\xff\xd8JPEGDATA", res.codec.data);
        // The caller decoded 2x2 RGB samples: apply the colour space.
        const px2 = try pdf.image.fromSamples(&r.doc, a, c.image, &[_]u8{ 255, 0, 0, 255, 0, 0, 255, 0, 0, 255, 0, 0 }, 2, 2, 3);
        try testing.expectEqual(@as(u8, 255), px2.rgba[0]);
        try testing.expectEqual(@as(u8, 255), px2.rgba[3]);
    }
}

test "short data and absurd sizes are handled" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Data for one pixel of a 3x3 image: the rest is black, not a crash.
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 3 /Height 3 /ColorSpace /DeviceRGB /BitsPerComponent 8", "\xff\xff\xff")}, "");
    try testing.expectEqual(@as(usize, 36), px.rgba.len);
    try testing.expectEqual(@as(u8, 255), px.rgba[0]);
    try testing.expectEqual(@as(u8, 0), px.rgba[8]);
    // Too many pixels.
    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", &.{try imageBody(a, "/Width 100000 /Height 100000 /ColorSpace /DeviceGray /BitsPerComponent 8", "x")}, "");
    const r = try it.render(bytes);
    defer it.done(r);
    try testing.expectError(error.TooBig, pdf.image.decode(&r.doc, a, try onlyImage(r.list)));
}

test "inline images stay valid after other pages are rendered (the scratch arena is reused)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Page 1: an indexed inline image whose palette string lives in the operands.
    // Page 2: lots of text and operands that overwrite the scratch memory page 1 used.
    const c1 = "q 10 0 0 10 0 0 cm BI /W 2 /H 1 /BPC 8 /CS [/I /RGB 1 <FF00000000FF>] ID \x00\x01\nEI Q";
    var c2: std.ArrayList(u8) = .empty;
    for (0..400) |_| try c2.appendSlice(a, "(ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ) [(YYYYYYYYYYYYYYYYYYYYYYYYY)] 1 2 3 4 5 6 cm ");
    const bodies = [_][]const u8{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 5 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 20 20] /Contents 4 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ c1.len, c1 }),
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 20 20] /Contents 6 0 R >>",
        try std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ c2.items.len, c2.items }),
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    var offs: [bodies.len]usize = undefined;
    for (bodies, 0..) |b, i| {
        offs[i] = out.items.len;
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, b });
    }
    const xref_at = out.items.len;
    try out.print(a, "xref\n0 {d}\n0000000000 65535 f \n", .{bodies.len + 1});
    for (offs) |o| try out.print(a, "{d:0>10} 00000 n \n", .{o});
    try out.print(a, "trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ bodies.len + 1, xref_at });

    var doc = try pdf.Document.open(testing.allocator, out.items, .{});
    defer doc.deinit();
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    const pl = try pdf.pages.PageList.build(&doc);
    var l1 = try rend.render(testing.allocator, pdf.pages.page(&doc, pl, 0).?);
    defer l1.deinit();
    var l2 = try rend.render(testing.allocator, pdf.pages.page(&doc, pl, 1).?);
    defer l2.deinit();
    const px = (try pdf.image.decode(&doc, a, try onlyImage(l1))).pixels;
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 0, 255, 255 }, px.rgba);
}

test "CCITT G3 1D, G3 2D and G4 match the bitmap Ghostscript rendered" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ref = @embedFile("fax_ref.pbm");
    const w: usize = 1728;
    const h: usize = 300;
    const row = (w + 7) / 8;
    const bits = ref[ref.len - row * h ..]; // raw PBM: 1 = black
    for ([_][]const u8{ @embedFile("fax_g3_1d.pdf"), @embedFile("fax_g3_2d.pdf"), @embedFile("fax_g4.pdf") }) |bytes| {
        var doc = try pdf.Document.open(a, bytes, .{});
        const list = try pdf.pages.PageList.build(&doc);
        var rend = pdf.Renderer.init(&doc, .{});
        var dl = try rend.render(a, pdf.pages.page(&doc, list, 0).?);
        var seen = false;
        for (dl.commands) |c| if (c == .image) {
            const res = try pdf.image.decode(&doc, a, c.image);
            const p = res.pixels;
            try testing.expectEqual(w, p.width);
            try testing.expectEqual(h, p.height);
            var bad: usize = 0;
            for (0..h) |y| for (0..w) |x| {
                const black = (bits[y * row + x / 8] >> @intCast(7 - x % 8)) & 1 == 1;
                if ((p.rgba[(y * w + x) * 4] < 128) != black) bad += 1;
            };
            try testing.expectEqual(@as(usize, 0), bad);
            seen = true;
        };
        try testing.expect(seen);
        rend.deinit();
        dl.deinit();
        doc.deinit();
    }
}

test "colour key values outside the sample range are clamped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask [128 9223372036854775807]", "\x05\x80")}, "");
    try testing.expectEqual(@as(u8, 255), px.rgba[3]);
    try testing.expectEqual(@as(u8, 0), px.rgba[7]); // 128 and above is keyed out
    const low = try decodeFirst(a, &.{try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask [-5 4294967296]", "\x05\x80")}, "");
    try testing.expectEqual(@as(u8, 0), low.rgba[3]);
    try testing.expectEqual(@as(u8, 0), low.rgba[7]);
}

test "Lab images use the Lab default decode ranges" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lab = "/Width 3 /Height 1 /BitsPerComponent 8 /ColorSpace [/Lab << /WhitePoint [0.9505 1 1.089] /Range [-128 127 -128 127] >>]";
    // White, black, and a strongly positive a* (red) at middle lightness.
    const px = try decodeFirst(a, &.{try imageBody(a, lab, "\xff\x80\x80\x00\x80\x80\x80\xd0\x80")}, "");
    for (0..3) |i| try testing.expect(px.rgba[i] > 250);
    for (4..7) |i| try testing.expect(px.rgba[i] < 5);
    try testing.expect(px.rgba[8] > 180 and px.rgba[9] < 100);
    // An explicit /Decode with the same ranges changes nothing.
    const explicit = try decodeFirst(a, &.{try imageBody(a, lab ++ " /Decode [0 100 -128 127 -128 127]", "\xff\x80\x80\x00\x80\x80\x80\xd0\x80")}, "");
    try testing.expectEqualSlices(u8, px.rgba, explicit.rgba);
}

test "out of memory while decoding fax data or masks is never a wrong picture" {
    const bytes = @embedFile("fax_g4.pdf");
    var doc = try pdf.Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const pl = try pdf.pages.PageList.build(&doc);
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    var dl = try rend.render(testing.allocator, pdf.pages.page(&doc, pl, 0).?);
    defer dl.deinit();
    var img: pdf.display.Image = undefined;
    for (dl.commands) |c| if (c == .image) {
        img = c.image;
    };
    var good_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer good_arena.deinit();
    const good = (try pdf.image.decode(&doc, good_arena.allocator(), img)).pixels;
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        // Fails one allocation only, so that later ones would succeed again.
        var once: OneFailure = .{ .child = testing.allocator, .fail_at = fail_at };
        var arena = std.heap.ArenaAllocator.init(once.allocator());
        defer arena.deinit();
        if (pdf.image.decode(&doc, arena.allocator(), img)) |res| {
            try testing.expectEqualSlices(u8, good.rgba, res.pixels.rgba);
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
        if (once.count <= fail_at) break;
    }
}

/// Passes allocations on, except the one numbered `fail_at`.
const OneFailure = struct {
    child: Allocator,
    fail_at: usize,
    count: usize = 0,

    fn allocator(self: *OneFailure) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        defer self.count += 1;
        if (self.count == self.fail_at) return null;
        return self.child.rawAlloc(len, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *OneFailure = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
    }
};

test "fromSamples reads the 8-bit samples it is documented to take for stencil masks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", &.{try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", "x")}, "");
    const r = try it.render(bytes);
    defer it.done(r);
    var img: pdf.display.Image = undefined;
    for (r.list.commands) |c| if (c == .image) {
        img = c.image;
    };
    // As a codec gives them: one byte per pixel. 0 is painted.
    const samples = "\xff\xff\xff\xff\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\xff\xff\xff\xff";
    const px = try pdf.image.fromSamples(&r.doc, a, img, samples, 8, 2, 1);
    for (0..16) |i| try testing.expectEqual(@as(u8, if (samples[i] == 0) 255 else 0), px.rgba[i * 4 + 3]);
}

test "a fax-coded stencil mask is applied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const px = try decodeFirst(a, &.{
        try imageBody(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask 6 0 R", "0123456789abcdef"),
        try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 >>", "\x2e\xbc"),
    }, "");
    // The same data as an image of its own says which pixels the mask holds.
    const alone = try decodeFirst(a, &.{try imageBody(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 >>", "\x2e\xbc")}, "");
    var masked: usize = 0;
    for (0..16) |i| {
        // A 1 bit (white) of a stencil mask leaves the pixel out.
        const white = alone.rgba[i * 4] == 255;
        try testing.expectEqual(@as(u8, if (white) 0 else 255), px.rgba[i * 4 + 3]);
        masked += @intFromBool(white);
    }
    try testing.expect(masked > 0 and masked < 16);
}

test "a mask that needs the caller's codec is reported and can be applied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", &.{
        try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /SMask 6 0 R", "\x10\x20"),
        try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode", "jpeg"),
    }, "");
    const r = try it.render(bytes);
    defer it.done(r);
    var img: pdf.display.Image = undefined;
    for (r.list.commands) |c| if (c == .image) {
        img = c.image;
    };
    const px = (try pdf.image.decode(&r.doc, a, img)).pixels;
    const mask = px.pending_mask.?;
    try testing.expectEqualStrings("DCTDecode", mask.codec.name);
    try testing.expectEqualStrings("jpeg", mask.codec.data);
    // The caller decodes the JPEG: one gray byte per pixel.
    const done_px = try pdf.image.withMaskSamples(&r.doc, a, px, mask, "\x40\xff", 2, 1);
    try testing.expect(done_px.pending_mask == null);
    try testing.expectEqual(@as(u8, 0x40), done_px.rgba[3]);
    try testing.expectEqual(@as(u8, 0xff), done_px.rgba[7]);
}

/// The one image of a display list; none, or several, fail the test.
fn onlyImage(list: pdf.display.DisplayList) !pdf.display.Image {
    var found: ?pdf.display.Image = null;
    for (list.commands) |c| if (c == .image) {
        try testing.expect(found == null);
        found = c.image;
    };
    return found orelse error.TestUnexpectedResult;
}

test "fax rows wider than the image are repacked to its width" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two rows of ..###... in Group 4; the image is 16 wide, then 3 wide.
    const data = "\x2e\xbc";
    const eight = try decodeFirst(a, &.{try imageBody(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 >>", data)}, "");
    const narrow = try decodeFirst(a, &.{try imageBody(a, "/Width 3 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 >>", data)}, "");
    for (0..2) |y| for (0..3) |x| try testing.expectEqual(eight.rgba[(y * 8 + x) * 4], narrow.rgba[(y * 3 + x) * 4]);
    try testing.expect(eight.rgba[(1 * 8) * 4] != eight.rgba[(1 * 8 + 2) * 4]);
    // /BlackIs1 inverts the picture.
    const inverted = try decodeFirst(a, &.{try imageBody(a, "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /CCITTFaxDecode /DecodeParms << /K -1 /Columns 8 /BlackIs1 true >>", data)}, "");
    for (0..16) |i| try testing.expectEqual(255 - eight.rgba[i * 4], inverted.rgba[i * 4]);
}

test "ICCBased follows /N, and masks given as streams apply, inverted ones too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const profile = "<< /N 4 /Length 0 >>\nstream\n\nendstream";
    const cmyk = try decodeFirst(a, &.{ try imageBody(a, "/Width 2 /Height 1 /ColorSpace [/ICCBased 6 0 R] /BitsPerComponent 8", "\x00\x00\x00\x00\x00\x00\x00\xff"), profile }, "");
    try testing.expect(cmyk.rgba[0] == 255 and cmyk.rgba[4] < 60);
    // A stencil mask stream: 0 paints, 1 masks out.
    const stencil = try decodeFirst(a, &.{
        try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask 6 0 R", "\x40\x80"),
        try imageBody(a, "/Width 2 /Height 1 /ImageMask true", "\x40"),
    }, "");
    try testing.expectEqual(@as(u8, 255), stencil.rgba[3]);
    try testing.expectEqual(@as(u8, 0), stencil.rgba[7]);
    const soft = try decodeFirst(a, &.{
        try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /SMask 6 0 R", "\x40\x80"),
        try imageBody(a, "/Width 2 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Decode [1 0]", "\x00\x40"),
    }, "");
    try testing.expectEqual(@as(u8, 255), soft.rgba[3]);
    try testing.expectEqual(@as(u8, 255 - 0x40), soft.rgba[7]);
}

/// The result of decoding the first image of a page that shows object 5.
fn jbig2Result(a: Allocator, objects: []const []const u8) !pdf.image.Result {
    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", objects, "");
    const r = try it.render(bytes);
    defer it.done(r);
    for (r.list.commands) |c| if (c == .image) {
        return switch (try pdf.image.decode(&r.doc, a, c.image)) {
            .pixels => |p| .{ .pixels = .{ .width = p.width, .height = p.height, .rgba = try a.dupe(u8, p.rgba) } },
            .codec => |codec| .{ .codec = .{ .name = try a.dupe(u8, codec.name), .data = try a.dupe(u8, codec.data), .parms = .{} } },
        };
    };
    return error.TestUnexpectedResult;
}

fn streamBody(a: Allocator, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "<< /Length {d} >>\nstream\n{s}\nendstream", .{ data.len, data });
}

const jbig2_image = "/Width 611 /Height 237 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 6 0 R >>";

test "a JBIG2 image with globals is decoded, black where JBIG2 says 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = @embedFile("jbig2/text.jb2");
    const globals = try streamBody(a, @embedFile("jbig2/symbols.jb2"));
    // Poppler's bitmap of the same data, in which 1 is black.
    const reference = @embedFile("jbig2/text_poppler.pbm")["P4\n611 237\n".len..];
    for ([_]bool{ false, true }) |inverted| {
        // JBIG2 gives one bit for each pixel, whatever the dictionary says.
        const dict = if (inverted) jbig2_image ++ " /Decode [1 0]" else "/Width 611 /Height 237 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 6 0 R >>";
        const result = try jbig2Result(a, &.{ try imageBody(a, dict, text), globals });
        const px = result.pixels;
        try testing.expectEqual(@as(u32, 611), px.width);
        for (0..237) |y| for (0..611) |x| {
            const black = reference[y * 77 + x / 8] >> @intCast(7 - x % 8) & 1 != 0;
            try testing.expectEqual(@as(u8, if (black != inverted) 0 else 255), px.rgba[(y * 611 + x) * 4]);
        };
    }
}

test "JBIG2 that is not built or past a limit goes to the caller, and damaged JBIG2 is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const globals = try streamBody(a, @embedFile("jbig2/symbols.jb2"));
    // A segment of a reserved type, which the decoder lacks.
    const tables = "\x00\x00\x00\x09\x36\x00\x01\x00\x00\x00\x00";
    const unsupported = try jbig2Result(a, &.{ try imageBody(a, jbig2_image, tables), globals });
    try testing.expectEqualStrings("JBIG2Decode", unsupported.codec.name);
    try testing.expectEqualStrings(tables, unsupported.codec.data);
    // In the globals just the same.
    const lacking = try jbig2Result(a, &.{ try imageBody(a, jbig2_image, @embedFile("jbig2/text.jb2")), try streamBody(a, "\x00\x00\x00\x00\x36\x00\x00\x00\x00\x00\x00") });
    try testing.expectEqualStrings("JBIG2Decode", lacking.codec.name);

    try testing.expectError(error.BadImage, jbig2Result(a, &.{try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", "x")}));
    // Without its globals, and with globals that are no stream, or still coded.
    try testing.expectError(error.BadImage, jbig2Result(a, &.{try imageBody(a, "/Width 611 /Height 237 /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode", @embedFile("jbig2/text.jb2"))}));
    try testing.expectError(error.BadImage, jbig2Result(a, &.{ try imageBody(a, jbig2_image, @embedFile("jbig2/text.jb2")), "(symbols)" }));
    // The globals' own bytes, said to need a further codec.
    const coded = try std.fmt.allocPrint(a, "<< /Filter /DCTDecode /Length {d} >>\nstream\n{s}\nendstream", .{ @embedFile("jbig2/symbols.jb2").len, @embedFile("jbig2/symbols.jb2") });
    try testing.expectError(error.BadImage, jbig2Result(a, &.{ try imageBody(a, jbig2_image, @embedFile("jbig2/text.jb2")), coded }));
    // A JBIG2 page past the decoder's limit, in a small image.
    const huge = "\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const past = try jbig2Result(a, &.{try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", huge)});
    try testing.expectEqualStrings("JBIG2Decode", past.codec.name);
    try testing.expectEqualStrings(huge, past.codec.data);
    // An image that is itself too large is refused before any decoder.
    try testing.expectError(error.TooBig, jbig2Result(a, &.{try imageBody(a, "/Width 100000 /Height 100000 /ImageMask true /Filter /JBIG2Decode", huge)}));
}

test "a JBIG2 stencil mask is applied, and one that cannot be decoded is left to the caller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A JBIG2 page of 4 by 2 for a mask of 8 by 2. The page is black or white,
    // and so is what lies outside it. JBIG2's black paints.
    const base = "/Width 8 /Height 2 /ColorSpace /DeviceGray /BitsPerComponent 8 /Mask 6 0 R";
    for ([_]struct { u8, u8 }{ .{ 4, 255 }, .{ 0, 0 } }) |case| {
        const information = try std.fmt.allocPrint(a, "\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x00\x00\x04\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00{c}\x00\x00", .{case[0]});
        const px = try decodeFirst(a, &.{
            try imageBody(a, base, "0123456789abcdef"),
            try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", information),
        }, "");
        for (0..16) |i| try testing.expectEqual(case[1], px.rgba[i * 4 + 3]);
    }

    const tables = "\x00\x00\x00\x00\x36\x00\x01\x00\x00\x00\x00";
    const waiting = try decodeFirst(a, &.{
        try imageBody(a, base, "0123456789abcdef"),
        try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", tables),
    }, "");
    try testing.expectEqualStrings("JBIG2Decode", waiting.pending_mask.?.codec.name);
    // One past a limit waits for the caller too.
    const large = "\x00\x00\x00\x00\x30\x00\x01\x00\x00\x00\x13\x00\x01\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    const unscreened = try decodeFirst(a, &.{
        try imageBody(a, base, "0123456789abcdef"),
        try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", large),
    }, "");
    try testing.expectEqualStrings("JBIG2Decode", unscreened.pending_mask.?.codec.name);
    // A damaged mask is left out.
    const opaque_ = try decodeFirst(a, &.{
        try imageBody(a, base, "0123456789abcdef"),
        try imageBody(a, "/Width 8 /Height 2 /ImageMask true /Filter /JBIG2Decode", "x"),
    }, "");
    try testing.expect(opaque_.pending_mask == null);
    for (0..16) |i| try testing.expectEqual(@as(u8, 255), opaque_.rgba[i * 4 + 3]);
}

test "a Matte is taken out of the colours it was blended into" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The image holds m + alpha (c - m) (ISO 32000-1 11.6.5.3) with the matte m
    // = (1, 0, 0.2), for alpha 1, 0.2, 0.6 and 0, and one colour c = (0.4, 0.8, 1).
    const m = [3]f64{ 1, 0, 0.2 };
    const c = [3]f64{ 0.4, 0.8, 1 };
    const alphas = [4]u8{ 255, 51, 153, 0 };
    var data: [12]u8 = undefined;
    for (alphas, 0..) |al, i| for (0..3) |k| {
        data[i * 3 + k] = @intFromFloat(@round((m[k] + @as(f64, @floatFromInt(al)) / 255 * (c[k] - m[k])) * 255));
    };
    const px = try decodeFirst(a, &.{
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R", &data),
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Matte [1 0 0.2]", &alphas),
    }, "");
    for (0..3) |i| {
        try testing.expectEqual(alphas[i], px.rgba[i * 4 + 3]);
        // The stored sample is rounded, and dividing by alpha enlarges that.
        for (0..3) |k| try testing.expectApproxEqAbs(c[k] * 255, @as(f64, @floatFromInt(px.rgba[i * 4 + k])), 3);
    }
    // Where nothing is seen the colour is left, not divided by 0.
    try testing.expectEqual(@as(u8, 0), px.rgba[15]);
    try testing.expectEqualSlices(u8, data[9..12], px.rgba[12..15]);
    // Only a soft mask has a Matte: on a Mask it means nothing.
    const hard = try decodeFirst(a, &.{
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Mask 6 0 R", &data),
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Matte [1 0 0.2]", &alphas),
    }, "");
    try testing.expectEqual(data[3], hard.rgba[4]);
    // Without a Matte the colours stay as stored.
    const plain = try decodeFirst(a, &.{
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R", &data),
        try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8", &alphas),
    }, "");
    try testing.expectEqual(data[3], plain.rgba[4]);
    // One that cannot be read is ignored.
    for ([_][]const u8{ "/Matte [1 0]", "/Matte [1 /x 0]" }) |bad| {
        const px2 = try decodeFirst(a, &.{
            try imageBody(a, "/Width 4 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask 6 0 R", &data),
            try imageBody(a, try std.fmt.allocPrint(a, "/Width 4 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 {s}", .{bad}), &alphas),
        }, "");
        try testing.expectEqual(data[3], px2.rgba[4]);
    }
}

test "a Matte of an Indexed image is in the colours of its table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Entry 0 is black blended half and half with a white matte.
    const px = try decodeFirst(a, &.{
        try imageBody(a, "/Width 1 /Height 1 /ColorSpace [/Indexed /DeviceRGB 0 <808080>] /BitsPerComponent 8 /SMask 6 0 R", "\x00"),
        try imageBody(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Matte [1 1 1]", "\x80"),
    }, "");
    try testing.expectApproxEqAbs(@as(f64, 2), @as(f64, @floatFromInt(px.rgba[0])), 2);
}

test "a Matte is taken out too when the viewer decodes the mask" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try it.page(a, "q 10 0 0 10 0 0 cm /Im0 Do Q", "/XObject << /Im0 5 0 R >>", &.{
        try imageBody(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /SMask 6 0 R", "\xBF"),
        try imageBody(a, "/Width 1 /Height 1 /ColorSpace /DeviceGray /BitsPerComponent 8 /Filter /DCTDecode /Matte [1]", "jpeg"),
    }, "");
    const r = try it.render(bytes);
    defer it.done(r);
    for (r.list.commands) |c| if (c == .image) {
        const px = (try pdf.image.decode(&r.doc, a, c.image)).pixels;
        // Not applied yet: the colour is still the stored one.
        try testing.expectEqual(@as(u8, 0xBF), px.rgba[0]);
        // Alpha 0.5 and a white matte: 0.75 was blended from 0.5.
        const done_px = try pdf.image.withMaskSamples(&r.doc, a, px, px.pending_mask.?, &.{128}, 1, 1);
        try testing.expectApproxEqAbs(@as(f64, 127.5), @as(f64, @floatFromInt(done_px.rgba[0])), 1);
        return;
    };
    return error.NoImage;
}
