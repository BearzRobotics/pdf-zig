# Safeguards of decision 0019, step A (MMR in JBIG2).
# Run: python3 test/tools/mutate.py test/tools/mutants-mmr.py
C = "src/ccitt.zig"
J = "src/jbig2.zig"
M = [
 ("size limit", C, [("if (size > max) return error.TooLarge;", "if (size > max + 1 << 40) return error.TooLarge;")]),
 ("zero size", C, [("    if (width == 0 or height == 0) return error.BadData;\n    const cols: usize = width;", "    const cols: usize = @max(width, 1);")]),
 ("damaged row", C, [("if (!try codeLine2d(a, &bits, ref.items, &cur, cols)) return error.BadData;", "_ = try codeLine2d(a, &bits, ref.items, &cur, cols);")]),
 ("end of block", C, [("if (bits.left() >= 24 and bits.peek(24) == 0x001001) bits.skip(24);", "")]),
 ("end of block code", C, [("bits.peek(24) == 0x001001", "bits.peek(24) == 0x001000")]),
 # Equivalent: bits past the data read as zeros, which cannot make the code (its last bit is 1).
 # ("end of block needs bits", C, [("bits.left() >= 24 and bits.peek(24)", "bits.peek(24)")]),
 ("byte align", C, [("    bits.alignByte();\n    if (bits.pos / 8 > data.len)", "    if (bits.pos / 8 > data.len)")]),
 # Equivalent: the last code of a row ends in real bits (a vertical mode to the end of the row
 # ends in 1s or is V0; a run code is checked against what is left), never in padding.
 # ("consumed past data", C, [("    if (bits.pos / 8 > data.len) return error.BadData;\n", "")]),
 ("black is one", C, [("for (out.items) |*byte| byte.* = ~byte.*;", "for (out.items) |*byte| byte.* = byte.*;")]),
 ("mmr flag", J, [("const mmr = flags & 1 != 0;", "const mmr = false;")]),
 ("adaptive read", J, [("if (!mmr) try readAdaptive(&params, data, &at);", "try readAdaptive(&params, data, &at);")]),
 ("extended template", J, [("        if (flags & 16 != 0) return error.Unsupported;\n        if (flags & 0xE0", "        if (flags & 0xE0")]),
 ("work counted", J, [("            try self.spend(pixels);\n            const max =", "            const max =")]),
 ("bitmap bytes", J, [("bitmap.pixels[y * width + x] = (made.pixels[y * stride + x / 8] >> @intCast(7 - x % 8)) & 1;", "bitmap.pixels[y * width + x] = (made.pixels[y * stride + x / 8] >> @intCast(x % 8)) & 1;")]),
]
