// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! The standard security handler (ISO 32000-1:2008, 7.6; AES-256 from ISO
//! 32000-2:2020, 7.6.4): RC4 with 40 to 128 bit keys (V1, V2), AES-128 (V4,
//! `AESV2`) and AES-256 (V5, revisions 5 and 6, `AESV3`).
//!
//! The user password is checked (the empty password by default); the owner
//! password is not used. Public-key security handlers are not supported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;
const object = @import("object.zig");
const write = @import("write.zig");
const Object = object.Object;
const Dict = object.Dict;

pub const Error = error{
    /// The handler or its version/revision is not one this library reads.
    UnsupportedEncryption,
    /// The password does not open the document.
    PasswordRequired,
    OutOfMemory,
};

pub const Method = enum {
    none,
    rc4,
    aes128,
    aes256,
    /// A crypt filter that is not defined or whose method is not read.
    unsupported,
};

const padding = [32]u8{
    0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08,
    0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A,
};

/// How many bytes of a password revisions 5 and 6 use; earlier ones use 32.
const max_password = 127;

/// `password`, which must be UTF-8, in PDFDocEncoding, cut to `out`'s length.
/// Null if it is not UTF-8 or has a character the encoding lacks.
fn pdfDocBytes(out: *[max_password]u8, password: []const u8) ?[]const u8 {
    var it = (std.unicode.Utf8View.init(password) catch return null).iterator();
    var n: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (n == out.len) break;
        out[n] = for (0..256) |byte| {
            const mapped_to = write.pdfDocCodepoint(@intCast(byte));
            if (mapped_to == cp and mapped_to != 0xFFFD) break @intCast(byte);
        } else return null;
        n += 1;
    }
    return out[0..n];
}

/// `password`, which must be UTF-8, after the mapping step of SASLprep (RFC
/// 4013, 2.1), cut to `out`'s length: other spaces become U+0020 and the
/// characters of RFC 3454's table B.1 are removed.
fn mapped(out: *[max_password]u8, password: []const u8) ?[]const u8 {
    var it = (std.unicode.Utf8View.init(password) catch return null).iterator();
    var n: usize = 0;
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch return null;
        const bytes = switch (cp) {
            // RFC 3454, C.1.2. (U+200B is in both tables; this one comes first.)
            0xA0, 0x1680, 0x2000...0x200B, 0x202F, 0x205F, 0x3000 => " ",
            // RFC 3454, B.1.
            0xAD, 0x34F, 0x1806, 0x180B...0x180D, 0x200C, 0x200D, 0x2060, 0xFE00...0xFE0F, 0xFEFF => "",
            else => slice,
        };
        // The cut is made on bytes, in the middle of a character if need be.
        const take = @min(bytes.len, out.len - n);
        @memcpy(out[n..][0..take], bytes[0..take]);
        n += take;
    }
    return out[0..n];
}

const max_object_depth = 256;

/// What a document that may open an encrypted file may do (table 22). All is
/// allowed unless turned off. Readers are asked to honour these; the library
/// does not enforce them.
pub const Permissions = struct {
    print: bool = true,
    modify: bool = true,
    copy: bool = true,
    annotate: bool = true,
    fill_forms: bool = true,
    accessibility: bool = true,
    assemble: bool = true,
    print_high: bool = true,

    /// The `/P` entry: the reserved bits set as the standard requires.
    pub fn value(self: Permissions) i32 {
        var p: u32 = 0xFFFFF0C0;
        for ([_]struct { bool, u5 }{
            .{ self.print, 2 },      .{ self.modify, 3 },        .{ self.copy, 4 },      .{ self.annotate, 5 },
            .{ self.fill_forms, 8 }, .{ self.accessibility, 9 }, .{ self.assemble, 10 }, .{ self.print_high, 11 },
        }) |bit| if (bit[0]) {
            p |= @as(u32, 1) << bit[1];
        };
        return @bitCast(p);
    }
};

/// Opens what a public-key encrypted file holds for its recipients (7.6.5):
/// `pdf_openssl`'s `RecipientKey` is one. The library itself has no
/// public-key cryptography.
pub const Certificate = struct {
    ptr: *anyopaque,
    /// The content of `envelope`, a DER PKCS #7 enveloped-data object, if the
    /// key is one of its recipients; else null. Allocated from `a`.
    open: *const fn (ptr: *anyopaque, a: Allocator, envelope: []const u8) Allocator.Error!?[]const u8,
};

/// Most recipient objects that are tried, and the largest.
const max_recipients = 1024;
const max_envelope_bytes = 1 << 20;

/// How to encrypt a new document: AES-256 (`/V 5 /R 6`), the one method the
/// standard now asks for.
pub const Setup = struct {
    /// Where the file key and the salts come from.
    io: std.Io,
    /// Needed to open the file; empty lets anyone open it.
    user_password: []const u8 = "",
    /// Gives full access; the user password when empty.
    owner_password: []const u8 = "",
    permissions: Permissions = .{},
    /// Encrypt only the attached files (`/EFF`). The rest of the document,
    /// the files' names and descriptions included, is in the clear, though some
    /// readers (this library among them) still ask for the password to open it.
    attachments_only: bool = false,
};

/// A key and its encryption dictionary, made by `create`.
pub const Created = struct {
    crypt: Crypt,
    o: [48]u8,
    u: [48]u8,
    oe: [32]u8,
    ue: [32]u8,
    perms: [16]u8,
    p: i32,
    attachments_only: bool,

    /// The `/Encrypt` dictionary. Its strings point into `self`.
    pub fn dictionary(self: *const Created, a: Allocator) Allocator.Error!Dict {
        const filter = try write.makeDict(a, &.{
            .{ "CFM", .{ .name = "AESV3" } },
            .{ "AuthEvent", .{ .name = if (self.attachments_only) "EFOpen" else "DocOpen" } },
            .{ "Length", .{ .integer = 32 } },
        });
        const general: []const u8 = if (self.attachments_only) "Identity" else "StdCF";
        var d = try write.makeDict(a, &.{
            .{ "Filter", .{ .name = "Standard" } },
            .{ "V", .{ .integer = 5 } },
            .{ "R", .{ .integer = 6 } },
            .{ "Length", .{ .integer = 256 } },
            .{ "CF", .{ .dict = try write.makeDict(a, &.{.{ "StdCF", .{ .dict = filter } }}) } },
            .{ "StmF", .{ .name = general } },
            .{ "StrF", .{ .name = general } },
            .{ "O", .{ .string = &self.o } },
            .{ "U", .{ .string = &self.u } },
            .{ "OE", .{ .string = &self.oe } },
            .{ "UE", .{ .string = &self.ue } },
            .{ "P", .{ .integer = self.p } },
            .{ "Perms", .{ .string = &self.perms } },
        });
        if (self.attachments_only) d = try write.dictWith(a, d, "EFF", .{ .name = "StdCF" });
        return d;
    }
};

/// A new file key and what the file records of the passwords (algorithms 8, 9
/// and 10). Passwords are prepared as for opening (SASLprep's mapping) and cut
/// at 127 bytes.
pub fn create(setup: Setup) Created {
    var random: [32 + 32 + 4]u8 = undefined;
    setup.io.random(&random);
    var out: Created = undefined;
    var c: Crypt = .{ .key_len = 32, .stream_method = .aes256, .string_method = .aes256, .file_method = .aes256 };
    c.key = random[0..32].*;
    if (setup.attachments_only) {
        c.stream_method = .none;
        c.string_method = .none;
    }
    out.crypt = c;
    out.attachments_only = setup.attachments_only;
    out.p = setup.permissions.value();

    var user_buf: [max_password]u8 = undefined;
    var owner_buf: [max_password]u8 = undefined;
    const user = prepared(&user_buf, setup.user_password);
    const owner = if (setup.owner_password.len == 0) user else prepared(&owner_buf, setup.owner_password);
    const salts = random[32..64];
    out.u[32..48].* = salts[0..16].*;
    out.o[32..48].* = salts[16..32].*;
    var k: [32]u8 = undefined;
    hashV5(out.u[0..32], 6, user, out.u[32..40], "");
    hashV5(&k, 6, user, out.u[40..48], "");
    wrapKey(k, &c.key, &out.ue);
    hashV5(out.o[0..32], 6, owner, out.o[32..40], &out.u);
    hashV5(&k, 6, owner, out.o[40..48], &out.u);
    wrapKey(k, &c.key, &out.oe);

    var plain: [16]u8 = undefined;
    std.mem.writeInt(i32, plain[0..4], out.p, .little);
    plain[4..8].* = @splat(0xFF);
    plain[8] = 'T'; // metadata is encrypted
    plain[9..12].* = "adb".*;
    plain[12..16].* = random[64..68].*;
    Aes256.initEnc(c.key).encrypt(&out.perms, &plain);
    return out;
}

/// `password` as `Crypt.init` would try it for revision 6.
fn prepared(buf: *[max_password]u8, password: []const u8) []const u8 {
    if (mapped(buf, password)) |m| return m;
    return password[0..@min(password.len, max_password)];
}

/// AES-256-CBC with a zero vector and no padding.
fn wrapKey(with: [32]u8, key: *const [32]u8, out: *[32]u8) void {
    out.* = key.*;
    cbcEncrypt(Aes256.initEnc(with), @splat(0), out);
}

pub const Crypt = struct {
    /// The file encryption key (5 to 16 bytes, or 32 for AES-256).
    key: [32]u8 = @splat(0),
    key_len: usize = 0,
    stream_method: Method = .rc4,
    string_method: Method = .rc4,
    encrypt_metadata: bool = true,
    /// The object that holds the encryption dictionary: never decrypted.
    encrypt_obj: u32 = 0,
    /// The method for embedded file streams (`/EFF`); the stream method when
    /// the file names none.
    file_method: Method = .rc4,
    /// The password given was the owner password.
    owner: bool = false,
    /// Public-key encryption: the permissions the envelope that was opened
    /// gives its recipients, as `/P` has them.
    recipient_permissions: ?i32 = null,

    /// Reads the encryption dictionary `d` (values already resolved by the
    /// caller where they are references) and derives the file key. `id0` is
    /// the first element of the trailer's `/ID` (empty if there is none).
    ///
    /// `password` is tried as the bytes given, which is what some writers use,
    /// and then, if it is UTF-8, in the form Adobe's supplement to ISO 32000
    /// (ExtensionLevel 3, algorithms 3.2 and 3.2a) asks for:
    /// PDFDocEncoding up to revision 4; for revisions 5 and 6, SASLprep's
    /// character mapping (its normalization step is not applied).
    pub fn init(d: Dict, resolve_ctx: anytype, id0: []const u8, password: []const u8) Error!Crypt {
        return derive(d, resolve_ctx, id0, password) catch |err| {
            if (err != error.PasswordRequired) return err;
            if (asOwner(d, resolve_ctx, id0, password)) |c| return c;
            var buf: [max_password]u8 = undefined;
            const unicode = (resolve_ctx.int(d, "V") orelse 0) == 5;
            const other = (if (unicode) mapped(&buf, password) else pdfDocBytes(&buf, password)) orelse return err;
            if (std.mem.eql(u8, other, password)) return err;
            return derive(d, resolve_ctx, id0, other) catch |again| (asOwner(d, resolve_ctx, id0, other) orelse again);
        };
    }

    /// The file key of a public-key encrypted file (`/Filter /Adobe.PubSec`,
    /// 7.6.5), from the first envelope that `certificate` opens. All of
    /// `/Adobe.PubSec`'s forms are read: `/SubFilter` s3 and s4 (RC4) and s5
    /// (crypt filters: RC4, AES-128, AES-256). `a` holds scratch only.
    /// `PasswordRequired` means that the key is no recipient's.
    pub fn initRecipient(d: Dict, resolve_ctx: anytype, certificate: Certificate, a: Allocator) Error!Crypt {
        const v = resolve_ctx.int(d, "V") orelse return error.UnsupportedEncryption;
        var c: Crypt = .{ .stream_method = .rc4, .string_method = .rc4, .file_method = .rc4 };
        // Where `/Recipients` and `/EncryptMetadata` are.
        var holder = d;
        if (v == 1 or v == 2) {
            c.key_len = 5;
            if (v == 2) c.key_len = @intCast(std.math.clamp(@divTrunc(resolve_ctx.int(d, "Length") orelse 40, 8), 5, 16));
        } else if (v == 4 or v == 5) {
            c.key_len = if (v == 4) 16 else 32;
            c.stream_method = resolve_ctx.cryptFilter(d, "StmF");
            c.string_method = resolve_ctx.cryptFilter(d, "StrF");
            c.file_method = if (d.has("EFF")) resolve_ctx.cryptFilter(d, "EFF") else c.stream_method;
            // One key: every filter that encrypts must be the same one.
            var chosen: ?[]const u8 = null;
            for ([_][]const u8{ "StmF", "StrF", "EFF" }) |key| {
                const name = resolve_ctx.name(d, key) orelse continue;
                if (std.mem.eql(u8, name, "Identity")) continue;
                if (chosen) |other| {
                    if (!std.mem.eql(u8, other, name)) return error.UnsupportedEncryption;
                } else chosen = name;
            }
            const filters = resolve_ctx.dictionary(d, "CF") orelse return error.UnsupportedEncryption;
            holder = resolve_ctx.dictionary(filters, chosen orelse return error.UnsupportedEncryption) orelse return error.UnsupportedEncryption;
            for ([_]Method{ c.stream_method, c.string_method, c.file_method }) |m| switch (m) {
                .none => {},
                .rc4, .aes128 => if (v != 4) return error.UnsupportedEncryption,
                .aes256 => if (v != 5) return error.UnsupportedEncryption,
                .unsupported => return error.UnsupportedEncryption,
            };
        } else return error.UnsupportedEncryption;
        c.encrypt_metadata = resolve_ctx.boolean(holder, "EncryptMetadata") orelse
            (resolve_ctx.boolean(d, "EncryptMetadata") orelse true);

        const recipients = (try resolve_ctx.strings(a, holder, "Recipients")) orelse return error.UnsupportedEncryption;
        if (recipients.len == 0 or recipients.len > max_recipients) return error.UnsupportedEncryption;
        for (recipients) |envelope| {
            if (envelope.len > max_envelope_bytes) return error.UnsupportedEncryption;
        }
        const content = for (recipients) |envelope| {
            const found = (try certificate.open(certificate.ptr, a, envelope)) orelse continue;
            // A seed of 20 bytes, then perhaps 4 of permissions.
            if (found.len == 20 or found.len == 24) break found;
        } else return error.PasswordRequired;
        if (content.len == 24) c.recipient_permissions = std.mem.readInt(i32, content[20..24], .big);

        // The file key: a hash of the seed and of every envelope (7.6.5.3).
        const open_metadata = v >= 4 and !c.encrypt_metadata;
        if (v == 5) {
            var h = Sha256.init(.{});
            h.update(content[0..20]);
            for (recipients) |envelope| h.update(envelope);
            if (open_metadata) h.update("\xff\xff\xff\xff");
            h.final(c.key[0..32]);
        } else {
            var h = std.crypto.hash.Sha1.init(.{});
            h.update(content[0..20]);
            for (recipients) |envelope| h.update(envelope);
            if (open_metadata) h.update("\xff\xff\xff\xff");
            var digest: [20]u8 = undefined;
            h.final(&digest);
            @memcpy(c.key[0..c.key_len], digest[0..c.key_len]);
        }
        return c;
    }

    /// Up to revision 4 the owner password opens a file by giving back the
    /// user password from `/O` (algorithm 7); null if `password` is not it.
    fn asOwner(d: Dict, resolve_ctx: anytype, id0: []const u8, password: []const u8) ?Crypt {
        const v = resolve_ctx.int(d, "V") orelse 0;
        const r = resolve_ctx.int(d, "R") orelse return null;
        if (v == 5 or r < 2 or r > 4) return null; // revisions 5 and 6: see `derive`
        const o = resolve_ctx.string(d, "O") orelse return null;
        if (o.len < 32) return null;
        var key_len: usize = 5;
        if (v == 2 or v == 4) key_len = @intCast(std.math.clamp(@divTrunc(resolve_ctx.int(d, "Length") orelse @as(i64, if (v == 4) 128 else 40), 8), 5, 16));
        var padded: [32]u8 = padding;
        const n = @min(password.len, 32);
        @memcpy(padded[0..n], password[0..n]);
        @memcpy(padded[n..], padding[0 .. 32 - n]);
        var digest: [16]u8 = undefined;
        Md5.hash(&padded, &digest, .{});
        if (r >= 3) for (0..50) |_| {
            var next: [16]u8 = undefined;
            Md5.hash(digest[0..key_len], &next, .{});
            digest = next;
        };
        var user: [32]u8 = o[0..32].*;
        if (r == 2) {
            rc4(digest[0..key_len], &user);
        } else {
            var i: usize = 20;
            while (i > 0) {
                i -= 1;
                var key: [16]u8 = undefined;
                for (0..key_len) |j| key[j] = digest[j] ^ @as(u8, @intCast(i));
                rc4(key[0..key_len], &user);
            }
        }
        var c = derive(d, resolve_ctx, id0, &user) catch return null;
        c.owner = true;
        return c;
    }

    fn derive(d: Dict, resolve_ctx: anytype, id0: []const u8, password: []const u8) Error!Crypt {
        const filter = (resolve_ctx.name(d, "Filter") orelse "Standard");
        if (!std.mem.eql(u8, filter, "Standard")) return error.UnsupportedEncryption;
        const v = resolve_ctx.int(d, "V") orelse 0;
        const r = resolve_ctx.int(d, "R") orelse return error.UnsupportedEncryption;
        var c: Crypt = .{};
        c.encrypt_metadata = if (resolve_ctx.boolean(d, "EncryptMetadata")) |b| b else true;

        if (v == 5) {
            if (r != 5 and r != 6) return error.UnsupportedEncryption;
            const u = resolve_ctx.string(d, "U") orelse return error.UnsupportedEncryption;
            const ue = resolve_ctx.string(d, "UE") orelse return error.UnsupportedEncryption;
            if (u.len < 48 or ue.len < 32) return error.UnsupportedEncryption;
            const pw = password[0..@min(password.len, max_password)];
            const vsalt = u[32..40];
            const ksalt = u[40..48];
            var check: [32]u8 = undefined;
            hashV5(&check, r, pw, vsalt, "");
            var key_entry = ue;
            var inter: [32]u8 = undefined;
            if (std.mem.eql(u8, &check, u[0..32])) {
                hashV5(&inter, r, pw, ksalt, "");
            } else {
                // The owner password: the same with `/O`, salted with `/U` as well (algorithm 2.A).
                const o = resolve_ctx.string(d, "O") orelse return error.PasswordRequired;
                const oe = resolve_ctx.string(d, "OE") orelse return error.PasswordRequired;
                if (o.len < 48 or oe.len < 32) return error.PasswordRequired;
                hashV5(&check, r, pw, o[32..40], u[0..48]);
                if (!std.mem.eql(u8, &check, o[0..32])) return error.PasswordRequired;
                hashV5(&inter, r, pw, o[40..48], u[0..48]);
                key_entry = oe;
                c.owner = true;
            }
            // The file key: UE decrypted with the intermediate key, AES-256-CBC, zero IV, no padding.
            const dec = Aes256.initDec(inter);
            var prev: [16]u8 = @splat(0);
            for (0..2) |i| {
                var block: [16]u8 = undefined;
                dec.decrypt(&block, key_entry[i * 16 ..][0..16]);
                for (0..16) |k| block[k] ^= prev[k];
                @memcpy(c.key[i * 16 ..][0..16], &block);
                @memcpy(&prev, key_entry[i * 16 ..][0..16]);
            }
            c.key_len = 32;
            // The crypt filters say what is encrypted with this key (7.6.5).
            c.stream_method = resolve_ctx.cryptFilter(d, "StmF");
            c.string_method = resolve_ctx.cryptFilter(d, "StrF");
            c.file_method = if (d.has("EFF")) resolve_ctx.cryptFilter(d, "EFF") else c.stream_method;
            if (c.file_method != .none and c.file_method != .aes256) return error.UnsupportedEncryption;
            for ([_]Method{ c.stream_method, c.string_method }) |m| {
                if (m != .none and m != .aes256) return error.UnsupportedEncryption;
            }
            return c;
        }
        if (v != 1 and v != 2 and v != 4) return error.UnsupportedEncryption;
        if (r < 2 or r > 4) return error.UnsupportedEncryption;
        const o = resolve_ctx.string(d, "O") orelse return error.UnsupportedEncryption;
        const u = resolve_ctx.string(d, "U") orelse return error.UnsupportedEncryption;
        if (o.len < 32 or u.len < 32) return error.UnsupportedEncryption;
        const p: i32 = @truncate(resolve_ctx.int(d, "P") orelse 0);

        var key_len: usize = 5;
        if (v == 2) key_len = @intCast(std.math.clamp(@divTrunc(resolve_ctx.int(d, "Length") orelse 40, 8), 5, 16));
        c.stream_method = .rc4;
        c.string_method = .rc4;
        if (v == 4) {
            key_len = 16;
            c.stream_method = resolve_ctx.cryptFilter(d, "StmF");
            c.string_method = resolve_ctx.cryptFilter(d, "StrF");
            c.file_method = if (d.has("EFF")) resolve_ctx.cryptFilter(d, "EFF") else c.stream_method;
            for ([_]Method{ c.stream_method, c.string_method, c.file_method }) |m| {
                if (m != .none and m != .rc4 and m != .aes128) return error.UnsupportedEncryption;
            }
        } else if (v == 1) key_len = 5;
        if (v != 4) c.file_method = c.stream_method;

        // Algorithm 2: the file key from the password.
        var pw_padded: [32]u8 = undefined;
        const n = @min(password.len, 32);
        @memcpy(pw_padded[0..n], password[0..n]);
        @memcpy(pw_padded[n..], padding[0 .. 32 - n]);
        var h = Md5.init(.{});
        h.update(&pw_padded);
        h.update(o[0..32]);
        var pb: [4]u8 = undefined;
        std.mem.writeInt(i32, &pb, p, .little);
        h.update(&pb);
        h.update(id0);
        if (r >= 4 and !c.encrypt_metadata) h.update(&[4]u8{ 0xFF, 0xFF, 0xFF, 0xFF });
        var digest: [16]u8 = undefined;
        h.final(&digest);
        if (r >= 3) {
            for (0..50) |_| Md5.hash(digest[0..key_len], &digest, .{});
        }
        @memcpy(c.key[0..key_len], digest[0..key_len]);
        c.key_len = key_len;

        // Algorithms 4 to 6: check the password against /U.
        if (r == 2) {
            var enc: [32]u8 = padding;
            rc4(c.key[0..key_len], &enc);
            if (!std.mem.eql(u8, &enc, u[0..32])) return error.PasswordRequired;
        } else {
            var hh = Md5.init(.{});
            hh.update(&padding);
            hh.update(id0);
            var x: [16]u8 = undefined;
            hh.final(&x);
            var k2: [16]u8 = undefined;
            for (0..20) |i| {
                for (0..key_len) |j| k2[j] = c.key[j] ^ @as(u8, @intCast(i));
                rc4(k2[0..key_len], &x);
            }
            if (!std.mem.eql(u8, &x, u[0..16])) return error.PasswordRequired;
        }
        return c;
    }

    /// The key for object `num gen` (algorithm 1), or the file key for AES-256.
    fn objectKey(self: Crypt, num: u32, gen: u16, method: Method, out: *[32]u8) usize {
        if (method == .aes256) {
            @memcpy(out, &self.key);
            return 32;
        }
        var h = Md5.init(.{});
        h.update(self.key[0..self.key_len]);
        h.update(&[5]u8{ @truncate(num), @truncate(num >> 8), @truncate(num >> 16), @truncate(gen), @truncate(gen >> 8) });
        if (method == .aes128) h.update("sAlT");
        var digest: [16]u8 = undefined;
        h.final(&digest);
        const n = @min(self.key_len + 5, 16);
        @memcpy(out[0..n], digest[0..n]);
        return n;
    }

    pub fn decrypt(self: Crypt, a: Allocator, method: Method, num: u32, gen: u16, data: []const u8) Allocator.Error![]const u8 {
        if (method == .none or method == .unsupported) return data;
        var key: [32]u8 = undefined;
        const klen = self.objectKey(num, gen, method, &key);
        switch (method) {
            .none, .unsupported => return data,
            .rc4 => {
                const out = try a.dupe(u8, data);
                rc4(key[0..klen], out);
                return out;
            },
            .aes128, .aes256 => {
                if (data.len < 32 or data.len % 16 != 0) {
                    // Shorter than IV plus one block: nothing to decrypt.
                    if (data.len < 32) return "";
                }
                const body = data[16 .. 16 + (data.len - 16) / 16 * 16];
                const out = try a.alloc(u8, body.len);
                var prev: [16]u8 = data[0..16].*;
                if (method == .aes128) {
                    const dec = Aes128.initDec(key[0..16].*);
                    cbcDecrypt(Aes128, dec, &prev, body, out);
                } else {
                    const dec = Aes256.initDec(key[0..32].*);
                    cbcDecrypt(Aes256, dec, &prev, body, out);
                }
                // PKCS#5 padding: the last byte is the pad length.
                if (out.len == 0) return out;
                const pad = out[out.len - 1];
                if (pad >= 1 and pad <= 16 and pad <= out.len) return out[0 .. out.len - pad];
                return out;
            },
        }
    }

    /// `o`, a value of object `num gen`, with its strings and stream data
    /// encrypted. Allocated from `a`. A stream whose data is still as a file
    /// holds it (`encrypted`) is decrypted under its own number first.
    pub fn encryptObject(self: Crypt, a: Allocator, o: Object, num: u32, gen: u16, depth: usize) (Allocator.Error || error{TooDeep})!Object {
        // The encryption dictionary is never encrypted.
        if (num == self.encrypt_obj) return o;
        if (depth > max_object_depth) return error.TooDeep;
        switch (o) {
            .string => |s| return .{ .string = try self.encrypt(a, self.string_method, num, gen, s) },
            .array => |arr| {
                const out = try a.alloc(Object, arr.len);
                for (arr, out) |item, *slot| slot.* = try self.encryptObject(a, item, num, gen, depth + 1);
                return .{ .array = out };
            },
            .dict => |d| return .{ .dict = try self.encryptDict(a, d, num, gen, depth) },
            .stream => |st| {
                var data = st.data;
                if (st.encrypted) data = try self.decrypt(a, st.crypt_method orelse self.stream_method, st.num, st.gen, data);
                const kind = if (st.dict.get("Type")) |t| (t.asName() orelse "") else "";
                const method: Method = st.crypt_method orelse
                    if (std.mem.eql(u8, kind, "XRef") or (std.mem.eql(u8, kind, "Metadata") and !self.encrypt_metadata))
                        .none
                    else if (std.mem.eql(u8, kind, "EmbeddedFile"))
                        self.file_method
                    else
                        self.stream_method;
                var dict = try self.encryptDict(a, st.dict, num, gen, depth);
                // Where only attached files are encrypted, each also names its
                // filter itself: readers that skip `/EFF` follow that.
                if (self.stream_method == .none and method != .none and std.mem.eql(u8, kind, "EmbeddedFile")) dict = try namingFilter(a, dict);
                return .{ .stream = .{
                    .dict = dict,
                    .data = try self.encrypt(a, method, num, gen, data),
                } };
            },
            else => return o,
        }
    }

    /// `dict` with `/Crypt` naming `StdCF` as its first filter, unless it has one.
    fn namingFilter(a: Allocator, dict: Dict) Allocator.Error!Dict {
        var filters: std.ArrayList(Object) = .empty;
        var parms: std.ArrayList(Object) = .empty;
        try filters.append(a, .{ .name = "Crypt" });
        try parms.append(a, .{ .dict = try write.makeDict(a, &.{.{ "Name", .{ .name = "StdCF" } }}) });
        const old = dict.get("Filter") orelse Object.null;
        const old_parms = dict.get("DecodeParms") orelse Object.null;
        const list: []const Object = switch (old) {
            .array => |x| x,
            .name => &.{old},
            else => &.{},
        };
        for (list, 0..) |f, i| {
            if (std.mem.eql(u8, f.asName() orelse "", "Crypt")) return dict;
            try filters.append(a, f);
            try parms.append(a, switch (old_parms) {
                .array => |x| if (i < x.len) x[i] else .null,
                else => if (i == 0) old_parms else .null,
            });
        }
        const out = try write.dictWith(a, dict, "Filter", .{ .array = filters.items });
        return write.dictWith(a, out, "DecodeParms", .{ .array = parms.items });
    }

    fn encryptDict(self: Crypt, a: Allocator, d: Dict, num: u32, gen: u16, depth: usize) (Allocator.Error || error{TooDeep})!Dict {
        const out = try a.alloc(object.Entry, d.entries.len);
        for (d.entries, out) |e, *slot| slot.* = .{ .key = e.key, .value = try self.encryptObject(a, e.value, num, gen, depth + 1) };
        return .{ .entries = out };
    }

    /// The bytes of `data` as the file holds them for object `num gen`: for AES
    /// an initialization vector and the CBC cipher text with its padding. The
    /// vector is made from the key, the object and the data, so that nothing random
    /// is needed; equal data in the same object encrypts alike, which shows only
    /// that it was not changed.
    pub fn encrypt(self: Crypt, a: Allocator, method: Method, num: u32, gen: u16, data: []const u8) Allocator.Error![]const u8 {
        if (method == .none or method == .unsupported) return data;
        var key: [32]u8 = undefined;
        const klen = self.objectKey(num, gen, method, &key);
        if (method == .rc4) {
            const out = try a.dupe(u8, data);
            rc4(key[0..klen], out);
            return out;
        }
        const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
        var mac = Hmac.init(self.key[0..self.key_len]);
        var number: [8]u8 = undefined;
        std.mem.writeInt(u32, number[0..4], num, .little);
        std.mem.writeInt(u32, number[4..], gen, .little);
        mac.update(&number);
        mac.update(data);
        var digest: [Hmac.mac_length]u8 = undefined;
        mac.final(&digest);
        // Padding fills the last block, a whole one when the data ends on one.
        const pad: u8 = @intCast(16 - data.len % 16);
        const out = try a.alloc(u8, 16 + data.len + pad);
        out[0..16].* = digest[0..16].*;
        const body = out[16..];
        @memcpy(body[0..data.len], data);
        @memset(body[data.len..], pad);
        if (method == .aes128) {
            cbcEncrypt(Aes128.initEnc(key[0..16].*), out[0..16].*, body);
        } else cbcEncrypt(Aes256.initEnc(key[0..32].*), out[0..16].*, body);
        return out;
    }
};

fn cbcEncrypt(ctx: anytype, iv: [16]u8, data: []u8) void {
    var prev = iv;
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        var block: [16]u8 = data[i..][0..16].*;
        for (&block, prev) |*x, p| x.* ^= p;
        ctx.encrypt(data[i..][0..16], &block);
        prev = data[i..][0..16].*;
    }
}

fn cbcDecrypt(comptime Aes: type, ctx: anytype, iv: *[16]u8, src: []const u8, dst: []u8) void {
    _ = Aes;
    var prev = iv.*;
    var i: usize = 0;
    while (i + 16 <= src.len) : (i += 16) {
        var block: [16]u8 = undefined;
        ctx.decrypt(&block, src[i..][0..16]);
        for (0..16) |k| dst[i + k] = block[k] ^ prev[k];
        @memcpy(&prev, src[i..][0..16]);
    }
}

fn rc4(key: []const u8, data: []u8) void {
    var s: [256]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @intCast(i);
    var j: u8 = 0;
    for (0..256) |i| {
        j +%= s[i] +% key[i % key.len];
        std.mem.swap(u8, &s[i], &s[j]);
    }
    var a: u8 = 0;
    var b: u8 = 0;
    for (data) |*byte| {
        a +%= 1;
        b +%= s[a];
        std.mem.swap(u8, &s[a], &s[b]);
        byte.* ^= s[s[a] +% s[b]];
    }
}

/// Algorithm 2.A/2.B hash of revisions 5 and 6: `out = H(password + salt + udata)`.
fn hashV5(out: *[32]u8, r: i64, pw: []const u8, salt: []const u8, udata: []const u8) void {
    var h = Sha256.init(.{});
    h.update(pw);
    h.update(salt);
    h.update(udata);
    var k: [64]u8 = undefined;
    h.final(k[0..32]);
    if (r == 5) {
        @memcpy(out, k[0..32]);
        return;
    }
    // Revision 6 (algorithm 2.B): 64 or more rounds of AES-128-CBC and a hash
    // chosen by the data itself.
    var klen: usize = 32;
    var e_last: u8 = 0;
    var i: usize = 0;
    var buf: [(127 + 64 + 48) * 64]u8 = undefined;
    while (i < 64 or @as(i32, e_last) > @as(i32, @intCast(i)) - 32) : (i += 1) {
        // K1 is (password + K + udata) repeated 64 times.
        const unit = pw.len + klen + udata.len;
        var pos: usize = 0;
        for (0..64) |_| {
            @memcpy(buf[pos..][0..pw.len], pw);
            pos += pw.len;
            @memcpy(buf[pos..][0..klen], k[0..klen]);
            pos += klen;
            @memcpy(buf[pos..][0..udata.len], udata);
            pos += udata.len;
        }
        std.debug.assert(pos == unit * 64);
        const enc = Aes128.initEnc(k[0..16].*);
        var prev: [16]u8 = k[16..32].*;
        var off: usize = 0;
        while (off < pos) : (off += 16) {
            var block: [16]u8 = undefined;
            for (0..16) |q| block[q] = buf[off + q] ^ prev[q];
            enc.encrypt(&prev, &block);
            @memcpy(buf[off..][0..16], &prev);
        }
        // The first 16 bytes of E as a big-endian number, mod 3, pick the hash.
        var sum: u32 = 0;
        for (buf[0..16]) |bb| sum += bb;
        switch (sum % 3) {
            0 => {
                Sha256.hash(buf[0..pos], k[0..32], .{});
                klen = 32;
            },
            1 => {
                Sha384.hash(buf[0..pos], k[0..48], .{});
                klen = 48;
            },
            else => {
                Sha512.hash(buf[0..pos], k[0..64], .{});
                klen = 64;
            },
        }
        e_last = buf[pos - 1];
    }
    @memcpy(out, k[0..32]);
}

test "RC4 test vector" {
    // RFC 6229: key 0102030405, first keystream bytes b2 39 63 05 f0 3d c0 27.
    var data: [8]u8 = @splat(0);
    rc4(&.{ 1, 2, 3, 4, 5 }, &data);
    try std.testing.expectEqualSlices(u8, &.{ 0xb2, 0x39, 0x63, 0x05, 0xf0, 0x3d, 0xc0, 0x27 }, &data);
}

test "AES-128 CBC decryption of a known message" {
    // NIST SP 800-38A F.2.2: CBC-AES128.Decrypt, first block.
    const key = [16]u8{ 0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6, 0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c };
    var iv = [16]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const ct = [16]u8{ 0x76, 0x49, 0xab, 0xac, 0x81, 0x19, 0xb2, 0x46, 0xce, 0xe9, 0x8e, 0x9b, 0x12, 0xe9, 0x19, 0x7d };
    var pt: [16]u8 = undefined;
    cbcDecrypt(Aes128, Aes128.initDec(key), &iv, &ct, &pt);
    const want = [16]u8{ 0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40, 0x9f, 0x96, 0xe9, 0x3d, 0x7e, 0x11, 0x73, 0x93, 0x17, 0x2a };
    try std.testing.expectEqualSlices(u8, &want, &pt);
}
