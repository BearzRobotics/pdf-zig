# Safeguards of decision 0013 (colour inside d1 glyphs and uncoloured patterns).
# Run: python3 test/tools/mutate.py test/tools/mutants-uncoloured.py
M = [
 ("lock skips ops", "src/interp.zig", [("if (self.colors_locked) switch (which) {", "if (false) switch (which) {")]),
 ("lock rg", "src/interp.zig", [(".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,", ".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .K, .k, .ri, .sh => return,")]),
 ("lock sh", "src/interp.zig", [(".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,", ".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri => return,")]),
 ("lock stroke space", "src/interp.zig", [(".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,", ".cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,")]),
 ("lock scn", "src/interp.zig", [(".CS, .cs, .SC, .SCN, .sc, .scn, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,", ".CS, .cs, .SC, .SCN, .sc, .G, .g, .RG, .rg, .K, .k, .ri, .sh => return,")]),
 ("d1 locks", "src/interp.zig", [("            .d1 => if (self.in_glyph) {\n                self.colors_locked = true;\n            },", "            .d1 => {},")]),
 ("d1 only in glyph", "src/interp.zig", [(".d1 => if (self.in_glyph) {", ".d1 => if (true) {")]),
 ("glyph restores", "src/interp.zig", [("                self.colors_locked = saved_locked;\n", "                _ = saved_locked;\n")]),
 ("glyph in_glyph restore", "src/interp.zig", [("                self.in_glyph = saved_in_glyph;\n", "                _ = saved_in_glyph;\n")]),
 ("glyph unlocks", "src/interp.zig", [("            self.in_glyph = true;\n", "            self.in_glyph = true;\n            self.colors_locked = false;\n")]),
 ("image lock", "src/interp.zig", [("if (self.colors_locked and !is_mask) return;", "if (self.colors_locked) return;")]),
 ("image lock off", "src/interp.zig", [("if (self.colors_locked and !is_mask) return;", "")]),
 ("pattern paint type", "src/interp.zig", [("sub.colors_locked = (doc_.getInt(pd, \"PaintType\") orelse 1) == 2;", "sub.colors_locked = false;")]),
 ("pattern paint type all", "src/interp.zig", [("sub.colors_locked = (doc_.getInt(pd, \"PaintType\") orelse 1) == 2;", "sub.colors_locked = true;")]),
 ("pattern default", "src/interp.zig", [("(doc_.getInt(pd, \"PaintType\") orelse 1) == 2;", "(doc_.getInt(pd, \"PaintType\") orelse 2) == 2;")]),
]
