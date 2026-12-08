# Safeguards of decision 0021, step A (shadings as triangles).
# Run: python3 test/tools/mutate.py test/tools/mutants-mesh.py
G = "src/mesh.zig"
I = "src/interp.zig"
M = [
 ("bits per coordinate", G, [("    if (!oneOf(m.bits_per_coordinate, &.{ 1, 2, 4, 8, 12, 16, 24, 32 })) return error.Bad;\n", "")]),
 ("bits per component", G, [("    if (!oneOf(m.bits_per_component, &.{ 1, 2, 4, 8, 12, 16 })) return error.Bad;\n", "")]),
 ("bits per flag", G, [("    if (m.type != 5 and !oneOf(m.bits_per_flag, &.{ 2, 4, 8 })) return error.Bad;\n", "")]),
 ("vertices per row", G, [("    if (m.type == 5 and m.vertices_per_row < 2) return error.Bad;\n", "")]),
 ("decode length", G, [("if (m.decode.len < 4 + 2 * n) return error.Bad;", "if (m.decode.len < 4) return error.Bad;")]),
 ("decode finite", G, [("    for (m.decode[0 .. 4 + 2 * n]) |d| if (!std.math.isFinite(d)) return error.Bad;\n", "")]),
 ("lattice row bound", G, [("    if (m.vertices_per_row > m.data.len) return error.Bad;\n", "")]),
 ("edge flag 3", G, [("                else => return,\n            };\n        }\n        try b.triangle", "                else => prev,\n            };\n        }\n        try b.triangle")]),
 ("vertex alignment", G, [("    const v = r.params(m, b) orelse return null;\n    r.byteAlign();\n", "    const v = r.params(m, b) orelse return null;\n")]),
 ("pattern space", G, [("    if (colorer.space == .pattern) return null;\n", "")]),
 ("indexed lookup", G, [("if (colorer.functions.len == 0 and colorer.space == .indexed) {", "if (colorer.functions.len == 99 and colorer.space == .indexed) {")]),
 ("work budget", G, [("        if (self.budget.work == 0) return error.Over;\n        self.budget.work -= 1;\n", "")]),
 ("triangle limit", G, [("        if (self.out.items.len >= self.limit) return error.Over;\n", "")]),
 ("finite point", G, [("for ([_]Node{ a, b, c }) |q| if (!std.math.isFinite(q.p.x) or !std.math.isFinite(q.p.y)) return;", "")]),
 ("triangles spent", G, [("        budget.triangles -= b.out.items.len;\n        return b.out.toOwnedSlice(gpa);\n    }\n    return error.TooBig;\n}\n\nfn vertex", "        return b.out.toOwnedSlice(gpa);\n    }\n    return error.TooBig;\n}\n\nfn vertex")]),
 ("function span", G, [("if (colorer.functions.len > 0) b.max_span = @abs(m.decode[5] - m.decode[4]) / 8;", "")]),
 ("colour test", G, [("var split = off(ab.rgb, a.rgb, b.rgb) or off(bc.rgb, b.rgb, c.rgb) or off(ca.rgb, c.rgb, a.rgb);", "var split = false;")]),
 ("shared side", G, [("const from = ring[(3 * flag + k) % 12];", "const from = ring[(3 + k) % 12];")]),
 ("shared colours", G, [("patch.c[1] = prev.c[(flag + 1) % 4];", "patch.c[1] = prev.c[flag];")]),
 ("empty domain", G, [("if (!(width > 0) or !(height > 0)) return error.Bad;", "if (!(width > -1e300) or !(height > -1e300)) return error.Bad;")]),
 ("domain without function", G, [("    if (colorer.functions.len == 0) return error.Bad;\n    for (d.domain)", "    for (d.domain)")]),
 ("functions unread", I, [("            if (fobj != null and funcs.items.len == 0) return null;\n", "")]),
 ("mesh bytes charged", I, [("            self.content_bytes += data.len;\n            var decode", "            var decode")]),
]
