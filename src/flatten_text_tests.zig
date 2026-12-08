// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Text must not be lost when a form is flattened, or redrawn, although
//! WinAnsi Helvetica lacks it.

const std = @import("std");
const pdf = @import("root.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const form = pdf.form;
const buildFile = @import("interp_tests.zig").buildFile;
const test_font = @import("test_font.zig");

const w = "/Type /Annot /Subtype /Widget";
/// "Αθνα" in UTF-16.
const greek = "<FEFF039103B803BD03B1>";

/// A page with the widgets in object 4 and, if given, 5; objects 6 to 8 are a
/// font that could show anything (its program is not read here), a drawing that
/// uses it, and a drawing in WinAnsi Helvetica.
fn file(a: Allocator, acro: []const u8, four: []const u8, five: []const u8) ![]const u8 {
    return buildFile(a, &.{
        try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R 5 0 R] /DA (/Helv 0 Tf 0 g) {s} >> >>", .{acro}),
        "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 100] >>",
        "<< /Type /Page /Parent 2 0 R /Annots [4 0 R 5 0 R] >>",
        four,
        five,
        "<< /Type /Font /Subtype /Type0 /BaseFont /Other /Encoding /Identity-H /DescendantFonts [] >>",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 180 30] /Resources << /Font << /F 6 0 R >> >> /Length 27 >>\nstream\nBT /F 9 Tf <00010002> Tj ET\nendstream",
        "<< /Type /XObject /Subtype /Form /BBox [0 0 180 30] /Resources << /Font << /H << /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >> >> >> /Length 24 >>\nstream\nBT /H 9 Tf (????) Tj ET\nendstream",
    });
}

const nothing = "<< >>";

fn textField(a: Allocator, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< " ++ w ++ " /FT /Tx /T (name) /Rect [10 10 190 40] {s} >>", .{extra});
}

const Flattened = struct {
    result: pdf.flatten.Result,
    annots: usize,
    /// Whether the page has content of its own: the sample page has none.
    painted: bool,
    /// What the saved page shows, stored appearances included.
    text: []const u8,
};

/// Flattens the page of `bytes` after `prepare`, and reads the saved file.
fn flatten(a: Allocator, bytes: []const u8) !Flattened {
    var doc = try pdf.Document.open(a, bytes, .{});
    var upd = try pdf.write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    const result = try pdf.flatten.widgets(&upd, pdf.pages.page(&doc, try pdf.pages.PageList.build(&doc), 0).?);
    return finish(a, &upd, result);
}

fn finish(a: Allocator, upd: *pdf.write.Update, result: pdf.flatten.Result) !Flattened {
    var out: std.Io.Writer.Allocating = .init(a);
    try upd.write(testing.allocator, &out.writer);
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, out.written(), .{});
    const list = try pdf.pages.PageList.build(doc);
    const page = pdf.pages.page(doc, list, 0).?;
    // Only what is page content: appearances are not made.
    var renderer = pdf.Renderer.init(doc, .{ .generate_appearances = false });
    var dl = try renderer.render(a, page);
    const annots = doc.getArray(page.dict, "Annots") orelse &.{};
    var count: usize = 0;
    for (annots) |item| {
        if (doc.resolve(item).asDict()) |d| {
            if (d.get("Rect") != null) count += 1;
        }
    }
    return .{ .result = result, .annots = count, .painted = page.dict.get("Contents") != null, .text = try pdf.text.extract(a, &dl, .content) };
}

/// The widget stays, counted as one whose text could not be drawn.
fn expectKept(f: Flattened) !void {
    try testing.expectEqual(pdf.flatten.Result{ .kept = 1, .unencodable = 1 }, f.result);
    try testing.expectEqual(@as(usize, 1), f.annots);
    try testing.expect(!f.painted);
}

test "a value WinAnsi lacks is not flattened into question marks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Without an appearance, as reported.
    try expectKept(try flatten(a, try file(a, "/NeedAppearances true", try textField(a, "/V " ++ greek), nothing)));
    try expectKept(try flatten(a, try file(a, "", try textField(a, "/V " ++ greek), nothing)));
    // With another program's drawing, which the flag calls out of date.
    try expectKept(try flatten(a, try file(a, "/NeedAppearances true", try textField(a, "/V " ++ greek ++ " /AP << /N 7 0 R >>"), nothing)));
    // A stored drawing in WinAnsi cannot be showing the value.
    try expectKept(try flatten(a, try file(a, "", try textField(a, "/V " ++ greek ++ " /AP << /N 8 0 R >>"), nothing)));
    // A read-only field.
    try expectKept(try flatten(a, try file(a, "/NeedAppearances true", try textField(a, "/Ff 1 /V " ++ greek), nothing)));
}

test "another program's drawing in a font of its own is flattened as it is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try flatten(a, try file(a, "", try textField(a, "/V " ++ greek ++ " /AP << /N 7 0 R >>"), nothing));
    try testing.expectEqual(pdf.flatten.Result{ .flattened = 1 }, f.result);
}

test "text WinAnsi has is flattened as before, question marks included" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // "café?" and a line break.
    const f = try flatten(a, try file(a, "/NeedAppearances true", try textField(a, "/V <FEFF00630061006600E9003F000D000A0078> /Ff 4096"), nothing));
    try testing.expectEqual(pdf.flatten.Result{ .flattened = 1 }, f.result);
    try testing.expect(f.painted);
    try testing.expect(std.mem.indexOf(u8, f.text, "caf\u{e9}?") != null);
}

test "lists, push button captions and long values are not cut or changed either" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectKept(try flatten(a, try file(a, "", "<< " ++ w ++ " /FT /Ch /T (list) /Rect [10 10 190 90] /Opt [(one) " ++ greek ++ "] >>", nothing)));
    try expectKept(try flatten(a, try file(a, "", "<< " ++ w ++ " /FT /Ch /Ff 131072 /T (combo) /Rect [10 10 190 40] /V (g) /Opt [[(g) " ++ greek ++ "]] >>", nothing)));
    try expectKept(try flatten(a, try file(a, "", "<< " ++ w ++ " /FT /Btn /Ff 65536 /T (push) /Rect [10 10 190 40] /MK << /CA " ++ greek ++ " >> >>", nothing)));
    const long = try a.alloc(u8, 20_000);
    @memset(long, 'x');
    try expectKept(try flatten(a, try file(a, "", try textField(a, try std.fmt.allocPrint(a, "/V ({s})", .{long})), nothing)));
    // An entry far below what the box shows loses nothing.
    const f = try flatten(a, try file(a, "", "<< " ++ w ++ " /FT /Ch /T (list) /Rect [10 10 190 30] /Opt [(one) (two) (three) (four) " ++ greek ++ "] >>", nothing));
    try testing.expectEqual(pdf.flatten.Result{ .flattened = 1 }, f.result);
}

test "filling with setText and flattening keeps a value Helvetica cannot show" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The field and its widget apart, so that the value is the parent's.
    for ([_]bool{ false, true }) |apart| {
        const bytes = if (apart)
            try file(a, "", "<< /FT /Tx /T (name) /V (old) /Kids [5 0 R] >>", "<< " ++ w ++ " /Parent 4 0 R /Rect [10 10 190 40] >>")
        else
            try file(a, "", try textField(a, ""), nothing);
        var doc = try pdf.Document.open(a, bytes, .{});
        const list = try pdf.pages.PageList.build(&doc);
        var upd = try pdf.write.Update.init(testing.allocator, &doc);
        defer upd.deinit();
        try form.setText(&upd, (try form.fields(a, &doc, list))[0], "\u{391}\u{3b8}\u{3bd}\u{3b1}");
        // In the same update.
        try expectKept(try finish(a, &upd, try pdf.flatten.widgets(&upd, pdf.pages.page(&doc, list, 0).?)));
        // And after saving and opening again.
        var out: std.Io.Writer.Allocating = .init(a);
        var again_doc = try pdf.Document.open(a, bytes, .{});
        var again = try pdf.write.Update.init(testing.allocator, &again_doc);
        defer again.deinit();
        try form.setText(&again, (try form.fields(a, &again_doc, try pdf.pages.PageList.build(&again_doc)))[0], "\u{391}\u{3b8}\u{3bd}\u{3b1}");
        try again.write(testing.allocator, &out.writer);
        try expectKept(try flatten(a, out.written()));
    }
}

/// The test font has A to D, \u{e9}, space and one character WinAnsi lacks.
fn testFont(a: Allocator) !pdf.truetype.Font {
    return pdf.truetype.Font.init(testing.allocator, try test_font.make(a, .{ .format12 = true, .space = true }), .{ .permission_obtained = true });
}

/// "AB \u{1f600}" in UTF-16.
const smile = "<FEFF004100420020D83DDE00>";

fn flattenWith(a: Allocator, bytes: []const u8, face: *const pdf.truetype.Font) !Flattened {
    var doc = try pdf.Document.open(a, bytes, .{});
    var upd = try pdf.write.Update.init(testing.allocator, &doc);
    defer upd.deinit();
    var fonts: pdf.draw.Embedder = .init(&upd);
    const result = try pdf.flatten.widgetsWith(&upd, pdf.pages.page(&doc, try pdf.pages.PageList.build(&doc), 0).?, .{ .embedder = &fonts, .font = face });
    try fonts.finish();
    return finish(a, &upd, result);
}

test "widgetsWith draws what WinAnsi lacks with the typeface, in read-only fields too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var face = try testFont(a);
    defer face.deinit();
    for ([_][]const u8{
        try textField(a, "/V " ++ smile),
        try textField(a, "/Ff 1 /V " ++ smile),
        try textField(a, "/Ff 1 /V " ++ smile ++ " /AP << /N 8 0 R >>"),
        "<< " ++ w ++ " /FT /Ch /T (list) /Rect [10 10 190 90] /Opt [(AB) " ++ smile ++ "] >>",
    }) |field| {
        const f = try flattenWith(a, try file(a, "/NeedAppearances true", field, nothing), &face);
        try testing.expectEqual(pdf.flatten.Result{ .flattened = 1 }, f.result);
        try testing.expect(f.painted);
        try testing.expect(std.mem.indexOf(u8, f.text, "\u{1f600}") != null);
        try testing.expect(std.mem.indexOfScalar(u8, f.text, '?') == null);
    }
    // A font that lacks a character, a caption, and a value cut for its length.
    try expectKept(try flattenWith(a, try file(a, "", try textField(a, "/V " ++ greek), nothing), &face));
    try expectKept(try flattenWith(a, try file(a, "", "<< " ++ w ++ " /FT /Btn /Ff 65536 /T (push) /Rect [10 10 190 40] /MK << /CA " ++ smile ++ " >> >>", nothing), &face));
    const long = try a.alloc(u8, 20_000);
    @memset(long, 'A');
    try expectKept(try flattenWith(a, try file(a, "", try textField(a, try std.fmt.allocPrint(a, "/V ({s})", .{long})), nothing), &face));
}

test "filling one field with a font does not turn another into question marks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var face = try testFont(a);
    defer face.deinit();
    // The other field's value: the font has the first, not the second.
    for ([_]struct { []const u8, bool }{ .{ smile, true }, .{ greek, false } }) |case| {
        const bytes = try file(a, "/NeedAppearances true", try textField(a, ""), try std.fmt.allocPrint(a, "<< " ++ w ++ " /FT /Tx /T (other) /Rect [10 50 190 80] /V {s} /AP << /N 7 0 R >> >>", .{case[0]}));
        var doc = try pdf.Document.open(a, bytes, .{});
        var upd = try pdf.write.Update.init(testing.allocator, &doc);
        defer upd.deinit();
        var fonts: pdf.draw.Embedder = .init(&upd);
        const fields = try form.fields(a, &doc, try pdf.pages.PageList.build(&doc));
        try form.setTextWith(&upd, fields[0], "AB", .{ .embedder = &fonts, .font = &face });
        try fonts.finish();
        var out: std.Io.Writer.Allocating = .init(a);
        try upd.write(testing.allocator, &out.writer);
        var saved = try pdf.Document.open(a, out.written(), .{});
        const other = saved.getObject(5).asDict().?;
        const appearance = other.get("AP").?.asDict().?.get("N").?.ref.num;
        const need = saved.getDict(saved.catalog().?, "AcroForm").?.get("NeedAppearances").?.boolean;
        if (case[1]) {
            // Drawn with the font, and the flag is off as before.
            try testing.expect(appearance != 7);
            try testing.expect(!need);
        } else {
            // Its drawing is left, and readers are still asked to make their own.
            try testing.expectEqual(@as(u32, 7), appearance);
            try testing.expect(need);
        }
    }
}
