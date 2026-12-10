# Rules and safeguards of decision 0025, step A (bookmarks).
# Run: python3 test/tools/mutate.py test/tools/mutants-outline-edit.py
O = "src/outline.zig"
M = [
 ("unlink first", O, [("if (prev == null) parent = if (next) |n| try write.dictWith(a, parent, \"First\", .{ .ref = n }) else try write.dictWithout(a, parent, \"First\");", "")]),
 ("unlink last", O, [("if (next == null) parent = if (prev) |p| try write.dictWith(a, parent, \"Last\", .{ .ref = p }) else try write.dictWithout(a, parent, \"Last\");", "")]),
 ("unlink prev link", O, [("try upd.set(p.num, .{ .dict = if (next) |n| try write.dictWith(a, pd, \"Next\", .{ .ref = n }) else try write.dictWithout(a, pd, \"Next\") });", "_ = pd;")]),
 ("unlink next link", O, [("try upd.set(n.num, .{ .dict = if (prev) |p| try write.dictWith(a, nd, \"Prev\", .{ .ref = p }) else try write.dictWithout(a, nd, \"Prev\") });", "_ = nd;")]),
 ("link parent", O, [("id = try write.dictWith(a, id, \"Parent\", .{ .ref = parent });", "")]),
 ("link prev entry", O, [("id = if (prev) |p| try write.dictWith(a, id, \"Prev\", .{ .ref = p }) else try write.dictWithout(a, id, \"Prev\");", "")]),
 ("link next entry", O, [("id = if (next) |n| try write.dictWith(a, id, \"Next\", .{ .ref = n }) else try write.dictWithout(a, id, \"Next\");", "")]),
 ("link before", O, [("if (before) |b| if (c.num == b) {\n            next = c;", "if (before) |b| if (c.num == b + 1000000) {\n            next = c;")]),
 ("link first", O, [("if (prev == null) pd = try write.dictWith(a, pd, \"First\", .{ .ref = item });", "")]),
 ("link last", O, [("if (next == null) pd = try write.dictWith(a, pd, \"Last\", .{ .ref = item });", "")]),
 ("link neighbour next", O, [("try upd.set(p.num, .{ .dict = try write.dictWith(a, pdict, \"Next\", .{ .ref = item }) });", "_ = pdict;")]),
 ("link neighbour prev", O, [("try upd.set(n.num, .{ .dict = try write.dictWith(a, ndict, \"Prev\", .{ .ref = item }) });", "_ = ndict;")]),
 ("move into itself", O, [("if (pn == num) return error.WouldLoop;", "")]),
 ("move below itself", O, [("if (try locate(upd, at.item, pn, 0, &s3) != null) return error.WouldLoop;", "")]),
 ("move before itself", O, [("if (b == num) return error.NoSuchItem;", "")]),
 ("move before check", O, [("if (!found) return error.NoSuchItem;\n    }\n    try unlink", "}\n    try unlink")]),
 ("move old count", O, [("try recountChain(upd, outlines, at.parent);\n    try recountChain(upd, outlines, target);", "try recountChain(upd, outlines, target);")]),
 ("move new count", O, [("try recountChain(upd, outlines, at.parent);\n    try recountChain(upd, outlines, target);", "try recountChain(upd, outlines, at.parent);")]),
 ("count ancestors", O, [("while (child.num != outlines.num and levels < max_depth) : (levels += 1) {\n        var walked", "while (false) : (levels += 1) {\n        var walked")]),
 ("rename title", O, [("try upd.set(num, .{ .dict = try write.dictWith(a, d, \"Title\", .{ .string = try write.textString(a, title) }) });", "_ = d;\n    _ = title;")]),
 ("rename found", O, [("const at = try locate(upd, outlines, num, 0, &seen) orelse return error.NoSuchItem;\n    const d = upd.get(at.item.num)", "const at = Location{ .parent = outlines, .prev = null, .item = .{ .num = num, .gen = 0 }, .next = null };\n    const d = upd.get(at.item.num)")]),
 ("add under parent", O, [("try link(upd, at.item, item, null);\n    try recountChain(upd, outlines, at.item);", "try recountChain(upd, outlines, at.item);")]),
 ("add under count", O, [("try link(upd, at.item, item, null);\n    try recountChain(upd, outlines, at.item);", "try link(upd, at.item, item, null);")]),
 ("add under parent null", O, [("const pn = parent orelse return add(upd, page_num, title, top);", "const pn = parent orelse return error.NoSuchItem;")]),
]
