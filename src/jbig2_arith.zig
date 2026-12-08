// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The arithmetic decoder of JBIG2 (ITU-T T.88 (08/2018), annex E) and its
//! integer decoding procedures (annex A).

const std = @import("std");

/// One context's adaptive state: the index into the probability table (`I`) in
/// the upper bits and the more probable symbol (`MPS`) in the lowest. Zero is
/// the state that statistics are reset to (E.3.7).
pub const State = u8;

pub const Row = struct { qe: u16, nmps: u8, nlps: u8, swap: u1 };

fn row(qe: u16, nmps: u8, nlps: u8, swap: u1) Row {
    return .{ .qe = qe, .nmps = nmps, .nlps = nlps, .swap = swap };
}

/// Table E.1.
pub const table = [47]Row{
    row(0x5601, 1, 1, 1),   row(0x3401, 2, 6, 0),   row(0x1801, 3, 9, 0),   row(0x0AC1, 4, 12, 0),
    row(0x0521, 5, 29, 0),  row(0x0221, 38, 33, 0), row(0x5601, 7, 6, 1),   row(0x5401, 8, 14, 0),
    row(0x4801, 9, 14, 0),  row(0x3801, 10, 14, 0), row(0x3001, 11, 17, 0), row(0x2401, 12, 18, 0),
    row(0x1C01, 13, 20, 0), row(0x1601, 29, 21, 0), row(0x5601, 15, 14, 1), row(0x5401, 16, 14, 0),
    row(0x5101, 17, 15, 0), row(0x4801, 18, 16, 0), row(0x3801, 19, 17, 0), row(0x3401, 20, 18, 0),
    row(0x3001, 21, 19, 0), row(0x2801, 22, 19, 0), row(0x2401, 23, 20, 0), row(0x2201, 24, 21, 0),
    row(0x1C01, 25, 22, 0), row(0x1801, 26, 23, 0), row(0x1601, 27, 24, 0), row(0x1401, 28, 25, 0),
    row(0x1201, 29, 26, 0), row(0x1101, 30, 27, 0), row(0x0AC1, 31, 28, 0), row(0x09C1, 32, 29, 0),
    row(0x08A1, 33, 30, 0), row(0x0521, 34, 31, 0), row(0x0441, 35, 32, 0), row(0x02A1, 36, 33, 0),
    row(0x0221, 37, 34, 0), row(0x0141, 38, 35, 0), row(0x0111, 39, 36, 0), row(0x0085, 40, 37, 0),
    row(0x0049, 41, 38, 0), row(0x0025, 42, 39, 0), row(0x0015, 43, 40, 0), row(0x0009, 44, 41, 0),
    row(0x0005, 45, 42, 0), row(0x0001, 45, 43, 0), row(0x5601, 46, 46, 0),
};

/// Decodes decisions from `data`. Past the end of the data, as after a marker,
/// it is fed 1 bits (E.3.4), so it never fails: **the caller bounds how many
/// decisions it asks for.**
pub const Decoder = struct {
    data: []const u8,
    /// The byte last read into `c` (`BP`).
    at: usize = 0,
    c: u32 = 0,
    a: u32 = 0,
    count: u32 = 0,

    /// INITDEC (E.3.5).
    pub fn init(data: []const u8) Decoder {
        var self: Decoder = .{ .data = data };
        self.c = @as(u32, self.byte(0)) << 16;
        self.byteIn();
        self.c <<= 7;
        self.count -= 7;
        self.a = 0x8000;
        return self;
    }

    fn byte(self: *const Decoder, at: usize) u8 {
        return if (at < self.data.len) self.data[at] else 0xFF;
    }

    /// BYTEIN (figure E.19).
    fn byteIn(self: *Decoder) void {
        if (self.byte(self.at) == 0xFF) {
            if (self.byte(self.at +| 1) > 0x8F) {
                // A marker: the pointer stays.
                self.c +%= 0xFF00;
                self.count = 8;
            } else {
                // A stuffed bit follows a 0xFF.
                self.at += 1;
                self.c +%= @as(u32, self.byte(self.at)) << 9;
                self.count = 7;
            }
        } else {
            self.at += 1;
            self.c +%= @as(u32, self.byte(self.at)) << 8;
            self.count = 8;
        }
    }

    /// DECODE with its exchanges and renormalization (figures E.15 to E.18).
    pub fn decode(self: *Decoder, state: *State) u1 {
        const index = state.* >> 1;
        const mps: u1 = @truncate(state.*);
        const entry = table[index];
        const qe: u32 = entry.qe;
        self.a -= qe;
        var out: u1 = mps;
        var less_probable: bool = undefined;
        if ((self.c >> 16) < qe) {
            // LPS_EXCHANGE.
            less_probable = self.a >= qe;
            self.a = qe;
        } else {
            self.c -= qe << 16;
            if (self.a & 0x8000 != 0) return mps;
            // MPS_EXCHANGE.
            less_probable = self.a < qe;
        }
        if (less_probable) {
            out = 1 - mps;
            state.* = (entry.nlps << 1) | (mps ^ entry.swap);
        } else {
            state.* = (entry.nmps << 1) | mps;
        }
        while (true) {
            if (self.count == 0) self.byteIn();
            self.a <<= 1;
            self.c <<= 1;
            self.count -= 1;
            if (self.a & 0x8000 != 0) break;
        }
        return out;
    }
};

/// The contexts of one integer decoding procedure (`IAx`).
pub const Integers = struct {
    states: [512]State = @splat(0),

    /// A value, or null for OOB (A.2).
    pub fn decode(self: *Integers, decoder: *Decoder) ?i64 {
        var previous: u32 = 1;
        const negative = self.bit(decoder, &previous) == 1;
        // How many 1 bits lead says how long the value is and where its
        // range starts (table A.1).
        var class: usize = 0;
        while (class < 5 and self.bit(decoder, &previous) == 1) class += 1;
        const lengths = [6]u6{ 2, 4, 6, 8, 12, 32 };
        const bases = [6]i64{ 0, 4, 20, 84, 340, 4436 };
        var value: i64 = 0;
        for (0..lengths[class]) |_| value = (value << 1) | self.bit(decoder, &previous);
        value += bases[class];
        if (!negative) return value;
        return if (value == 0) null else -value;
    }

    fn bit(self: *Integers, decoder: *Decoder, previous: *u32) u1 {
        const out = decoder.decode(&self.states[previous.*]);
        const next = (previous.* << 1) | out;
        previous.* = if (previous.* < 256) next else (next & 511) | 256;
        return out;
    }
};

/// A symbol ID of `length` bits (IAID, A.3). `states` has `1 << length`.
pub fn symbolId(decoder: *Decoder, states: []State, length: u5) u32 {
    var previous: u32 = 1;
    for (0..length) |_| previous = (previous << 1) | decoder.decode(&states[previous]);
    return previous - (@as(u32, 1) << length);
}

test "the test sequence for the arithmetic decoder (H.2)" {
    const coded = [_]u8{
        0x84, 0xC7, 0x3B, 0xFC, 0xE1, 0xA1, 0x43, 0x04, 0x02, 0x20, 0x00, 0x00, 0x41, 0x0D, 0xBB,
        0x86, 0xF4, 0x31, 0x7F, 0xFF, 0x88, 0xFF, 0x37, 0x47, 0x1A, 0xDB, 0x6A, 0xDF, 0xFF, 0xAC,
    };
    const expected = [_]u8{
        0x00, 0x02, 0x00, 0x51, 0x00, 0x00, 0x00, 0xC0, 0x03, 0x52, 0x87, 0x2A, 0xAA, 0xAA, 0xAA, 0xAA,
        0x82, 0xC0, 0x20, 0x00, 0xFC, 0xD7, 0x9E, 0xF6, 0xBF, 0x7F, 0xED, 0x90, 0x4F, 0x46, 0xA3, 0xBF,
    };
    var decoder: Decoder = .init(&coded);
    var state: State = 0;
    var got: [expected.len]u8 = @splat(0);
    for (0..expected.len * 8) |i| got[i / 8] |= @as(u8, decoder.decode(&state)) << @intCast(7 - i % 8);
    try std.testing.expectEqualSlices(u8, &expected, &got);
}

test "no data, and data that ends early, decode without stopping" {
    for ([_][]const u8{ "", "\xff", "\xff\x00", "\x00" }) |data| {
        var decoder: Decoder = .init(data);
        var states: [4]State = @splat(0);
        for (0..2000) |i| _ = decoder.decode(&states[i % states.len]);
    }
}
