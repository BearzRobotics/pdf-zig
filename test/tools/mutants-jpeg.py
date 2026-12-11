# Rules and bounds of decision 0028 (decoding JPEG).
# Run: python3 test/tools/mutate.py test/tools/mutants-jpeg.py
J = "src/jpeg.zig"
I = "src/image.zig"
M = [
 ("stuffed zero", J, [("byte = 0xFF;\n                self.pos += 2;", "byte = 0;\n                self.pos += 2;")]),
 ("restart marker", J, [("bits.* = .{ .data = bits.data, .pos = at + 2 };", "bits.* = .{ .data = bits.data, .pos = at + 1 };")]),
 ("prediction reset at a restart", J, [("for (s.components[0..n]) |c| c.previous_dc = 0;", "")]),
 ("code too long for its length", J, [("if (code + count > @as(u32, 1) << @intCast(len)) return error.BadData;", "")]),
 ("size limit", J, [("if (@as(u64, f.width) * f.height > self.options.max_pixels) return error.TooLarge;", "")]),
 ("run past the block", J, [("if (k > 63) return error.BadData;", "if (k > 63) k = 63;")]),
 ("triangle filter", J, [("out.* = @intCast((sums[at] * 3 + sums[beside] + down[x & 1]) >> 4);", "out.* = @intCast((sums[at] * 4 + sums[beside] * 0 + down[x & 1]) >> 4);")]),
 ("colour transform", J, [("if (f.adobe) |t| return if (f.count == 3) t != 0 else t == 2;", "if (f.adobe) |_| return false;")]),
 ("cut short is said", J, [("f.truncated = true;\n                break;\n            }\n        }", "break;\n            }\n        }")]),
 ("other counts handed on", I, [("if (got.ncomp == img.space.components()) {", "if (got.ncomp >= 1) {")]),
 ("option off", I, [("if (options.jpeg and !img.is_mask", "if ((options.jpeg or true) and !img.is_mask")]),
 ("mask decoded", I, [("if (got.ncomp == 1 and got.width == mw and got.height == mh) dec", "if (got.ncomp == 9) dec")]),
]
