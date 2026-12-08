// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Draws a page's display list as SVG (a way to look at the output):
//!
//!     zig build && zig-out/bin/pdfsvg FILE.pdf PAGE > page.svg
//!
//! Text is set in a generic font at the right positions; images are grey boxes.

const std = @import("std");
const pdf = @import("pdf");
const display = pdf.display;

fn m(w: *std.Io.Writer, mat: display.Matrix) !void {
    try w.print("matrix({d:.6} {d:.6} {d:.6} {d:.6} {d:.6} {d:.6})", .{ mat.a, mat.b, mat.c, mat.d, mat.e, mat.f });
}

fn pathData(w: *std.Io.Writer, p: display.Path) !void {
    for (p) |s| switch (s) {
        .move => |q| try w.print("M{d:.4} {d:.4} ", .{ q.x, q.y }),
        .line => |q| try w.print("L{d:.4} {d:.4} ", .{ q.x, q.y }),
        .curve => |c| try w.print("C{d:.4} {d:.4} {d:.4} {d:.4} {d:.4} {d:.4} ", .{ c.c1.x, c.c1.y, c.c2.x, c.c2.y, c.p.x, c.p.y }),
        .close => try w.writeAll("Z "),
    };
}

/// SVG has no triangles with a colour at each corner: split each until its
/// corners are alike, then fill it flat. The thin stroke covers the seams.
fn triangle(w: *std.Io.Writer, t: display.Triangle, mat: display.Matrix, alpha: f64, depth: u8) !void {
    const far = struct {
        fn apart(a: display.Rgb, b: display.Rgb) bool {
            return @abs(a.r - b.r) > 0.02 or @abs(a.g - b.g) > 0.02 or @abs(a.b - b.b) > 0.02;
        }
        fn mid(a: display.Vertex, b: display.Vertex) display.Vertex {
            return .{
                .p = .{ .x = (a.p.x + b.p.x) / 2, .y = (a.p.y + b.p.y) / 2 },
                .color = .{ .r = (a.color.r + b.color.r) / 2, .g = (a.color.g + b.color.g) / 2, .b = (a.color.b + b.color.b) / 2 },
            };
        }
    };
    if (depth < 5 and (far.apart(t[0].color, t[1].color) or far.apart(t[1].color, t[2].color) or far.apart(t[2].color, t[0].color))) {
        const ab = far.mid(t[0], t[1]);
        const bc = far.mid(t[1], t[2]);
        const ca = far.mid(t[2], t[0]);
        for ([_]display.Triangle{ .{ t[0], ab, ca }, .{ ab, t[1], bc }, .{ ca, bc, t[2] }, .{ ab, bc, ca } }) |part| {
            try triangle(w, part, mat, alpha, depth + 1);
        }
        return;
    }
    const c: display.Rgb = .{
        .r = (t[0].color.r + t[1].color.r + t[2].color.r) / 3,
        .g = (t[0].color.g + t[1].color.g + t[2].color.g) / 3,
        .b = (t[0].color.b + t[1].color.b + t[2].color.b) / 3,
    };
    var points: [3]display.Point = undefined;
    for (t, 0..) |v, i| points[i] = mat.apply(v.p.x, v.p.y);
    try w.print("<path opacity=\"{d:.3}\" stroke-width=\"0.6\" d=\"M{d:.3} {d:.3}L{d:.3} {d:.3}L{d:.3} {d:.3}Z\" fill=\"", .{ alpha, points[0].x, points[0].y, points[1].x, points[1].y, points[2].x, points[2].y });
    try rgb(w, .{ .color = c });
    try w.writeAll("\" stroke=\"");
    try rgb(w, .{ .color = c });
    try w.writeAll("\"/>\n");
}

fn rgb(w: *std.Io.Writer, p: display.Paint) !void {
    switch (p) {
        .color => |c| try w.print("rgb({d},{d},{d})", .{ @as(u32, @intFromFloat(c.r * 255)), @as(u32, @intFromFloat(c.g * 255)), @as(u32, @intFromFloat(c.b * 255)) }),
        .shading => try w.writeAll("#8899cc"),
        .tiling => try w.writeAll("#cc9988"),
        .none => try w.writeAll("none"),
    }
}

/// One glyph as an SVG `text`, filled with `fill` if given.
fn glyph(w: *std.Io.Writer, t: display.Text, g: display.Glyph, fill: ?display.Paint) !void {
    if (g.text.len == 0 or g.text[0] == ' ') return;
    // The glyph's offset is already in text space (9.4.4): it comes after the
    // size and scale.
    const sized: display.Matrix = .{ .a = t.size * t.h_scale, .d = t.size, .f = t.rise };
    const glyph_m = sized.mul(display.Matrix.translate(g.x, g.y)).mul(t.tm).mul(t.ctm);
    try w.writeAll("<text font-family=\"DejaVu Sans, sans-serif\" font-size=\"1\"");
    if (fill) |paint| {
        try w.writeAll(" fill=\"");
        try rgb(w, paint);
        try w.writeAll("\"");
    }
    try w.writeAll(" transform=\"");
    try m(w, glyph_m);
    try w.writeAll(" scale(1,-1)\">");
    for (g.text) |ch| switch (ch) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        else => try w.writeByte(ch),
    };
    try w.writeAll("</text>\n");
}

/// The SVG name of a PDF blend mode (11.3.5).
fn blendName(blend: []const u8) []const u8 {
    const names = [_][2][]const u8{
        .{ "Multiply", "multiply" },     .{ "Screen", "screen" },        .{ "Overlay", "overlay" },
        .{ "Darken", "darken" },         .{ "Lighten", "lighten" },      .{ "ColorDodge", "color-dodge" },
        .{ "ColorBurn", "color-burn" },  .{ "HardLight", "hard-light" }, .{ "SoftLight", "soft-light" },
        .{ "Difference", "difference" }, .{ "Exclusion", "exclusion" },  .{ "Hue", "hue" },
        .{ "Saturation", "saturation" }, .{ "Color", "color" },          .{ "Luminosity", "luminosity" },
    };
    for (names) |n| if (std.mem.eql(u8, blend, n[0])) return n[1];
    return "normal";
}

const Ids = struct { clip: u32 = 0, mask: u32 = 0 };

fn draw(gpa: std.mem.Allocator, w: *std.Io.Writer, commands: []const display.Command, ids: *Ids) !void {
    var levels: std.ArrayList(u32) = .empty; // groups opened per save level
    defer levels.deinit(gpa);
    var extra: u32 = 0; // groups opened by clips at the top level
    for (commands) |c| switch (c) {
        .save => {
            try levels.append(gpa, extra);
            extra = 0;
        },
        .restore => {
            var k: u32 = 0;
            while (k < extra) : (k += 1) try w.writeAll("</g>");
            extra = levels.pop() orelse 0;
        },
        .clip => |x| {
            ids.clip += 1;
            try w.print("<clipPath id=\"c{d}\"><path clip-rule=\"{s}\" transform=\"", .{ ids.clip, if (x.rule == .even_odd) "evenodd" else "nonzero" });
            try m(w, x.ctm);
            try w.writeAll("\" d=\"");
            try pathData(w, x.path);
            try w.print("\"/></clipPath><g clip-path=\"url(#c{d})\">", .{ids.clip});
            extra += 1;
        },
        .fill => |x| if (x.paint == .shading and x.paint.shading.shading.kind == .mesh) {
            // The triangles of the pattern, clipped to the path.
            ids.clip += 1;
            try w.print("<clipPath id=\"c{d}\"><path clip-rule=\"{s}\" transform=\"", .{ ids.clip, if (x.rule == .even_odd) "evenodd" else "nonzero" });
            try m(w, x.ctm);
            try w.writeAll("\" d=\"");
            try pathData(w, x.path);
            try w.print("\"/></clipPath><g clip-path=\"url(#c{d})\">", .{ids.clip});
            for (x.paint.shading.shading.triangles) |t| try triangle(w, t, x.paint.shading.matrix, x.alpha, 0);
            try w.writeAll("</g>\n");
        } else {
            try w.print("<path style=\"mix-blend-mode:{s}\" fill-rule=\"{s}\" fill-opacity=\"{d:.3}\" fill=\"", .{ blendName(x.blend), if (x.rule == .even_odd) "evenodd" else "nonzero", x.alpha });
            try rgb(w, x.paint);
            try w.writeAll("\" transform=\"");
            try m(w, x.ctm);
            try w.writeAll("\" d=\"");
            try pathData(w, x.path);
            try w.writeAll("\"/>\n");
        },
        .stroke => |x| {
            try w.print("<path fill=\"none\" stroke-width=\"{d:.4}\" stroke-opacity=\"{d:.3}\" stroke=\"", .{ x.style.width, x.alpha });
            try rgb(w, x.paint);
            try w.writeAll("\" transform=\"");
            try m(w, x.ctm);
            try w.writeAll("\" d=\"");
            try pathData(w, x.path);
            try w.writeAll("\"/>\n");
        },
        .image => |x| {
            try w.writeAll("<rect width=\"1\" height=\"1\" fill=\"#bbb\" fill-opacity=\"0.6\" transform=\"");
            try m(w, x.ctm);
            try w.writeAll("\"/>\n");
        },
        .shading => |x| for (x.shading.triangles) |t| try triangle(w, t, x.ctm, x.alpha, 0),
        .clip_text => |x| {
            ids.clip += 1;
            try w.print("<clipPath id=\"c{d}\">", .{ids.clip});
            for (x.runs) |t| for (t.glyphs) |g| try glyph(w, t, g, null);
            try w.print("</clipPath><g clip-path=\"url(#c{d})\">", .{ids.clip});
            extra += 1;
        },
        .begin_group => |g| {
            var mask_id: ?u32 = null;
            if (g.mask) |mask| {
                ids.mask += 1;
                const id = ids.mask;
                mask_id = id;
                // `/TR` is not drawn here.
                try w.print("<mask id=\"m{d}\" maskUnits=\"userSpaceOnUse\" x=\"-100000\" y=\"-100000\" width=\"200000\" height=\"200000\">", .{id});
                if (mask.kind == .luminosity) {
                    try w.writeAll("<rect x=\"-100000\" y=\"-100000\" width=\"200000\" height=\"200000\" fill=\"");
                    try rgb(w, .{ .color = mask.backdrop });
                    try w.writeAll("\"/>");
                } else try w.writeAll("<g filter=\"url(#alpha)\">");
                try draw(gpa, w, mask.commands, ids);
                if (mask.kind == .alpha) try w.writeAll("</g>");
                try w.writeAll("</mask>\n");
            }
            try w.print("<g opacity=\"{d:.3}\" style=\"mix-blend-mode:{s}{s}\"", .{ g.alpha, blendName(g.blend), if (g.isolated) ";isolation:isolate" else "" });
            if (mask_id) |id| try w.print(" mask=\"url(#m{d})\"", .{id});
            try w.writeAll(">");
        },
        .end_group => try w.writeAll("</g>\n"),
        .text => |t| {
            if (t.mode == 3 or t.mode == 7) continue;
            for (t.glyphs) |g| try glyph(w, t, g, t.fill);
        },
    };
    while (extra > 0) : (extra -= 1) try w.writeAll("</g>");
    while (levels.pop()) |k| {
        var j: u32 = 0;
        while (j < k) : (j += 1) try w.writeAll("</g>");
    }
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: pdfsvg FILE PAGE > page.svg\n", .{});
        return 2;
    }
    const page_no = std.fmt.parseInt(usize, args[2], 10) catch 0;
    if (page_no == 0) {
        std.debug.print("usage: pdfsvg FILE PAGE > page.svg  (pages are numbered from 1)\n", .{});
        return 2;
    }
    var file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &buf);
    var doc = try pdf.Document.openReader(gpa, &reader.interface, .{ .cmaps = cmaps() });
    defer doc.deinit();
    const list = try pdf.pages.PageList.build(&doc);
    const page = pdf.pages.page(&doc, list, page_no - 1) orelse return 1;
    var rend = pdf.Renderer.init(&doc, .{});
    defer rend.deinit();
    var dl = try rend.render(gpa, page);
    defer dl.deinit();

    var out_buf: [65536]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &out_buf);
    const w = &stdout.interface;
    try w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{d:.2}\" height=\"{d:.2}\" viewBox=\"0 0 {d:.2} {d:.2}\">\n", .{ dl.width, dl.height, dl.width, dl.height });
    try w.print("<rect width=\"{d:.2}\" height=\"{d:.2}\" fill=\"white\"/>\n<g transform=\"", .{ dl.width, dl.height });
    try m(w, dl.base);
    try w.writeAll("\">\n");

    try w.writeAll("<filter id=\"alpha\" x=\"-100000\" y=\"-100000\" width=\"200000\" height=\"200000\" filterUnits=\"userSpaceOnUse\"><feColorMatrix type=\"matrix\" values=\"0 0 0 0 1  0 0 0 0 1  0 0 0 0 1  0 0 0 1 0\"/></filter>\n");
    var ids: Ids = .{};
    try draw(gpa, w, dl.commands, &ids);
    try w.writeAll("</g>\n</svg>\n");
    try w.flush();
    return 0;
}

/// The predefined CMaps of CJK fonts, when built with `-Dcjk=true`.
fn cmaps() ?pdf.cmap.Provider {
    if (!@import("build_options").cjk) return null;
    return @import("pdf_cjk").provider();
}
