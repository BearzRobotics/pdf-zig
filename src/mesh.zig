// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Shadings of type 1 and 4 to 7 (ISO 32000-1 8.7.4.5) turned into triangles
//! with a colour at each corner (decision 0021).
//!
//! What is interpolated across a triangle is a vector of *parameters*: colour
//! components, the input `t` of the shading's function, or for type 1 the
//! point of the domain. A triangle is split while interpolating its corners'
//! RGB colours would not give the colour the parameters say.
//!
//! The data is untrusted: every attempt draws on a work budget and a triangle
//! budget, and a shading that does not fit is made coarser, then refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color = @import("color.zig");
const function = @import("function.zig");
const display = @import("display.zig");
const Point = display.Point;
const Matrix = display.Matrix;
const Rgb = display.Rgb;
const Triangle = display.Triangle;

const max_params = function.max_outputs;
/// A difference in a channel that makes a triangle be split.
const tolerance: f32 = 1.0 / 128.0;

pub const Error = Allocator.Error || error{
    /// The shading's entries or data cannot give a single triangle.
    Bad,
    /// It does not fit the budget, however coarse.
    TooBig,
};

/// How the parameters become a colour.
pub const Colorer = struct {
    space: color.Space,
    /// Empty: the parameters are colour components of `space`. One function
    /// with n outputs, or n functions with one output each, otherwise.
    functions: []const function.Function = &.{},

    fn rgb(self: Colorer, params: []const f64) Rgb {
        if (self.functions.len == 0) return self.space.toRgb(params);
        var comps: [max_params]f64 = @splat(0);
        var n: usize = 0;
        if (self.functions.len == 1) {
            n = @min(self.functions[0].nOutputs(), comps.len);
            self.functions[0].eval(params, comps[0..n]);
        } else for (self.functions) |f| {
            if (n >= comps.len) break;
            var one: [1]f64 = undefined;
            f.eval(params, &one);
            comps[n] = one[0];
            n += 1;
        }
        return self.space.toRgb(comps[0..n]);
    }
};

/// What a page may still spend on meshes.
pub const Budget = struct {
    /// Triangles that may be returned.
    triangles: usize,
    /// Triangles that may be looked at, in all attempts together.
    work: usize,
};

const Level = struct { grid_min: u32, grid_max: u32, depth: u8, domain: u32 };
const levels = [_]Level{
    .{ .grid_min = 8, .grid_max = 32, .depth = 6, .domain = 32 },
    .{ .grid_min = 4, .grid_max = 16, .depth = 3, .domain = 16 },
    .{ .grid_min = 1, .grid_max = 4, .depth = 0, .domain = 8 },
};

const Node = struct {
    p: Point,
    v: [max_params]f64 = @splat(0),
    rgb: Rgb = .black,
};

const Builder = struct {
    gpa: Allocator,
    colorer: Colorer,
    /// Number of parameters in use.
    n: usize,
    /// An `Indexed` space of the data: its indices are turned into RGB as they
    /// are read, since they cannot be interpolated (8.7.4.4.1).
    indexed: ?color.Space = null,
    /// For a function of `t`: how far apart `t` may be across a triangle.
    max_span: f64 = std.math.inf(f64),
    level: Level,
    budget: *Budget,
    limit: usize,
    out: std.ArrayList(Triangle) = .empty,

    const BuildError = Allocator.Error || error{ Bad, Over };

    fn node(self: *Builder, p: Point, v: [max_params]f64) Node {
        return .{ .p = p, .v = v, .rgb = self.colorer.rgb(v[0..self.n]) };
    }

    fn between(self: *Builder, a: Node, b: Node) Node {
        var v: [max_params]f64 = @splat(0);
        for (0..self.n) |i| v[i] = (a.v[i] + b.v[i]) / 2;
        return self.node(.{ .x = (a.p.x + b.p.x) / 2, .y = (a.p.y + b.p.y) / 2 }, v);
    }

    fn off(mid: Rgb, a: Rgb, b: Rgb) bool {
        return @abs(mid.r - (a.r + b.r) / 2) > tolerance or
            @abs(mid.g - (a.g + b.g) / 2) > tolerance or
            @abs(mid.b - (a.b + b.b) / 2) > tolerance;
    }

    fn triangle(self: *Builder, a: Node, b: Node, c: Node, depth: u8) BuildError!void {
        if (self.budget.work == 0) return error.Over;
        self.budget.work -= 1;
        if (depth < self.level.depth) {
            const ab = self.between(a, b);
            const bc = self.between(b, c);
            const ca = self.between(c, a);
            var split = off(ab.rgb, a.rgb, b.rgb) or off(bc.rgb, b.rgb, c.rgb) or off(ca.rgb, c.rgb, a.rgb);
            // A function can change and change back between the corners.
            if (!split and std.math.isFinite(self.max_span)) {
                split = @max(a.v[0], @max(b.v[0], c.v[0])) - @min(a.v[0], @min(b.v[0], c.v[0])) > self.max_span;
            }
            if (split) {
                try self.triangle(a, ab, ca, depth + 1);
                try self.triangle(ab, b, bc, depth + 1);
                try self.triangle(ca, bc, c, depth + 1);
                try self.triangle(ab, bc, ca, depth + 1);
                return;
            }
        }
        for ([_]Node{ a, b, c }) |q| if (!std.math.isFinite(q.p.x) or !std.math.isFinite(q.p.y)) return;
        if (self.out.items.len >= self.limit) return error.Over;
        try self.out.append(self.gpa, .{
            .{ .p = a.p, .color = a.rgb },
            .{ .p = b.p, .color = b.rgb },
            .{ .p = c.p, .color = c.rgb },
        });
    }
};

/// What types 4 to 7 say about their stream.
pub const Mesh = struct {
    type: u8,
    data: []const u8,
    bits_per_coordinate: u8,
    bits_per_component: u8,
    bits_per_flag: u8,
    /// `xmin xmax ymin ymax` and a pair for each parameter.
    decode: []const f64,
    /// Type 5 only.
    vertices_per_row: usize = 0,
};

pub const Domain = struct {
    /// `xmin xmax ymin ymax`.
    domain: [4]f64 = .{ 0, 1, 0, 1 },
    matrix: Matrix = .identity,
};

const Reader = struct {
    data: []const u8,
    bit: u64 = 0,

    fn take(self: *Reader, n: u8) ?u32 {
        if (self.bit + n > @as(u64, self.data.len) * 8) return null;
        var v: u64 = 0;
        for (0..n) |_| {
            const byte = self.data[@intCast(self.bit / 8)];
            v = (v << 1) | ((byte >> @intCast(7 - self.bit % 8)) & 1);
            self.bit += 1;
        }
        return @intCast(v);
    }

    /// Each vertex or patch starts on a byte.
    fn byteAlign(self: *Reader) void {
        self.bit = (self.bit + 7) / 8 * 8;
    }

    fn value(self: *Reader, bits: u8, lo: f64, hi: f64) ?f64 {
        const raw = self.take(bits) orelse return null;
        const top: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
        return lo + @as(f64, @floatFromInt(raw)) / @as(f64, @floatFromInt(top)) * (hi - lo);
    }

    fn point(self: *Reader, m: Mesh) ?Point {
        const x = self.value(m.bits_per_coordinate, m.decode[0], m.decode[1]) orelse return null;
        const y = self.value(m.bits_per_coordinate, m.decode[2], m.decode[3]) orelse return null;
        return .{ .x = x, .y = y };
    }

    fn params(self: *Reader, m: Mesh, b: *const Builder) ?[max_params]f64 {
        var v: [max_params]f64 = @splat(0);
        const n = if (b.indexed != null) 1 else b.n;
        for (0..n) |i| v[i] = self.value(m.bits_per_component, m.decode[4 + 2 * i], m.decode[5 + 2 * i]) orelse return null;
        if (b.indexed) |space| {
            const rgb = space.toRgb(v[0..1]);
            v[0..3].* = .{ rgb.r, rgb.g, rgb.b };
        }
        return v;
    }
};

fn oneOf(v: u8, set: []const u8) bool {
    return std.mem.indexOfScalar(u8, set, v) != null;
}

/// The number of parameters of each vertex, or null if the colour space
/// cannot be used.
fn paramCount(colorer: Colorer) ?usize {
    if (colorer.space == .pattern) return null;
    if (colorer.functions.len > 0) return 1;
    const n = colorer.space.components();
    if (n == 0 or n > max_params) return null;
    return n;
}

/// The triangles of a type 4 to 7 shading. The caller owns them.
pub fn fromStream(gpa: Allocator, colorer: Colorer, m: Mesh, budget: *Budget) Error![]Triangle {
    const n = paramCount(colorer) orelse return error.Bad;
    if (!oneOf(m.bits_per_coordinate, &.{ 1, 2, 4, 8, 12, 16, 24, 32 })) return error.Bad;
    if (!oneOf(m.bits_per_component, &.{ 1, 2, 4, 8, 12, 16 })) return error.Bad;
    if (m.type != 5 and !oneOf(m.bits_per_flag, &.{ 2, 4, 8 })) return error.Bad;
    if (m.type == 5 and m.vertices_per_row < 2) return error.Bad;
    if (m.decode.len < 4 + 2 * n) return error.Bad;
    for (m.decode[0 .. 4 + 2 * n]) |d| if (!std.math.isFinite(d)) return error.Bad;

    for (levels) |level| {
        var b: Builder = .{ .gpa = gpa, .colorer = colorer, .n = n, .level = level, .budget = budget, .limit = budget.triangles };
        defer b.out.deinit(gpa);
        if (colorer.functions.len == 0 and colorer.space == .indexed) {
            b.indexed = colorer.space;
            b.colorer.space = .rgb;
            b.n = 3;
        }
        if (colorer.functions.len > 0) b.max_span = @abs(m.decode[5] - m.decode[4]) / 8;
        const done = switch (m.type) {
            4 => freeForm(&b, m),
            5 => lattice(&b, m),
            6, 7 => patches(&b, m),
            else => error.Bad,
        };
        done catch |err| switch (err) {
            error.Over => continue,
            error.Bad => return error.Bad,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (b.out.items.len == 0) return error.Bad;
        budget.triangles -= b.out.items.len;
        return b.out.toOwnedSlice(gpa);
    }
    return error.TooBig;
}

fn vertex(b: *Builder, r: *Reader, m: Mesh) ?Node {
    const p = r.point(m) orelse return null;
    const v = r.params(m, b) orelse return null;
    r.byteAlign();
    return b.node(p, v);
}

/// Type 4: the edge flag of each vertex says which side it continues from.
fn freeForm(b: *Builder, m: Mesh) Builder.BuildError!void {
    var r: Reader = .{ .data = m.data };
    var last: ?[3]Node = null;
    while (true) {
        const flag = (r.take(m.bits_per_flag) orelse return) & 3;
        const first = vertex(b, &r, m) orelse return;
        var t: [3]Node = undefined;
        if (flag == 0) {
            t[0] = first;
            // The flags of the other two are read and ignored.
            for (1..3) |i| {
                _ = r.take(m.bits_per_flag) orelse return;
                t[i] = vertex(b, &r, m) orelse return;
            }
        } else {
            const prev = last orelse return;
            t = switch (flag) {
                1 => .{ prev[1], prev[2], first },
                2 => .{ prev[0], prev[2], first },
                else => return,
            };
        }
        try b.triangle(t[0], t[1], t[2], 0);
        last = t;
    }
}

/// Type 5: rows of a grid.
fn lattice(b: *Builder, m: Mesh) Builder.BuildError!void {
    // A row needs a byte for each vertex at least, so the data bounds it.
    if (m.vertices_per_row > m.data.len) return error.Bad;
    const rows = try b.gpa.alloc(Node, 2 * m.vertices_per_row);
    defer b.gpa.free(rows);
    var prev = rows[0..m.vertices_per_row];
    var next = rows[m.vertices_per_row..];
    var r: Reader = .{ .data = m.data };
    for (prev) |*q| q.* = vertex(b, &r, m) orelse return;
    while (true) {
        for (next) |*q| q.* = vertex(b, &r, m) orelse return;
        for (0..m.vertices_per_row - 1) |j| {
            try b.triangle(prev[j], prev[j + 1], next[j], 0);
            try b.triangle(prev[j + 1], next[j + 1], next[j], 0);
        }
        std.mem.swap([]Node, &prev, &next);
    }
}

/// Where the 12 boundary points of a patch, in the order of the data, lie in
/// the 4 by 4 array `[column][row]` (tables 85 and 86, figure 32).
const ring = [12][2]u2{
    .{ 0, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, 3 }, .{ 1, 3 }, .{ 2, 3 },
    .{ 3, 3 }, .{ 3, 2 }, .{ 3, 1 }, .{ 3, 0 }, .{ 2, 0 }, .{ 1, 0 },
};

const Patch = struct {
    p: [4][4]Point,
    /// Corner colours at `(u, v)` = (0,0), (0,1), (1,1), (1,0).
    c: [4][max_params]f64,
};

/// The inner points that make a tensor patch the Coons patch of its sides
/// (8.7.4.5.8). `a`..`h` are named as the formula for `p11` uses them.
fn inner(a: Point, b1: Point, b2: Point, c1: Point, c2: Point, d1: Point, d2: Point, e: Point) Point {
    return .{
        .x = (-4 * a.x + 6 * (b1.x + b2.x) - 2 * (c1.x + c2.x) + 3 * (d1.x + d2.x) - e.x) / 9,
        .y = (-4 * a.y + 6 * (b1.y + b2.y) - 2 * (c1.y + c2.y) + 3 * (d1.y + d2.y) - e.y) / 9,
    };
}

fn coons(p: *[4][4]Point) void {
    p[1][1] = inner(p[0][0], p[0][1], p[1][0], p[0][3], p[3][0], p[3][1], p[1][3], p[3][3]);
    p[1][2] = inner(p[0][3], p[0][2], p[1][3], p[0][0], p[3][3], p[3][2], p[1][0], p[3][0]);
    p[2][1] = inner(p[3][0], p[3][1], p[2][0], p[3][3], p[0][0], p[0][1], p[2][3], p[0][3]);
    p[2][2] = inner(p[3][3], p[3][2], p[2][3], p[3][0], p[0][3], p[0][2], p[2][0], p[0][0]);
}

fn bernstein(t: f64) [4]f64 {
    const s = 1 - t;
    return .{ s * s * s, 3 * t * s * s, 3 * t * t * s, t * t * t };
}

fn surface(p: [4][4]Point, u: f64, v: f64) Point {
    const bu = bernstein(u);
    const bv = bernstein(v);
    var q: Point = .{ .x = 0, .y = 0 };
    for (0..4) |i| for (0..4) |j| {
        const w = bu[i] * bv[j];
        q.x += p[i][j].x * w;
        q.y += p[i][j].y * w;
    };
    return q;
}

/// How many steps a side of the patch's grid needs: the usual bound on how far
/// a cubic is from its chords, from the second differences of its points.
fn gridSize(p: [4][4]Point, extent: f64, level: Level) u32 {
    var worst: f64 = 0;
    for (0..4) |i| for (0..2) |k| {
        const col = [3]Point{ p[i][k], p[i][k + 1], p[i][k + 2] };
        const row = [3]Point{ p[k][i], p[k + 1][i], p[k + 2][i] };
        for ([_][3]Point{ col, row }) |s| {
            worst = @max(worst, std.math.hypot(s[0].x - 2 * s[1].x + s[2].x, s[0].y - 2 * s[1].y + s[2].y));
        }
    };
    const need = @sqrt(0.75 * worst / @max(extent / 1000, 1e-9));
    if (!(need > @as(f64, @floatFromInt(level.grid_min)))) return level.grid_min;
    if (need >= @as(f64, @floatFromInt(level.grid_max))) return level.grid_max;
    return @intFromFloat(@ceil(need));
}

/// Types 6 and 7.
fn patches(b: *Builder, m: Mesh) Builder.BuildError!void {
    const extent = @max(@abs(m.decode[1] - m.decode[0]), @abs(m.decode[3] - m.decode[2]));
    var r: Reader = .{ .data = m.data };
    var last: ?Patch = null;
    while (true) {
        const flag = (r.take(m.bits_per_flag) orelse return) & 3;
        var patch: Patch = undefined;
        var first_point: usize = 0;
        var first_color: usize = 0;
        if (flag != 0) {
            const prev = last orelse return;
            // The shared side starts at the previous patch's corner `flag`.
            for (0..4) |k| {
                const from = ring[(3 * flag + k) % 12];
                patch.p[ring[k][0]][ring[k][1]] = prev.p[from[0]][from[1]];
            }
            patch.c[0] = prev.c[flag];
            patch.c[1] = prev.c[(flag + 1) % 4];
            first_point = 4;
            first_color = 2;
        }
        for (ring[first_point..]) |at| patch.p[at[0]][at[1]] = r.point(m) orelse return;
        if (m.type == 7) {
            for ([_][2]u2{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 }, .{ 2, 1 } }) |at| patch.p[at[0]][at[1]] = r.point(m) orelse return;
        } else coons(&patch.p);
        for (first_color..4) |k| patch.c[k] = r.params(m, b) orelse return;
        r.byteAlign();
        try tessellate(b, patch, gridSize(patch.p, extent, b.level));
        last = patch;
    }
}

/// Rows are emitted with `v` rising, and `u` rising in a row: where a patch
/// folds over itself the largest `v`, then `u`, is painted last (8.7.4.5.7).
fn tessellate(b: *Builder, patch: Patch, steps: u32) Builder.BuildError!void {
    var rows: [2][33]Node = undefined;
    const n: usize = @min(steps, 32);
    for (0..n + 1) |j| {
        const v = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n));
        const row = &rows[j % 2];
        for (0..n + 1) |i| {
            const u = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            var params: [max_params]f64 = @splat(0);
            for (0..b.n) |k| params[k] = (1 - u) * ((1 - v) * patch.c[0][k] + v * patch.c[1][k]) +
                u * ((1 - v) * patch.c[3][k] + v * patch.c[2][k]);
            row[i] = b.node(surface(patch.p, u, v), params);
        }
        if (j == 0) continue;
        const prev = &rows[(j + 1) % 2];
        for (0..n) |i| {
            try b.triangle(prev[i], prev[i + 1], row[i], 0);
            try b.triangle(prev[i + 1], row[i + 1], row[i], 0);
        }
    }
}

/// The triangles of a type 1 shading, in its target space. The functions take
/// the point of the domain.
pub fn fromDomain(gpa: Allocator, colorer: Colorer, d: Domain, budget: *Budget) Error![]Triangle {
    if (colorer.functions.len == 0) return error.Bad;
    for (d.domain) |x| if (!std.math.isFinite(x)) return error.Bad;
    const width = d.domain[1] - d.domain[0];
    const height = d.domain[3] - d.domain[2];
    if (!(width > 0) or !(height > 0)) return error.Bad;
    for (levels) |level| {
        var b: Builder = .{ .gpa = gpa, .colorer = colorer, .n = 2, .level = level, .budget = budget, .limit = budget.triangles };
        defer b.out.deinit(gpa);
        domainGrid(&b, d) catch |err| switch (err) {
            error.Over => continue,
            error.Bad => return error.Bad,
            error.OutOfMemory => return error.OutOfMemory,
        };
        if (b.out.items.len == 0) return error.Bad;
        // From the domain to the target space.
        for (b.out.items) |*t| for (t) |*q| {
            q.p = d.matrix.apply(q.p.x, q.p.y);
            if (!std.math.isFinite(q.p.x) or !std.math.isFinite(q.p.y)) return error.Bad;
        };
        budget.triangles -= b.out.items.len;
        return b.out.toOwnedSlice(gpa);
    }
    return error.TooBig;
}

fn domainGrid(b: *Builder, d: Domain) Builder.BuildError!void {
    const n = b.level.domain;
    var rows: [2][33]Node = undefined;
    for (0..n + 1) |j| {
        const y = d.domain[2] + (d.domain[3] - d.domain[2]) * @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n));
        const row = &rows[j % 2];
        for (0..n + 1) |i| {
            const x = d.domain[0] + (d.domain[1] - d.domain[0]) * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n));
            var params: [max_params]f64 = @splat(0);
            params[0] = x;
            params[1] = y;
            row[i] = b.node(.{ .x = x, .y = y }, params);
        }
        if (j == 0) continue;
        const prev = &rows[(j + 1) % 2];
        for (0..n) |i| {
            try b.triangle(prev[i], prev[i + 1], row[i], 0);
            try b.triangle(prev[i + 1], row[i + 1], row[i], 0);
        }
    }
}

test "the inner points give the Coons surface of the sides" {
    // S = SC + SD - SB (8.7.4.5.7) for curved sides, against the tensor patch
    // with the four inner points of 8.7.4.5.8.
    var rng = std.Random.DefaultPrng.init(21);
    const random = rng.random();
    for (0..20) |_| {
        var p: [4][4]Point = @splat(@splat(.{ .x = 0, .y = 0 }));
        for (ring) |at| p[at[0]][at[1]] = .{ .x = random.float(f64) * 100, .y = random.float(f64) * 100 };
        var q = p;
        coons(&q);
        const curve = struct {
            fn at(s: [4]Point, t: f64) Point {
                const b = bernstein(t);
                var r: Point = .{ .x = 0, .y = 0 };
                for (s, b) |c, w| {
                    r.x += c.x * w;
                    r.y += c.y * w;
                }
                return r;
            }
        }.at;
        for ([_]f64{ 0, 0.2, 0.5, 0.9, 1 }) |u| for ([_]f64{ 0, 0.3, 0.5, 0.8, 1 }) |v| {
            const c1 = curve(.{ p[0][0], p[1][0], p[2][0], p[3][0] }, u);
            const c2 = curve(.{ p[0][3], p[1][3], p[2][3], p[3][3] }, u);
            const d1 = curve(.{ p[0][0], p[0][1], p[0][2], p[0][3] }, v);
            const d2 = curve(.{ p[3][0], p[3][1], p[3][2], p[3][3] }, v);
            const sbx = (1 - v) * ((1 - u) * p[0][0].x + u * p[3][0].x) + v * ((1 - u) * p[0][3].x + u * p[3][3].x);
            const sby = (1 - v) * ((1 - u) * p[0][0].y + u * p[3][0].y) + v * ((1 - u) * p[0][3].y + u * p[3][3].y);
            const got = surface(q, u, v);
            try std.testing.expectApproxEqAbs((1 - v) * c1.x + v * c2.x + (1 - u) * d1.x + u * d2.x - sbx, got.x, 1e-9);
            try std.testing.expectApproxEqAbs((1 - v) * c1.y + v * c2.y + (1 - u) * d1.y + u * d2.y - sby, got.y, 1e-9);
        };
    }
}
