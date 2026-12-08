// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Font dictionaries (ISO 32000-1:2008, clause 9): encodings, widths, composite
//! fonts and the Unicode text of character codes.
//!
//! The library describes fonts; it does not draw them. `Font.program` names the
//! embedded font file for the renderer, and `glyphs` turns the bytes of a
//! text-showing operator into character codes with advances and text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const encoding = @import("encoding.zig");
const cmap_mod = @import("cmap.zig");
const font_program = @import("font_program.zig");
const font_glyphs = @import("font_glyphs.zig");
const symbol_data = @import("symbol_fonts.zig");
const expert_names = @import("expert_encoding.zig").names;
const spans_mod = @import("spans.zig");
const std14 = @import("std14.zig");
const doc_mod = @import("document.zig");
const Document = doc_mod.Document;
const Object = object.Object;
const Dict = object.Dict;

pub const Subtype = enum { type1, truetype, type3, type0, unknown };

/// The standard fonts with a built-in encoding of their own.
pub const SymbolFont = enum {
    symbol,
    zapf_dingbats,

    fn glyphs(self: SymbolFont) []const symbol_data.Glyph {
        return switch (self) {
            .symbol => &symbol_data.symbol_glyphs,
            .zapf_dingbats => &symbol_data.zapf_glyphs,
        };
    }

    fn codes(self: SymbolFont) *const [256]u8 {
        return switch (self) {
            .symbol => &symbol_data.symbol_codes,
            .zapf_dingbats => &symbol_data.zapf_codes,
        };
    }

    fn glyph(self: SymbolFont, name: []const u8) ?symbol_data.Glyph {
        for (self.glyphs()) |g| if (std.mem.eql(u8, g.name, name)) return g;
        return null;
    }
};

/// The symbol font that a `/BaseFont` names, with the usual variants (`Symbol,Bold`, `SymbolMT`).
fn symbolFontOf(base: []const u8) ?SymbolFont {
    if (std.mem.startsWith(u8, base, "ZapfDingbats")) return .zapf_dingbats;
    if (std.mem.eql(u8, base, "Symbol") or std.mem.eql(u8, base, "SymbolMT") or std.mem.startsWith(u8, base, "Symbol,")) return .symbol;
    return null;
}

pub const ProgramKind = enum {
    none,
    /// Type 1 (FontFile).
    type1,
    /// TrueType (FontFile2).
    truetype,
    /// Bare CFF (FontFile3 /Type1C or /CIDFontType0C).
    cff,
    /// OpenType (FontFile3 /OpenType); may hold CFF or TrueType outlines.
    opentype,
};

/// The embedded font file, still encoded; `Document.streamData` decodes it.
pub const Program = struct {
    kind: ProgramKind = .none,
    stream: ?object.Stream = null,
};

const WidthRange = struct { first: u32, last: u32, w: f64 };

/// Vertical metrics of a run of CIDs (`/W2`, 9.7.4.3), in thousandths of an em:
/// the vertical displacement `w1` and the position vector `(vx, vy)`.
const VerticalRange = struct { first: u32, last: u32, w1: f64, vx: f64, vy: f64 };

pub const Font = struct {
    /// Object number of the font dictionary, or 0.
    num: u32 = 0,
    subtype: Subtype = .unknown,
    /// `/BaseFont` without a subset prefix (`ABCDEF+`).
    base_font: []const u8 = "",
    /// `/Flags` of the font descriptor (9.8.2).
    flags: u32 = 0,
    program: Program = .{},

    /// Advance = width * `width_scale` (em units): 0.001, or the FontMatrix scale of a Type 3 font.
    width_scale: f64 = 0.001,

    // Simple fonts (Type1, TrueType, Type3).
    first_char: u32 = 0,
    widths: []const f64 = &.{},
    missing_width: f64 = 0,
    /// Standard 14 metrics by glyph-name index, used when `/Widths` is absent.
    std_widths: ?[]const u16 = null,
    /// One of the two standard symbol fonts, not embedded: their built-in encoding
    /// and widths (Annex D.5 and D.6) are used.
    symbol_font: ?SymbolFont = null,
    /// The text of codes whose glyph is named for several characters (`f_f_i`), by code;
    /// null if there are none.
    ligatures: ?*[256][]const u8 = null,
    /// Unicode of each code (0 if unknown) and its glyph name, from the encoding.
    unicode: [256]u21 = @splat(0),
    names: [256]?[]const u8 = @splat(null),
    to_unicode: ?cmap_mod.CMap = null,
    /// The text of each CID of a composite font without `ToUnicode`, from its embedded program
    /// (decision 0020); null if there is none.
    cid_text: ?[]const []const u8 = null,

    // Composite fonts (Type0).
    /// Code to CID map from an embedded or predefined CMap, with those it adds
    /// to; null means the 2-byte identity.
    cid_map: ?cmap_mod.Mapping = null,
    /// Name of a predefined CMap other than Identity.
    predefined_cmap: []const u8 = "",
    /// The font's CMap, or one that it adds to, could not be found: a predefined
    /// one with no provider (`Document.Options.cmaps`) or an unknown name. Codes
    /// are then read as CIDs where there is no entry.
    cmap_missing: bool = false,
    /// The character collection of a composite font (`/CIDSystemInfo`), so that a
    /// viewer can pick a system font for `Adobe-Japan1` and the like.
    collection: ?Collection = null,
    /// Where CIDs of Adobe's four collections get their Unicode (9.10.2).
    cids_to_unicode: ?cmap_mod.Provider = null,
    vertical: bool = false,
    dw: f64 = 1000,
    cid_widths: []const WidthRange = &.{},
    /// `/DW2` (9.7.4.3): the vertical component of the position vector and the
    /// vertical displacement, in thousandths of an em; the default is [880 -1000].
    dw2: [2]f64 = .{ 880, -1000 },
    /// `/W2`, made disjoint and sorted.
    cid_vertical: []const VerticalRange = &.{},
    /// `/CIDToGIDMap` stream data, two bytes per CID; null is the identity.
    cid_to_gid: ?object.Stream = null,
    cid_subtype: []const u8 = "",

    // Type 3.
    font_matrix: [6]f64 = .{ 0.001, 0, 0, 0.001, 0, 0 },
    /// `/FontBBox` of a Type 3 font, in glyph space; zero if absent.
    font_bbox: [4]f64 = @splat(0),
    char_procs: Dict = .{},
    resources: ?Dict = null,

    pub fn isComposite(self: *const Font) bool {
        return self.subtype == .type0;
    }

    /// Whether `/Flags` marks the font as symbolic (bit 3).
    pub fn isSymbolic(self: *const Font) bool {
        return self.flags & 4 != 0;
    }

    pub fn load(doc: *Document, dict: Dict, num: u32) Allocator.Error!Font {
        const a = doc.arena.allocator();
        var f: Font = .{ .num = num };
        const st = doc.getName(dict, "Subtype") orelse "";
        f.subtype = if (std.mem.eql(u8, st, "Type1") or std.mem.eql(u8, st, "MMType1")) .type1 else if (std.mem.eql(u8, st, "TrueType")) .truetype else if (std.mem.eql(u8, st, "Type3")) .type3 else if (std.mem.eql(u8, st, "Type0")) .type0 else .unknown;
        f.base_font = stripSubset(doc.getName(dict, "BaseFont") orelse "");

        if (doc.get(dict, "ToUnicode")) |tu| if (tu == .stream) {
            const data = doc.streamData(tu.stream) catch "";
            f.to_unicode = try cmap_mod.parse(a, data);
        };

        if (f.subtype == .type0) {
            try f.loadComposite(doc, dict);
        } else {
            try f.loadSimple(doc, dict);
        }
        return f;
    }

    fn stripSubset(name: []const u8) []const u8 {
        if (name.len > 7 and name[6] == '+') {
            for (name[0..6]) |c| if (c < 'A' or c > 'Z') return name;
            return name[7..];
        }
        return name;
    }

    fn loadDescriptor(self: *Font, doc: *Document, desc_obj: ?Object) void {
        const desc = (desc_obj orelse return).asDict() orelse return;
        // 32 flag bits; some writers give them as a signed number.
        self.flags = @truncate(@as(u64, @bitCast(doc.getInt(desc, "Flags") orelse 0)));
        if (doc.getNum(desc, "MissingWidth")) |mw| self.missing_width = mw;
        const files = [_]struct { []const u8, ProgramKind }{ .{ "FontFile", .type1 }, .{ "FontFile2", .truetype }, .{ "FontFile3", .cff } };
        for (files) |ff| {
            const s = doc.get(desc, ff[0]) orelse continue;
            if (s != .stream) continue;
            var kind = ff[1];
            if (kind == .cff) {
                const sub = doc.getName(s.stream.dict, "Subtype") orelse "";
                if (std.mem.eql(u8, sub, "OpenType")) kind = .opentype;
            }
            self.program = .{ .kind = kind, .stream = s.stream };
            return;
        }
    }

    // ---- simple fonts ------------------------------------------------------------

    fn loadSimple(self: *Font, doc: *Document, dict: Dict) Allocator.Error!void {
        const a = doc.arena.allocator();
        if (dict.get("FontDescriptor")) |fd| self.loadDescriptor(doc, doc.resolve(fd));

        // Widths (9.6.2.1).
        self.first_char = std.math.lossyCast(u32, doc.getInt(dict, "FirstChar") orelse 0);
        if (doc.getArray(dict, "Widths")) |arr| {
            const w = try a.alloc(f64, @min(arr.len, 1024));
            for (w, 0..) |*slot, i| slot.* = doc.resolve(arr[i]).asNum() orelse 0;
            self.widths = w;
        }

        // Base encoding and differences (9.6.6).
        var base: encoding.Base = .none;
        var diffs: ?[]const Object = null;
        if (doc.get(dict, "Encoding")) |e| switch (e) {
            .name => |n| base = encoding.baseFromName(n) orelse .none,
            .dict => |d| {
                if (doc.getName(d, "BaseEncoding")) |n| base = encoding.baseFromName(n) orelse .none;
                diffs = doc.getArray(d, "Differences");
            },
            else => {},
        };
        const std_name = standard14(self.base_font);
        // With no base encoding named, an embedded symbolic font uses the one
        // in its program (table 114), which only the renderer reads.
        const built_in = base == .none and self.isSymbolic() and self.program.kind != .none;
        if (base == .none) {
            // No base encoding: nonsymbolic fonts and the standard 14 use
            // StandardEncoding; TrueType text is usually WinAnsi (9.6.6.1).
            base = if (self.subtype == .truetype) .win_ansi else .standard;
        }
        for (0..256) |c| {
            const u = encoding.unicodeOf(base, @intCast(c));
            self.unicode[c] = u;
            // The Unicode value stays as a guess for text extraction; no
            // name, so that the program's own encoding picks the glyph.
            // A Type 3 font draws only what its Differences name.
            if (base == .expert) {
                // MacExpertEncoding: the glyph names are the table's own.
                if (!built_in and self.subtype != .type3) self.names[c] = expert_names[c];
            } else if (u != 0 and !built_in and self.subtype != .type3) {
                // Fonts call the no-break space and soft hyphen by the plain
                // names (Annex D, notes to the table).
                self.names[c] = encoding.nameOfUnicode(if (u == 0xA0) ' ' else if (u == 0xAD) '-' else u);
            }
        }
        // Symbol and ZapfDingbats have encodings of their own, whatever `/Encoding` names
        // (the `/Differences` still apply).
        if (self.program.kind == .none) if (symbolFontOf(self.base_font)) |sf| {
            self.symbol_font = sf;
            for (0..256) |c| {
                const idx = sf.codes()[c];
                if (idx == 255) {
                    self.names[c] = null;
                    self.unicode[c] = 0;
                } else {
                    const g = sf.glyphs()[idx];
                    self.names[c] = g.name;
                    self.unicode[c] = g.unicode;
                }
            }
        };
        // An embedded program's own encoding gives the text (decision 0011).
        if (built_in) if (programEncoding(doc, self.program)) |codes| {
            for (codes, 0..) |u, c| if (u != 0) {
                self.unicode[c] = u;
            };
        };
        if (diffs) |ds| {
            var code: i64 = 0;
            for (ds) |item| switch (doc.resolve(item)) {
                .integer => |i| code = i,
                .name => |n| {
                    if (code >= 0 and code < 256) {
                        const c: usize = @intCast(code);
                        self.names[c] = n;
                        // The symbol fonts have glyph names of their own (`a20`).
                        const own: ?u21 = if (self.symbol_font) |sf| (if (sf.glyph(n)) |g| g.unicode else null) else null;
                        self.unicode[c] = own orelse encoding.unicodeOfName(n) orelse 0;
                        // `f_f_i` is three characters.
                        var buf: [64]u8 = undefined;
                        if (encoding.textOfLigatureName(n, &buf)) |text| {
                            const table = self.ligatures orelse blk: {
                                const t = try a.create([256][]const u8);
                                t.* = @splat("");
                                self.ligatures = t;
                                break :blk t;
                            };
                            table[c] = try a.dupe(u8, text);
                            if (std.unicode.utf8Decode(text[0..(std.unicode.utf8ByteSequenceLength(text[0]) catch 1)]) catch null) |first| self.unicode[c] = first;
                        } else if (self.ligatures) |t| t[c] = "";
                    }
                    code += 1;
                },
                else => {},
            };
        }

        if (self.subtype == .type3) {
            self.char_procs = doc.getDict(dict, "CharProcs") orelse .{};
            self.resources = doc.getDict(dict, "Resources");
            if (doc.getArray(dict, "FontMatrix")) |m| if (m.len >= 6) {
                for (0..6) |i| self.font_matrix[i] = doc.resolve(m[i]).asNum() orelse self.font_matrix[i];
            };
            self.width_scale = self.font_matrix[0];
            if (doc.getArray(dict, "FontBBox")) |b| if (b.len >= 4) {
                for (0..4) |i| self.font_bbox[i] = doc.resolve(b[i]).asNum() orelse 0;
            };
        }

        // An embedded symbol font with no widths has no table to take them from: a
        // typical width keeps its glyphs apart.
        if (self.widths.len == 0 and self.missing_width == 0 and self.symbol_font == null) {
            for ([_][]const u8{ "Symbol", "ZapfDingbats" }) |symbols| {
                if (std.mem.eql(u8, self.base_font, symbols)) self.missing_width = 600;
            }
        }

        // Standard 14 metrics when the dictionary carries no widths (9.6.2.2).
        if (self.widths.len == 0 and self.subtype != .type3) {
            if (std_name) |sn| for (std14.fonts) |f| if (std.mem.eql(u8, f.name, sn)) {
                self.std_widths = f.widths;
            };
        }
    }

    /// The Unicode of each code by the encoding inside a Type 1 or CFF program, or null.
    fn programEncoding(doc: *Document, program: Program) ?font_program.Codes {
        const st = program.stream orelse return null;
        if (program.kind != .type1 and program.kind != .cff) return null;
        var scratch = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
        defer scratch.deinit();
        const data = doc.streamDataIn(scratch.allocator(), st) catch return null;
        return if (program.kind == .type1) font_program.type1(data) else font_program.cff(data);
    }

    /// Name of the standard font a `/BaseFont` stands for, or null.
    fn standard14(base: []const u8) ?[]const u8 {
        const family: []const u8 = if (containsFold(base, "courier")) "Courier" else if (containsFold(base, "helvetica") or containsFold(base, "arial")) "Helvetica" else if (containsFold(base, "times")) "Times" else return null;
        const bold = containsFold(base, "bold");
        const italic = containsFold(base, "italic") or containsFold(base, "oblique");
        if (std.mem.eql(u8, family, "Times")) {
            return if (bold and italic) "Times-BoldItalic" else if (bold) "Times-Bold" else if (italic) "Times-Italic" else "Times-Roman";
        }
        const dash: []const u8 = if (std.mem.eql(u8, family, "Courier")) "Courier" else "Helvetica";
        if (bold and italic) return if (dash[0] == 'C') "Courier-BoldOblique" else "Helvetica-BoldOblique";
        if (bold) return if (dash[0] == 'C') "Courier-Bold" else "Helvetica-Bold";
        if (italic) return if (dash[0] == 'C') "Courier-Oblique" else "Helvetica-Oblique";
        return dash;
    }

    fn containsFold(hay: []const u8, needle: []const u8) bool {
        if (needle.len > hay.len) return false;
        var i: usize = 0;
        while (i + needle.len <= hay.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    // ---- composite fonts ---------------------------------------------------------

    fn loadComposite(self: *Font, doc: *Document, dict: Dict) Allocator.Error!void {
        const a = doc.arena.allocator();
        if (doc.get(dict, "Encoding")) |e| switch (e) {
            .name => |n| {
                self.vertical = n.len > 0 and n[n.len - 1] == 'V';
                if (!std.mem.startsWith(u8, n, "Identity")) {
                    self.predefined_cmap = n;
                    if (doc.options.cmaps) |provider| {
                        if (provider.find(n)) |fixed| {
                            const m = try cmap_mod.resolve(a, .{ .fixed = fixed }, provider);
                            self.cid_map = m;
                            self.cmap_missing = m.missing;
                            if (m.wmode == 1) self.vertical = true;
                        } else self.cmap_missing = true;
                    } else self.cmap_missing = true;
                }
            },
            .stream => |s| {
                const data = doc.streamData(s) catch "";
                const parsed = try cmap_mod.parse(a, data);
                const m = try cmap_mod.resolve(a, .{ .parsed = parsed }, doc.options.cmaps);
                self.cid_map = m;
                self.cmap_missing = m.missing;
                self.vertical = m.wmode == 1;
                if (doc.getInt(s.dict, "WMode")) |wm| self.vertical = wm == 1;
            },
            else => {},
        };
        const desc_arr = doc.getArray(dict, "DescendantFonts") orelse return;
        if (desc_arr.len == 0) return;
        const cf = doc.resolve(desc_arr[0]).asDict() orelse return;
        self.cid_subtype = doc.getName(cf, "Subtype") orelse "";
        if (doc.getName(cf, "BaseFont")) |bf| if (self.base_font.len == 0) {
            self.base_font = stripSubset(bf);
        };
        if (cf.get("FontDescriptor")) |fd| self.loadDescriptor(doc, doc.resolve(fd));
        self.cids_to_unicode = doc.options.cmaps;
        if (doc.getDict(cf, "CIDSystemInfo")) |info| {
            const registry = textOf(doc.get(info, "Registry"));
            const ordering = textOf(doc.get(info, "Ordering"));
            if (registry.len > 0 or ordering.len > 0) self.collection = .{
                .registry = try a.dupe(u8, registry),
                .ordering = try a.dupe(u8, ordering),
                .supplement = doc.getInt(info, "Supplement") orelse 0,
                .embedded = self.program.kind != .none,
            };
        }
        if (doc.getNum(cf, "DW")) |dw| self.dw = dw;
        if (doc.getArray(cf, "W")) |w| try self.parseW(doc, w);
        if (doc.getArray(cf, "DW2")) |d| if (d.len >= 2) {
            const v = doc.resolve(d[0]).asNum();
            const w1 = doc.resolve(d[1]).asNum();
            if (v != null and w1 != null and std.math.isFinite(v.?) and std.math.isFinite(w1.?)) self.dw2 = .{ v.?, w1.? };
        };
        if (doc.getArray(cf, "W2")) |w| try self.parseW2(doc, w);
        if (doc.get(cf, "CIDToGIDMap")) |m| if (m == .stream) {
            self.cid_to_gid = m.stream;
        };
        if (self.to_unicode == null) try self.loadCidText(doc);
    }

    /// The text of each CID from the glyphs of the embedded program (decision 0020).
    fn loadCidText(self: *Font, doc: *Document) Allocator.Error!void {
        const st = self.program.stream orelse return;
        var scratch = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
        defer scratch.deinit();
        const data = doc.streamDataIn(scratch.allocator(), st) catch return;
        const a = doc.arena.allocator();
        const by_glyph = (try font_glyphs.unicodeOfGlyphs(a, data)) orelse return;
        if (self.cid_to_gid == null) {
            self.cid_text = by_glyph;
            return;
        }
        // By CID, through the CIDToGIDMap.
        const gids = (gidMap(doc, self.cid_to_gid.?) catch return).len / 2;
        const out = try a.alloc([]const u8, gids);
        for (out, 0..) |*t, cid| {
            const gid = self.gidOfCid(doc, @intCast(cid));
            t.* = if (gid < by_glyph.len) by_glyph[gid] else "";
        }
        self.cid_text = out;
    }

    fn textOf(o: ?Object) []const u8 {
        const v = o orelse return "";
        return switch (v) {
            .string => |t| t,
            else => "",
        };
    }

    /// `/W` (9.7.4.3): `c [w1 w2 ...]` or `c_first c_last w`.
    fn parseW(self: *Font, doc: *Document, w: []const Object) Allocator.Error!void {
        const a = doc.arena.allocator();
        var out: std.ArrayList(WidthRange) = .empty;
        var i: usize = 0;
        entries: while (i < w.len) {
            const first = doc.resolve(w[i]).asInt() orelse {
                i += 1;
                continue;
            };
            if (i + 1 >= w.len) break;
            const next = doc.resolve(w[i + 1]);
            if (next.asArray()) |list| {
                for (list, 0..) |item, k| {
                    const wv = doc.resolve(item).asNum() orelse continue;
                    // A CID past the 32-bit range names no glyph.
                    const c = std.math.cast(u32, @max(0, first) +| @as(i64, @intCast(k))) orelse break;
                    try out.append(a, .{ .first = c, .last = c, .w = wv });
                    if (out.items.len > 200_000) break :entries;
                }
                i += 2;
            } else if (next.asInt()) |last| {
                if (i + 2 >= w.len) break;
                const wv = doc.resolve(w[i + 2]).asNum() orelse 0;
                try out.append(a, .{ .first = std.math.lossyCast(u32, first), .last = std.math.lossyCast(u32, last), .w = wv });
                i += 3;
            } else i += 1;
        }
        // Made disjoint so that a lookup is one search; later entries win.
        const spans = try a.alloc(spans_mod.Span, out.items.len);
        for (out.items, spans, 0..) |r, *span, k| span.* = .{ .lo = r.first, .hi = r.last, .source = @intCast(k) };
        const pieces = try spans_mod.disjoint(a, spans);
        const widths = try a.alloc(WidthRange, pieces.len);
        for (pieces, widths) |piece, *slot| slot.* = .{ .first = piece.lo, .last = piece.hi, .w = out.items[piece.source].w };
        self.cid_widths = widths;
    }

    /// `/W2` (9.7.4.3): `c [w1 vx vy w1 vx vy ...]` or `c_first c_last w1 vx vy`.
    fn parseW2(self: *Font, doc: *Document, w: []const Object) Allocator.Error!void {
        const a = doc.arena.allocator();
        var out: std.ArrayList(VerticalRange) = .empty;
        const number = struct {
            fn f(d: *Document, o: Object) ?f64 {
                const v = d.resolve(o).asNum() orelse return null;
                return if (std.math.isFinite(v)) v else null;
            }
        }.f;
        var i: usize = 0;
        entries: while (i < w.len) {
            const first = doc.resolve(w[i]).asInt() orelse {
                i += 1;
                continue;
            };
            if (i + 1 >= w.len) break;
            const next = doc.resolve(w[i + 1]);
            if (next.asArray()) |list| {
                var k: usize = 0;
                while (k + 2 < list.len) : (k += 3) {
                    const w1 = number(doc, list[k]) orelse continue;
                    const vx = number(doc, list[k + 1]) orelse continue;
                    const vy = number(doc, list[k + 2]) orelse continue;
                    // A CID past the 32-bit range names no glyph.
                    const c = std.math.cast(u32, @max(0, first) +| @as(i64, @intCast(k / 3))) orelse break;
                    try out.append(a, .{ .first = c, .last = c, .w1 = w1, .vx = vx, .vy = vy });
                    if (out.items.len > 200_000) break :entries;
                }
                i += 2;
            } else if (next.asInt()) |last| {
                if (i + 4 >= w.len) break;
                const w1 = number(doc, w[i + 2]);
                const vx = number(doc, w[i + 3]);
                const vy = number(doc, w[i + 4]);
                if (w1 != null and vx != null and vy != null) {
                    try out.append(a, .{ .first = std.math.lossyCast(u32, first), .last = std.math.lossyCast(u32, last), .w1 = w1.?, .vx = vx.?, .vy = vy.? });
                    if (out.items.len > 200_000) break :entries;
                }
                i += 5;
            } else i += 1;
        }
        // Made disjoint so that a lookup is one search; later entries win.
        const spans = try a.alloc(spans_mod.Span, out.items.len);
        for (out.items, spans, 0..) |r, *span, k| span.* = .{ .lo = r.first, .hi = r.last, .source = @intCast(k) };
        const pieces = try spans_mod.disjoint(a, spans);
        const ranges = try a.alloc(VerticalRange, pieces.len);
        for (pieces, ranges) |piece, *slot| {
            const r = out.items[piece.source];
            slot.* = .{ .first = piece.lo, .last = piece.hi, .w1 = r.w1, .vx = r.vx, .vy = r.vy };
        }
        self.cid_vertical = ranges;
    }

    /// The vertical metrics of a CID, as fractions of an em: the vertical
    /// displacement `w1` (negative moves down) and the position vector, from
    /// the glyph's horizontal origin to its vertical one. Without a `/W2` entry
    /// the vector is half the width across and `/DW2`'s `v` up (9.7.4.3).
    pub fn verticalMetrics(self: *const Font, cid: u32) Vertical {
        var lo: usize = 0;
        var hi: usize = self.cid_vertical.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.cid_vertical[mid].first <= cid) lo = mid + 1 else hi = mid;
        }
        if (lo > 0 and cid <= self.cid_vertical[lo - 1].last) {
            const r = self.cid_vertical[lo - 1];
            return .{ .w1 = r.w1 * 0.001, .vx = r.vx * 0.001, .vy = r.vy * 0.001 };
        }
        return .{ .w1 = self.dw2[1] * 0.001, .vx = self.cidWidth(cid) * 0.0005, .vy = self.dw2[0] * 0.001 };
    }

    pub const Vertical = struct { w1: f64, vx: f64, vy: f64 };

    fn cidWidth(self: *const Font, cid: u32) f64 {
        // Binary search for the last range starting at or before `cid`.
        var lo: usize = 0;
        var hi: usize = self.cid_widths.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.cid_widths[mid].first <= cid) lo = mid + 1 else hi = mid;
        }
        if (lo > 0 and cid <= self.cid_widths[lo - 1].last) return self.cid_widths[lo - 1].w;
        return self.dw;
    }

    // ---- glyphs --------------------------------------------------------------------

    /// One character code of a shown string.
    pub const Glyph = struct {
        /// The character code as written in the string.
        code: u32,
        /// Bytes the code took.
        len: u8,
        /// CID (composite fonts); equals `code` for simple fonts.
        cid: u32,
        /// Advance in em units (multiply by the font size). Horizontal: `w0`.
        advance: f64,
        /// In a vertical font, the vertical displacement `w1` in em units (it is
        /// negative where the next glyph is lower) and the position vector from
        /// the glyph's horizontal origin to its vertical one. Zero otherwise.
        advance_y: f64 = 0,
        origin_x: f64 = 0,
        origin_y: f64 = 0,
        /// Code 32 in a one-byte code: word spacing applies (9.3.3).
        is_space: bool,
        /// Unicode text in UTF-8 (may be empty if unknown). Borrowed from the arena.
        text: []const u8,
    };

    /// The CIDs of a composite font name characters of this collection.
    pub const Collection = struct {
        registry: []const u8,
        ordering: []const u8,
        supplement: i64 = 0,
        /// The font file is in the document; otherwise a viewer draws another font.
        embedded: bool = false,

        /// Adobe's `Japan1`, `GB1`, `CNS1`, `Korea1` and `KR`: the collections of the CJK
        /// CMaps, whose CIDs have a known Unicode. Not `Identity` or others.
        pub fn isAdobeCjk(self: Collection) bool {
            if (!std.mem.eql(u8, self.registry, "Adobe")) return false;
            for ([_][]const u8{ "Japan1", "GB1", "CNS1", "Korea1", "KR" }) |o| {
                if (std.mem.eql(u8, self.ordering, o)) return true;
            }
            return false;
        }
    };

    /// Splits `s` into glyphs. Memory for `text` comes from `a` (use an arena).
    pub fn glyphs(self: *const Font, a: Allocator, s: []const u8, out: *std.ArrayList(Glyph)) Allocator.Error!void {
        var pos: usize = 0;
        var tmp: std.ArrayList(u8) = .empty;
        while (pos < s.len) {
            var g: Glyph = undefined;
            if (self.isComposite()) {
                const len: u8 = if (self.cid_map) |m| @max(1, m.codeLength(s[pos..], 2)) else @as(u8, @intCast(@min(2, s.len - pos)));
                var code: u32 = 0;
                for (s[pos .. pos + len]) |b| code = (code << 8) | b;
                const cid = if (self.cid_map) |m| (m.cid(code, len) orelse 0) else code;
                g = .{ .code = code, .len = len, .cid = cid, .advance = self.cidWidth(cid) * 0.001, .is_space = len == 1 and code == 32, .text = "" };
                if (self.vertical) {
                    const v = self.verticalMetrics(cid);
                    g.advance_y = v.w1;
                    g.origin_x = v.vx;
                    g.origin_y = v.vy;
                }
                pos += len;
            } else {
                const code: u32 = s[pos];
                g = .{ .code = code, .len = 1, .cid = code, .advance = self.simpleWidth(@intCast(code)) * self.width_scale, .is_space = code == 32, .text = "" };
                pos += 1;
            }
            tmp.clearRetainingCapacity();
            var found = false;
            if (self.to_unicode) |m| found = try m.unicode(a, g.code, g.len, &tmp);
            if (!found and !self.isComposite() and g.code < 256 and self.ligatures != null and self.ligatures.?[g.code].len > 0) {
                try tmp.appendSlice(a, self.ligatures.?[g.code]);
                found = true;
            }
            if (!found and !self.isComposite() and g.code < 256 and self.unicode[g.code] != 0) {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(self.unicode[g.code], &buf) catch 0;
                try tmp.appendSlice(a, buf[0..n]);
            }
            // 9.10.2: the CID of an Adobe collection has Unicode in `Adobe-<ordering>-UCS2`.
            // Not when the CMap was missing, whose CIDs are only the codes.
            if (!found and self.isComposite() and !self.cmap_missing and g.cid != 0) {
                if (self.collection) |col| if (col.isAdobeCjk()) if (self.cids_to_unicode) |p| {
                    if (p.unicode(col.ordering, g.cid)) |t| try tmp.appendSlice(a, t);
                };
            }
            // A font with no ToUnicode: what its program says each glyph is (decision 0020).
            if (tmp.items.len == 0 and self.isComposite()) {
                if (self.cid_text) |t| if (g.cid < t.len) try tmp.appendSlice(a, t[g.cid]);
            }
            if (tmp.items.len > 0) g.text = try a.dupe(u8, tmp.items);
            try out.append(a, g);
        }
    }

    fn simpleWidth(self: *const Font, code: u8) f64 {
        if (self.widths.len > 0) {
            if (code >= self.first_char and code - self.first_char < self.widths.len) return self.widths[code - self.first_char];
            return self.missing_width;
        }
        if (self.symbol_font) |sf| {
            if (self.names[code]) |nm| if (sf.glyph(nm)) |g| return @floatFromInt(g.width);
            // A glyph without a width would be drawn over the next one.
            return if (self.missing_width > 0) self.missing_width else 600;
        }
        if (self.std_widths) |sw| {
            if (self.names[code]) |nm| {
                // Names the metrics do not list under their own name.
                const listed = if (std.mem.eql(u8, nm, "sfthyphen")) "hyphen" else if (std.mem.eql(u8, nm, "nbspace")) "space" else nm;
                for (encoding.names, 0..) |n, i| {
                    if (std.mem.eql(u8, n[0], listed)) return @floatFromInt(sw[i]);
                }
            }
            if (self.missing_width > 0) return self.missing_width;
            // A glyph without a width would be drawn over the next one. Every
            // Courier glyph is 600 wide.
            return if (std.mem.startsWith(u8, standard14(self.base_font) orelse "", "Courier")) 600 else 500;
        }
        return self.missing_width;
    }

    /// Two bytes for each of the 65536 CIDs.
    const max_gid_map = 2 * 65536;

    /// The decoded `/CIDToGIDMap`, decoded when first asked for.
    fn gidMap(doc: *Document, st: object.Stream) doc_mod.Error![]const u8 {
        const key = @intFromPtr(st.data.ptr);
        if (doc.gid_maps.get(key)) |map| return map;
        var scratch = std.heap.ArenaAllocator.init(doc.arena.child_allocator);
        defer scratch.deinit();
        const decoded = try doc.streamDataIn(scratch.allocator(), st);
        const a = doc.arena.allocator();
        const map = try a.dupe(u8, decoded[0..@min(decoded.len, max_gid_map)]);
        try doc.gid_maps.put(a, key, map);
        return map;
    }

    /// The glyph index a CID selects in a CIDFontType2 font (the CIDToGIDMap).
    pub fn gidOfCid(self: *const Font, doc: *Document, cid: u32) u32 {
        const st = self.cid_to_gid orelse return cid;
        const data = gidMap(doc, st) catch return cid;
        const at = @as(usize, cid) * 2;
        if (at + 1 >= data.len) return 0;
        return (@as(u32, data[at]) << 8) | data[at + 1];
    }
};

test "standard 14 matching" {
    try std.testing.expectEqualStrings("Helvetica", Font.standard14("Helvetica").?);
    try std.testing.expectEqualStrings("Helvetica-Bold", Font.standard14("Arial,Bold").?);
    try std.testing.expectEqualStrings("Times-BoldItalic", Font.standard14("TimesNewRomanPS-BoldItalicMT").?);
    try std.testing.expectEqualStrings("Courier-Oblique", Font.standard14("CourierNew,Italic").?);
    try std.testing.expect(Font.standard14("Garamond") == null);
}

test "subset prefix" {
    try std.testing.expectEqualStrings("Foo-Bold", Font.stripSubset("ABCDEF+Foo-Bold"));
    try std.testing.expectEqualStrings("abcdef+Foo", Font.stripSubset("abcdef+Foo"));
    try std.testing.expectEqualStrings("Short", Font.stripSubset("Short"));
}
