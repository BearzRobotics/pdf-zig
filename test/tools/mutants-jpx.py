# Rules and bounds of decision 0029 (decoding JPX).
# Run: python3 test/tools/mutate.py test/tools/mutants-jpx.py
J = "src/jpx.zig"
M = [
 ("image size", J, [("if (width > options.max_pixels or height > options.max_pixels or width * height > options.max_pixels) return error.TooLarge;", "if (width * height > options.max_pixels and false) return error.TooLarge;")]),
 ("tile count", J, [("if (across > 65535 or down > 65535 or across * down > 65535) return error.BadData;", "")]),
 ("component number", J, [("if (c >= self.out.components.len) return error.BadData;", "")]),
 ("code-block size", J, [("or xcb + ycb > 8) return error.BadData;", ") return error.BadData;")]),
 ("layers", J, [("if (order > 4 or layers == 0) return error.BadData;", "if (order > 4) return error.BadData;")]),
 ("precinct of one", J, [("if (i > 0 and (p.* & 15 == 0 or p.* >> 4 == 0)) return error.BadData;", "_ = i;")]),
 ("change bounds", J, [("if (order > 4 or re <= rs or ce <= cs or lye == 0) return error.BadData;", "")]),
 ("end of 256", J, [("if (ce == 0) ce = 256;", "if (ce == 0) ce = 1;")]),
 ("tile COD over main COC", J, [("if (h.components[c].coc) |s| return s;\n            if (h.cod) |s| return s;", "if (h.components[c].coc) |s| return s;")]),
 ("main COC over COD", J, [("return self.main.components[c].coc orelse self.main.cod.?;", "return self.main.cod.?;")]),
 ("main QCC over QCD", J, [("return self.main.components[c].qcc orelse self.main.qcd.?;", "return self.main.qcd.?;")]),
 ("tile region", J, [("if (tile.header) |h| if (h.components[c].roi) |s| return s;", "_ = tile;")]),
 ("order of packed pieces", J, [("self.pieces[body[0]] = body[1..];", "self.pieces[255 - body[0]] = body[1..];")]),
 ("PPM with PPT", J, [("if (ppt.used) return error.BadData;", "")]),
 ("cut short is kept", J, [("if (err != error.BadData or parts == 0) return err;", "if (parts < 9999) return err;")]),
 ("signed palette", J, [("v.* = @as(i32, @intCast(raw)) - if (negative) @as(i32, 1) << bits else 0;", "v.* = @as(i32, @intCast(raw)); _ = negative;")]),
 ("long box", J, [("header = 16;", "header = 8;")]),
]
