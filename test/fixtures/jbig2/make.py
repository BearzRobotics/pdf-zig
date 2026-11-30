#!/usr/bin/env python3
"""Makes the JBIG2 test streams from bitmaps made here, with `jbig2` (jbig2enc),
which is an encoder written independently of pdf-zig. The streams are in the
form that PDF holds them. `src/jbig2_tests.zig` makes the same bitmaps.
usage: make.py    (writes beside itself)"""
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

with tempfile.TemporaryDirectory() as work:
    page = os.path.join(work, "a.pbm")
    pbm(page, W, H, pixel)
    for name, options in (("generic", []), ("generic_tpgd", ["-d"])):
        data = subprocess.run(["jbig2", "-p", *options, page], capture_output=True, check=True).stdout
        with open(os.path.join(HERE, name + ".jb2"), "wb") as out:
            out.write(data)
