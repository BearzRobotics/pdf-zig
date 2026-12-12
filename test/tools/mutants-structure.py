# Rules of decision 0030 (tagged structure and reading order).
# Run: python3 test/tools/mutate.py test/tools/mutants-structure.py
I = "src/interp.zig"
S = "src/structure.zig"
M = [
 ("MCID read", I, [('self.doc().getInt(d, "MCID")', 'self.doc().getInt(d, "MCIX")')]),
 ("innermost sequence", I, [("if (marked.mcid < 0 and self.mc_stack.items[level].mcid >= 0) marked", "if (self.mc_stack.items[level].mcid >= 0) marked")]),
 ("artifact tag", I, [('.artifact = op.operands.len >= 1 and std.mem.eql(u8, op.operands[0].asName() orelse "", "Artifact"),', ".artifact = false,")]),
 ("artifact property list", I, [('.owner = self.owner, .artifact = op.operands.len >= 1 and std.mem.eql(u8, op.operands[0].asName() orelse "", "Artifact") });', ".owner = self.owner, .artifact = false });")]),
 ("owner of a form", I, [("self.owner = num_id;", "self.owner = 0;")]),
 ("owner of a sequence", I, [(".owner = self.owner, .artifact = op.operands.len", ".owner = 0, .artifact = op.operands.len")]),
 ("a type is needed", S, [('if (name(st, d, "S").len == 0) return;', "")]),
 ("page inherited", S, [(".page = pageOf(st, d.get(\"Pg\")) orelse parent.page,\n        .parent = parent,", ".page = pageOf(st, d.get(\"Pg\")),\n        .parent = parent,")]),
 ("stream of a reference", S, [(".stream = if (stm) |s| (if (s == .ref) s.ref.num else 0) else 0,", ".stream = 0 * (if (stm) |s| (if (s == .ref) s.ref.num else 0) else 0),")]),
 ("classes", S, [('if (st.class_map) |map| if (d.get("C")) |c| {', 'if (st.class_map) |map| if (d.get("Cx")) |c| {')]),
 ("suspects", S, [('flag(doc, i, "Suspects")', 'flag(doc, i, "Suspect")')]),
 ("depth limit", S, [("if (depth >= max_depth or st.count >= max_elements) {", "if (st.count >= max_elements) {")]),
 ("role steps", S, [("while (steps < max_role_steps and !isStandard(at))", "while (steps < 1 and !isStandard(at))")]),
 ("page of content", S, [("if (c.page == null or c.page.? != self.page) continue;\n                for (runsOf(self.runs, c.stream, c.mcid)) |command| {\n                    const gop = try self.given.getOrPut(self.a, command);\n                    if (gop.found_existing) continue;", "if (c.page == null) continue;\n                for (runsOf(self.runs, c.stream, c.mcid)) |command| {\n                    const gop = try self.given.getOrPut(self.a, command);\n                    if (gop.found_existing) continue;")]),
 ("artifacts left out", S, [("if (t.artifact or !hasText(t)) continue;", "if (!hasText(t)) continue;")]),
 ("owner in the key", S, [("const key = @as(u64, owner) << 32 | mcid;", "const key = @as(u64, owner * 0) << 32 | mcid;")]),
 ("replacement text", S, [("if (e.actual_text.len > 0 and self.touches(e, 0)) {", "if (false and e.actual_text.len > 0 and self.touches(e, 0)) {")]),
 ("alternate text", S, [("if (e.alt.len > 0 and self.out.items.len == before", "if (false and e.alt.len > 0 and self.out.items.len == before")]),
 ("cell tab", S, [('cell_a.?.parent == cell_b.?.parent) return "\\t";', 'cell_a.?.parent == cell_b.?.parent) return "\\n";')]),
 ("run together", S, [("if (@abs(o[1] - pe[1]) < 0.3 * size and @abs(o[0] - pe[0]) < 0.2 * size) return \"\";", "if (@abs(o[1] - pe[1]) < 0.3 * size and @abs(o[0] - pe[0]) < 0.2 * size and false) return \"\";")]),
 ("space between runs", S, [("    return \" \";\n}", "    return \"\";\n}")]),
 ("block break", S, [("        return \"\\n\";\n    }\n    // The same block", "        return \" \";\n    }\n    // The same block")]),
]
