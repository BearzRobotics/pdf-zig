// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! JPEG decoding (ITU-T T.81) with Huffman coding, 8 bits per sample, in the
//! sequential and progressive modes (decision 0028). Arithmetic coding, the
//! lossless and hierarchical modes and 12-bit samples are `error.Unsupported`.
//!
//! `parse` reads the markers and decodes the coefficients of every scan. Data
//! is hostile: sizes are checked before memory is taken, and the number of
//! scans is bounded.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Not a JPEG stream, or one that contradicts itself.
    BadData,
    /// A JPEG feature this decoder does not have.
    Unsupported,
    TooLarge,
    OutOfMemory,
};

pub const Options = struct {
    max_pixels: u64 = 128 * 1000 * 1000,
    /// The `/ColorTransform` of a PDF stream, if it has one.
    color_transform: ?bool = null,
};

/// Most scans of one image. Ordinary progressive files have about ten.
pub const max_scans = 100;

/// Zig-zag order: position in the data to position in the block (figure A.6).
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};

/// A Huffman table (annex C), decoded as in figure F.16.
const Huffman = struct {
    /// For each length 1 to 16: the largest code, or -1, and what to add to a
    /// code to find its value.
    max_code: [17]i32 = @splat(-1),
    offset: [17]i32 = @splat(0),
    values: [256]u8 = @splat(0),
    /// Codes of up to 8 bits, by the next 8 bits: length << 8 | value, or 0.
    fast: [256]u16 = @splat(0),

    fn init(counts: *const [16]u8, values: []const u8) Error!Huffman {
        var h: Huffman = .{};
        @memcpy(h.values[0..values.len], values);
        var code: u32 = 0;
        var at: u32 = 0;
        for (counts, 1..) |count, len| {
            if (count > 0) {
                // More codes than the length can hold.
                if (code + count > @as(u32, 1) << @intCast(len)) return error.BadData;
                h.offset[len] = @as(i32, @intCast(at)) - @as(i32, @intCast(code));
                h.max_code[len] = @intCast(code + count - 1);
                if (len <= 8) for (0..count) |i| {
                    const shift: u3 = @intCast(8 - len);
                    const first = (code + i) << shift;
                    @memset(h.fast[first..][0 .. @as(usize, 1) << shift], @as(u16, @intCast(len)) << 8 | values[at + i]);
                };
                code += count;
                at += count;
            }
            code <<= 1;
        }
        return h;
    }
};

/// The bits of an entropy-coded segment. At a marker, or at the end of the
/// data, zero bits follow and `starved` counts them.
const Bits = struct {
    data: []const u8,
    pos: usize,
    buffer: u32 = 0,
    /// Bits in `buffer`, from its top: up to 32.
    count: u6 = 0,
    starved: u32 = 0,

    fn fill(self: *Bits) void {
        while (self.count <= 24) {
            var byte: u8 = 0;
            if (self.pos < self.data.len and self.data[self.pos] != 0xFF) {
                byte = self.data[self.pos];
                self.pos += 1;
            } else if (self.pos + 1 < self.data.len and self.data[self.pos + 1] == 0) {
                // A stuffed zero (B.1.1.5).
                byte = 0xFF;
                self.pos += 2;
            } else self.starved +|= 8;
            self.buffer |= @as(u32, byte) << @intCast(24 - @as(u5, @intCast(self.count)));
            self.count += 8;
        }
    }

    /// The next `n` bits, at most 16.
    fn take(self: *Bits, n: u5) u32 {
        if (n == 0) return 0;
        if (self.count < n) self.fill();
        const v = self.buffer >> @intCast(32 - @as(u6, n));
        self.buffer <<= n;
        self.count -= n;
        return v;
    }

    fn decode(self: *Bits, h: *const Huffman) Error!u8 {
        if (self.count < 16) self.fill();
        const quick = h.fast[self.buffer >> 24];
        if (quick != 0) {
            _ = self.take(@intCast(quick >> 8));
            return @truncate(quick);
        }
        var len: u5 = 9;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(self.buffer >> @intCast(32 - @as(u6, len)));
            if (code <= h.max_code[len]) {
                _ = self.take(len);
                const at = code + h.offset[len];
                if (at < 0 or at > 255) return error.BadData;
                return h.values[@intCast(at)];
            }
        }
        return error.BadData;
    }

    /// `n` bits as a signed value (EXTEND, figure F.12).
    fn signed(self: *Bits, n: u5) i32 {
        if (n == 0) return 0;
        const v: i32 = @intCast(self.take(n));
        return if (v < @as(i32, 1) << (n - 1)) v - (@as(i32, 1) << n) + 1 else v;
    }

    /// Whether more bits were used than the data holds.
    fn ranOut(self: *const Bits) bool {
        return self.starved > self.count;
    }
};

pub const Component = struct {
    id: u8,
    /// Sampling factors, 1 to 4.
    h: u8,
    v: u8,
    /// The quantisation table's number.
    table: u2,
    /// Samples that belong to the image.
    width: u32,
    height: u32,
    /// Blocks stored: whole MCUs.
    blocks_across: u32,
    blocks_down: u32,
    /// 64 coefficients a block, in block order (not zig-zag), not dequantised.
    coefficients: []i16 = &.{},
    /// The prediction of the DC coefficient (F.1.1.5.1).
    previous_dc: i32 = 0,
    /// The table as it was when the component was first scanned.
    quant: [64]u16 = @splat(0),
    scanned: bool = false,

    fn block(self: *Component, x: u32, y: u32) *[64]i16 {
        return self.coefficients[(@as(usize, y) * self.blocks_across + x) * 64 ..][0..64];
    }
};

pub const Frame = struct {
    width: u32 = 0,
    height: u32 = 0,
    progressive: bool = false,
    count: u8 = 0,
    components: [4]Component = undefined,
    h_max: u8 = 1,
    v_max: u8 = 1,
    /// The Adobe marker's colour transform, if there is one.
    adobe: ?u8 = null,
    jfif: bool = false,
    /// The data ended before the image did: some blocks are missing.
    truncated: bool = false,
};

const Parser = struct {
    gpa: Allocator,
    data: []const u8,
    pos: usize = 0,
    options: Options,
    frame: Frame = .{},
    quant: [4]?[64]u16 = @splat(null),
    dc: [4]?Huffman = @splat(null),
    ac: [4]?Huffman = @splat(null),
    restart_interval: u32 = 0,
    scans: u32 = 0,
    /// Scans whose data was reached.
    decoded: u32 = 0,

    fn byte(self: *Parser) Error!u8 {
        if (self.pos >= self.data.len) return error.BadData;
        defer self.pos += 1;
        return self.data[self.pos];
    }

    /// The next marker's code, over any fill bytes and stray data; null at the end.
    fn marker(self: *Parser) ?u8 {
        while (self.pos + 1 < self.data.len) {
            if (self.data[self.pos] == 0xFF) {
                const code = self.data[self.pos + 1];
                if (code != 0 and code != 0xFF) {
                    self.pos += 2;
                    return code;
                }
            }
            self.pos += 1;
        }
        return null;
    }

    /// The body of the marker segment here.
    fn segment(self: *Parser) Error![]const u8 {
        if (self.data.len - self.pos < 2) return error.BadData;
        const len = std.mem.readInt(u16, self.data[self.pos..][0..2], .big);
        if (len < 2 or len > self.data.len - self.pos) return error.BadData;
        defer self.pos += len;
        return self.data[self.pos + 2 .. self.pos + len];
    }

    fn quantTables(self: *Parser, body: []const u8) Error!void {
        var at: usize = 0;
        while (at < body.len) {
            const kind = body[at] >> 4;
            const id = body[at] & 15;
            at += 1;
            const size: usize = if (kind == 0) 64 else 128;
            if (kind > 1 or id > 3 or body.len - at < size) return error.BadData;
            var table: [64]u16 = undefined;
            for (0..64) |i| {
                table[zigzag[i]] = if (kind == 0) body[at + i] else std.mem.readInt(u16, body[at + 2 * i ..][0..2], .big);
            }
            self.quant[id] = table;
            at += size;
        }
    }

    fn huffmanTables(self: *Parser, body: []const u8) Error!void {
        var at: usize = 0;
        while (at < body.len) {
            if (body.len - at < 17) return error.BadData;
            const class = body[at] >> 4;
            const id = body[at] & 15;
            const counts = body[at + 1 ..][0..16];
            at += 17;
            var total: usize = 0;
            for (counts) |n| total += n;
            if (class > 1 or id > 3 or total > 256 or body.len - at < total) return error.BadData;
            const table = try Huffman.init(counts, body[at..][0..total]);
            if (class == 0) self.dc[id] = table else self.ac[id] = table;
            at += total;
        }
    }

    fn startFrame(self: *Parser, body: []const u8, progressive: bool) Error!void {
        const f = &self.frame;
        if (f.count != 0 or body.len < 6) return error.BadData;
        if (body[0] != 8) return error.Unsupported;
        f.height = std.mem.readInt(u16, body[1..3], .big);
        f.width = std.mem.readInt(u16, body[3..5], .big);
        // A height given later, by a DNL marker.
        if (f.height == 0) return error.Unsupported;
        if (f.width == 0) return error.BadData;
        const n = body[5];
        if (n != 1 and n != 3 and n != 4) return error.Unsupported;
        if (body.len < 6 + 3 * @as(usize, n)) return error.BadData;
        if (@as(u64, f.width) * f.height > self.options.max_pixels) return error.TooLarge;
        f.progressive = progressive;
        for (f.components[0..n], 0..) |*c, i| {
            const spec = body[6 + 3 * i ..][0..3];
            const h = spec[1] >> 4;
            const v = spec[1] & 15;
            if (h < 1 or h > 4 or v < 1 or v > 4 or spec[2] > 3) return error.BadData;
            c.* = .{ .id = spec[0], .h = h, .v = v, .table = @intCast(spec[2]), .width = 0, .height = 0, .blocks_across = 0, .blocks_down = 0 };
            f.h_max = @max(f.h_max, h);
            f.v_max = @max(f.v_max, v);
        }
        const mcus_across = std.math.divCeil(u32, f.width, 8 * @as(u32, f.h_max)) catch unreachable;
        const mcus_down = std.math.divCeil(u32, f.height, 8 * @as(u32, f.v_max)) catch unreachable;
        for (f.components[0..n]) |*c| {
            c.width = std.math.divCeil(u32, f.width * c.h, f.h_max) catch unreachable;
            c.height = std.math.divCeil(u32, f.height * c.v, f.v_max) catch unreachable;
            c.blocks_across = mcus_across * c.h;
            c.blocks_down = mcus_down * c.v;
        }
        // Counted one by one, so that `deinit` frees what was made.
        for (f.components[0..n]) |*c| {
            c.coefficients = try self.gpa.alloc(i16, @as(usize, c.blocks_across) * c.blocks_down * 64);
            @memset(c.coefficients, 0);
            f.count += 1;
        }
    }

    const Scan = struct {
        count: u8,
        components: [4]*Component,
        dc: [4]u2,
        ac: [4]u2,
        /// Spectral selection and successive approximation (G.1).
        start: u8,
        end: u8,
        high: u4,
        low: u4,
        /// Blocks still to be skipped by an end-of-band run (G.1.2.2).
        eob_run: u32 = 0,
    };

    fn scan(self: *Parser) Error!void {
        const f = &self.frame;
        self.scans += 1;
        if (f.count == 0 or self.scans > max_scans) return error.BadData;
        const body = try self.segment();
        if (body.len < 1) return error.BadData;
        const n = body[0];
        if (n < 1 or n > f.count or body.len < 4 + 2 * @as(usize, n)) return error.BadData;
        var s: Scan = undefined;
        s.count = n;
        s.eob_run = 0;
        var blocks_in_mcu: u32 = 0;
        for (0..n) |i| {
            const id = body[1 + 2 * i];
            const c = for (f.components[0..f.count]) |*c| {
                if (c.id == id) break c;
            } else return error.BadData;
            s.components[i] = c;
            const tables = body[2 + 2 * i];
            if (tables >> 4 > 3 or tables & 15 > 3) return error.BadData;
            s.dc[i] = @intCast(tables >> 4);
            s.ac[i] = @intCast(tables & 15);
            blocks_in_mcu += @as(u32, c.h) * c.v;
            c.previous_dc = 0;
            if (!c.scanned) {
                c.quant = self.quant[c.table] orelse return error.BadData;
                c.scanned = true;
            }
        }
        // B.2.3: at most ten blocks in an MCU.
        if (n > 1 and blocks_in_mcu > 10) return error.BadData;
        const tail = body[1 + 2 * @as(usize, n) ..];
        s.start = tail[0];
        s.end = tail[1];
        s.high = @intCast(tail[2] >> 4);
        s.low = @intCast(tail[2] & 15);
        if (f.progressive) {
            if (s.end > 63 or s.start > s.end or s.low > 13 or (s.high != 0 and s.high != s.low + 1)) return error.BadData;
            // DC apart from AC, and AC for one component at a time.
            if (s.start == 0 and s.end != 0) return error.BadData;
            if (s.start != 0 and n != 1) return error.BadData;
        } else {
            // Sequential files give these, and some give them wrongly.
            s.start = 0;
            s.end = 63;
            s.high = 0;
            s.low = 0;
        }
        for (0..n) |i| {
            if (s.start == 0 and s.high == 0 and self.dc[s.dc[i]] == null) return error.BadData;
            if (s.end != 0 and self.ac[s.ac[i]] == null) return error.BadData;
        }

        var bits: Bits = .{ .data = self.data, .pos = self.pos };
        self.decoded += 1;
        // An MCU of one component is one block (A.2.2).
        const lone = s.components[0];
        const across = if (n == 1) (lone.width + 7) / 8 else lone.blocks_across / lone.h;
        const down = if (n == 1) (lone.height + 7) / 8 else lone.blocks_down / lone.v;
        const total = @as(u64, across) * down;
        var mcu: u64 = 0;
        var restart: u8 = 0;
        while (mcu < total) : (mcu += 1) {
            if (self.restart_interval != 0 and mcu != 0 and mcu % self.restart_interval == 0) {
                if (!restartAt(&bits, restart)) {
                    f.truncated = true;
                    break;
                }
                restart = (restart + 1) & 7;
                s.eob_run = 0;
                for (s.components[0..n]) |c| c.previous_dc = 0;
            }
            const x: u32 = @intCast(mcu % across);
            const y: u32 = @intCast(mcu / across);
            if (n == 1) {
                try self.decodeBlock(&bits, &s, 0, lone.block(x, y));
            } else for (s.components[0..n], 0..) |c, i| {
                for (0..c.v) |by| for (0..c.h) |bx| {
                    try self.decodeBlock(&bits, &s, i, c.block(x * c.h + @as(u32, @intCast(bx)), y * c.v + @as(u32, @intCast(by))));
                };
            }
            if (bits.ranOut()) {
                f.truncated = true;
                break;
            }
        }
        // Where the entropy-coded data ends is found by the next marker.
        self.pos = bits.pos;
    }

    /// Passes the restart marker `RSTn` that must come here (E.2.4).
    fn restartAt(bits: *Bits, n: u8) bool {
        var at = bits.pos;
        while (at + 1 < bits.data.len) : (at += 1) {
            if (bits.data[at] != 0xFF) continue;
            const code = bits.data[at + 1];
            if (code == 0xFF) continue;
            if (code == 0xD0 + @as(u8, n)) {
                bits.* = .{ .data = bits.data, .pos = at + 2 };
                return true;
            }
            // A stuffed zero is data; any other marker ends the scan.
            if (code != 0) return false;
        }
        return false;
    }

    fn decodeBlock(self: *Parser, bits: *Bits, s: *Scan, i: usize, block: *[64]i16) Error!void {
        const c = s.components[i];
        if (self.frame.progressive) {
            if (s.start != 0) {
                const table = &self.ac[s.ac[i]].?;
                return if (s.high == 0) acFirst(bits, s, table, block) else acRefine(bits, s, table, block);
            }
            if (s.high == 0) return self.dcFirst(bits, c, s.dc[i], s.low, block);
            // One more bit of the DC coefficient (G.1.2.1).
            if (bits.take(1) == 1) block[0] |= @as(i16, 1) << s.low;
        } else {
            try self.dcFirst(bits, c, s.dc[i], 0, block);
            const table = &self.ac[s.ac[i]].?;
            var k: usize = 1;
            while (k < 64) : (k += 1) {
                const rs = try bits.decode(table);
                const size: u5 = @intCast(rs & 15);
                const zeros = rs >> 4;
                if (size == 0) {
                    if (zeros != 15) break;
                    k += 15;
                    continue;
                }
                k += zeros;
                if (k > 63) return error.BadData;
                block[zigzag[k]] = clamp(bits.signed(size));
            }
        }
    }

    /// The first scan of a band of AC coefficients (G.1.2.2).
    fn acFirst(bits: *Bits, s: *Scan, table: *const Huffman, block: *[64]i16) Error!void {
        if (s.eob_run > 0) {
            s.eob_run -= 1;
            return;
        }
        var k: usize = s.start;
        while (k <= s.end) : (k += 1) {
            const rs = try bits.decode(table);
            const size: u5 = @intCast(rs & 15);
            const zeros: u5 = @intCast(rs >> 4);
            if (size == 0) {
                if (zeros != 15) {
                    // This block and the ones after it end here.
                    s.eob_run = (@as(u32, 1) << zeros) + bits.take(zeros) - 1;
                    return;
                }
                k += 15;
                continue;
            }
            k += zeros;
            if (k > s.end) return error.BadData;
            block[zigzag[k]] = clamp(@as(i64, bits.signed(size)) << s.low);
        }
    }

    /// A later scan of a band, which adds one bit (G.1.2.3): a correction bit
    /// for each coefficient that is not zero yet, and new ones of size one.
    fn acRefine(bits: *Bits, s: *Scan, table: *const Huffman, block: *[64]i16) Error!void {
        const one = @as(i16, 1) << s.low;
        var k: usize = s.start;
        if (s.eob_run == 0) {
            while (k <= s.end) : (k += 1) {
                const rs = try bits.decode(table);
                const size = rs & 15;
                var zeros = rs >> 4;
                var new: i16 = 0;
                if (size != 0) {
                    if (size != 1) return error.BadData;
                    new = if (bits.take(1) == 1) one else -one;
                } else if (zeros != 15) {
                    s.eob_run = (@as(u32, 1) << @intCast(zeros)) + bits.take(@intCast(zeros));
                    break;
                }
                // On to the zero coefficient that is `zeros` zeros further.
                while (k <= s.end) : (k += 1) {
                    const at = &block[zigzag[k]];
                    if (at.* != 0) {
                        correct(bits, at, one);
                    } else if (zeros == 0) break else zeros -= 1;
                }
                if (new != 0) {
                    if (k > s.end) return error.BadData;
                    block[zigzag[k]] = new;
                }
            }
        }
        if (s.eob_run > 0) {
            while (k <= s.end) : (k += 1) {
                const at = &block[zigzag[k]];
                if (at.* != 0) correct(bits, at, one);
            }
            s.eob_run -= 1;
        }
    }

    fn correct(bits: *Bits, at: *i16, one: i16) void {
        if (bits.take(1) == 0 or at.* & one != 0) return;
        at.* = if (at.* > 0) at.* +| one else at.* -| one;
    }

    /// The DC coefficient as a difference from the one before (F.2.2.1).
    fn dcFirst(self: *Parser, bits: *Bits, c: *Component, table: u2, low: u4, block: *[64]i16) Error!void {
        const size = try bits.decode(&self.dc[table].?);
        if (size > 15) return error.BadData;
        c.previous_dc = std.math.clamp(c.previous_dc + bits.signed(@intCast(size)), -32768, 32767);
        block[0] = clamp(@as(i64, c.previous_dc) << low);
    }

    fn clamp(v: i64) i16 {
        return @intCast(std.math.clamp(v, -32768, 32767));
    }

    fn run(self: *Parser) Error!void {
        if ((try self.byte()) != 0xFF or (try self.byte()) != 0xD8) return error.BadData;
        while (self.marker()) |code| switch (code) {
            // End of image.
            0xD9 => break,
            0xDB => try self.quantTables(try self.segment()),
            0xC4 => try self.huffmanTables(try self.segment()),
            0xC0, 0xC1 => try self.startFrame(try self.segment(), false),
            0xC2 => try self.startFrame(try self.segment(), true),
            // The other kinds of frame.
            0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.Unsupported,
            0xDD => {
                const body = try self.segment();
                if (body.len < 2) return error.BadData;
                self.restart_interval = std.mem.readInt(u16, body[0..2], .big);
            },
            0xDA => try self.scan(),
            0xE0 => {
                const body = try self.segment();
                if (std.mem.startsWith(u8, body, "JFIF\x00")) self.frame.jfif = true;
            },
            0xEE => {
                const body = try self.segment();
                if (body.len >= 12 and std.mem.startsWith(u8, body, "Adobe")) self.frame.adobe = body[11];
            },
            // Markers without a body.
            0x01, 0xD0...0xD8 => {},
            else => _ = try self.segment(),
        } else self.frame.truncated = true;
        const f = &self.frame;
        if (self.scans == 0) return error.BadData;
        for (f.components[0..f.count]) |c| if (!c.scanned) {
            f.truncated = true;
        };
    }
};

/// The coefficients of a JPEG stream. Free with `free`.
pub fn parse(gpa: Allocator, data: []const u8, options: Options) Error!*Frame {
    const p = try gpa.create(Parser);
    defer gpa.destroy(p);
    p.* = .{ .gpa = gpa, .data = data, .options = options };
    errdefer freeComponents(gpa, &p.frame);
    // A segment that is cut off after the first scan leaves an image to show.
    p.run() catch |err| {
        if (err != error.BadData or p.decoded == 0) return err;
        p.frame.truncated = true;
    };
    const out = try gpa.create(Frame);
    out.* = p.frame;
    return out;
}

fn freeComponents(gpa: Allocator, f: *Frame) void {
    for (f.components[0..f.count]) |c| gpa.free(c.coefficients);
}

pub fn free(gpa: Allocator, f: *Frame) void {
    freeComponents(gpa, f);
    gpa.destroy(f);
}

pub const Image = struct {
    width: u32,
    height: u32,
    /// Components of each pixel: 1, 3 or 4.
    ncomp: u8,
    /// One byte a sample, interleaved, rows top to bottom.
    samples: []u8,
    /// The data ended early or was damaged: part of the image is grey or wrong.
    truncated: bool,
};

/// Decodes to samples, allocated from `gpa` (the caller frees `samples`).
/// Three components come out as RGB and four as CMYK, by the Adobe marker,
/// else `options.color_transform`, else what ISO 32000-1 table 13 says.
pub fn decode(gpa: Allocator, data: []const u8, options: Options) Error!Image {
    const f = try parse(gpa, data, options);
    defer free(gpa, f);
    const n: usize = f.count;
    const width: usize = f.width;
    const out = try gpa.alloc(u8, width * f.height * n);
    errdefer gpa.free(out);

    var planes: [4][]u8 = undefined;
    var made: usize = 0;
    defer for (planes[0..made]) |done| gpa.free(done);
    for (f.components[0..n], 0..) |*c, i| {
        planes[i] = try planeOf(gpa, c);
        made += 1;
    }

    // One row of each component, at full width.
    const rows = try gpa.alloc(u8, width * n);
    defer gpa.free(rows);
    const sums = try gpa.alloc(u16, width);
    defer gpa.free(sums);
    const transform = transformed(f, options.color_transform);
    for (0..f.height) |y| {
        for (f.components[0..n], 0..) |*c, i| upsample(rows[i * width ..][0..width], sums, planes[i], c, f, y);
        const to = out[y * width * n ..][0 .. width * n];
        if (n == 1) {
            @memcpy(to, rows);
            continue;
        }
        if (n == 3 and transform) {
            for (rows[0..width], rows[width..][0..width], rows[2 * width ..][0..width], 0..) |l, b, r, x| {
                to[x * 3 ..][0..3].* = rgb(l, b, r);
            }
            continue;
        }
        for (0..width) |x| {
            var v: [4]u8 = undefined;
            for (0..n) |i| v[i] = rows[i * width + x];
            if (transform) {
                v[0..3].* = rgb(v[0], v[1], v[2]);
                // YCCK holds the complement of CMY.
                if (n == 4) for (v[0..3]) |*b| {
                    b.* = 255 - b.*;
                };
            }
            @memcpy(to[x * n ..][0..n], v[0..n]);
        }
    }
    return .{ .width = f.width, .height = f.height, .ncomp = f.count, .samples = out, .truncated = f.truncated };
}

/// YCbCr to RGB, as the JFIF specification gives it.
inline fn rgb(y: u8, cb: u8, cr: u8) [3]u8 {
    const luma: i32 = y;
    const blue: i32 = @as(i32, cb) - 128;
    const red: i32 = @as(i32, cr) - 128;
    return .{
        sample(luma + ((91881 * red + 32768) >> 16)),
        sample(luma + ((-22554 * blue - 46802 * red + 32768) >> 16)),
        sample(luma + ((116130 * blue + 32768) >> 16)),
    };
}

fn sample(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Whether the components are YCbCr (or YCCK).
fn transformed(f: *const Frame, asked: ?bool) bool {
    if (f.count == 1) return false;
    if (f.adobe) |t| return if (f.count == 3) t != 0 else t == 2;
    if (asked) |t| return t;
    if (f.count == 4) return false;
    if (f.jfif) return true;
    const c = &f.components;
    return !(c[0].id == 'R' and c[1].id == 'G' and c[2].id == 'B');
}

/// A component's samples, `blocks_across * 8` to a row.
fn planeOf(gpa: Allocator, c: *Component) Error![]u8 {
    const stride = @as(usize, c.blocks_across) * 8;
    const out = try gpa.alloc(u8, stride * c.blocks_down * 8);
    for (0..c.blocks_down) |by| for (0..c.blocks_across) |bx| {
        idct(c.block(@intCast(bx), @intCast(by)), &c.quant, out[by * 8 * stride + bx * 8 ..], stride);
    };
    return out;
}

/// `cos((2n+1)kπ/16) * C(k) / 2` for n 0 to 3, in 13-bit fixed point (A.3.3).
const basis: [4][8]i64 = blk: {
    @setEvalBranchQuota(10000);
    var t: [4][8]i64 = undefined;
    for (0..4) |n| for (0..8) |k| {
        const scale: f64 = if (k == 0) 0.5 / @sqrt(2.0) else 0.5;
        const angle: f64 = @as(f64, @floatFromInt((2 * n + 1) * k)) * std.math.pi / 16.0;
        t[n][k] = @intFromFloat(@round(@cos(angle) * scale * 8192.0));
    };
    break :blk t;
};

/// One dimension: eight frequencies to eight samples, the even and the odd
/// ones apart, which the mirrored halves share.
fn idctRow(in: [8]i64, comptime shift: u6) [8]i64 {
    var out: [8]i64 = undefined;
    const round: i64 = 1 << (shift - 1);
    for (0..4) |n| {
        const b = &basis[n];
        const even = b[0] * in[0] + b[2] * in[2] + b[4] * in[4] + b[6] * in[6] + round;
        const odd = b[1] * in[1] + b[3] * in[3] + b[5] * in[5] + b[7] * in[7];
        out[n] = (even + odd) >> shift;
        out[7 - n] = (even - odd) >> shift;
    }
    return out;
}

/// Dequantises a block and writes its 8 by 8 samples.
fn idct(block: *const [64]i16, quant: *const [64]u16, out: []u8, stride: usize) void {
    var columns: [8][8]i64 = undefined;
    for (0..8) |x| {
        // Most columns hold nothing but, at most, their first coefficient:
        // eight times the same value then, and the same one the sums give.
        var rest: i16 = 0;
        inline for (1..8) |k| rest |= block[k * 8 + x];
        if (rest == 0) {
            const first = std.math.clamp(@as(i64, block[x]) * quant[x], -1 << 20, 1 << 20);
            columns[x] = @splat((basis[0][0] * first + (1 << 9)) >> 10);
            continue;
        }
        var in: [8]i64 = undefined;
        for (0..8) |k| {
            // Far beyond what an 8-bit image holds, and small enough for the sums.
            in[k] = std.math.clamp(@as(i64, block[k * 8 + x]) * quant[k * 8 + x], -1 << 20, 1 << 20);
        }
        // Three bits are kept for the second pass.
        columns[x] = idctRow(in, 10);
    }
    for (0..8) |y| {
        var in: [8]i64 = undefined;
        for (0..8) |x| in[x] = columns[x][y];
        const row = idctRow(in, 16);
        for (0..8) |x| out[y * stride + x] = @intCast(std.math.clamp(row[x] + 128, 0, 255));
    }
}

/// Row `y` of a component at the image's width. A component of half the width
/// or height is interpolated with weights 3 and 1 (the sample centres of the
/// JFIF convention), as libjpeg does by default; other factors repeat samples.
fn upsample(into: []u8, sums: []u16, samples: []const u8, c: *const Component, f: *const Frame, y: usize) void {
    const stride = @as(usize, c.blocks_across) * 8;
    const width: usize = c.width;
    const wide = @as(u32, c.h) * 2 == f.h_max and width > 2;
    const tall = @as(u32, c.v) * 2 == f.v_max;
    const row: usize = y * c.v / f.v_max;
    const near = samples[row * stride ..][0..width];
    if (!wide and !tall) {
        if (c.h == f.h_max) {
            @memcpy(into, near[0..into.len]);
        } else for (into, 0..) |*out, x| out.* = near[x * c.h / f.h_max];
        return;
    }
    // Four times the sample, between the two rows if the height is halved.
    const odd = y & 1 == 1;
    const other = if (!tall) row else if (odd) @min(row + 1, c.height - 1) else row -| 1;
    const far = samples[other * stride ..][0..width];
    for (sums[0..width], near, far) |*s, a, b| s.* = if (tall) @as(u16, a) * 3 + b else @as(u16, a) * 4;
    if (!wide) {
        for (into, 0..) |*out, x| out.* = @intCast((sums[x * c.h / f.h_max] + @as(u16, if (odd) 2 else 1)) >> 2);
        return;
    }
    // The two roundings alternate, so that they do not add up.
    const down: [2]u16 = if (tall) .{ 8, 7 } else .{ 4, 8 };
    for (into, 0..) |*out, x| {
        const at = x / 2;
        const beside = if (x & 1 == 0) at -| 1 else @min(at + 1, width - 1);
        out.* = @intCast((sums[at] * 3 + sums[beside] + down[x & 1]) >> 4);
    }
}

test {
    _ = @import("jpeg_tests.zig");
}
