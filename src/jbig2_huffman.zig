// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Huffman coding for JBIG2 (ITU-T T.88 annex B): code tables, standard and sent in a code table
//! segment, and a reader of the bits they are decoded from. Written from the text of the
//! standard (decision 0019).

const std = @import("std");
const Allocator = std.mem.Allocator;
const standard = @import("jbig2_tables.zig");

pub const Error = error{
    OutOfMemory,
    /// The data breaks a rule of T.88, or is cut short.
    BadData,
    /// The data uses something that this decoder lacks.
    Unsupported,
};

/// The longest prefix kept. T.88 allows more (a field of 8 bits), but no real table does.
pub const max_prefix = 32;

/// Bits, most significant first, as the Huffman coders read them.
pub const BitReader = struct {
    data: []const u8,
    /// In bits.
    pos: usize = 0,

    pub fn bit(self: *BitReader) Error!u1 {
        if (self.pos >= self.data.len * 8) return error.BadData;
        const value = (self.data[self.pos / 8] >> @intCast(7 - self.pos % 8)) & 1;
        self.pos += 1;
        return @intCast(value);
    }

    /// `count` bits (at most 32) as a number.
    pub fn bits(self: *BitReader, count: u8) Error!u32 {
        std.debug.assert(count <= 32);
        if (count > self.data.len * 8 - @min(self.pos, self.data.len * 8)) return error.BadData;
        var value: u32 = 0;
        for (0..count) |_| value = std.math.shl(u32, value, 1) | try self.bit();
        return value;
    }

    /// Skips to the next byte boundary.
    pub fn alignByte(self: *BitReader) void {
        self.pos = (self.pos + 7) / 8 * 8;
    }

    /// The bytes from the next boundary on.
    pub fn rest(self: *BitReader) []const u8 {
        return self.data[@min((self.pos + 7) / 8, self.data.len)..];
    }
};

pub const Kind = enum { normal, lower, upper, out_of_band };

pub const Line = struct {
    kind: Kind,
    /// 0: the line is not used.
    prefix: u8,
    range: u8,
    /// RANGELOW of B.2.
    low: i64,
};

/// A code table (B.2): its lines, and what is needed to find the line of the next code (B.3
/// makes the codes of each length follow each other, so a code is found by its first and count).
pub const Table = struct {
    lines: []Line,
    /// For each length: the first code, how many codes, and where their lines start in `order`.
    first: [max_prefix + 1]u32 = @splat(0),
    count: [max_prefix + 1]u32 = @splat(0),
    start: [max_prefix + 1]u32 = @splat(0),
    longest: u8 = 0,
    /// Line numbers by prefix length, then number.
    order: []u32,

    pub fn deinit(self: *Table, a: Allocator) void {
        a.free(self.lines);
        a.free(self.order);
        self.* = undefined;
    }

    /// Standard table B.`number`, 1 to 15.
    pub fn standard(a: Allocator, number: u8) Error!Table {
        const given = standard_tables[number - 1];
        var lines: std.ArrayList(Line) = .empty;
        errdefer lines.deinit(a);
        var low: i64 = given.low;
        for (given.lines) |entry| {
            try lines.append(a, .{ .kind = .normal, .prefix = entry[0], .range = entry[1], .low = low });
            low += @as(i64, 1) << @intCast(entry[1]);
        }
        try lines.append(a, .{ .kind = .lower, .prefix = given.lower, .range = 32, .low = @as(i64, given.low) - 1 });
        try lines.append(a, .{ .kind = .upper, .prefix = given.upper, .range = 32, .low = low });
        if (given.oob) try lines.append(a, .{ .kind = .out_of_band, .prefix = given.out_of_band, .range = 0, .low = 0 });
        return build(a, try lines.toOwnedSlice(a));
    }

    /// The table that gives each value 0, 1, 2, ... the code of the prefix length at that place
    /// (B.3), as for symbol IDs (7.4.3.1.7) and their run codes. A length of 0 has no code.
    pub fn fromLengths(a: Allocator, lengths: []const u8) Error!Table {
        const lines = try a.alloc(Line, lengths.len);
        for (lines, lengths, 0..) |*line, length, i| line.* = .{ .kind = .normal, .prefix = length, .range = 0, .low = @intCast(i) };
        return build(a, lines);
    }

    /// The table of a code table segment (B.2). `consumed` is how many bytes it took.
    pub fn read(a: Allocator, data: []const u8, max_lines: usize) Error!struct { table: Table, consumed: usize } {
        if (data.len < 9) return error.BadData;
        const flags = data[0];
        if (flags & 0x80 != 0) return error.BadData;
        const oob = flags & 1 != 0;
        const prefix_bits: u8 = ((flags >> 1) & 7) + 1;
        const range_bits: u8 = ((flags >> 4) & 7) + 1;
        const low: i64 = std.mem.readInt(i32, data[1..5], .big);
        const high: i64 = std.mem.readInt(i32, data[5..9], .big);
        var reader: BitReader = .{ .data = data[9..] };
        var lines: std.ArrayList(Line) = .empty;
        errdefer lines.deinit(a);
        var current = low;
        // At least one line, as step 5 of B.2 is a loop that tests at its end.
        while (true) {
            if (lines.items.len >= max_lines) return error.BadData;
            const prefix = try reader.bits(prefix_bits);
            const range = try reader.bits(range_bits);
            // A range of more than 32 bits does not fit the values a table codes.
            if (range > 32) return error.BadData;
            try lines.append(a, .{ .kind = .normal, .prefix = @intCast(prefix), .range = @intCast(range), .low = current });
            current += @as(i64, 1) << @intCast(range);
            if (current >= high) break;
        }
        const lower: u8 = @intCast(try reader.bits(prefix_bits));
        try lines.append(a, .{ .kind = .lower, .prefix = lower, .range = 32, .low = low - 1 });
        const upper: u8 = @intCast(try reader.bits(prefix_bits));
        try lines.append(a, .{ .kind = .upper, .prefix = upper, .range = 32, .low = high });
        if (oob) try lines.append(a, .{ .kind = .out_of_band, .prefix = @intCast(try reader.bits(prefix_bits)), .range = 0, .low = 0 });
        reader.alignByte();
        const table = try build(a, try lines.toOwnedSlice(a));
        return .{ .table = table, .consumed = 9 + reader.pos / 8 };
    }

    /// B.3: the codes, by lengths.
    fn build(a: Allocator, lines: []Line) Error!Table {
        errdefer a.free(lines);
        if (lines.len > std.math.maxInt(u32)) return error.BadData;
        var table: Table = .{ .lines = lines, .order = try a.alloc(u32, lines.len) };
        errdefer a.free(table.order);
        for (lines) |line| {
            if (line.prefix > max_prefix) return error.Unsupported;
            table.count[line.prefix] += 1;
            table.longest = @max(table.longest, line.prefix);
        }
        // Prefix length 0 is a line that is not used.
        table.count[0] = 0;
        var next: u64 = 0;
        var at: u32 = 0;
        for (1..max_prefix + 1) |length| {
            next = (next + table.count[length - 1]) << 1;
            // More codes than the length has would run over into the shorter ones' prefixes.
            if (next + table.count[length] > @as(u64, 1) << @intCast(length)) return error.BadData;
            if (table.count[length] > 0) table.first[length] = @intCast(next);
            table.start[length] = at;
            at += table.count[length];
        }
        var fill: [max_prefix + 1]u32 = @splat(0);
        for (lines, 0..) |line, number| {
            if (line.prefix == 0) continue;
            table.order[table.start[line.prefix] + fill[line.prefix]] = @intCast(number);
            fill[line.prefix] += 1;
        }
        return table;
    }

    /// Whether the table can code the out-of-band value.
    pub fn hasOutOfBand(self: Table) bool {
        for (self.lines) |line| if (line.kind == .out_of_band and line.prefix != 0) return true;
        return false;
    }

    /// The code of line `number`, as its low bits (for tests).
    pub fn code(self: Table, number: usize) ?u32 {
        const line = self.lines[number];
        if (line.prefix == 0) return null;
        var before: u32 = 0;
        for (self.lines[0..number]) |other| before += @intFromBool(other.prefix == line.prefix);
        return self.first[line.prefix] + before;
    }

    /// The next value (B.4), or null for the out-of-band value. Values reach beyond 32 bits only
    /// by the upper range, which is `Error.BadData` past what a table can code.
    pub fn decode(self: Table, reader: *BitReader) Error!?i64 {
        var value: u32 = 0;
        var length: u8 = 0;
        while (length < self.longest) {
            value = (value << 1) | try reader.bit();
            length += 1;
            if (self.count[length] == 0 or value < self.first[length] or value - self.first[length] >= self.count[length]) continue;
            const line = self.lines[self.order[self.start[length] + value - self.first[length]]];
            if (line.kind == .out_of_band) return null;
            const offset: i64 = try reader.bits(line.range);
            return switch (line.kind) {
                .lower => line.low - offset,
                else => line.low + offset,
            };
        }
        return error.BadData;
    }
};

/// The symbol ID code lengths of a text region (7.4.3.1.7, steps 1 to 6): `count` of them, run
/// length coded, and then the reader is on a byte boundary. Free the result with `a`.
pub fn readSymbolLengths(a: Allocator, reader: *BitReader, count: usize) Error![]u8 {
    var run_lengths: [35]u8 = undefined;
    for (&run_lengths) |*length| length.* = @intCast(try reader.bits(4));
    var runs = try Table.fromLengths(a, &run_lengths);
    defer runs.deinit(a);
    const out = try a.alloc(u8, count);
    errdefer a.free(out);
    var at: usize = 0;
    while (at < count) {
        const run: i64 = (try runs.decode(reader)) orelse return error.BadData;
        var value: u8 = 0;
        var repeat: usize = 1;
        switch (run) {
            0...31 => value = @intCast(run),
            32 => {
                if (at == 0) return error.BadData;
                value = out[at - 1];
                repeat = try reader.bits(2) + 3;
            },
            33 => repeat = try reader.bits(3) + 3,
            34 => repeat = try reader.bits(7) + 11,
            else => return error.BadData,
        }
        if (repeat > count - at) return error.BadData;
        @memset(out[at..][0..repeat], value);
        at += repeat;
    }
    reader.alignByte();
    return out;
}

const standard_tables = standard.tables;

// ---- tests ---------------------------------------------------------------------------------

const testing = std.testing;

fn codeString(a: Allocator, table: Table, number: usize) ![]const u8 {
    const line = table.lines[number];
    const value = table.code(number) orelse return "";
    const out = try a.alloc(u8, line.prefix);
    for (out, 0..) |*c, i| c.* = '0' + @as(u8, @intCast((value >> @intCast(line.prefix - 1 - i)) & 1));
    return out;
}

test "the codes that B.3 makes are those that the standard prints, for all fifteen tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (1..16) |number| {
        const table = try Table.standard(a, @intCast(number));
        const printed = standard_tables[number - 1].printed;
        // Normal lines, then the lower and upper ranges (empty if the table has none), then out of band.
        const normal = standard_tables[number - 1].lines.len;
        for (0..normal) |i| try testing.expectEqualStrings(printed[i], try codeString(a, table, i));
        try testing.expectEqualStrings(printed[normal], try codeString(a, table, normal));
        try testing.expectEqualStrings(printed[normal + 1], try codeString(a, table, normal + 1));
        if (standard_tables[number - 1].oob) try testing.expectEqualStrings(printed[normal + 2], try codeString(a, table, normal + 2));
    }
}

/// Writes `value` with `table` (or OOB for null), for the tests.
fn put(a: Allocator, out: *std.ArrayList(u1), table: Table, value: ?i64) !void {
    for (table.lines, 0..) |line, number| {
        if (line.prefix == 0) continue;
        var offset: i64 = 0;
        switch (line.kind) {
            .out_of_band => {
                if (value != null) continue;
            },
            .normal => {
                const v = value orelse continue;
                if (v < line.low or v >= line.low + (@as(i64, 1) << @intCast(line.range))) continue;
                offset = v - line.low;
            },
            .lower => {
                const v = value orelse continue;
                if (v > line.low or line.low - v > std.math.maxInt(u32)) continue;
                offset = line.low - v;
            },
            .upper => {
                const v = value orelse continue;
                if (v < line.low or v - line.low > std.math.maxInt(u32)) continue;
                offset = v - line.low;
            },
        }
        const c = table.code(number).?;
        for (0..line.prefix) |i| try out.append(a, @intCast((c >> @intCast(line.prefix - 1 - i)) & 1));
        for (0..line.range) |i| try out.append(a, @intCast((offset >> @intCast(line.range - 1 - i)) & 1));
        return;
    }
    return error.TestUnexpectedResult;
}

fn pack(a: Allocator, bits: []const u1) ![]u8 {
    const out = try a.alloc(u8, (bits.len + 7) / 8);
    @memset(out, 0);
    for (bits, 0..) |b, i| out[i / 8] |= @as(u8, b) << @intCast(7 - i % 8);
    return out;
}

test "every standard table decodes what it codes, at the edges of each of its lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (1..16) |number| {
        const table = try Table.standard(a, @intCast(number));
        var values: std.ArrayList(?i64) = .empty;
        for (table.lines) |line| switch (line.kind) {
            .normal => {
                try values.append(a, line.low);
                try values.append(a, line.low + (@as(i64, 1) << @intCast(line.range)) - 1);
            },
            .lower => if (line.prefix != 0) {
                try values.append(a, line.low);
                try values.append(a, line.low - 12345);
            },
            .upper => if (line.prefix != 0) {
                try values.append(a, line.low);
                try values.append(a, line.low + 99999);
            },
            .out_of_band => try values.append(a, null),
        };
        var bits: std.ArrayList(u1) = .empty;
        for (values.items) |v| try put(a, &bits, table, v);
        var reader: BitReader = .{ .data = try pack(a, bits.items) };
        for (values.items) |v| try testing.expectEqual(v, try table.decode(&reader));
    }
}

test "the table of B.4's example is table B.1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent = [_]u8{ 0x42, 0, 0, 0, 0, 0, 0x01, 0x01, 0x10, 0x49, 0x23, 0x81, 0x80 };
    const made = try Table.read(a, &sent, 100);
    try testing.expectEqual(sent.len, made.consumed);
    const known = try Table.standard(a, 1);
    try testing.expectEqual(known.lines.len, made.table.lines.len);
    for (known.lines, made.table.lines, 0..) |x, y, i| {
        try testing.expectEqual(x.prefix, y.prefix);
        try testing.expectEqual(x.range, y.range);
        try testing.expectEqual(x.kind, y.kind);
        if (x.prefix != 0) try testing.expectEqual(x.low, y.low);
        try testing.expectEqual(known.code(i), made.table.code(i));
    }
}

test "tables that cannot be right are refused, and short data too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent = [_]u8{ 0x42, 0, 0, 0, 0, 0, 0x01, 0x01, 0x10, 0x49, 0x23, 0x81, 0x80 };
    // Cut short, at every length.
    for (0..sent.len) |n| try testing.expectError(error.BadData, Table.read(a, sent[0..n], 100));
    // The reserved bit.
    var bad = sent;
    bad[0] |= 0x80;
    try testing.expectError(error.BadData, Table.read(a, &bad, 100));
    // Too many lines for the limit, and a range of more than 32 bits (HTRS of 6 bits: 0x62).
    try testing.expectError(error.BadData, Table.read(a, &sent, 2));
    // Three lines of prefix length 1 cannot all have codes (HTPS 2, HTRS 1; lines 01 0, 01 0, 01 0).
    const over = [_]u8{ 0x02, 0, 0, 0, 0, 0, 0, 0, 3, 0x49, 0x00 };
    try testing.expectError(error.BadData, Table.read(a, &over, 100));
}

test "bits past the end are an error, and decoding a code that is no line's is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Table B.1 has all its codes; one with a code left over: B.2 has 111110 and 111111 only.
    const table = try Table.standard(a, 2);
    var cut: BitReader = .{ .data = &.{0b1111_0000} };
    try testing.expectError(error.BadData, table.decode(&cut));
    var reader: BitReader = .{ .data = &.{0xFF} };
    try testing.expectEqual(@as(?i64, null), try table.decode(&reader));
    try testing.expectError(error.BadData, reader.bits(3));
}

test "lengths make codes by B.3: the symbol ID table and its run codes of 7.4.3.1.7's first example" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The code lengths of the 35 run codes, and the codes the standard gives to those that have one.
    const lengths = [_]u8{ 5, 0, 0, 3, 3, 5, 3, 2, 5, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 5, 0 };
    const table = try Table.fromLengths(a, &lengths);
    const expected = [_]struct { usize, []const u8 }{
        .{ 0, "11100" }, .{ 3, "010" },   .{ 4, "011" }, .{ 5, "11101" }, .{ 6, "100" },
        .{ 7, "00" },    .{ 8, "11110" }, .{ 9, "101" }, .{ 32, "110" },  .{ 33, "11111" },
    };
    for (expected) |e| try testing.expectEqualStrings(e[1], try codeString(a, table, e[0]));
    try testing.expectEqual(@as(?u32, null), table.code(1));
}

test "the symbol ID table of 7.4.3.1.7's first example reads to its code lengths" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent = [_]u8{
        0x50, 0x03, 0x35, 0x32, 0x53, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x35, 0x0F, 0x8B, 0x30, 0x9E, 0xB8, 0x5F, 0x1D, 0xD2, 0x83, 0x00,
    };
    const expected = [_]u8{ 0, 0, 0, 9, 6, 6, 6, 6, 3, 4, 4, 4, 4, 4, 4, 0, 7, 9, 8, 7, 5, 5, 5, 5, 5, 5, 3, 6, 7, 4, 7, 7 };
    var reader: BitReader = .{ .data = &sent };
    const lengths = try readSymbolLengths(a, &reader, 32);
    try testing.expectEqualSlices(u8, &expected, lengths);
    try testing.expectEqual(sent.len * 8, reader.pos);
    // Cut short at any length, a repeat of nothing, and a run past the count.
    for (0..sent.len) |n| {
        var cut: BitReader = .{ .data = sent[0..n] };
        try testing.expectError(error.BadData, readSymbolLengths(a, &cut, 32));
    }
    var short: BitReader = .{ .data = &sent };
    try testing.expectError(error.BadData, readSymbolLengths(a, &short, 2));
}

test "a table sent that breaks the rules of B.2 is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One line of prefix 1 and range 1, the lower range of prefix 2 and the upper of prefix 2.
    const good = "\x02\x00\x00\x00\x00\x00\x00\x00\x02\x76";
    const read = try Table.read(a, good, 10);
    try testing.expectEqual(@as(usize, 10), read.consumed);
    // The lower range line starts below the first value, by one.
    var bits: std.ArrayList(u1) = .empty;
    try bits.appendSlice(a, &.{ 1, 0 });
    try bits.appendNTimes(a, 0, 32);
    var reader: BitReader = .{ .data = try pack(a, bits.items) };
    try testing.expectEqual(@as(?i64, -1), try read.table.decode(&reader));
    // Cut short; the reserved top bit; more lines than allowed.
    try testing.expectError(error.BadData, Table.read(a, good[0..8], 10));
    try testing.expectError(error.BadData, Table.read(a, "\x82" ++ good[1..], 10));
    try testing.expectError(error.BadData, Table.read(a, good, 0));
    // Ten values by lines of one: more lines than 2 allows.
    try testing.expectError(error.BadData, Table.read(a, "\x00\x00\x00\x00\x00\x00\x00\x00\x0a\x00\x00\x00", 2));
    // A range of 33 bits (6 bits wide fields): 1, 100001, then lower and upper.
    try testing.expectError(error.BadData, Table.read(a, "\x50\x00\x00\x00\x00\x00\x00\x00\x01\xc2\x00", 10));
    // A prefix of 33 bits (6 bits wide fields).
    try testing.expectError(error.Unsupported, Table.read(a, "\x0a\x00\x00\x00\x00\x00\x00\x00\x01\x86\x00\x00\x00", 10));
}

test "the lower range of a standard table starts one below its first line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // B.3 has its lower range at prefix 11111111, for -257 and below.
    const table = try Table.standard(a, 3);
    var bits: std.ArrayList(u1) = .empty;
    try bits.appendNTimes(a, 1, 8);
    try bits.appendNTimes(a, 0, 32);
    var reader: BitReader = .{ .data = try pack(a, bits.items) };
    try testing.expectEqual(@as(?i64, -257), try table.decode(&reader));
}

test "symbol ID lengths that repeat nothing, or past the end, are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Only run code 32 has a code (one bit, 0), then 2 bits: a repeat with no length before it.
    var bits: std.ArrayList(u1) = .empty;
    for (0..35) |i| try bits.appendSlice(a, if (i == 32) &[4]u1{ 0, 0, 0, 1 } else &[4]u1{ 0, 0, 0, 0 });
    try bits.appendSlice(a, &.{ 0, 0, 0 });
    var reader: BitReader = .{ .data = try pack(a, bits.items) };
    try testing.expectError(error.BadData, readSymbolLengths(a, &reader, 8));
    // Only run code 33 (zeros, 3 to 10): 3 bits of 7, asking for 10 where 5 are left.
    bits.clearRetainingCapacity();
    for (0..35) |i| try bits.appendSlice(a, if (i == 33) &[4]u1{ 0, 0, 0, 1 } else &[4]u1{ 0, 0, 0, 0 });
    try bits.appendSlice(a, &.{ 0, 1, 1, 1 });
    reader = .{ .data = try pack(a, bits.items) };
    try testing.expectError(error.BadData, readSymbolLengths(a, &reader, 5));
    // The same with room: 10 zeros.
    reader = .{ .data = try pack(a, bits.items) };
    const ten = try readSymbolLengths(a, &reader, 10);
    try testing.expectEqual(@as(usize, 10), ten.len);
}
