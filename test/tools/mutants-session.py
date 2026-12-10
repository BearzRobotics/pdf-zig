# Rules and safeguards of decision 0026, step D (the scripting session).
# The timer of id 0 has no mutant: passing it on only ends a permission that the session
# has ended already.
# Run: python3 test/tools/mutate.py test/tools/mutants-session.py -- -Djs=true
S = "src/js/session.zig"
M = [
 ("data budget for shared scripts", S, [("if (s.len > max_data_bytes -| out.written().len) return error.TooLarge;", "if (s.len > max_data_bytes -| out.written().len / 99999) return error.TooLarge;"), ("if (out.written().len > max_data_bytes) return error.TooLarge;\n    }\n\n    fn writeColor", "if (out.written().len > max_data_bytes * 99) return error.TooLarge;\n    }\n\n    fn writeColor")]),
 ("output budget", S, [("if (self.output > max_output_bytes) self.truncated = true;", "if (self.output > max_output_bytes * 99) self.truncated = true;")]),
 ("budget starts afresh", S, [("self.output = 0;\n        self.truncated = false;", "self.truncated = false;")]),
 ("activation ends", S, [("if (self.activated) try self.engine.dispatch", "if (self.activated and self.truncated) try self.engine.dispatch")]),
 ("calculation order", S, [("if (item == .ref) try j.write(id(&buf, item.ref.num));", "if (item == .name) try j.write(id(&buf, 0));")]),
 ("field apart from widgets", S, [("if (!merged and f.num != 0)", "if (!merged and f.num == 99999)")]),
 ("confirm answered no", S, [("if (self.dialogs.confirm) |f| f(self.dialogs.ptr, message) else false;", "if (self.dialogs.confirm) |f| f(self.dialogs.ptr, message) else true;")]),
 ("alert given to the caller", S, [("if (self.dialogs.alert) |f| f(self.dialogs.ptr, message) else try", "if (self.dialogs.alert) |_| {} else try")]),
 ("document scripts", S, [("for (try reader.documentScripts()) |s| try add(", "for ((try reader.documentScripts())[0..0]) |s| try add(")]),
 ("page scripts", S, [("slot.* = kept.written();", "if (total == 0) slot.* = kept.written();")]),
 ("selection told", S, [("change.selection = .{ from, to };", "change.selection = .{ to, from + 9 };")]),
]
