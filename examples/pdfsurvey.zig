// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Says which features a PDF uses, as a line of words, to measure what matters:
//!     zig build && zig-out/bin/pdfsurvey FILE.pdf
//! `test/tools/survey.py` runs it over many files and adds up. It prints no
//! text, names or other content of the file. Long files are sampled: the first
//! pages and others spread over the rest.
//!
//! Words that start with `font:` describe composite (Type 0) fonts that text uses.
//! Words that start with `scan:` are about pages that are scans only: there
//! every image is also decoded, and its mask, as a viewer would, and the words
//! say what came of it and whether it was slow.

const std = @import("std");
const pdf = @import("pdf");
const display = pdf.display;

/// Most pages of one file that are interpreted.
const first_pages = 10;
const spread_pages = 20;

const Found = std.StringArrayHashMapUnmanaged(void);

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: pdfsurvey FILE.pdf\n", .{});
        return 2;
    }
    var found: Found = .empty;
    const a = init.arena.allocator();
    var file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;

    if (pdf.Document.openReader(gpa, &reader.interface, .{ .cmaps = cmaps() })) |opened| {
        var doc = opened;
        defer doc.deinit();
        try found.put(a, "opens", {});
        survey(io, gpa, a, &doc, &found) catch |err| try found.put(a, try std.fmt.allocPrint(a, "survey-error:{t}", .{err}), {});
    } else |err| try found.put(a, try std.fmt.allocPrint(a, "open-error:{t}", .{err}), {});

    for (found.keys()) |key| try w.print("{s} ", .{key});
    try w.writeByte('\n');
    try w.flush();
    return 0;
}

fn survey(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, doc: *pdf.Document, found: *Found) !void {
    if (doc.crypt != null) try found.put(a, "encrypted", {});
    const list = try pdf.pages.PageList.build(doc);
    try forms(a, doc, list, found);
    try signatures(a, doc, list, found);
    if (doc.catalog()) |catalog| {
        for ([_]struct { []const u8, []const u8 }{
            .{ "Outlines", "bookmarks" },
            .{ "OCProperties", "layers" },
            .{ "PageLabels", "page-labels" },
            .{ "StructTreeRoot", "tagged" },
            .{ "Metadata", "xmp-metadata" },
        }) |entry| if (doc.get(catalog, entry[0]) != null) try found.put(a, entry[1], {});
        if (doc.getDict(catalog, "Names")) |names| if (doc.get(names, "EmbeddedFiles") != null) try found.put(a, "attachments", {});
    }

    var renderer = pdf.Renderer.init(doc, .{});
    defer renderer.deinit();
    const count = list.entries.len;
    var chosen: usize = 0;
    var index: usize = 0;
    while (index < count and chosen < first_pages + spread_pages) : (chosen += 1) {
        const page = pdf.pages.page(doc, list, index).?;
        if (page.user_unit != 1) try found.put(a, "user-unit", {});
        const start = std.Io.Clock.now(.awake, io);
        if (renderer.render(gpa, page)) |rendered| {
            var dl = rendered;
            defer dl.deinit();
            const took = start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();
            if (took > 1000) try found.put(a, if (took > 4000) "page-render:over-4s" else "page-render:over-1s", {});
            try drawing(a, doc, dl.commands, found);
            if (try onPage(a, doc, &dl, found)) try onScan(io, gpa, a, doc, &dl, found);
        } else |err| try found.put(a, try std.fmt.allocPrint(a, "page-error:{t}", .{err}), {});
        var links_arena = std.heap.ArenaAllocator.init(gpa);
        defer links_arena.deinit();
        if ((try pdf.link.list(links_arena.allocator(), doc, list, page)).len > 0) try found.put(a, "links", {});
        index += if (chosen + 1 < first_pages) 1 else @max(1, (count -| first_pages) / spread_pages);
    }
    if (doc.repaired) try found.put(a, "repaired", {});
}

fn forms(a: std.mem.Allocator, doc: *pdf.Document, list: pdf.pages.PageList, found: *Found) !void {
    const catalog = doc.catalog() orelse return;
    const form = doc.getDict(catalog, "AcroForm") orelse return;
    if (doc.get(form, "XFA") != null) try found.put(a, "xfa", {});
    if (doc.get(form, "NeedAppearances")) |v| if (v == .boolean and v.boolean) try found.put(a, "need-appearances", {});
    var arena = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
    defer arena.deinit();
    for (try pdf.form.fields(arena.allocator(), doc, list)) |field| {
        try found.put(a, "form", {});
        const kind = try std.fmt.allocPrint(a, "field:{t}", .{field.kind});
        try found.put(a, kind, {});
    }
}

/// Signatures: their formats, and what the coverage rules make of real ones.
fn signatures(a: std.mem.Allocator, doc: *pdf.Document, list: pdf.pages.PageList, found: *Found) !void {
    var arena = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
    defer arena.deinit();
    for (try pdf.signature.list(arena.allocator(), doc, list, .{})) |s| {
        try found.put(a, "signed", {});
        try found.put(a, try std.fmt.allocPrint(a, "signature-kind:{t}", .{s.kind}), {});
        if (s.sub_filter) |sub| {
            for ([_][]const u8{ "adbe.pkcs7.detached", "adbe.pkcs7.sha1", "adbe.x509.rsa_sha1", "ETSI.CAdES.detached", "ETSI.RFC3161" }) |known| {
                if (std.mem.eql(u8, sub, known)) try found.put(a, try std.fmt.allocPrint(a, "signature:{s}", .{known}), {});
            }
        }
        switch (s.coverage) {
            .sound => try found.put(a, try std.fmt.allocPrint(a, "signature-coverage:sound-after-{t}", .{s.after}), {}),
            .unsound => |defect| try found.put(a, try std.fmt.allocPrint(a, "signature-coverage:{t}", .{defect}), {}),
        }
        // How the value is encoded, which a verifier will have to read.
        if (s.value.len >= 2) try found.put(a, if (s.value[0] == 0x30 and s.value[1] == 0x80) "signature-value:indefinite-length" else if (s.value[0] == 0x30) "signature-value:definite-length" else "signature-value:other", {});
    }
}

/// The name of the last filter of an image's dictionary, if it is a codec's.
fn codecName(dict: pdf.Dict) []const u8 {
    const filter = dict.get("Filter") orelse return "";
    const last: ?pdf.Object = switch (filter) {
        .array => |arr| if (arr.len > 0) arr[arr.len - 1] else null,
        else => filter,
    };
    const name = if (last) |l| l.asName() orelse "" else "";
    for ([_]struct { []const u8, []const u8 }{
        .{ "DCTDecode", "jpeg" },
        .{ "JPXDecode", "jpx" },
        .{ "JBIG2Decode", "jbig2" },
        .{ "CCITTFaxDecode", "ccitt" },
    }) |codec| if (std.mem.eql(u8, name, codec[0])) return codec[1];
    return "";
}

/// The share of the page that an image's unit square covers.
fn share(dl: *const display.DisplayList, image: display.Image) f64 {
    const m = image.ctm.mul(dl.base);
    return @abs(m.a * m.d - m.b * m.c) / (dl.width * dl.height);
}

/// What a composite font is made of, and so what reading it would take.
fn compositeFont(a: std.mem.Allocator, doc: *pdf.Document, t: display.Text, found: *Found) !void {
    const font = t.font;
    try found.put(a, "font:type0", {});
    const map: []const u8 = if (font.predefined_cmap.len > 0)
        try std.fmt.allocPrint(a, "predefined:{s}", .{font.predefined_cmap})
    else if (font.cid_map != null) "embedded" else "identity";
    try found.put(a, try std.fmt.allocPrint(a, "font:cmap:{s}", .{map}), {});
    if (font.vertical) try found.put(a, "font:vertical", {});
    const has_unicode = font.to_unicode != null;
    if (!has_unicode) try found.put(a, "font:no-tounicode", {});
    try found.put(a, try std.fmt.allocPrint(a, "font:program:{t}", .{font.program.kind}), {});
    if (font.cid_to_gid != null) try found.put(a, "font:cidtogid-stream", {});
    var ordering: []const u8 = "unknown";
    if (font.num != 0) descendant: {
        const dict = doc.getObject(font.num).asDict() orelse break :descendant;
        const list = doc.getArray(dict, "DescendantFonts") orelse break :descendant;
        if (list.len == 0) break :descendant;
        const cid = doc.resolve(list[0]).asDict() orelse break :descendant;
        try found.put(a, try std.fmt.allocPrint(a, "font:descendant:{s}", .{font.cid_subtype}), {});
        const info = doc.getDict(cid, "CIDSystemInfo") orelse break :descendant;
        const value = doc.get(info, "Ordering") orelse break :descendant;
        if (value == .string) {
            ordering = "other";
            for ([_][]const u8{ "Japan1", "GB1", "CNS1", "Korea1", "Identity", "Japan2", "KR" }) |known| {
                if (std.mem.eql(u8, value.string, known)) ordering = known;
            }
        }
        if (cid.has("W2") or cid.has("DW2")) try found.put(a, "font:vertical-metrics", {});
    }
    try found.put(a, try std.fmt.allocPrint(a, "font:ordering:{s}", .{ordering}), {});
    const cjk = !std.mem.eql(u8, ordering, "Identity") and !std.mem.eql(u8, ordering, "unknown") and !std.mem.eql(u8, ordering, "other");
    if (cjk) {
        try found.put(a, "font:cjk", {});
        if (font.program.kind == .none) try found.put(a, "font:cjk-not-embedded", {});
        if (!has_unicode) try found.put(a, "font:cjk-no-tounicode", {});
        if (font.predefined_cmap.len > 0) try found.put(a, "font:cjk-predefined", {});
        if (font.predefined_cmap.len > 0 and !has_unicode) try found.put(a, "font:cjk-predefined-no-tounicode", {});
    }
}

/// What the display list asks of a viewer beyond plain painting, and whether
/// the pixels of an image with a matte can be made.
fn drawing(a: std.mem.Allocator, doc: *pdf.Document, commands: []const display.Command, found: *Found) !void {
    for (commands) |command| switch (command) {
        .begin_group => |g| {
            try found.put(a, if (g.isolated) "draws:group" else "draws:group-not-isolated", {});
            if (g.mask) |soft| {
                try found.put(a, try std.fmt.allocPrint(a, "draws:soft-mask-{t}", .{soft.kind}), {});
                if (soft.transfer != null) try found.put(a, "draws:soft-mask-transfer", {});
                try drawing(a, doc, soft.commands, found);
            }
        },
        .clip_text => try found.put(a, "draws:text-clip", {}),
        .shading => |x| if (x.shading.kind == .mesh) try found.put(a, "draws:mesh", {}),
        .fill => |x| if (x.paint == .shading and x.paint.shading.shading.kind == .mesh) try found.put(a, "draws:mesh", {}),
        .image => |image| {
            const soft = doc.get(image.stream.dict, "SMask") orelse continue;
            if (soft != .stream or !soft.stream.dict.has("Matte")) continue;
            try found.put(a, "draws:matte", {});
            var arena = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
            defer arena.deinit();
            _ = pdf.image.decode(doc, arena.allocator(), image) catch |err| {
                try found.put(a, try std.fmt.allocPrint(a, "matte-error:{t}", .{err}), {});
            };
        },
        else => {},
    };
}

/// Whether the page is a scan.
fn onPage(a: std.mem.Allocator, doc: *pdf.Document, dl: *const display.DisplayList, found: *Found) !bool {
    inline for (@typeInfo(display.Omissions).@"struct".field_names) |name| {
        if (name[0] != '_') {
            if (@field(dl.omissions, name)) try found.put(a, "omits:" ++ name, {});
        }
    }
    var visible = false;
    var invisible = false;
    var covered = false;
    var together: f64 = 0;
    for (dl.commands) |command| switch (command) {
        .text => |t| {
            if (t.glyphs.len > 2) {
                if (t.mode == 3 or t.mode == 7) invisible = true else visible = true;
            }
            if (t.font.isComposite()) try compositeFont(a, doc, t, found);
        },
        .image => |image| {
            const codec = codecName(image.stream.dict);
            if (codec.len > 0) try found.put(a, try std.fmt.allocPrint(a, "image:{s}", .{codec}), {});
            const part = share(dl, image);
            if (part > 0.8) covered = true;
            together += @min(part, 1);
        },
        else => {},
    };
    if (covered and !visible) try found.put(a, if (invisible) "scan-page-with-text" else "scan-page", {});
    // A scan cut into pieces, none of which covers the page.
    const pieces = !covered and !visible and together > 0.8;
    if (pieces) try found.put(a, if (invisible) "scan-in-pieces-with-text" else "scan-in-pieces", {});
    return !visible and (covered or pieces);
}

/// A word for a decoding that took long.
fn timed(io: std.Io, a: std.mem.Allocator, start: std.Io.Timestamp, kind: []const u8, found: *Found) !void {
    const took = start.durationTo(std.Io.Clock.now(.awake, io)).toMilliseconds();
    for ([_]struct { i64, []const u8 }{ .{ 250, "250ms" }, .{ 1000, "1s" }, .{ 4000, "4s" } }) |bound| {
        if (took > bound[0]) try found.put(a, try std.fmt.allocPrint(a, "scan:slow:{s}:over-{s}", .{ kind, bound[1] }), {});
    }
}

/// What becomes of an image's soft or explicit mask. It is applied to one white
/// pixel, which comes back at the mask's size if the mask was read.
fn mask(io: std.Io, work: std.mem.Allocator, a: std.mem.Allocator, doc: *pdf.Document, image: display.Image, found: *Found) !void {
    const dict = image.stream.dict;
    const soft = doc.get(dict, "SMask");
    const hard = doc.get(dict, "Mask");
    const which: []const u8, const value = if (soft != null and soft.? == .stream)
        .{ "soft", soft.? }
    else if (hard != null and hard.? == .stream)
        .{ "explicit", hard.? }
    else
        return;
    const codec = codecName(value.stream.dict);
    const kind = if (codec.len > 0) codec else "other";
    var white: [4]u8 = @splat(255);
    const start = std.Io.Clock.now(.awake, io);
    const outcome: []const u8 = if (pdf.image.withMasks(doc, work, dict, .{ .width = 1, .height = 1, .rgba = &white })) |pixels|
        if (pixels.pending_mask != null) "left-to-caller" else if (pixels.width > 1 or pixels.height > 1) "applied" else "not-applied"
    else |err|
        try std.fmt.allocPrint(work, "error-{t}", .{err});
    try timed(io, a, start, kind, found);
    try found.put(a, try std.fmt.allocPrint(a, "scan:{s}-mask:{s}:{s}", .{ which, kind, outcome }), {});
}

/// What a viewer would meet on a page that is a scan.
fn onScan(io: std.Io, gpa: std.mem.Allocator, a: std.mem.Allocator, doc: *pdf.Document, dl: *const display.DisplayList, found: *Found) !void {
    try found.put(a, "scan:any", {});
    if (dl.incomplete) try found.put(a, "scan:incomplete", {});
    inline for (@typeInfo(display.Omissions).@"struct".field_names) |name| {
        if (name[0] != '_') {
            if (@field(dl.omissions, name)) try found.put(a, "scan:omits:" ++ name, {});
        }
    }
    var images: usize = 0;
    for (dl.commands) |command| switch (command) {
        .image => |image| {
            images += 1;
            const codec = codecName(image.stream.dict);
            const kind = if (codec.len > 0) codec else "other";
            if (image.is_mask) try found.put(a, "scan:stencil", {});
            if (image.stream.dict.get("SMask") != null) try found.put(a, "scan:image-with-soft-mask", {});
            if (image.stream.dict.get("Mask") != null) try found.put(a, "scan:image-with-mask", {});
            try found.put(a, try std.fmt.allocPrint(a, "scan:space:{t}", .{image.space}), {});

            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            try mask(io, arena.allocator(), a, doc, image, found);
            const start = std.Io.Clock.now(.awake, io);
            const outcome: []const u8 = if (pdf.image.decode(doc, arena.allocator(), image)) |result| switch (result) {
                .pixels => |pixels| outcome: {
                    if (pixels.pending_mask != null) try found.put(a, "scan:mask-left-to-caller", {});
                    break :outcome "pixels";
                },
                .codec => "left-to-caller",
            } else |err| try std.fmt.allocPrint(arena.allocator(), "error-{t}", .{err});
            try timed(io, a, start, kind, found);
            try found.put(a, try std.fmt.allocPrint(a, "scan:image:{s}:{s}", .{ kind, outcome }), {});
        },
        .shading => try found.put(a, "scan:shading", {}),
        .fill => try found.put(a, "scan:drawn-fill", {}),
        else => {},
    };
    try found.put(a, if (images == 0) "scan:images:0" else if (images == 1) "scan:images:1" else if (images == 2) "scan:images:2" else if (images <= 8) "scan:images:3-8" else "scan:images:over-8", {});
}

/// The predefined CMaps of CJK fonts, when built with `-Dcjk=true`.
fn cmaps() ?pdf.cmap.Provider {
    if (!@import("build_options").cjk) return null;
    return @import("pdf_cjk").provider();
}
