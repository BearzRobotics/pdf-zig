// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Signing a PDF through a signer that the program supplies (ISO 32000-1 12.8;
//! decision 0007). pdf-zig does no cryptography and **never sees a private
//! key**. It lays out an incremental update with room for the signature value,
//! hands the signer the two pieces around that room, and puts the answer there.
//! Every earlier byte of the file stays as it was.
//!
//! **Experimental:** with one backend (`pdf_openssl`), these interfaces may
//! change.
//!
//! **Where it cannot tell that a rule is kept, it does not sign:** a
//! certification, a field lock or a field's seed values that might forbid the
//! signature refuse it. It writes nothing unless the whole file, read back,
//! lists the new signature as covering all of it.
//!
//! The library reads no clock: the caller gives the time.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const document = @import("document.zig");
const pages = @import("pages.zig");
const form = @import("form.zig");
const annot = @import("annot.zig");
const draw = @import("draw.zig");
const write = @import("write.zig");
const signature = @import("signature.zig");

const Document = document.Document;
const Object = object.Object;
const Dict = object.Dict;
const Entry = object.Entry;
const Ref = object.Ref;
const Update = write.Update;

/// What the signature value is to be (`/SubFilter`).
pub const Format = enum {
    /// `adbe.pkcs7.detached`.
    pkcs7_detached,
    /// `ETSI.CAdES.detached`, with only what PAdES baseline signatures allow
    /// (ETSI EN 319 142-1, 6.3).
    cades_detached,
    /// `ETSI.RFC3161`: the value is a time-stamp token for the file, in a
    /// document time stamp (`documentTimeStamp`). Not for `sign`.
    rfc3161,

    pub fn subFilter(self: Format) []const u8 {
        return switch (self) {
            .pkcs7_detached => "adbe.pkcs7.detached",
            .cades_detached => "ETSI.CAdES.detached",
            .rfc3161 => "ETSI.RFC3161",
        };
    }
};

/// Makes a time-stamp token's request into the service's response. **How it
/// reaches a service, and which, is the program's business:** pdf-zig makes no
/// network requests.
pub const TimeStamper = struct {
    ptr: *anyopaque,
    /// `request` is a DER `TimeStampReq` (RFC 3161 2.4.1). The answer is the
    /// DER `TimeStampResp`, allocated from `a`. The signer checks it.
    stamp: *const fn (ptr: *anyopaque, a: Allocator, request: []const u8) error{ OutOfMemory, TimeStampUnavailable }![]const u8,
};

/// What a signer is asked for. Borrowed for the call.
pub const Request = struct {
    format: Format,
    /// The bytes to sign: these two pieces, one after the other.
    signed: [2][]const u8,
    /// The time of signing, in seconds since 1970 UTC, which the signature
    /// dictionary claims. For checking that the certificate holds then.
    time: i64,
    /// If set, the value must carry a time stamp over its signature, got
    /// through this.
    time_stamper: ?TimeStamper,
};

pub const SignerError = error{
    OutOfMemory,
    SigningFailed,
    /// The signer's certificate does not hold at `Request.time`.
    CertificateNotValid,
    TimeStampUnavailable,
    /// The response does not grant a time stamp of this signature.
    BadTimeStamp,
    /// The key does not sign in the format asked for (Ed25519 in `adbe.pkcs7.detached`).
    KeyNotForFormat,
};

/// A signing backend, holding a key.
pub const Signer = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// No value it makes is longer than this.
        max_size: *const fn (ptr: *anyopaque, time_stamped: bool) usize,
        /// The signature value for `request`, DER, allocated from `a`, an
        /// arena. **A value that was to be time stamped and is not must never
        /// be returned.**
        sign: *const fn (ptr: *anyopaque, a: Allocator, request: Request) SignerError![]const u8,
    };
};

/// Which signature field is signed.
pub const Target = union(enum) {
    /// The empty signature field at this object number (`form.Field.num`).
    existing: u32,
    new: NewField,
};

pub const NewField = struct {
    /// The page index it goes on.
    page: usize = 0,
    /// In user space. Empty for a signature that shows nothing.
    rect: pages.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    /// UTF-8, without a `.`, and not taken. Null picks `Signature1` or the next
    /// free number.
    name: ?[]const u8 = null,
};

/// What the signature says of itself. **Anyone can write anything here.**
pub const Claims = struct {
    name: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    location: ?[]const u8 = null,
    contact: ?[]const u8 = null,
};

pub const Options = struct {
    field: Target = .{ .new = .{} },
    /// What a visible signature shows: a canvas of the widget's size in points,
    /// as it is seen on the page. pdf-zig adds nothing to it. **A picture of a
    /// signature proves nothing.**
    appearance: ?*const draw.Canvas = null,
    /// If set, a certification that allows these later changes (table 254). It
    /// must be the document's first signature.
    certify: ?signature.Allowed = null,
    format: Format = .pkcs7_detached,
    claims: Claims = .{},
    /// The time of signing, in seconds since 1970 UTC, written as `/M`.
    time: i64,
    /// If set, the signature carries a time stamp of itself.
    time_stamper: ?TimeStamper = null,
    /// Room for the value in bytes, in place of `Signer.VTable.max_size`.
    reserve: ?usize = null,
};

pub const Error = write.Error || draw.StampError || SignerError || error{
    /// A time outside the years 1970 to 9999.
    BadTime,
    /// A claim or field name that is too long, or a name that is empty or holds
    /// a `.`.
    BadText,
    /// No page of that index.
    NoSuchPage,
    /// No signature field at that object number.
    NoSuchField,
    FieldAlreadySigned,
    /// The field is read-only.
    ReadOnly,
    /// A field or widget written inside another object cannot be rewritten.
    DirectObject,
    /// A field of the new field's name exists.
    NameTaken,
    /// The form or a part of it that would be rewritten is not what it must be.
    DamagedForm,
    /// More signatures or fields than can all be checked.
    TooManySignatures,
    /// A certification where something is signed already.
    NotFirstSignature,
    /// The document is certified to allow no changes, or says something that
    /// cannot be read.
    CertificationForbids,
    /// The document is certified, so only an existing empty field can be signed.
    CertificationNeedsField,
    /// An earlier signature's or a signed field's lock covers the field, or
    /// cannot be read.
    FieldLocked,
    /// The field's seed values require something, which is not read further.
    SeedValueRequires,
    /// An appearance for an empty rectangle, for a field without exactly one
    /// widget, or of another size than the widget.
    BadAppearance,
    /// A new field with an area and nothing to show.
    NoAppearance,
    /// The signer's value does not fit the room reserved, or there is no sound
    /// amount of room.
    ValueTooLarge,
    /// The file is too long for the byte range's ten digits.
    FileTooLarge,
    /// The file read back does not hold the signature as it should.
    WrongResult,
    /// `sign` was given the format of a document time stamp, or
    /// `documentTimeStamp` was given another signer's kind of value.
    WrongFormat,
};

pub const max_claim_bytes = 4096;
pub const max_name_bytes = 256;
/// What a byte range entry can hold in the room kept for it.
const placeholder_number = 9_999_999_999;

/// Writes the file of `doc` followed by a signature, or fails and writes
/// nothing. To change the file and sign it, write the change first and open the
/// result: each is then a revision of its own.
pub fn sign(gpa: Allocator, doc: *Document, options: Options, signer: Signer, w: *Io.Writer) Error!void {
    if (options.format == .rfc3161) return error.WrongFormat;
    return writeSignature(gpa, doc, options, signer, w);
}

/// What a document time stamp is made with.
pub const StampOptions = struct {
    /// An invisible field is added: its page and name (the default is the first
    /// page, and the first free `SignatureN`).
    field: NewField = .{},
    /// The time of the request, which no file entry states (the token has the
    /// authority's own). It is checked to be a time a file can name.
    time: i64,
    /// Room for the token in bytes, in place of `Signer.VTable.max_size`.
    reserve: ?usize = null,
};

/// Writes the file of `doc` followed by a **document time stamp** (ISO 32000-2
/// 12.8.5; ETSI EN 319 142-1, 5.4.3): a signature field whose value, of `/Type
/// /DocTimeStamp` and `/SubFilter /ETSI.RFC3161`, holds a time-stamp token for the
/// whole file before it. `stamper` is a signer whose values are tokens (for
/// `pdf_openssl`, `DocumentStamper`): it is asked for `Format.rfc3161` and must
/// refuse another. Like `sign`, it fails writing nothing, and the file read back
/// must list the stamp as covering all of it.
///
/// A time stamp is not a change a certification forbids (12.8.2.2), so it is added
/// to a certified file; the stamp covers the earlier signatures and the store.
pub fn documentTimeStamp(gpa: Allocator, doc: *Document, options: StampOptions, stamper: Signer, w: *Io.Writer) Error!void {
    return writeSignature(gpa, doc, .{
        .field = .{ .new = options.field },
        .format = .rfc3161,
        .time = options.time,
        .reserve = options.reserve,
    }, stamper, w);
}

fn writeSignature(gpa: Allocator, doc: *Document, options: Options, signer: Signer, w: *Io.Writer) Error!void {
    const stamp = options.format == .rfc3161;
    // The signature's own string is not encrypted, which is not written yet.
    if (doc.crypt != null) return error.Encrypted;
    // Everything before the signer's own work.
    var upd = try Update.init(gpa, doc);
    defer upd.deinit();
    const a = upd.allocator();

    const date = try pdfDate(a, options.time);
    for ([_]?[]const u8{ options.claims.name, options.claims.reason, options.claims.location, options.claims.contact }) |claim| {
        if (claim) |text| if (text.len > max_claim_bytes) return error.BadText;
    }
    const stamped = options.time_stamper != null;
    const reserve = options.reserve orelse signer.vtable.max_size(signer.ptr, stamped);
    if (reserve == 0 or reserve > signature.max_value_bytes) return error.ValueTooLarge;

    const root = doc.trailer.get("Root") orelse return error.DamagedForm;
    if (root != .ref) return error.DamagedForm;
    const catalog_num = root.ref.num;

    const list = try pages.PageList.build(doc);
    const fields = try form.fields(a, doc, list);
    if (fields.len >= form.max_fields) return error.TooManySignatures;
    const signatures = try signature.list(a, doc, list, .{});
    if (signatures.len >= signature.max_examined) return error.TooManySignatures;
    if (!stamp) try checkCertification(doc, signatures, options);
    const target = try checkTarget(a, doc, &upd, list, fields, options);
    const lock = try checkLocks(doc, fields, target);

    // The signature dictionary's number comes last, so that it is the last
    // object written and found from the end.
    var appearance: ?Ref = null;
    if (options.appearance) |canvas| appearance = try makeAppearance(&upd, canvas, target);
    const field_ref: ?Ref = if (target.new != null) try upd.add(.null) else null;
    const value_ref = try upd.add(.null);

    var entries: std.ArrayList(Entry) = .empty;
    // The byte range and the value first, so that no claim's text comes before
    // them.
    const zeros = try a.alloc(u8, reserve);
    @memset(zeros, 0);
    try entries.appendSlice(a, &.{
        .{ .key = "Type", .value = .{ .name = if (stamp) "DocTimeStamp" else "Sig" } },
        .{ .key = "Filter", .value = .{ .name = "Adobe.PPKLite" } },
        .{ .key = "SubFilter", .value = .{ .name = options.format.subFilter() } },
        .{ .key = "ByteRange", .value = try write.numbers(a, &.{ 0, placeholder_number, placeholder_number, placeholder_number }) },
        .{ .key = "Contents", .value = .{ .string = zeros } },
    });
    if (!stamp) try entries.append(a, .{ .key = "M", .value = .{ .string = date } });
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "Name", options.claims.name },
        .{ "Reason", options.claims.reason },
        .{ "Location", options.claims.location },
        .{ "ContactInfo", options.claims.contact },
    }) |claim| {
        if (claim[1]) |text| try entries.append(a, .{ .key = claim[0], .value = .{ .string = try write.textString(a, text) } });
    }
    var references: std.ArrayList(Object) = .empty;
    if (options.certify) |allowed| {
        const level: i64 = switch (allowed) {
            .nothing => 1,
            .forms_and_signing => 2,
            .forms_signing_and_annotations => 3,
        };
        try references.append(a, try reference(a, "DocMDP", &.{.{ .key = "P", .value = .{ .integer = level } }}, null));
    }
    if (lock) |params| try references.append(a, try reference(a, "FieldMDP", params, root.ref));
    if (references.items.len > 0) try entries.append(a, .{ .key = "Reference", .value = .{ .array = references.items } });
    try upd.set(value_ref.num, .{ .dict = .{ .entries = entries.items } });

    if (field_ref) |ref| {
        try addField(&upd, catalog_num, target, ref, value_ref, appearance);
    } else try fillField(&upd, target, value_ref, appearance);
    try setSigFlags(&upd, catalog_num);
    if (options.certify != null) try setPermission(&upd, catalog_num, value_ref);
    if (options.format == .cades_detached) try declareExtension(&upd, catalog_num);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try upd.write(gpa, &out.writer);
    const bytes = out.written();

    const room = try findRoom(bytes, value_ref.num, reserve);
    const value = try signInto(a, bytes, room, signer, options);
    try readBack(gpa, doc, bytes, if (field_ref) |ref| ref.num else target.field, room, value);
    w.writeAll(bytes) catch return error.WriteFailed;
}

/// `D:YYYYMMDDHHmmSSZ` (7.9.4).
fn pdfDate(a: Allocator, time: i64) Error![]const u8 {
    // 1970 to the end of 9999.
    if (time < 0 or time > 253402300799) return error.BadTime;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(time) };
    const year = epoch.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = epoch.getDaySeconds();
    return std.fmt.allocPrint(a, "D:{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{
        year.year,             month.month.numeric(),    month.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute(),
    });
}

// ---- what must hold before anything is written ------------------------------------------

/// The rules of certification (12.8.2.2). Anything that claims to certify the
/// document counts, whether or not it is sound.
fn checkCertification(doc: *Document, signatures: []const signature.Signature, options: Options) Error!void {
    var certified = false;
    if (doc.catalog()) |cat| if (cat.get("Perms")) |perms| {
        const dict = doc.resolve(perms).asDict() orelse return error.CertificationForbids;
        if (dict.get("DocMDP") != null) certified = true;
    };
    var level: ?signature.Allowed = null;
    var unclear = false;
    for (signatures) |s| {
        if (s.kind != .certification) continue;
        certified = true;
        const allowed = s.allowed orelse {
            unclear = true;
            continue;
        };
        // The narrowest that any of them states.
        if (level == null or @backingInt(allowed) < @backingInt(level.?)) level = allowed;
    }
    if (options.certify != null and (certified or signatures.len > 0)) return error.NotFirstSignature;
    if (!certified) return;
    if (unclear or level == null or level.? == .nothing) return error.CertificationForbids;
    if (options.field == .new) return error.CertificationNeedsField;
}

const SignatureTarget = struct {
    /// The existing field's object number, or 0.
    field: u32 = 0,
    /// The field's full name.
    name: []const u8,
    widgets: []const form.Widget = &.{},
    new: ?struct { page: pages.Page, rect: pages.Rect } = null,
};

fn checkTarget(
    a: Allocator,
    doc: *Document,
    upd: *Update,
    list: pages.PageList,
    fields: []const form.Field,
    options: Options,
) Error!SignatureTarget {
    switch (options.field) {
        .existing => |num| {
            const field = for (fields) |f| {
                if (f.num == num and num != 0) break f;
            } else return error.NoSuchField;
            if (field.kind != .signature) return error.NoSuchField;
            if (field.read_only) return error.ReadOnly;
            // Its value, and its seed values, which a parent could hold.
            var at = num;
            for (0..form.max_depth) |_| {
                const d = upd.get(at).asDict() orelse return error.DirectObject;
                if (d.get("V")) |v| if (doc.resolve(v) != .null or v == .ref) return error.FieldAlreadySigned;
                if (d.get("SV")) |seed| try checkSeedValue(doc, seed);
                const parent = d.get("Parent") orelse break;
                if (parent != .ref) return error.DamagedForm;
                at = parent.ref.num;
            } else return error.DamagedForm;
            for (field.widgets) |widget| if (widget.num == 0) return error.DirectObject;
            return .{ .field = num, .name = field.name, .widgets = field.widgets };
        },
        .new => |new| {
            const page = pages.page(doc, list, new.page) orelse return error.NoSuchPage;
            if (page.num == 0) return error.DirectPage;
            const rect = new.rect;
            for ([_]f64{ rect.x0, rect.y0, rect.x1, rect.y1 }) |v| if (!(@abs(v) <= 1e7)) return error.BadAppearance;
            if (rect.x1 < rect.x0 or rect.y1 < rect.y0) return error.BadAppearance;
            const empty = rect.width() == 0 or rect.height() == 0;
            if (!empty and options.appearance == null) return error.NoAppearance;
            const name = if (new.name) |given| given: {
                if (given.len == 0 or given.len > max_name_bytes or std.mem.indexOfScalar(u8, given, '.') != null) return error.BadText;
                if (taken(fields, given)) return error.NameTaken;
                break :given given;
            } else free: {
                var n: usize = 1;
                while (n <= fields.len + 1) : (n += 1) {
                    const candidate = try std.fmt.allocPrint(a, "Signature{d}", .{n});
                    if (!taken(fields, candidate)) break :free candidate;
                }
                return error.NameTaken;
            };
            return .{ .name = name, .new = .{ .page = page, .rect = rect } };
        },
    }
}

/// Whether a top-level field of this name would collide with `fields`.
fn taken(fields: []const form.Field, name: []const u8) bool {
    for (fields) |f| if (covers(name, f.name)) return true;
    return false;
}

/// Whether `field` is `name` or under it.
fn covers(name: []const u8, field: []const u8) bool {
    return std.mem.startsWith(u8, field, name) and (field.len == name.len or field[name.len] == '.');
}

/// A seed value dictionary (table 234) constrains the signature where its `Ff`
/// says so, where it requires a time stamp, and where it says what kind of
/// signature it is.
fn checkSeedValue(doc: *Document, seed: Object) Error!void {
    const d = doc.resolve(seed).asDict() orelse return error.SeedValueRequires;
    if (d.get("Ff")) |v| if ((doc.resolve(v).asInt() orelse 1) != 0) return error.SeedValueRequires;
    if (d.get("MDP") != null) return error.SeedValueRequires;
    if (d.get("TimeStamp")) |v| {
        const stamp = doc.resolve(v).asDict() orelse return error.SeedValueRequires;
        if (stamp.get("Ff")) |flag| if ((doc.resolve(flag).asInt() orelse 1) != 0) return error.SeedValueRequires;
    }
}

/// Refuses a field that something signed has locked, and returns the entries of
/// the target field's own lock, to be copied into the signature (12.8.2.4).
fn checkLocks(doc: *Document, fields: []const form.Field, target: SignatureTarget) Error!?[]const Entry {
    for (fields) |f| {
        if (f.kind != .signature or f.num == 0 or f.num == target.field) continue;
        const value = signedValue(doc, f.num) orelse continue;
        const field_dict = doc.getObject(f.num).asDict() orelse continue;
        if (field_dict.get("Lock")) |lock| try checkLock(doc, lock, target.name);
        // What the signature itself says it locked.
        const signed = doc.resolve(value).asDict() orelse continue;
        const references = doc.getArray(signed, "Reference") orelse continue;
        if (references.len > 16) return error.FieldLocked;
        for (references) |item| {
            const r = doc.resolve(item).asDict() orelse return error.FieldLocked;
            if (!std.mem.eql(u8, doc.getName(r, "TransformMethod") orelse "", "FieldMDP")) continue;
            try checkLock(doc, r.get("TransformParams") orelse return error.FieldLocked, target.name);
        }
    }
    if (target.field == 0) return null;
    const own = (doc.getObject(target.field).asDict() orelse return null).get("Lock") orelse return null;
    const d = doc.resolve(own).asDict() orelse return error.DamagedForm;
    const action = doc.getName(d, "Action") orelse return error.DamagedForm;
    var entries: std.ArrayList(Entry) = .empty;
    const a = doc.arena.allocator();
    try entries.append(a, .{ .key = "Action", .value = .{ .name = action } });
    if (!std.mem.eql(u8, action, "All")) {
        if (!std.mem.eql(u8, action, "Include") and !std.mem.eql(u8, action, "Exclude")) return error.DamagedForm;
        const names = doc.getArray(d, "Fields") orelse return error.DamagedForm;
        if (names.len > signature.max_lock_fields) return error.DamagedForm;
        const direct = try a.alloc(Object, names.len);
        for (names, direct) |item, *slot| {
            slot.* = doc.resolve(item);
            if (slot.* != .string) return error.DamagedForm;
        }
        try entries.append(a, .{ .key = "Fields", .value = .{ .array = direct } });
    }
    return entries.items;
}

/// The field's own or inherited `/V`, if it holds anything.
fn signedValue(doc: *Document, field: u32) ?Object {
    var num = field;
    for (0..form.max_depth) |_| {
        const d = doc.getObject(num).asDict() orelse return null;
        if (d.get("V")) |v| return if (v == .null) null else v;
        const parent = d.get("Parent") orelse return null;
        if (parent != .ref) return null;
        num = parent.ref.num;
    }
    return null;
}

/// Refuses if `lock` (table 233 or 256) covers `name`, or may.
fn checkLock(doc: *Document, lock: Object, name: []const u8) Error!void {
    const d = doc.resolve(lock).asDict() orelse return error.FieldLocked;
    const action = doc.getName(d, "Action") orelse return error.FieldLocked;
    if (std.mem.eql(u8, action, "All")) return error.FieldLocked;
    const include = std.mem.eql(u8, action, "Include");
    if (!include and !std.mem.eql(u8, action, "Exclude")) return error.FieldLocked;
    const names = doc.getArray(d, "Fields") orelse return error.FieldLocked;
    if (names.len > signature.max_lock_fields) return error.FieldLocked;
    var left: usize = write.max_listed_bytes;
    var named = false;
    for (names) |item| {
        const s = doc.resolve(item);
        if (s != .string or s.string.len > left) return error.FieldLocked;
        left -= s.string.len;
        if (covers(try write.textToUtf8(doc.arena.allocator(), s.string), name)) named = true;
    }
    if (named == include) return error.FieldLocked;
}

// ---- writing ------------------------------------------------------------------------------

/// A signature reference dictionary (table 253).
fn reference(a: Allocator, method: []const u8, params: []const Entry, data: ?Ref) Allocator.Error!Object {
    var transform: std.ArrayList(Entry) = .empty;
    try transform.append(a, .{ .key = "Type", .value = .{ .name = "TransformParams" } });
    try transform.appendSlice(a, params);
    try transform.append(a, .{ .key = "V", .value = .{ .name = "1.2" } });
    var out: std.ArrayList(Entry) = .empty;
    try out.appendSlice(a, &.{
        .{ .key = "Type", .value = .{ .name = "SigRef" } },
        .{ .key = "TransformMethod", .value = .{ .name = method } },
        .{ .key = "TransformParams", .value = .{ .dict = .{ .entries = transform.items } } },
    });
    // Required for `FieldMDP`: what its comparison is of.
    if (data) |ref| try out.append(a, .{ .key = "Data", .value = .{ .ref = ref } });
    return .{ .dict = .{ .entries = out.items } };
}

/// The form XObject of a visible signature, upright on the page as it is seen.
fn makeAppearance(upd: *Update, canvas: *const draw.Canvas, target: SignatureTarget) Error!Ref {
    if (canvas.path != .none) return error.PathOpen;
    const rect, const page = if (target.new) |new| .{ new.rect, new.page } else found: {
        if (target.widgets.len != 1) return error.BadAppearance;
        const widget = target.widgets[0];
        const list = try pages.PageList.build(upd.doc);
        const page = pages.page(upd.doc, list, widget.page orelse return error.BadAppearance) orelse return error.BadAppearance;
        break :found .{ widget.rect, page };
    };
    const sideways = page.rotate == 90 or page.rotate == 270;
    const width = (if (sideways) rect.height() else rect.width()) * page.user_unit;
    const height = (if (sideways) rect.width() else rect.height()) * page.user_unit;
    if (!(width > 0 and height > 0)) return error.BadAppearance;
    if (!(@abs(width - canvas.width) <= 0.5 and @abs(height - canvas.height) <= 0.5)) return error.BadAppearance;

    var stamp: draw.Stamp = .init(upd);
    const num = try stamp.formOf(canvas);
    try stamp.finish();
    if (page.rotate != 0) {
        // Turned against the page's rotation (8.3.4; 12.5.5 fits it to the rectangle).
        const matrix: [6]f64 = switch (page.rotate) {
            90 => .{ 0, 1, -1, 0, 0, 0 },
            180 => .{ -1, 0, 0, -1, 0, 0 },
            else => .{ 0, -1, 1, 0, 0, 0 },
        };
        const a = upd.allocator();
        var made = upd.get(num).stream;
        made.dict = try write.dictWith(a, made.dict, "Matrix", try write.numbers(a, &matrix));
        try upd.set(num, .{ .stream = made });
    }
    return .{ .num = num };
}

/// Printed, and locked against being moved or removed (table 165).
const widget_flags = 4 | 128;

fn addField(upd: *Update, catalog_num: u32, target: SignatureTarget, field: Ref, value: Ref, appearance: ?Ref) Error!void {
    const a = upd.allocator();
    const new = target.new.?;
    var entries: std.ArrayList(Entry) = .empty;
    try entries.appendSlice(a, &.{
        .{ .key = "Type", .value = .{ .name = "Annot" } },
        .{ .key = "Subtype", .value = .{ .name = "Widget" } },
        .{ .key = "FT", .value = .{ .name = "Sig" } },
        .{ .key = "T", .value = .{ .string = try write.textString(a, target.name) } },
        .{ .key = "V", .value = .{ .ref = value } },
        .{ .key = "Rect", .value = try write.numbers(a, &.{ new.rect.x0, new.rect.y0, new.rect.x1, new.rect.y1 }) },
        .{ .key = "P", .value = .{ .ref = upd.refTo(new.page.num) } },
        .{ .key = "F", .value = .{ .integer = widget_flags } },
    });
    if (appearance) |ref| try entries.append(a, .{ .key = "AP", .value = .{ .dict = try write.makeDict(a, &.{.{ "N", .{ .ref = ref } }}) } });
    try upd.set(field.num, .{ .dict = .{ .entries = entries.items } });

    // On the page: an array of its own, since one could be shared.
    const page = upd.get(new.page.num).asDict() orelse return error.DirectPage;
    const annots: []const Object = if (page.get("Annots")) |v| annot.annotsOf(upd, v) orelse return error.DamagedForm else &.{};
    try upd.set(new.page.num, .{ .dict = try write.dictWith(a, page, "Annots", .{ .array = try appended(a, annots, field) }) });

    // And in the form.
    const acro = try acroForm(upd, catalog_num);
    const existing: []const Object = if (acro.dict.get("Fields")) |v| upd.doc.resolve(v).asArray() orelse return error.DamagedForm else &.{};
    try setAcroForm(upd, catalog_num, acro, try write.dictWith(a, acro.dict, "Fields", .{ .array = try appended(a, existing, field) }));
}

fn appended(a: Allocator, items: []const Object, ref: Ref) Allocator.Error![]const Object {
    const out = try a.alloc(Object, items.len + 1);
    @memcpy(out[0..items.len], items);
    out[items.len] = .{ .ref = ref };
    return out;
}

fn fillField(upd: *Update, target: SignatureTarget, value: Ref, appearance: ?Ref) Error!void {
    const a = upd.allocator();
    const field = upd.get(target.field).asDict() orelse return error.DirectObject;
    try upd.set(target.field, .{ .dict = try write.dictWith(a, field, "V", .{ .ref = value }) });
    const ref = appearance orelse return;
    const num = target.widgets[0].num;
    // The widget may be the field itself.
    var widget = upd.get(num).asDict() orelse return error.DirectObject;
    widget = try write.dictWith(a, widget, "AP", .{ .dict = try write.makeDict(a, &.{.{ "N", .{ .ref = ref } }}) });
    widget = try write.dictWithout(a, widget, "AS");
    try upd.set(num, .{ .dict = widget });
}

const AcroForm = struct {
    /// Its object, or null when it is written in the catalog or missing.
    num: ?u32,
    dict: Dict,
};

fn acroForm(upd: *Update, catalog_num: u32) Error!AcroForm {
    const cat = upd.get(catalog_num).asDict() orelse return error.DamagedForm;
    const v = cat.get("AcroForm") orelse return .{ .num = null, .dict = .{} };
    if (v == .ref) return .{ .num = v.ref.num, .dict = upd.get(v.ref.num).asDict() orelse return error.DamagedForm };
    return .{ .num = null, .dict = v.asDict() orelse return error.DamagedForm };
}

fn setAcroForm(upd: *Update, catalog_num: u32, was: AcroForm, dict: Dict) Error!void {
    if (was.num) |num| return upd.set(num, .{ .dict = dict });
    const cat = upd.get(catalog_num).asDict() orelse return error.DamagedForm;
    try upd.set(catalog_num, .{ .dict = try write.dictWith(upd.allocator(), cat, "AcroForm", .{ .dict = dict }) });
}

/// `SignaturesExist` and `AppendOnly` (table 219), writing only if they were
/// not set, so that no more changes than need be.
fn setSigFlags(upd: *Update, catalog_num: u32) Error!void {
    const acro = try acroForm(upd, catalog_num);
    const flags: i64 = if (acro.dict.get("SigFlags")) |v| upd.doc.resolve(v).asInt() orelse 0 else 0;
    if (flags & 3 == 3) return;
    try setAcroForm(upd, catalog_num, acro, try write.dictWith(upd.allocator(), acro.dict, "SigFlags", .{ .integer = flags | 3 }));
}

/// The permissions dictionary names the certification (12.8.4).
fn setPermission(upd: *Update, catalog_num: u32, value: Ref) Error!void {
    const a = upd.allocator();
    const cat = upd.get(catalog_num).asDict() orelse return error.DamagedForm;
    const existing = cat.get("Perms");
    if (existing) |v| if (v == .ref) {
        const perms = upd.get(v.ref.num).asDict() orelse return error.DamagedForm;
        return upd.set(v.ref.num, .{ .dict = try write.dictWith(a, perms, "DocMDP", .{ .ref = value }) });
    };
    const perms: Dict = if (existing) |v| v.asDict() orelse return error.DamagedForm else .{};
    const made = try write.dictWith(a, perms, "DocMDP", .{ .ref = value });
    try upd.set(catalog_num, .{ .dict = try write.dictWith(a, cat, "Perms", .{ .dict = made }) });
}

/// A file below PDF 2.0 that holds `ETSI.CAdES.detached` says so (ETSI EN 319
/// 142-1, 5.6.1), and its version is then at least the extension's base
/// version (ISO 32000-1 7.12.3).
fn declareExtension(upd: *Update, catalog_num: u32) Error!void {
    const a = upd.allocator();
    var cat = upd.get(catalog_num).asDict() orelse return error.DamagedForm;

    const data = upd.doc.data[@min(upd.doc.base, upd.doc.data.len)..];
    var version: [3]u8 = "1.0".*;
    if (data.len >= 8 and std.mem.startsWith(u8, data, "%PDF-")) version = data[5..8].*;
    if (cat.get("Version")) |v| {
        const named = upd.doc.resolve(v);
        // The later of the two (7.5.2).
        if (named == .name and named.name.len == 3 and std.mem.order(u8, named.name, &version) == .gt) version = named.name[0..3].*;
    }
    if (version[0] >= '2') return;
    var changed = false;
    if (std.mem.order(u8, &version, "1.7") == .lt) {
        cat = try write.dictWith(a, cat, "Version", .{ .name = "1.7" });
        changed = true;
    }

    const extensions: Dict = if (cat.get("Extensions")) |v| upd.doc.resolve(v).asDict() orelse return error.DamagedForm else .{};
    const level: i64 = level: {
        const held = upd.doc.getDict(extensions, "ESIC") orelse break :level 0;
        break :level upd.doc.getInt(held, "ExtensionLevel") orelse 0;
    };
    if (level < 2) {
        const esic = try write.makeDict(a, &.{
            .{ "BaseVersion", .{ .name = "1.7" } },
            .{ "ExtensionLevel", .{ .integer = 2 } },
        });
        cat = try write.dictWith(a, cat, "Extensions", .{ .dict = try write.dictWith(a, extensions, "ESIC", .{ .dict = esic }) });
        changed = true;
    }
    if (changed) try upd.set(catalog_num, .{ .dict = cat });
}

// ---- the value ------------------------------------------------------------------------------

const Room = struct {
    /// Where the `<` of the value is.
    open: usize,
    /// The byte after its `>`.
    close: usize,
};

/// Finds the placeholders of object `num`, the last object of its number in
/// `bytes`, and fills in the byte range. `readBack` checks the result.
fn findRoom(bytes: []u8, num: u32, reserve: usize) Error!Room {
    if (bytes.len > placeholder_number) return error.FileTooLarge;
    var buffer: [32]u8 = undefined;
    const header = std.fmt.bufPrint(&buffer, "\n{d} 0 obj\n", .{num}) catch unreachable;
    const at = std.mem.lastIndexOf(u8, bytes, header) orelse return error.WrongResult;
    const range_text = "/ByteRange [0 9999999999 9999999999 9999999999]";
    const range_at = std.mem.indexOfPos(u8, bytes, at, range_text) orelse return error.WrongResult;
    const contents_at = std.mem.indexOfPos(u8, bytes, range_at, "/Contents <") orelse return error.WrongResult;
    const open = contents_at + "/Contents ".len;
    const close = open + 2 * reserve + 2;
    if (close > bytes.len or bytes[close - 1] != '>') return error.WrongResult;

    var numbers: [64]u8 = undefined;
    const filled = std.fmt.bufPrint(&numbers, "[0 {d} {d} {d}", .{ open, close, bytes.len - close }) catch return error.FileTooLarge;
    const place = bytes[range_at + "/ByteRange ".len .. range_at + range_text.len];
    if (filled.len >= place.len) return error.FileTooLarge;
    @memset(place, ' ');
    @memcpy(place[0..filled.len], filled);
    place[place.len - 1] = ']';
    return .{ .open = open, .close = close };
}

fn signInto(a: Allocator, bytes: []u8, room: Room, signer: Signer, options: Options) Error![]const u8 {
    const value = try signer.vtable.sign(signer.ptr, a, .{
        .format = options.format,
        .signed = .{ bytes[0..room.open], bytes[room.close..] },
        .time = options.time,
        .time_stamper = options.time_stamper,
    });
    if (value.len == 0) return error.SigningFailed;
    const digits = bytes[room.open + 1 .. room.close - 1];
    if (value.len > digits.len / 2) return error.ValueTooLarge;
    for (value, 0..) |byte, i| {
        digits[2 * i] = std.fmt.digitToChar(byte >> 4, .lower);
        digits[2 * i + 1] = std.fmt.digitToChar(byte & 15, .lower);
    }
    return value;
}

/// The file, read on its own, must list the signature as covering all of it.
fn readBack(gpa: Allocator, doc: *Document, bytes: []const u8, field: u32, room: Room, value: []const u8) Error!void {
    var written = Document.open(gpa, bytes, doc.options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.WrongResult,
    };
    defer written.deinit();
    if (written.repaired) return error.WrongResult;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = try pages.PageList.build(&written);
    const signatures = try signature.list(arena.allocator(), &written, list, .{});
    const s = for (signatures) |s| {
        if (s.field_num == field) break s;
    } else return error.WrongResult;
    const sound = switch (s.coverage) {
        .sound => |covered| covered,
        .unsound => return error.WrongResult,
    };
    if (sound.end != bytes.len or sound.byte_range[1] != room.open or sound.byte_range[2] != room.close) return error.WrongResult;
    if (s.after != .nothing) return error.WrongResult;
    if (s.value.len < value.len or !std.mem.eql(u8, s.value[0..value.len], value)) return error.WrongResult;
    try written.checkMemory(0);
}
