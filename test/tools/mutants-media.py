# Rules and bounds of decision 0027, step A (listing a page's media).
# Run: python3 test/tools/mutate.py test/tools/mutants-media.py
F = "src/media.zig"
M = [
 ("repeats dropped", F, [("for (self.items.items) |have| if (same(have, item)) return;", "for (self.items.items) |have| if (same(have, item) and item.stream != null) return;")]),
 ("renditions walked once", F, [("try self.renditions.append(self.a, o.ref.num);", "")]),
 ("data in another file", F, [('if (s.dict.get("F")) |outside|', 'if (s.dict.get("FF")) |outside|')]),
 ("selector", F, [('std.mem.eql(u8, kind, "SR")', 'std.mem.eql(u8, kind, "XX")')]),
 ("section", F, [('std.mem.eql(u8, kind, "MCS")', 'std.mem.eql(u8, kind, "XX")')]),
 ("next actions", F, [('if (d.get("Next")) |next| try self.actions(next, depth + 1);', "")]),
 ("additional actions", F, [("for (aa.entries) |e| try l.actions(e.value, 0);", "for (aa.entries[0..0]) |e| try l.actions(e.value, 0);")]),
 ("3D reference", F, [('if (v == .dict) v = self.doc.get(v.dict, "3DD")', 'if (v == .boolean) v = self.doc.get(annot, "3DD")')]),
 ("3D view", F, [("""std.mem.eql(u8, n, "L")) break""", """std.mem.eql(u8, n, "XL")) break""")]),
 ("movie rotation", F, [("@mod(r, 360)", "@mod(r, 180)")]),
 ("volume clamp", F, [('self.number(start, "Volume", 1), -1, 1)', 'self.number(start, "Volume", 1), -4, 4)')]),
 ("extract limit", F, [("data.len > max_bytes) return", "data.len > max_bytes and max_bytes == 0) return")]),
]
