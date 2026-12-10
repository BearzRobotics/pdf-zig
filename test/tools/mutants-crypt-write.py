# Rules and safeguards of decision 0025, step D (editing encrypted files).
# Run: python3 test/tools/mutate.py test/tools/mutants-crypt-write.py
C = "src/crypt.zig"
W = "src/write.zig"
S = "src/sign.zig"
M = [
 ("objects encrypted", W, [("if (doc.crypt) |c| o = c.encryptObject(", "if (doc.crypt) |c| o = if (c.key_len != 99) o else c.encryptObject(")]),
 ("trailer Encrypt", W, [("[_][]const u8{ \"Root\", \"Info\", \"Encrypt\" }", "[_][]const u8{ \"Root\", \"Info\" }")]),
 ("file stream decrypted first", C, [("if (st.encrypted) data = try self.decrypt(", "if (data.len > 100000) data = try self.decrypt(")]),
 ("exempt metadata", C, [("(std.mem.eql(u8, kind, \"Metadata\") and !self.encrypt_metadata))", "(data.len > 100000))")]),
 ("own crypt filter", C, [("const method: Method = st.crypt_method orelse\n", "const method: Method =\n")]),
 ("stream dictionary strings", C, [("var dict = try self.encryptDict(a, st.dict, num, gen, depth);", "var dict = st.dict;")]),
 ("padding full block", C, [("const pad: u8 = @intCast(16 - data.len % 16);", "const pad: u8 = @intCast((16 - data.len % 16) % 16);")]),
 ("vector depends on data", C, [("mac.update(data);", "")]),
 ("vector depends on object", C, [("mac.update(&number);", "")]),
 ("object number in key", C, [("const klen = self.objectKey(num, gen, method, &key);\n        if (method == .rc4) {", "const klen = self.objectKey(1, gen, method, &key);\n        if (method == .rc4) {")]),
 ("signing refused", S, [("if (doc.crypt != null) return error.Encrypted;\n    // Everything", "// Everything")]),
]
