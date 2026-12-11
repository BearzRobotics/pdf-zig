// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! From a JPEG 2000 codestream to samples (ITU-T T.800): dequantisation and
//! region of interest (annexes E and H), the inverse wavelet transforms (F)
//! and the component transforms and level shift (G). Decision 0029.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jpx = @import("jpx.zig");
const packet = @import("jpx_packet.zig");
const block_coder = @import("jpx_block.zig");
const Error = jpx.Error;

/// One component's samples, on its own grid.
pub const Plane = struct {
    width: u32,
    height: u32,
    precision: u8,
    /// Row by row, 0 to `2^precision - 1`; a signed component has half of
    /// that added.
    samples: []u16,
};

pub const Image = struct {
    /// The image area on the reference grid.
    width: u32,
    height: u32,
    planes: []Plane,
    /// Some of the data was missing or damaged.
    truncated: bool,
};

fn ceilDivide(a: u32, b: u32) u32 {
    return @intCast((@as(u64, a) + b - 1) / b);
}

/// Decodes every tile of `cs`. The planes come from `arena`; `gpa` serves for
/// what only one tile needs.
pub fn decode(gpa: Allocator, arena: Allocator, cs: *const jpx.Codestream) Error!Image {
    const planes = try arena.alloc(Plane, cs.components.len);
    for (planes, cs.components) |*p, c| {
        p.* = .{
            .width = ceilDivide(cs.x1, c.dx) - ceilDivide(cs.x0, c.dx),
            .height = ceilDivide(cs.y1, c.dy) - ceilDivide(cs.y0, c.dy),
            .precision = c.precision,
            .samples = &.{},
        };
        p.samples = try arena.alloc(u16, @as(usize, p.width) * p.height);
        // What a missing tile shows: the middle value.
        @memset(p.samples, @as(u16, 1) << @intCast(c.precision - 1));
    }
    var out: Image = .{ .width = cs.x1 - cs.x0, .height = cs.y1 - cs.y0, .planes = planes, .truncated = cs.truncated };
    var budget: packet.Budget = .{};
    for (0..cs.tiles.len) |t| {
        var tile_arena = std.heap.ArenaAllocator.init(gpa);
        defer tile_arena.deinit();
        if (!try decodeTile(gpa, tile_arena.allocator(), cs, t, &budget, planes)) out.truncated = true;
    }
    return out;
}

/// A tile-component's samples before the component transform: integers on the
/// reversible path, reals on the other.
const Values = union(enum) {
    whole: []i32,
    real: []f32,
};

fn decodeTile(gpa: Allocator, arena: Allocator, cs: *const jpx.Codestream, index: usize, budget: *packet.Budget, planes: []Plane) Error!bool {
    const source = &cs.tiles[index];
    if (source.parts.items.len == 0) return false;
    const tile = try packet.read(arena, cs, index, budget, null);
    var sound = !tile.truncated;

    const values = try arena.alloc(Values, tile.components.len);
    for (tile.components, 0..) |*c, i| {
        const style = cs.style(source, i);
        const quant = cs.quant(source, i);
        values[i] = if (style.reversible)
            .{ .whole = try reconstruct(i32, gpa, arena, cs, index, c, i, style, quant, &sound) }
        else
            .{ .real = try reconstruct(f32, gpa, arena, cs, index, c, i, style, quant, &sound) };
    }

    if (cs.general(source).mct and tile.components.len >= 3) try componentTransform(tile.components, values);

    for (tile.components, cs.components, planes, values) |c, info, plane, v| {
        const left = c.x0 - ceilDivide(cs.x0, info.dx);
        const top = c.y0 - ceilDivide(cs.y0, info.dy);
        const width: usize = c.x1 - c.x0;
        const half = @as(i32, 1) << @intCast(info.precision - 1);
        const most = @as(i32, 1) << @intCast(info.precision);
        for (0..c.y1 - c.y0) |y| {
            const to = plane.samples[(top + y) * plane.width + left ..][0..width];
            for (to, 0..) |*sample, x| {
                const value: i32 = switch (v) {
                    .whole => |w| w[y * width + x],
                    .real => |r| if (std.math.isNan(r[y * width + x])) 0 else @intFromFloat(std.math.clamp(@round(r[y * width + x]), -0x1p24, 0x1p24)),
                };
                // Unsigned samples are shifted up (G.1.2); signed ones are
                // stored the same way.
                sample.* = @intCast(std.math.clamp(value +| half, 0, most - 1));
            }
        }
    }
    return sound;
}

/// G.2 and G.3, on the first three components.
fn componentTransform(components: []const packet.Component, values: []Values) Error!void {
    for (components[1..3]) |c| {
        if (c.x1 - c.x0 != components[0].x1 - components[0].x0 or c.y1 - c.y0 != components[0].y1 - components[0].y0) return error.BadData;
    }
    switch (values[0]) {
        .whole => |a| {
            if (values[1] != .whole or values[2] != .whole) return error.BadData;
            for (a, values[1].whole, values[2].whole) |*y0, *y1, *y2| {
                const green = y0.* -| ((y2.* +| y1.*) >> 2);
                const red = y2.* +| green;
                const blue = y1.* +| green;
                y0.* = red;
                y1.* = green;
                y2.* = blue;
            }
        },
        .real => |a| {
            if (values[1] != .real or values[2] != .real) return error.BadData;
            for (a, values[1].real, values[2].real) |*y0, *y1, *y2| {
                const red = y0.* + 1.402 * y2.*;
                const green = y0.* - 0.34413 * y1.* - 0.71414 * y2.*;
                const blue = y0.* + 1.772 * y1.*;
                y0.* = red;
                y1.* = green;
                y2.* = blue;
            }
        },
    }
}

/// The samples of one tile-component: each resolution from the one below and
/// its three subbands.
fn reconstruct(
    comptime T: type,
    gpa: Allocator,
    arena: Allocator,
    cs: *const jpx.Codestream,
    index: usize,
    component: *const packet.Component,
    number: usize,
    style: *const jpx.Style,
    quant: *const jpx.Quant,
    sound: *bool,
) Error![]T {
    const roi = cs.roi(&cs.tiles[index], number);
    var lower: []T = &.{};
    var scratch: [4096]i32 = undefined;
    for (component.resolutions, 0..) |*res, r| {
        const width: usize = res.x1 - res.x0;
        const height: usize = res.y1 - res.y0;
        const out = try arena.alloc(T, width * height);
        @memset(out, 0);
        for (res.bands) |*band| {
            // Which step size is this subband's (B.5, F.3.1).
            const entry: usize = if (r == 0) 0 else 3 * (r - 1) + band.kind;
            var exponent: i32 = undefined;
            var mantissa: u16 = 0;
            if (quant.style == 1) {
                // Derived from the first (equation E-5).
                exponent = @as(i32, quant.steps[0] >> 11) - style.levels + band.level;
                mantissa = quant.steps[0] & 0x7FF;
            } else {
                if (entry >= quant.steps.len) return error.BadData;
                const step = quant.steps[entry];
                if (quant.style == 0) {
                    exponent = step >> 3;
                } else {
                    exponent = step >> 11;
                    mantissa = step & 0x7FF;
                }
            }
            const magnitude_planes = @as(i32, quant.guard) + exponent - 1;
            // Equations E-3 and E-4.
            const gain: i32 = if (band.kind == 0) 0 else if (band.kind == 3) 2 else 1;
            const range: i32 = @as(i32, cs.components[number].precision) + gain;
            const delta: f32 = std.math.ldexp(1.0 + @as(f32, @floatFromInt(mantissa)) / 2048.0, range - exponent);

            // Where the band's samples fall among the resolution's: the lowest
            // is the resolution itself, the others every second one (F.3.3).
            const step: usize = if (r == 0) 1 else 2;
            const high_x: usize = band.kind & 1;
            const high_y: usize = band.kind >> 1;
            for (band.parts) |*part| for (part.blocks) |*b| {
                const w: usize = b.x1 - b.x0;
                const h: usize = b.y1 - b.y0;
                if (b.passes == 0) continue;
                const planes = magnitude_planes + roi - b.zero_planes;
                if (planes < 0) {
                    sound.* = false;
                    continue;
                }
                const decoded = scratch[0 .. w * h];
                if (!try block_coder.decode(gpa, b, band.kind, style.block, @intCast(planes), decoded)) sound.* = false;
                for (0..h) |y| {
                    const v = (b.y0 + y) * step + high_y - res.y0;
                    for (0..w) |x| {
                        const u = (b.x0 + x) * step + high_x - res.x0;
                        var twice = decoded[y * w + x];
                        // The region of interest was shifted up (H.1).
                        if (roi > 0 and roi < 31 and @abs(twice) >> 1 >= @as(u32, 1) << @intCast(roi)) {
                            twice = @divTrunc(twice, @as(i32, 1) << @intCast(roi));
                        }
                        out[v * width + u] = if (T == i32)
                            @divTrunc(twice, 2)
                        else
                            @as(f32, @floatFromInt(twice)) * 0.5 * delta;
                    }
                }
            };
        }
        if (r > 0) {
            // The even-even places are the resolution below.
            const x0 = (res.x0 + 1) / 2;
            const y0 = (res.y0 + 1) / 2;
            const below = component.resolutions[r - 1];
            const lower_width: usize = below.x1 - below.x0;
            std.debug.assert(below.x0 == x0 and below.y0 == y0);
            for (0..below.y1 - below.y0) |y| for (0..lower_width) |x| {
                out[((y0 + y) * 2 - res.y0) * width + (x0 + x) * 2 - res.x0] = lower[y * lower_width + x];
            };
            try synthesize(T, gpa, out, width, height, res.x0, res.y0);
        }
        lower = out;
    }
    return lower;
}

/// The widest margin the filters reach past a line's ends.
const margin = 4;

/// 2D_SR (F.3.2): every row, then every column.
fn synthesize(comptime T: type, gpa: Allocator, data: []T, width: usize, height: usize, x0: u32, y0: u32) Error!void {
    if (width == 0 or height == 0) return;
    const line = try gpa.alloc(T, @max(width, height) + 2 * margin + 4);
    defer gpa.free(line);
    for (0..height) |y| filter(T, data[y * width ..].ptr, 1, width, x0 & 1, line);
    for (0..width) |x| filter(T, data[x..].ptr, width, height, y0 & 1, line);
}

/// 1D_SR (F.3.6) in place on `length` values `stride` apart, the first of them
/// of the parity `odd`.
fn filter(comptime T: type, data: [*]T, stride: usize, length: usize, odd: u32, line: []T) void {
    if (length == 1) {
        if (odd == 1) data[0] = if (T == i32) @divTrunc(data[0], 2) else data[0] / 2;
        return;
    }
    // `line` holds the signal from `margin`, so that even places are even.
    const first: usize = margin + odd;
    const last = first + length - 1;
    const period: isize = @intCast(2 * (length - 1));
    // Periodic symmetric extension (equation F-4).
    const used = last + margin + 2;
    for (line[0..used], 0..) |*to, i| {
        const m: usize = @intCast(@mod(@as(isize, @intCast(i)) - @as(isize, @intCast(first)), period));
        to.* = data[@min(m, @as(usize, @intCast(period)) - m) * stride];
    }
    // The last even place a step writes.
    const end = margin + ((odd + length) & ~@as(usize, 1));
    var k: usize = undefined;
    if (T == i32) {
        // Equations F-5 and F-6.
        k = margin;
        while (k <= end) : (k += 2) line[k] -|= (line[k - 1] +| line[k + 1] +| 2) >> 2;
        k = margin + 1;
        while (k < end) : (k += 2) line[k] +|= (line[k - 1] +| line[k + 1]) >> 1;
    } else {
        // Equation F-7 and table F.4.
        const alpha: f32 = -1.586134342059924;
        const beta: f32 = -0.052980118572961;
        const gamma: f32 = 0.882911075530934;
        const delta: f32 = 0.443506852043971;
        const scale: f32 = 1.230174104914001;
        k = margin - 2;
        while (k <= end + 2) : (k += 2) line[k] *= scale;
        k = margin - 3;
        while (k <= end + 3) : (k += 2) line[k] /= scale;
        k = margin - 2;
        while (k <= end + 2) : (k += 2) line[k] -= delta * (line[k - 1] + line[k + 1]);
        k = margin - 1;
        while (k <= end + 1) : (k += 2) line[k] -= gamma * (line[k - 1] + line[k + 1]);
        k = margin;
        while (k <= end) : (k += 2) line[k] -= beta * (line[k - 1] + line[k + 1]);
        k = margin + 1;
        while (k < end) : (k += 2) line[k] -= alpha * (line[k - 1] + line[k + 1]);
    }
    for (0..length) |i| data[i * stride] = line[first + i];
}
