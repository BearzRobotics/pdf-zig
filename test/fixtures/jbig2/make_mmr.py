#!/usr/bin/env python3
"""Makes `mmr.jb2` and `mmr_inverted.jb2`: the page of `make.py` as a JBIG2 generic region coded
by MMR (T.6), whose coding comes from ImageMagick (libtiff's Group 4 encoder, written
independently of pdf-zig). In the first the ink is the black of the coding, so it decodes to the
page; in the second it is the white, so it decodes to the page turned over (libtiff reads that
stream back to the page, as its own photometric tag says). The segments are written here from
T.88 7.2 and 7.4. Poppler is run on both; see decision 0019 for what it does.
usage: make_mmr.py    (writes beside itself; needs convert and pdfimages)"""
import os, struct, subprocess, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
W, H = 157, 93

def pixel(x, y):
    return int(((x * x + 3 * y * y) // 97) % 3 == 0 or (x % 31 < 3 and y % 17 < 9) or 40 <= y < 48)

def pbm(path):
    rows = (bytes(sum(pixel(8 * i + b, y) << (7 - b) for b in range(8) if 8 * i + b < W) for i in range((W + 7) // 8)) for y in range(H))
    with open(path, "wb") as out:
        out.write(b"P4\n%d %d\n" % (W, H) + b"".join(rows))

def strip(tiff):
    """The one strip of a Group 4 TIFF."""
    order = "<" if tiff[:2] == b"II" else ">"
    (ifd,) = struct.unpack(order + "I", tiff[4:8])
    (count,) = struct.unpack(order + "H", tiff[ifd:ifd + 2])
    tags = {}
    for i in range(count):
        tag, kind, n, value = struct.unpack(order + "HHII", tiff[ifd + 2 + 12 * i:ifd + 14 + 12 * i])
        tags[tag] = (kind, n, value)
    assert tags[259][2] & 0xFFFF == 4, "not Group 4"
    assert tags[273][1] == 1, "more than one strip"
    offset, length = tags[273][2], tags[279][2]
    return tiff[offset:offset + length]

def segment(number, kind, data):
    return struct.pack(">IBBBI", number, kind, 0, 1, len(data)) + data

def wrap(data, w, h):
    content = b"q %d 0 0 %d 0 0 cm /I Do Q" % (w, h)
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %d %d] /Resources << /XObject << /I 4 0 R >> >> /Contents 5 0 R >>" % (w, h),
        b"<< /Type /XObject /Subtype /Image /Width %d /Height %d /ColorSpace /DeviceGray /BitsPerComponent 1 /Filter /JBIG2Decode /Length %d >>\nstream\n" % (w, h, len(data)) + data + b"\nendstream",
        b"<< /Length %d >>\nstream\n" % len(content) + content + b"\nendstream"]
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

def stream(coded):
    information = struct.pack(">IIIIBH", W, H, 0, 0, 0, 0)
    region = struct.pack(">IIIIB", W, H, 0, 0, 0) + bytes([1]) + coded
    return segment(0, 48, information) + segment(1, 38, region)

def poppler(work, data, name):
    pdf = os.path.join(work, name + ".pdf")
    with open(pdf, "wb") as out:
        out.write(wrap(data, W, H))
    subprocess.run(["pdfimages", pdf, os.path.join(work, name)], check=True)
    with open(os.path.join(work, name + "-000.pbm"), "rb") as f:
        return f.read()

with tempfile.TemporaryDirectory() as work:
    page = os.path.join(work, "a.pbm")
    pbm(page)
    with open(page, "rb") as f:
        want = f.read()
    header = len(b"P4\n%d %d\n" % (W, H))
    stride = (W + 7) // 8
    def differing(got, turned):
        """Pixels where Poppler's output (a 1 bit is ink) is not the page (or its other side)."""
        n = 0
        for y in range(H):
            for x in range(W):
                a = (got[header + y * stride + x // 8] >> (7 - x % 8)) & 1
                b = (want[header + y * stride + x // 8] >> (7 - x % 8)) & 1
                n += a != (b ^ turned)
        return n
    for name, options, turned in (("mmr", ["-negate"], 0), ("mmr_inverted", [], 1)):
        tif = os.path.join(work, name + ".tif")
        subprocess.run(["convert", page, *options, "-compress", "Group4", "-define", "tiff:rows-per-strip=1000", tif], check=True)
        with open(tif, "rb") as f:
            coded = strip(f.read())
        data = stream(coded)
        with open(os.path.join(HERE, name + ".jb2"), "wb") as out:
            out.write(data)
        print("%s.jb2: %d bytes of coding; Poppler differs from the expected page at %d of %d pixels" % (name, len(coded), differing(poppler(work, data, name), turned), W * H))
