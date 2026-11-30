#!/usr/bin/env python3
"""Makes the JBIG2 test streams from bitmaps made here, with `jbig2` (jbig2enc),
which is an encoder written independently of pdf-zig. The streams are in the
form that PDF holds them. `src/jbig2_tests.zig` makes the same bitmaps.
usage: make.py    (writes beside itself; needs jbig2 and Poppler's pdfimages)"""
import os, subprocess, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
W, H = 157, 93

def pixel(x, y):
    return int(((x * x + 3 * y * y) // 97) % 3 == 0 or (x % 31 < 3 and y % 17 < 9) or 40 <= y < 48)

def pbm(path, w, h, f):
    rows = (bytes(sum(f(8 * i + b, y) << (7 - b) for b in range(8) if 8 * i + b < w)
                  for i in range((w + 7) // 8)) for y in range(h))
    with open(path, "wb") as out:
        out.write(b"P4\n%d %d\n" % (w, h) + b"".join(rows))

# Letters of a made-up alphabet, set in lines of uneven spacing and baseline, so
# that symbol coding finds many that repeat.
SW, SH = 611, 237

def wrap(data, globals_, w, h):
    """A PDF with one JBIG2 image, for another decoder to read."""
    content = b"q %d 0 0 %d 0 0 cm /I Do Q" % (w, h)
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Resources << /XObject << /I 4 0 R >> >> /Contents 5 0 R >>" % (w, h),
        b"<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /DecodeParms << /JBIG2Globals 6 0 R >> /Length %d >>\nstream\n" % (w, h, len(data)) + data + b"\nendstream",
        b"<< /Length %d >>\nstream\n" % len(content) + content + b"\nendstream",
        b"<< /Length %d >>\nstream\n" % len(globals_) + globals_ + b"\nendstream"]
    out = bytearray(b"%PDF-1.7\n")
    offsets = []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    at = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, at)
    return bytes(out)

def glyph(n):
    """Letter `n`: a width, a height and its pixels, from a fixed recipe."""
    w, h = 5 + n % 7, 7 + (n * 5) % 9
    state = n * 2654435761 % 2**32
    rows = []
    for _ in range(h):
        state = (state * 1103515245 + 12345) % 2**31
        rows.append((state >> 7) | (state >> 19))
    return w, h, lambda x, y: int(x == 0 or y == h - 1 - (n % 3) or rows[y] >> x & 1)

def letters():
    pixels = [[0] * SW for _ in range(SH)]
    n = 0
    for line, base in enumerate(range(24, SH - 4, 19)):
        x = 3 + line % 5
        while True:
            n += 1
            which = (n * n + line) % 41
            w, h, f = glyph(which)
            if x + w >= SW - 2:
                break
            drop = 2 if which % 11 == 0 else 0
            for gy in range(h):
                for gx in range(w):
                    pixels[base - h + 1 + gy + drop][x + gx] |= f(gx, gy)
            x += w + 2 + (n % 3)
    return pixels

with tempfile.TemporaryDirectory() as work:
    page = os.path.join(work, "a.pbm")
    pbm(page, W, H, pixel)
    for name, options in (("generic", []), ("generic_tpgd", ["-d"])):
        data = subprocess.run(["jbig2", "-p", *options, page], capture_output=True, check=True).stdout
        with open(os.path.join(HERE, name + ".jb2"), "wb") as out:
            out.write(data)
    # Symbol coding: a dictionary for the globals, and the page's text region.
    text = letters()
    page = os.path.join(work, "t.pbm")
    pbm(page, SW, SH, lambda x, y: text[y][x])
    base = os.path.join(work, "s")
    subprocess.run(["jbig2", "-s", "-p", "-b", base, page], capture_output=True, check=True)
    for suffix, name in ((".sym", "symbols.jb2"), (".0000", "text.jb2")):
        with open(base + suffix, "rb") as data, open(os.path.join(HERE, name), "wb") as out:
            out.write(data.read())
    # Symbol coding by jbig2enc is lossy, so what the streams must decode to
    # is taken from another decoder: Poppler's.
    with open(base + ".sym", "rb") as g, open(base + ".0000", "rb") as d:
        pdf = os.path.join(work, "t.pdf")
        with open(pdf, "wb") as out:
            out.write(wrap(d.read(), g.read(), SW, SH))
    subprocess.run(["pdfimages", pdf, os.path.join(work, "poppler")], check=True)
    with open(os.path.join(work, "poppler-000.pbm"), "rb") as decoded, open(os.path.join(HERE, "text_poppler.pbm"), "wb") as out:
        out.write(decoded.read())
