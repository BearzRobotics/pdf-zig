# Bounds checks the randomized tests must notice (decisions 0026 and 0027).
# Run: python3 test/tools/mutate.py test/tools/mutants-hostile.py -- -Djs=true
M = [
 ("thumbnail size", "src/image.zig", [("if (w <= 0 or h <= 0 or w > 1 << 20 or h > 1 << 20) return null;", "")]),
 ("selection of two", "src/js/session.zig", [("v == .array and v.array.items.len == 2", "v == .array")]),
 ("name length from the worker", "src/js/worker.zig", [("if (name_len > body.len - 4) return error.WorkerFailed;", "")]),
]
