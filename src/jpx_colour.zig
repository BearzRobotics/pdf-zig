// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! From the planes of a JPEG 2000 image to the 8-bit channels a PDF image is
//! made of (decision 0029, step E): the palette and component mapping of the
//! JP2 file, which channels are colour and which opacity (`cdef`), subsampled
//! components brought to the size of the image, and 8 bits from any depth.

const std = @import("std");
const Allocator = std.mem.Allocator;
const jpx = @import("jpx.zig");
const Error = jpx.Error;

/// What the PDF image dictionary says of the colour, if it says anything.
pub const Want = struct {
    /// The number of components of its `/ColorSpace`.
    colours: ?u8 = null,
    /// The space is `Indexed`: the samples are indices, and are not scaled.
    indexed: bool = false,
};

pub const Samples = struct {
    width: u32,
    height: u32,
    /// 1 (grey), 3 (RGB) or 4 (CMYK), or what the dictionary asked for.
    colours: u8,
    /// Interleaved, `colours` to a pixel.
    data: []u8,
    /// The opacity channel, if the file has one.
    alpha: ?[]u8 = null,
    /// The colours are already multiplied by the opacity.
    premultiplied: bool = false,
    /// Part of the data was missing or damaged.
    truncated: bool,
};

/// Where a channel's values come from.
const Source = struct {
    plane: *const jpx.Plane,
    /// A column of the palette, if the channel goes through it.
    column: ?u8 = null,
};

/// The number of colour channels the file's colour specification means.
fn coloursOf(colour: ?jpx.Colour) ?u8 {
    const c = colour orelse return null;
    switch (c) {
        .enumerated => |e| return switch (e) {
            16, 18 => 3,
            17 => 1,
            12 => 4,
            else => null,
        },
        .icc => |profile| {
            // The profile's colour space signature (ICC.1, table 17).
            if (profile.len < 20) return null;
            const sig = profile[16..20];
            if (std.mem.eql(u8, sig, "GRAY")) return 1;
            if (std.mem.eql(u8, sig, "RGB ")) return 3;
            if (std.mem.eql(u8, sig, "CMYK")) return 4;
            return null;
        },
    }
}

/// `v` of `precision` bits as 8 bits.
fn to8(v: u32, precision: u8) u8 {
    if (precision == 8) return @intCast(@min(v, 255));
    const most = (@as(u32, 1) << @intCast(precision)) - 1;
    return @intCast((@min(v, most) * 255 + most / 2) / most);
}

/// The 8-bit values of one channel, as large as the image.
fn channel(arena: Allocator, file: jpx.File, source: Source, width: u32, height: u32, scale: bool) Error![]u8 {
    const out = try arena.alloc(u8, @as(usize, width) * height);
    const plane = source.plane;
    if (plane.width == 0 or plane.height == 0) {
        @memset(out, 0);
        return out;
    }
    for (0..height) |y| {
        const iy = y * plane.height / height;
        for (0..width) |x| {
            const ix = x * plane.width / width;
            var v: u32 = plane.samples[iy * plane.width + ix];
            var precision = plane.precision;
            if (source.column) |column| {
                const palette = file.palette.?;
                const row = @min(v, @as(u32, palette.entries) - 1);
                const depth = palette.depths[column];
                precision = (depth & 0x7F) + 1;
                const raw = palette.values[row * palette.columns + column];
                // A signed value is put up by half the range, as the planes are.
                const half: i64 = if (depth & 0x80 != 0) @as(i64, 1) << @intCast(precision - 1) else 0;
                v = @intCast(std.math.clamp(@as(i64, raw) + half, 0, (@as(i64, 1) << @intCast(precision)) - 1));
            }
            out[y * width + x] = if (scale) to8(v, precision) else @intCast(@min(v, 255));
        }
    }
    return out;
}

/// The channels of a decoded image, as a PDF image uses them. `Unsupported` if
/// the file does not have what `want` asks for.
pub fn samples(arena: Allocator, file: jpx.File, image: jpx.Image, want: Want) Error!Samples {
    if (image.planes.len == 0 or image.width == 0 or image.height == 0) return error.BadData;
    // The channels: the components, or what the palette makes of them.
    var sources: std.ArrayList(Source) = .empty;
    if (file.mapping.len > 0) {
        for (file.mapping) |m| {
            if (m.component >= image.planes.len) return error.BadData;
            if (m.palette) {
                const palette = file.palette orelse return error.BadData;
                if (m.column >= palette.columns) return error.BadData;
                try sources.append(arena, .{ .plane = &image.planes[m.component], .column = m.column });
            } else try sources.append(arena, .{ .plane = &image.planes[m.component] });
        }
    } else for (image.planes) |*plane| try sources.append(arena, .{ .plane = plane });

    // Which are colour, in the order of the colours, and which opacity.
    var colour_channels: [4]?usize = @splat(null);
    var alpha_channel: ?usize = null;
    var premultiplied = false;
    var defined: u8 = 0;
    for (file.channels) |d| {
        if (d.channel >= sources.items.len) continue;
        if (d.kind == 0 and d.colour >= 1 and d.colour <= 4) {
            colour_channels[d.colour - 1] = d.channel;
        } else if ((d.kind == 1 or d.kind == 2) and d.colour == 0 and alpha_channel == null) {
            alpha_channel = d.channel;
            premultiplied = d.kind == 2;
        }
    }
    for (colour_channels) |c| {
        if (c == null) break;
        defined += 1;
    }

    const hint = coloursOf(file.colour);
    const colours: u8 = if (want.colours) |n| n else if (hint) |n| (if (defined == 0 or n <= defined) n else defined) else if (defined > 0) defined else switch (sources.items.len) {
        1, 3, 4 => @intCast(sources.items.len),
        else => return error.Unsupported,
    };
    if (colours == 0 or colours > 4) return error.Unsupported;
    if (defined == 0) {
        // No definitions: the channels are the colours, in order.
        if (colours > sources.items.len) return error.Unsupported;
        for (0..colours) |i| colour_channels[i] = i;
    } else if (colours > defined) return error.Unsupported;

    const width = image.width;
    const height = image.height;
    const pixels = @as(usize, width) * height;
    const data = try arena.alloc(u8, pixels * colours);
    for (0..colours) |c| {
        const values = try channel(arena, file, sources.items[colour_channels[c].?], width, height, !want.indexed);
        for (values, 0..) |v, i| data[i * colours + c] = v;
    }

    // Without a colour space of the dictionary's, sYCC means to be read as RGB.
    if (want.colours == null and colours == 3 and file.colour != null and file.colour.? == .enumerated and file.colour.?.enumerated == 18) {
        var i: usize = 0;
        while (i < data.len) : (i += 3) {
            const y: f32 = @floatFromInt(data[i]);
            const cb: f32 = @as(f32, @floatFromInt(data[i + 1])) - 128;
            const cr: f32 = @as(f32, @floatFromInt(data[i + 2])) - 128;
            data[i] = clamp8(y + 1.402 * cr);
            data[i + 1] = clamp8(y - 0.344136 * cb - 0.714136 * cr);
            data[i + 2] = clamp8(y + 1.772 * cb);
        }
    }

    var alpha: ?[]u8 = null;
    if (alpha_channel) |a| alpha = try channel(arena, file, sources.items[a], width, height, true);
    return .{
        .width = width,
        .height = height,
        .colours = colours,
        .data = data,
        .alpha = alpha,
        .premultiplied = premultiplied,
        .truncated = image.truncated,
    };
}

fn clamp8(v: f32) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}
