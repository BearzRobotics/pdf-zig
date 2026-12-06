# Safeguards of decision 0012, parts 2 and 3 (MacExpertEncoding, variant names, ligature names).
# Run: python3 test/tools/mutate.py test/tools/mutants-expert.py
M = [
 ('suffix small', 'src/encoding.zig', [('[_][]const u8{ "small", "oldstyle", "superior", "inferior" }', '[_][]const u8{ "oldstyle", "superior", "inferior" }')]),
 ('suffix oldstyle', 'src/encoding.zig', [('[_][]const u8{ "small", "oldstyle", "superior", "inferior" }', '[_][]const u8{ "small", "superior", "inferior" }')]),
 ('suffix superior', 'src/encoding.zig', [('[_][]const u8{ "small", "oldstyle", "superior", "inferior" }', '[_][]const u8{ "small", "oldstyle", "inferior" }')]),
 ('suffix inferior', 'src/encoding.zig', [('[_][]const u8{ "small", "oldstyle", "superior", "inferior" }', '[_][]const u8{ "small", "oldstyle", "superior" }')]),
 ('suffix whole name', 'src/encoding.zig', [('if (dot.len <= suffix.len or !std.mem.endsWith(u8, dot, suffix)) continue;', 'if (dot.len < suffix.len or !std.mem.endsWith(u8, dot, suffix)) continue;')]),
 ('suffix lower retry', 'src/encoding.zig', [("if (base[0] >= 'A' and base[0] <= 'Z') {", 'if (false) {')]),
 ('pua low', 'src/encoding.zig', [('if (u < 0xE000 or u > 0xF8FF) return u;\n    // Two', 'if (u > 0xF8FF) return u;\n    // Two')]),
 ('pua high', 'src/encoding.zig', [('if (u < 0xE000 or u > 0xF8FF) return u;\n    // Two', 'if (u < 0xE000) return u;\n    // Two')]),
 ('pua base check', 'src/encoding.zig', [('if (rawUnicodeOfName(base)) |u| if (u < 0xE000 or u > 0xF8FF) return u;', 'if (rawUnicodeOfName(base)) |u| return u;')]),
 ('lig no underscore', 'src/encoding.zig', [("if (std.mem.indexOfScalar(u8, stem, '_') == null) return null;", '')]),
# equivalent (lig empty part): an empty part has no value either way, so the guard was removed
#('lig empty part', 'src/encoding.zig', [('if (part.len == 0) return null;', '')]),
 ('lig buffer', 'src/encoding.zig', [('if (buf.len - len < 4) return null;', '')]),
 ('lig dot stem', 'src/encoding.zig', [("const stem = if (std.mem.indexOfScalar(u8, name, '.')) |d| (if (d > 0) name[0..d] else name) else name;\n    if (std.mem.indexOfScalar(u8, stem, '_')", "const stem = name;\n    if (std.mem.indexOfScalar(u8, stem, '_')")]),
 ('expert names', 'src/font.zig', [('if (!built_in and self.subtype != .type3) self.names[c] = expert_names[c];', '')]),
 ('expert unicode', 'src/encoding.zig', [('            const name = expert.names[code] orelse return 0;\n            return unicodeOfName(name) orelse 0;', '            return 0;')]),
 ('lig reset', 'src/font.zig', [('                        } else if (self.ligatures) |t| t[c] = "";', '                        }')]),
 ('lig first', 'src/font.zig', [('self.unicode[c] = first;', '_ = first;')]),
 ('lig used', 'src/font.zig', [('if (!found and !self.isComposite() and g.code < 256 and self.ligatures != null and self.ligatures.?[g.code].len > 0) {', 'if (false) {')]),
 ('tounicode over lig', 'src/font.zig', [('if (!found and !self.isComposite() and g.code < 256 and self.ligatures != null', 'if (!self.isComposite() and g.code < 256 and self.ligatures != null')]),
]
