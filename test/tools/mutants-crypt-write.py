# Rules and safeguards of decision 0025, step D (editing encrypted files).
# Run: python3 test/tools/mutate.py test/tools/mutants-crypt-write.py
C = "src/crypt.zig"
W = "src/write.zig"
S = "src/sign.zig"
M = [
 ("objects encrypted", W, [("if (doc.crypt) |c| o = try self.encrypted(object_arena.allocator(), c, o, num, self.generation(num), 0);", "if (doc.crypt) |c| {\n                if (c.key_len == 99) o = try self.encrypted(object_arena.allocator(), c, o, num, self.generation(num), 0);\n            }")]),
 ("trailer Encrypt", W, [("[_][]const u8{ \"Root\", \"Info\", \"Encrypt\" }", "[_][]const u8{ \"Root\", \"Info\" }")]),
 ("file stream decrypted first", W, [("if (st.encrypted) data = try c.decrypt(", "if (false) data = try c.decrypt(")]),
 ("exempt metadata", W, [("(std.mem.eql(u8, kind, \"Metadata\") and !c.encrypt_metadata);", "false;")]),
 ("own crypt filter", W, [("const method: crypt.Method = st.crypt_method orelse if", "const method: crypt.Method = if")]),
 ("stream dictionary strings", W, [(".dict = try self.encryptedDict(a, c, st.dict, num, gen, depth),", ".dict = st.dict,")]),
 ("padding full block", C, [("const pad: u8 = @intCast(16 - data.len % 16);", "const pad: u8 = @intCast((16 - data.len % 16) % 16);")]),
 ("vector depends on data", C, [("mac.update(data);", "")]),
 ("vector depends on object", C, [("mac.update(&number);", "")]),
 ("object number in key", C, [("const klen = self.objectKey(num, gen, method, &key);\n        if (method == .rc4) {", "const klen = self.objectKey(1, gen, method, &key);\n        if (method == .rc4) {")]),
 ("signing refused", S, [("if (doc.crypt != null) return error.Encrypted;\n    // Everything", "// Everything")]),
]
