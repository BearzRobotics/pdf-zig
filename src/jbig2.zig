// SPDX-License-Identifier: LGPL-2.0-or-later
//! A JBIG2 decoder (ITU-T T.88 (08/2018)) for the embedded organisation that
//! PDF uses (T.88 D.3; ISO 32000-1 7.4.7). Decision 0009 says what is built:
//! **so far, generic regions coded arithmetically.** Anything else in a stream
//! gives `error.Unsupported`, so that the caller can use another decoder.
//!
//! **The data is hostile.** Sizes are checked before memory is asked for, and
//! the pixels decoded and combined are counted against a limit, since a few
//! bytes can ask for any number of them. Nothing here turns off safety checks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const arith = @import("jbig2_arith.zig");

pub const Error = error{
    OutOfMemory,
    /// The data breaks a rule of T.88, or is cut short.
    BadData,
    /// The data uses something that this decoder lacks.
    Unsupported,
    /// A limit of `Limits` is reached.
    TooLarge,
};

pub const Limits = struct {
    /// Pixels of the image, of the page the data describes, and of any region.
    max_pixels: u64 = 128 * 1000 * 1000,
    /// Pixels decoded and combined altogether: work, not memory.
    max_work: u64 = 512 * 1000 * 1000,
    max_segments: u32 = 1 << 16,
};

/// The image: `height` rows of `(width + 7) / 8` bytes, the first pixel in the
/// highest bit. **A 1 bit is black, as in JBIG2;** unused bits are 0.
///
/// `globals` is the `/JBIG2Globals` stream, or empty. The page that the data
/// describes is cut or filled out to `width` by `height`. Allocate from an
/// arena, or free the result with `a`.
pub fn decode(a: Allocator, globals: []const u8, data: []const u8, width: u32, height: u32, limits: Limits) Error![]u8 {
    if (width == 0 or height == 0) return error.BadData;
    if (@as(u64, width) * height > limits.max_pixels) return error.TooLarge;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var self: Decode = .{ .a = arena.allocator(), .limits = limits, .height = height };
    if (!try self.segments(globals, .globals)) _ = try self.segments(data, .image);
    const page = self.page orelse return error.BadData;

    const stride = (@as(usize, width) + 7) / 8;
    const out = try a.alloc(u8, stride * height);
    @memset(out, 0);
    for (0..height) |y| {
        for (0..width) |x| {
            const bit: u8 = if (x < page.width and y < page.height) page.at(x, y) else self.default;
            out[y * stride + x / 8] |= bit << @intCast(7 - x % 8);
        }
    }
    return out;
}

/// One byte for each pixel, 0 or 1.
pub const Bitmap = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    fn init(a: Allocator, width: u32, height: u32, fill: u1) Allocator.Error!Bitmap {
        const pixels = try a.alloc(u8, @as(usize, width) * height);
        @memset(pixels, fill);
        return .{ .width = width, .height = height, .pixels = pixels };
    }

    fn at(self: Bitmap, x: usize, y: usize) u1 {
        return @intCast(self.pixels[y * self.width + x]);
    }

    /// Pixels outside the bitmap are 0 (6.2.5.2).
    fn get(self: Bitmap, x: i64, y: i64) u1 {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return 0;
        return @intCast(self.pixels[@intCast(y * self.width + x)]);
    }
};

/// The external combination operators (7.4.1.5).
const Operator = enum(u3) { @"or", @"and", xor, xnor, replace };

/// The region segment information field (7.4.1).
const Region = struct {
    width: u32,
    height: u32,
    x: u32,
    y: u32,
    operator: Operator,

    const size = 17;

    fn read(data: []const u8) Error!Region {
        if (data.len < size) return error.BadData;
        const flags = data[16];
        // The colour extension.
        if (flags & 8 != 0) return error.Unsupported;
        if (flags & 0xF0 != 0 or flags & 7 > 4) return error.BadData;
        return .{
            .width = u32At(data, 0),
            .height = u32At(data, 4),
            .x = u32At(data, 8),
            .y = u32At(data, 12),
            .operator = @fromBackingInt(@as(u3, @intCast(flags & 7))),
        };
    }
};

fn u32At(data: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .big);
}

/// Segment types (7.3).
const Type = struct {
    const immediate_generic = 38;
    const immediate_lossless_generic = 39;
    const page_information = 48;
    const end_of_page = 49;
    const end_of_stripe = 50;
    const end_of_file = 51;
    const profiles = 52;
    const extension = 62;
};

const Header = struct {
    number: u32,
    kind: u6,
    page: u32,
    /// Null for the unknown length of 7.2.7.
    length: ?u32,
};

const Decode = struct {
    a: Allocator,
    limits: Limits,
    /// The image's height, which bounds a page of unknown height.
    height: u32,
    page: ?Bitmap = null,
    /// The page's number and default pixel.
    page_number: u32 = 0,
    default: u1 = 0,
    work: u64 = 0,
    count: u32 = 0,
    /// The numbers of the segments seen.
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn spend(self: *Decode, pixels: u64) Error!void {
        self.work = std.math.add(u64, self.work, pixels) catch return error.TooLarge;
        if (self.work > self.limits.max_work) return error.TooLarge;
    }

    const Source = enum { globals, image };

    /// Decodes the segments of one stream, and says whether an end segment
    /// was met.
    fn segments(self: *Decode, bytes: []const u8, source: Source) Error!bool {
        var at: usize = 0;
        while (at < bytes.len) {
            if (self.count >= self.limits.max_segments) return error.TooLarge;
            self.count += 1;
            const head = try self.readHeader(bytes, &at);
            // Global segments belong to no page (ISO 32000-1 7.4.7).
            if (source == .globals and head.page != 0) return error.BadData;
            if (head.page != 0 and self.page != null and head.page != self.page_number) return error.BadData;

            const rest = bytes[at..];
            const data = if (head.length) |length| data: {
                if (length > rest.len) return error.BadData;
                break :data rest[0..length];
            } else try unknownLength(head, rest);
            at += data.len;

            switch (head.kind) {
                Type.page_information => try self.pageInformation(head, data),
                Type.immediate_generic, Type.immediate_lossless_generic => try self.genericRegion(head, data),
                // PDF streams are to be without these two; end here if one is
                // there.
                Type.end_of_page, Type.end_of_file => return true,
                Type.end_of_stripe, Type.profiles => {},
                Type.extension => try extension(data),
                else => return error.Unsupported,
            }
        }
        return false;
    }

    /// A segment header (7.2).
    fn readHeader(self: *Decode, bytes: []const u8, at: *usize) Error!Header {
        const number = try take(u32, bytes, at);
        const flags = try take(u8, bytes, at);
        const first = if (at.* < bytes.len) bytes[at.*] else return error.BadData;
        var referred: u32 = first >> 5;
        if (referred == 7) {
            referred = (try take(u32, bytes, at)) & 0x1FFF_FFFF;
            // One retain bit each, and one for this segment.
            const retain = referred / 8 + 1;
            if (retain > bytes.len - at.*) return error.BadData;
            at.* += retain;
        } else {
            if (referred > 4) return error.BadData;
            at.* += 1;
        }
        const kind: u6 = @truncate(flags);
        for (0..referred) |_| {
            const other: u32 = if (number <= 256) try take(u8, bytes, at) else if (number <= 65536) try take(u16, bytes, at) else try take(u32, bytes, at);
            // Only earlier segments, which are there (7.2.5).
            if (other >= number or !self.seen.contains(other)) return error.BadData;
        }
        const page: u32 = if (flags & 0x40 != 0) try take(u32, bytes, at) else try take(u8, bytes, at);
        const length = try take(u32, bytes, at);
        if ((try self.seen.getOrPut(self.a, number)).found_existing) return error.BadData;
        // None of the types decoded may refer to another (7.3.1).
        if (referred != 0) switch (kind) {
            Type.immediate_generic, Type.immediate_lossless_generic, Type.page_information, Type.end_of_page, Type.end_of_stripe, Type.end_of_file, Type.profiles => return error.BadData,
            else => {},
        };
        return .{ .number = number, .kind = kind, .page = page, .length = if (length == 0xFFFF_FFFF) null else length };
    }

    /// The page information segment (7.4.8).
    fn pageInformation(self: *Decode, head: Header, data: []const u8) Error!void {
        if (data.len != 19 or head.page == 0 or self.page != null) return error.BadData;
        const width = u32At(data, 0);
        var height = u32At(data, 4);
        const flags = data[16];
        // A coloured page.
        if (flags & 0x80 != 0) return error.Unsupported;
        // An unknown height: the image says how much of it is wanted.
        if (height == 0xFFFF_FFFF) height = self.height;
        if (width == 0 or height == 0) return error.BadData;
        const pixels = @as(u64, width) * height;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        try self.spend(pixels);
        self.default = @truncate(flags >> 2);
        self.page_number = head.page;
        self.page = try .init(self.a, width, height, self.default);
    }

    /// A generic region segment (7.4.6).
    fn genericRegion(self: *Decode, head: Header, data: []const u8) Error!void {
        const page = self.page orelse return error.BadData;
        if (head.page == 0) return error.BadData;
        var region: Region = try .read(data);
        var at: usize = Region.size;
        const flags = try take(u8, data, &at);
        // MMR coding and the template of 12 adaptive pixels.
        if (flags & 1 != 0 or flags & 16 != 0) return error.Unsupported;
        if (flags & 0xE0 != 0) return error.BadData;
        var params: Generic = .{ .template = @truncate(flags >> 1), .typical = flags & 8 != 0 };
        const adaptive: usize = if (params.template == 0) 4 else 1;
        for (params.at[0..adaptive]) |*pixel| {
            pixel.* = .{ .x = @bitCast(try take(u8, data, &at)), .y = @bitCast(try take(u8, data, &at)) };
            if (!pixel.decodedBefore()) return error.BadData;
        }
        var coded = data[at..];
        if (head.length == null) {
            // The end marker and the number of rows that there are (7.4.6.4).
            if (coded.len < 6) return error.BadData;
            const rows = u32At(coded, coded.len - 4);
            if (rows > region.height) return error.BadData;
            region.height = rows;
            coded = coded[0 .. coded.len - 4];
        }
        // Nothing to decode, though one side may be huge.
        if (region.width == 0 or region.height == 0) return;
        const pixels = @as(u64, region.width) * region.height;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        // Fresh statistics cost time too, however small the region.
        const contexts = params.contexts();
        try self.spend(pixels + contexts);

        // Each region starts with fresh statistics.
        const states = try self.a.alloc(arith.State, contexts);
        defer self.a.free(states);
        @memset(states, 0);
        var decoder: arith.Decoder = .init(coded);
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, 0);
        defer self.a.free(bitmap.pixels);
        decodeGeneric(&decoder, states, params, bitmap);
        try self.combine(page, bitmap, region.x, region.y, region.operator);
    }

    /// Draws `source` into `target` with its top left at `x`, `y`, cutting
    /// off what is outside (8.2).
    fn combine(self: *Decode, target: Bitmap, source: Bitmap, x: u32, y: u32, operator: Operator) Error!void {
        if (x >= target.width or y >= target.height) return;
        const width = @min(source.width, target.width - x);
        const height = @min(source.height, target.height - y);
        try self.spend(@as(u64, width) * height);
        for (0..height) |row| {
            const from = source.pixels[row * source.width ..][0..width];
            const to = target.pixels[(y + row) * target.width + x ..][0..width];
            for (from, to) |s, *t| t.* = switch (operator) {
                .@"or" => t.* | s,
                .@"and" => t.* & s,
                .xor => t.* ^ s,
                .xnor => 1 ^ t.* ^ s,
                .replace => s,
            };
        }
    }
};

fn take(comptime T: type, bytes: []const u8, at: *usize) Error!T {
    const size = @divExact(@bitSizeOf(T), 8);
    if (bytes.len - at.* < size) return error.BadData;
    defer at.* += size;
    return std.mem.readInt(T, bytes[at.*..][0..size], .big);
}

/// The data of an immediate generic region whose length the header does not
/// give: it ends with a marker and four bytes of the number of rows (7.2.7).
fn unknownLength(head: Header, rest: []const u8) Error![]const u8 {
    if (head.kind != Type.immediate_generic or rest.len < 18) return error.BadData;
    const mmr = rest[17] & 1 != 0;
    const marker: []const u8 = if (mmr) "\x00\x00" else "\xff\xac";
    const end = std.mem.indexOfPos(u8, rest, 18, marker) orelse return error.BadData;
    if (rest.len - end < 6) return error.BadData;
    return rest[0 .. end + 6];
}

/// An extension segment (7.4.14): comments and the like are passed over, but
/// not one that a decoder must understand.
fn extension(data: []const u8) Error!void {
    if (data.len < 4) return error.BadData;
    // The "necessary" bit of the extension type.
    if (u32At(data, 0) & 0x8000_0000 != 0) return error.Unsupported;
}

/// The parameters of the generic region decoding procedure (6.2.2).
const Generic = struct {
    template: u2,
    typical: bool,
    /// The adaptive pixels, A1 to A4; templates 1 to 3 have only A1.
    at: [4]Pixel = @splat(.{ .x = 0, .y = 0 }),

    const Pixel = struct {
        x: i8,
        y: i8,

        /// Whether it lies where pixels are already decoded (figure 7).
        fn decodedBefore(self: Pixel) bool {
            return self.y < 0 or (self.y == 0 and self.x < 0);
        }
    };

    /// How many contexts the template has.
    fn contexts(self: Generic) u32 {
        return switch (self.template) {
            0 => 1 << 16,
            1 => 1 << 13,
            2, 3 => 1 << 10,
        };
    }
};

/// The fixed pixels of a template, row by row: for the two rows above and this
/// one, the first and the last column, relative to the pixel being decoded.
/// An empty row has `first > last`.
const Shape = struct {
    rows: [3][2]i8,
    /// The context that the "typical" bit of a row is decoded with, its
    /// pixels in the order of `contextOf` (figures 8 to 11).
    typical: u16,
};

/// Figures 3(a) and 4 to 6.
const shapes = [4]Shape{
    .{ .rows = .{ .{ -1, 1 }, .{ -2, 2 }, .{ -4, -1 } }, .typical = 0b10011_0110010_0101 },
    .{ .rows = .{ .{ -1, 2 }, .{ -2, 2 }, .{ -3, -1 } }, .typical = 0b0011_110010_101 },
    .{ .rows = .{ .{ -1, 1 }, .{ -2, 1 }, .{ -2, -1 } }, .typical = 0b001_11001_01 },
    .{ .rows = .{ .{ 0, -1 }, .{ -3, 1 }, .{ -4, -1 } }, .typical = 0b011001_0101 },
};

/// The context of the pixel at `x`, `y`: the template's pixels in reading
/// order, with each adaptive pixel in the place of its nominal position, so
/// that moving one changes no other bit (6.2.5.7).
fn contextOf(bitmap: Bitmap, params: Generic, x: i64, y: i64) u16 {
    const rows = shapes[params.template].rows;
    var out: u16 = 0;
    const pixel = struct {
        fn push(into: *u16, b: Bitmap, px: i64, py: i64) void {
            into.* = (into.* << 1) | b.get(px, py);
        }
        fn adaptive(into: *u16, b: Bitmap, p: Generic.Pixel, cx: i64, cy: i64) void {
            push(into, b, cx + p.x, cy + p.y);
        }
        fn fixed(into: *u16, b: Bitmap, span: [2]i8, cx: i64, row_y: i64) void {
            var dx: i64 = span[0];
            while (dx <= span[1]) : (dx += 1) push(into, b, cx + dx, row_y);
        }
    };
    // Template 0 has A4 and A3 beside the top row, A2 and A1 beside the middle
    // one. Templates 1 and 2 have A1 after the middle row, and so has template
    // 3, whose top row is empty.
    if (params.template == 0) pixel.adaptive(&out, bitmap, params.at[3], x, y);
    pixel.fixed(&out, bitmap, rows[0], x, y - 2);
    if (params.template == 0) {
        pixel.adaptive(&out, bitmap, params.at[2], x, y);
        pixel.adaptive(&out, bitmap, params.at[1], x, y);
    }
    pixel.fixed(&out, bitmap, rows[1], x, y - 1);
    pixel.adaptive(&out, bitmap, params.at[0], x, y);
    pixel.fixed(&out, bitmap, rows[2], x, y);
    return out;
}

/// The generic region decoding procedure with arithmetic coding (6.2.5).
/// `bitmap` is all zeros.
fn decodeGeneric(decoder: *arith.Decoder, states: []arith.State, params: Generic, bitmap: Bitmap) void {
    var typical: u1 = 0;
    for (0..bitmap.height) |y| {
        if (params.typical) {
            typical ^= decoder.decode(&states[shapes[params.template].typical]);
            if (typical == 1) {
                // The row above again; above the first row all is 0.
                if (y > 0) @memcpy(bitmap.pixels[y * bitmap.width ..][0..bitmap.width], bitmap.pixels[(y - 1) * bitmap.width ..][0..bitmap.width]);
                continue;
            }
        }
        for (0..bitmap.width) |x| {
            const context = contextOf(bitmap, params, @intCast(x), @intCast(y));
            bitmap.pixels[y * bitmap.width + x] = decoder.decode(&states[context]);
        }
    }
}

test {
    _ = arith;
}
