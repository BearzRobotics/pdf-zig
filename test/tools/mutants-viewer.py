# Rules and safeguards of decision 0024, step B (viewer requests).
# Run: python3 test/tools/mutate.py test/tools/mutants-viewer.py
V = "src/viewer.zig"
L = "src/link.zig"
M = [
 ("copies low", V, [("if (n >= 1 and n <= 5)", "if (n >= 0 and n <= 5)")]),
 ("copies high", V, [("if (n >= 1 and n <= 5)", "if (n >= 1 and n <= 9)")]),
 ("range bound", V, [("last.integer > page_list.entries.len) continue;", "last.integer > page_list.entries.len + 1) continue;")]),
 ("range order", V, [("or last.integer < first.integer ", "or false ")]),
 ("range from one", V, [("@intCast(first.integer - 1), .last = @intCast(last.integer - 1)", "@intCast(first.integer), .last = @intCast(last.integer)")]),
 ("range type", V, [("if (first != .integer or last != .integer) continue;", "")]),
 ("range count", V, [("i < 2 * max_ranges", "i < 2000000")]),
 ("full screen only in mode", V, [("if (full and eql(u8, n, \"FullScreen\"))", "if (eql(u8, n, \"FullScreen\"))")]),
 ("attachments only in mode", V, [("if (full and eql(u8, n, \"UseAttachments\"))", "if (eql(u8, n, \"UseAttachments\"))")]),
 ("direction", V, [("if (std.mem.eql(u8, n, \"R2L\")) out.direction = .r2l;", "if (n.len > 100) out.direction = .r2l;")]),
 ("flag type", V, [("return if (v == .boolean) v.boolean else null;", "return if (v != .null) true else null;")]),
 ("duplex", V, [("if (std.mem.eql(u8, n, \"DuplexFlipShortEdge\")) out.duplex = .flip_short_edge;", "")]),
 ("print scaling", V, [("if (std.mem.eql(u8, n, \"None\")) out.print_scaling = .none;", "if (n.len > 100) out.print_scaling = .none;")]),
 ("goto action", L, [("if (std.mem.eql(u8, kind, \"GoTo\")) {\n                const dest", "if (kind.len > 100) {\n                const dest")]),
 ("destination dictionary", L, [("if (d.get(\"D\")) |_| if (outline.resolveDest(doc, page_list, o, 0, work)) |dest| return .{ .page = dest };", "")]),
 ("unresolved place", L, [("const dest = outline.resolveDest(doc, page_list, o, 0, work) orelse return .{ .unsupported = \"GoTo\" };", "const dest = outline.resolveDest(doc, page_list, o, 0, work) orelse return .{ .unsupported = \"\" };")]),
]
