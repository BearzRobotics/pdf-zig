# Rules and safeguards of decision 0026, step A (reading actions).
# The early return when decoding a script runs out of memory has no mutant: the document
# records the failure and every public call checks it, so no test can tell.
# Run: python3 test/tools/mutate.py test/tools/mutants-actions.py
A = "src/action.zig"
M = [
 ("budget of actions", A, [("self.actions_left == 0) return;", "self.actions_left == 99999999) return;")]),
 ("length of a chain", A, [("left.* == 0 or self", "left.* == 99999999 or self"), ("left.* -= 1;", "left.* -|= 1;")]),
 ("loop ends", A, [("if (n == num) return;", "if (n == num and n == 0) return;")]),
 ("script budget", A, [("if (raw.len > self.script_left) return \"\";", "if (raw.len > self.script_left + 99999) return \"\";")]),
 ("script budget spent", A, [("self.script_left -|= out.len;", "self.script_left -|= out.len / 99999;")]),
 ("scripts shared", A, [("if (num != 0) try self.scripts.put(self.a, num, out);", "if (num == 99999) try self.scripts.put(self.a, num, out);")]),
 ("name tree loop", A, [("(try seen.getOrPut(self.a, kid.ref.num)).found_existing) continue;", "(try seen.getOrPut(self.a, kid.ref.num)).found_existing and depth > 99) continue;")]),
 ("only scripts listed", A, [("\"S\") orelse continue, \"JavaScript\")) continue;", "\"S\") orelse continue, \"JavaScript\") and depth > 99) continue;")]),
 ("nearest AA wins", A, [("if (given.contains(key[1])) continue;", "if (given.contains(key[1]) and depth > 99) continue;")]),
 ("fields above", A, [("node = self.doc.getDict(node, \"Parent\") orelse break;", "node = self.doc.getDict(node, \"NoParent\") orelse break;")]),
 ("page triggers", A, [(".{ \"O\", .page_open }, .{ \"C\", .page_close }", ".{ \"O\", .page_open }, .{ \"C\", .calculate }")]),
 ("URI printable", A, [("if (v != .string or !link.printable(v.string))", "if (v != .string)")]),
 ("layer state needed", A, [("} else if (item == .ref) if (op) |current| try", "} else if (item == .ref) if (@as(?LayerChange.Op, op orelse .on)) |current| try")]),
 ("subject must be a dictionary", A, [("} else if (v == .dict and o == .ref)", "} else if (o == .ref)")]),
]
