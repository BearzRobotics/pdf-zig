#!/usr/bin/env python3
# usage: verticalcheck.py
# Makes a page of vertical text in an embedded font (DejaVu Sans, as a CIDFontType2 with
# Identity-V, a /W2 entry for one glyph, Tc, Tz and a TJ adjustment), draws it with Poppler
# (`pdftoppm`) and with pdf-zig's display list (`pdfsvg`, then Inkscape), and compares where
# the ink lies in each column. Needs fontTools, Poppler, Inkscape and DejaVu Sans.
# Exit status: 0 if every column's ink box is within 2 pixels at 144 dpi, 1 if not.
import os, subprocess, sys, tempfile, zlib
from common import binary

FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
if not os.path.exists(FONT):
    sys.exit(f"{FONT} is missing")
from fontTools.ttLib import TTFont
from PIL import Image
import numpy as np

font = TTFont(FONT)
cmap, order = font.getBestCmap(), font.getGlyphOrder()
gid = lambda ch: order.index(cmap[ord(ch)])
data = open(FONT, "rb").read()
columns = ["HELLO", "WORLD"]
horizontal = "Vertical"
codes = lambda s: "".join("%04X" % gid(c) for c in s)
used = sorted(set("".join(columns) + horizontal))
tounicode = ("/CIDInit begincmap 1 begincodespacerange <0000> <FFFF> endcodespacerange %d beginbfchar %s endbfchar endcmap"
             % (len(used), "".join("<%04X> <%04X> " % (gid(c), ord(c)) for c in used)))
content = ("BT /V 14 Tf 150 180 Td <%s> Tj ET BT /V 14 Tf 100 180 Td 1 Tc <%s> Tj ET "
           "BT /V 14 Tf 60 180 Td 75 Tz [<%s> 300 <%s>] TJ ET BT /H 14 Tf 20 20 Td <%s> Tj ET"
           % (codes(columns[0]), codes(columns[1]), codes("HE"), codes("LLO"), codes(horizontal)))
cid = ("/Type /Font /Subtype /CIDFontType2 /BaseFont /DejaVuSans /CIDToGIDMap /Identity "
       "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /DW 700 %s /FontDescriptor 10 0 R")
objs = {
    1: "<< /Type /Catalog /Pages 2 0 R >>",
    2: "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
    3: "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R /Resources << /Font << /V 5 0 R /H 8 0 R >> >> >>",
    4: (content, None),
    5: "<< /Type /Font /Subtype /Type0 /BaseFont /DejaVuSans /Encoding /Identity-V /DescendantFonts [6 0 R] /ToUnicode 7 0 R >>",
    6: "<< " + cid % ("/DW2 [800 -1000] /W2 [%d [-1200 400 900]]" % gid("E")) + " >>",
    7: (tounicode, None),
    8: "<< /Type /Font /Subtype /Type0 /BaseFont /DejaVuSans /Encoding /Identity-H /DescendantFonts [9 0 R] /ToUnicode 7 0 R >>",
    9: "<< " + cid % "" + " >>",
    10: "<< /Type /FontDescriptor /FontName /DejaVuSans /Flags 4 /FontBBox [-1021 -463 1793 1232] /ItalicAngle 0 /Ascent 928 /Descent -236 /CapHeight 729 /StemV 80 /FontFile2 11 0 R >>",
    11: (data, "/Length1 %d" % len(data)),
}
out, offsets = bytearray(b"%PDF-1.7\n"), []
for n in range(1, 12):
    offsets.append(len(out))
    o = objs[n]
    if isinstance(o, tuple):
        raw = o[0] if isinstance(o[0], bytes) else o[0].encode("latin1")
        z = zlib.compress(raw)
        out += b"%d 0 obj\n<< /Length %d /Filter /FlateDecode %s >>\nstream\n" % (n, len(z), (o[1] or "").encode()) + z + b"\nendstream\nendobj\n"
    else:
        out += ("%d 0 obj\n%s\nendobj\n" % (n, o)).encode("latin1")
x = len(out)
out += b"xref\n0 12\n0000000000 65535 f \n" + b"".join(b"%010d 00000 n \n" % o for o in offsets)
out += b"trailer\n<< /Size 12 /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % x

with tempfile.TemporaryDirectory() as work:
    pdf = os.path.join(work, "v.pdf")
    open(pdf, "wb").write(out)
    subprocess.run(["pdftoppm", "-r", "144", "-png", "-singlefile", pdf, os.path.join(work, "poppler")], check=True)
    svg = subprocess.run([binary("pdfsvg"), pdf, "1"], capture_output=True, check=True).stdout
    open(os.path.join(work, "ours.svg"), "wb").write(svg)
    subprocess.run(["inkscape", os.path.join(work, "ours.svg"), "--export-type=png", "--export-width=400", "--export-height=400",
                    "--export-filename=" + os.path.join(work, "ours.png"), "--export-background=white"], capture_output=True, check=True)
    a = np.array(Image.open(os.path.join(work, "poppler.png")).convert("L")) < 128
    b = np.array(Image.open(os.path.join(work, "ours.png")).convert("L")) < 128

def box(mask, x0, x1):
    ys, xs = np.nonzero(mask[:300, int(x0 * 2):int(x1 * 2)])
    return (xs.min() + int(x0 * 2), ys.min(), xs.max() + int(x0 * 2), ys.max()) if len(xs) else None

bad = 0
for name, (x0, x1) in {"column 1": (135, 175), "column 2": (85, 125), "column 3": (45, 85)}.items():
    p, o = box(a, x0, x1), box(b, x0, x1)
    ok = p is not None and o is not None and max(abs(int(i) - int(j)) for i, j in zip(p, o)) <= 2
    print(f"{name}: Poppler {tuple(map(int, p)) if p else None}, pdf-zig {tuple(map(int, o)) if o else None}: {'ok' if ok else 'DIFFERENT'}")
    bad += not ok
sys.exit(1 if bad else 0)
