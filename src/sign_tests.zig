// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! `sign.sign`: what it writes and what it refuses. The signer here is a
//! stand-in that signs nothing: its value is a digest of what it was handed.

const std = @import("std");
const pdf = @import("root.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const sign = pdf.sign;
const signature = pdf.signature;
const files = @import("signature_tests.zig");
const expectSoundFile = @import("interp_tests.zig").expectSoundFile;

/// 2030-01-02 03:04:05 UTC.
const time: i64 = 1_893_553_445;

const Sha256 = std.crypto.hash.sha2.Sha256;

const Stand = struct {
    /// What it answers in place of the digest.
    value: ?[]const u8 = null,
    fail: ?sign.SignerError = null,
    size: usize = 1000,
    calls: usize = 0,
    seen: ?sign.Format = null,
    seen_time: i64 = 0,
    stamping: bool = false,
    asked_stamped: bool = false,

    fn signer(self: *Stand) sign.Signer {
        return .{ .ptr = self, .vtable = &.{ .max_size = maxSize, .sign = answer } };
    }
    fn maxSize(ptr: *anyopaque, time_stamped: bool) usize {
        const self: *Stand = @ptrCast(@alignCast(ptr));
        self.asked_stamped = time_stamped;
        return self.size;
    }
    fn answer(ptr: *anyopaque, a: Allocator, request: sign.Request) sign.SignerError![]const u8 {
        const self: *Stand = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        self.seen = request.format;
        self.seen_time = request.time;
        self.stamping = request.time_stamper != null;
        if (self.fail) |err| return err;
        if (self.value) |value| return value;
        return digestValue(a, request.signed);
    }
};

/// A stand-in value: DER shaped, holding the digest of the signed pieces.
fn digestValue(a: Allocator, signed: [2][]const u8) Allocator.Error![]const u8 {
    var hash = Sha256.init(.{});
    for (signed) |piece| hash.update(piece);
    const out = try a.alloc(u8, 34);
    out[0] = 0x04;
    out[1] = 32;
    hash.final(out[2..34]);
    return out;
}

const catalog = "<< /Type /Catalog /Pages 2 0 R >>";
const tree = "<< /Type /Pages /Kids [3 0 R] /Count 1 /MediaBox [0 0 200 300] >>";
const page = "<< /Type /Page /Parent 2 0 R >>";

fn plain(a: Allocator) ![]const u8 {
    return files.buildFile(a, &.{ catalog, tree, page });
}

/// A file whose form has these fields, objects 4 and on, and what they need.
fn withFields(a: Allocator, catalog_extra: []const u8, objects: []const []const u8, field_numbers: []const u8) ![]const u8 {
    var bodies: std.ArrayList([]const u8) = .empty;
    try bodies.append(a, try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [{s}] >> {s} >>", .{ field_numbers, catalog_extra }));
    try bodies.appendSlice(a, &.{ tree, "<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>" });
    try bodies.appendSlice(a, objects);
    return files.buildFile(a, bodies.items);
}

const empty_field = "<< /Type /Annot /Subtype /Widget /FT /Sig /T (here) /Rect [10 20 110 70] /P 3 0 R >>";

fn run(a: Allocator, bytes: []const u8, options: sign.Options, stand: *Stand) ![]const u8 {
    var doc = try pdf.Document.open(a, bytes, .{});
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    sign.sign(a, &doc, options, stand.signer(), &out.writer) catch |err| {
        // Nothing is written by a call that fails.
        try testing.expectEqual(@as(usize, 0), out.written().len);
        return err;
    };
    return out.written();
}

const Listed = struct { doc: *pdf.Document, found: []signature.Signature, fields: []pdf.form.Field };

fn listed(a: Allocator, bytes: []const u8) !Listed {
    const doc = try a.create(pdf.Document);
    doc.* = try pdf.Document.open(a, bytes, .{});
    const list = try pdf.pages.PageList.build(doc);
    return .{ .doc = doc, .found = try signature.list(a, doc, list, .{}), .fields = try pdf.form.fields(a, doc, list) };
}

fn catalogOf(doc: *pdf.Document) pdf.Dict {
    return doc.catalog().?;
}

test "a new invisible signature covers the whole file but its value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = try plain(a);
    var stand: Stand = .{};
    const signed = try run(a, original, .{ .time = time, .claims = .{ .name = "Ann \u{e9}", .reason = "agreed", .location = "here", .contact = "ann@example.org" } }, &stand);
    try testing.expect(std.mem.startsWith(u8, signed, original));
    try expectSoundFile(signed);

    const r = try listed(a, signed);
    try testing.expectEqual(@as(usize, 1), r.found.len);
    const s = r.found[0];
    try testing.expectEqual(signature.Kind.approval, s.kind);
    try testing.expectEqualStrings("Signature1", s.field_name);
    try testing.expectEqualStrings("Ann \u{e9}", s.claims.name.?);
    try testing.expectEqualStrings("agreed", s.claims.reason.?);
    try testing.expectEqualStrings("here", s.claims.location.?);
    try testing.expectEqualStrings("ann@example.org", s.claims.contact.?);
    try testing.expectEqualStrings("D:20300102030405Z", s.claims.date.?);
    try testing.expectEqualStrings("adbe.pkcs7.detached", s.sub_filter.?);
    try testing.expectEqualStrings("Adobe.PPKLite", s.filter.?);
    try testing.expectEqual(signed.len, s.coverage.sound.end);
    try testing.expectEqual(signature.After.nothing, s.after);

    // The signer was handed the whole file but the value, once.
    const range = s.coverage.sound.byte_range;
    const expected = try digestValue(a, .{ signed[0..range[1]], signed[range[2]..] });
    try testing.expectEqualSlices(u8, expected, s.value[0..expected.len]);
    try testing.expect(std.mem.allEqual(u8, s.value[expected.len..], 0));
    try testing.expectEqual(@as(usize, 1000), s.value.len);
    try testing.expectEqual(@as(usize, 1), stand.calls);
    try testing.expectEqual(sign.Format.pkcs7_detached, stand.seen.?);
    try testing.expectEqual(time, stand.seen_time);
    try testing.expect(!stand.stamping and !stand.asked_stamped);

    // An invisible widget on the page, and the form says what it holds.
    const widget = r.fields[0].widgets[0];
    try testing.expectEqual(@as(?usize, 0), widget.page);
    try testing.expectEqual(@as(f64, 0), widget.rect.width());
    const dict = r.doc.getObject(widget.num).asDict().?;
    try testing.expectEqual(@as(?i64, 132), r.doc.getInt(dict, "F"));
    try testing.expect(dict.get("AP") == null);
    const acro = r.doc.getDict(catalogOf(r.doc), "AcroForm").?;
    try testing.expectEqual(@as(?i64, 3), r.doc.getInt(acro, "SigFlags"));
    try testing.expect(catalogOf(r.doc).get("Perms") == null);
    try testing.expect(catalogOf(r.doc).get("Extensions") == null);
    try testing.expect(r.doc.getDict(r.doc.getObject(s.field_num).asDict().?, "Reference") == null);
}

test "a claim that reads like the value does not move it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{ .size = 40 };
    const trick = "/ByteRange [0 9999999999 9999999999 9999999999] /Contents <" ++ @as([80]u8, @splat('0')) ++ ">";
    const signed = try run(a, try plain(a), .{ .time = time, .claims = .{ .reason = trick, .name = "\n9 0 obj\n" } }, &stand);
    const s = (try listed(a, signed)).found[0];
    try testing.expectEqualStrings(trick, s.claims.reason.?);
    try testing.expectEqual(signed.len, s.coverage.sound.end);
}

test "a second signature leaves the first one's bytes alone" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const first = try run(a, try plain(a), .{ .time = time }, &stand);
    const second = try run(a, first, .{ .time = time }, &stand);
    try testing.expect(std.mem.startsWith(u8, second, first));
    try expectSoundFile(second);
    const r = try listed(a, second);
    try testing.expectEqual(@as(usize, 2), r.found.len);
    try testing.expectEqualStrings("Signature1", r.found[0].field_name);
    try testing.expectEqualStrings("Signature2", r.found[1].field_name);
    try testing.expectEqual(first.len, r.found[0].coverage.sound.end);
    try testing.expectEqual(second.len, r.found[1].coverage.sound.end);
    try testing.expect(r.found[0].after == .changed);
    try testing.expectEqual(signature.After.nothing, r.found[1].after);
}

test "an existing empty field is signed, and keeps its place" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const signed = try run(a, try withFields(a, "", &.{empty_field}, "4 0 R"), .{ .time = time, .field = .{ .existing = 4 } }, &stand);
    try expectSoundFile(signed);
    const r = try listed(a, signed);
    try testing.expectEqual(@as(usize, 1), r.fields.len);
    try testing.expectEqual(@as(u32, 4), r.found[0].field_num);
    try testing.expectEqualStrings("here", r.found[0].field_name);
    try testing.expectEqual(@as(f64, 100), r.fields[0].widgets[0].rect.width());
    try testing.expect(r.doc.getObject(4).asDict().?.get("AP") == null);
}

test "a file with a cross-reference stream is signed too" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "%PDF-1.7\n");
    var rows: [5 * 7]u8 = @splat(0);
    for ([_][]const u8{ catalog, tree, page }, 1..) |body, num| {
        rows[num * 7] = 1;
        std.mem.writeInt(u32, rows[num * 7 + 1 ..][0..4], @intCast(out.items.len), .big);
        try out.print(a, "{d} 0 obj\n{s}\nendobj\n", .{ num, body });
    }
    const at = out.items.len;
    rows[4 * 7] = 1;
    std.mem.writeInt(u32, rows[4 * 7 + 1 ..][0..4], @intCast(at), .big);
    try out.print(a, "4 0 obj\n<< /Type /XRef /Size 5 /W [1 4 2] /Root 1 0 R /Length {d} >>\nstream\n", .{rows.len});
    try out.appendSlice(a, &rows);
    try out.print(a, "\nendstream\nendobj\nstartxref\n{d}\n%%EOF\n", .{at});
    var stand: Stand = .{};
    const signed = try run(a, out.items, .{ .time = time }, &stand);
    try testing.expect(std.mem.indexOf(u8, signed[out.items.len..], "/Type /XRef") != null);
    try expectSoundFile(signed);
    try testing.expectEqual(signed.len, (try listed(a, signed)).found[0].coverage.sound.end);
}

test "a certification says what it allows, and comes first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]signature.Allowed{ .nothing, .forms_and_signing, .forms_signing_and_annotations }, 1..) |allowed, level| {
        var stand: Stand = .{};
        const signed = try run(a, try plain(a), .{ .time = time, .certify = allowed }, &stand);
        const r = try listed(a, signed);
        try testing.expectEqual(signature.Kind.certification, r.found[0].kind);
        try testing.expectEqual(allowed, r.found[0].allowed.?);
        try testing.expect(r.found[0].in_permissions);
        const value = r.doc.getDict(r.doc.getObject(r.found[0].field_num).asDict().?, "V").?;
        const reference = r.doc.resolve(r.doc.getArray(value, "Reference").?[0]).asDict().?;
        try testing.expectEqualStrings("DocMDP", r.doc.getName(reference, "TransformMethod").?);
        const params = r.doc.getDict(reference, "TransformParams").?;
        try testing.expectEqual(@as(?i64, @intCast(level)), r.doc.getInt(params, "P"));
        try testing.expectEqualStrings("1.2", r.doc.getName(params, "V").?);

        // Certifying again, or after any signature, is refused.
        try testing.expectError(error.NotFirstSignature, run(a, signed, .{ .time = time, .certify = .nothing }, &stand));
        const next = run(a, signed, .{ .time = time }, &stand);
        try testing.expectError(if (allowed == .nothing) error.CertificationForbids else error.CertificationNeedsField, next);
    }
    var stand: Stand = .{};
    const approved = try run(a, try plain(a), .{ .time = time }, &stand);
    try testing.expectError(error.NotFirstSignature, run(a, approved, .{ .time = time, .certify = .forms_and_signing }, &stand));
}

/// A signed certification in field 5, with `level` as its `/P`, and field 4
/// still empty.
fn certified(a: Allocator, level: []const u8, perms: []const u8) ![]const u8 {
    const dict = try std.fmt.allocPrint(a, "<< /Type /Sig /SubFilter /adbe.pkcs7.detached /Reference [<< /TransformMethod /DocMDP /TransformParams << /P {s} >> >>] >>", .{level});
    return withFields(a, perms, &.{ empty_field, "<< /FT /Sig /T (author) /V 6 0 R >>", dict }, "4 0 R 5 0 R");
}

test "under a certification that allows signing, only an existing field is signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const existing: sign.Options = .{ .time = time, .field = .{ .existing = 4 } };
    for ([_][]const u8{ "2", "3" }) |level| {
        for ([_][]const u8{ "", "/Perms << /DocMDP 6 0 R >>" }) |perms| {
            const bytes = try certified(a, level, perms);
            _ = try run(a, bytes, existing, &stand);
            try testing.expectError(error.CertificationNeedsField, run(a, bytes, .{ .time = time }, &stand));
        }
    }
    // No changes, a level that cannot be read, and permissions that name a
    // certification which is not there.
    for ([_][]const u8{ "1", "4", "0", "/Two" }) |level| {
        try testing.expectError(error.CertificationForbids, run(a, try certified(a, level, ""), existing, &stand));
    }
    for ([_][]const u8{ "/Perms << /DocMDP 99 0 R >>", "/Perms 99 0 R" }) |perms| {
        try testing.expectError(error.CertificationForbids, run(a, try withFields(a, perms, &.{empty_field}, "4 0 R"), existing, &stand));
    }
    // Other permissions say nothing of it.
    _ = try run(a, try withFields(a, "/Perms << >>", &.{empty_field}, "4 0 R"), .{ .time = time }, &stand);
}

test "a field's own lock is copied into its signature" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const locking = "<< /Type /Annot /Subtype /Widget /FT /Sig /T (here) /Rect [0 0 0 0] /Lock 5 0 R >>";
    const bytes = try withFields(a, "", &.{ locking, "<< /Type /SigFieldLock /Action /Include /Fields [6 0 R (other)] >>", "(first)" }, "4 0 R");
    const signed = try run(a, bytes, .{ .time = time, .field = .{ .existing = 4 } }, &stand);
    const r = try listed(a, signed);
    const lock = r.found[0].lock.?;
    try testing.expectEqual(.include, lock.action);
    try testing.expectEqual(@as(usize, 2), lock.fields.len);
    try testing.expectEqualStrings("first", lock.fields[0]);
    try testing.expectEqualStrings("other", lock.fields[1]);
    const value = r.doc.getDict(r.doc.getObject(4).asDict().?, "V").?;
    const reference = r.doc.resolve(r.doc.getArray(value, "Reference").?[0]).asDict().?;
    try testing.expectEqualStrings("FieldMDP", r.doc.getName(reference, "TransformMethod").?);
    try testing.expectEqual(@as(u32, 1), reference.get("Data").?.ref.num);
    // All objects in the signature dictionary are direct, but for `Data`.
    try testing.expect(r.doc.getDict(reference, "TransformParams").?.get("Fields").?.array[0] == .string);

    // A lock that cannot be copied.
    for ([_][]const u8{ "<< /Action /Some >>", "<< /Action /Include >>", "<< /Action /Include /Fields [5] >>", "(no)" }) |bad| {
        const broken = try withFields(a, "", &.{ locking, bad }, "4 0 R");
        try testing.expectError(error.DamagedForm, run(a, broken, .{ .time = time, .field = .{ .existing = 4 } }, &stand));
    }
}

test "what a signature or a signed field locked is not signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const Locked = struct { []const u8, bool };
    for ([_]Locked{
        .{ "/Action /All", false },
        .{ "/Action /Include /Fields [(here)]", false },
        .{ "/Action /Include /Fields [(group)]", true },
        .{ "/Action /Include /Fields [(her)]", true },
        .{ "/Action /Include /Fields []", true },
        .{ "/Action /Exclude /Fields [(here)]", true },
        .{ "/Action /Exclude /Fields [(other)]", false },
        // What cannot be read may cover anything.
        .{ "/Action /Include", false },
        .{ "/Action /Include /Fields [7]", false },
        .{ "/Action /Sometimes /Fields []", false },
        .{ "/Action /Sometimes /Fields [(here)]", false },
        .{ "", false },
    }) |locked| {
        // Once as the signed field's lock, once as what its signature says.
        const as_field = try withFields(a, "", &.{
            empty_field,
            try std.fmt.allocPrint(a, "<< /FT /Sig /T (earlier) /V 6 0 R /Lock << {s} >> >>", .{locked[0]}),
            "<< /Type /Sig >>",
        }, "4 0 R 5 0 R");
        const as_signature = try withFields(a, "", &.{
            empty_field,
            "<< /FT /Sig /T (earlier) /V 6 0 R >>",
            try std.fmt.allocPrint(a, "<< /Type /Sig /Reference [<< /TransformMethod /FieldMDP /TransformParams << {s} >> >>] >>", .{locked[0]}),
        }, "4 0 R 5 0 R");
        for ([_][]const u8{ as_field, as_signature }) |bytes| {
            const result = run(a, bytes, .{ .time = time, .field = .{ .existing = 4 } }, &stand);
            if (locked[1]) {
                _ = try result;
            } else try testing.expectError(error.FieldLocked, result);
        }
    }
    // A name covers those under it, for a new field too. An unsigned field's
    // lock does nothing yet.
    const under = try withFields(a, "", &.{ empty_field, "<< /FT /Sig /T (earlier) /V 6 0 R /Lock << /Action /Include /Fields [(Signature1)] >> >>", "<< /Type /Sig >>" }, "4 0 R 5 0 R");
    try testing.expectError(error.FieldLocked, run(a, under, .{ .time = time }, &stand));
    const unsigned = try withFields(a, "", &.{ empty_field, "<< /FT /Sig /T (later) /Lock << /Action /All >> >>" }, "4 0 R 5 0 R");
    _ = try run(a, unsigned, .{ .time = time, .field = .{ .existing = 4 } }, &stand);
}

test "seed values that require something are not signed past" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const Seed = struct { []const u8, bool };
    for ([_]Seed{
        .{ "<< >>", true },
        .{ "<< /Ff 0 /Reasons [(x)] /SubFilter [/adbe.pkcs7.detached] >>", true },
        .{ "<< /TimeStamp << /URL (x) >> >>", true },
        .{ "<< /TimeStamp << /URL (x) /Ff 0 >> >>", true },
        .{ "<< /Ff 2 >>", false },
        .{ "<< /Ff /Yes >>", false },
        .{ "<< /MDP << /P 0 >> >>", false },
        .{ "<< /TimeStamp << /URL (x) /Ff 1 >> >>", false },
        .{ "<< /TimeStamp 5 >>", false },
        .{ "(unreadable)", false },
    }) |seed| {
        // On the field, and on its parent.
        const own = try withFields(a, "", &.{ "<< /Type /Annot /Subtype /Widget /FT /Sig /T (here) /Rect [0 0 0 0] /SV 5 0 R >>", seed[0] }, "4 0 R");
        const parents = try withFields(a, "", &.{ "<< /Type /Annot /Subtype /Widget /T (here) /Rect [0 0 0 0] /Parent 5 0 R >>", "<< /T (group) /FT /Sig /Kids [4 0 R] /SV 6 0 R >>", seed[0] }, "5 0 R");
        for ([_][]const u8{ own, parents }) |bytes| {
            const result = run(a, bytes, .{ .time = time, .field = .{ .existing = 4 } }, &stand);
            if (seed[1]) {
                _ = try result;
            } else try testing.expectError(error.SeedValueRequires, result);
        }
    }
}

test "what is not a free signature field, or a good new one, is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const bytes = try withFields(a, "", &.{
        empty_field,
        "<< /FT /Tx /T (text) >>",
        "<< /FT /Sig /T (done) /V 7 0 R >>",
        "<< /Type /Sig >>",
        "<< /FT /Sig /T (fixed) /Ff 1 >>",
        "<< /T (group) /Kids [10 0 R] >>",
        "<< /FT /Sig /T (inner) /Parent 9 0 R >>",
        // A value that leads nowhere is still a value: one attack hides a
        // signature this way.
        "<< /FT /Sig /T (hidden) /V 99 0 R >>",
        // The value of its parent.
        "<< /T (signed) /FT /Sig /V 7 0 R /Kids [13 0 R] >>",
        "<< /T (child) /Parent 12 0 R >>",
    }, "4 0 R 5 0 R 6 0 R 8 0 R 9 0 R 11 0 R 12 0 R");
    const Case = struct { sign.Target, anyerror };
    for ([_]Case{
        .{ .{ .existing = 0 }, error.NoSuchField },
        .{ .{ .existing = 3 }, error.NoSuchField },
        .{ .{ .existing = 5 }, error.NoSuchField },
        .{ .{ .existing = 6 }, error.FieldAlreadySigned },
        .{ .{ .existing = 11 }, error.FieldAlreadySigned },
        .{ .{ .existing = 13 }, error.FieldAlreadySigned },
        .{ .{ .existing = 8 }, error.ReadOnly },
        .{ .{ .new = .{ .name = "here" } }, error.NameTaken },
        .{ .{ .new = .{ .name = "group" } }, error.NameTaken },
        .{ .{ .new = .{ .name = "a.b" } }, error.BadText },
        .{ .{ .new = .{ .name = "" } }, error.BadText },
        .{ .{ .new = .{ .name = &@as([257]u8, @splat('x')) } }, error.BadText },
        .{ .{ .new = .{ .page = 1 } }, error.NoSuchPage },
        .{ .{ .new = .{ .rect = .{ .x0 = 0, .y0 = 0, .x1 = 10, .y1 = 10 } } }, error.NoAppearance },
        .{ .{ .new = .{ .rect = .{ .x0 = 10, .y0 = 0, .x1 = 0, .y1 = 10 } } }, error.BadAppearance },
        .{ .{ .new = .{ .rect = .{ .x0 = std.math.nan(f64), .y0 = 0, .x1 = 0, .y1 = 0 } } }, error.BadAppearance },
    }) |case| {
        try testing.expectError(case[1], run(a, bytes, .{ .time = time, .field = case[0] }, &stand));
    }
    try testing.expectEqual(@as(usize, 0), stand.calls);
    // A name that only begins like a taken one is free, and a free name is
    // chosen past those taken.
    _ = try run(a, bytes, .{ .time = time, .field = .{ .new = .{ .name = "her" } } }, &stand);
    const numbered = try withFields(a, "", &.{ empty_field, "<< /FT /Tx /T (Signature1) >>", "<< /T (Signature2) /Kids [7 0 R] >>", "<< /T (a) /FT /Tx /Parent 6 0 R >>" }, "4 0 R 5 0 R 6 0 R");
    const signed = try run(a, numbered, .{ .time = time }, &stand);
    try testing.expectEqualStrings("Signature3", (try listed(a, signed)).found[0].field_name);

    // Claims and times.
    try testing.expectError(error.BadText, run(a, bytes, .{ .time = time, .claims = .{ .contact = &@as([4097]u8, @splat('x')) } }, &stand));
    _ = try run(a, bytes, .{ .time = time, .claims = .{ .contact = &@as([4096]u8, @splat('x')) } }, &stand);
    try testing.expectError(error.BadTime, run(a, bytes, .{ .time = -1 }, &stand));
    try testing.expectError(error.BadTime, run(a, bytes, .{ .time = 253402300800 }, &stand));
    _ = try run(a, bytes, .{ .time = 253402300799 }, &stand);
}

test "nothing is written when the signer fails or its value does not fit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try plain(a);
    for ([_]sign.SignerError{ error.SigningFailed, error.CertificateNotValid, error.TimeStampUnavailable, error.BadTimeStamp, error.OutOfMemory }) |failure| {
        var stand: Stand = .{ .fail = failure };
        try testing.expectError(failure, run(a, bytes, .{ .time = time }, &stand));
    }
    var empty: Stand = .{ .value = "" };
    try testing.expectError(error.SigningFailed, run(a, bytes, .{ .time = time }, &empty));
    var big: Stand = .{ .size = 33 };
    try testing.expectError(error.ValueTooLarge, run(a, bytes, .{ .time = time }, &big));
    var exact: Stand = .{ .size = 34 };
    _ = try run(a, bytes, .{ .time = time }, &exact);
    // No room, or more than a listing would read.
    for ([_]usize{ 0, signature.max_value_bytes + 1 }) |size| {
        var stand: Stand = .{ .size = size };
        try testing.expectError(error.ValueTooLarge, run(a, bytes, .{ .time = time }, &stand));
        try testing.expectEqual(@as(usize, 0), stand.calls);
    }
    // The caller's room instead.
    var roomy: Stand = .{ .size = 1 };
    const signed = try run(a, bytes, .{ .time = time, .reserve = 200 }, &roomy);
    try testing.expectEqual(@as(usize, 200), (try listed(a, signed)).found[0].value.len);
    // A value of zeros only would read back as no signature.
    var zeros: Stand = .{ .value = &@as([8]u8, @splat(0)) };
    try testing.expectError(error.WrongResult, run(a, bytes, .{ .time = time }, &zeros));
}

test "a time stamper is passed on, with room for its answer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    var unused: u8 = 0;
    const stamper: sign.TimeStamper = .{ .ptr = &unused, .stamp = struct {
        fn f(_: *anyopaque, _: Allocator, _: []const u8) error{ OutOfMemory, TimeStampUnavailable }![]const u8 {
            return error.TimeStampUnavailable;
        }
    }.f };
    _ = try run(a, try plain(a), .{ .time = time, .time_stamper = stamper, .format = .cades_detached }, &stand);
    try testing.expect(stand.stamping and stand.asked_stamped);
    try testing.expectEqual(sign.Format.cades_detached, stand.seen.?);
}

test "a PAdES signature says that its file uses the extension" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct {
        header: u8,
        catalog_extra: []const u8,
        version: ?[]const u8,
        level: ?i64,
    };
    for ([_]Case{
        .{ .header = '7', .catalog_extra = "", .version = null, .level = 2 },
        .{ .header = '4', .catalog_extra = "", .version = "1.7", .level = 2 },
        .{ .header = '4', .catalog_extra = "/Version /1.7", .version = "1.7", .level = 2 },
        .{ .header = '4', .catalog_extra = "/Version /1.5", .version = "1.7", .level = 2 },
        .{ .header = '7', .catalog_extra = "/Extensions << /ESIC << /BaseVersion /1.7 /ExtensionLevel 1 >> >>", .version = null, .level = 2 },
        .{ .header = '7', .catalog_extra = "/Extensions << /ESIC << /BaseVersion /1.7 /ExtensionLevel 5 >> >>", .version = null, .level = 5 },
        .{ .header = '4', .catalog_extra = "/Version /2.0", .version = "2.0", .level = null },
    }) |case| {
        const bytes = try a.dupe(u8, try files.buildFile(a, &.{
            try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{case.catalog_extra}), tree, page,
        }));
        bytes["%PDF-1.".len] = case.header;
        var stand: Stand = .{};
        const signed = try run(a, bytes, .{ .time = time, .format = .cades_detached }, &stand);
        const r = try listed(a, signed);
        try testing.expectEqualStrings("ETSI.CAdES.detached", r.found[0].sub_filter.?);
        const cat = catalogOf(r.doc);
        if (case.version) |version| {
            try testing.expectEqualStrings(version, r.doc.getName(cat, "Version").?);
        } else try testing.expect(cat.get("Version") == null);
        if (case.level) |level| {
            const esic = r.doc.getDict(r.doc.getDict(cat, "Extensions").?, "ESIC").?;
            try testing.expectEqual(@as(?i64, level), r.doc.getInt(esic, "ExtensionLevel"));
            try testing.expectEqualStrings("1.7", r.doc.getName(esic, "BaseVersion").?);
        } else try testing.expect(cat.get("Extensions") == null);
    }
    // Other extensions stay, and the other format declares none.
    const adobe = "/Extensions << /ADBE << /BaseVersion /1.7 /ExtensionLevel 3 >> >>";
    const bytes = try files.buildFile(a, &.{ "<< /Type /Catalog /Pages 2 0 R " ++ adobe ++ " >>", tree, page });
    var stand: Stand = .{};
    const r = try listed(a, try run(a, bytes, .{ .time = time, .format = .cades_detached }, &stand));
    const extensions = r.doc.getDict(catalogOf(r.doc), "Extensions").?;
    try testing.expect(extensions.get("ADBE") != null and extensions.get("ESIC") != null);
    const other = try listed(a, try run(a, try plain(a), .{ .time = time }, &stand));
    try testing.expect(catalogOf(other.doc).get("Extensions") == null);
}

test "a visible signature shows the caller's canvas, upright" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const Turned = struct { u16, f64, f64, ?[6]f64 };
    for ([_]Turned{
        .{ 0, 100, 50, null },
        .{ 90, 50, 100, .{ 0, 1, -1, 0, 0, 0 } },
        .{ 180, 100, 50, .{ -1, 0, 0, -1, 0, 0 } },
        .{ 270, 50, 100, .{ 0, -1, 1, 0, 0, 0 } },
    }) |turned| {
        const rotated = try std.fmt.allocPrint(a, "<< /Type /Page /Parent 2 0 R /Rotate {d} >>", .{turned[0]});
        const bytes = try files.buildFile(a, &.{ catalog, tree, rotated });
        var canvas = try pdf.draw.Canvas.init(a, turned[1], turned[2]);
        try canvas.rect(1, 1, 10, 10);
        try canvas.fill(.nonzero);
        try canvas.text(.helvetica, 8, 2, 20, "Signed by Ann");
        const signed = try run(a, bytes, .{ .time = time, .appearance = &canvas, .field = .{ .new = .{ .rect = .{ .x0 = 10, .y0 = 20, .x1 = 110, .y1 = 70 } } } }, &stand);
        try expectSoundFile(signed);
        const r = try listed(a, signed);
        const widget = r.doc.getObject(r.fields[0].widgets[0].num).asDict().?;
        const ap = r.doc.getDict(widget, "AP").?;
        const shown = r.doc.resolve(ap.get("N").?).stream;
        if (turned[3]) |matrix| {
            for (r.doc.getArray(shown.dict, "Matrix").?, matrix) |item, expected| try testing.expectEqual(expected, item.asNum().?);
        } else try testing.expect(shown.dict.get("Matrix") == null);

        // A canvas of another size is refused.
        var wrong = try pdf.draw.Canvas.init(a, turned[2], turned[1]);
        try testing.expectError(error.BadAppearance, run(a, bytes, .{ .time = time, .appearance = &wrong, .field = .{ .new = .{ .rect = .{ .x0 = 10, .y0 = 20, .x1 = 110, .y1 = 70 } } } }, &stand));
    }
    // Into an existing field, whose widget keeps its rectangle.
    var canvas = try pdf.draw.Canvas.init(a, 100, 50);
    try canvas.rect(0, 0, 100, 50);
    try canvas.stroke();
    const signed = try run(a, try withFields(a, "", &.{empty_field}, "4 0 R"), .{ .time = time, .field = .{ .existing = 4 }, .appearance = &canvas }, &stand);
    const r = try listed(a, signed);
    try testing.expect(r.doc.getDict(r.doc.getObject(4).asDict().?, "AP") != null);
    try testing.expectEqual(signed.len, r.found[0].coverage.sound.end);

    // No area to show it on, no single widget, and an unfinished path.
    try testing.expectError(error.BadAppearance, run(a, try plain(a), .{ .time = time, .appearance = &canvas }, &stand));
    const two = try withFields(a, "", &.{ "<< /Type /Annot /Subtype /Widget /Rect [0 0 100 50] /Parent 5 0 R >>", "<< /T (group) /FT /Sig /Kids [4 0 R 6 0 R] >>", "<< /Type /Annot /Subtype /Widget /Rect [0 0 100 50] /Parent 5 0 R >>" }, "5 0 R");
    try testing.expectError(error.BadAppearance, run(a, two, .{ .time = time, .field = .{ .existing = 5 }, .appearance = &canvas }, &stand));
    // A widget with no area, even for a canvas within half a point of it.
    var speck = try pdf.draw.Canvas.init(a, 0.25, 0.25);
    const flat = try withFields(a, "", &.{"<< /Type /Annot /Subtype /Widget /FT /Sig /T (here) /Rect [0 0 0 0] >>"}, "4 0 R");
    try testing.expectError(error.BadAppearance, run(a, flat, .{ .time = time, .field = .{ .existing = 4 }, .appearance = &speck }, &stand));
    try canvas.moveTo(0, 0);
    try testing.expectError(error.PathOpen, run(a, try withFields(a, "", &.{empty_field}, "4 0 R"), .{ .time = time, .field = .{ .existing = 4 }, .appearance = &canvas }, &stand));
}

test "a widget written inside its field is not signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    const bytes = try withFields(a, "", &.{"<< /FT /Sig /T (here) /Kids [<< /Type /Annot /Subtype /Widget /Rect [0 0 0 0] >>] >>"}, "4 0 R");
    try testing.expectError(error.DirectObject, run(a, bytes, .{ .time = time, .field = .{ .existing = 4 } }, &stand));
    try testing.expectEqual(@as(usize, 0), stand.calls);
}

test "a form that already says it holds signatures is not rewritten for it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    // The form in the catalog, and in an object of its own.
    const Held = struct { []const u8, []const u8, []const u8 };
    for ([_]Held{
        .{ "<< /Fields [4 0 R] /SigFlags 3 >>", "(unused)", "\n1 0 obj\n" },
        .{ "5 0 R", "<< /Fields [4 0 R] /SigFlags 3 >>", "\n5 0 obj\n" },
    }) |held| {
        const bytes = try files.buildFile(a, &.{
            try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R /AcroForm {s} >>", .{held[0]}),
            tree,
            "<< /Type /Page /Parent 2 0 R /Annots [4 0 R] >>",
            empty_field,
            held[1],
        });
        const signed = try run(a, bytes, .{ .time = time, .field = .{ .existing = 4 } }, &stand);
        try testing.expect(std.mem.indexOf(u8, signed[bytes.len..], held[2]) == null);
        try testing.expectEqual(signed.len, (try listed(a, signed)).found[0].coverage.sound.end);
    }
}

test "damaged forms, encrypted and repaired files are not signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    for ([_][]const u8{ "/AcroForm 5", "/AcroForm << /Fields 5 >>" }) |extra| {
        const bytes = try files.buildFile(a, &.{ try std.fmt.allocPrint(a, "<< /Type /Catalog /Pages 2 0 R {s} >>", .{extra}), tree, page });
        try testing.expectError(error.DamagedForm, run(a, bytes, .{ .time = time }, &stand));
    }
    const annots = try files.buildFile(a, &.{ catalog, tree, "<< /Type /Page /Parent 2 0 R /Annots 99 0 R >>" });
    try testing.expectError(error.DamagedForm, run(a, annots, .{ .time = time }, &stand));
    try testing.expectError(error.Encrypted, run(a, @embedFile("enc_rc4_128.pdf"), .{ .time = time }, &stand));
    const whole = try plain(a);
    const cut = whole[0..std.mem.indexOf(u8, whole, "xref").?];
    try testing.expectError(error.Repaired, run(a, cut, .{ .time = time }, &stand));
}

test "a file with more signatures than are examined is not signed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stand: Stand = .{};
    for ([_]usize{ signature.max_examined - 1, signature.max_examined }) |count| {
        var objects: std.ArrayList([]const u8) = .empty;
        var numbers: std.ArrayList(u8) = .empty;
        try objects.append(a, "<< /Type /Sig >>");
        for (0..count) |i| {
            try numbers.print(a, "{d} 0 R ", .{i + 5});
            try objects.append(a, try std.fmt.allocPrint(a, "<< /FT /Sig /T (s{d}) /V 4 0 R >>", .{i}));
        }
        const result = run(a, try withFields(a, "", objects.items, numbers.items), .{ .time = time }, &stand);
        if (count < signature.max_examined) {
            // The new one is the last that is examined.
            const r = try listed(a, try result);
            try testing.expectEqual(signature.max_examined, r.found.len);
            try testing.expect(r.found[count].coverage == .sound);
        } else try testing.expectError(error.TooManySignatures, result);
    }
}

fn signAll(gpa: Allocator, bytes: []const u8) !void {
    var doc = try pdf.Document.open(gpa, bytes, .{});
    defer doc.deinit();
    var canvas = try pdf.draw.Canvas.init(gpa, 100, 50);
    defer canvas.deinit();
    try canvas.text(.helvetica, 8, 2, 20, "Ann");
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var stand: Stand = .{ .size = 64 };
    sign.sign(gpa, &doc, .{
        .time = time,
        .format = .cades_detached,
        .certify = .forms_and_signing,
        .appearance = &canvas,
        .field = .{ .new = .{ .rect = .{ .x0 = 10, .y0 = 20, .x1 = 110, .y1 = 70 } } },
        .claims = .{ .name = "Ann \u{e9}" },
    }, stand.signer(), &out.writer) catch |err| {
        try testing.expectEqual(@as(usize, 0), out.written().len);
        // The writer of the test is what ran out.
        return if (err == error.WriteFailed) error.OutOfMemory else err;
    };
}

test "signing survives every allocation failing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, signAll, .{try plain(arena.allocator())});
}
