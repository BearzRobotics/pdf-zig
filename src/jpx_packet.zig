// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! How a JPEG 2000 tile is divided (ITU-T T.800 annex B) into resolutions,
//! subbands, precincts and code-blocks, and the packets that say which bytes
//! belong to which code-block (decision 0029).
//!
//! The position orders are not walked point by point as B.12.1 writes them:
//! each precinct is given the point of the reference grid at which that walk
//! would reach it, and the precincts are sorted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jpx = @import("jpx.zig");
const Error = jpx.Error;

/// Bounds on what one image may make us keep, and on the packets of one tile.
pub const max_precincts = 1 << 17;
pub const max_blocks = 1 << 20;
pub const max_packets = 1 << 21;
/// Table B.4.
const max_passes = 164;

/// What the tiles of one image have used.
pub const Budget = struct {
    precincts: u32 = 0,
    blocks: u32 = 0,
};

/// A stretch of coding passes that the arithmetic coder, or the bypass, ends.
pub const Segment = struct {
    passes: u16,
    /// Its bytes, from one packet or more.
    pieces: std.ArrayList([]const u8) = .empty,
};

pub const Block = struct {
    /// Its place in the subband's own coordinates.
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    included: bool = false,
    /// Most significant bit-planes that hold nothing.
    zero_planes: u8 = 0,
    passes: u16 = 0,
    length_bits: u8 = 3,
    segments: std.ArrayList(Segment) = .empty,
};

/// A tag tree (B.10.2): `value` is the least the node can still be.
const TagTree = struct {
    const Node = struct { value: u32 = 0, known: bool = false };
    nodes: []Node,
    width: u32,
    height: u32,

    fn init(arena: Allocator, width: u32, height: u32) Error!TagTree {
        var total: usize = 0;
        var w = width;
        var h = height;
        while (w > 0 and h > 0) {
            total += @as(usize, w) * h;
            if (w == 1 and h == 1) break;
            w = (w + 1) / 2;
            h = (h + 1) / 2;
        }
        const nodes = try arena.alloc(Node, total);
        @memset(nodes, .{});
        return .{ .nodes = nodes, .width = width, .height = height };
    }

    /// Reads until it is known whether leaf (x, y) is under `threshold`.
    fn below(self: *TagTree, bits: *Bits, x: u32, y: u32, threshold: u32) Error!bool {
        // The node of each level over the leaf, the leaf's first.
        var path: [33]usize = undefined;
        var depth: usize = 0;
        var base: usize = 0;
        var w = self.width;
        var h = self.height;
        var px = x;
        var py = y;
        while (true) {
            path[depth] = base + @as(usize, py) * w + px;
            depth += 1;
            if (w == 1 and h == 1) break;
            base += @as(usize, w) * h;
            w = (w + 1) / 2;
            h = (h + 1) / 2;
            px /= 2;
            py /= 2;
        }
        var low: u32 = 0;
        var known = false;
        while (depth > 0) {
            depth -= 1;
            const node = &self.nodes[path[depth]];
            node.value = @max(node.value, low);
            while (!node.known and node.value < threshold) {
                if (try bits.one()) node.known = true else node.value += 1;
            }
            low = node.value;
            known = node.known;
        }
        return known and low < threshold;
    }

    fn value(self: *const TagTree, x: u32, y: u32) u32 {
        return self.nodes[@as(usize, y) * self.width + x].value;
    }
};

/// The code-blocks of one subband that fall in one precinct.
pub const Part = struct {
    across: u32,
    down: u32,
    blocks: []Block,
    inclusion: TagTree,
    zeros: TagTree,
};

pub const Band = struct {
    /// 0 LL, 1 HL, 2 LH, 3 HH.
    kind: u8,
    /// The decomposition level it comes from.
    level: u8,
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    /// One for each precinct of the resolution.
    parts: []Part,
};

pub const Resolution = struct {
    /// The area of the tile-component at this resolution.
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    precincts_across: u32,
    precincts_down: u32,
    bands: []Band,
};

pub const Component = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    resolutions: []Resolution,
};

pub const Tile = struct {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
    components: []Component,
    /// The data ended, or stopped making sense, before the last packet.
    truncated: bool = false,
};

/// Where a packet was read from, for tests: offsets into the tile's data (or
/// into its packed headers, for the header).
pub const Span = struct { header: usize, header_end: usize, body_end: usize };

fn ceilShift(v: u64, n: u6) u64 {
    return (v + (@as(u64, 1) << n) - 1) >> n;
}

fn ceilDivide(a: u64, b: u64) u64 {
    return (a + b - 1) / b;
}

// -- Geometry ----------------------------------------------------------------

/// Makes the parts of one tile (B.3, B.5 to B.7), with no data yet.
pub fn layout(arena: Allocator, cs: *const jpx.Codestream, index: usize, budget: *Budget) Error!*Tile {
    const source = &cs.tiles[index];
    const out = try arena.create(Tile);
    const p: u64 = index % cs.tiles_across;
    const q: u64 = index / cs.tiles_across;
    out.* = .{
        .x0 = @intCast(@max(cs.tile_x0 + p * cs.tile_width, cs.x0)),
        .y0 = @intCast(@max(cs.tile_y0 + q * cs.tile_height, cs.y0)),
        .x1 = @intCast(@min(cs.tile_x0 + (p + 1) * cs.tile_width, cs.x1)),
        .y1 = @intCast(@min(cs.tile_y0 + (q + 1) * cs.tile_height, cs.y1)),
        .components = try arena.alloc(Component, cs.components.len),
    };
    for (out.components, cs.components, 0..) |*c, info, i| {
        const style = cs.style(source, i);
        c.* = .{
            .x0 = @intCast(ceilDivide(out.x0, info.dx)),
            .y0 = @intCast(ceilDivide(out.y0, info.dy)),
            .x1 = @intCast(ceilDivide(out.x1, info.dx)),
            .y1 = @intCast(ceilDivide(out.y1, info.dy)),
            .resolutions = try arena.alloc(Resolution, @as(usize, style.levels) + 1),
        };
        for (c.resolutions, 0..) |*res, r| try resolution(arena, c, res, style, @intCast(r), budget);
    }
    return out;
}

fn resolution(arena: Allocator, c: *const Component, res: *Resolution, style: *const jpx.Style, r: u8, budget: *Budget) Error!void {
    const shift: u6 = @intCast(style.levels - r);
    res.x0 = @intCast(ceilShift(c.x0, shift));
    res.y0 = @intCast(ceilShift(c.y0, shift));
    res.x1 = @intCast(ceilShift(c.x1, shift));
    res.y1 = @intCast(ceilShift(c.y1, shift));
    const ppx: u6 = @intCast(style.precincts[r] & 15);
    const ppy: u6 = @intCast(style.precincts[r] >> 4);
    const across: u64 = if (res.x1 > res.x0) ceilShift(res.x1, ppx) - (res.x0 >> @intCast(ppx)) else 0;
    const down: u64 = if (res.y1 > res.y0) ceilShift(res.y1, ppy) - (res.y0 >> @intCast(ppy)) else 0;
    // A resolution with no samples one way has no precincts at all (B.6).
    const total: u64 = if (across == 0 or down == 0) 0 else std.math.mul(u64, across, down) catch return error.TooLarge;
    if (total > max_precincts - budget.precincts) return error.TooLarge;
    budget.precincts += @intCast(total);
    res.precincts_across = if (total == 0) 0 else @intCast(across);
    res.precincts_down = if (total == 0) 0 else @intCast(down);
    res.bands = try arena.alloc(Band, if (r == 0) 1 else 3);

    // A precinct and its code-blocks are half the size in a subband.
    const half: u6 = if (r == 0) 0 else 1;
    const level: u8 = if (r == 0) style.levels else style.levels - r + 1;
    const bx: u6 = ppx - half;
    const by: u6 = ppy - half;
    const xcb: u6 = @min(style.xcb, bx);
    const ycb: u6 = @min(style.ycb, by);
    for (res.bands, 0..) |*band, i| {
        const kind: u8 = if (r == 0) 0 else @intCast(i + 1);
        band.kind = kind;
        band.level = level;
        band.x0 = bandEdge(c.x0, level, kind & 1);
        band.y0 = bandEdge(c.y0, level, kind >> 1);
        band.x1 = bandEdge(c.x1, level, kind & 1);
        band.y1 = bandEdge(c.y1, level, kind >> 1);
        band.parts = try arena.alloc(Part, @intCast(total));
        for (band.parts, 0..) |*part, n| {
            // The precinct's square in the subband, and what of it exists.
            const px = (res.x0 >> @intCast(ppx)) + n % res.precincts_across;
            const py = (res.y0 >> @intCast(ppy)) + n / res.precincts_across;
            const x0: u64 = @max(@as(u64, px) << bx, band.x0);
            const y0: u64 = @max(@as(u64, py) << by, band.y0);
            const x1: u64 = @min(@as(u64, px + 1) << bx, band.x1);
            const y1: u64 = @min(@as(u64, py + 1) << by, band.y1);
            var cw: u64 = 0;
            var ch: u64 = 0;
            if (x1 > x0 and y1 > y0) {
                cw = ceilShift(x1, xcb) - (x0 >> xcb);
                ch = ceilShift(y1, ycb) - (y0 >> ycb);
            }
            const count = std.math.mul(u64, cw, ch) catch return error.TooLarge;
            if (count > max_blocks - budget.blocks) return error.TooLarge;
            budget.blocks += @intCast(count);
            part.* = .{
                .across = @intCast(cw),
                .down = @intCast(ch),
                .blocks = try arena.alloc(Block, @intCast(count)),
                .inclusion = try .init(arena, @intCast(cw), @intCast(ch)),
                .zeros = try .init(arena, @intCast(cw), @intCast(ch)),
            };
            for (part.blocks, 0..) |*block, k| {
                const gx = (x0 >> xcb) + k % part.across;
                const gy = (y0 >> ycb) + k / part.across;
                block.* = .{
                    .x0 = @intCast(@max(gx << xcb, x0)),
                    .y0 = @intCast(@max(gy << ycb, y0)),
                    .x1 = @intCast(@min((gx + 1) << xcb, x1)),
                    .y1 = @intCast(@min((gy + 1) << ycb, y1)),
                };
            }
        }
    }
}

/// A subband's edge from the tile-component's (equation B-15).
fn bandEdge(v: u32, level: u8, high: u8) u32 {
    if (level == 0) return v;
    const shift: u6 = @intCast(level);
    const half: i64 = if (high == 1) @as(i64, 1) << (shift - 1) else 0;
    return @intCast((@as(i64, v) - half + (@as(i64, 1) << shift) - 1) >> shift);
}

// -- Packet headers ------------------------------------------------------------

/// The bits of packet headers, with the stuffed bit after 0xFF (B.10.1).
pub const Bits = struct {
    data: []const u8,
    at: usize,
    byte: u8 = 0,
    left: u4 = 0,

    pub fn one(self: *Bits) Error!bool {
        if (self.left == 0) {
            const stuffed = self.byte == 0xFF;
            if (self.at >= self.data.len) return error.BadData;
            self.byte = self.data[self.at];
            self.at += 1;
            self.left = if (stuffed) 7 else 8;
        }
        self.left -= 1;
        return (self.byte >> @intCast(self.left)) & 1 != 0;
    }

    fn take(self: *Bits, n: u6) Error!u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | @intFromBool(try self.one());
        return v;
    }

    /// Where the header ends.
    pub fn end(self: *Bits) usize {
        return self.at + @intFromBool(self.byte == 0xFF);
    }
};

/// Table B.4.
fn passCount(bits: *Bits) Error!u16 {
    if (!try bits.one()) return 1;
    if (!try bits.one()) return 2;
    const two = try bits.take(2);
    if (two < 3) return @intCast(3 + two);
    const five = try bits.take(5);
    if (five < 31) return @intCast(6 + five);
    return @intCast(37 + try bits.take(7));
}

/// Whether coding pass `i` (from 0) ends a segment (tables D.8 and D.9).
pub fn terminates(block_style: u8, i: u32) bool {
    if (block_style & 4 != 0) return true;
    if (block_style & 1 == 0) return false;
    // The bypass: the first four bit-planes are one segment, then the two raw
    // passes of each bit-plane are one and its cleanup pass another.
    return i == 9 or (i > 9 and (i - 10) % 3 != 0);
}

/// One contribution of bytes the header announced.
const Contribution = struct { block: *Block, segment: usize, length: u32 };

const Reader = struct {
    arena: Allocator,
    /// The tile's data, and its packed headers if it has them.
    data: []const u8,
    at: usize = 0,
    headers: ?[]const u8,
    headers_at: usize = 0,
    general: jpx.General,
    announced: std.ArrayList(Contribution) = .empty,
    spans: ?*std.ArrayList(Span) = null,

    fn skip(data: []const u8, at: *usize, marker: u8, length: usize) void {
        if (data.len - at.* >= length and data[at.*] == 0xFF and data[at.* + 1] == marker) at.* += length;
    }

    /// The packet of `layer` for one precinct. `false` when the data is over.
    fn packet(self: *Reader, res: *Resolution, precinct: usize, layer: u32, block_style: u8) Error!bool {
        if (self.at >= self.data.len and (self.headers == null or self.headers_at >= self.headers.?.len)) return false;
        if (self.general.sop) skip(self.data, &self.at, 0x91, 6);
        const source = self.headers orelse self.data;
        const place = if (self.headers != null) &self.headers_at else &self.at;
        const begin = place.*;
        var bits: Bits = .{ .data = source, .at = place.* };
        self.announced.clearRetainingCapacity();
        if (try bits.one()) {
            for (res.bands) |*band| {
                const part = &band.parts[precinct];
                for (part.blocks, 0..) |*block, k| {
                    try self.blockHeader(&bits, part, block, @intCast(k % part.across), @intCast(k / part.across), layer, block_style);
                }
            }
        }
        place.* = @min(bits.end(), source.len);
        if (self.general.eph) skip(source, place, 0x92, 2);
        const header_end = place.*;
        for (self.announced.items) |c| {
            const n = @min(c.length, self.data.len - self.at);
            try c.block.segments.items[c.segment].pieces.append(self.arena, self.data[self.at..][0..n]);
            self.at += n;
            if (n < c.length) return error.BadData;
        }
        if (self.spans) |s| try s.append(self.arena, .{ .header = begin, .header_end = header_end, .body_end = self.at });
        return true;
    }

    /// What a packet header says of one code-block (B.10.8).
    fn blockHeader(self: *Reader, bits: *Bits, part: *Part, block: *Block, x: u32, y: u32, layer: u32, block_style: u8) Error!void {
        const first = !block.included;
        if (first) {
            if (!try part.inclusion.below(bits, x, y, layer + 1)) return;
            // The missing bit-planes: no more than a coefficient has.
            var limit: u32 = 1;
            while (!try part.zeros.below(bits, x, y, limit)) : (limit += 1) {
                if (limit > 74) return error.BadData;
            }
            block.zero_planes = @intCast(part.zeros.value(x, y));
            block.included = true;
        } else if (!try bits.one()) return;

        var passes = try passCount(bits);
        if (passes > max_passes - block.passes) return error.BadData;
        while (try bits.one()) {
            block.length_bits += 1;
            if (block.length_bits > 32) return error.BadData;
        }
        // One length for each segment these passes touch (B.10.7).
        while (passes > 0) {
            var n: u16 = 0;
            var ends = false;
            while (n < passes and !ends) : (n += 1) ends = terminates(block_style, block.passes + n);
            const open = block.segments.items.len > 0 and !terminates(block_style, block.passes -| 1);
            if (!open) try block.segments.append(self.arena, .{ .passes = 0 });
            const segment = block.segments.items.len - 1;
            block.segments.items[segment].passes += n;
            const width = @as(u32, block.length_bits) + std.math.log2_int(u16, n);
            if (width > 32) return error.BadData;
            const length = try bits.take(@intCast(width));
            try self.announced.append(self.arena, .{ .block = block, .segment = segment, .length = length });
            block.passes += n;
            passes -= n;
        }
    }
};

// -- Progression ---------------------------------------------------------------

/// One precinct, and how far its packets have come.
pub const Precinct = struct {
    component: u16,
    resolution: u8,
    index: u32,
    /// Where the position orders reach it on the reference grid.
    x: u64,
    y: u64,
    next_layer: u32 = 0,
};

pub fn precinctList(arena: Allocator, cs: *const jpx.Codestream, index: usize, tile: *const Tile) Error![]Precinct {
    var out: std.ArrayList(Precinct) = .empty;
    for (tile.components, 0..) |*c, i| {
        const style = cs.style(&cs.tiles[index], i);
        const info = cs.components[i];
        for (c.resolutions, 0..) |*res, r| {
            const ppx: u6 = @intCast(style.precincts[r] & 15);
            const ppy: u6 = @intCast(style.precincts[r] >> 4);
            const levels: u6 = @intCast(style.levels - r);
            for (0..@as(usize, res.precincts_across) * res.precincts_down) |n| {
                const column = n % res.precincts_across;
                const row = n / res.precincts_across;
                const px: u64 = (res.x0 >> @intCast(ppx)) + column;
                const py: u64 = (res.y0 >> @intCast(ppy)) + row;
                // A first precinct cut by the tile's edge is met at the edge.
                const cut_x = column == 0 and res.x0 & ((@as(u64, 1) << ppx) - 1) != 0;
                const cut_y = row == 0 and res.y0 & ((@as(u64, 1) << ppy) - 1) != 0;
                try out.append(arena, .{
                    .component = @intCast(i),
                    .resolution = @intCast(r),
                    .index = @intCast(n),
                    .x = if (cut_x) tile.x0 else std.math.mul(u64, px << (ppx + levels), info.dx) catch std.math.maxInt(u64),
                    .y = if (cut_y) tile.y0 else std.math.mul(u64, py << (ppy + levels), info.dy) catch std.math.maxInt(u64),
                });
            }
        }
    }
    return out.items;
}

/// The order of two precincts in one of the progression orders of B.12.1. In
/// the first two the layers are a loop around this order.
fn before(order: u8, a: Precinct, b: Precinct) bool {
    const keys: [5]struct { u64, u64 } = switch (order) {
        // LRCP and RLCP: resolution, component, precinct.
        0, 1 => .{ .{ a.resolution, b.resolution }, .{ a.component, b.component }, .{ a.index, b.index }, .{ 0, 0 }, .{ 0, 0 } },
        // RPCL.
        2 => .{ .{ a.resolution, b.resolution }, .{ a.y, b.y }, .{ a.x, b.x }, .{ a.component, b.component }, .{ a.index, b.index } },
        // PCRL.
        3 => .{ .{ a.y, b.y }, .{ a.x, b.x }, .{ a.component, b.component }, .{ a.resolution, b.resolution }, .{ a.index, b.index } },
        // CPRL.
        else => .{ .{ a.component, b.component }, .{ a.y, b.y }, .{ a.x, b.x }, .{ a.resolution, b.resolution }, .{ a.index, b.index } },
    };
    for (keys) |k| if (k[0] != k[1]) return k[0] < k[1];
    return false;
}

/// Reads the packets of one progression order volume. `false` when the data is
/// over.
fn volume(reader: *Reader, cs: *const jpx.Codestream, index: usize, tile: *Tile, precincts: []Precinct, change: jpx.Change) Error!bool {
    std.mem.sort(Precinct, precincts, change.order, before);
    const Within = struct {
        fn volume(c: jpx.Change, p: Precinct) bool {
            return p.resolution >= c.resolution_start and p.resolution < c.resolution_end and
                p.component >= c.component_start and p.component < c.component_end;
        }

        fn one(r: *Reader, s: *const jpx.Codestream, i: usize, t: *Tile, p: *Precinct) Error!bool {
            const res = &t.components[p.component].resolutions[p.resolution];
            if (!try r.packet(res, p.index, p.next_layer, s.style(&s.tiles[i], p.component).block)) return false;
            p.next_layer += 1;
            return true;
        }
    };
    if (change.order >= 2) {
        // All the layers of a precinct together.
        for (precincts) |*p| {
            if (!Within.volume(change, p.*)) continue;
            while (p.next_layer < change.layer_end) if (!try Within.one(reader, cs, index, tile, p)) return false;
        }
        return true;
    }
    // The layers are the outer loop, over everything (LRCP) or over each
    // resolution in turn (RLCP), which the sorting has put together.
    var start: usize = 0;
    while (start < precincts.len) {
        var end = precincts.len;
        if (change.order == 1) {
            end = start + 1;
            while (end < precincts.len and precincts[end].resolution == precincts[start].resolution) end += 1;
        }
        var first: u32 = change.layer_end;
        for (precincts[start..end]) |p| if (Within.volume(change, p)) {
            first = @min(first, p.next_layer);
        };
        for (first..change.layer_end) |layer| {
            for (precincts[start..end]) |*p| {
                if (p.next_layer != layer or !Within.volume(change, p.*)) continue;
                if (!try Within.one(reader, cs, index, tile, p)) return false;
            }
        }
        start = end;
    }
    return true;
}

/// The parts of tile `index` with the bytes of each code-block (B.9 to B.12).
/// Damaged or missing data gives what came before it, marked `truncated`.
pub fn read(arena: Allocator, cs: *const jpx.Codestream, index: usize, budget: *Budget, spans: ?*std.ArrayList(Span)) Error!*Tile {
    const source = &cs.tiles[index];
    const tile = try layout(arena, cs, index, budget);
    const precincts = try precinctList(arena, cs, index, tile);
    const general = cs.general(source);
    if (@as(u64, precincts.len) * general.layers > max_packets) return error.TooLarge;

    const data = try std.mem.concat(arena, u8, source.parts.items);
    var reader: Reader = .{
        .arena = arena,
        .data = data,
        .headers = if (cs.packed_headers or source.packed_headers.items.len > 0) try std.mem.concat(arena, u8, source.packed_headers.items) else null,
        .general = general,
        .spans = spans,
    };
    const whole = [_]jpx.Change{.{
        .resolution_start = 0,
        .component_start = 0,
        .layer_end = general.layers,
        .resolution_end = 33,
        .component_end = @intCast(tile.components.len),
        .order = general.order,
    }};
    const changes = cs.changes(source);
    for (if (changes.len > 0) changes else &whole) |change| {
        var bounded = change;
        bounded.layer_end = @min(change.layer_end, general.layers);
        const more = volume(&reader, cs, index, tile, precincts, bounded) catch |err| switch (err) {
            error.BadData => false,
            else => return err,
        };
        if (!more) {
            tile.truncated = true;
            break;
        }
    }
    return tile;
}
