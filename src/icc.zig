// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! ICC colour profiles (ICC.1:2022, and version 2), from a profile's device
//! colours to sRGB, and the calibrated spaces of PDF written the same way
//! (decision 0022).
//!
//! Read are gray and three-component curve-and-matrix profiles and the table
//! types `mft1`, `mft2` and `mAB`, with a connection space of XYZ or Lab. The
//! conversion is media-relative: the white of the source becomes the white of
//! the screen. With **black point compensation** the darkest colour of the
//! source becomes the screen's black too, except for the absolute intent, which
//! is otherwise treated as relative.
//!
//! **The bytes are untrusted.** Every offset and size is checked against the
//! data here, in all build modes. A `Profile` holds slices of the data it was
//! read from, which must outlive it.

const std = @import("std");
const color = @import("color.zig");

pub const Error = error{BadProfile};

/// The rendering intents of ISO 32000-1 8.6.5.8.
pub const Intent = enum {
    perceptual,
    relative,
    saturation,
    absolute,

    /// The intent of a PDF name; an unknown one is `RelativeColorimetric`.
    pub fn fromName(name: []const u8) Intent {
        const eq = std.mem.eql;
        if (eq(u8, name, "Perceptual")) return .perceptual;
        if (eq(u8, name, "Saturation")) return .saturation;
        if (eq(u8, name, "AbsoluteColorimetric")) return .absolute;
        return .relative;
    }

    fn table(self: Intent) usize {
        return switch (self) {
            .perceptual => 0,
            .relative, .absolute => 1,
            .saturation => 2,
        };
    }
};

/// What the device colours of a profile are.
pub const Data = enum {
    gray,
    rgb,
    cmyk,
    lab,

    pub fn channels(self: Data) u8 {
        return switch (self) {
            .gray => 1,
            .rgb, .lab => 3,
            .cmyk => 4,
        };
    }
};

/// A function of one variable from 0..1 to 0..1.
pub const Curve = union(enum) {
    identity,
    gamma: f64,
    /// Samples of 16 bits, big endian, evenly spaced. At least two.
    wide: []const u8,
    /// Samples of 8 bits. At least two.
    narrow: []const u8,
    /// `parametricCurveType`: the parameters g a b c d e f.
    para: struct { kind: u8, p: [7]f64 },

    pub fn eval(self: Curve, input: f64) f64 {
        const x = unit(input);
        return switch (self) {
            .identity => x,
            .gamma => |g| unit(std.math.pow(f64, x, g)),
            .wide => |d| sample(x, d.len / 2, d, true),
            .narrow => |d| sample(x, d.len, d, false),
            .para => |c| {
                const g, const a, const b, const cc, const d, const e, const f = c.p;
                const power = std.math.pow(f64, @max(a * x + b, 0), g);
                return unit(switch (c.kind) {
                    0 => std.math.pow(f64, x, g),
                    1 => if (a * x + b >= 0) power else 0,
                    2 => if (a * x + b >= 0) power + cc else cc,
                    3 => if (x >= d) power else cc * x,
                    else => if (x >= d) power + e else cc * x + f,
                });
            },
        };
    }

    fn sample(x: f64, n: usize, data: []const u8, wide: bool) f64 {
        const at = x * @as(f64, @floatFromInt(n - 1));
        const i: usize = @min(@as(usize, @intFromFloat(at)), n - 2);
        const t = at - @as(f64, @floatFromInt(i));
        return number(data, i, wide) * (1 - t) + number(data, i + 1, wide) * t;
    }
};

/// Entry `i` of a table of samples, as 0..1.
fn number(data: []const u8, i: usize, wide: bool) f64 {
    if (!wide) return @as(f64, @floatFromInt(data[i])) / 255;
    return @as(f64, @floatFromInt(std.mem.readInt(u16, data[2 * i ..][0..2], .big))) / 65535;
}

/// Into 0..1; what is not a number becomes 0.
fn unit(x: f64) f64 {
    if (!(x > 0)) return 0;
    return @min(x, 1);
}

/// How the outputs of a table stand for the connection space.
const Encoding = enum {
    /// `u1Fixed15Number`.
    xyz,
    /// PCSLAB of 8 bits, and of 16 bits since version 4.
    lab,
    /// The 16-bit PCSLAB of `mft2` (tables 42 and 43).
    lab_legacy,
};

const Clut = struct {
    /// Points along each input.
    grid: [4]u8,
    data: []const u8,
    wide: bool,
    /// Values at each point: 3, or 4 for a table that leads to inks.
    outputs: u8 = 3,
};

/// A table transform: input curves, grid, `M` curves, matrix, output curves.
const Table = struct {
    in: [4]Curve = @splat(.identity),
    clut: ?Clut = null,
    mid: [3]Curve = @splat(.identity),
    matrix: ?[12]f64 = null,
    out: [4]Curve = @splat(.identity),
    encoding: Encoding,

    /// The first `clut.outputs` of the result count, three without a grid.
    fn eval(self: *const Table, input: []const f64, n: usize) [4]f64 {
        var in: [4]f64 = @splat(0);
        for (0..n) |i| in[i] = self.in[i].eval(if (i < input.len) input[i] else 0);
        var v = in;
        if (self.clut) |c| v = interpolate(c, in[0..n]);
        for (v[0..3], self.mid) |*x, c| x.* = c.eval(x.*);
        if (self.matrix) |m| apply(m, v[0..3]);
        for (&v, 0..) |*x, i| x.* = self.out[i].eval(x.*);
        return v;
    }

    /// Multilinear, the first input varying least rapidly (10.10).
    fn interpolate(c: Clut, in: []const f64) [4]f64 {
        var base: [4]usize = @splat(0);
        var part: [4]f64 = @splat(0);
        var stride: [4]usize = @splat(0);
        var step: usize = c.outputs;
        var d = in.len;
        while (d > 0) {
            d -= 1;
            const points: usize = c.grid[d];
            const at = unit(in[d]) * @as(f64, @floatFromInt(points - 1));
            base[d] = @min(@as(usize, @intFromFloat(at)), points - 2);
            part[d] = at - @as(f64, @floatFromInt(base[d]));
            stride[d] = step;
            step *= points;
        }
        var out: [4]f64 = @splat(0);
        for (0..@as(usize, 1) << @intCast(in.len)) |corner| {
            var weight: f64 = 1;
            var index: usize = 0;
            for (0..in.len) |k| {
                const high = (corner >> @intCast(k)) & 1 == 1;
                weight *= if (high) part[k] else 1 - part[k];
                index += (base[k] + @intFromBool(high)) * stride[k];
            }
            if (weight == 0) continue;
            for (out[0..c.outputs], 0..) |*o, j| o.* += weight * number(c.data, index + j, c.wide);
        }
        return out;
    }
};

/// A matrix of three by three, by rows, and then three offsets.
fn apply(m: [12]f64, v: *[3]f64) void {
    const was = v.*;
    for (v, 0..) |*x, i| x.* = unit(m[3 * i] * was[0] + m[3 * i + 1] * was[1] + m[3 * i + 2] * was[2] + m[9 + i]);
}

pub const Pipeline = union(enum) {
    /// One curve to the luminance, or to L* when `lab`.
    gray: struct { curve: Curve, lab: bool = false },
    /// A curve for each component, then a matrix to XYZ (D50), by rows.
    matrix: struct { curves: [3]Curve, m: [9]f64 },
    table: Table,
};

pub const Profile = struct {
    data: Data,
    /// For the perceptual, media-relative and saturation intents. At least one
    /// is there.
    intents: [3]?Pipeline = @splat(null),
    /// The luminance of the darkest colour for each of `intents`.
    black: [3]f64 = @splat(0),

    /// `input` is in 0..1 for each component; for Lab data, as PCSLAB encodes it.
    pub fn toRgb(self: *const Profile, intent: Intent, input: []const f64) color.Rgb {
        // The table of the intent, else the first of the profile (9.2).
        var at = intent.table();
        if (self.intents[at] == null) at = if (self.intents[0] != null) 0 else if (self.intents[1] != null) 1 else 2;
        const p: *const Pipeline = if (self.intents[at]) |*p| p else return .black;
        var xyz = self.connection(p, input);
        const black = self.black[at];
        if (black > 0 and intent != .absolute) {
            for (&xyz, d50) |*v, white| v.* = (v.* - white * black) / (1 - black);
        }
        return fromXyz(xyz);
    }

    /// Finds the black point of each of `intents`. `inks` is what a printer's
    /// profile prints for black, if it says.
    fn findBlack(self: *Profile, version4: bool, inks: ?[4]f64) void {
        const darkest: []const f64 = if (inks) |*i| i else switch (self.data) {
            .gray => &.{0},
            .rgb => &.{ 0, 0, 0 },
            .cmyk => &.{ 1, 1, 1, 1 },
            .lab => &.{ 0, 128.0 / 255.0, 128.0 / 255.0 },
        };
        for (&self.intents, &self.black, 0..) |*p, *black, i| {
            if (p.*) |*pipeline| {
                // Version 4 fixes the black of its perceptual and saturation
                // tables (ICC.1 6.3.4.3).
                if (version4 and i != 1 and pipeline.* == .table) {
                    black.* = 0.0034731;
                    continue;
                }
                // A black lighter than L* 50 is no black: such a profile is odd.
                const y = self.connection(pipeline, darkest)[1];
                black.* = if (y > 0 and y < labToXyz(50, 0, 0)[1]) y else 0;
            }
        }
    }

    /// The colour in the connection space, XYZ relative to D50.
    fn connection(self: *const Profile, p: *const Pipeline, input: []const f64) [3]f64 {
        switch (p.*) {
            .gray => |g| {
                const y = g.curve.eval(if (input.len > 0) input[0] else 0);
                const lum = if (g.lab) labToXyz(y * 100, 0, 0)[1] else y;
                return .{ d50[0] * lum, lum, d50[2] * lum };
            },
            .matrix => |m| {
                var v: [3]f64 = undefined;
                for (&v, 0..) |*x, i| x.* = m.curves[i].eval(if (i < input.len) input[i] else 0);
                var xyz: [3]f64 = undefined;
                for (&xyz, 0..) |*x, i| x.* = m.m[3 * i] * v[0] + m.m[3 * i + 1] * v[1] + m.m[3 * i + 2] * v[2];
                return xyz;
            },
            .table => |*t| {
                const v = t.eval(input, self.data.channels());
                return switch (t.encoding) {
                    .xyz => .{ v[0] * 65535 / 32768, v[1] * 65535 / 32768, v[2] * 65535 / 32768 },
                    .lab => labToXyz(v[0] * 100, v[1] * 255 - 128, v[2] * 255 - 128),
                    .lab_legacy => labToXyz(v[0] * 65535 * 100 / 65280, v[1] * 65535 / 256 - 128, v[2] * 65535 / 256 - 128),
                };
            },
        }
    }
};

/// The white of the profile connection space.
pub const d50 = [3]f64{ 0.9642, 1.0, 0.8249 };

fn labToXyz(l: f64, a: f64, b: f64) [3]f64 {
    const fy = (l + 16) / 116;
    const f = struct {
        fn inverse(t: f64) f64 {
            return if (t >= 6.0 / 29.0) t * t * t else 108.0 / 841.0 * (t - 4.0 / 29.0);
        }
    };
    return .{ d50[0] * f.inverse(fy + a / 500), f.inverse(fy), d50[2] * f.inverse(fy - b / 200) };
}

/// XYZ relative to D50 to sRGB (IEC 61966-2-1, adapted to D50 by Bradford's
/// method).
fn fromXyz(c: [3]f64) color.Rgb {
    const r = 3.1338561 * c[0] - 1.6168667 * c[1] - 0.4906146 * c[2];
    const g = -0.9787684 * c[0] + 1.9161415 * c[1] + 0.0334540 * c[2];
    const b = 0.0719453 * c[0] - 0.2289914 * c[1] + 1.4052427 * c[2];
    return .{ .r = encode(r), .g = encode(g), .b = encode(b) };
}

fn encode(linear: f64) f32 {
    const v = unit(linear);
    return @floatCast(unit(if (v <= 0.0031308) 12.92 * v else 1.055 * std.math.pow(f64, v, 1.0 / 2.4) - 0.055));
}

// Reading.

const Bytes = struct {
    d: []const u8,

    fn slice(self: Bytes, offset: usize, len: usize) Error![]const u8 {
        if (offset > self.d.len or len > self.d.len - offset) return error.BadProfile;
        return self.d[offset..][0..len];
    }

    fn int(self: Bytes, comptime T: type, offset: usize) Error!T {
        return std.mem.readInt(T, (try self.slice(offset, @divExact(@bitSizeOf(T), 8)))[0..@divExact(@bitSizeOf(T), 8)], .big);
    }

    /// `s15Fixed16Number`.
    fn fixed(self: Bytes, offset: usize) Error!f64 {
        return @as(f64, @floatFromInt(try self.int(i32, offset))) / 65536;
    }

    fn is(self: Bytes, offset: usize, signature: *const [4]u8) bool {
        const s = self.slice(offset, 4) catch return false;
        return std.mem.eql(u8, s, signature);
    }
};

/// The most tags a profile is searched through.
const max_tags = 1024;

fn tag(b: Bytes, signature: *const [4]u8) Error!?Bytes {
    const count = try b.int(u32, 128);
    if (count > max_tags) return error.BadProfile;
    for (0..count) |i| {
        const at = 132 + 12 * i;
        if (!b.is(at, signature)) continue;
        return .{ .d = try b.slice(try b.int(u32, at + 4), try b.int(u32, at + 8)) };
    }
    return null;
}

/// A `curveType` or `parametricCurveType` at `offset`, and the bytes it takes.
fn curve(b: Bytes, offset: usize) Error!struct { Curve, usize } {
    if (b.is(offset, "curv")) {
        const n: usize = try b.int(u32, offset + 8);
        if (n > b.d.len / 2) return error.BadProfile;
        const data = try b.slice(offset + 12, 2 * n);
        const c: Curve = switch (n) {
            0 => .identity,
            1 => .{ .gamma = @as(f64, @floatFromInt(std.mem.readInt(u16, data[0..2], .big))) / 256 },
            else => .{ .wide = data },
        };
        return .{ c, 12 + 2 * n };
    }
    if (b.is(offset, "para")) {
        const kind = try b.int(u16, offset + 8);
        if (kind > 4) return error.BadProfile;
        const counts = [5]usize{ 1, 3, 4, 5, 7 };
        var p: [7]f64 = @splat(0);
        for (0..counts[kind]) |i| p[i] = try b.fixed(offset + 12 + 4 * i);
        return .{ .{ .para = .{ .kind = @intCast(kind), .p = p } }, 12 + 4 * counts[kind] };
    }
    return error.BadProfile;
}

/// `n` curves one after another, each starting on 4 bytes (10.12.2).
fn curves(b: Bytes, offset: usize, out: []Curve) Error!void {
    var at = offset;
    for (out) |*c| {
        const read = try curve(b, at);
        c.* = read[0];
        at += std.mem.alignForward(usize, read[1], 4);
    }
}

fn gridSize(grid: []const u8, outputs: u8) Error!usize {
    var points: usize = 1;
    for (grid) |g| {
        if (g < 2) return error.BadProfile;
        points = std.math.mul(usize, points, g) catch return error.BadProfile;
    }
    return std.math.mul(usize, points, outputs) catch error.BadProfile;
}

/// `lut8Type` and `lut16Type` (10.10, 10.11).
fn multiFunction(b: Bytes, n: u8, outputs: u8, lab: bool) Error!Table {
    const wide = b.is(0, "mft2");
    if (try b.int(u8, 8) != n or try b.int(u8, 9) != outputs) return error.BadProfile;
    // An 8-bit XYZ has no definition (10.11).
    if (!wide and !lab) return error.BadProfile;
    var grid: [4]u8 = @splat(0);
    @memset(grid[0..n], try b.int(u8, 10));
    const in_entries: usize = if (wide) try b.int(u16, 48) else 256;
    const out_entries: usize = if (wide) try b.int(u16, 50) else 256;
    if (in_entries < 2 or out_entries < 2) return error.BadProfile;
    const size: usize = if (wide) 2 else 1;
    var at: usize = if (wide) 52 else 48;
    var t: Table = .{ .encoding = if (!lab) .xyz else if (wide) .lab_legacy else .lab };
    for (0..n) |i| {
        const d = try b.slice(at, in_entries * size);
        t.in[i] = if (wide) .{ .wide = d } else .{ .narrow = d };
        at += d.len;
    }
    const clut = try b.slice(at, std.math.mul(usize, try gridSize(grid[0..n], outputs), size) catch return error.BadProfile);
    t.clut = .{ .grid = grid, .data = clut, .wide = wide, .outputs = outputs };
    at += clut.len;
    for (0..outputs) |i| {
        const d = try b.slice(at, out_entries * size);
        t.out[i] = if (wide) .{ .wide = d } else .{ .narrow = d };
        at += d.len;
    }
    return t;
}

/// `lutAToBType` (10.12).
fn aToB(b: Bytes, data: Data, lab: bool) Error!Table {
    const n: usize = data.channels();
    if (try b.int(u8, 8) != n or try b.int(u8, 9) != 3) return error.BadProfile;
    const out_at = try b.int(u32, 12);
    const matrix_at = try b.int(u32, 16);
    const mid_at = try b.int(u32, 20);
    const clut_at = try b.int(u32, 24);
    const in_at = try b.int(u32, 28);
    var t: Table = .{ .encoding = if (lab) .lab else .xyz };
    // Required; an offset of 0 finds no curve there.
    try curves(b, out_at, t.out[0..3]);
    if (mid_at != 0) try curves(b, mid_at, &t.mid);
    if (matrix_at != 0) t.matrix = try readMatrix(b, matrix_at);
    if (clut_at != 0) {
        if (in_at != 0) try curves(b, in_at, t.in[0..n]);
        t.clut = try readClut(b, clut_at, n, 3);
    } else if (n != 3) {
        // Fewer or more inputs than outputs need the grid (10.12.3).
        return error.BadProfile;
    }
    return t;
}

fn readMatrix(b: Bytes, offset: usize) Error![12]f64 {
    var m: [12]f64 = undefined;
    for (&m, 0..) |*x, i| x.* = try b.fixed(offset + 4 * i);
    return m;
}

/// The grid of an `mAB ` or `mBA ` tag (10.12.3).
fn readClut(b: Bytes, offset: usize, n: usize, outputs: u8) Error!Clut {
    var grid: [4]u8 = @splat(0);
    @memcpy(grid[0..n], try b.slice(offset, n));
    const precision = try b.int(u8, offset + 16);
    if (precision != 1 and precision != 2) return error.BadProfile;
    const len = std.math.mul(usize, try gridSize(grid[0..n], outputs), precision) catch return error.BadProfile;
    return .{ .grid = grid, .data = try b.slice(offset + 20, len), .wide = precision == 2, .outputs = outputs };
}

/// The inks a printer's profile gives for black, from its perceptual table
/// from the connection space (`B2A0`), as black point compensation asks
/// (ISO 18619).
fn blackInks(b: Bytes, lab: bool) Error!?[4]f64 {
    const t = try tag(b, "B2A0") orelse return null;
    // L* 0, a* 0, b* 0, or X, Y and Z of 0, as the table encodes them.
    const neutral: f64 = if (!lab) 0 else if (t.is(0, "mft2")) 32768.0 / 65535.0 else 128.0 / 255.0;
    var v: [3]f64 = .{ 0, neutral, neutral };
    if (t.is(0, "mft1") or t.is(0, "mft2")) return (try multiFunction(t, 3, 4, lab)).eval(&v, 3);
    // `lutBToAType`: B curves, matrix, M curves, grid, A curves (10.13).
    if (!t.is(0, "mBA ") or try t.int(u8, 8) != 3 or try t.int(u8, 9) != 4) return error.BadProfile;
    var first: [3]Curve = undefined;
    try curves(t, try t.int(u32, 12), &first);
    for (&v, first) |*x, c| x.* = c.eval(x.*);
    const matrix_at = try t.int(u32, 16);
    if (matrix_at != 0) apply(try readMatrix(t, matrix_at), &v);
    const mid_at = try t.int(u32, 20);
    if (mid_at != 0) {
        var mid: [3]Curve = undefined;
        try curves(t, mid_at, &mid);
        for (&v, mid) |*x, c| x.* = c.eval(x.*);
    }
    var out = Table.interpolate(try readClut(t, try t.int(u32, 24), 3, 4), &v);
    const out_at = try t.int(u32, 28);
    if (out_at != 0) {
        var last: [4]Curve = undefined;
        try curves(t, out_at, &last);
        for (&out, last) |*x, c| x.* = c.eval(x.*);
    }
    return out;
}

fn xyzTag(b: Bytes, signature: *const [4]u8) Error!?[3]f64 {
    const t = try tag(b, signature) orelse return null;
    if (!t.is(0, "XYZ ")) return error.BadProfile;
    return .{ try t.fixed(8), try t.fixed(12), try t.fixed(16) };
}

pub fn parse(bytes: []const u8) Error!Profile {
    const b: Bytes = .{ .d = bytes };
    if (!b.is(36, "acsp")) return error.BadProfile;
    const data: Data = if (b.is(16, "GRAY")) .gray else if (b.is(16, "RGB ")) .rgb else if (b.is(16, "CMYK")) .cmyk else if (b.is(16, "Lab ")) .lab else return error.BadProfile;
    const lab = b.is(20, "Lab ");
    if (!lab and !b.is(20, "XYZ ")) return error.BadProfile;
    var p: Profile = .{ .data = data };
    var any = false;
    for ([_]*const [4]u8{ "A2B0", "A2B1", "A2B2" }, 0..) |signature, i| {
        const t = try tag(b, signature) orelse continue;
        p.intents[i] = .{ .table = if (t.is(0, "mft1") or t.is(0, "mft2"))
            try multiFunction(t, data.channels(), 3, lab)
        else if (t.is(0, "mAB "))
            try aToB(t, data, lab)
        else
            return error.BadProfile };
        any = true;
    }
    const version4 = bytes.len > 8 and bytes[8] >= 4;
    // Tables come before the curve-and-matrix form (9.2).
    if (any) {
        // A table that cannot be read leaves the darkest inks for the black.
        const inks = if (data == .cmyk and b.is(12, "prtr")) blackInks(b, lab) catch null else null;
        p.findBlack(version4, inks);
        return p;
    }
    switch (data) {
        .gray => {
            const t = try tag(b, "kTRC") orelse return error.BadProfile;
            p.intents[0] = .{ .gray = .{ .curve = (try curve(t, 0))[0], .lab = lab } };
        },
        .rgb => {
            if (lab) return error.BadProfile;
            var c: [3]Curve = undefined;
            var m: [9]f64 = undefined;
            for ([_]*const [4]u8{ "rTRC", "gTRC", "bTRC" }, [_]*const [4]u8{ "rXYZ", "gXYZ", "bXYZ" }, 0..) |trc, primary, i| {
                const t = try tag(b, trc) orelse return error.BadProfile;
                c[i] = (try curve(t, 0))[0];
                const column = try xyzTag(b, primary) orelse return error.BadProfile;
                for (0..3) |row| m[3 * row + i] = column[row];
            }
            p.intents[0] = .{ .matrix = .{ .curves = c, .m = m } };
        },
        .cmyk, .lab => return error.BadProfile,
    }
    p.findBlack(version4, null);
    return p;
}

/// `CalGray` (8.6.5.2): the white point drops out, since it becomes the
/// screen's white.
pub fn calGray(gamma: f64) Profile {
    return .{ .data = .gray, .intents = .{ .{ .gray = .{ .curve = .{ .gamma = gamma } } }, null, null } };
}

/// `CalRGB` (8.6.5.3). `matrix` is the `/Matrix`, by columns as written:
/// XA YA ZA XB YB ZB XC YC ZC. The white point is scaled to D50.
pub fn calRgb(white: [3]f64, gamma: [3]f64, matrix: [9]f64) Profile {
    var m: [9]f64 = undefined;
    for (0..3) |row| {
        const scale = if (white[row] > 0) d50[row] / white[row] else 1;
        for (0..3) |col| m[3 * row + col] = matrix[3 * col + row] * scale;
    }
    return .{ .data = .rgb, .intents = .{ .{ .matrix = .{ .curves = .{ .{ .gamma = gamma[0] }, .{ .gamma = gamma[1] }, .{ .gamma = gamma[2] } }, .m = m } }, null, null } };
}
