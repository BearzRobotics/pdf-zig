#!/usr/bin/env python3
"""Writes src/jbig2_tables.zig: the standard Huffman tables B.1 to B.15 of ITU-T T.88 (annex B),
read from the text of the standard (`pdftotext -layout` of ITU-T_T_88__08_2018.pdf, which is not in
the repository). Each table is kept as a code table segment would send it: HTOOB, the lowest value,
the prefix and range lengths of the normal lines, and the prefix lengths of the lower, upper and
out-of-band lines. The prefix codes are then made by B.3 at run time; the codes printed in the
standard are written out too, for a test to compare with what B.3 makes.
usage: gen_jbig2_tables.py T88.txt > src/jbig2_tables.zig"""
import re, sys

text = open(sys.argv[1], encoding="utf-8").read().replace("–", "-").replace("−", "-")
# Symbols of the standard's font (infinity, a plus sign) come out as private-use characters.
text = re.sub("[\ue000-\uf8ff]", " ", text)
start = text.index("Table B.1 - Standard Huffman table A")
text = text[start:]
parts = re.split(r"Table B\.(\d+) - Standard Huffman table [A-O]", text)
tables = {}
for i in range(1, len(parts), 2):
    number = int(parts[i])
    if number in tables:
        continue
    tables[number] = parts[i + 1]
assert sorted(tables) == list(range(1, 16)), sorted(tables)

DOTS = r"\s*\.\s*\.\s*\.\s*"

def parse(number, body):
    oob = None
    lines = []          # (low, high or None, preflen, rangelen, code)
    lower = upper = None
    htoob = None
    for raw in body.splitlines():
        row = raw.strip()
        # The last line of a table is its upper range, or the out-of-band one after it.
        if upper is not None and (oob is not None or htoob == 0 or (htoob == 1 and not row)):
            if htoob == 0 or oob is not None:
                break
        m = re.match(r"HTOOB\s+(\d)", row)
        if m:
            htoob = int(m.group(1)); continue
        m = re.match(r"OOB\s+(\d+)\s+([01]+)\s*$", row)
        if m:
            oob = (int(m.group(1)), m.group(2)); continue
        # lower range: "- . . . -257   8   32   11111111  (-257 - VAL) ..."
        m = re.match(r"-" + DOTS + r"(-?\d+)\s+(\d+)\s+32\s+([01]+)\b", row)
        if m:
            lower = (int(m.group(1)), int(m.group(2)), m.group(3)); continue
        # upper range: "75 . . .   7   32   1111110  (VAL - 75) ..."
        m = re.match(r"(-?\d+)" + DOTS + r"(\d+)\s+32\s+([01]+)\b", row)
        if m:
            upper = (int(m.group(1)), int(m.group(2)), m.group(3)); continue
        m = re.match(r"(-?\d+)(?:" + DOTS + r"(-?\d+))?\s+(\d+)\s+(\d+)\s+([01]+)\b", row)
        if m:
            low = int(m.group(1)); high = int(m.group(2)) if m.group(2) else low
            lines.append((low, high, int(m.group(3)), int(m.group(4)), m.group(5)))
    assert htoob is not None
    assert (oob is not None) == bool(htoob), number
    return htoob, lines, lower, upper, oob

out = ["// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception",
       "//! The standard Huffman tables B.1 to B.15 of ITU-T T.88 (annex B), as a code table segment would",
       "//! send them. Written by `test/tools/gen_jbig2_tables.py` from the text of the standard: do not edit.",
       "",
       "pub const Standard = struct {",
       "    oob: bool,",
       "    low: i32,",
       "    /// Prefix length and range length of each normal line, from `low` on.",
       "    lines: []const [2]u8,",
       "    /// Prefix lengths of the lower range, upper range and out-of-band lines; 0 if there is none.",
       "    lower: u8,",
       "    upper: u8,",
       "    out_of_band: u8,",
       "    /// The codes the standard prints, in line order (normal lines, lower, upper, out-of-band), for",
       "    /// a test to compare with what B.3 makes.",
       "    printed: []const []const u8,",
       "};",
       "", "pub const tables = [15]Standard{"]
for number in range(1, 16):
    htoob, lines, lower, upper, oob = parse(number, tables[number])
    # Order of the lines: the normal ones in the order printed, which is that of their values.
    low = lines[0][0]
    cursor = low
    for (l, h, p, r, code) in lines:
        assert l == cursor, (number, l, cursor)
        if h != l + (1 << r) - 1:
            print("table B.%d: printed range %d..%d, range length %d says to %d" % (number, l, h, r, l + (1 << r) - 1), file=sys.stderr)
        cursor = l + (1 << r)
    if upper is not None:
        assert upper[0] == cursor, (number, upper, cursor)
    if lower is not None:
        assert lower[0] == low - 1, (number, lower, low)
    printed = [c for (_, _, _, _, c) in lines] + [lower[2] if lower else "", upper[2] if upper else "", oob[1] if oob else ""]
    out.append("    .{")
    out.append("        .oob = %s," % ("true" if htoob else "false"))
    out.append("        .low = %d," % low)
    out.append("        .lines = &.{ %s }," % ", ".join(".{ %d, %d }" % (p, r) for (_, _, p, r, _) in lines))
    out.append("        .lower = %d, .upper = %d, .out_of_band = %d," % (lower[1] if lower else 0, upper[1] if upper else 0, oob[0] if oob else 0))
    out.append("        .printed = &.{ %s }," % ", ".join('"%s"' % c for c in printed))
    out.append("    },")
out.append("};")
print("\n".join(out))
