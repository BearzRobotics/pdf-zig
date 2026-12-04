# Safeguards of decision 0015 (the margin of field text inside the border).
# Run: python3 test/tools/mutate.py test/tools/mutants-text-margin.py
F = "src/form.zig"
M = [
 ("inset needs a border", F, [("const inset: f64 = if (style.border != null and style.border_width > 0) style.border_width else 0;", "const inset: f64 = if (style.border_width > 0) style.border_width else 0;")]),
 ("pad", F, [("const pad = 2.0 + inset;", "const pad = 2.0;")]),
 ("pad double", F, [("const pad = 2.0 + inset;", "const pad = 2.0 + 2 * inset;")]),
 ("clip inset", F, [(".{ @max(inset, 1), @max(inset, 1), w - 2 * @max(inset, 1), h - 2 * @max(inset, 1), da.color_ops", ".{ 1, 1, w - 2, h - 2, da.color_ops")]),
 ("clip minimum", F, [(".{ @max(inset, 1), @max(inset, 1), w - 2 * @max(inset, 1), h - 2 * @max(inset, 1), da.color_ops", ".{ inset, inset, w - 2 * inset, h - 2 * inset, da.color_ops")]),
 ("multiline top", F, [("var y: f64 = if (multiline) h - 2.0 - size else", "var y: f64 = if (multiline) h - pad - size else")]),
 ("right margin", F, [("            2 => @max(pad, w - pad - lw),", "            2 => @max(pad, w - 2 - lw),")]),
 ("left margin", F, [("            1 => @max(pad, (w - lw) / 2),", "            1 => @max(2, (w - lw) / 2),")]),
 ("wrap width", F, [("try wrapLine(a, &lines, para, w - 2 * pad, size);", "try wrapLine(a, &lines, para, w - 4, size);")]),
]
