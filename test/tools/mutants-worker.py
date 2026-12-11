# Rules and safeguards of decision 0026's amendment (scripts in a worker).
# Run: python3 test/tools/mutate.py test/tools/mutants-worker.py -- -Djs=true
#
# Not here, since no test can make a real worker do it: the length checks on
# what the caller sends, the alarm of a worker left behind, and the core limit.
W = "src/js/worker.zig"
E = "src/js/engine.zig"
M = [
 ("kill at the deadline", W, [("if (left <= 0) return error.TimeLimit;", "if (left <= -20000) return error.TimeLimit;")]),
 ("a dead worker stays dead", W, [("if (self.dead) return error.WorkerFailed;\n", "")]),
 ("message length bounded", W, [("if (len > max_from_worker) return error.WorkerFailed;", "if (len == 7777777) return error.WorkerFailed;")]),
 ("result length", W, [("if (body.len != 1) return error.WorkerFailed;", "if (body.len == 0) return error.WorkerFailed;")]),
 ("result status", W, [("return std.enums.fromInt(Status, body[0]) orelse error.WorkerFailed;", "return std.enums.fromInt(Status, body[0]) orelse .ok;")]),
 ("call name length", W, [("if (name_len > body.len - 4) return error.WorkerFailed;\n        const before", "if (name_len > body.len) return error.WorkerFailed;\n        const before")]),
 ("unknown message", W, [("else => return error.WorkerFailed,\n            }\n        }\n    }\n\n    fn answer", "else => continue,\n            }\n        }\n    }\n\n    fn answer")]),
 ("end of stream", W, [("if (n == 0) return error.WorkerFailed;", "if (n == 0) return error.TimeLimit;")]),
 ("dialog time, caller", W, [("self.deadline = self.deadline.addDuration(before.durationTo(self.now()));", "_ = before;")]),
 ("dialog time, engine", E, [("defer self.deadline = self.deadline.addDuration(before.durationTo(std.Io.Timestamp.now(self.io, .awake)));", "_ = before;")]),
]
