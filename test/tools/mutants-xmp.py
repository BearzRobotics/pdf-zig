# Rules and safeguards of decision 0024, step A (XMP).
# Run: python3 test/tools/mutate.py test/tools/mutants-xmp.py
X = "src/xmp.zig"
M = [
 ("document type", X, [("                // A document type: entities of its own are not read.\n                return;", "                self.pos = std.mem.indexOfScalarPos(u8, in, self.pos, '>') orelse return;\n                self.pos += 1;")]),
 ("depth", X, [(" or self.stack.items.len >= max_depth) return false;", ") return false;")]),
 ("element count", X, [("if (self.elements > max_elements", "if (self.elements > max_elements * 100")]),
 ("attributes", X, [("if (count < max_attributes) {", "if (count < 100000) {")]),
 ("total", X, [("if (self.total + value.len > max_total) return;\n        self.total += value.len;\n        switch", "self.total += value.len;\n        switch")]),
 ("list items", X, [("if (list.items.len < max_items) try list.append(self.a, value);", "try list.append(self.a, value);")]),
 ("default language", X, [("or (self.default_language and !self.default_seen[which])", "")]),
 ("first value", X, [("if (self.simple[@backingInt(prop)] == null) self.simple[@backingInt(prop)] = value;", "self.simple[@backingInt(prop)] = value;")]),
 ("scope of a declaration", X, [("self.declarations.shrinkRetainingCapacity(frame.declarations);", "")]),
 ("namespace", X, [("if (std.mem.eql(u8, self.declarations.items[i].prefix, prefix)) return", "if (prefix.len < 1000) return")]),
 ("entity length", X, [("if (semi == null or semi.? - i > 10) {", "if (semi == null) {")]),
 ("invalid text", X, [("if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i..][0..n])) {", "if (false) {")]),
 ("controls", X, [("if (n == 1 and c < 0x20 and c != '\\t' and c != '\\n' and c != '\\r') {", "if (c == 0xFF and n == 1) {")]),
]
