# Safeguards of decision 0017, step B, the core half (adding to the Document Security Store).
# Run: python3 test/tools/mutate.py test/tools/mutants-dss-add.py
D = "src/dss.zig"
M = [
 ("empty item", D, [("if (item.len == 0 or item.len > max_item_bytes) return error.TooLarge;", "if (item.len > max_item_bytes) return error.TooLarge;")]),
 ("item size", D, [("if (item.len == 0 or item.len > max_item_bytes) return error.TooLarge;", "if (item.len == 0) return error.TooLarge;")]),
 ("total", D, [("                if (total > max_total_bytes) return error.TooLarge;\n", "")]),
 ("total counts store", D, [("    for (have) |list| for (list) |item| {\n        total += item.len;\n    };\n", "")]),
 ("array limit", D, [("    if (out.items.len > max_items) return error.TooLarge;\n    if (num) |n| {", "    if (num) |n| {")]),
 ("dedupe store", D, [("if (std.mem.eql(u8, old, item)) break :ref .{ .ref = upd.refTo(num) };", "if (std.mem.eql(u8, old, item) and false) break :ref .{ .ref = upd.refTo(num) };")]),
 ("dedupe addition", D, [("if (std.mem.eql(u8, earlier, item)) break :ref made;", "if (std.mem.eql(u8, earlier, item) and false) break :ref made;")]),
 ("dedupe refs", D, [("if (item == .ref and item.ref.num == ref.ref.num) break true;", "if (item == .ref and item.ref.num == ref.ref.num and false) break true;")]),
 ("keep what is there", D, [("    try out.appendSlice(a, items);\n    for (refs) |ref| {", "    for (refs) |ref| {")]),
 ("array indirect", D, [("items = upd.get(v.ref.num).asArray() orelse return error.DamagedStore;", "items = upd.get(v.ref.num).asArray() orelse &.{};")]),
 ("array direct", D, [("} else items = v.asArray() orelse return error.DamagedStore;", "} else items = v.asArray() orelse &.{};")]),
 ("slot indirect", D, [("return .{ .num = v.ref.num, .dict = upd.get(v.ref.num).asDict() orelse return error.DamagedStore };", "return .{ .num = v.ref.num, .dict = upd.get(v.ref.num).asDict() orelse .{} };")]),
 ("slot direct", D, [("return .{ .num = null, .dict = v.asDict() orelse return error.DamagedStore };", "return .{ .num = null, .dict = v.asDict() orelse .{} };")]),
 ("null store", D, [("    if (v == .null) return .{ .num = null, .dict = .{} };\n", "")]),
 ("nothing to add", D, [("    if (upd.changed.count() == 0 and addition.vri_for == null) return upd.write(gpa, w);\n", "")]),
 ("vri case", D, [("std.fmt.bytesToHex(digest, .upper);\n        const all", "std.fmt.bytesToHex(digest, .lower);\n        const all")]),
 ("vri hash", D, [("std.crypto.hash.Sha1.hash(contents, &digest, .{});\n        const key", "std.crypto.hash.Sha1.hash(contents[1..], &digest, .{});\n        const key")]),
 ("vri merge", D, [("appendRefs(&upd, entry.dict.get(name), named[kind].items)", "appendRefs(&upd, null, named[kind].items)")]),
 ("vri table kept", D, [("const listed = try place(&upd, .{ .num = all.num, .dict = try write.dictWith(a, all.dict, &key, placed) });", "const listed = try place(&upd, .{ .num = all.num, .dict = try write.dictWith(a, .{}, &key, placed) });")]),
 ("store kept", D, [("    var dict = dss.dict;\n", "    var dict: Dict = .{};\n")]),
 ("catalog set", D, [("    if (dss.num == null) try upd.set(catalog_num", "    if (dss.num != null) try upd.set(catalog_num")]),
]
