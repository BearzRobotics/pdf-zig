#!/usr/bin/env python3
# usage: rendercheck.py [KEEP_DIR]
# Pages made for one feature each, drawn by Poppler (`pdftoppm`) and from
# pdf-zig's display list (`pdfsvg`, then Inkscape), compared pixel by pixel
# (decision 0021). It checks what the library describes, not any viewer.
# Needs Poppler, Inkscape and Pillow. With KEEP_DIR the files and pictures stay.
# Exit status: 0 if every page is alike, 1 otherwise.
import os, struct, subprocess, sys, tempfile
from PIL import Image, ImageChops
from common import binary

SIZE = 200
DPI = 96


def pdf(content, resources, objects=()):
    """A one page file; `objects` are numbered from 5 on."""
    bodies = [b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
              b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 %d %d]/Contents 4 0 R/Resources<<%s>>>>" % (SIZE, SIZE, resources.encode()),
              stream("", content.encode())] + [o.encode() if isinstance(o, str) else o for o in objects]
    out, offsets = b"%PDF-1.7\n", []
    for n, body in enumerate(bodies, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (n, body)
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(bodies) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    return out + b"trailer\n<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % (len(bodies) + 1, xref)


def stream(entries, data):
    return b"<<%s/Length %d>>\nstream\n%s\nendstream" % (entries.encode(), len(data), data)


# Mesh data: 8 bit flags and colours, 16 bit coordinates from 0 to SIZE.
def xy(x, y):
    return struct.pack(">HH", round(x / SIZE * 65535), round(y / SIZE * 65535))


def rgb(*c):
    return bytes(round(v * 255) for v in c)


MESH = "/ColorSpace/DeviceRGB/BitsPerCoordinate 16/BitsPerComponent 8/Decode[0 %d 0 %d 0 1 0 1 0 1]" % (SIZE, SIZE)
RED, GREEN, BLUE, YELLOW = (1, 0, 0), (0, .8, 0), (0, 0, 1), (1, 1, 0)


def shaded(shading, objects=()):
    return pdf("/S sh", "/Shading<</S 5 0 R>>", [shading, *objects])


def type1():
    func = stream("/FunctionType 4/Domain[0 1 0 1]/Range[0 1 0 1 0 1]", b"{ 2 copy mul }")
    return shaded("<</ShadingType 1/ColorSpace/DeviceRGB/Matrix[150 20 -20 150 40 10]/Function 6 0 R>>", [func])


def type4():
    data = b"".join(bytes([f]) + xy(*p) + rgb(*c) for f, p, c in [
        (0, (20, 20), RED), (0, (180, 30), GREEN), (0, (40, 180), BLUE), (1, (180, 180), YELLOW), (2, (195, 100), RED)])
    return shaded(stream("/ShadingType 4/BitsPerFlag 8" + MESH, data))


def type5():
    data = b""
    for j, row in enumerate([(RED, GREEN, BLUE), (YELLOW, RED, GREEN), (BLUE, YELLOW, RED)]):
        for i, c in enumerate(row):
            data += xy(20 + 80 * i + 10 * j, 20 + 80 * j - 8 * i) + rgb(*c)
    return shaded(stream("/ShadingType 5/VerticesPerRow 3" + MESH, data))


# Twelve boundary points with bulging sides, in the order of table 85.
BOUNDARY = [(30, 30), (10, 70), (60, 120), (30, 170), (80, 195), (120, 140), (170, 170),
            (150, 130), (195, 80), (170, 30), (130, 5), (70, 60)]


def type6(function=False):
    data = b"\x00" + b"".join(xy(*p) for p in BOUNDARY)
    if not function:
        return shaded(stream("/ShadingType 6/BitsPerFlag 8" + MESH, data + rgb(*RED) + rgb(*GREEN) + rgb(*BLUE) + rgb(*YELLOW)))
    entries = MESH.replace("0 1 0 1 0 1]", "0 1]") + "/Function<</FunctionType 2/Domain[0 1]/N 3/C0[1 1 0]/C1[0 0 1]>>"
    return shaded(stream("/ShadingType 6/BitsPerFlag 8" + entries, data + bytes([0, 128, 255, 128])))


def type7():
    inner = [(40, 60), (60, 160), (170, 150), (110, 40)]
    data = b"\x00" + b"".join(xy(*p) for p in BOUNDARY + inner) + rgb(*RED) + rgb(*GREEN) + rgb(*BLUE) + rgb(*YELLOW)
    return shaded(stream("/ShadingType 7/BitsPerFlag 8" + MESH, data))


# Two overlapping squares, for what applies to them as one or one by one.
SQUARES = "1 0 0 rg 20 20 110 110 re f 0 0 1 rg 70 70 110 110 re f"
FORM = "/Type/XObject/Subtype/Form/BBox[0 0 200 200]"
GROUP = "/Group<</S/Transparency/CS/DeviceRGB>>"
BACK = "0 0.8 0 rg 0 90 200 40 re f "


def form(content, entries=GROUP):
    return stream(FORM + entries, content.encode())


def group(state, entries=GROUP):
    return pdf(BACK + "/G gs /F Do", "/ExtGState<</G<<%s>>>>/XObject<</F 5 0 R>>" % state, [form(SQUARES, entries)])


def mask(subtype, content, extra=""):
    gray = "/Group<</S/Transparency/CS/DeviceGray>>"
    resources = "/ExtGState<</G<</SMask<</S/%s/G 6 0 R%s>>>>>>/XObject<</F 5 0 R>>" % (subtype, extra)
    return pdf(BACK + "/G gs /F Do", resources, [form(SQUARES), form(content, gray)])


# Two gray levels and an area left to the backdrop.
LEVELS = "0.75 g 20 20 80 160 re f 0.25 g 100 20 40 160 re f"

def matte():
    """An image of one colour preblended with a red matte, faded left to right."""
    m, c, n = (1, 0, 0), (0, 0.4, 1), 64
    alphas = bytes(round(x * 255 / (n - 1)) for x in range(n))
    row = bytes(round((m[k] + a / 255 * (c[k] - m[k])) * 255) for a in alphas for k in range(3))
    image = "/Type/XObject/Subtype/Image/Width %d/Height 1/BitsPerComponent 8" % n
    return pdf("q 160 0 0 160 20 20 cm /I Do Q", "/XObject<</I 5 0 R>>",
               [stream(image + "/ColorSpace/DeviceRGB/SMask 6 0 R", row),
                stream(image + "/ColorSpace/DeviceGray/Matte[1 0 0]", alphas)])


FONT_FILE = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"


def text_clip(mode):
    """Stripes seen through large letters, in the font `pdfsvg` draws with."""
    from fontTools.ttLib import TTFont
    font = TTFont(FONT_FILE)
    unit = font["head"].unitsPerEm
    cmap, hmtx = font.getBestCmap(), font["hmtx"]
    widths = " ".join(str(round(hmtx[cmap[c]][0] * 1000 / unit)) for c in range(65, 91))
    data = open(FONT_FILE, "rb").read()
    objects = ["<</Type/Font/Subtype/TrueType/BaseFont/DejaVuSans/Encoding/WinAnsiEncoding/FirstChar 65/LastChar 90/Widths[%s]/FontDescriptor 6 0 R>>" % widths,
               "<</Type/FontDescriptor/FontName/DejaVuSans/Flags 32/FontBBox[-1021 -463 1793 1232]/ItalicAngle 0/Ascent 928/Descent -236/CapHeight 729/StemV 80/FontFile2 7 0 R>>",
               stream("/Length1 %d" % len(data), data)]
    stripes = " ".join("%d 0.4 %d rg 0 %d 200 10 re f" % (i % 2, 1 - i % 2, 10 * i) for i in range(20))
    content = "q 0.8 g BT /F 90 Tf 10 110 Td %d Tr (AO) Tj 0 -90 Td (BZ) Tj ET %s Q 0 g 90 5 20 8 re f" % (mode, stripes)
    return pdf(content, "/Font<</F 5 0 R>>", objects)


# Profiles of the machine (Debian's `icc-profiles` and `icc-profiles-free`).
RGB_PROFILE = "/usr/share/color/icc/compatibleWithAdobeRGB1998.icc"
CMYK_PROFILE = "/usr/share/color/icc/ISOcoated_v2_bas.ICC"


def icc():
    """Patches in two ICC spaces, far enough from the device spaces to tell."""
    rgbs = [(0, 1, 0), (1, 0, 0), (0, .6, .8), (.2, .5, .2)]
    cmyks = [(1, 0, 0, 0), (0, 1, 0, 0), (1, 1, 0, 0), (0, 0, 0, 1)]
    content = "/R cs " + " ".join("%g %g %g sc %d 100 50 100 re f" % (*c, 50 * i) for i, c in enumerate(rgbs))
    content += " /K cs " + " ".join("%g %g %g %g sc %d 0 50 100 re f" % (*c, 50 * i) for i, c in enumerate(cmyks))
    objects = [stream("/N 3", open(RGB_PROFILE, "rb").read()), stream("/N 4", open(CMYK_PROFILE, "rb").read())]
    return pdf(content, "/ColorSpace<</R[/ICCBased 5 0 R]/K[/ICCBased 6 0 R]>>", objects)


def default_cmyk():
    """`DeviceCMYK` patches under a `DefaultCMYK`. (Poppler does not use an
    output intent's profile here, so that has no case.)"""
    cmyks = [(1, 0, 0, 0), (0, 1, 0, 0), (1, 1, 0, 0), (0, 0, 0, 1)]
    content = " ".join("%g %g %g %g k %d 0 50 200 re f" % (*c, 50 * i) for i, c in enumerate(cmyks))
    resources = "/ColorSpace<</DefaultCMYK[/ICCBased 5 0 R]>>"
    return pdf(content, resources, [stream("/N 4", open(CMYK_PROFILE, "rb").read())])


CASES = {"icc": icc,
         "default-cmyk": default_cmyk,
         "text-clip": lambda: text_clip(7),
         "group-alpha": lambda: group("/ca 0.5"),
         "group-blend": lambda: group("/BM/Multiply"),
         "mask-luminosity": lambda: mask("Luminosity", LEVELS),
         "mask-backdrop": lambda: mask("Luminosity", LEVELS, "/BC[0.5]"),
         "mask-alpha": lambda: mask("Alpha", "0 g 40 40 100 130 re f"),
         "mask-per-object": lambda: pdf(
             BACK + "/G gs " + SQUARES, "/ExtGState<</G<</SMask<</S/Luminosity/G 5 0 R>>>>>>",
             [form(LEVELS, "/Group<</S/Transparency/CS/DeviceGray>>")]),
         "type1": type1, "type4": type4, "type5": type5, "type6": type6,
         "type6-function": lambda: type6(True), "type7": type7}
# The most pixels, of 100, that may differ plainly: edges are smoothed differently.
LIMIT = 3.0
# Pages that are one image, drawn into this square: `pdfsvg` has no image
# pixels, so ours is `pdfimg`'s, put in place.
IMAGE_CASES = {"matte": (matte, (20, 20, 160))}


def image_page(base, size, square):
    x, y, side = square
    subprocess.run([binary("pdfimg"), base + ".pdf", "1", "1", base + ".ppm"], check=True, capture_output=True, timeout=120)
    scale = size[0] / SIZE
    page = Image.new("RGB", size, (255, 255, 255))
    picture = Image.open(base + ".ppm").convert("RGB").resize((round(side * scale),) * 2, Image.NEAREST)
    page.paste(picture, (round(x * scale), round((SIZE - y - side) * scale)))
    page.save(base + "-ours.png")


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp(prefix="pdfzig-render-")
    os.makedirs(out, exist_ok=True)
    svg = binary("pdfsvg")
    failed = 0
    cases = list(CASES.items()) + [(name, make) for name, (make, _) in IMAGE_CASES.items()]
    for name, make in cases:
        base = os.path.join(out, name)
        with open(base + ".pdf", "wb") as f:
            f.write(make())
        subprocess.run(["pdftoppm", "-r", str(DPI), "-png", "-singlefile", base + ".pdf", base + "-poppler"], check=True, timeout=120)
        a = Image.open(base + "-poppler.png").convert("RGB")
        if name in IMAGE_CASES:
            image_page(base, a.size, IMAGE_CASES[name][1])
        else:
            with open(base + ".svg", "wb") as f:
                subprocess.run([svg, base + ".pdf", "1"], stdout=f, check=True, timeout=120)
            subprocess.run(["inkscape", base + ".svg", f"--export-width={a.size[0]}", f"--export-height={a.size[1]}",
                            f"--export-filename={base}-ours.png"], check=True, capture_output=True, timeout=600)
        b = Image.open(base + "-ours.png").convert("RGB")
        bands = ImageChops.difference(a, b).split()
        worst = ImageChops.lighter(ImageChops.lighter(bands[0], bands[1]), bands[2]).histogram()
        pixels = a.size[0] * a.size[1]
        plain = 100 * sum(worst[25:]) / pixels
        mean = sum(i * n for i, n in enumerate(worst)) / pixels
        # A blank page would match a blank page.
        white = ImageChops.difference(a, Image.new("RGB", a.size, (255, 255, 255))).convert("L").histogram()[0]
        inked = 100 - 100 * white / pixels
        ok = plain <= LIMIT and inked > 5
        failed += not ok
        print(f"{'ok ' if ok else 'BAD'} {name:16} differ {plain:5.2f}%  mean {mean:5.2f}  painted {inked:4.1f}%")
    print(f"{len(cases) - failed} of {len(cases)} alike; files in {out}")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
