# Rules and safeguards of decision 0025, step B (annotations).
# Run: python3 test/tools/mutate.py test/tools/mutants-annot-edit.py
N = "src/annot.zig"
P = "src/appearance.zig"
M = [
 ("shape border width unit", N, [("const width = try checkedWidth(style.width) / page.user_unit;\n    const a = upd.allocator();\n    const r = try userRect", "const width = 1.0;\n    _ = checkedWidth;\n    const a = upd.allocator();\n    const r = try userRect")]),
 ("width bound", N, [("if (!(width >= 0 and width <= 1000)) return error.BadGeometry;", "if (!(width >= -1000)) return error.BadGeometry;")]),
 ("empty rect", N, [("if (!(out[2] > out[0] and out[3] > out[1])) return error.BadGeometry;", "")]),
 ("rect usable", N, [("if (!usable(&.{ r.x0, r.y0, r.x1, r.y1 })) return error.BadGeometry;\n    const inv", "const inv")]),
 ("line usable", N, [("if (!usable(&.{ from.x, from.y, to.x, to.y })) return error.BadGeometry;", "")]),
 ("line pad", N, [("const pad = width + if (arrows) appearance.arrowLength(width) else 1 / page.user_unit;", "const pad: f64 = if (arrows) 0 else width;")]),
 ("uri empty", N, [("if (uri.len == 0) return error.BadGeometry;", "")]),
 ("uri characters", N, [("for (uri) |c| if (c <= 0x20 or c >= 0x7f) return error.BadGeometry;", "")]),
 ("link page zero", N, [("if (p.num == 0) return error.DirectPage;", "")]),
 ("stamp redrawn", N, [("break :blk try stampAppearance(a, .{ r.x0, r.y0, r.x1, r.y1 }, stamp, c);", "if (c[0] < -1) break :blk try stampAppearance(a, .{ r.x0, r.y0, r.x1, r.y1 }, stamp, c);\n        return d;")]),
 ("color kept", N, [("d = try write.dictWith(a, d, \"C\", try write.numbers(a, &c));", "_ = a;\n    _ = c;")]),
 ("border replaces", N, [("d = try write.dictWith(a, d, \"BS\", try borderStyle(a, w));", "_ = w;")]),
 ("redraw", N, [("var out = try write.dictWithout(a, d, \"AS\");\n    out = try write.dictWith(a, out, \"AP\"", "var out = try write.dictWithout(a, d, \"AS\");\n    if (false) out = try write.dictWith(a, out, \"AP\"")]),
 ("move points", N, [("for ([_][]const u8{ \"L\", \"Vertices\", \"QuadPoints\", \"CL\" }) |key| {", "for ([_][]const u8{\"CL\"}) |key| {")]),
 ("move ink", N, [("d = try write.dictWith(a, d, \"InkList\", .{ .array = out });", "if (out.len > 1000000) d = try write.dictWith(a, d, \"InkList\", .{ .array = out });")]),
 ("move scale", N, [("n.* = to + if (span > 0) (old - from) / span * size else size / 2;", "n.* = to + if (span > 0) (old - from) else size / 2;")]),
 ("replies", N, [("for (these.items) |reply| try gone.put(a, reply, {});", "if (these.items.len > 100000) try gone.put(a, 0, {});")]),
 ("popup of reply", N, [("if (named == .ref) try popups.put(a, named.ref.num, {});", "if (named == .ref and g == num) try popups.put(a, named.ref.num, {});")]),
 ("popup by parent", N, [("(parent != null and gone.contains(parent.?))", "(parent != null and parent.? == num)")]),
 ("popup needs subtype", N, [("if (!std.mem.eql(u8, subtype, \"Popup\")) return null;", "if (subtype.len > 100) return null;")]),
 ("arrow head", P, [("if (!closed and !std.mem.eql(u8, name.name, \"OpenArrow\")) return;", "if (!closed) return;")]),
 ("arrows drawn", P, [("try arrowHead(a, doc, &out, ends[1], .{ l[2], l[3] }, .{ l[0], l[1] }, width, fill != null);", "")]),
]
