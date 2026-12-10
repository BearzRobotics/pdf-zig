# Rules and safeguards of decision 0026, step E (writing what scripts changed).
# Run: python3 test/tools/mutate.py test/tools/mutants-apply.py -- -Djs=true
A = "src/js/apply.zig"
F = "src/form.zig"
M = [
 ("shown differs from value", F, [("const drawn = if (shown) |s| if (field.password)", "const drawn = if (shown) |s| if (field.password or s.len > 0)")]),
 ("password not formatted", F, [("const drawn = if (shown) |s| if (field.password) text else", "const drawn = if (shown) |s| if (field.password and field.multiline) text else")]),
 ("read only written", A, [("f.read_only = false;", "f.read_only = f.read_only and true;")]),
 ("later value wins", A, [("s.formatted = c.formatted;\n", "if (s.formatted == null) s.formatted = c.formatted;\n")]),
 ("unwritten counted", A, [("error.NoAppearanceState, error.DirectObject => unwritten += 1,", "error.NoAppearanceState, error.DirectObject => unwritten += 0,")]),
 ("flags", A, [("if (s.read_only != null or s.required != null) try setFlags", "if (s.read_only != null and s.required == null) try setFlags")]),
 ("display", A, [(".hidden => .{ 2, 32 },", ".hidden => .{ 32, 2 },")]),
]
