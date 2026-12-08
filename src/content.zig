// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Content-stream syntax (ISO 32000-1:2008, 7.8.2): a sequence of operands
//! followed by an operator. Inline images (`BI` ... `ID` ... `EI`, 8.9.7) are
//! returned as one operation.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const Object = object.Object;

pub const InlineImage = struct {
    dict: object.Dict,
    data: []const u8,
};

pub const Op = struct {
    /// The operator, for example `re`, `Tj`, `'`. `BI` for an inline image.
    name: []const u8,
    operands: []const Object,
    /// Set when `name` is `BI`.
    image: ?InlineImage = null,
};

/// Most operands kept for one operator (operators take at most six, plus the
/// arrays and strings of text operators, which count as one each).
const max_operands = 512;

pub const Scanner = struct {
    p: object.Parser,
    operands: std.ArrayList(Object) = .empty,
    /// How many bytes may still be read again while resynchronising after
    /// damage. Retrying from the next byte after a failed object finds what
    /// follows the damage, but an unterminated string reads to the end of the
    /// stream, so thousands of them would cost the square of the length.
    rescan_left: usize,

    /// `a` is used for strings, arrays and dictionaries; it should be an arena
    /// that lives as long as the operations are used.
    pub fn init(a: Allocator, src: []const u8) Scanner {
        return .{ .p = object.Parser.init(a, src, 0), .rescan_left = 4 * src.len + 65536 };
    }

    /// The next operation, or null at the end. Syntax errors are skipped one
    /// byte at a time, as viewers do.
    pub fn next(self: *Scanner) Allocator.Error!?Op {
        self.operands.clearRetainingCapacity();
        while (true) {
            self.p.skipWs();
            if (self.p.atEnd()) return null;
            const c = self.p.src[self.p.pos];
            if (isOperandStart(c)) {
                const save = self.p.pos;
                const before_depth = self.p.depth;
                const o = self.p.parseObject() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        self.p.depth = before_depth;
                        // Resynchronise after the damage: from the next byte
                        // while the budget lasts, then from where reading failed.
                        const read = self.p.pos - save;
                        if (read <= self.rescan_left) {
                            self.rescan_left -= read;
                            self.p.pos = save + 1;
                        } else {
                            self.rescan_left = 0;
                            self.p.pos = @max(self.p.pos, save + 1);
                        }
                        continue;
                    },
                };
                if (self.operands.items.len < max_operands) try self.operands.append(self.p.a, o);
                continue;
            }
            if (!object.isRegular(c)) {
                // A stray delimiter such as `)` or `>`: skip it.
                self.p.pos += 1;
                continue;
            }
            const start = self.p.pos;
            while (self.p.pos < self.p.src.len and object.isRegular(self.p.src[self.p.pos])) self.p.pos += 1;
            const word = self.p.src[start..self.p.pos];
            if (std.mem.eql(u8, word, "true")) {
                try self.operands.append(self.p.a, .{ .boolean = true });
                continue;
            }
            if (std.mem.eql(u8, word, "false")) {
                try self.operands.append(self.p.a, .{ .boolean = false });
                continue;
            }
            if (std.mem.eql(u8, word, "null")) {
                try self.operands.append(self.p.a, .null);
                continue;
            }
            if (std.mem.eql(u8, word, "BI")) return try self.inlineImage();
            return .{ .name = word, .operands = self.operands.items };
        }
    }

    fn isOperandStart(c: u8) bool {
        return switch (c) {
            '/', '(', '<', '[', '+', '-', '.', '0'...'9' => true,
            else => false,
        };
    }

    /// `BI key value ... ID <data> EI`. The data's length comes from `/L`, or
    /// follows from the image's size if it is not filtered; an `EI` must then
    /// follow it. Otherwise the data ends at an `EI` that stands alone between
    /// white space and is followed by something that looks like the rest of a
    /// content stream, or failing that at the first one that stands alone.
    fn inlineImage(self: *Scanner) Allocator.Error!Op {
        var entries: std.ArrayList(object.Entry) = .empty;
        while (true) {
            self.p.skipWs();
            if (self.p.atEnd()) break;
            if (self.p.src[self.p.pos] != '/') {
                // `ID` ends the dictionary.
                const t = self.p.token() orelse break;
                if (std.mem.eql(u8, t, "ID")) break;
                continue;
            }
            const key = (self.p.parseObject() catch break).asName() orelse continue;
            const value = self.p.parseObject() catch continue;
            try entries.append(self.p.a, .{ .key = expandKey(key), .value = value });
        }
        // One white-space byte follows `ID`.
        if (self.p.pos < self.p.src.len and object.isWhite(self.p.src[self.p.pos])) {
            if (self.p.src[self.p.pos] == '\r' and self.p.pos + 1 < self.p.src.len and self.p.src[self.p.pos + 1] == '\n') self.p.pos += 1;
            self.p.pos += 1;
        }
        const start = self.p.pos;
        const src = self.p.src;
        const dict: object.Dict = .{ .entries = entries.items };
        if (declaredLength(dict)) |len| if (len <= src.len - start) {
            var after = start + len;
            while (after < src.len and object.isWhite(src[after])) after += 1;
            if (isEndMarker(src, after)) {
                self.p.pos = after + 2;
                return .{ .name = "BI", .operands = &.{}, .image = .{ .dict = dict, .data = src[start .. start + len] } };
            }
        };
        var i = start;
        var found: ?usize = null;
        var first: ?usize = null;
        while (i + 1 < src.len) : (i += 1) {
            if (!isEndMarker(src, i)) continue;
            if (i > start and !object.isWhite(src[i - 1])) continue;
            if (first == null) first = i;
            if (!looksLikeContent(src[i + 2 ..])) continue;
            found = i;
            break;
        }
        const marker = found orelse first;
        const end = if (marker) |m| (if (m > start) m - 1 else m) else src.len;
        self.p.pos = if (marker) |m| m + 2 else src.len;
        return .{ .name = "BI", .operands = &.{}, .image = .{ .dict = dict, .data = src[start..@max(start, end)] } };
    }

    /// Whether `EI` is at `i` and is a whole word.
    fn isEndMarker(src: []const u8, i: usize) bool {
        if (i + 1 >= src.len or src[i] != 'E' or src[i + 1] != 'I') return false;
        return i + 2 >= src.len or !object.isRegular(src[i + 2]);
    }

    /// The data length the dictionary gives: `/L` (ISO 32000-2), or for
    /// unfiltered data the rows the image's size calls for.
    fn declaredLength(d: object.Dict) ?usize {
        if (d.get("L") orelse d.get("Length")) |v| {
            const n = v.asInt() orelse return null;
            return std.math.cast(usize, n);
        }
        if (d.has("Filter")) return null;
        const w = positive(d.get("Width")) orelse return null;
        const h = positive(d.get("Height")) orelse return null;
        var components: u64 = 1;
        var bits: u64 = 1;
        const mask = if (d.get("ImageMask")) |m| (m == .boolean and m.boolean) else false;
        if (!mask) {
            bits = positive(d.get("BitsPerComponent")) orelse return null;
            if (bits > 16) return null;
            components = componentsOf(d.get("ColorSpace") orelse return null) orelse return null;
        }
        return std.math.cast(usize, (w * components * bits + 7) / 8 * h);
    }

    /// A size from the dictionary, small enough that products cannot overflow.
    fn positive(o: ?Object) ?u64 {
        const n = (o orelse return null).asInt() orelse return null;
        return if (n > 0 and n <= 1 << 20) @intCast(n) else null;
    }

    /// Components of the colour spaces an inline image can name by itself. A
    /// name defined in the page's resources is not known here.
    fn componentsOf(space: Object) ?u64 {
        const name = switch (space) {
            .name => |n| n,
            .array => |items| {
                if (items.len == 0) return null;
                const family = items[0].asName() orelse return null;
                return if (std.mem.eql(u8, family, "I") or std.mem.eql(u8, family, "Indexed")) 1 else null;
            },
            else => return null,
        };
        const known = [_]struct { []const u8, u64 }{
            .{ "G", 1 },    .{ "DeviceGray", 1 }, .{ "RGB", 3 }, .{ "DeviceRGB", 3 },
            .{ "CMYK", 4 }, .{ "DeviceCMYK", 4 },
        };
        for (known) |k| if (std.mem.eql(u8, name, k[0])) return k[1];
        return null;
    }

    /// True if the next few tokens parse as operands or operators, which is
    /// not the case for most binary data that happens to contain `EI`.
    fn looksLikeContent(rest: []const u8) bool {
        const n = @min(rest.len, 16);
        for (rest[0..n]) |c| {
            // A string or comment may hold any byte.
            if (c == '(' or c == '%') return true;
            if (c >= 128 or (c < 32 and !object.isWhite(c))) return false;
        }
        return true;
    }

    /// Abbreviated inline-image keys (table 93).
    fn expandKey(k: []const u8) []const u8 {
        const pairs = [_][2][]const u8{
            .{ "BPC", "BitsPerComponent" }, .{ "CS", "ColorSpace" }, .{ "D", "Decode" },
            .{ "DP", "DecodeParms" },       .{ "F", "Filter" },      .{ "H", "Height" },
            .{ "IM", "ImageMask" },         .{ "I", "Interpolate" }, .{ "W", "Width" },
        };
        for (pairs) |p| if (std.mem.eql(u8, k, p[0])) return p[1];
        return k;
    }
};

fn collect(a: Allocator, src: []const u8) ![]Op {
    var s = Scanner.init(a, src);
    var ops: std.ArrayList(Op) = .empty;
    while (try s.next()) |op| {
        // Operands live in the scanner's buffer: copy them.
        try ops.append(a, .{ .name = op.name, .operands = try a.dupe(Object, op.operands), .image = op.image });
    }
    return ops.items;
}

test "operators and operands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try collect(arena.allocator(), "q 1 0 0 1 10 20 cm\n/F1 12 Tf (Hi) Tj [(A) -120 (B)] TJ\n10 10 100 50 re f* Q");
    try std.testing.expectEqual(@as(usize, 8), ops.len);
    try std.testing.expectEqualStrings("q", ops[0].name);
    try std.testing.expectEqualStrings("cm", ops[1].name);
    try std.testing.expectEqual(@as(usize, 6), ops[1].operands.len);
    try std.testing.expectEqualStrings("F1", ops[2].operands[0].name);
    try std.testing.expectEqualStrings("Hi", ops[3].operands[0].string);
    try std.testing.expectEqual(@as(usize, 3), ops[4].operands[0].array.len);
    try std.testing.expectEqualStrings("re", ops[5].name);
    try std.testing.expectEqualStrings("f*", ops[6].name);
    try std.testing.expectEqualStrings("Q", ops[7].name);
}

test "quote operators, booleans and null" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try collect(arena.allocator(), "(line) ' 1 2 (x) \" true false null foo");
    try std.testing.expectEqualStrings("'", ops[0].name);
    try std.testing.expectEqualStrings("\"", ops[1].name);
    try std.testing.expectEqual(@as(usize, 3), ops[1].operands.len);
    try std.testing.expectEqualStrings("foo", ops[2].name);
    try std.testing.expectEqual(@as(usize, 3), ops[2].operands.len);
}

test "inline images" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try collect(arena.allocator(), "q BI /W 2 /H 2 /BPC 8 /CS /G ID \x01\x02\x03\x04\nEI Q (after) Tj");
    try std.testing.expectEqual(@as(usize, 4), ops.len);
    try std.testing.expectEqualStrings("BI", ops[1].name);
    const im = ops[1].image.?;
    try std.testing.expectEqual(@as(i64, 2), im.dict.get("Width").?.integer);
    try std.testing.expectEqualStrings("G", im.dict.get("ColorSpace").?.name);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, im.data);
    try std.testing.expectEqualStrings("Q", ops[2].name);
    try std.testing.expectEqualStrings("Tj", ops[3].name);
}

test "inline image data containing EI is not cut short" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try collect(arena.allocator(), "BI /W 4 /H 1 /BPC 8 /CS /G ID a EIx\xff\xfe EI\nQ");
    try std.testing.expectEqualStrings("BI", ops[0].name);
    try std.testing.expectEqualStrings("a EIx\xff\xfe", ops[0].image.?.data);
    try std.testing.expectEqualStrings("Q", ops[1].name);
}

test "damaged streams are skipped, not fatal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try collect(arena.allocator(), ") ] >> (unterminated\n1 2 m 12abc 3 l ((( q");
    var names: usize = 0;
    for (ops) |op| names += op.name.len;
    try std.testing.expect(names > 0); // some operators survive; nothing crashed
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var buf: [256]u8 = undefined;
    for (0..300) |_| {
        for (&buf) |*b| b.* = rnd.int(u8);
        _ = try collect(arena.allocator(), &buf);
    }
}

test "runs of unterminated constructs take memory in proportion to the stream" {
    const n = 20_000;
    for ([_]u8{ '(', '[', '<' }) |opener| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const src = try arena.allocator().alloc(u8, n);
        @memset(src, opener);
        _ = try collect(arena.allocator(), src);
        try std.testing.expect(arena.queryCapacity() < 64 * n);
    }
}

test "scanning resumes after damage, also once the rescan budget is spent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A single unterminated string: every operator after it is still found.
    const one = try collect(a, "(never closed\n1 2 m 3 4 l S");
    try std.testing.expectEqualStrings("S", one[one.len - 1].name);
    try std.testing.expectEqualStrings("l", one[one.len - 2].name);
    // Thousands of them, then well-formed operators after a closing run.
    var src: std.ArrayList(u8) = .empty;
    try src.appendNTimes(a, '(', 5000);
    try src.appendNTimes(a, ')', 5000);
    try src.appendSlice(a, " 5 6 m S");
    const many = try collect(a, src.items);
    try std.testing.expectEqualStrings("S", many[many.len - 1].name);
}

test "inline image: the length is taken from /L or computed for raw data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Raw data that contains " EI " followed by printable text.
    const raw = "\x10 EI AAAAAAAAAAAAAAAAAA";
    for ([_][]const u8{
        "BI /W 23 /H 1 /BPC 8 /CS /G ID " ++ raw ++ "\nEI Q",
        "BI /W 23 /H 1 /BPC 8 /CS /DeviceGray ID " ++ raw ++ "\nEI Q",
        "BI /W 1 /H 1 /F /Fl /L 23 ID " ++ raw ++ "\nEI Q",
        "BI /W 1 /H 1 /F /Fl /Length 23 ID " ++ raw ++ " EI Q",
    }) |src| {
        const ops = try collect(a, src);
        try std.testing.expectEqualStrings(raw, ops[0].image.?.data);
        try std.testing.expectEqualStrings("Q", ops[1].name);
    }
    // Eight pixels of one bit each, as a mask and in an indexed space.
    const mask = try collect(a, "BI /IM true /W 8 /H 2 ID \xff\x00 EI Q");
    try std.testing.expectEqual(@as(usize, 2), mask[0].image.?.data.len);
    // A wrong /L is not believed.
    const wrong = try collect(a, "BI /W 1 /H 1 /F /Fl /L 999 ID abc\nEI Q");
    try std.testing.expectEqualStrings("abc", wrong[0].image.?.data);
}

test "inline image: the end is found before text that is not ASCII" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A filtered image of unknown length, then a string with a WinAnsi byte.
    const ops = try collect(a, "BI /W 1 /H 1 /F /Fl ID abc\nEI Q\nBT (caf\xe9) Tj ET");
    try std.testing.expectEqualStrings("abc", ops[0].image.?.data);
    try std.testing.expectEqualStrings("ET", ops[ops.len - 1].name);
    // Nothing after EI looks like content: the first EI still ends the image.
    const odd = try collect(a, "BI /W 1 /H 1 /F /Fl ID abc\nEI \x01\x02 Q");
    try std.testing.expectEqualStrings("abc", odd[0].image.?.data);
    try std.testing.expectEqualStrings("Q", odd[odd.len - 1].name);
}

test "a long malformed number is not rescanned from every byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try a.alloc(u8, 1 << 20);
    @memset(src, '1');
    src[src.len - 3] = 'a';
    src[src.len - 2] = ' ';
    src[src.len - 1] = 'q';
    const ops = try collect(a, src);
    try std.testing.expectEqualStrings("q", ops[ops.len - 1].name);
}
