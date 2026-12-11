// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The display list: a page as a flat sequence of drawing commands with the
//! graphics state resolved (the output of `interp.zig`). A renderer walks it;
//! this library draws nothing itself.
//!
//! Coordinates are in the page's *user space* (origin bottom left, y up, units
//! of 1/72 inch). Each command that draws carries `ctm`, the matrix from the
//! space of its coordinates to default user space. `DisplayList.base` maps
//! default user space to the displayed page in points with the origin at the
//! top left and y down, with the crop box and `/Rotate` applied. So a point `p`
//! in a path lands at `p * ctm * base`, with the row-vector convention of the
//! PDF specification (`Matrix.apply`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const color = @import("color.zig");
const font_mod = @import("font.zig");

pub const Rgb = color.Rgb;

pub const Point = struct { x: f64, y: f64 };

/// A transformation matrix `[a b c d e f]` (8.3.3): `x' = a*x + c*y + e`,
/// `y' = b*x + d*y + f`.
pub const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    pub const identity: Matrix = .{};

    /// The matrix that applies `self` first and then `n` (`self × n`).
    pub fn mul(self: Matrix, n: Matrix) Matrix {
        return .{
            .a = self.a * n.a + self.b * n.c,
            .b = self.a * n.b + self.b * n.d,
            .c = self.c * n.a + self.d * n.c,
            .d = self.c * n.b + self.d * n.d,
            .e = self.e * n.a + self.f * n.c + n.e,
            .f = self.e * n.b + self.f * n.d + n.f,
        };
    }

    pub fn apply(self: Matrix, x: f64, y: f64) Point {
        return .{ .x = self.a * x + self.c * y + self.e, .y = self.b * x + self.d * y + self.f };
    }

    pub fn translate(tx: f64, ty: f64) Matrix {
        return .{ .e = tx, .f = ty };
    }

    pub fn scale(sx: f64, sy: f64) Matrix {
        return .{ .a = sx, .d = sy };
    }

    pub fn determinant(self: Matrix) f64 {
        return self.a * self.d - self.b * self.c;
    }

    /// The inverse, or null for a singular matrix.
    pub fn invert(self: Matrix) ?Matrix {
        const det = self.determinant();
        if (det == 0 or !std.math.isFinite(det)) return null;
        return .{
            .a = self.d / det,
            .b = -self.b / det,
            .c = -self.c / det,
            .d = self.a / det,
            .e = (self.c * self.f - self.d * self.e) / det,
            .f = (self.b * self.e - self.a * self.f) / det,
        };
    }

    pub fn fromArray(v: []const f64) Matrix {
        if (v.len < 6) return identity;
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
};

pub const Seg = union(enum) {
    move: Point,
    line: Point,
    curve: struct { c1: Point, c2: Point, p: Point },
    close,
};

pub const Path = []const Seg;

pub const FillRule = enum { nonzero, even_odd };
pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

pub const StrokeStyle = struct {
    width: f64 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 10,
    dash: []const f64 = &.{},
    dash_phase: f64 = 0,
};

/// A colour stop of a gradient.
pub const Stop = struct { offset: f64, color: Rgb };

pub const ShadingKind = enum { axial, radial, mesh };

/// A corner of a mesh triangle.
pub const Vertex = struct { p: Point, color: Rgb };
pub const Triangle = [3]Vertex;

/// An axial (type 2) or radial (type 3) shading, sampled into colour stops, or
/// a `mesh` of triangles for the other types (1 and 4 to 7).
pub const Shading = struct {
    kind: ShadingKind,
    /// Axial: x0 y0 x1 y1. Radial: x0 y0 r0 x1 y1 r1. Unused for a mesh.
    coords: [6]f64 = @splat(0),
    extend_start: bool = false,
    extend_end: bool = false,
    stops: []const Stop = &.{},
    /// A mesh: fill each triangle with its corners' colours interpolated
    /// linearly, **in this order**, later ones over earlier ones. Neighbours
    /// share edges, so draw them without anti-aliasing or slightly enlarged,
    /// or seams show.
    triangles: []const Triangle = &.{},
    background: ?Rgb = null,
    bbox: ?[4]f64 = null,
};

/// A tiling pattern with its cell already interpreted (8.7.3).
pub const Tiling = struct {
    cell: *DisplayList,
    bbox: [4]f64,
    xstep: f64,
    ystep: f64,
    /// Pattern space to default user space.
    matrix: Matrix,
    /// The colour of an uncoloured pattern (paint type 2); null for coloured ones.
    color: ?Rgb,
};

pub const Paint = union(enum) {
    color: Rgb,
    /// A shading pattern (8.7.4.3) with its pattern matrix.
    shading: struct { shading: Shading, matrix: Matrix },
    tiling: Tiling,
    /// A pattern this library could not turn into one of the above: draw nothing.
    none,
};

pub const Clip = struct { path: Path, rule: FillRule, ctm: Matrix };

/// Painting that asks to leave other inks as they are (8.6.7). The command's
/// colour does not show this: a viewer that shows overprinting, as a print
/// preview does, works from `inks`, and any other may ignore it.
pub const Overprint = struct {
    /// Overprint mode 1: an ink of 0 in `inks` leaves what is below. Only for a
    /// `DeviceCMYK` colour.
    nonzero: bool = false,
    /// Cyan, magenta, yellow and black of the colour, where the file gives it
    /// in them (`DeviceCMYK`, or a spot colour with that alternate); else null.
    inks: ?[4]f32 = null,
};

/// Transfer functions (10.4) at `i / 255`, for red, green and blue: what a
/// device would do to the colour, once composited. The command's colour does
/// not have them applied.
pub const Transfer = [3][256]f32;

pub const Fill = struct { path: Path, rule: FillRule, paint: Paint, alpha: f64, ctm: Matrix, blend: []const u8, overprint: ?Overprint = null, transfer: ?*const Transfer = null };

pub const Stroke = struct { path: Path, style: StrokeStyle, paint: Paint, alpha: f64, ctm: Matrix, blend: []const u8, overprint: ?Overprint = null, transfer: ?*const Transfer = null };

/// One shown character.
pub const Glyph = struct {
    /// Character code as written.
    code: u32,
    /// CID (composite fonts), else the code.
    cid: u32,
    /// Offset of the glyph origin from the start of the run in text space
    /// (already multiplied by font size and horizontal scale).
    x: f64,
    /// The same across the run: always 0 in horizontal writing. In vertical
    /// writing (`Text.vertical`) the glyphs of a run are one below another, and
    /// `x` and `y` both already have the position vector taken off (9.7.4.3):
    /// **draw every glyph at (x, y).**
    y: f64 = 0,
    /// Advance in em units: the width `w0`.
    advance: f64,
    /// The vertical displacement `w1` in em units, negative downward; 0 in
    /// horizontal writing.
    advance_y: f64 = 0,
    /// In vertical writing, the position vector in em units: from the glyph's
    /// horizontal origin `(x, y)` to its vertical one, which is where the pen
    /// was. A viewer that draws another font's glyph places it by the pen:
    /// `(x + origin_x * size, y + origin_y * size)`: horizontal scaling
    /// does not scale this vector (Poppler and MuPDF agree).
    origin_x: f64 = 0,
    origin_y: f64 = 0,
    /// Unicode text, UTF-8, possibly empty.
    text: []const u8,
    /// Under an `ActualText` (14.9.4), the `first` glyph has the whole
    /// replacement in `actual` and the `rest` have none. `text` stays what the
    /// glyph itself is, for drawing it.
    replacement: enum { none, first, rest } = .none,
    actual: []const u8 = "",

    /// What the glyph contributes to the page's text.
    pub fn meaning(self: Glyph) []const u8 {
        return if (self.replacement == .none) self.text else self.actual;
    }
};

/// A run of text shown by one `Tj`, `TJ`, `'` or `"`.
pub const Text = struct {
    font: *const font_mod.Font,
    size: f64,
    /// Text rendering mode 0..7 (9.3.6); 3 is invisible (still extractable).
    mode: u8,
    /// The font writes vertically: see `Glyph.y`.
    vertical: bool = false,
    /// Horizontal scaling (1 = 100%) and rise (9.3.2, 9.3.7).
    h_scale: f64,
    rise: f64,
    /// Text matrix at the start of the run and the CTM.
    tm: Matrix,
    ctm: Matrix,
    fill: Paint,
    stroke: Paint,
    alpha: f64,
    stroke_alpha: f64,
    glyphs: []const Glyph,
    /// The marked-content identifier (14.7.4.2) of the innermost marked-content
    /// sequence that has one, or -1; and the form XObject (object number, 0 for
    /// the page) whose content stream opened that sequence. Tagged text is read
    /// through them (`structure.zig`).
    mcid: i32 = -1,
    owner: u32 = 0,
    /// Inside a sequence tagged `Artifact` (14.8.2.2): not part of the content.
    artifact: bool = false,
    /// The blend mode name (`/BM`), `Normal` unless the page sets another.
    blend: []const u8 = "Normal",
    /// For the filled and for the stroked part.
    overprint: ?Overprint = null,
    stroke_overprint: ?Overprint = null,
    transfer: ?*const Transfer = null,
};

/// An image to draw into the unit square of `ctm` (8.9.4).
pub const Image = struct {
    /// The image dictionary (an XObject's or an inline image's) and its raw data.
    stream: object.Stream,
    width: u32,
    height: u32,
    /// Stencil mask: paint `fill` through the 1-bits (or 0-bits per /Decode).
    is_mask: bool,
    /// The image's colour space, resolved with the resources in effect where it
    /// was drawn (inline images may name one). DeviceGray for a stencil mask.
    space: color.Space,
    fill: Paint,
    ctm: Matrix,
    alpha: f64,
    blend: []const u8,
    /// An image XObject's object number (0 for inline images).
    num: u32,
    /// `inks` only for a stencil mask, which paints `fill`.
    overprint: ?Overprint = null,
    transfer: ?*const Transfer = null,
};

pub const ShadingFill = struct {
    shading: Shading,
    ctm: Matrix,
    alpha: f64,
    /// The blend mode name (`/BM`), `Normal` unless the page sets another.
    blend: []const u8 = "Normal",
    overprint: ?Overprint = null,
    transfer: ?*const Transfer = null,
};

/// What a soft mask takes its values from (11.5).
pub const MaskKind = enum { alpha, luminosity };

/// A soft mask from a transparency group (11.6.5.2). To use it: draw
/// `commands` into a layer of their own, which for `.luminosity` is first
/// filled all over with `backdrop` and for `.alpha` starts transparent. The
/// mask value of each point is the layer's alpha, or its luminosity
/// `0.3 R + 0.59 G + 0.11 B`, put through `transfer` if there is one.
pub const SoftMask = struct {
    kind: MaskKind,
    commands: []const Command,
    backdrop: Rgb = .black,
    /// The `/TR` function at `i / 255`; null means unchanged.
    transfer: ?*const [256]f32 = null,
};

/// A transparency group (11.4): draw what follows, up to the matching
/// `end_group`, into a layer, then paint that layer once with `alpha`,
/// `blend` and `mask`.
pub const Group = struct {
    alpha: f64 = 1,
    blend: []const u8 = "Normal",
    /// The layer starts transparent. When false, it starts with what is below
    /// (11.4.5), which is only said when something inside blends with it.
    isolated: bool = true,
    /// Each object paints over the layer's start, replacing the objects
    /// before it where they overlap (11.4.6).
    knockout: bool = false,
    mask: ?*const SoftMask = null,
};

/// A clipping path made of glyph shapes (text rendering modes 4 to 7,
/// 9.3.6): the clip is intersected with the union of the outlines of every
/// glyph of every run, placed as for a `Text` command, until `restore`. The
/// runs' paints, alpha and mode play no part. If no glyph has an outline (all
/// spaces, say), nothing is clipped.
pub const ClipText = struct { runs: []const Text };

pub const Command = union(enum) {
    save,
    restore,
    clip: Clip,
    /// Comes where the text object ends, after its runs have been painted.
    clip_text: ClipText,
    fill: Fill,
    stroke: Stroke,
    text: Text,
    image: Image,
    shading: ShadingFill,
    /// Nests, and is balanced like `save` and `restore`.
    begin_group: Group,
    end_group,
};

/// What the page uses that its display list leaves out, or only approximates, so
/// that a viewer can say why a page may not look as its maker meant.
pub const Omissions = packed struct(u16) {
    // Content that is missing from the list (`DisplayList.incomplete`).

    /// A stream that could not be decoded.
    undecodable: bool = false,
    /// A function that could not be read.
    bad_function: bool = false,
    /// Forms, patterns or Type 3 glyphs nested beyond the limit.
    too_deep: bool = false,
    /// A function-based or mesh shading that could not be read, or was too
    /// large to turn into triangles.
    shading: bool = false,

    // Content that is passed on, but not as the file means it.

    /// A soft mask in the graphics state that could not be read, wholly (the
    /// content is not masked) or its `/TR` (taken as unchanged).
    soft_mask: bool = false,
    /// **No longer set,** and kept so that code naming it still builds:
    /// groups are `begin_group` and `end_group`.
    group: bool = false,
    /// Overprinting was asked for: the commands say so (`Overprint`), their
    /// colours do not show it.
    overprint: bool = false,
    /// A colour profile that could not be used: its `Alternate` or the device
    /// space stands in.
    color_profile: bool = false,
    /// **No longer set,** and kept so that code naming it still builds: text
    /// rendering modes 4 to 7 give a `clip_text` command.
    text_clip: bool = false,
    /// A visible annotation or form field without an appearance: not drawn.
    no_appearance: bool = false,
    /// **No longer set,** and kept so that code naming it still builds.
    /// `image.decode` reads most JBIG2; its result says when it cannot.
    jbig2: bool = false,
    /// Characters for which no Unicode text is known: they cannot be searched.
    no_unicode: bool = false,
    /// A vertical font, placed as if it were horizontal.
    vertical_text: bool = false,
    /// An image soft mask with `/Matte` on an image that is not gray or RGB:
    /// it is taken out of the converted RGB pixels, which is approximate.
    matte: bool = false,
    /// A composite font's CMap, or one it adds to, could not be found, so its
    /// codes were read as CIDs (`Document.Options.cmaps`).
    cmap: bool = false,
    _: u1 = 0,

    pub fn contentMissing(self: Omissions) bool {
        return self.undecodable or self.bad_function or self.too_deep or self.shading;
    }
};

pub const DisplayList = struct {
    arena: std.heap.ArenaAllocator,
    commands: []const Command = &.{},
    /// Default user space to the displayed page (points, top left origin, y down).
    base: Matrix = .identity,
    /// Size of the displayed page in points.
    width: f64 = 0,
    height: f64 = 0,
    /// Something on the page was left out: a stream that could not be decoded,
    /// a function that could not be read, a shading that could not be turned
    /// into triangles, or nesting beyond the limits. The rest of the page was interpreted as usual.
    incomplete: bool = false,
    /// Which things were left out or approximated. `incomplete` is
    /// `omissions.contentMissing()`. With `Options.graphics` off, only what
    /// the text commands and the streams read for them show.
    omissions: Omissions = .{},

    pub fn deinit(self: *DisplayList) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

test "matrix algebra" {
    const t = Matrix.translate(10, 20);
    const s = Matrix.scale(2, 3);
    const p = t.mul(s).apply(1, 1); // translate first, then scale
    try std.testing.expectEqual(@as(f64, 22), p.x);
    try std.testing.expectEqual(@as(f64, 63), p.y);
    const q = s.mul(t).apply(1, 1);
    try std.testing.expectEqual(@as(f64, 12), q.x);
    const m = Matrix{ .a = 2, .b = 1, .c = -1, .d = 3, .e = 5, .f = 7 };
    const inv = m.invert().?;
    const back = m.mul(inv);
    try std.testing.expectApproxEqAbs(@as(f64, 1), back.a, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0), back.b, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0), back.e, 1e-12);
    try std.testing.expect((Matrix{ .a = 0, .d = 0 }).invert() == null);
}
