// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! Opening files encrypted for a certificate's holder (`/Adobe.PubSec`,
//! 7.6.5; decision 0025, step G): the CMS enveloped data is decrypted by
//! OpenSSL, the file key is derived by `pdf.crypt`.
//!
//! Content ciphers that OpenSSL offers only in its legacy provider (RC2, as old
//! files may use) are not available.

const std = @import("std");
const Allocator = std.mem.Allocator;
const pdf = @import("pdf");
const c = @import("c");
const signing = @import("signer.zig");

pub const RecipientKey = struct {
    loaded: signing.SigningKey,

    /// From the bytes of a PKCS #12 file (`.p12`, `.pfx`). `WrongPurpose` is
    /// not returned: what the certificate says it is for is not asked.
    pub fn fromPkcs12(bytes: []const u8, password: []const u8) signing.KeyError!RecipientKey {
        var loaded = try signing.SigningKey.loadPkcs12(bytes, password);
        errdefer loaded.deinit();
        if (c.X509_check_private_key(loaded.certificate, loaded.key) != 1) return error.KeyMismatch;
        return .{ .loaded = loaded };
    }

    /// From PEM text: a private key and its certificate. Both arguments may be
    /// the same file.
    pub fn fromPem(key_pem: []const u8, certificates_pem: []const u8, password: []const u8) signing.KeyError!RecipientKey {
        return .{ .loaded = try signing.SigningKey.loadPem(key_pem, certificates_pem, password) };
    }

    pub fn deinit(self: *RecipientKey) void {
        self.loaded.deinit();
        self.* = undefined;
    }

    /// For `Document.Options.certificate`. **It refers to `self`**, which must
    /// stay where it is while documents are opened with it.
    pub fn certificate(self: *RecipientKey) pdf.crypt.Certificate {
        return .{ .ptr = self, .open = open };
    }

    fn open(ptr: *anyopaque, a: Allocator, envelope: []const u8) Allocator.Error!?[]const u8 {
        const self: *RecipientKey = @ptrCast(@alignCast(ptr));
        c.ERR_clear_error();
        defer c.ERR_clear_error();
        var next: [*c]const u8 = envelope.ptr;
        const message = c.d2i_CMS_ContentInfo(null, &next, @intCast(envelope.len)) orelse return null;
        defer c.CMS_ContentInfo_free(message);
        if (c.OBJ_obj2nid(c.CMS_get0_type(message)) != c.NID_pkcs7_enveloped) return null;
        const out = c.BIO_new(c.BIO_s_mem()) orelse return error.OutOfMemory;
        defer _ = c.BIO_free(out);
        // With the certificate named, only a recipient's entry for it is tried.
        if (c.CMS_decrypt(message, self.loaded.key, self.loaded.certificate, null, out, 0) != 1) return null;
        // A seed and the permissions are 24 bytes.
        var buffer: [64]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        const n = c.BIO_read(out, &buffer, buffer.len);
        if (n <= 0) return null;
        return try a.dupe(u8, buffer[0..@intCast(n)]);
    }
};
