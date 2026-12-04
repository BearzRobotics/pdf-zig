# Safeguards of decision 0016, step A (document information).
# Run: python3 test/tools/mutate.py test/tools/mutants-info.py
D = "src/docinfo.zig"
C = "src/compose.zig"
W = "src/write.zig"
M = [
 ("trim nul", D, [('@field(out, field[1]) = std.mem.trimEnd(u8, text, "\\x00");', '@field(out, field[1]) = text;')]),
 ("title key", D, [('.{ "Title", "title", false },', '.{ "Title", "subject", false },')]),
 ("author key", D, [('.{ "Author", "author", false },', '.{ "Author", "creator", false },')]),
 ("keywords key", D, [('.{ "Keywords", "keywords", false },', '.{ "Keyword", "keywords", false },')]),
 ("created key", D, [('.{ "CreationDate", "created", true },', '.{ "ModDate", "created", true },')]),
 ("modified key", D, [('.{ "ModDate", "modified", true },', '.{ "CreationDate", "modified", true },')]),
 ("string only", D, [("            .string => |s| {\n                const text", "            .name, .string => |s| {\n                const text")]),
 ("budget", D, [("var left: usize = write.max_listed_bytes;", "var left: usize = 4;")]),
 ("isDate short", D, [("if (s.len < 6 or !std.mem.startsWith(u8, s, \"D:\")) return false;", "if (!std.mem.startsWith(u8, s, \"D:\")) return false;")]),
 ("isDate prefix", D, [("if (s.len < 6 or !std.mem.startsWith(u8, s, \"D:\")) return false;", "if (s.len < 6) return false;")]),
 ("isDate digits low", D, [("if (digits < 4 or digits > 14 or digits % 2 != 0) return false;", "if (digits > 14 or digits % 2 != 0) return false;")]),
 ("isDate digits high", D, [("if (digits < 4 or digits > 14 or digits % 2 != 0) return false;", "if (digits < 4 or digits % 2 != 0) return false;")]),
 ("isDate even", D, [("if (digits < 4 or digits > 14 or digits % 2 != 0) return false;", "if (digits < 4 or digits > 14) return false;")]),
 ("isDate zone", D, [("if (s[i] != 'Z' and s[i] != '+' and s[i] != '-') return false;", "")]),
 ("isDate zone digits", D, [("for (s[i + 1 ..]) |c| if (!std.ascii.isDigit(c) and c != '\\'') return false;", "")]),
 ("first source wins", C, [("if (options.info and self.info == null) try self.setInfoFrom(doc);", "if (options.info) try self.setInfoFrom(doc);")]),
 ("info option", C, [("if (options.info and self.info == null) try self.setInfoFrom(doc);", "if (self.info == null) try self.setInfoFrom(doc);")]),
 ("created filter", C, [("if (!docinfo.isDate(info.created)) info.created = \"\";", "")]),
 ("modified filter", C, [("if (!docinfo.isDate(info.modified)) info.modified = \"\";", "")]),
 ("utf8 filter", C, [("if (!std.unicode.utf8ValidateSlice(@field(info, k))) @field(info, k) = \"\";", "if (false) @field(info, k) = \"\";")]),
 ("le order", W, [("var cp: u21 = (@as(u21, s[i + 1]) << 8) | s[i];", "var cp: u21 = (@as(u21, s[i]) << 8) | s[i + 1];")]),
 ("le surrogate", W, [("const lo: u21 = (@as(u21, s[i + 3]) << 8) | s[i + 2];", "const lo: u21 = (@as(u21, s[i + 2]) << 8) | s[i + 3];")]),
 ("le bom", W, [('} else if (std.mem.startsWith(u8, s, "\\xFF\\xFE")) {', '} else if (std.mem.startsWith(u8, s, "\\xFF\\xFF")) {')]),
]
