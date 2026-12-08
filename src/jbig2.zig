// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! A JBIG2 decoder (ITU-T T.88 (08/2018)) for the embedded organisation that
//! PDF uses (T.88 D.3; ISO 32000-1 7.4.7). Decision 0009 says what is built:
//! **generic regions, refinement regions, symbol dictionaries and text regions,
//! all coded arithmetically.** Huffman and MMR coding, halftones, colour and
//! the template of 12 adaptive pixels give `error.Unsupported`, so that the
//! caller can use another decoder.
//!
//! **The data is hostile.** Sizes are checked before memory is asked for, and
//! the pixels decoded and combined are counted against a limit, since a few
//! bytes can ask for any number of them. Nothing here turns off safety checks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const arith = @import("jbig2_arith.zig");
const ccitt = @import("ccitt.zig");
const huffman = @import("jbig2_huffman.zig");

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
    /// Symbols that one dictionary or text region works with.
    max_symbols: u32 = 1 << 18,
};

/// What work costs besides the pixels themselves, in pixels: for each symbol,
/// each symbol instance, each class of heights and each run of exports. The
/// data can ask for any of them without end.
const item_cost = 16;
/// Numbers in the data stay far below this, in either direction.
const max_coordinate = 1 << 40;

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
const Operator = enum(u3) {
    @"or",
    @"and",
    xor,
    xnor,
    replace,

    fn apply(self: Operator, under: u8, over: u8) u8 {
        return switch (self) {
            .@"or" => under | over,
            .@"and" => under & over,
            .xor => under ^ over,
            .xnor => 1 ^ under ^ over,
            .replace => over,
        };
    }
};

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
    const symbol_dictionary = 0;
    const pattern_dictionary = 16;
    const intermediate_halftone = 20;
    const immediate_halftone = 22;
    const immediate_lossless_halftone = 23;
    const intermediate_text = 4;
    const intermediate_generic = 36;
    const intermediate_refinement = 40;
    const immediate_refinement = 42;
    const immediate_lossless_refinement = 43;
    const immediate_text = 6;
    const immediate_lossless_text = 7;
    const immediate_generic = 38;
    const immediate_lossless_generic = 39;
    const page_information = 48;
    const end_of_page = 49;
    const end_of_stripe = 50;
    const end_of_file = 51;
    const profiles = 52;
    const tables = 53;
    const extension = 62;
};

const Header = struct {
    number: u32,
    kind: u6,
    page: u32,
    /// Null for the unknown length of 7.2.7.
    length: ?u32,
    /// The numbers of the segments referred to.
    refers: []const u32,
};

/// What is kept of a segment.
const Segment = struct {
    page: u32,
    kind: u6,
    /// Set for a symbol dictionary.
    dictionary: ?*const Dictionary = null,
    /// Set for a code table (annex B).
    table: ?*const huffman.Table = null,
    /// Set for a pattern dictionary (6.7).
    patterns: ?*const Patterns = null,
    /// Set for an intermediate region, until a refinement takes it (8.2).
    kept: ?Kept = null,
};

/// The patterns of a pattern dictionary: all of the same size.
const Patterns = struct { list: []const Bitmap };

/// An intermediate region's own buffer.
const Kept = struct { bitmap: Bitmap, region: Region };

const Dictionary = struct {
    exports: []const Bitmap,
    /// The generic and refinement coding statistics, if they are to be
    /// retained (E.3.8), with what they were learnt by.
    retained: ?Statistics,
    coding: Coding,
};

const Statistics = struct { generic: []arith.State, refinement: []arith.State };

/// How a dictionary's bitmaps are coded: dictionaries that share statistics
/// must agree in all of it (7.4.2.2).
const Coding = struct {
    generic: Generic,
    /// Whether each symbol is made from others by refinement or aggregation.
    refine: bool,
    refinement: Refinement,
    /// Huffman coding, with no arithmetic coding of the symbols themselves.
    huffman: bool = false,
};

/// Most lines that a code table may have.
const max_table_lines = 1 << 16;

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
    /// The segments seen, by number.
    seen: std.AutoHashMapUnmanaged(u32, Segment) = .empty,
    /// Pixels of all the symbols defined, which are all kept.
    symbol_pixels: u64 = 0,
    /// The standard Huffman tables, made when first used.
    standard_tables: [15]?huffman.Table = @splat(null),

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
                Type.symbol_dictionary => try self.symbolDictionary(head, data),
                Type.pattern_dictionary => try self.patternDictionary(head, data),
                Type.intermediate_halftone, Type.immediate_halftone, Type.immediate_lossless_halftone => try self.halftoneRegion(head, data),
                Type.intermediate_text, Type.immediate_text, Type.immediate_lossless_text => try self.textRegion(head, data),
                Type.intermediate_generic, Type.immediate_generic, Type.immediate_lossless_generic => try self.genericRegion(head, data),
                Type.intermediate_refinement, Type.immediate_refinement, Type.immediate_lossless_refinement => try self.refinementRegion(head, data),
                // PDF streams are to be without these two; end here if one is
                // there.
                Type.end_of_page, Type.end_of_file => return true,
                Type.end_of_stripe, Type.profiles => {},
                Type.tables => try self.codeTable(head, data),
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
        // Grown as they are read, since the count may be anything.
        var refers: std.ArrayList(u32) = .empty;
        for (0..referred) |_| {
            const other: u32 = if (number <= 256) try take(u8, bytes, at) else if (number <= 65536) try take(u16, bytes, at) else try take(u32, bytes, at);
            // Only earlier segments, which are there (7.2.5).
            if (other >= number or !self.seen.contains(other)) return error.BadData;
            try refers.append(self.a, other);
        }
        const page: u32 = if (flags & 0x40 != 0) try take(u32, bytes, at) else try take(u8, bytes, at);
        const length = try take(u32, bytes, at);
        // A segment of no page refers to none of a page (7.3.2).
        for (refers.items) |other| {
            const theirs = self.seen.get(other).?.page;
            if (theirs != 0 and theirs != page) return error.BadData;
        }
        const entry = try self.seen.getOrPut(self.a, number);
        if (entry.found_existing) return error.BadData;
        entry.value_ptr.* = .{ .page = page, .kind = kind };
        // These types may refer to none, and a refinement to one (7.3.1).
        if (referred != 0) switch (kind) {
            Type.intermediate_generic, Type.immediate_generic, Type.immediate_lossless_generic, Type.page_information, Type.end_of_page, Type.end_of_stripe, Type.end_of_file, Type.profiles, Type.pattern_dictionary => return error.BadData,
            Type.intermediate_refinement, Type.immediate_refinement, Type.immediate_lossless_refinement => if (referred > 1) return error.BadData,
            else => {},
        };
        return .{ .number = number, .kind = kind, .page = page, .length = if (length == 0xFFFF_FFFF) null else length, .refers = refers.items };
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
        // The template of 12 adaptive pixels.
        if (flags & 16 != 0) return error.Unsupported;
        if (flags & 0xE0 != 0) return error.BadData;
        // MMR has no template, typical prediction or adaptive pixels: those bits are not read.
        const mmr = flags & 1 != 0;
        var params: Generic = .{ .template = @truncate(flags >> 1), .typical = flags & 8 != 0 };
        if (!mmr) try readAdaptive(&params, data, &at);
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
        if (mmr) {
            try self.spend(pixels);
            const max = std.math.cast(usize, self.limits.max_pixels / 8 + region.height) orelse return error.TooLarge;
            const bitmap = try self.mmrBitmap(coded, region.width, region.height, max);
            try self.deliver(page, head, region, bitmap.bitmap);
            return;
        }
        // Fresh statistics cost time too, however small the region.
        const contexts = params.contexts();
        try self.spend(pixels + contexts);

        // Each region starts with fresh statistics.
        const states = try self.a.alloc(arith.State, contexts);
        defer self.a.free(states);
        @memset(states, 0);
        var decoder: arith.Decoder = .init(coded);
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, 0);
        decodeGeneric(&decoder, states, params, bitmap, null);
        try self.deliver(page, head, region, bitmap);
    }

    /// MMR data as a bitmap, with the bytes it took.
    fn mmrBitmap(self: *Decode, data: []const u8, width: u32, height: u32, max: usize) Error!struct { bitmap: Bitmap, consumed: usize, ended: bool } {
        const made = ccitt.decodeMmr(self.a, data, width, height, max) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.TooLarge,
            error.BadData => error.BadData,
        };
        defer self.a.free(made.pixels);
        const bitmap: Bitmap = try .init(self.a, width, height, 0);
        const stride = (@as(usize, width) + 7) / 8;
        for (0..height) |y| {
            for (0..width) |x| {
                bitmap.pixels[y * width + x] = (made.pixels[y * stride + x / 8] >> @intCast(7 - x % 8)) & 1;
            }
        }
        return .{ .bitmap = bitmap, .consumed = made.consumed, .ended = made.ended };
    }

    /// Draws an immediate region into the page, or keeps an intermediate one
    /// for a refinement (8.2).
    fn deliver(self: *Decode, page: Bitmap, head: Header, region: Region, bitmap: Bitmap) Error!void {
        switch (head.kind) {
            Type.intermediate_text, Type.intermediate_generic, Type.intermediate_refinement, Type.intermediate_halftone => {
                self.seen.getPtr(head.number).?.kept = .{ .bitmap = bitmap, .region = region };
            },
            else => {
                try self.draw(page, bitmap, region.x, region.y, region.operator);
                self.a.free(bitmap.pixels);
            },
        }
    }

    /// A pattern dictionary segment (7.4.4, with the procedure of 6.7).
    fn patternDictionary(self: *Decode, head: Header, data: []const u8) Error!void {
        var at: usize = 0;
        const flags = try take(u8, data, &at);
        const width = try take(u8, data, &at);
        const height = try take(u8, data, &at);
        const last = try take(u32, data, &at);
        if (flags & 0xF8 != 0 or width == 0 or height == 0) return error.BadData;
        const mmr = flags & 1 != 0;
        const count = @as(u64, last) + 1;
        if (count > self.limits.max_symbols) return error.TooLarge;
        const sheet_width: u32 = @intCast(count * width);
        const pixels = @as(u64, sheet_width) * height;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        try self.spend(pixels + item_cost);
        var sheet: Bitmap = undefined;
        if (mmr) {
            const max = std.math.cast(usize, pixels / 8 + height) orelse return error.TooLarge;
            sheet = (try self.mmrBitmap(data[at..], sheet_width, height, max)).bitmap;
        } else {
            // Table 27: the first adaptive pixel is one pattern to the left.
            var params: Generic = .{ .template = @truncate(flags >> 1), .typical = false, .at = standardPixels(@truncate(flags >> 1)) };
            params.at[0] = .{ .x = -@as(i16, width), .y = 0 };
            const contexts = params.contexts();
            try self.spend(contexts);
            const states = try self.a.alloc(arith.State, contexts);
            defer self.a.free(states);
            @memset(states, 0);
            var decoder: arith.Decoder = .init(data[at..]);
            sheet = try .init(self.a, sheet_width, height, 0);
            decodeGeneric(&decoder, states, params, sheet, null);
        }
        defer self.a.free(sheet.pixels);
        // Cut into the patterns, side by side (6.7.5).
        const list = try self.a.alloc(Bitmap, @intCast(count));
        for (list, 0..) |*one, i| {
            one.* = try .init(self.a, width, height, 0);
            for (0..height) |y| @memcpy(one.pixels[y * width ..][0..width], sheet.pixels[y * sheet_width + i * width ..][0..width]);
        }
        const patterns = try self.a.create(Patterns);
        patterns.* = .{ .list = list };
        self.seen.getPtr(head.number).?.patterns = patterns;
    }

    /// A halftone region segment (7.4.5, with the procedure of 6.6 and annex C).
    fn halftoneRegion(self: *Decode, head: Header, data: []const u8) Error!void {
        const page = self.page orelse return error.BadData;
        if (head.page == 0 or head.refers.len != 1) return error.BadData;
        const patterns = self.seen.get(head.refers[0]).?.patterns orelse return error.BadData;
        const region: Region = try .read(data);
        var at: usize = Region.size;
        const flags = try take(u8, data, &at);
        const grid_width = try take(u32, data, &at);
        const grid_height = try take(u32, data, &at);
        const grid_x = try take(i32, data, &at);
        const grid_y = try take(i32, data, &at);
        const step_x = try take(u16, data, &at);
        const step_y = try take(u16, data, &at);
        if ((flags >> 4) & 7 > 4) return error.BadData;
        const operator: Operator = @fromBackingInt(@as(u3, @truncate(flags >> 4)));
        const background: u1 = @truncate(flags >> 7);
        // The template and skipping are not used with MMR (their bits are not read).
        const mmr = flags & 1 != 0;
        const template: u2 = if (mmr) 0 else @truncate(flags >> 1);
        const skipping = !mmr and flags & 8 != 0;
        if (region.width == 0 or region.height == 0) return;
        const pixels = @as(u64, region.width) * region.height;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        const cells = @as(u64, grid_width) * grid_height;
        if (cells > self.limits.max_pixels) return error.TooLarge;
        const planes = codeLength(patterns.list.len);
        try self.spend(pixels + cells * (@as(u64, planes) + 1) + item_cost);
        const width = grid_width;
        const height = grid_height;

        // The skip mask of 6.6.5.1: the cells whose patterns fall outside the region.
        var skip: ?Bitmap = null;
        if (skipping) {
            const mask: Bitmap = try .init(self.a, width, height, 0);
            const pattern_width: i64 = patterns.list[0].width;
            const pattern_height: i64 = patterns.list[0].height;
            for (0..height) |mg| for (0..width) |ng| {
                const x = cellX(grid_x, step_x, step_y, mg, ng);
                const y = cellY(grid_y, step_x, step_y, mg, ng);
                if (x + pattern_width <= 0 or x >= region.width or y + pattern_height <= 0 or y >= region.height) mask.pixels[mg * width + ng] = 1;
            };
            skip = mask;
        }

        // The gray-scale image (annex C): bit planes from the top, each Gray coded, so each is
        // XORed with the one above it.
        const gray = try self.a.alloc(u32, @intCast(cells));
        @memset(gray, 0);
        var params: Generic = .{ .template = template, .typical = false, .at = standardPixels(template) };
        var states: []arith.State = &.{};
        var decoder: arith.Decoder = .init("");
        if (!mmr and cells > 0 and planes > 0) {
            try self.spend(params.contexts());
            states = try self.a.alloc(arith.State, params.contexts());
            @memset(states, 0);
            decoder = .init(data[at..]);
        }
        var rest = data[at..];
        var previous: ?Bitmap = null;
        var plane_number: u8 = planes;
        while (plane_number > 0 and cells > 0) {
            plane_number -= 1;
            var plane: Bitmap = undefined;
            if (mmr) {
                const max = std.math.cast(usize, self.limits.max_pixels / 8 + height) orelse return error.TooLarge;
                const made = try self.mmrBitmap(rest, width, height, max);
                // Where each plane ends is known only by its end-of-block code.
                if (!made.ended) return error.BadData;
                rest = rest[made.consumed..];
                plane = made.bitmap;
            } else {
                plane = try .init(self.a, width, height, 0);
                decodeGeneric(&decoder, states, params, plane, skip);
            }
            if (previous) |above| {
                for (plane.pixels, above.pixels) |*v, w| v.* ^= w;
                self.a.free(above.pixels);
            }
            for (gray, plane.pixels) |*g, v| g.* |= @as(u32, v) << @intCast(plane_number);
            previous = plane;
        }
        if (previous) |last| self.a.free(last.pixels);
        if (skip) |mask| self.a.free(mask.pixels);
        if (states.len > 0) self.a.free(states);

        // Draw the patterns (6.6.5.2).
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, background);
        for (0..height) |mg| for (0..width) |ng| {
            const value = gray[mg * width + ng];
            if (value >= patterns.list.len) return error.BadData;
            try self.draw(bitmap, patterns.list[value], cellX(grid_x, step_x, step_y, mg, ng), cellY(grid_y, step_x, step_y, mg, ng), operator);
        };
        self.a.free(gray);
        try self.deliver(page, head, region, bitmap);
    }

    /// A generic refinement region segment (7.4.7).
    fn refinementRegion(self: *Decode, head: Header, data: []const u8) Error!void {
        const page = self.page orelse return error.BadData;
        if (head.page == 0) return error.BadData;
        const region: Region = try .read(data);
        var at: usize = Region.size;
        const flags = try take(u8, data, &at);
        if (flags & 0xFC != 0) return error.BadData;
        var params: Refinement = .{ .template = @truncate(flags), .typical = flags & 2 != 0 };
        if (params.template == 0) try readRefinementPixels(&params, data, &at);

        const pixels = std.math.mul(u64, region.width, region.height) catch return error.TooLarge;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        try self.spend(pixels + Refinement.contexts + item_cost);

        // What is refined: a kept region, or else the page where this one
        // goes (7.4.7.4).
        var reference: Bitmap = undefined;
        if (head.refers.len == 1) {
            const other = self.seen.getPtr(head.refers[0]).?;
            const kept = other.kept orelse return error.BadData;
            if (!std.meta.eql(kept.region, region)) return error.BadData;
            reference = kept.bitmap;
            other.kept = null;
        } else {
            // It takes the place of what it refines, which is all on the page.
            if (head.kind == Type.intermediate_refinement or region.operator != .replace) return error.BadData;
            if (region.x > page.width or region.width > page.width - region.x or
                region.y > page.height or region.height > page.height - region.y) return error.BadData;
            reference = try .init(self.a, region.width, region.height, 0);
            for (0..region.height) |row| {
                @memcpy(reference.pixels[row * region.width ..][0..region.width], page.pixels[(region.y + row) * page.width + region.x ..][0..region.width]);
            }
        }
        const states = try self.a.alloc(arith.State, Refinement.contexts);
        @memset(states, 0);
        var decoder: arith.Decoder = .init(data[at..]);
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, 0);
        if (region.width != 0 and region.height != 0) decodeRefinement(&decoder, states, params, reference, 0, 0, bitmap);
        try self.deliver(page, head, region, bitmap);
    }

    const Input = struct {
        symbols: []const Bitmap,
        /// The last dictionary referred to.
        last: ?*const Dictionary,
    };

    /// The symbols of the dictionaries that a segment refers to, in order
    /// (table 31 and table 34).
    fn referredSymbols(self: *Decode, head: Header) Error!Input {
        var symbols: std.ArrayList(Bitmap) = .empty;
        var last: ?*const Dictionary = null;
        for (head.refers) |number| {
            const other = self.seen.get(number).?;
            if (other.kind == Type.tables) continue;
            const dictionary = other.dictionary orelse return error.BadData;
            if (dictionary.exports.len > self.limits.max_symbols - symbols.items.len) return error.TooLarge;
            try self.spend(dictionary.exports.len);
            try symbols.appendSlice(self.a, dictionary.exports);
            last = dictionary;
        }
        return .{ .symbols = symbols.items, .last = last };
    }

    /// A code table segment (7.4.13, annex B).
    fn codeTable(self: *Decode, head: Header, data: []const u8) Error!void {
        if (head.refers.len != 0) return error.BadData;
        const made = try huffman.Table.read(self.a, data, max_table_lines);
        if (made.consumed != data.len) return error.BadData;
        try self.spend(made.table.lines.len + item_cost);
        const table = try self.a.create(huffman.Table);
        table.* = made.table;
        self.seen.getPtr(head.number).?.table = table;
    }

    /// Standard table B.`number`.
    fn standardTable(self: *Decode, number: u8) Error!*const huffman.Table {
        const slot = &self.standard_tables[number - 1];
        if (slot.* == null) {
            try self.spend(item_cost);
            slot.* = try huffman.Table.standard(self.a, number);
        }
        return &slot.*.?;
    }

    /// The code tables that a segment refers to, in order.
    fn referredTables(self: *Decode, head: Header) Error![]const *const huffman.Table {
        var tables: std.ArrayList(*const huffman.Table) = .empty;
        for (head.refers) |number| {
            const other = self.seen.get(number).?;
            if (other.kind != Type.tables) continue;
            try tables.append(self.a, other.table orelse return error.BadData);
        }
        return tables.items;
    }

    /// The table that a selection field names: standard table `standards[selection]` (0 for a
    /// value that no table has), or, for the value `custom_value`, the next of the tables that the
    /// segment refers to. Whether it can code the out-of-band value must be as `out_of_band` says
    /// (7.4.2.1.6 and 7.4.3.1.6).
    fn pickTable(self: *Decode, selection: u2, standards: [4]u8, custom_value: u2, custom: *[]const *const huffman.Table, out_of_band: bool) Error!*const huffman.Table {
        if (selection == custom_value) {
            if (custom.len == 0) return error.BadData;
            const table = custom.*[0];
            custom.* = custom.*[1..];
            if (table.hasOutOfBand() != out_of_band) return error.BadData;
            return table;
        }
        if (standards[selection] == 0) return error.BadData;
        return self.standardTable(standards[selection]);
    }

    /// A symbol dictionary segment (7.4.2, with the procedure of 6.5).
    fn symbolDictionary(self: *Decode, head: Header, data: []const u8) Error!void {
        var at: usize = 0;
        const flags = try take(u16, data, &at);
        if (flags & 1 != 0) return self.symbolDictionaryHuffman(head, data, flags);
        const refine = flags & 2 != 0;
        // With it off, only these fields mean anything; the template of
        // refinement only with refinement.
        const meant: u16 = if (refine) 0x1F02 else 0x0F00;
        if (flags & ~meant != 0) return error.BadData;
        var coding: Coding = .{
            .generic = .{ .template = @truncate(flags >> 10), .typical = false },
            .refine = refine,
            .refinement = .{ .template = @truncate(flags >> 12), .typical = false },
        };
        try readAdaptive(&coding.generic, data, &at);
        if (refine and coding.refinement.template == 0) try readRefinementPixels(&coding.refinement, data, &at);
        const exported = try take(u32, data, &at);
        const new = try take(u32, data, &at);

        const input = try self.referredSymbols(head);
        if (new > self.limits.max_symbols - input.symbols.len) return error.TooLarge;
        const total = input.symbols.len + new;
        if (exported > total) return error.BadData;

        const contexts = coding.generic.contexts();
        try self.spend(contexts + Refinement.contexts);
        const statistics: Statistics = .{
            .generic = try self.a.alloc(arith.State, contexts),
            .refinement = try self.a.alloc(arith.State, Refinement.contexts),
        };
        if (flags & 0x100 != 0) {
            // Statistics learnt by the same coding (7.4.2.2, step 3).
            const last = input.last orelse return error.BadData;
            const retained = last.retained orelse return error.BadData;
            if (!std.meta.eql(last.coding, coding)) return error.BadData;
            @memcpy(statistics.generic, retained.generic);
            @memcpy(statistics.refinement, retained.refinement);
        } else {
            @memset(statistics.generic, 0);
            @memset(statistics.refinement, 0);
        }

        var decoder: arith.Decoder = .init(data[at..]);
        var heights: arith.Integers = .{};
        var widths: arith.Integers = .{};
        var runs: arith.Integers = .{};
        var aggregates: arith.Integers = .{};
        // For symbols made from others: one set for the whole dictionary.
        var text: TextCoder = .{ .refinement_states = statistics.refinement, .ids = &.{}, .id_length = codeLength(total) };
        if (refine) {
            const size = @as(u32, 1) << text.id_length;
            try self.spend(size);
            text.ids = try self.a.alloc(arith.State, size);
            @memset(text.ids, 0);
        }
        // Grown as symbols are decoded, whatever the count says.
        var symbols: std.ArrayList(Bitmap) = .empty;
        try symbols.appendSlice(self.a, input.symbols);

        var height: i64 = 0;
        while (symbols.items.len < total) {
            // A class may hold no symbol, so classes are paid for themselves.
            try self.spend(item_cost);
            height = try stepped(height, heights.decode(&decoder), 1);
            if (height < 0) return error.BadData;
            var width: i64 = 0;
            while (widths.decode(&decoder)) |delta| {
                if (symbols.items.len == total) return error.BadData;
                width = try stepped(width, delta, 1);
                if (width < 0) return error.BadData;
                const bitmap = try self.newSymbol(width, height);
                if (!refine) {
                    decodeGeneric(&decoder, statistics.generic, coding.generic, bitmap, null);
                } else {
                    const count = aggregates.decode(&decoder) orelse return error.BadData;
                    if (count < 1 or count > self.limits.max_symbols) return error.BadData;
                    if (count == 1) {
                        // One symbol, refined (6.5.8.2.2).
                        const id = arith.symbolId(&decoder, text.ids, text.id_length);
                        if (id >= symbols.items.len) return error.BadData;
                        const dx = try stepped(0, text.x_offsets.decode(&decoder), 1);
                        const dy = try stepped(0, text.y_offsets.decode(&decoder), 1);
                        try self.spend(item_cost);
                        if (bitmap.pixels.len > 0) decodeRefinement(&decoder, statistics.refinement, coding.refinement, symbols.items[id], dx, dy, bitmap);
                    } else {
                        // A text region of earlier symbols (table 17).
                        var values: Values = .{ .arithmetic = .{ .decoder = &decoder, .coder = &text } };
                        try self.textBody(&values, .{
                            .symbols = symbols.items,
                            .instances = @intCast(count),
                            .refine = true,
                            .refinement = coding.refinement,
                        }, bitmap);
                    }
                }
                try symbols.append(self.a, bitmap);
            }
        }

        // Which are exported (6.5.10): runs of no and of yes in turn.
        const out = try self.a.alloc(Bitmap, exported);
        var count: usize = 0;
        var index: usize = 0;
        var wanted = false;
        while (index < total) : (wanted = !wanted) {
            try self.spend(item_cost);
            const run = runs.decode(&decoder) orelse return error.BadData;
            if (run < 0 or run > total - index) return error.BadData;
            const length: usize = @intCast(run);
            if (wanted) {
                if (length > exported - count) return error.BadData;
                @memcpy(out[count..][0..length], symbols.items[index..][0..length]);
                count += length;
            }
            index += length;
        }
        if (count != exported) return error.BadData;

        const dictionary = try self.a.create(Dictionary);
        dictionary.* = .{
            .exports = out,
            .retained = if (flags & 0x200 != 0) statistics else null,
            .coding = coding,
        };
        self.seen.getPtr(head.number).?.dictionary = dictionary;
    }

    /// A symbol dictionary segment that is Huffman coded (7.4.2 and 6.5): `flags` are read.
    fn symbolDictionaryHuffman(self: *Decode, head: Header, data: []const u8, flags: u16) Error!void {
        var at: usize = 2;
        const refine = flags & 2 != 0;
        // The template and its pixels are for arithmetic coding; what is only for aggregation is
        // 0 without it (7.4.2.1.1).
        const meant: u16 = 0x7F | @as(u16, if (refine) 0x1380 else 0);
        if (flags & ~meant != 0) return error.BadData;
        var coding: Coding = .{
            .generic = .{ .template = 0, .typical = false },
            .refine = refine,
            .refinement = .{ .template = @truncate(flags >> 12), .typical = false },
            .huffman = true,
        };
        if (refine and coding.refinement.template == 0) try readRefinementPixels(&coding.refinement, data, &at);
        const exported = try take(u32, data, &at);
        const new = try take(u32, data, &at);

        const input = try self.referredSymbols(head);
        if (new > self.limits.max_symbols - input.symbols.len) return error.TooLarge;
        const total = input.symbols.len + new;
        if (exported > total) return error.BadData;

        var custom = try self.referredTables(head);
        const heights = try self.pickTable(@truncate(flags >> 2), .{ 4, 5, 0, 0 }, 3, &custom, false);
        const widths = try self.pickTable(@truncate(flags >> 4), .{ 2, 3, 0, 0 }, 3, &custom, true);
        const sizes = try self.pickTable(@truncate(flags >> 6), .{ 1, 0, 0, 0 }, 1, &custom, false);
        const aggregates = try self.pickTable(@truncate(flags >> 7), .{ 1, 0, 0, 0 }, 1, &custom, false);
        if (custom.len != 0) return error.BadData;
        const runs = try self.standardTable(1);

        try self.spend(Refinement.contexts);
        const statistics: Statistics = .{
            .generic = try self.a.alloc(arith.State, 0),
            .refinement = try self.a.alloc(arith.State, Refinement.contexts),
        };
        if (flags & 0x100 != 0) {
            const last = input.last orelse return error.BadData;
            const retained = last.retained orelse return error.BadData;
            if (!std.meta.eql(last.coding, coding)) return error.BadData;
            @memcpy(statistics.refinement, retained.refinement);
        } else @memset(statistics.refinement, 0);

        // Aggregation (table 17): the tables are fixed, the symbols have codes of one length
        // (6.5.8.2.3). The same bits are read throughout.
        const id_length: u8 = @max(codeLength(total), 1);
        var values: HuffmanValues = .{
            .reader = .{ .data = data[at..] },
            .first_s = try self.standardTable(6),
            .delta_s = try self.standardTable(8),
            .delta_t = try self.standardTable(11),
            .rdw = try self.standardTable(15),
            .rdh = try self.standardTable(15),
            .rdx = try self.standardTable(15),
            .rdy = try self.standardTable(15),
            .rsize = try self.standardTable(1),
            .ids = null,
            .id_length = id_length,
            .refinement_states = statistics.refinement,
        };
        var source: Values = .{ .huffman = &values };
        var symbols: std.ArrayList(Bitmap) = .empty;
        try symbols.appendSlice(self.a, input.symbols);

        var height: i64 = 0;
        var class_widths: std.ArrayList(i64) = .empty;
        while (symbols.items.len < total) {
            try self.spend(item_cost);
            height = try stepped(height, try heights.decode(&values.reader), 1);
            if (height < 0) return error.BadData;
            var width: i64 = 0;
            var all_widths: i64 = 0;
            class_widths.clearRetainingCapacity();
            while (try widths.decode(&values.reader)) |delta| {
                if (symbols.items.len + class_widths.items.len == total) return error.BadData;
                width = try stepped(width, delta, 1);
                if (width < 0) return error.BadData;
                try self.spend(item_cost);
                if (!refine) {
                    // The bitmaps follow, all of the class in one (6.5.9).
                    all_widths = try stepped(all_widths, width, 1);
                    try class_widths.append(self.a, width);
                    continue;
                }
                const bitmap = try self.newSymbol(width, height);
                const count = (try aggregates.decode(&values.reader)) orelse return error.BadData;
                if (count < 1 or count > self.limits.max_symbols) return error.BadData;
                if (count == 1) {
                    // One symbol, refined (6.5.8.2.2).
                    const id = try values.reader.bits(id_length);
                    if (id >= symbols.items.len) return error.BadData;
                    const dx = try stepped(0, try values.rdx.decode(&values.reader), 1);
                    const dy = try stepped(0, try values.rdy.decode(&values.reader), 1);
                    var own = try source.refinementData();
                    if (bitmap.pixels.len > 0) decodeRefinement(own.decoder(), statistics.refinement, coding.refinement, symbols.items[id], dx, dy, bitmap);
                    try source.refinementDone(own);
                } else {
                    try self.textBody(&source, .{
                        .symbols = symbols.items,
                        .instances = @intCast(count),
                        .refine = true,
                        .refinement = coding.refinement,
                    }, bitmap);
                }
                try symbols.append(self.a, bitmap);
            }
            if (!refine) try self.heightClass(&values.reader, sizes, class_widths.items, all_widths, height, &symbols);
        }

        // Which are exported (6.5.10): runs of no and of yes in turn, by table B.1.
        const out = try self.a.alloc(Bitmap, exported);
        var count: usize = 0;
        var index: usize = 0;
        var wanted = false;
        while (index < total) : (wanted = !wanted) {
            try self.spend(item_cost);
            const run = (try runs.decode(&values.reader)) orelse return error.BadData;
            if (run < 0 or run > total - index) return error.BadData;
            const length: usize = @intCast(run);
            if (wanted) {
                if (length > exported - count) return error.BadData;
                @memcpy(out[count..][0..length], symbols.items[index..][0..length]);
                count += length;
            }
            index += length;
        }
        if (count != exported) return error.BadData;

        const dictionary = try self.a.create(Dictionary);
        dictionary.* = .{
            .exports = out,
            .retained = if (flags & 0x200 != 0) statistics else null,
            .coding = coding,
        };
        self.seen.getPtr(head.number).?.dictionary = dictionary;
    }

    /// The collective bitmap of a height class (6.5.9), cut into its symbols, which are added to
    /// `symbols`. `sizes` is the table of SDHUFFBMSIZE.
    fn heightClass(self: *Decode, reader: *huffman.BitReader, sizes: *const huffman.Table, widths: []const i64, all_widths: i64, height: i64, symbols: *std.ArrayList(Bitmap)) Error!void {
        const size = (try sizes.decode(reader)) orelse return error.BadData;
        reader.alignByte();
        const rest = reader.rest();
        if (size < 0 or size > rest.len) return error.BadData;
        const empty = all_widths == 0 or height == 0;
        var collective: Bitmap = .{ .width = 0, .height = 0, .pixels = &.{} };
        var used: usize = @intCast(size);
        if (!empty) {
            if (all_widths > std.math.maxInt(u32) or height > std.math.maxInt(u32)) return error.TooLarge;
            const columns: u32 = @intCast(all_widths);
            const rows: u32 = @intCast(height);
            const pixels = std.math.mul(u64, columns, rows) catch return error.TooLarge;
            if (pixels > self.limits.max_pixels) return error.TooLarge;
            try self.spend(pixels);
            if (size == 0) {
                // Not coded: rows padded to bytes (6.5.9, step 3).
                const row_bytes = (@as(usize, columns) + 7) / 8;
                const need = std.math.mul(usize, row_bytes, rows) catch return error.TooLarge;
                if (need > rest.len) return error.BadData;
                collective = try .init(self.a, columns, rows, 0);
                for (0..rows) |y| for (0..columns) |x| {
                    collective.pixels[y * columns + x] = (rest[y * row_bytes + x / 8] >> @intCast(7 - x % 8)) & 1;
                };
                used = need;
            } else {
                const max = std.math.cast(usize, pixels / 8 + rows) orelse return error.TooLarge;
                collective = (try self.mmrBitmap(rest[0..used], columns, rows, max)).bitmap;
            }
        }
        reader.pos += used * 8;
        var left: usize = 0;
        for (widths) |width| {
            const symbol = try self.newSymbol(width, height);
            for (0..symbol.height) |y| {
                @memcpy(symbol.pixels[y * symbol.width ..][0..symbol.width], collective.pixels[y * collective.width + left ..][0..symbol.width]);
            }
            left += symbol.width;
            try symbols.append(self.a, symbol);
        }
        if (collective.pixels.len > 0) self.a.free(collective.pixels);
    }

    /// An empty bitmap for a symbol, paid for. One side may be 0.
    fn newSymbol(self: *Decode, width: i64, height: i64) Error!Bitmap {
        const empty = width == 0 or height == 0;
        // Each side by itself first, so that the product cannot wrap.
        if (!empty and (width > std.math.maxInt(u32) or height > std.math.maxInt(u32))) return error.TooLarge;
        const pixels: u64 = if (empty) 0 else std.math.mul(u64, @intCast(width), @intCast(height)) catch return error.TooLarge;
        if (pixels > self.limits.max_pixels - self.symbol_pixels) return error.TooLarge;
        self.symbol_pixels += pixels;
        try self.spend(pixels + item_cost);
        // A symbol of no pixels keeps no sides to walk along.
        return .init(self.a, if (empty) 0 else @intCast(width), if (empty) 0 else @intCast(height), 0);
    }

    /// A text region segment (7.4.3).
    fn textRegion(self: *Decode, head: Header, data: []const u8) Error!void {
        const page = self.page orelse return error.BadData;
        if (head.page == 0) return error.BadData;
        const region: Region = try .read(data);
        var at: usize = Region.size;
        const flags = try take(u16, data, &at);
        const huff = flags & 1 != 0;
        const refine = flags & 2 != 0;
        // The template of refinement means something only with it.
        if (!refine and flags & 0x8000 != 0) return error.BadData;
        var text: Text = .{
            .symbols = &.{},
            .instances = 0,
            .refine = refine,
            .refinement = .{ .template = @truncate(flags >> 15), .typical = false },
            .log_strips = @truncate(flags >> 2),
            .corner = @fromBackingInt(@as(u2, @truncate(flags >> 4))),
            .transposed = flags & 0x40 != 0,
            .operator = @fromBackingInt(@as(u3, @as(u2, @truncate(flags >> 7)))),
            // Five bits with a sign.
            .offset = @as(i5, @bitCast(@as(u5, @truncate(flags >> 10)))),
        };
        const background: u1 = @truncate(flags >> 9);
        // The Huffman flags are before the refinement pixels (7.4.3.1).
        const huffman_flags: u16 = if (huff) try take(u16, data, &at) else 0;
        if (refine and text.refinement.template == 0) try readRefinementPixels(&text.refinement, data, &at);
        text.instances = try take(u32, data, &at);
        const input = try self.referredSymbols(head);
        text.symbols = input.symbols;
        if (huff) return self.textRegionHuffman(head, data[at..], page, region, text, background, huffman_flags);

        const pixels = std.math.mul(u64, region.width, region.height) catch return error.TooLarge;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        const code_length = codeLength(text.symbols.len);
        const size = @as(u32, 1) << code_length;
        try self.spend(pixels + size + Refinement.contexts);
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, background);
        var coder: TextCoder = .{
            .ids = try self.a.alloc(arith.State, size),
            .id_length = code_length,
            .refinement_states = try self.a.alloc(arith.State, Refinement.contexts),
        };
        @memset(coder.ids, 0);
        @memset(coder.refinement_states, 0);
        var decoder: arith.Decoder = .init(data[at..]);
        var values: Values = .{ .arithmetic = .{ .decoder = &decoder, .coder = &coder } };
        try self.textBody(&values, text, bitmap);
        try self.deliver(page, head, region, bitmap);
    }

    /// The rest of a text region segment that is Huffman coded: `data` starts at the symbol ID
    /// Huffman decoding table (7.4.3.1.5).
    fn textRegionHuffman(self: *Decode, head: Header, data: []const u8, page: Bitmap, region: Region, text: Text, background: u1, flags: u16) Error!void {
        const pixels = std.math.mul(u64, region.width, region.height) catch return error.TooLarge;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        // Fields that mean nothing without refinement are 0 (7.4.3.1.2), and the top bit is reserved.
        if (flags & 0x8000 != 0 or (!text.refine and flags & 0x7FC0 != 0)) return error.BadData;
        var custom = try self.referredTables(head);
        const field = struct {
            fn at(f: u16, shift: u4) u2 {
                return @truncate(f >> shift);
            }
        }.at;
        var values: HuffmanValues = .{
            .reader = .{ .data = data },
            .first_s = try self.pickTable(field(flags, 0), .{ 6, 7, 0, 0 }, 3, &custom, false),
            .delta_s = try self.pickTable(field(flags, 2), .{ 8, 9, 10, 0 }, 3, &custom, true),
            .delta_t = try self.pickTable(field(flags, 4), .{ 11, 12, 13, 0 }, 3, &custom, false),
            .rdw = try self.pickTable(field(flags, 6), .{ 14, 15, 0, 0 }, 3, &custom, false),
            .rdh = try self.pickTable(field(flags, 8), .{ 14, 15, 0, 0 }, 3, &custom, false),
            .rdx = try self.pickTable(field(flags, 10), .{ 14, 15, 0, 0 }, 3, &custom, false),
            .rdy = try self.pickTable(field(flags, 12), .{ 14, 15, 0, 0 }, 3, &custom, false),
            .rsize = try self.pickTable(@as(u2, @truncate(flags >> 14)) & 1, .{ 1, 0, 0, 0 }, 1, &custom, false),
            .ids = null,
            .log_strips = text.log_strips,
            .refinement_states = try self.a.alloc(arith.State, Refinement.contexts),
        };
        // Exactly as many tables as the fields ask for.
        if (custom.len != 0) return error.BadData;
        @memset(values.refinement_states, 0);
        try self.spend(pixels + text.symbols.len + Refinement.contexts);
        const lengths = try huffman.readSymbolLengths(self.a, &values.reader, text.symbols.len);
        const ids = try self.a.create(huffman.Table);
        ids.* = try huffman.Table.fromLengths(self.a, lengths);
        values.ids = ids;
        const bitmap: Bitmap = try .init(self.a, region.width, region.height, background);
        var source: Values = .{ .huffman = &values };
        try self.textBody(&source, text, bitmap);
        try self.deliver(page, head, region, bitmap);
    }

    /// The text region decoding procedure (6.4.5), into `bitmap`, which holds
    /// the background.
    fn textBody(self: *Decode, values: *Values, text: Text, bitmap: Bitmap) Error!void {
        const strips = @as(i64, 1) << text.log_strips;
        var strip: i64 = -try stepped(0, try values.stripSteps(), strips);
        var first: i64 = 0;
        var done: u32 = 0;
        while (done < text.instances) {
            strip = try stepped(strip, try values.stripSteps(), strips);
            first = try stepped(first, try values.firstSteps(), 1);
            var s = first;
            // The instances of one strip.
            while (true) {
                if (done == text.instances) return error.BadData;
                try self.spend(item_cost);
                const t = if (strips == 1) strip else try stepped(strip, try values.withinSteps(), 1);
                const id = try values.symbolId();
                if (id >= text.symbols.len) return error.BadData;
                var symbol = text.symbols[id];
                var refined: ?Bitmap = null;
                if (text.refine) {
                    if (try values.refines()) {
                        refined = try self.refineInstance(values, text.refinement, symbol);
                        symbol = refined.?;
                    }
                }
                const width: i64 = symbol.width;
                const height: i64 = symbol.height;
                // `s` runs along the strip. With the reference corner at the
                // symbol's far end, it moves past the symbol first.
                const along = if (text.transposed) height else width;
                const far = if (text.transposed) text.corner.bottom() else text.corner.right();
                if (far) s += along - 1;
                const x = if (text.transposed) t else s;
                const y = if (text.transposed) s else t;
                try self.draw(
                    bitmap,
                    symbol,
                    if (text.corner.right()) x - width + 1 else x,
                    if (text.corner.bottom()) y - height + 1 else y,
                    text.operator,
                );
                if (!far) s += along - 1;
                if (refined) |used| self.a.free(used.pixels);
                done += 1;
                const step = (try values.symbolSteps()) orelse break;
                s = try stepped(s, step + text.offset, 1);
            }
        }
    }

    /// The bitmap of a refined symbol instance (6.4.11). It is paid for but
    /// not kept.
    fn refineInstance(self: *Decode, values: *Values, params: Refinement, original: Bitmap) Error!Bitmap {
        const wider = try stepped(0, try values.wider(), 1);
        const taller = try stepped(0, try values.taller(), 1);
        const x = try stepped(0, try values.xOffset(), 1);
        const y = try stepped(0, try values.yOffset(), 1);
        const width = original.width + wider;
        const height = original.height + taller;
        if (width < 0 or height < 0 or width > std.math.maxInt(u32) or height > std.math.maxInt(u32)) return error.BadData;
        const empty = width == 0 or height == 0;
        const pixels: u64 = if (empty) 0 else std.math.mul(u64, @intCast(width), @intCast(height)) catch return error.TooLarge;
        if (pixels > self.limits.max_pixels) return error.TooLarge;
        try self.spend(pixels);
        const out: Bitmap = try .init(self.a, if (empty) 0 else @intCast(width), if (empty) 0 else @intCast(height), 0);
        // Half of the change in size, rounded down (table 12).
        var own = try values.refinementData();
        if (!empty) decodeRefinement(own.decoder(), values.refinementStates(), params, original, @divFloor(wider, 2) + x, @divFloor(taller, 2) + y, out);
        try values.refinementDone(own);
        return out;
    }

    /// Draws `source` at `x`, `y`, which may be anywhere, cutting off what is
    /// outside `target`.
    fn draw(self: *Decode, target: Bitmap, source: Bitmap, x: i64, y: i64, operator: Operator) Error!void {
        const left = @max(-x, 0);
        const top = @max(-y, 0);
        const right = @min(@as(i64, source.width), @as(i64, target.width) - x);
        const bottom = @min(@as(i64, source.height), @as(i64, target.height) - y);
        if (left >= right or top >= bottom) return;
        const width: usize = @intCast(right - left);
        try self.spend(@as(u64, width) * @as(u64, @intCast(bottom - top)));
        var row = top;
        while (row < bottom) : (row += 1) {
            const from = source.pixels[@intCast(row * source.width + left)..][0..width];
            const to = target.pixels[@intCast((y + row) * target.width + x + left)..][0..width];
            for (from, to) |s, *t| t.* = operator.apply(t.*, s);
        }
    }
};

/// `value` and `step` times `scale`, if the step is there and the result is of
/// a sane size.
fn stepped(value: i64, step: ?i64, scale: i64) Error!i64 {
    const change = step orelse return error.BadData;
    // A step has at most 33 bits and the scale is at most 8.
    const out = value + change * scale;
    if (out > max_coordinate or out < -max_coordinate) return error.BadData;
    return out;
}

/// Where the numbers of the text region procedure come from: the arithmetic decoder, or the
/// Huffman tables and the bits of the segment.
const Values = union(enum) {
    arithmetic: struct { decoder: *arith.Decoder, coder: *TextCoder },
    huffman: *HuffmanValues,

    /// Each of these is a step, or null for what the coding cannot say (the out-of-band value).
    fn stripSteps(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.strip_steps.decode(m.decoder),
            .huffman => |h| h.delta_t.decode(&h.reader),
        };
    }

    fn firstSteps(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.firsts.decode(m.decoder),
            .huffman => |h| h.first_s.decode(&h.reader),
        };
    }

    fn symbolSteps(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.steps.decode(m.decoder),
            .huffman => |h| h.delta_s.decode(&h.reader),
        };
    }

    /// The part of T within a strip (6.4.9).
    fn withinSteps(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.within.decode(m.decoder),
            .huffman => |h| @as(i64, try h.reader.bits(h.log_strips)),
        };
    }

    fn symbolId(self: Values) Error!u64 {
        switch (self) {
            .arithmetic => |m| return arith.symbolId(m.decoder, m.coder.ids, m.coder.id_length),
            .huffman => |h| {
                const table = h.ids orelse return try h.reader.bits(h.id_length);
                const value = (try table.decode(&h.reader)) orelse return error.BadData;
                return @intCast(value);
            },
        }
    }

    /// RI of 6.4.11.
    fn refines(self: Values) Error!bool {
        switch (self) {
            .arithmetic => |m| {
                const bit = m.coder.refines.decode(m.decoder) orelse return error.BadData;
                if (bit != 0 and bit != 1) return error.BadData;
                return bit == 1;
            },
            .huffman => |h| return (try h.reader.bit()) == 1,
        }
    }

    fn wider(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.wider.decode(m.decoder),
            .huffman => |h| h.rdw.decode(&h.reader),
        };
    }

    fn taller(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.taller.decode(m.decoder),
            .huffman => |h| h.rdh.decode(&h.reader),
        };
    }

    fn xOffset(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.x_offsets.decode(m.decoder),
            .huffman => |h| h.rdx.decode(&h.reader),
        };
    }

    fn yOffset(self: Values) Error!?i64 {
        return switch (self) {
            .arithmetic => |m| m.coder.y_offsets.decode(m.decoder),
            .huffman => |h| h.rdy.decode(&h.reader),
        };
    }

    fn refinementStates(self: Values) []arith.State {
        return switch (self) {
            .arithmetic => |m| m.coder.refinement_states,
            .huffman => |h| h.refinement_states,
        };
    }

    /// What decodes a refinement: the one arithmetic decoder, or in Huffman coding a new one over
    /// the bytes that the size just before them says (6.4.11, steps 5 and 7).
    const Refinement_ = struct {
        shared: ?*arith.Decoder = null,
        own: arith.Decoder = undefined,
        bytes: usize = 0,

        fn decoder(self: *Refinement_) *arith.Decoder {
            return self.shared orelse &self.own;
        }
    };

    fn refinementData(self: Values) Error!Refinement_ {
        switch (self) {
            .arithmetic => |m| return .{ .shared = m.decoder },
            .huffman => |h| {
                const size = (try h.rsize.decode(&h.reader)) orelse return error.BadData;
                h.reader.alignByte();
                const rest = h.reader.rest();
                if (size < 0 or size > rest.len) return error.BadData;
                const bytes: usize = @intCast(size);
                return .{ .own = .init(rest[0..bytes]), .bytes = bytes };
            },
        }
    }

    fn refinementDone(self: Values, data: Refinement_) Error!void {
        switch (self) {
            .arithmetic => {},
            .huffman => |h| h.reader.pos += data.bytes * 8,
        }
    }
};

/// The Huffman tables of a text region, the bits they are read from, and the symbol codes.
const HuffmanValues = struct {
    reader: huffman.BitReader,
    first_s: *const huffman.Table,
    delta_s: *const huffman.Table,
    delta_t: *const huffman.Table,
    rdw: *const huffman.Table,
    rdh: *const huffman.Table,
    rdx: *const huffman.Table,
    rdy: *const huffman.Table,
    rsize: *const huffman.Table,
    /// The codes of the symbols, or null where they all have the same length.
    ids: ?*const huffman.Table,
    id_length: u8 = 0,
    log_strips: u2 = 0,
    refinement_states: []arith.State,
};

/// The parameters of the text region decoding procedure (table 9), as far as
/// they can differ.
const Text = struct {
    symbols: []const Bitmap,
    instances: u32,
    refine: bool,
    refinement: Refinement,
    // These are what an aggregation uses (table 17).
    log_strips: u2 = 0,
    corner: Corner = .top_left,
    transposed: bool = false,
    operator: Operator = .@"or",
    offset: i64 = 0,
};

/// The contexts of the text region procedure and of refinement within it.
const TextCoder = struct {
    /// `IADT`, `IAFS`, `IADS`, `IAIT`, `IARI`, `IARDW`, `IARDH`, `IARDX` and
    /// `IARDY`.
    strip_steps: arith.Integers = .{},
    firsts: arith.Integers = .{},
    steps: arith.Integers = .{},
    within: arith.Integers = .{},
    refines: arith.Integers = .{},
    wider: arith.Integers = .{},
    taller: arith.Integers = .{},
    x_offsets: arith.Integers = .{},
    y_offsets: arith.Integers = .{},
    ids: []arith.State,
    id_length: u5,
    refinement_states: []arith.State,
};

/// The length of a symbol ID: enough bits for `count` of them. `count` is at
/// most `Limits.max_symbols`.
/// The adaptive pixels where table 5 puts them: those that gray-scale bit planes and patterns use
/// (table C.4).
fn standardPixels(template: u2) [4]Generic.Pixel {
    return switch (template) {
        0 => .{ .{ .x = 3, .y = -1 }, .{ .x = -3, .y = -1 }, .{ .x = 2, .y = -2 }, .{ .x = -2, .y = -2 } },
        1 => .{ .{ .x = 3, .y = -1 }, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 } },
        2, 3 => .{ .{ .x = 2, .y = -1 }, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0 } },
    };
}

/// Where the pattern of the cell `ng`, `mg` of a halftone grid goes (6.6.5.2).
fn cellX(grid_x: i32, step_x: u16, step_y: u16, mg: usize, ng: usize) i64 {
    return (@as(i64, grid_x) + @as(i64, @intCast(mg)) * step_y + @as(i64, @intCast(ng)) * step_x) >> 8;
}

fn cellY(grid_y: i32, step_x: u16, step_y: u16, mg: usize, ng: usize) i64 {
    return (@as(i64, grid_y) + @as(i64, @intCast(mg)) * step_x - @as(i64, @intCast(ng)) * step_y) >> 8;
}

fn codeLength(count: usize) u5 {
    return if (count <= 1) 0 else @intCast(std.math.log2_int_ceil(usize, count));
}

/// The corner of a symbol that its coordinates give (7.4.3.1.1).
const Corner = enum(u2) {
    bottom_left,
    top_left,
    bottom_right,
    top_right,

    fn right(self: Corner) bool {
        return self == .bottom_right or self == .top_right;
    }

    fn bottom(self: Corner) bool {
        return self == .bottom_left or self == .bottom_right;
    }
};

/// The adaptive pixels of a generic or dictionary header.
fn readAdaptive(coding: *Generic, data: []const u8, at: *usize) Error!void {
    const count: usize = if (coding.template == 0) 4 else 1;
    for (coding.at[0..count]) |*pixel| {
        pixel.* = .{ .x = @as(i8, @bitCast(try take(u8, data, at))), .y = @as(i8, @bitCast(try take(u8, data, at))) };
        if (!pixel.decodedBefore()) return error.BadData;
    }
}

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
        // Wider than the bytes of a region segment: a pattern dictionary's first is `-HDPW`.
        x: i16,
        y: i16,

        /// Whether it lies where pixels are already decoded (figure 7).
        fn decodedBefore(self: Pixel) bool {
            return self.y < 0 or (self.y == 0 and self.x < 0);
        }
    };

    /// Whether the adaptive pixels are where table 5 puts them.
    fn nominal(self: Generic) bool {
        const places = [4][4][2]i8{
            .{ .{ 3, -1 }, .{ -3, -1 }, .{ 2, -2 }, .{ -2, -2 } },
            .{ .{ 3, -1 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
            .{ .{ 2, -1 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
            .{ .{ 2, -1 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } },
        };
        const count: usize = if (self.template == 0) 4 else 1;
        for (self.at[0..count], places[self.template][0..count]) |pixel, place| {
            if (pixel.x != place[0] or pixel.y != place[1]) return false;
        }
        return true;
    }

    /// How many contexts the template has.
    fn contexts(self: Generic) u32 {
        return switch (self.template) {
            0 => 1 << 16,
            1 => 1 << 13,
            2, 3 => 1 << 10,
        };
    }
};

/// The parameters of the refinement procedure that stay the same (6.3.2).
const Refinement = struct {
    template: u1,
    typical: bool,
    /// The adaptive pixels of template 0: in the bitmap being decoded, and in
    /// the reference. The nominal places.
    own: Generic.Pixel = .{ .x = -1, .y = -1 },
    other: Generic.Pixel = .{ .x = -1, .y = -1 },

    const contexts = 1 << 13;
};

fn readRefinementPixels(params: *Refinement, data: []const u8, at: *usize) Error!void {
    for ([_]*Generic.Pixel{ &params.own, &params.other }) |pixel| {
        pixel.* = .{ .x = @as(i8, @bitCast(try take(u8, data, at))), .y = @as(i8, @bitCast(try take(u8, data, at))) };
    }
    // The one in the reference may be anywhere.
    if (!params.own.decodedBefore()) return error.BadData;
}

/// The context of a refinement: the pixels of the bitmap being decoded, then
/// those of the reference around `rx`, `ry`, each group in reading order
/// (figures 12 and 13).
fn refinementContext(params: Refinement, out_bitmap: Bitmap, x: i64, y: i64, reference: Bitmap, rx: i64, ry: i64) u13 {
    var out: u13 = 0;
    const push = struct {
        fn f(into: *u13, bit: u1) void {
            into.* = (into.* << 1) | bit;
        }
    }.f;
    if (params.template == 0) {
        push(&out, out_bitmap.get(x + params.own.x, y + params.own.y));
    } else push(&out, out_bitmap.get(x - 1, y - 1));
    push(&out, out_bitmap.get(x, y - 1));
    push(&out, out_bitmap.get(x + 1, y - 1));
    push(&out, out_bitmap.get(x - 1, y));
    if (params.template == 0) {
        push(&out, reference.get(rx + params.other.x, ry + params.other.y));
        push(&out, reference.get(rx, ry - 1));
        push(&out, reference.get(rx + 1, ry - 1));
        push(&out, reference.get(rx - 1, ry));
        push(&out, reference.get(rx, ry));
        push(&out, reference.get(rx + 1, ry));
        push(&out, reference.get(rx - 1, ry + 1));
        push(&out, reference.get(rx, ry + 1));
        push(&out, reference.get(rx + 1, ry + 1));
    } else {
        push(&out, reference.get(rx, ry - 1));
        push(&out, reference.get(rx - 1, ry));
        push(&out, reference.get(rx, ry));
        push(&out, reference.get(rx + 1, ry));
        push(&out, reference.get(rx, ry + 1));
        push(&out, reference.get(rx + 1, ry + 1));
    }
    return out;
}

/// The generic refinement region decoding procedure (6.3.5.6). `bitmap` is all
/// zeros; its pixel `x`, `y` goes with the reference's `x - dx`, `y - dy`.
fn decodeRefinement(decoder: *arith.Decoder, states: []arith.State, params: Refinement, reference: Bitmap, dx: i64, dy: i64, bitmap: Bitmap) void {
    // Only the centre of the reference set (figures 14 and 15).
    const typical_context: u13 = if (params.template == 0) 0x10 else 0x08;
    var typical: u1 = 0;
    for (0..bitmap.height) |row| {
        if (params.typical) typical ^= decoder.decode(&states[typical_context]);
        const y: i64 = @intCast(row);
        for (0..bitmap.width) |column| {
            const x: i64 = @intCast(column);
            const rx = x - dx;
            const ry = y - dy;
            if (typical == 1) {
                // Where the reference is all one colour, so is this pixel.
                if (uniform(reference, rx, ry)) |value| {
                    bitmap.pixels[row * bitmap.width + column] = value;
                    continue;
                }
            }
            const context = refinementContext(params, bitmap, x, y, reference, rx, ry);
            bitmap.pixels[row * bitmap.width + column] = decoder.decode(&states[context]);
        }
    }
}

/// The colour of the three by three pixels around `x`, `y`, if they share one.
fn uniform(bitmap: Bitmap, x: i64, y: i64) ?u1 {
    const value = bitmap.get(x, y);
    var dy: i64 = -1;
    while (dy <= 1) : (dy += 1) {
        var dx: i64 = -1;
        while (dx <= 1) : (dx += 1) if (bitmap.get(x + dx, y + dy) != value) return null;
    }
    return value;
}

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
fn decodeGeneric(decoder: *arith.Decoder, states: []arith.State, params: Generic, bitmap: Bitmap, skip: ?Bitmap) void {
    const nominal = params.nominal();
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
        // The first two rows, and any with adaptive pixels elsewhere, are
        // done pixel by pixel from their definition.
        if (nominal and y >= 2 and skip == null) {
            switch (params.template) {
                inline 0...3 => |t| decodeRowNominal(t, decoder, states, bitmap, y),
            }
            continue;
        }
        for (0..bitmap.width) |x| {
            // A pixel that is skipped is 0 (6.2.5.7), and costs no decoding.
            if (skip) |mask| if (mask.pixels[y * bitmap.width + x] != 0) continue;
            const context = contextOf(bitmap, params, @intCast(x), @intCast(y));
            bitmap.pixels[y * bitmap.width + x] = decoder.decode(&states[context]);
        }
    }
}

/// One row, with the adaptive pixels where they are nominally (table 5). The
/// context is then three runs of pixels, one from each of the rows `y - 2`,
/// `y - 1` and `y`, so it is kept as three windows that each take one new
/// pixel at a step: the same context as `contextOf` makes.
fn decodeRowNominal(comptime template: u2, decoder: *arith.Decoder, states: []arith.State, bitmap: Bitmap, y: usize) void {
    // How far each window reaches to the right of the pixel, and how wide it
    // is: the row two up, the row one up, and this row's earlier pixels.
    const reach2: usize = switch (template) {
        0 => 2,
        1 => 2,
        2 => 1,
        3 => 0,
    };
    const wide2: u5 = switch (template) {
        0 => 5,
        1 => 4,
        2 => 3,
        3 => 0,
    };
    const reach1: usize = switch (template) {
        0, 1 => 3,
        2, 3 => 2,
    };
    const wide1: u5 = switch (template) {
        0 => 7,
        1 => 6,
        2 => 5,
        3 => 6,
    };
    const wide0: u5 = switch (template) {
        0 => 4,
        1 => 3,
        2 => 2,
        3 => 4,
    };
    const mask2: u16 = (@as(u16, 1) << wide2) - 1;
    const mask1: u16 = (@as(u16, 1) << wide1) - 1;
    const mask0: u16 = (@as(u16, 1) << wide0) - 1;

    const width = bitmap.width;
    const row = bitmap.pixels[y * width ..][0..width];
    const above = bitmap.pixels[(y - 1) * width ..][0..width];
    const above2 = bitmap.pixels[(y - 2) * width ..][0..width];
    // The pixels to the right of the first, which are in the windows at the
    // start.
    var w2: u16 = 0;
    var w1: u16 = 0;
    var w0: u16 = 0;
    for (0..@min(reach2 + 1, width)) |i| w2 |= @as(u16, above2[i]) << @intCast(reach2 - i);
    for (0..@min(reach1 + 1, width)) |i| w1 |= @as(u16, above[i]) << @intCast(reach1 - i);
    for (0..width) |x| {
        const context: u16 = if (template == 3)
            (w1 << 4) | w0
        else
            (w2 << (wide1 + wide0)) | (w1 << wide0) | w0;
        const bit = decoder.decode(&states[context]);
        row[x] = bit;
        const next = x + 1;
        if (template != 3) w2 = ((w2 << 1) | (if (next + reach2 < width) above2[next + reach2] else 0)) & mask2;
        w1 = ((w1 << 1) | (if (next + reach1 < width) above[next + reach1] else 0)) & mask1;
        w0 = ((w0 << 1) | bit) & mask0;
    }
}

test {
    _ = arith;
}
