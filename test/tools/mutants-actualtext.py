# Rules and safeguards of decision 0023, replacement text.
# Run: python3 test/tools/mutate.py test/tools/mutants-actualtext.py
P = "src/interp.zig"
T = "src/text.zig"
M = [
 ("outermost wins", P, [("if (self.actual == null) try self.replacementText(pr);", "try self.replacementText(pr);")]),
 ("ends with its section", P, [("if (self.actual) |x| if (x.level == self.mc_stack.items.len) {", "if (self.actual) |x| if (x.level <= 9999) {")]),
 ("longest one", P, [("if (value != .string or value.string.len > max_actual_text) return;", "if (value != .string) return;")]),
 ("hidden glyphs wait", P, [("if (self.hidden_depth > 0) return;\n        for (glyphs) |*g| {", "for (glyphs) |*g| {")]),
 ("page allowance", P, [("if (!actual.placed and actual.text.len > max_actual_bytes -| self.r.produced.actual) return;", "")]),
 ("said once", P, [("actual.placed = true;", "")]),
 ("not unmapped", P, [("if (g.text.len == 0 and g.replacement == .none) {", "if (g.text.len == 0) {")]),
 ("empty ends growth", T, [("items.items[items.items.len - 1].grows = false;", "{}")]),
 ("same line only", T, [(" or @abs(into.y - this.y) > into.size / 2) return;", ") return;")]),
 ("only a replacement grows", T, [("if (!into.grows or into.angle", "if (into.angle")]),
 ("box grows", T, [("into.box = .{ .x0 = @min(into.box.x0, this.box.x0),", "_ = .{ .x0 = @min(into.box.x0, this.box.x0),")]),
]
