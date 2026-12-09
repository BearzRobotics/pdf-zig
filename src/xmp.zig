// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! XMP metadata (ISO 32000-1 14.3.2; decision 0024): the packet of the
//! catalog's `/Metadata` as bytes, and the common properties found in it.
//!
//! **The packet is untrusted.** The reader handles the small part of XML that
//! XMP uses: no DTD (a `<!DOCTYPE` ends the reading), so no entities of its
//! own; the five predefined entities and character references; namespaces by
//! their URIs, whatever prefixes the file uses. Depth, size and counts are
//! bounded. Only UTF-8 packets are read for properties; one in UTF-16 gives
//! just `raw`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");

const Document = document.Document;

/// What was found. Strings are UTF-8 without control characters; empty ones are
/// not there.
pub const Xmp = struct {
    /// The packet as stored (decoded, if it has filters).
    raw: []const u8,
    /// `dc:title` and `dc:description`: the `x-default` language, else the first.
    title: []const u8 = "",
    description: []const u8 = "",
    /// `dc:creator`, `dc:subject` and `dc:language`, in order.
    creators: []const []const u8 = &.{},
    subjects: []const []const u8 = &.{},
    languages: []const []const u8 = &.{},
    /// `xmp:CreatorTool`, `pdf:Producer`, `pdf:Keywords`.
    creator_tool: []const u8 = "",
    producer: []const u8 = "",
    keywords: []const u8 = "",
    /// `xmp:CreateDate` and `xmp:ModifyDate`, as written (ISO 8601).
    create_date: []const u8 = "",
    modify_date: []const u8 = "",
    /// `pdfaid:part` and `pdfaid:conformance`: what the file claims, not checked.
    pdfa_part: []const u8 = "",
    pdfa_conformance: []const u8 = "",
};

pub const max_bytes = 1 << 20;
const max_depth = 64;
const max_elements = 200_000;
const max_attributes = 64;
const max_declarations = 256;
const max_items = 256;
/// The longest value, and the most of them all.
const max_value = 64 << 10;
const max_total = 256 << 10;

/// The XMP of `doc`, allocated from `a` (use an arena), or null where the
/// catalog has none, or it is over `max_bytes`. Never fails for a damaged packet.
pub fn read(a: Allocator, doc: *Document) Allocator.Error!?Xmp {
    const oom_before = doc.oom_events;
    const stream = (doc.get(doc.catalog() orelse return null, "Metadata")) orelse return null;
    if (stream != .stream) return null;
    const data = doc.streamData(stream.stream) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    try doc.checkMemory(oom_before);
    if (data.len > max_bytes) return null;
    return try parse(a, data);
}

/// The properties of the packet `raw`. The result keeps a reference to `raw`.
pub fn parse(a: Allocator, raw: []const u8) Allocator.Error!Xmp {
    var out: Xmp = .{ .raw = raw };
    // UTF-16 and UTF-32 have a byte order mark or a null among the first bytes.
    if (raw.len < 2 or raw[0] == 0xFE or raw[0] == 0xFF or raw[0] == 0 or raw[1] == 0) return out;
    var p: Parser = .{ .a = a, .in = raw };
    try p.run();
    p.finish(&out);
    return out;
}

const Prop = enum {
    title,
    description,
    creator,
    subject,
    language,
    creator_tool,
    producer,
    keywords,
    create_date,
    modify_date,
    pdfa_part,
    pdfa_conformance,

    const Kind = enum { alt, list, simple };

    fn kind(self: Prop) Kind {
        return switch (self) {
            .title, .description => .alt,
            .creator, .subject, .language => .list,
            else => .simple,
        };
    }
};

const ns_rdf = "http://www.w3.org/1999/02/22-rdf-syntax-ns#";

fn lookup(ns: []const u8, local: []const u8) ?Prop {
    const eq = std.mem.eql;
    if (eq(u8, ns, "http://purl.org/dc/elements/1.1/")) {
        if (eq(u8, local, "title")) return .title;
        if (eq(u8, local, "description")) return .description;
        if (eq(u8, local, "creator")) return .creator;
        if (eq(u8, local, "subject")) return .subject;
        if (eq(u8, local, "language")) return .language;
    } else if (eq(u8, ns, "http://ns.adobe.com/xap/1.0/")) {
        if (eq(u8, local, "CreatorTool")) return .creator_tool;
        if (eq(u8, local, "CreateDate")) return .create_date;
        if (eq(u8, local, "ModifyDate")) return .modify_date;
    } else if (eq(u8, ns, "http://ns.adobe.com/pdf/1.3/")) {
        if (eq(u8, local, "Producer")) return .producer;
        if (eq(u8, local, "Keywords")) return .keywords;
    } else if (eq(u8, ns, "http://www.aiim.org/pdfa/ns/id/")) {
        if (eq(u8, local, "part")) return .pdfa_part;
        if (eq(u8, local, "conformance")) return .pdfa_conformance;
    }
    return null;
}

const Declaration = struct { prefix: []const u8, uri: []const u8 };

const Frame = struct {
    /// Declarations before this element's own.
    declarations: usize,
    /// The element is `rdf:li`, or the property whose text is wanted.
    commits: bool,
    /// The element is the property being read.
    is_property: bool,
};

const Parser = struct {
    a: Allocator,
    in: []const u8,
    pos: usize = 0,
    elements: usize = 0,
    declarations: std.ArrayList(Declaration) = .empty,
    stack: std.ArrayList(Frame) = .empty,
    /// The property element being read, and what is being collected for it.
    prop: ?Prop = null,
    text: ?std.ArrayList(u8) = null,
    /// The text is of `rdf:li` with `xml:lang="x-default"`, or none.
    default_language: bool = false,
    total: usize = 0,
    // Results.
    simple: [std.enums.values(Prop).len]?[]const u8 = @splat(null),
    default_seen: [2]bool = @splat(false),
    lists: [3]std.ArrayList([]const u8) = @splat(.empty),

    fn run(self: *Parser) Allocator.Error!void {
        const in = self.in;
        // A byte order mark of UTF-8.
        if (std.mem.startsWith(u8, in, "\xEF\xBB\xBF")) self.pos = 3;
        while (self.pos < in.len) {
            if (in[self.pos] != '<') {
                const end = std.mem.indexOfScalarPos(u8, in, self.pos, '<') orelse in.len;
                try self.characters(in[self.pos..end], true);
                self.pos = end;
            } else if (std.mem.startsWith(u8, in[self.pos..], "<!--")) {
                self.pos = skipPast(in, self.pos + 4, "-->") orelse return;
            } else if (std.mem.startsWith(u8, in[self.pos..], "<![CDATA[")) {
                const end = std.mem.indexOfPos(u8, in, self.pos + 9, "]]>") orelse return;
                try self.characters(in[self.pos + 9 .. end], false);
                self.pos = end + 3;
            } else if (std.mem.startsWith(u8, in[self.pos..], "<?")) {
                self.pos = skipPast(in, self.pos + 2, "?>") orelse return;
            } else if (std.mem.startsWith(u8, in[self.pos..], "<!")) {
                // A document type: entities of its own are not read.
                return;
            } else if (std.mem.startsWith(u8, in[self.pos..], "</")) {
                const end = std.mem.indexOfScalarPos(u8, in, self.pos, '>') orelse return;
                self.pos = end + 1;
                try self.endElement();
            } else {
                if (!try self.startElement()) return;
            }
        }
    }

    fn skipPast(in: []const u8, from: usize, marker: []const u8) ?usize {
        const at = std.mem.indexOfPos(u8, in, from, marker) orelse return null;
        return at + marker.len;
    }

    const Attribute = struct { name: []const u8, value: []const u8 };

    /// The start tag at `pos`. False when the packet cannot be read on.
    fn startElement(self: *Parser) Allocator.Error!bool {
        const in = self.in;
        self.elements += 1;
        if (self.elements > max_elements or self.stack.items.len >= max_depth) return false;
        var i = self.pos + 1;
        const name_start = i;
        while (i < in.len and !isSpace(in[i]) and in[i] != '>' and in[i] != '/') i += 1;
        const name = in[name_start..i];
        if (name.len == 0) return false;
        var attributes: [max_attributes]Attribute = undefined;
        var count: usize = 0;
        var empty = false;
        while (true) {
            while (i < in.len and isSpace(in[i])) i += 1;
            if (i >= in.len) return false;
            if (in[i] == '>') {
                i += 1;
                break;
            }
            if (in[i] == '/') {
                if (i + 1 >= in.len or in[i + 1] != '>') return false;
                empty = true;
                i += 2;
                break;
            }
            const key_start = i;
            while (i < in.len and !isSpace(in[i]) and in[i] != '=' and in[i] != '>' and in[i] != '/') i += 1;
            const key = in[key_start..i];
            while (i < in.len and isSpace(in[i])) i += 1;
            if (key.len == 0 or i >= in.len or in[i] != '=') return false;
            i += 1;
            while (i < in.len and isSpace(in[i])) i += 1;
            if (i >= in.len or (in[i] != '"' and in[i] != '\'')) return false;
            const quote = in[i];
            const end = std.mem.indexOfScalarPos(u8, in, i + 1, quote) orelse return false;
            if (count < max_attributes) {
                attributes[count] = .{ .name = key, .value = in[i + 1 .. end] };
                count += 1;
            }
            i = end + 1;
        }
        self.pos = i;

        const declared = self.declarations.items.len;
        for (attributes[0..count]) |attribute| {
            const prefix = if (std.mem.eql(u8, attribute.name, "xmlns")) "" else if (std.mem.startsWith(u8, attribute.name, "xmlns:")) attribute.name[6..] else continue;
            if (self.declarations.items.len >= max_declarations) break;
            try self.declarations.append(self.a, .{ .prefix = prefix, .uri = attribute.value });
        }

        const element = self.qualified(name, true);
        var frame: Frame = .{ .declarations = declared, .commits = false, .is_property = false };
        if (std.mem.eql(u8, element.ns, ns_rdf) and std.mem.eql(u8, element.local, "Description")) {
            for (attributes[0..count]) |attribute| {
                const q = self.qualified(attribute.name, false);
                if (lookup(q.ns, q.local)) |prop| if (prop.kind() == .simple) {
                    const value = try self.decoded(attribute.value);
                    self.setSimple(prop, value);
                };
            }
        } else if (self.prop == null) {
            if (lookup(element.ns, element.local)) |prop| {
                self.prop = prop;
                frame.is_property = true;
                if (prop.kind() == .simple) {
                    frame.commits = true;
                    self.beginText(true);
                }
            }
        } else if (std.mem.eql(u8, element.ns, ns_rdf) and std.mem.eql(u8, element.local, "li") and self.text == null) {
            frame.commits = true;
            var default = true;
            for (attributes[0..count]) |attribute| {
                if (std.mem.eql(u8, attribute.name, "xml:lang")) default = std.ascii.eqlIgnoreCase(attribute.value, "x-default");
            }
            self.beginText(default);
        }
        if (empty) {
            // Its own end comes at once.
            try self.stack.append(self.a, frame);
            try self.endElement();
        } else {
            try self.stack.append(self.a, frame);
        }
        return true;
    }

    const Qualified = struct { ns: []const u8, local: []const u8 };

    /// The namespace URI and local part of `name`. An attribute without a
    /// prefix is in no namespace.
    fn qualified(self: *Parser, name: []const u8, element: bool) Qualified {
        const colon = std.mem.indexOfScalar(u8, name, ':');
        const prefix = if (colon) |c| name[0..c] else "";
        const local = if (colon) |c| name[c + 1 ..] else name;
        if (colon == null and !element) return .{ .ns = "", .local = local };
        var i = self.declarations.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.declarations.items[i].prefix, prefix)) return .{ .ns = self.declarations.items[i].uri, .local = local };
        }
        return .{ .ns = "", .local = local };
    }

    fn endElement(self: *Parser) Allocator.Error!void {
        const frame = self.stack.pop() orelse return;
        if (frame.commits) try self.commit();
        if (frame.is_property) self.prop = null;
        self.declarations.shrinkRetainingCapacity(frame.declarations);
    }

    fn beginText(self: *Parser, default: bool) void {
        self.text = .empty;
        self.default_language = default;
    }

    fn characters(self: *Parser, raw: []const u8, entities: bool) Allocator.Error!void {
        const text = if (self.text) |*t| t else return;
        if (text.items.len >= max_value) return;
        if (entities) {
            try decodeInto(self.a, text, raw);
        } else try text.appendSlice(self.a, raw);
    }

    fn decoded(self: *Parser, raw: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try decodeInto(self.a, &out, raw);
        return out.items;
    }

    /// The text collected is the value of the property or of a list item.
    fn commit(self: *Parser) Allocator.Error!void {
        const text = self.text orelse return;
        self.text = null;
        const prop = self.prop orelse return;
        const value = try clean(self.a, text.items);
        if (value.len == 0) return;
        if (self.total + value.len > max_total) return;
        self.total += value.len;
        switch (prop.kind()) {
            .simple => {
                if (self.simple[@backingInt(prop)] == null) self.simple[@backingInt(prop)] = value;
            },
            .alt => {
                const which: usize = if (prop == .title) 0 else 1;
                // The default language wins; else the first one.
                if (self.simple[@backingInt(prop)] == null or (self.default_language and !self.default_seen[which])) {
                    self.simple[@backingInt(prop)] = value;
                    self.default_seen[which] = self.default_language;
                }
            },
            .list => {
                const list = &self.lists[@backingInt(prop) - @backingInt(Prop.creator)];
                if (list.items.len < max_items) try list.append(self.a, value);
            },
        }
    }

    fn setSimple(self: *Parser, prop: Prop, raw: []const u8) void {
        if (self.simple[@backingInt(prop)] != null) return;
        const value = clean(self.a, raw) catch return;
        if (value.len == 0 or self.total + value.len > max_total) return;
        self.total += value.len;
        self.simple[@backingInt(prop)] = value;
    }

    fn finish(self: *Parser, out: *Xmp) void {
        const s = &self.simple;
        out.title = s[@backingInt(Prop.title)] orelse "";
        out.description = s[@backingInt(Prop.description)] orelse "";
        out.creator_tool = s[@backingInt(Prop.creator_tool)] orelse "";
        out.producer = s[@backingInt(Prop.producer)] orelse "";
        out.keywords = s[@backingInt(Prop.keywords)] orelse "";
        out.create_date = s[@backingInt(Prop.create_date)] orelse "";
        out.modify_date = s[@backingInt(Prop.modify_date)] orelse "";
        out.pdfa_part = s[@backingInt(Prop.pdfa_part)] orelse "";
        out.pdfa_conformance = s[@backingInt(Prop.pdfa_conformance)] orelse "";
        out.creators = self.lists[0].items;
        out.subjects = self.lists[1].items;
        out.languages = self.lists[2].items;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// `raw` with its entities and character references replaced. What is not
/// one of the five or a valid reference stays as written.
fn decodeInto(a: Allocator, out: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < raw.len) {
        if (out.items.len >= max_value) return;
        if (raw[i] != '&') {
            try out.append(a, raw[i]);
            i += 1;
            continue;
        }
        const semi = std.mem.indexOfScalarPos(u8, raw, i, ';');
        if (semi == null or semi.? - i > 10) {
            try out.append(a, '&');
            i += 1;
            continue;
        }
        const name = raw[i + 1 .. semi.?];
        const named: ?u8 = if (std.mem.eql(u8, name, "lt")) '<' else if (std.mem.eql(u8, name, "gt")) '>' else if (std.mem.eql(u8, name, "amp")) '&' else if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else null;
        if (named) |c| {
            try out.append(a, c);
        } else if (name.len > 1 and name[0] == '#') {
            const hex = name[1] == 'x';
            const digits = if (hex) name[2..] else name[1..];
            const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch 0xFFFD;
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(if (std.unicode.utf8ValidCodepoint(cp)) cp else 0xFFFD, &buf) catch 0;
            try out.appendSlice(a, buf[0..n]);
        } else {
            try out.append(a, '&');
            i += 1;
            continue;
        }
        i = semi.? + 1;
    }
}

/// Valid UTF-8 without control characters (but tabs and line breaks), and
/// without white space at either end.
fn clean(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len and out.items.len < max_value) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        }
        const c = s[i];
        if (n == 1 and c < 0x20 and c != '\t' and c != '\n' and c != '\r') {
            i += 1;
            continue;
        }
        try out.appendSlice(a, s[i..][0..n]);
        i += n;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}
