# Rules of decision 0030 (tagged structure and reading order).
# Run: python3 test/tools/mutate.py test/tools/mutants-structure.py
I = "src/interp.zig"
M = [
 ("MCID read", I, [('self.doc().getInt(d, "MCID")', 'self.doc().getInt(d, "MCIX")')]),
 ("innermost sequence", I, [("if (marked.mcid < 0 and self.mc_stack.items[level].mcid >= 0) marked", "if (self.mc_stack.items[level].mcid >= 0) marked")]),
 ("artifact tag", I, [('.artifact = op.operands.len >= 1 and std.mem.eql(u8, op.operands[0].asName() orelse "", "Artifact"),', ".artifact = false,")]),
 ("artifact property list", I, [('.owner = self.owner, .artifact = op.operands.len >= 1 and std.mem.eql(u8, op.operands[0].asName() orelse "", "Artifact") });', ".owner = self.owner, .artifact = false });")]),
 ("owner of a form", I, [("self.owner = num_id;", "self.owner = 0;")]),
 ("owner of a sequence", I, [(".owner = self.owner, .artifact = op.operands.len", ".owner = 0, .artifact = op.operands.len")]),
]
