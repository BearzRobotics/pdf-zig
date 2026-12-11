// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! JPEG 2000 (ITU-T T.800 (06/2019), part 1) for `JPXDecode` data
//! (decision 0029): the JP2 file's boxes (annex I) and the codestream's
//! headers (annex A).
//!
//! Data is hostile. Everything is allocated from the caller's arena, and each
//! count a header gives is held against a limit before memory is taken.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Not a JPEG 2000 stream, or one that contradicts itself.
    BadData,
    /// A feature this decoder does not have.
    Unsupported,
    TooLarge,
    OutOfMemory,
};

pub const Options = struct {
    /// Most pixels of the image.
    max_pixels: u64 = 128 * 1000 * 1000,
    /// Most samples (pixels times components): decoding holds them as 16 bits
    /// each, and a tile's working copy as 32.
    max_samples: u64 = 200 * 1000 * 1000,
};

pub const max_components = 32;
pub const max_precision = 16;
/// Most tiles times components.
pub const max_tile_components = 1 << 18;
/// Most records of progression order changes in one header.
const max_changes = 128;

// -- The JP2 file ----------------------------------------------------------

pub const Colour = union(enum) {
    /// An enumerated colour space: 12 CMYK, 16 sRGB, 17 grey, 18 sYCC, others.
    enumerated: u32,
    /// An ICC profile.
    icc: []const u8,
};

pub const Palette = struct {
    entries: u16,
    columns: u8,
    /// Precision and signedness of each column, as `Ssiz` gives them.
    depths: []const u8,
    /// `entries` rows of `columns` values.
    values: []const i32,
};

/// How a channel is made from a component (`cmap`).
pub const Mapping = struct { component: u16, palette: bool, column: u8 };

/// What a channel is (`cdef`): `kind` 0 colour, 1 opacity, 2 premultiplied
/// opacity; `colour` 0 all of them, else the colour's number from 1.
pub const Channel = struct { channel: u16, kind: u16, colour: u16 };

pub const File = struct {
    codestream: []const u8,
    /// The first colour specification of a method known here.
    colour: ?Colour = null,
    palette: ?Palette = null,
    mapping: []const Mapping = &.{},
    channels: []const Channel = &.{},
};

const Box = struct { kind: [4]u8, body: []const u8 };

/// The box at the start of `data.*`, which is moved past it (I.4). A box cut
/// short gives what there is.
fn nextBox(data: *[]const u8) ?Box {
    const d = data.*;
    if (d.len < 8) return null;
    var length: u64 = std.mem.readInt(u32, d[0..4], .big);
    var header: usize = 8;
    if (length == 1) {
        if (d.len < 16) return null;
        length = std.mem.readInt(u64, d[8..16], .big);
        header = 16;
    } else if (length == 0) length = d.len;
    if (length < header) return null;
    const end: usize = @intCast(@min(length, d.len));
    data.* = d[end..];
    return .{ .kind = d[4..8].*, .body = d[header..end] };
}

const signature = "\x00\x00\x00\x0cjP  \r\n\x87\n";

/// The parts of a JP2 file, or of a bare codestream.
pub fn parseFile(arena: Allocator, data: []const u8) Error!File {
    if (std.mem.startsWith(u8, data, "\xff\x4f\xff\x51")) return .{ .codestream = data };
    if (!std.mem.startsWith(u8, data, signature)) return error.BadData;
    var out: File = .{ .codestream = &.{} };
    var rest = data;
    while (nextBox(&rest)) |box| {
        if (std.mem.eql(u8, &box.kind, "jp2c")) {
            out.codestream = box.body;
            break;
        }
        if (!std.mem.eql(u8, &box.kind, "jp2h")) continue;
        var inner = box.body;
        while (nextBox(&inner)) |b| {
            const body = b.body;
            if (std.mem.eql(u8, &b.kind, "colr")) {
                if (out.colour != null or body.len < 3) continue;
                if (body[0] == 1 and body.len >= 7) {
                    out.colour = .{ .enumerated = std.mem.readInt(u32, body[3..7], .big) };
                } else if (body[0] == 2 or body[0] == 3) {
                    // Method 3 is part 2's unrestricted profile.
                    out.colour = .{ .icc = body[3..] };
                }
            } else if (std.mem.eql(u8, &b.kind, "pclr")) {
                out.palette = try palette(arena, body);
            } else if (std.mem.eql(u8, &b.kind, "cmap")) {
                const n = body.len / 4;
                if (n > 255) return error.BadData;
                const list = try arena.alloc(Mapping, n);
                for (list, 0..) |*m, i| {
                    const e = body[i * 4 ..][0..4];
                    if (e[2] > 1) return error.BadData;
                    m.* = .{ .component = std.mem.readInt(u16, e[0..2], .big), .palette = e[2] == 1, .column = e[3] };
                }
                out.mapping = list;
            } else if (std.mem.eql(u8, &b.kind, "cdef")) {
                if (body.len < 2) return error.BadData;
                const n = std.mem.readInt(u16, body[0..2], .big);
                if (n > 255 or body.len - 2 < @as(usize, n) * 6) return error.BadData;
                const list = try arena.alloc(Channel, n);
                for (list, 0..) |*c, i| {
                    const e = body[2 + i * 6 ..][0..6];
                    c.* = .{
                        .channel = std.mem.readInt(u16, e[0..2], .big),
                        .kind = std.mem.readInt(u16, e[2..4], .big),
                        .colour = std.mem.readInt(u16, e[4..6], .big),
                    };
                }
                out.channels = list;
            }
        }
    }
    if (out.codestream.len == 0) return error.BadData;
    return out;
}

fn palette(arena: Allocator, body: []const u8) Error!Palette {
    if (body.len < 3) return error.BadData;
    const entries = std.mem.readInt(u16, body[0..2], .big);
    const columns = body[2];
    if (entries == 0 or entries > 1024 or columns == 0 or body.len - 3 < columns) return error.BadData;
    if (columns > max_components) return error.Unsupported;
    const depths = body[3..][0..columns];
    for (depths) |d| if ((d & 0x7F) >= max_precision) return error.Unsupported;
    const values = try arena.alloc(i32, @as(usize, entries) * columns);
    var r: Reader = .{ .data = body[3 + @as(usize, columns) ..] };
    for (values, 0..) |*v, i| {
        const d = depths[i % columns];
        const bits: u5 = @intCast((d & 0x7F) + 1);
        var raw: u32 = 0;
        for (0..(@as(usize, bits) + 7) / 8) |_| raw = raw << 8 | try r.int(u8);
        raw &= (@as(u32, 1) << bits) - 1;
        const negative = d & 0x80 != 0 and raw >> (bits - 1) != 0;
        v.* = @as(i32, @intCast(raw)) - if (negative) @as(i32, 1) << bits else 0;
    }
    return .{ .entries = entries, .columns = columns, .depths = depths, .values = values };
}

// -- The codestream's headers ----------------------------------------------

const Reader = struct {
    data: []const u8,
    at: usize = 0,

    fn left(self: *const Reader) usize {
        return self.data.len - self.at;
    }

    fn int(self: *Reader, comptime T: type) Error!T {
        const n = @divExact(@typeInfo(T).int.bits, 8);
        if (self.left() < n) return error.BadData;
        defer self.at += n;
        return std.mem.readInt(T, self.data[self.at..][0..n], .big);
    }

    fn bytes(self: *Reader, n: usize) Error![]const u8 {
        if (self.left() < n) return error.BadData;
        defer self.at += n;
        return self.data[self.at..][0..n];
    }

    /// The body of the marker segment whose length is here.
    fn segment(self: *Reader) Error![]const u8 {
        const n = try self.int(u16);
        if (n < 2) return error.BadData;
        return self.bytes(n - 2);
    }
};

const marker = struct {
    const soc = 0xFF4F;
    const cap = 0xFF50;
    const siz = 0xFF51;
    const cod = 0xFF52;
    const coc = 0xFF53;
    const qcd = 0xFF5C;
    const qcc = 0xFF5D;
    const rgn = 0xFF5E;
    const poc = 0xFF5F;
    const ppm = 0xFF60;
    const ppt = 0xFF61;
    const sot = 0xFF90;
    const sod = 0xFF93;
    const eoc = 0xFFD9;
};

pub const Component = struct {
    /// Bits of a sample, 1 to 16.
    precision: u8,
    signed: bool,
    /// Distance between samples on the reference grid.
    dx: u8,
    dy: u8,
};

/// The `COD` or `COC` parameters of one component.
pub const Style = struct {
    /// Decomposition levels: the resolutions less one.
    levels: u8,
    /// Code-block width and height as powers of two.
    xcb: u4,
    ycb: u4,
    /// Table A.19: bypass 1, reset 2, termination 4, causal 8, predictable
    /// termination 16, segmentation symbols 32.
    block: u8,
    /// The 5/3 wavelet without quantisation loss, else the 9/7.
    reversible: bool,
    /// Precinct sizes by resolution: height << 4 | width, as powers of two.
    precincts: [33]u8,
};

/// The `QCD` or `QCC` parameters.
pub const Quant = struct {
    /// 0 none, 1 scalar derived, 2 scalar expounded.
    style: u8,
    guard: u8,
    /// For `style` 0 the byte of each subband, else the 16 bits (table A.30).
    steps: []const u16,
};

/// A record of `POC` (A.6.6).
pub const Change = struct {
    resolution_start: u8,
    component_start: u16,
    layer_end: u16,
    resolution_end: u8,
    component_end: u16,
    order: u8,
};

/// What the `COD` marker says of the whole tile.
pub const General = struct {
    /// Packet headers may be preceded by `SOP` and are followed by `EPH`.
    sop: bool,
    eph: bool,
    /// 0 LRCP, 1 RLCP, 2 RPCL, 3 PCRL, 4 CPRL.
    order: u8,
    layers: u16,
    /// A component transform on the first three components.
    mct: bool,
};

const PerComponent = struct {
    coc: ?*const Style = null,
    qcc: ?*const Quant = null,
    roi: ?u8 = null,
};

/// The marker segments of the main header, or of a tile's first tile-part.
pub const Header = struct {
    general: ?General = null,
    cod: ?*const Style = null,
    qcd: ?*const Quant = null,
    components: []PerComponent,
    changes: std.ArrayList(Change) = .empty,
};

pub const Tile = struct {
    header: ?*Header = null,
    /// The data of its tile-parts, in order.
    parts: std.ArrayList([]const u8) = .empty,
    /// Packet headers kept apart, from `PPT` or `PPM`, in order.
    packed_headers: std.ArrayList([]const u8) = .empty,
};

pub const Codestream = struct {
    /// The image area on the reference grid: from (x0, y0) to (x1, y1).
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// Size and origin of the tiles.
    tile_width: u32,
    tile_height: u32,
    tile_x0: u32,
    tile_y0: u32,
    tiles_across: u32,
    components: []const Component,
    main: *Header,
    tiles: []Tile,
    /// Packet headers are in `Tile.packed_headers`.
    packed_headers: bool = false,
    /// The data ended before the codestream did.
    truncated: bool = false,

    /// The coding style of component `c` of `tile`: a tile's own markers come
    /// before the main header's, and `COC` before `COD` in each.
    pub fn style(self: *const Codestream, tile: *const Tile, c: usize) *const Style {
        if (tile.header) |h| {
            if (h.components[c].coc) |s| return s;
            if (h.cod) |s| return s;
        }
        return self.main.components[c].coc orelse self.main.cod.?;
    }

    pub fn quant(self: *const Codestream, tile: *const Tile, c: usize) *const Quant {
        if (tile.header) |h| {
            if (h.components[c].qcc) |q| return q;
            if (h.qcd) |q| return q;
        }
        return self.main.components[c].qcc orelse self.main.qcd.?;
    }

    pub fn general(self: *const Codestream, tile: *const Tile) General {
        if (tile.header) |h| if (h.general) |g| return g;
        return self.main.general.?;
    }

    /// The up-shift of the region of interest, 0 if there is none.
    pub fn roi(self: *const Codestream, tile: *const Tile, c: usize) u8 {
        if (tile.header) |h| if (h.components[c].roi) |s| return s;
        return self.main.components[c].roi orelse 0;
    }

    /// The changes of progression order that apply to `tile`.
    pub fn changes(self: *const Codestream, tile: *const Tile) []const Change {
        if (tile.header) |h| if (h.changes.items.len > 0) return h.changes.items;
        return self.main.changes.items;
    }
};

/// The pieces of `PPM` or `PPT`, put in the order of their indexes.
const Packed = struct {
    pieces: [256]?[]const u8 = @splat(null),
    used: bool = false,

    fn add(self: *Packed, body: []const u8) Error!void {
        if (body.len < 1 or self.pieces[body[0]] != null) return error.BadData;
        self.pieces[body[0]] = body[1..];
        self.used = true;
    }

    fn joined(self: *const Packed, arena: Allocator) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.pieces) |p| if (p) |piece| try out.appendSlice(arena, piece);
        return out.items;
    }
};

const Parser = struct {
    arena: Allocator,
    r: Reader,
    out: *Codestream,

    fn newHeader(self: *Parser) Error!*Header {
        const h = try self.arena.create(Header);
        const per = try self.arena.alloc(PerComponent, self.out.components.len);
        @memset(per, .{});
        h.* = .{ .components = per };
        return h;
    }

    fn size(self: *Parser, body: []const u8, options: Options) Error!void {
        var r: Reader = .{ .data = body };
        // Capabilities of other parts change what the data means.
        if (try r.int(u16) & 0xC000 != 0) return error.Unsupported;
        const o = self.out;
        o.x1 = try r.int(u32);
        o.y1 = try r.int(u32);
        o.x0 = try r.int(u32);
        o.y0 = try r.int(u32);
        o.tile_width = try r.int(u32);
        o.tile_height = try r.int(u32);
        o.tile_x0 = try r.int(u32);
        o.tile_y0 = try r.int(u32);
        const n = try r.int(u16);
        if (o.x1 <= o.x0 or o.y1 <= o.y0 or o.tile_width == 0 or o.tile_height == 0 or n == 0) return error.BadData;
        // The first tile holds part of the image (B.3).
        if (o.tile_x0 > o.x0 or o.tile_y0 > o.y0 or
            @as(u64, o.tile_x0) + o.tile_width <= o.x0 or @as(u64, o.tile_y0) + o.tile_height <= o.y0) return error.BadData;
        const width: u64 = o.x1 - o.x0;
        const height: u64 = o.y1 - o.y0;
        if (width > options.max_pixels or height > options.max_pixels or width * height > options.max_pixels) return error.TooLarge;
        if (n > max_components) return error.Unsupported;
        if (width * height * n > options.max_samples) return error.TooLarge;
        const components = try self.arena.alloc(Component, n);
        for (components) |*c| {
            const depth = try r.int(u8);
            c.* = .{ .precision = (depth & 0x7F) + 1, .signed = depth & 0x80 != 0, .dx = try r.int(u8), .dy = try r.int(u8) };
            if (c.dx == 0 or c.dy == 0 or c.precision > 38) return error.BadData;
            if (c.precision > max_precision) return error.Unsupported;
        }
        o.components = components;
        const across = std.math.divCeil(u64, o.x1 - o.tile_x0, o.tile_width) catch unreachable;
        const down = std.math.divCeil(u64, o.y1 - o.tile_y0, o.tile_height) catch unreachable;
        // A tile's number has 16 bits.
        if (across > 65535 or down > 65535 or across * down > 65535) return error.BadData;
        if (across * down * n > max_tile_components) return error.TooLarge;
        o.tiles_across = @intCast(across);
        o.tiles = try self.arena.alloc(Tile, @intCast(across * down));
        @memset(o.tiles, .{});
    }

    /// The number of a component, in one byte or two (table A.22).
    fn componentIndex(self: *Parser, r: *Reader) Error!u16 {
        const c: u16 = if (self.out.components.len < 257) try r.int(u8) else try r.int(u16);
        if (c >= self.out.components.len) return error.BadData;
        return c;
    }

    fn style(self: *Parser, r: *Reader, defined_precincts: bool) Error!*const Style {
        const s = try self.arena.create(Style);
        const levels = try r.int(u8);
        const xcb = try r.int(u8);
        const ycb = try r.int(u8);
        const block = try r.int(u8);
        const transform = try r.int(u8);
        if (levels > 32 or xcb > 8 or ycb > 8 or xcb + ycb > 8) return error.BadData;
        if (block > 63 or transform > 1) return error.Unsupported;
        s.* = .{
            .levels = levels,
            .xcb = @intCast(xcb + 2),
            .ycb = @intCast(ycb + 2),
            .block = block,
            .reversible = transform == 1,
            .precincts = @splat(0xFF),
        };
        if (defined_precincts) {
            for (s.precincts[0 .. @as(usize, levels) + 1], 0..) |*p, i| {
                p.* = try r.int(u8);
                // Only the lowest resolution may have precincts of one sample.
                if (i > 0 and (p.* & 15 == 0 or p.* >> 4 == 0)) return error.BadData;
            }
        }
        return s;
    }

    fn quant(self: *Parser, r: *Reader) Error!*const Quant {
        const q = try self.arena.create(Quant);
        const first = try r.int(u8);
        const kind = first & 31;
        if (kind > 2) return error.Unsupported;
        const n = if (kind == 0) r.left() else r.left() / 2;
        // 1 + 3 x 32 subbands.
        if (n == 0 or n > 97) return error.BadData;
        const steps = try self.arena.alloc(u16, n);
        for (steps) |*s| s.* = if (kind == 0) try r.int(u8) else try r.int(u16);
        q.* = .{ .style = kind, .guard = first >> 5, .steps = steps };
        return q;
    }

    /// A marker segment that may stand in the main header and in a tile's.
    fn common(self: *Parser, code: u16, body: []const u8, h: *Header) Error!void {
        var r: Reader = .{ .data = body };
        switch (code) {
            marker.cod => {
                const s = try r.int(u8);
                const order = try r.int(u8);
                const layers = try r.int(u16);
                const mct = try r.int(u8);
                if (order > 4 or layers == 0) return error.BadData;
                if (mct > 1) return error.Unsupported;
                h.general = .{ .sop = s & 2 != 0, .eph = s & 4 != 0, .order = order, .layers = layers, .mct = mct == 1 };
                h.cod = try self.style(&r, s & 1 != 0);
            },
            marker.coc => {
                const c = try self.componentIndex(&r);
                const s = try r.int(u8);
                h.components[c].coc = try self.style(&r, s & 1 != 0);
            },
            marker.qcd => h.qcd = try self.quant(&r),
            marker.qcc => {
                const c = try self.componentIndex(&r);
                h.components[c].qcc = try self.quant(&r);
            },
            marker.rgn => {
                const c = try self.componentIndex(&r);
                if (try r.int(u8) != 0) return error.Unsupported;
                h.components[c].roi = try r.int(u8);
            },
            marker.poc => {
                const wide = self.out.components.len >= 257;
                while (r.left() > 0) {
                    if (h.changes.items.len >= max_changes) return error.TooLarge;
                    const rs = try r.int(u8);
                    const cs: u16 = if (wide) try r.int(u16) else try r.int(u8);
                    const lye = try r.int(u16);
                    const re = try r.int(u8);
                    var ce: u16 = if (wide) try r.int(u16) else try r.int(u8);
                    const order = try r.int(u8);
                    if (ce == 0) ce = 256;
                    if (order > 4 or re <= rs or ce <= cs or lye == 0) return error.BadData;
                    try h.changes.append(self.arena, .{ .resolution_start = rs, .component_start = cs, .layer_end = lye, .resolution_end = re, .component_end = ce, .order = order });
                }
            },
            // Lengths, registration and comments, which nothing here needs.
            else => {},
        }
    }

    fn mainHeader(self: *Parser, options: Options, ppm: *Packed) Error!void {
        if (try self.r.int(u16) != marker.soc) return error.BadData;
        if (try self.r.int(u16) != marker.siz) return error.BadData;
        try self.size(try self.r.segment(), options);
        self.out.main = try self.newHeader();
        while (true) {
            const code = try self.r.int(u16);
            if (code == marker.sot) break;
            if (code < 0xFF00 or code == marker.eoc or code == marker.sod) return error.BadData;
            const body = try self.r.segment();
            switch (code) {
                marker.ppm => try ppm.add(body),
                marker.cap => return error.Unsupported,
                else => try self.common(code, body, self.out.main),
            }
        }
        const main = self.out.main;
        if (main.general == null or main.cod == null or main.qcd == null) return error.BadData;
        self.r.at -= 2;
    }

    /// One tile-part, from its `SOT`; false at the end of the codestream.
    fn tilePart(self: *Parser, ppm_data: *Reader) Error!bool {
        const start = self.r.at;
        if (self.r.left() < 2) {
            self.out.truncated = true;
            return false;
        }
        const code = try self.r.int(u16);
        if (code == marker.eoc) return false;
        if (code != marker.sot) return error.BadData;
        var sot: Reader = .{ .data = try self.r.segment() };
        const index = try sot.int(u16);
        const length = try sot.int(u32);
        if (index >= self.out.tiles.len) return error.BadData;
        const tile = &self.out.tiles[index];
        const first = tile.parts.items.len == 0;
        // The part's end: 0 for the last, which goes on to `EOC`.
        var end = self.r.data.len;
        if (length != 0) {
            if (length < 14) return error.BadData;
            if (length > self.r.data.len - start) self.out.truncated = true else end = start + length;
        } else if (std.mem.endsWith(u8, self.r.data, "\xff\xd9")) end -= 2;
        var ppt: Packed = .{};
        while (true) {
            const m = try self.r.int(u16);
            if (m == marker.sod) break;
            if (m < 0xFF00 or m == marker.eoc or m == marker.sot) return error.BadData;
            const body = try self.r.segment();
            if (m == marker.ppt) {
                try ppt.add(body);
            } else {
                if (tile.header == null) {
                    // Only a tile's first part may change how it is coded.
                    if (!first) continue;
                    tile.header = try self.newHeader();
                }
                try self.common(m, body, tile.header.?);
            }
        }
        if (self.r.at > end) return error.BadData;
        try tile.parts.append(self.arena, self.r.data[self.r.at..end]);
        self.r.at = end;
        if (self.out.packed_headers) {
            // `PPM` holds the headers of each tile-part in turn (A.7.4).
            if (ppt.used) return error.BadData;
            if (ppm_data.left() >= 4) {
                const n = try ppm_data.int(u32);
                try tile.packed_headers.append(self.arena, ppm_data.data[ppm_data.at..][0..@min(n, ppm_data.left())]);
                ppm_data.at += @min(n, ppm_data.left());
            }
        } else if (ppt.used) {
            try tile.packed_headers.append(self.arena, try ppt.joined(self.arena));
        }
        return end < self.r.data.len;
    }
};

/// The headers of a codestream and where each tile's data is. A stream cut
/// short after its main header gives the tiles it holds, marked `truncated`.
pub fn parseCodestream(arena: Allocator, data: []const u8, options: Options) Error!*Codestream {
    const out = try arena.create(Codestream);
    out.* = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .tile_width = 0, .tile_height = 0, .tile_x0 = 0, .tile_y0 = 0, .tiles_across = 0, .components = &.{}, .main = undefined, .tiles = &.{} };
    var parser: Parser = .{ .arena = arena, .r = .{ .data = data }, .out = out };
    const ppm = try arena.create(Packed);
    ppm.* = .{};
    try parser.mainHeader(options, ppm);
    out.packed_headers = ppm.used;
    var ppm_data: Reader = .{ .data = try ppm.joined(arena) };
    var parts: u32 = 0;
    while (true) : (parts += 1) {
        const more = parser.tilePart(&ppm_data) catch |err| {
            // What came before a damaged tile-part can still be shown.
            if (err != error.BadData or parts == 0) return err;
            out.truncated = true;
            break;
        };
        if (!more) break;
    }
    return out;
}

pub const decode_image = @import("jpx_decode.zig");
pub const Image = decode_image.Image;
pub const Plane = decode_image.Plane;

/// Decodes the pixels of a codestream. `gpa` holds the planes; `arena` the work.
pub fn decode(gpa: Allocator, arena: Allocator, cs: *const Codestream) Error!Image {
    return decode_image.decode(gpa, arena, cs);
}

test {
    _ = @import("jpx_tests.zig");
    _ = @import("jpx_packet.zig");
    _ = @import("jpx_block.zig");
    _ = @import("jpx_decode.zig");
}
