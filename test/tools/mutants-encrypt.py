# Rules and safeguards of decision 0025, step E (new encrypted files, the owner
# password, /EFF).
# Run: python3 test/tools/mutate.py test/tools/mutants-encrypt.py
C = "src/crypt.zig"
D = "src/document.zig"
O = "src/compose.zig"
P = "src/compose_pack.zig"
M = [
 ("owner password R2-R4", C, [("if (o.len < 32) return null;", "if (o.len < 99) return null;")]),
 ("owner marked", C, [("c.owner = true;\n        return c;", "c.owner = false;\n        return c;")]),
 ("owner 50 rounds", C, [("if (r >= 3) for (0..50) |_| {\n            var next", "if (r >= 9) for (0..50) |_| {\n            var next")]),
 ("owner 20 passes", C, [("var i: usize = 20;", "var i: usize = 1;")]),
 ("owner R6 salt has /U", C, [("hashV5(&check, r, pw, o[32..40], u[0..48]);", "hashV5(&check, r, pw, o[32..40], \"\");")]),
 ("owner R6 uses /OE", C, [("key_entry = oe;", "key_entry = if (oe.len > 1000) oe else ue;")]),
 ("attachment method read", D, [("if (std.mem.eql(u8, ty, \"EmbeddedFile\") and c.file_method != c.stream_method) {", "if (std.mem.eql(u8, ty, \"EmbeddedFile\") and c.file_method != c.file_method) {")]),
 ("attachment method written", C, [("else if (std.mem.eql(u8, kind, \"EmbeddedFile\"))\n                        self.file_method", "else if (data.len > 100000)\n                        self.file_method")]),
 ("attachment names its filter", C, [("dict = try namingFilter(a, dict);", "dict = if (data.len > 100000) try namingFilter(a, dict) else dict;")]),
 ("no checksum in the clear", O, [("if (!exposed) try params", "if (exposed or !exposed) try params")]),
 ("random key", C, [("c.key = random[0..32].*;", "c.key = @splat(1);")]),
 ("owner defaults to user", C, [("if (setup.owner_password.len == 0) user else", "if (setup.owner_password.len == 999) user else")]),
 ("password prepared", C, [("if (mapped(buf, password)) |m| return m;", "if (password.len > 200) if (mapped(buf, password)) |m| return m;")]),
 ("permission bits", C, [("out.p = setup.permissions.value();", "out.p = -4;")]),
 ("Perms marks metadata", C, [("plain[8] = 'T';", "plain[8] = 'F';")]),
 ("packed objects sealed", P, [("const squeezed = if (seal) |c|", "const squeezed = if (@as(?crypt.Crypt, if (plain.items.len > 100000) seal else null)) |c|")]),
 ("body streams sealed", O, [("try putObject(&out.writer, num, written);\n        }\n        if (self.size()", "try putObject(&out.writer, num, if (data_len > 1 << 20) written else o);\n        }\n        if (self.size()")]),
 ("tail streams sealed", O, [("try putObject(&self.out.writer, num, written);", "try putObject(&self.out.writer, num, if (self.base == 0) written else o);")]),
 ("trailer names Encrypt", P, [("\"Encrypt\", .{ .ref = .{ .num = num } });", "\"Encrypted\", .{ .ref = .{ .num = num } });")]),
 ("2.0 header", O, [("if (self.version2 or self.sealed != null)", "if (self.version2)")]),
 ("import allowed", O, [("and !options.allow_decrypted_output and self.sealed == null)", "and !options.allow_decrypted_output)")]),
]
