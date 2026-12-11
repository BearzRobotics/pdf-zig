# Rules and bounds of decision 0027, step B (transitions, thumbnails, article
# threads, portfolios).
# Run: python3 test/tools/mutate.py test/tools/mutants-small.py
P = "src/pages.zig"
I = "src/image.zig"
T = "src/thread.zig"
F = "src/portfolio.zig"
M = [
 ("negative display time", P, [("if (v >= 0 and std.math.isFinite(v)) out.display_time = v;", "out.display_time = v;")]),
 ("direction of 45", P, [("if (n == @as(f64, @floatFromInt(a))) {", "if (n >= @as(f64, @floatFromInt(a))) {")]),
 ("no direction", P, [("t.direction = null;", "t.direction = 0;")]),
 ("thumbnail space", I, [('const cs = d.get("ColorSpace") orelse return null;', 'const cs = d.get("CS") orelse return null;')]),
 ("ring ends", T, [("if ((try seen.getOrPut(a, at.ref.num)).found_existing) break;", "_ = try seen.getOrPut(a, at.ref.num);")]),
 ("bead's page", T, [("numbers.get(p.ref.num)", "numbers.get(p.ref.num -| 1)")]),
 ("columns ordered", F, [("return a < b;", "return a > b;")]),
 ("unknown column", F, [("} else continue;", "} else .text;")]),
 ("hidden column", F, [('self.flag(d, "V", true)', 'self.flag(d, "VV", true)')]),
 ("descending", F, [(".ascending = flag_at != .boolean or flag_at.boolean", ".ascending = flag_at != .boolean or flag_at.boolean or true")]),
 ("prefix", F, [("if (prefix.len == 0) body else", "if (prefix.len >= 0) body else")]),
]
