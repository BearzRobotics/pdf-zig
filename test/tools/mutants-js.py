# Safeguards of decision 0026, step B (the script engine).
# Run: python3 test/tools/mutate.py test/tools/mutants-js.py -- -Djs=true
# Without the interrupt the tests hang, so that one ends in TIMEOUT.
S = "src/js/shim.c"
E = "src/js/engine.zig"
M = [
 ("memory limit", S, [("JS_SetMemoryLimit(e->rt, memory_limit);", "(void)memory_limit;")]),
 ("stack limit", S, [("JS_SetMaxStackSize(e->rt, stack_limit);", "JS_SetMaxStackSize(e->rt, 0); (void)stack_limit;")]),
 ("jobs run under the interrupt", S, [("    return pz_jobs(e);\n}\n\n/* Runs the module", "    return 1;\n}\n\n/* Runs the module")]),
 ("rejected module", S, [("== JS_PROMISE_REJECTED)", "== JS_PROMISE_REJECTED && !e)")]),
 ("time limit told apart", E, [("pz_interrupted(self.handle) != 0 and self.expired()", "pz_interrupted(self.handle) != 0 and !self.expired()")]),
 ("allocator failure told", E, [("if (self.out_of_memory) return error.OutOfMemory;", "if (self.out_of_memory and ok == 99) return error.OutOfMemory;")]),
 ("unknown module", E, [("if (std.mem.eql(u8, m.name, std.mem.span(name))) {", "if (m.name.len > 0 or std.mem.eql(u8, m.name, std.mem.span(name))) {")]),
 ("host gives nothing", E, [("const call = self.host.call orelse return 1;", "const call = self.host.call orelse return 0;")]),
 ("the interrupt", E, [("return @intFromBool(from(ptr).expired());", "return @intFromBool(from(ptr).expired() and from(ptr).options.stack_limit == 1);")]),
]
# Step C.
M.append(("data parsed as data", "src/js/sandbox.zig", [("data: JSON.parse({s}) }})\", .{quoted});", "data: {s} }})\", .{data});")]))
