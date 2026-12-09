#!/usr/bin/env python3
# usage: icccheck.py DIRECTORY_OF_PROFILES OUTPUT_DIRECTORY
# For each ICC profile found, makes a page that fills squares in an ICCBased
# space with it, and compares the colours pdf-zig gives (through `pdfsvg`) with
# those of Little CMS (through Pillow), both to sRGB with the media-relative
# intent and black point compensation.
# Profiles are used where they are and are not copied.
# Exit status: 0 every compared profile is within LIMIT, 1 otherwise.
import collections, glob, io, itertools, os, re, struct, subprocess, sys, zlib
from PIL import Image, ImageCms
from common import binary

# The most a channel may differ for any colour, of 255. The two interpolate
# tables differently (multilinear here, tetrahedral there).
LIMIT = 6
# Profiles that differ by more, and why.
COARSE = "few table points: the interpolations differ between them, and agree at them"
ONE_TABLE = "only a perceptual table: Little CMS compensates only for an intent with a table of its own"
KNOWN = {"ISO22028-2_ROMM-RGB.icc": ONE_TABLE, "PRMG_RGB-sRGB_based.icc": ONE_TABLE,
         "Probev1_ICCv2.icc": COARSE, "Probev1_ICCv4.icc": COARSE, "CGATS001Compat-v2-micro.icc": COARSE, "ps_cmyk.icc": COARSE, "gray_to_k.icc": COARSE,
         "ITUR_2100_PQ_FULL.ICC": "HDR curves above 1: clipped here as ICC.1 10.18 says, not by Little CMS"}
SPACES = {b"GRAY": (1, "L", 33), b"RGB ": (3, "RGB", 6), b"CMYK": (4, "CMYK", 4)}


def pdf(profile, n, colours):
    content = ["/C cs"]
    for i, c in enumerate(colours):
        content.append(" ".join(f"{v / 255:.6f}" for v in c) + f" scn {i % 20 * 10} {i // 20 * 10} 9 9 re f")
    data = zlib.compress(profile)
    content = "\n".join(content).encode()
    bodies = [b"<</Type/Catalog/Pages 2 0 R>>", b"<</Type/Pages/Kids[3 0 R]/Count 1>>",
              b"<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 4 0 R/Resources<</ColorSpace<</C[/ICCBased 5 0 R]>>>>>>",
              b"<</Length %d>>\nstream\n%s\nendstream" % (len(content), content),
              b"<</N %d/Filter/FlateDecode/Length %d>>\nstream\n%s\nendstream" % (n, len(data), data)]
    out, offsets = b"%PDF-1.7\n", []
    for i, body in enumerate(bodies, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n%s\nendobj\n" % (i, body)
    xref = len(out)
    out += b"xref\n0 6\n0000000000 65535 f \n" + b"".join(b"%010d 00000 n \n" % o for o in offsets)
    return out + b"trailer\n<</Size 6/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % xref


def main():
    source, out = sys.argv[1], sys.argv[2]
    os.makedirs(out, exist_ok=True)
    svg = binary("pdfsvg")
    srgb = ImageCms.createProfile("sRGB")
    counts = collections.Counter()
    worst = []
    for path in sorted(glob.glob(os.path.join(source, "**", "*"), recursive=True)):
        if not path.lower().endswith((".icc", ".icm")):
            continue
        profile = open(path, "rb").read()
        # Link, abstract and named-colour profiles are not colour spaces.
        if len(profile) < 132 or profile[12:16] in (b"link", b"abst", b"nmcl") or profile[16:20] not in SPACES:
            counts["not for this"] += 1
            continue
        n, mode, steps = SPACES[profile[16:20]]
        colours = list(itertools.product([round(i * 255 / (steps - 1)) for i in range(steps)], repeat=n))[:400]
        try:
            transform = ImageCms.buildTransform(ImageCms.ImageCmsProfile(io.BytesIO(profile)), srgb, mode, "RGB",
                                                renderingIntent=ImageCms.Intent.RELATIVE_COLORIMETRIC, flags=ImageCms.Flags.NOOPTIMIZE | ImageCms.Flags.BLACKPOINTCOMPENSATION)
        except ImageCms.PyCMSError:
            counts["Little CMS cannot"] += 1
            continue
        picture = Image.new(mode, (len(colours), 1))
        picture.putdata([c if n > 1 else c[0] for c in colours])
        theirs = list(ImageCms.applyTransform(picture, transform).get_flattened_data())
        file = os.path.join(out, "profile.pdf")
        open(file, "wb").write(pdf(profile, n, colours))
        drawn = subprocess.run([svg, file, "1"], capture_output=True, check=True, timeout=60).stdout.decode()
        ours = [tuple(map(int, m)) for m in re.findall(r'fill="rgb\((\d+),(\d+),(\d+)\)', drawn)]
        assert len(ours) == len(colours), (path, len(ours))
        info = subprocess.run([binary("pdfsurvey"), file], capture_output=True, timeout=60)
        if b"omits:color_profile" in info.stdout:
            counts["not used by pdf-zig"] += 1
            print(f"unused  {os.path.basename(path)} (version {profile[8]})")
            continue
        difference = [max(abs(a - b) for a, b in zip(x, y)) for x, y in zip(ours, theirs)]
        counts["compared"] += 1
        worst.append((max(difference), sum(difference) / len(difference), os.path.basename(path), mode))
    worst.sort(reverse=True)
    for most, mean, name, mode in worst[:20]:
        print(f"{'ok ' if most <= LIMIT else 'kn ' if name in KNOWN else 'BAD'} {name:44} {mode:5} most {most:3}  mean {mean:5.2f}")
    over = sum(1 for w in worst if w[0] > LIMIT and w[2] not in KNOWN)
    for name in sorted({w[2] for w in worst if w[0] > LIMIT and w[2] in KNOWN}):
        print(f"known: {name}: {KNOWN[name]}")
    print(f"{counts['compared']} compared, {over} unexplained over {LIMIT}; {dict(counts)}")
    sys.exit(1 if over or not counts["compared"] else 0)


if __name__ == "__main__":
    main()
