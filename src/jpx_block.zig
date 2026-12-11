// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The coefficients of one JPEG 2000 code-block (ITU-T T.800 annex D): three
//! coding passes a bit-plane over stripes four rows high, with the arithmetic
//! decoder of annex C, which is JBIG2's, or raw bits in the bypass style
//! (decision 0029).

const std = @import("std");
const Allocator = std.mem.Allocator;
const arith = @import("jbig2_arith.zig");
const packet = @import("jpx_packet.zig");
const jpx = @import("jpx.zig");
const Error = jpx.Error;

/// The most bit-planes a coefficient is decoded to: one bit of the 32 is the
/// sign, and one holds the half step of the reconstruction.
pub const max_planes = 30;

/// Table A.19.
const bypass = 1;
const reset = 2;
const causal = 8;
const segmentation = 32;

// What is known of a coefficient.
const significant = 1;
const negative = 2;
/// Coded in this bit-plane's significance propagation.
const visited = 4;
const refined = 8;

// Context labels beside the nine of table D.1 and the five of table D.3.
const run_context = 17;
const uniform = 18;

/// The largest padded block: 4096 samples with a border one wide.
const max_cells = 1026 * 6;

/// Raw bits of the bypass: after 0xFF one bit is stuffed (D.6).
const Raw = struct {
    data: []const u8,
    at: usize = 0,
    byte: u8 = 0,
    left: u4 = 0,

    fn one(self: *Raw) u1 {
        if (self.left == 0) {
            const stuffed = self.byte == 0xFF;
            self.byte = if (self.at < self.data.len) self.data[self.at] else 0xFF;
            self.at +|= 1;
            self.left = if (stuffed) 7 else 8;
        }
        self.left -= 1;
        return @intCast((self.byte >> @intCast(self.left)) & 1);
    }
};

const Coder = struct {
    width: usize,
    height: usize,
    kind: u8,
    style: u8,
    /// By coefficient, with a border of one so that neighbours need no checks.
    flags: [max_cells]u8 = @splat(0),
    /// The lowest bit-plane each coefficient has been decoded in.
    low: [4096]u5 = @splat(0),
    magnitude: [4096]u32 = @splat(0),
    contexts: [19]arith.State = undefined,
    mq: arith.Decoder = undefined,
    raw: Raw = undefined,
    is_raw: bool = false,

    fn resetContexts(self: *Coder) void {
        // Table D.7: the index of table C.2, with the less probable symbol 0.
        self.contexts = @splat(0);
        self.contexts[0] = 4 << 1;
        self.contexts[run_context] = 3 << 1;
        self.contexts[uniform] = 46 << 1;
    }

    fn cell(self: *const Coder, x: usize, y: usize) usize {
        return (y + 1) * (self.width + 2) + x + 1;
    }

    /// Whether the row under (x, y) is hidden by the causal style (D.7).
    fn cut(self: *const Coder, y: usize) bool {
        return self.style & causal != 0 and y % 4 == 3;
    }

    /// The significant neighbours: beside, above and below, and diagonal.
    fn around(self: *const Coder, x: usize, y: usize) struct { h: u8, v: u8, d: u8 } {
        const at = self.cell(x, y);
        const row = self.width + 2;
        const f = &self.flags;
        const h: u8 = (f[at - 1] & significant) + (f[at + 1] & significant);
        var v: u8 = f[at - row] & significant;
        var d: u8 = (f[at - row - 1] & significant) + (f[at - row + 1] & significant);
        if (!self.cut(y)) {
            v += f[at + row] & significant;
            d += (f[at + row - 1] & significant) + (f[at + row + 1] & significant);
        }
        return .{ .h = h, .v = v, .d = d };
    }

    /// The context of table D.1.
    fn zeroContext(self: *const Coder, x: usize, y: usize) u8 {
        const n = self.around(x, y);
        if (self.kind == 3) {
            const straight = n.h + n.v;
            if (n.d >= 3) return 8;
            if (n.d == 2) return if (straight >= 1) 7 else 6;
            if (n.d == 1) return if (straight >= 2) 5 else if (straight == 1) 4 else 3;
            return if (straight >= 2) 2 else straight;
        }
        // HL is high-pass across, so beside and above change places.
        const h = if (self.kind == 1) n.v else n.h;
        const v = if (self.kind == 1) n.h else n.v;
        if (h == 2) return 8;
        if (h == 1) return if (v >= 1) 7 else if (n.d >= 1) 6 else 5;
        if (v == 2) return 4;
        if (v == 1) return 3;
        return if (n.d >= 2) 2 else n.d;
    }

    /// One neighbour for the sign: 1, -1 or 0 (table D.2).
    fn signOf(flags: u8) i8 {
        if (flags & significant == 0) return 0;
        return if (flags & negative != 0) -1 else 1;
    }

    /// Decodes the sign of (x, y), which becomes significant (D.3.2).
    fn becomeSignificant(self: *Coder, x: usize, y: usize, plane: u5) void {
        const at = self.cell(x, y);
        const row = self.width + 2;
        const f = &self.flags;
        var sign: u1 = 0;
        if (self.is_raw) {
            sign = self.raw.one();
        } else {
            const h = std.math.clamp(signOf(f[at - 1]) + signOf(f[at + 1]), -1, 1);
            const below: i8 = if (self.cut(y)) 0 else signOf(f[at + row]);
            const v = std.math.clamp(signOf(f[at - row]) + below, -1, 1);
            // Table D.3.
            const context: u8, const flip: u1 = if (h == 1)
                .{ @intCast(12 + @as(i8, v)), 0 }
            else if (h == 0)
                .{ @intCast(9 + @as(i8, if (v == 0) 0 else 1)), if (v == -1) 1 else 0 }
            else
                .{ @intCast(12 - @as(i8, v)), 1 };
            sign = self.mq.decode(&self.contexts[context]) ^ flip;
        }
        f[at] |= significant | if (sign == 1) @as(u8, negative) else 0;
        const k = y * self.width + x;
        self.magnitude[k] = @as(u32, 1) << plane;
        self.low[k] = plane;
    }

    /// The significance bit of (x, y) with its neighbourhood's context.
    fn tryBit(self: *Coder, x: usize, y: usize, plane: u5) void {
        const bit = if (self.is_raw) self.raw.one() else self.mq.decode(&self.contexts[self.zeroContext(x, y)]);
        if (bit == 1) self.becomeSignificant(x, y, plane);
    }

    fn significancePass(self: *Coder, plane: u5) void {
        var top: usize = 0;
        while (top < self.height) : (top += 4) {
            for (0..self.width) |x| for (top..@min(top + 4, self.height)) |y| {
                const at = self.cell(x, y);
                if (self.flags[at] & significant != 0 or self.zeroContext(x, y) == 0) continue;
                self.tryBit(x, y, plane);
                self.flags[at] |= visited;
            };
        }
    }

    fn refinementPass(self: *Coder, plane: u5) void {
        var top: usize = 0;
        while (top < self.height) : (top += 4) {
            for (0..self.width) |x| for (top..@min(top + 4, self.height)) |y| {
                const at = self.cell(x, y);
                if (self.flags[at] & (significant | visited) != significant) continue;
                var bit: u1 = undefined;
                if (self.is_raw) {
                    bit = self.raw.one();
                } else {
                    // Table D.4.
                    const n = self.around(x, y);
                    const context: u8 = if (self.flags[at] & refined != 0) 16 else if (n.h + n.v + n.d > 0) 15 else 14;
                    bit = self.mq.decode(&self.contexts[context]);
                }
                const k = y * self.width + x;
                self.magnitude[k] |= @as(u32, bit) << plane;
                self.low[k] = plane;
                self.flags[at] |= refined;
            };
        }
    }

    fn cleanupPass(self: *Coder, plane: u5) void {
        var top: usize = 0;
        while (top < self.height) : (top += 4) {
            for (0..self.width) |x| {
                var y = top;
                const end = @min(top + 4, self.height);
                // Four with nothing known around them are coded together.
                const run = end - top == 4 and for (top..end) |r| {
                    if (self.flags[self.cell(x, r)] & (significant | visited) != 0 or self.zeroContext(x, r) != 0) break false;
                } else true;
                if (run) {
                    if (self.mq.decode(&self.contexts[run_context]) == 0) continue;
                    var first: usize = self.mq.decode(&self.contexts[uniform]);
                    first = first << 1 | self.mq.decode(&self.contexts[uniform]);
                    self.becomeSignificant(x, top + first, plane);
                    y = top + first + 1;
                }
                while (y < end) : (y += 1) {
                    if (self.flags[self.cell(x, y)] & (significant | visited) == 0) self.tryBit(x, y, plane);
                }
            }
        }
        for (self.flags[0 .. (self.width + 2) * (self.height + 2)]) |*f| f.* &= ~@as(u8, visited);
    }
};

/// Decodes the coefficients of `block`, of a subband of `kind`, into `out`
/// (`width * height` of them, row by row). `planes` is the number of
/// bit-planes below the ones the packet headers say are empty.
///
/// A coefficient comes out as **twice** its value, with the middle of what its
/// undecoded planes could hold added: halving gives the reversible value, and
/// multiplying by half the step size the irreversible one (E.1).
///
/// `false` if a segmentation symbol showed the data to be damaged.
pub fn decode(scratch: Allocator, block: *const packet.Block, kind: u8, style: u8, planes: u32, out: []i32) Error!bool {
    const width: usize = block.x1 - block.x0;
    const height: usize = block.y1 - block.y0;
    std.debug.assert(width * height <= 4096 and out.len == width * height);
    @memset(out, 0);
    if (block.passes == 0) return true;
    if (planes > max_planes) return error.Unsupported;
    // The first plane has only the cleanup pass.
    if (planes == 0 or block.passes > 3 * planes - 2) return false;

    const coder = try scratch.create(Coder);
    defer scratch.destroy(coder);
    coder.* = .{ .width = width, .height = height, .kind = kind, .style = style };
    coder.resetContexts();

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(scratch);
    var pass: u32 = 0;
    var sound = true;
    passes: for (block.segments.items) |segment| {
        var data: []const u8 = &.{};
        if (segment.pieces.items.len == 1) {
            data = segment.pieces.items[0];
        } else {
            joined.clearRetainingCapacity();
            for (segment.pieces.items) |piece| try joined.appendSlice(scratch, piece);
            data = joined.items;
        }
        // A segment is raw or arithmetic all through (table D.9).
        coder.is_raw = style & bypass != 0 and pass >= 10 and (pass - 1) % 3 != 2;
        if (coder.is_raw) coder.raw = .{ .data = data } else coder.mq = .init(data);
        for (0..segment.passes) |_| {
            const plane: u5 = @intCast(planes - 1 - (pass + 2) / 3);
            if (pass == 0 or (pass - 1) % 3 == 2) {
                coder.cleanupPass(plane);
                if (style & segmentation != 0) {
                    var symbol: u4 = 0;
                    for (0..4) |_| symbol = symbol << 1 | coder.mq.decode(&coder.contexts[uniform]);
                    if (symbol != 0xA) {
                        sound = false;
                        break :passes;
                    }
                }
            } else if ((pass - 1) % 3 == 0) {
                coder.significancePass(plane);
            } else coder.refinementPass(plane);
            if (style & reset != 0) coder.resetContexts();
            pass += 1;
        }
    }

    for (0..height) |y| for (0..width) |x| {
        const k = y * width + x;
        if (coder.magnitude[k] == 0) continue;
        const twice: i32 = @intCast(coder.magnitude[k] * 2 + (@as(u32, 1) << coder.low[k]));
        out[k] = if (coder.flags[coder.cell(x, y)] & negative != 0) -twice else twice;
    };
    return sound;
}
