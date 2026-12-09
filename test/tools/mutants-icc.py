# Safeguards and rules of decision 0022, step A (ICC and calibrated colour).
# Run: python3 test/tools/mutate.py test/tools/mutants-icc.py
I = "src/icc.zig"
C = "src/color.zig"
P = "src/interp.zig"
M = [
 ("slice bound", I, [("if (offset > self.d.len or len > self.d.len - offset) return error.BadProfile;", "")]),
 ("signature", I, [("if (!b.is(36, \"acsp\")) return error.BadProfile;", "")]),
 ("tag count", I, [("if (count > max_tags) return error.BadProfile;", "")]),
 ("curve length", I, [("if (n > b.d.len / 2) return error.BadProfile;", "")]),
 ("para kind", I, [("if (kind > 4) return error.BadProfile;", "")]),
 ("grid points", I, [("if (g < 2) return error.BadProfile;", "")]),
 ("mft channels", I, [("    if (try b.int(u8, 8) != n or try b.int(u8, 9) != 3) return error.BadProfile;\n    // An 8-bit XYZ", "    // An 8-bit XYZ")]),
 ("mft1 xyz", I, [("if (!wide and !lab) return error.BadProfile;", "")]),
 ("mft entries", I, [("if (in_entries < 2 or out_entries < 2) return error.BadProfile;", "")]),
 ("mab precision", I, [("if (precision != 1 and precision != 2) return error.BadProfile;", "")]),
 ("mab needs grid", I, [("    } else if (n != 3) {", "    } else if (n == 99) {")]),
 ("legacy lab", I, [(".{ .encoding = if (!lab) .xyz else if (wide) .lab_legacy else .lab }", ".{ .encoding = if (!lab) .xyz else .lab }")]),
 ("intent table", I, [(".relative, .absolute => 1,", ".relative, .absolute => 0,")]),
 ("curve clamp", I, [("return unit(switch (c.kind) {", "return (switch (c.kind) {")]),
 ("channel check", C, [("if (read.data.channels() != n) break :profile;", "")]),
 ("alternate size", C, [("if (space != .pattern and space.components() == n) fallback.* = space;", "fallback.* = space;")]),
 ("range", C, [("in[i] = if (width > 0) (at(c, i) - lo) / width else 0;", "in[i] = if (width > 0) at(c, i) + 0 * lo else 0;")]),
 ("initial in range", C, [("if (i < 4) x.* = @max(c.range[2 * i], @min(0, c.range[2 * i + 1]));", "if (i < 4) x.* = 0 * c.range[0];")]),
 ("indexed range", C, [("for (0..@min(n, 4)) |k| comp[k] = range[2 * k] + comp[k] * (range[2 * k + 1] - range[2 * k]);", "_ = range;")]),
 ("gamma positive", C, [("return if (v > 0 and std.math.isFinite(v)) v else otherwise;", "return v;")]),
 ("lacks profile", C, [(".icc => |c| c.profile == null,", ".icc => false,")]),
 ("intent applied", P, [("        return space.withIntent(self.gs.intent);", "        return space;")]),
 ("ri recolours", P, [("if (cs.paint == .color) cs.paint = .{ .color = cs.space.toRgb(cs.comps[0..cs.space.components()]) };", "")]),
 ("image intent", P, [("if (doc_.getName(st.dict, \"Intent\")) |name| space = space.withIntent(.fromName(name));", "")]),
 ("cache key", "src/image.zig", [("if (slot != null and slot.?.* != null and slot.?.*.?.key == key) {", "if (slot != null and slot.?.* != null) {")]),
 ("not absolute", I, [("if (black > 0 and intent != .absolute) {", "if (black > 0) {")]),
 ("pale black", I, [("black.* = if (y > 0 and y < labToXyz(50, 0, 0)[1]) y else 0;", "black.* = if (y > 0) y else 0;")]),
 ("compensation", I, [("if (black > 0 and intent != .absolute) {", "if (black > 2 and intent != .absolute) {")]),
 ("printers only", I, [("if (data == .cmyk and b.is(12, \"prtr\"))", "if (data == .cmyk)")]),
 ("version 4 black", I, [("if (version4 and i != 1 and pipeline.* == .table) {", "if (version4 and i == 9) {")]),
 ("reverse channels", I, [("if (!t.is(0, \"mBA \") or try t.int(u8, 8) != 3 or try t.int(u8, 9) != 4) return error.BadProfile;", "")]),
]
