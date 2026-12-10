# Rules and safeguards of decision 0025, step C (generation numbers).
# Run: python3 test/tools/mutate.py test/tools/mutants-generation.py
D = "src/document.zig"
M = [
 ("generation checked", D, [("if (!self.generationMatches(cur.ref)) return .null;", "")]),
 ("repaired exempt", D, [("if (self.repaired) return true;\n        return switch", "return switch")]),
 ("compressed generation", D, [(".compressed => r.gen == 0,", ".compressed => true,")]),
]
