# Rules and safeguards of decision 0025, step G (certificate encryption).
# The check for the enveloped-data type has no mutant: CMS_decrypt refuses what
# would get past it, so no test can tell.
# Run: python3 test/tools/mutate.py test/tools/mutants-pubsec.py -- -Dopenssl=true
C = "src/crypt.zig"
D = "src/document.zig"
R = "src/openssl/recipient.zig"
M = [
 ("PubSec taken", D, [("const public_key = std.mem.eql(u8, self.getName(enc, \"Filter\") orelse \"\", \"Adobe.PubSec\");", "const public_key = std.mem.eql(u8, self.getName(enc, \"Filter\") orelse \"\", \"Adobe.PubSecX\");")]),
 ("every envelope hashed", C, [("h.update(content[0..20]);\n            for (recipients) |envelope| h.update(envelope);\n            if (open_metadata) h.update(\"\\xff\\xff\\xff\\xff\");\n            h.final(c.key[0..32]);", "h.update(content[0..20]);\n            for (recipients[0..1]) |envelope| h.update(envelope);\n            if (open_metadata) h.update(\"\\xff\\xff\\xff\\xff\");\n            h.final(c.key[0..32]);")]),
 ("clear metadata in the key", C, [("const open_metadata = v >= 4 and !c.encrypt_metadata;", "const open_metadata = v >= 99 and !c.encrypt_metadata;")]),
 ("one key only", C, [("if (!std.mem.eql(u8, other, name)) return error.UnsupportedEncryption;", "if (other.len > 100) return error.UnsupportedEncryption;")]),
 ("method fits version", C, [(".rc4, .aes128 => if (v != 4) return error.UnsupportedEncryption,\n                .aes256 => if (v != 5)", ".rc4, .aes128 => if (v == 99) return error.UnsupportedEncryption,\n                .aes256 => if (v != 5)")]),
 ("content length", C, [("if (found.len == 20 or found.len == 24) break found;", "if (found.len >= 20) break found;")]),
 ("permissions read", C, [("if (content.len == 24) c.recipient_permissions", "if (content.len == 99) c.recipient_permissions")]),
 ("RC4 key length", C, [("if (v == 2) c.key_len = @intCast(", "if (v == 99) c.key_len = @intCast(")]),
 ("memory error told", D, [("const out = try gpa.alloc([]const u8, items.len);", "const out = gpa.alloc([]const u8, items.len) catch return null;")]),
]
