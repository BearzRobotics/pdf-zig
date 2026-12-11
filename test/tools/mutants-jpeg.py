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
 ("DC refinement", J, [("if (bits.take(1) == 1) block[0] |= @as(i16, 1) << s.low;", "_ = bits.take(1);")]),
 ("DC point transform", J, [("return self.dcFirst(bits, c, s.dc[i], s.low, block);", "return self.dcFirst(bits, c, s.dc[i], 0, block);")]),
 ("AC point transform", J, [("clamp(@as(i64, bits.signed(size)) << s.low)", "clamp(bits.signed(size))")]),
 ("end-of-band run", J, [("s.eob_run = (@as(u32, 1) << zeros) + bits.take(zeros) - 1;", "s.eob_run = 0;")]),
 ("correction bits", J, [("if (bits.take(1) == 0 or at.* & one != 0) return;", "if (bits.take(1) == 0 or true) return;")]),
 ("band end, first scan", J, [("if (k > s.end) return error.BadData;\n            block", "block")]),
 ("band end, later scan", J, [("if (k > s.end) return error.BadData;\n                    block", "block")]),
 ("later scan, size one", J, [("if (size != 1) return error.BadData;", "")]),
 ("scan parameters", J, [("or s.low > 13 or (s.high != 0 and s.high != s.low + 1)) return error.BadData;", "or s.low > 13) return error.BadData;")]),
 ("DC apart from AC", J, [("if (s.start == 0 and s.end != 0) return error.BadData;", "")]),
 ("number of scans", J, [("or self.scans > max_scans", "")]),
]
