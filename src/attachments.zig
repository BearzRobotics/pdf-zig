// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! File attachments (ISO 32000-1 7.11.4 and 12.5.6.15): `list` finds the files embedded in a
//! document, `extract` gives a file's bytes (decision 0016).
//!
//! **An attachment is data from the document: pdf-zig never opens or runs one, and the name it
//! carries is the document's claim.** A program that saves an attachment must not use its name as
//! a path without checking it (`..`, separators, drive letters, device names).

const std = @import("std");
const Allocator = std.mem.Allocator;
const document = @import("document.zig");
const object = @import("object.zig");
const pages = @import("pages.zig");
const write = @import("write.zig");

const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;

/// Most attachments that are listed, and most name-tree nodes that are visited.
pub const max_attachments = 10_000;
const max_depth = 8;
const max_nodes = 100_000;

pub const Source = enum { document, annotation };

pub const Attachment = struct {
    /// The key of the name tree (UTF-8); empty for the file of an annotation.
    name: []const u8,
    /// The file's name (`/UF`, else `/F`) as UTF-8: what the document says, not a path.
    file_name: []const u8,
    description: []const u8,
    /// The media type of `/Subtype` of the stream (`application/pdf`), or empty.
    mime: []const u8,
    /// `/Params /Size`: what the document claims; the bytes may be more or fewer.
    size: ?u64,
    /// `/Params` dates as stored.
    created: []const u8,
    modified: []const u8,
    source: Source,
    /// For an annotation: its page (0-based).
    page: ?usize,
    /// The embedded file's stream, for `extract`.
    stream: object.Stream,
};

pub const ListOptions = struct {
    /// Also list the files of file attachment annotations on the pages.
    annotations: bool = false,
};

/// The files embedded in `doc`, allocated from `a` (use an arena). Entries that are not usable
/// (a file specification without an embedded file, of another type, damaged) are left out. At most
/// `max_attachments`, from a name tree of at most eight levels.
pub fn list(a: Allocator, doc: *Document, options: ListOptions) Allocator.Error![]const Attachment {
    var out: std.ArrayList(Attachment) = .empty;
    var left: usize = write.max_listed_bytes;
    const found = try entries(a, doc, &left);
    for (found) |e| {
        if (try attachmentOf(a, doc, e.key, e.value, .document, null, &left)) |att| try out.append(a, att);
    }
    if (options.annotations) {
        const tree = try pages.PageList.build(doc);
        for (0..tree.entries.len) |index| {
            const page = pages.page(doc, tree, index) orelse continue;
            for (doc.getArray(page.dict, "Annots") orelse &.{}) |item| {
                if (out.items.len >= max_attachments) break;
                const annot = doc.resolve(item).asDict() orelse continue;
                if (!std.mem.eql(u8, doc.getName(annot, "Subtype") orelse "", "FileAttachment")) continue;
                const fs = annot.get("FS") orelse continue;
                if (try attachmentOf(a, doc, "", fs, .annotation, index, &left)) |att| {
                    var named = att;
                    // The annotation's own description, when the file has none.
                    if (named.description.len == 0) if (doc.get(annot, "Contents")) |c| if (c == .string) {
                        named.description = try write.listedText(a, c.string, &left);
                    };
                    try out.append(a, named);
                }
            }
        }
    }
    return out.items;
}

/// A name-tree entry: the key as UTF-8, and the value as it is in the tree (a reference or a
/// file specification).
pub const Entry = struct { key: []const u8, value: Object };

/// The entries of `/Names /EmbeddedFiles`, in the tree's order, at most `max_attachments`.
/// Allocated from `a`.
pub fn entries(a: Allocator, doc: *Document, left: *usize) Allocator.Error![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    const cat = doc.catalog() orelse return out.items;
    const names = doc.getDict(cat, "Names") orelse return out.items;
    const root = doc.getDict(names, "EmbeddedFiles") orelse return out.items;
    try treeEntries(a, doc, root, &out, left);
    return out.items;
}

/// The entries of the name tree at `root`, as `entries` gives them.
pub fn treeEntries(a: Allocator, doc: *Document, root: Dict, out: *std.ArrayList(Entry), left: *usize) Allocator.Error!void {
    var nodes: usize = 0;
    try walk(a, doc, root, 0, out, left, &nodes);
}

fn walk(a: Allocator, doc: *Document, node: Dict, depth: usize, out: *std.ArrayList(Entry), left: *usize, nodes: *usize) Allocator.Error!void {
    nodes.* += 1;
    if (nodes.* > max_nodes or depth > max_depth) return;
    if (doc.getArray(node, "Names")) |pairs| {
        var i: usize = 0;
        while (i + 1 < pairs.len) : (i += 2) {
            if (out.items.len >= max_attachments) return;
            const key = doc.resolve(pairs[i]);
            if (key != .string) continue;
            try out.append(a, .{ .key = try write.listedText(a, key.string, left), .value = pairs[i + 1] });
        }
    }
    if (doc.getArray(node, "Kids")) |kids| for (kids) |kid| {
        const child = doc.resolve(kid).asDict() orelse continue;
        try walk(a, doc, child, depth + 1, out, left, nodes);
    };
}

/// The embedded file stream of a file specification, by the order of 7.11.3: `/UF`, `/F`, then the
/// old platform keys.
pub fn embeddedStream(doc: *Document, fs: Dict) ?object.Stream {
    const ef = doc.getDict(fs, "EF") orelse return null;
    for ([_][]const u8{ "UF", "F", "DOS", "Mac", "Unix" }) |key| {
        if (doc.get(ef, key)) |s| if (s == .stream) return s.stream;
    }
    return null;
}

/// Whether `value` (a name-tree value) is a file specification with an embedded file.
pub fn isEmbedded(doc: *Document, value: Object) bool {
    const fs = doc.resolve(value).asDict() orelse return false;
    return embeddedStream(doc, fs) != null;
}

fn attachmentOf(a: Allocator, doc: *Document, key: []const u8, value: Object, source: Source, page: ?usize, left: *usize) Allocator.Error!?Attachment {
    const fs = doc.resolve(value).asDict() orelse return null;
    const stream = embeddedStream(doc, fs) orelse return null;
    var file_name: []const u8 = "";
    for ([_][]const u8{ "UF", "F" }) |k| {
        if (doc.get(fs, k)) |n| if (n == .string and n.string.len > 0) {
            file_name = try write.listedText(a, n.string, left);
            break;
        };
    }
    var att: Attachment = .{
        .name = key,
        .file_name = file_name,
        .description = "",
        .mime = "",
        .size = null,
        .created = "",
        .modified = "",
        .source = source,
        .page = page,
        .stream = stream,
    };
    if (doc.get(fs, "Desc")) |d| if (d == .string) {
        att.description = try write.listedText(a, d.string, left);
    };
    if (doc.getName(stream.dict, "Subtype")) |sub| {
        if (sub.len <= 255) att.mime = try a.dupe(u8, sub);
    }
    if (doc.getDict(stream.dict, "Params")) |params| {
        if (doc.getInt(params, "Size")) |n| if (n >= 0) {
            att.size = @intCast(n);
        };
        if (doc.get(params, "CreationDate")) |d| if (d == .string) {
            att.created = try write.listedText(a, d.string, left);
        };
        if (doc.get(params, "ModDate")) |d| if (d == .string) {
            att.modified = try write.listedText(a, d.string, left);
        };
    }
    return att;
}

pub const ExtractError = error{
    /// The data is longer than the limit the caller gave.
    TooLarge,
    /// The stream could not be decoded (a damaged or unsupported filter, or a stream that is not
    /// readable).
    Undecodable,
    OutOfMemory,
};

/// The bytes of an attachment, decoded, allocated from `a`. `max_bytes` bounds the result: more
/// is `error.TooLarge`. (Decoding is also bounded by `Document.Options.max_stream_bytes`.)
pub fn extract(a: Allocator, doc: *Document, att: Attachment, max_bytes: usize) ExtractError![]const u8 {
    const data = doc.streamDataIn(a, att.stream) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Undecodable,
    };
    if (data.len > max_bytes) return error.TooLarge;
    return data;
}

// ---- tests -------------------------------------------------------------------------

const testing = std.testing;
const compose = @import("compose.zig");
const tests = @import("interp_tests.zig");

fn written(a: Allocator, b: *const compose.Builder) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try b.write(&out.writer);
    return out.written();
}

/// A document of one blank page, with the files attached.
fn withFiles(a: Allocator, files: []const struct { []const u8, []const u8, compose.Builder.AttachOptions }) ![]u8 {
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    for (files) |f| _ = try b.attach(f[0], f[1], f[2]);
    return written(a, &b);
}

/// A one-page file with the given catalog entries and extra objects (numbered from 4).
fn rawFile(a: Allocator, catalog_extra: []const u8, extra: []const []const u8) ![]u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{catalog_extra}));
    try bodies.append(a, "<< /Type /Pages /Kids [3 0 R] /Count 1 >>");
    try bodies.append(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [] >>");
    for (extra) |e| try bodies.append(a, e);
    return tests.buildFile(a, bodies.items);
}

fn streamObject(a: Allocator, dict: []const u8, data: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<< {s} /Length {d} >>\nstream\n{s}\nendstream", .{ dict, data.len, data });
}

test "files attached by the builder are listed with their data, and extract gives the bytes back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 100_000);
    for (big, 0..) |*c, i| c.* = @intCast("compress me "[i % 12]);
    var noise: [300]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&noise);
    const bytes = try withFiles(a, &.{
        .{ "notes.txt", "hello, attachments\n", .{ .description = "Some \xe2\x82\xac notes", .mime = "text/plain", .modified = "D:20261127120000Z" } },
        .{ "empty", "", .{} },
        .{ "big.bin", big, .{ .file_name = "big data.bin", .mime = "application/octet-stream" } },
        .{ "noise", &noise, .{} },
        .{ "\xc3\xa9t\xc3\xa9.txt", "utf-8 name", .{} },
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    try testing.expectEqual(@as(usize, 5), found.len);
    // The tree is sorted by the names as written: ASCII names, then the one in UTF-16 (FE FF ...).
    const names = [_][]const u8{ "big.bin", "empty", "noise", "notes.txt", "\xc3\xa9t\xc3\xa9.txt" };
    for (names, found) |want, att| try testing.expectEqualStrings(want, att.name);
    const notes = found[3];
    try testing.expectEqualStrings("notes.txt", notes.file_name);
    try testing.expectEqualStrings("Some \xe2\x82\xac notes", notes.description);
    try testing.expectEqualStrings("text/plain", notes.mime);
    try testing.expectEqual(@as(?u64, 19), notes.size);
    try testing.expectEqualStrings("D:20261127120000Z", notes.modified);
    try testing.expectEqual(Source.document, notes.source);
    try testing.expectEqualStrings("big data.bin", found[0].file_name);
    try testing.expectEqualStrings("\xc3\xa9t\xc3\xa9.txt", found[4].file_name);
    // The data, and the checksum that was written (MD5 of the uncompressed bytes).
    const contents = [_][]const u8{ big, "", &noise, "hello, attachments\n", "utf-8 name" };
    for (found, contents) |att, want| {
        const got = try extract(a, &doc, att, 1 << 20);
        try testing.expectEqualSlices(u8, want, got);
        const params = doc.getDict(att.stream.dict, "Params").?;
        const sum = doc.get(params, "CheckSum").?.string;
        try testing.expectEqualSlices(u8, &std.crypto.hash.Md5.hashResult(want), sum);
    }
    // The compressible one is stored compressed, the random one as it is.
    try testing.expect(found[0].stream.data.len < big.len / 10);
    try testing.expectEqual(@as(usize, 300), found[2].stream.data.len);
}

test "names that are taken get a number, and a literal number is respected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    try testing.expectEqualStrings("a.txt", try b.attach("a.txt", "1", .{}));
    try testing.expectEqualStrings("a.txt (2)", try b.attach("a.txt", "2", .{}));
    try testing.expectEqualStrings("a.txt (3)", try b.attach("a.txt", "3", .{}));
    try testing.expectEqualStrings("b (2)", try b.attach("b (2)", "4", .{}));
    try testing.expectEqualStrings("b", try b.attach("b", "5", .{}));
    try testing.expectEqualStrings("b (3)", try b.attach("b", "6", .{}));
    var doc = try Document.open(testing.allocator, try written(a, &b), .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    try testing.expectEqual(@as(usize, 6), found.len);
    const want = [_][]const u8{ "a.txt", "a.txt (2)", "a.txt (3)", "b", "b (2)", "b (3)" };
    for (want, found) |w, att| try testing.expectEqualStrings(w, att.name);
    // Each has its own data.
    for (found, [_][]const u8{ "1", "2", "3", "5", "4", "6" }) |att, data| try testing.expectEqualStrings(data, try extract(a, &doc, att, 10));
}

test "attach refuses what it cannot write, and refusing adds nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    const long = try a.alloc(u8, 4097);
    @memset(long, 'x');
    const Bad = struct { []const u8, compose.Builder.AttachOptions };
    for ([_]Bad{
        .{ "", .{} },
        .{ "\xff", .{} },
        .{ long, .{} },
        .{ "x", .{ .file_name = "\xc0\x80" } },
        .{ "x", .{ .file_name = long } },
        .{ "x", .{ .description = "\xff" } },
        .{ "x", .{ .mime = "text" } },
        .{ "x", .{ .mime = "/plain" } },
        .{ "x", .{ .mime = "text/" } },
        .{ "x", .{ .mime = "te xt/plain" } },
        .{ "x", .{ .mime = "text/plain/extra" } },
        .{ "x", .{ .modified = "yesterday" } },
    }) |c| try testing.expectError(error.BadValue, b.attach(c[0], "data", c[1]));
    try testing.expectEqual(@as(usize, 0), b.attachments.items.len);
    // And what is allowed.
    _ = try b.attach("x", "data", .{ .mime = "application/vnd.api+json", .modified = "D:2026" });
    try testing.expectEqual(@as(usize, 1), b.attachments.items.len);
    var doc = try Document.open(testing.allocator, try written(a, &b), .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("application/vnd.api+json", found[0].mime);
}

test "no more than max_attachments are accepted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    for (0..max_attachments) |i| _ = try b.attach(try std.fmt.allocPrint(a, "f{d}", .{i}), "", .{});
    try testing.expectError(error.TooLarge, b.attach("one more", "", .{}));
    try testing.expectEqual(@as(usize, max_attachments), b.attachments.items.len);
}

test "name trees as files write them: kids, direct specifications, precedence, and what is not a file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{
        "<< /Kids [5 0 R << /Limits [(c) (d)] /Names [(c) 8 0 R (d) << /Type /Filespec /F (direct.txt) /EF << /F 9 0 R >> >>] >>] >>",
        "<< /Limits [(a) (b)] /Names [(a) 6 0 R (b) 7 0 R (skip1) 11 0 R (skip2) (just a path) (skip3) 42 99 12 0 R (odd)] >>",
        // UF wins over F, in the name and the stream.
        "<< /Type /Filespec /F (old.txt) /UF (new.txt) /Desc (the first) /EF << /F 9 0 R /UF 10 0 R >> >>",
        // Only /F; the stream says its media type with an escaped slash, and a negative size.
        "<< /Type /Filespec /F (only-f.txt) /EF << /F 12 0 R >> >>",
        // /DOS only.
        "<< /Type /Filespec /DOS (dos.txt) /EF << /DOS 9 0 R >> >>",
        try streamObject(a, "/Type /EmbeddedFile", "from F"),
        try streamObject(a, "/Type /EmbeddedFile", "from UF"),
        // A specification with no embedded file, not a dictionary: skipped.
        "<< /Type /Filespec /F (web.txt) /FS /URL >>",
        try streamObject(a, "/Subtype /application#2Fpdf /Params << /Size -5 /CreationDate (D:2020) >>", "pdf data"),
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    // Object 8 (the DOS-only spec) is not in the tree; its key `c` has no file name but has data.
    const want_names = [_][]const u8{ "a", "b", "c", "d" };
    try testing.expectEqual(want_names.len, found.len);
    for (want_names, found) |w, att| try testing.expectEqualStrings(w, att.name);
    try testing.expectEqualStrings("new.txt", found[0].file_name);
    try testing.expectEqualStrings("the first", found[0].description);
    try testing.expectEqualStrings("from UF", try extract(a, &doc, found[0], 100));
    try testing.expectEqualStrings("only-f.txt", found[1].file_name);
    try testing.expectEqualStrings("application/pdf", found[1].mime);
    try testing.expectEqual(@as(?u64, null), found[1].size);
    try testing.expectEqualStrings("D:2020", found[1].created);
    try testing.expectEqualStrings("", found[2].file_name);
    try testing.expectEqualStrings("from F", try extract(a, &doc, found[2], 100));
    try testing.expectEqualStrings("direct.txt", found[3].file_name);
}

test "file attachment annotations are listed on request, with their page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [5 0 R 6 0 R 7 0 R] >>",
        "<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 10 10] /Contents (the note) /FS 8 0 R >>",
        "<< /Type /Annot /Subtype /Text /Rect [0 0 10 10] /Contents (not a file) >>",
        "<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 10 10] /FS << /F (direct.txt) /Desc (own) /EF << /F 9 0 R >> >> /Contents (ignored) >>",
        "<< /Type /Filespec /F (a.txt) /EF << /F 9 0 R >> >>",
        try streamObject(a, "/Type /EmbeddedFile", "annotation data"),
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), (try list(a, &doc, .{})).len);
    const found = try list(a, &doc, .{ .annotations = true });
    try testing.expectEqual(@as(usize, 2), found.len);
    for (found) |att| {
        try testing.expectEqual(Source.annotation, att.source);
        try testing.expectEqual(@as(?usize, 1), att.page);
        try testing.expectEqualStrings("", att.name);
        try testing.expectEqualStrings("annotation data", try extract(a, &doc, att, 100));
    }
    try testing.expectEqualStrings("a.txt", found[0].file_name);
    try testing.expectEqualStrings("the note", found[0].description);
    try testing.expectEqualStrings("direct.txt", found[1].file_name);
    try testing.expectEqualStrings("own", found[1].description);
}

test "extract is bounded and reports damage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try rawFile(a, "/Names << /EmbeddedFiles << /Names [(ok) 4 0 R (bad) 5 0 R] >> >>", &.{
        "<< /F (ok.txt) /EF << /F 6 0 R >> >>",
        "<< /F (bad.txt) /EF << /F 7 0 R >> >>",
        try streamObject(a, "", "0123456789"),
        try streamObject(a, "/Filter /NoSuchFilter", "whatever"),
    });
    var doc = try Document.open(testing.allocator, bytes, .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("0123456789", try extract(a, &doc, found[0], 10));
    try testing.expectError(error.TooLarge, extract(a, &doc, found[0], 9));
    try testing.expectError(error.Undecodable, extract(a, &doc, found[1], 100));
}

test "hostile name trees: a cycle, depth, long keys, and thousands of entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = "<< /F (f) /EF << /F 5 0 R >> >>";
    const data = try streamObject(a, "", "x");
    // A tree whose kid is itself.
    const cycle = try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{ "<< /Kids [4 0 R] /Names [(a) 6 0 R] >>", data, spec });
    var d1 = try Document.open(testing.allocator, cycle, .{});
    defer d1.deinit();
    const c = try list(a, &d1, .{});
    try testing.expect(c.len >= 1 and c.len <= max_depth + 2);
    // Twelve levels: what is below the ninth is not read.
    var deep: std.ArrayList(u8) = .empty;
    for (0..12) |_| try deep.appendSlice(a, "<< /Kids [");
    try deep.appendSlice(a, "<< /Names [(a) 6 0 R] >>");
    for (0..12) |_| try deep.appendSlice(a, "] >>");
    const too_deep = try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{ deep.items, data, spec });
    var d2 = try Document.open(testing.allocator, too_deep, .{});
    defer d2.deinit();
    try testing.expectEqual(@as(usize, 0), (try list(a, &d2, .{})).len);
    // 10,005 entries: 10,000 are listed.
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "<< /Names [");
    for (0..max_attachments + 5) |i| try many.print(a, "(k{d}) 6 0 R ", .{i});
    try many.appendSlice(a, "] >>");
    const big = try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{ many.items, data, spec });
    var d3 = try Document.open(testing.allocator, big, .{});
    defer d3.deinit();
    try testing.expectEqual(@as(usize, max_attachments), (try list(a, &d3, .{})).len);
    // One page with 10,005 file attachment annotations: 10,000 are listed.
    var annots: std.ArrayList(u8) = .empty;
    try annots.appendSlice(a, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /Annots [");
    for (0..max_attachments + 5) |_| try annots.appendSlice(a, "5 0 R ");
    try annots.appendSlice(a, "] >>");
    const crowded = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        annots.items,
        data,
        "<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 1 1] /FS << /F (f) /EF << /F 4 0 R >> >> >>",
    });
    var d5 = try Document.open(testing.allocator, crowded, .{});
    defer d5.deinit();
    try testing.expectEqual(@as(usize, max_attachments), (try list(a, &d5, .{ .annotations = true })).len);
    // No catalog entries at all.
    const none = try rawFile(a, "", &.{});
    var d4 = try Document.open(testing.allocator, none, .{});
    defer d4.deinit();
    try testing.expectEqual(@as(usize, 0), (try list(a, &d4, .{ .annotations = true })).len);
}

test "importing pages carries the attachments only when asked, under unused names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src = try Document.open(testing.allocator, try withFiles(a, &.{
        .{ "a.txt", "source a", .{ .mime = "text/plain" } },
        .{ "b.txt", "source b", .{ .description = "bee" } },
    }), .{});
    defer src.deinit();

    var plain = compose.Builder.init(testing.allocator, .{});
    defer plain.deinit();
    try plain.importPages(&src, &.{0}, .{});
    var d0 = try Document.open(testing.allocator, try written(a, &plain), .{});
    defer d0.deinit();
    try testing.expectEqual(@as(usize, 0), (try list(a, &d0, .{})).len);

    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    _ = try b.attach("a.txt", "mine", .{});
    try b.importPages(&src, &.{0}, .{ .attachments = true });
    var d1 = try Document.open(testing.allocator, try written(a, &b), .{});
    defer d1.deinit();
    const found = try list(a, &d1, .{});
    try testing.expectEqual(@as(usize, 3), found.len);
    const want = [_]struct { []const u8, []const u8 }{ .{ "a.txt", "mine" }, .{ "a.txt (2)", "source a" }, .{ "b.txt", "source b" } };
    for (want, found) |w, att| {
        try testing.expectEqualStrings(w[0], att.name);
        try testing.expectEqualStrings(w[1], try extract(a, &d1, att, 100));
    }
    try testing.expectEqualStrings("text/plain", found[1].mime);
    try testing.expectEqualStrings("bee", found[2].description);
    try testing.expectEqualStrings("b.txt", found[2].file_name);
}

test "carrying copes with direct specifications, shared streams, entries that are not files, and failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try rawFile(a, "/Names << /EmbeddedFiles << /Names [(direct) << /F (d.txt) /EF << /F 6 0 R >> >> (shared1) 4 0 R (shared2) 5 0 R (url) 7 0 R () 4 0 R] >> >>", &.{
        "<< /F (s1.txt) /EF << /F 6 0 R >> >>",
        "<< /F (s2.txt) /EF << /UF 6 0 R >> >>",
        try streamObject(a, "", "shared bytes"),
        "<< /F (web) /FS /URL >>",
    });
    var src = try Document.open(testing.allocator, bytes, .{});
    defer src.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&src, &.{0}, .{ .attachments = true });
    var out = try Document.open(testing.allocator, try written(a, &b), .{});
    defer out.deinit();
    const found = try list(a, &out, .{});
    // `url` is not a file; the empty key is named `file`.
    try testing.expectEqual(@as(usize, 4), b.attachments.items.len);
    try testing.expectEqual(@as(usize, 4), found.len);
    const names = [_][]const u8{ "direct", "file", "shared1", "shared2" };
    for (names, found) |w, att| {
        try testing.expectEqualStrings(w, att.name);
        try testing.expectEqualStrings("shared bytes", try extract(a, &out, att, 100));
    }
    // The shared stream is copied once.
    try testing.expectEqual(@intFromPtr(found[2].stream.data.ptr), @intFromPtr(found[3].stream.data.ptr));

    // A failed import adds no attachments.
    const before = b.attachments.items.len;
    try testing.expectError(error.NoSuchPage, b.importPages(&src, &.{ 0, 99 }, .{ .attachments = true }));
    try testing.expectEqual(before, b.attachments.items.len);
}

test "a file attachment annotation on an imported page comes with the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /FileAttachment /Rect [0 0 10 10] /Contents (note) /FS << /F (n.txt) /EF << /F 5 0 R >> >> >>",
        try streamObject(a, "", "annotated"),
    });
    var src = try Document.open(testing.allocator, bytes, .{});
    defer src.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.importPages(&src, &.{0}, .{});
    var out = try Document.open(testing.allocator, try written(a, &b), .{});
    defer out.deinit();
    const found = try list(a, &out, .{ .annotations = true });
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("annotated", try extract(a, &out, found[0], 100));
    try testing.expectEqualStrings("note", found[0].description);
}

fn firstSpec(doc: *Document) !Dict {
    const cat = doc.catalog().?;
    const names = doc.getDict(cat, "Names").?;
    const tree = doc.getDict(names, "EmbeddedFiles").?;
    const pairs = doc.getArray(tree, "Names").?;
    return doc.resolve(pairs[1]).asDict().?;
}

test "the file specification the builder writes serves old and new readers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try withFiles(a, &.{.{ "k", "data", .{ .file_name = "\xc3\xa9\x01.txt" } }}), .{});
    defer doc.deinit();
    const spec = try firstSpec(&doc);
    // `/F` is ASCII only; `/UF` has the real name.
    try testing.expectEqualStrings("___.txt", doc.get(spec, "F").?.string);
    const found = try list(a, &doc, .{});
    try testing.expectEqualStrings("\xc3\xa9\x01.txt", found[0].file_name);
    // Both keys of `/EF` name the stream.
    const ef = doc.getDict(spec, "EF").?;
    try testing.expect(doc.get(ef, "F").? == .stream);
    try testing.expect(doc.get(ef, "UF").? == .stream);
}

test "attach: the limits of the description and of the media type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    try b.addBlankPage(10, 10);
    const desc = try a.alloc(u8, 64 * 1024 + 1);
    @memset(desc, 'x');
    try testing.expectError(error.BadValue, b.attach("x", "", .{ .description = desc }));
    const mime = try a.alloc(u8, 128);
    @memset(mime, 'b');
    mime[1] = '/';
    try testing.expectError(error.BadValue, b.attach("x", "", .{ .mime = mime }));
    _ = try b.attach("x", "", .{ .mime = mime[0..127] });
    try testing.expectEqual(@as(usize, 1), b.attachments.items.len);
    // A media type without a slash is not one.
    try testing.expectError(error.BadValue, b.attach("y", "", .{ .mime = "plain" }));
}

test "what is not a stream, an empty name and a long media type do not count" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const letters = try a.alloc(u8, 300);
    @memset(letters, 'a');
    const long_type = try std.fmt.allocPrint(a, "/Subtype /{s}", .{letters});
    var doc = try Document.open(testing.allocator, try rawFile(a, "/Names << /EmbeddedFiles << /Names [(a) 4 0 R (b) 5 0 R] >> >>", &.{
        // `/UF` is not a stream: `/F` is used. The name `/UF` is empty: `/F` is used.
        "<< /UF () /F (real.txt) /EF << /UF 42 /F 6 0 R >> >>",
        "<< /F (long) /EF << /F 7 0 R >> >>",
        try streamObject(a, "", "x"),
        try streamObject(a, long_type, "y"),
    }), .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("real.txt", found[0].file_name);
    try testing.expectEqualStrings("x", try extract(a, &doc, found[0], 10));
    try testing.expectEqualStrings("", found[1].mime);
}

test "an annotation that is not a file attachment is not listed, whatever it holds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = try Document.open(testing.allocator, try tests.buildFile(a, &.{
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] /Annots [4 0 R] >>",
        "<< /Type /Annot /Subtype /Link /Rect [0 0 10 10] /FS << /F (x) /EF << /F 5 0 R >> >> >>",
        try streamObject(a, "", "x"),
    }), .{});
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 0), (try list(a, &doc, .{ .annotations = true })).len);
}

test "the name tree walk stops at its limits of entries and of nodes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try streamObject(a, "", "x");
    const spec = "<< /F (f) /EF << /F 5 0 R >> >>";
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, "<< /Names [");
    for (0..max_attachments + 5) |i| try many.print(a, "(k{d}) 6 0 R ", .{i});
    try many.appendSlice(a, "] >>");
    var d1 = try Document.open(testing.allocator, try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{ many.items, data, spec }), .{});
    defer d1.deinit();
    var left: usize = write.max_listed_bytes;
    try testing.expectEqual(@as(usize, max_attachments), (try entries(a, &d1, &left)).len);
    // More empty nodes than the walk visits, and a leaf after them.
    var kids: std.ArrayList(u8) = .empty;
    try kids.appendSlice(a, "<< /Kids [");
    for (0..max_nodes + 1) |_| try kids.appendSlice(a, "7 0 R ");
    try kids.appendSlice(a, "8 0 R] >>");
    var d2 = try Document.open(testing.allocator, try rawFile(a, "/Names << /EmbeddedFiles 4 0 R >>", &.{ kids.items, data, spec, "<< >>", "<< /Names [(late) 6 0 R] >>" }), .{});
    defer d2.deinit();
    left = write.max_listed_bytes;
    try testing.expectEqual(@as(usize, 0), (try entries(a, &d2, &left)).len);
}

test "extract reports a lack of memory as such" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, 600);
    @memset(text, 'z');
    var doc = try Document.open(testing.allocator, try withFiles(a, &.{.{ "k", text, .{} }}), .{});
    defer doc.deinit();
    const found = try list(a, &doc, .{});
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, extract(failing.allocator(), &doc, found[0], 1 << 20));
}

test "carrying stops at the limit, and a failed carry leaves no attachment behind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src = try Document.open(testing.allocator, try withFiles(a, &.{ .{ "s1", "1", .{} }, .{ "s2", "2", .{} } }), .{});
    defer src.deinit();
    var b = compose.Builder.init(testing.allocator, .{});
    defer b.deinit();
    for (0..max_attachments - 1) |i| _ = try b.attach(try std.fmt.allocPrint(a, "f{d}", .{i}), "", .{});
    try testing.expectError(error.TooLarge, b.importPages(&src, &.{0}, .{ .attachments = true }));
    try testing.expectEqual(@as(usize, max_attachments - 1), b.attachments.items.len);
    try testing.expectEqual(@as(usize, 0), b.page_list.items.len);
}

test "an attachment that does not fit leaves the builder as it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b = compose.Builder.init(testing.allocator, .{ .max_bytes = 4000 });
    defer b.deinit();
    try b.addBlankPage(10, 10);
    _ = try b.attach("first", "x", .{});
    const extra = b.extra_bytes;
    const desc = try a.alloc(u8, 3000);
    @memset(desc, 'd');
    try testing.expectError(error.TooLarge, b.attach("big", "x", .{ .description = desc }));
    try testing.expectEqual(extra, b.extra_bytes);
    try testing.expectEqual(@as(usize, 1), b.attachments.items.len);
    _ = try b.attach("second", "x", .{});
    try testing.expectEqual(@as(usize, 2), b.attachments.items.len);
}
