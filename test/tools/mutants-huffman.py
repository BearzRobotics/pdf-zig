# Safeguards of decision 0019, step B (Huffman coding in JBIG2).
# Run: python3 test/tools/mutate.py test/tools/mutants-huffman.py
H = "src/jbig2_huffman.zig"
J = "src/jbig2.zig"
M = [
 # Code tables (B.2, B.3).
 ("table too short", H, [("        if (data.len < 9) return error.BadData;\n        const flags", "        const flags")]),
 ("table reserved bit", H, [("        if (flags & 0x80 != 0) return error.BadData;\n", "")]),
 ("table line count", H, [("if (lines.items.len >= max_lines) return error.BadData;", "if (lines.items.len >= max_lines and false) return error.BadData;")]),
 ("table range width", H, [("            if (range > 32) return error.BadData;\n", "")]),
 ("prefix too long", H, [("            if (line.prefix > max_prefix) return error.Unsupported;\n", "")]),
 ("codes over-subscribed", H, [("            if (next + table.count[length] > @as(u64, 1) << @intCast(length)) return error.BadData;\n", "")]),
 ("first code of a length", H, [("            if (table.count[length] > 0) table.first[length] = @intCast(next);", "            table.first[length] = @intCast(next);")]),
 ("lower range line", H, [(".low = low - 1 });\n        const upper", ".low = low });\n        const upper")]),
 ("upper range line", H, [("try lines.append(a, .{ .kind = .upper, .prefix = upper, .range = 32, .low = high });", "try lines.append(a, .{ .kind = .upper, .prefix = upper, .range = 32, .low = high + 1 });")]),
 ("lower range sign", H, [(".lower => line.low - offset,", ".lower => line.low + offset,")]),
 ("standard lower low", H, [("try lines.append(a, .{ .kind = .lower, .prefix = given.lower, .range = 32, .low = @as(i64, given.low) - 1 });", "try lines.append(a, .{ .kind = .lower, .prefix = given.lower, .range = 32, .low = @as(i64, given.low) });")]),
 ("out of band", H, [("if (line.kind == .out_of_band) return null;", "")]),
 ("table end aligned", H, [("        reader.alignByte();\n        const table = try build", "        const table = try build")]),
 ("table consumed", H, [("return .{ .table = table, .consumed = 9 + reader.pos / 8 };", "return .{ .table = table, .consumed = 9 + reader.pos / 8 + 1 };")]),
 # Symbol ID code lengths (7.4.3.1.7).
 ("repeat of nothing", H, [("                if (at == 0) return error.BadData;\n", "")]),
 ("repeat past the end", H, [("        if (repeat > count - at) return error.BadData;\n", "")]),
 ("repeat count 32", H, [("repeat = try reader.bits(2) + 3;", "repeat = try reader.bits(2) + 2;")]),
 ("repeat count 33", H, [("33 => repeat = try reader.bits(3) + 3,", "33 => repeat = try reader.bits(3) + 2,")]),
 ("repeat count 34", H, [("34 => repeat = try reader.bits(7) + 11,", "34 => repeat = try reader.bits(7) + 10,")]),
 ("lengths aligned", H, [("    reader.alignByte();\n    return out;", "    return out;")]),
 # Equivalent: `bit` checks each bit, so a count that is too large is refused all the same.
 # ("bits past the data", H, [("        if (count > self.data.len * 8 - @min(self.pos, self.data.len * 8)) return error.BadData;\n", "")]),
 # The segment of a table.
 ("table refers", J, [("        if (head.refers.len != 0) return error.BadData;\n        const made", "        const made")]),
 ("table fills its segment", J, [("        if (made.consumed != data.len) return error.BadData;\n", "")]),
 ("table cost", J, [("        try self.spend(made.table.lines.len + item_cost);\n", "")]),
 ("referred is a table", J, [("            if (other.kind != Type.tables) continue;", "            if (other.kind == Type.tables) continue;")]),
 ("custom table out of band", J, [("if (table.hasOutOfBand() != out_of_band) return error.BadData;", "if (table.hasOutOfBand() != out_of_band and false) return error.BadData;")]),
 ("selection of no table", J, [("        if (standards[selection] == 0) return error.BadData;\n", "")]),
 ("too few tables", J, [("            if (custom.len == 0) return error.BadData;\n            const table", "            const table")]),
 # Huffman symbol dictionaries.
 ("dictionary flags", J, [("        if (flags & ~meant != 0) return error.BadData;\n        var coding: Coding = .{\n            .generic = .{ .template = 0, .typical = false },", "        if (flags & ~meant != 0 and false) return error.BadData;\n        var coding: Coding = .{\n            .generic = .{ .template = 0, .typical = false },")]),
 ("dictionary exports", J, [("        if (exported > total) return error.BadData;\n\n        var custom", "\n        var custom")]),
 ("dictionary spare tables", J, [("        if (custom.len != 0) return error.BadData;\n        const runs = try self.standardTable(1);", "        const runs = try self.standardTable(1);")]),
 # Equivalent: with one symbol in all nothing can be referred to, so every id is refused whatever its length.
 # ("aggregate id length", J, [("const id_length: u8 = @max(codeLength(total), 1);", "const id_length: u8 = codeLength(total);")]),
 ("symbols past the count", J, [("                if (symbols.items.len + class_widths.items.len == total) return error.BadData;\n", "")]),
 ("collective size", J, [("        const rest = reader.rest();\n        if (size < 0 or size > rest.len) return error.BadData;", "        const rest = reader.rest();\n        if (size < 0) return error.BadData;")]),
 ("uncompressed size", J, [("                if (need > rest.len) return error.BadData;\n", "")]),
 ("aggregate count", J, [("                if (count < 1 or count > self.limits.max_symbols) return error.BadData;\n                if (count == 1) {\n                    // One symbol, refined (6.5.8.2.2).\n                    const id = try values.reader.bits(id_length);", "                if (count > self.limits.max_symbols) return error.BadData;\n                if (count == 1) {\n                    // One symbol, refined (6.5.8.2.2).\n                    const id = try values.reader.bits(id_length);")]),
 ("refined id", J, [("                    const id = try values.reader.bits(id_length);\n                    if (id >= symbols.items.len) return error.BadData;", "                    const id = try values.reader.bits(id_length);\n                    if (id >= symbols.items.len + 1) return error.BadData;")]),
 # Huffman text regions.
 ("text flags", J, [("        if (flags & 0x8000 != 0 or (!text.refine and flags & 0x7FC0 != 0)) return error.BadData;\n", "")]),
 ("text spare tables", J, [("        if (custom.len != 0) return error.BadData;\n        @memset(values.refinement_states", "        @memset(values.refinement_states")]),
 ("text pixels", J, [("        const pixels = std.math.mul(u64, region.width, region.height) catch return error.TooLarge;\n        if (pixels > self.limits.max_pixels) return error.TooLarge;\n        // Fields that mean", "        const pixels = std.math.mul(u64, region.width, region.height) catch return error.TooLarge;\n        // Fields that mean")]),
 ("text cost", J, [("        try self.spend(pixels + text.symbols.len + Refinement.contexts);\n        const lengths", "        const lengths")]),
 # Equivalent: bit 15 is refused before, so the field is 0 or 1 already.
 # ("text size table", J, [("@as(u2, @truncate(flags >> 14)) & 1", "@as(u2, @truncate(flags >> 14))")]),
 ("text tables order", J, [(".delta_s = try self.pickTable(field(flags, 2), .{ 8, 9, 10, 0 }, 3, &custom, true),\n            .delta_t = try self.pickTable(field(flags, 4), .{ 11, 12, 13, 0 }, 3, &custom, false),", ".delta_t = try self.pickTable(field(flags, 4), .{ 11, 12, 13, 0 }, 3, &custom, false),\n            .delta_s = try self.pickTable(field(flags, 2), .{ 8, 9, 10, 0 }, 3, &custom, true),")]),
]
