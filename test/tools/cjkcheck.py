#!/usr/bin/env python3
"""Compares the text of pdf-zig with Poppler's and MuPDF's for every predefined CMap.

For each name of ISO 32000-1 table 118 a PDF is made with a font that is not
embedded, `Encoding /<name>` and the right Adobe collection, showing every code the
CMap (and those it adds to) maps, one code to a line. The text of each program
is compared code by code.

    cjkcheck.py CMAP_RESOURCES_DIR [NAME ...]

Needs pdftotext and mutool, and pdf-zig built with `-Dcjk=true` (`zig-out/bin/pdftext`,
or the directory in PDFZIG_BIN). Prints counts only.
"""
import difflib, os, re, subprocess, sys, tempfile, collections

NAMES = """GB-EUC-H GB-EUC-V GBpc-EUC-H GBpc-EUC-V GBK-EUC-H GBK-EUC-V GBKp-EUC-H GBKp-EUC-V GBK2K-H GBK2K-V
UniGB-UCS2-H UniGB-UCS2-V UniGB-UTF16-H UniGB-UTF16-V B5pc-H B5pc-V HKscs-B5-H HKscs-B5-V ETen-B5-H ETen-B5-V
ETenms-B5-H ETenms-B5-V CNS-EUC-H CNS-EUC-V UniCNS-UCS2-H UniCNS-UCS2-V UniCNS-UTF16-H UniCNS-UTF16-V
83pv-RKSJ-H 90ms-RKSJ-H 90ms-RKSJ-V 90msp-RKSJ-H 90msp-RKSJ-V 90pv-RKSJ-H Add-RKSJ-H Add-RKSJ-V EUC-H EUC-V
Ext-RKSJ-H Ext-RKSJ-V H V UniJIS-UCS2-H UniJIS-UCS2-V UniJIS-UCS2-HW-H UniJIS-UCS2-HW-V UniJIS-UTF16-H
UniJIS-UTF16-V KSC-EUC-H KSC-EUC-V KSCms-UHC-H KSCms-UHC-V KSCms-UHC-HW-H KSCms-UHC-HW-V KSCpc-EUC-H
UniKS-UCS2-H UniKS-UCS2-V UniKS-UTF16-H UniKS-UTF16-V""".split()
DIRS = ["Adobe-Japan1-7", "Adobe-GB1-6", "Adobe-CNS1-7", "Adobe-Korea1-2", "Adobe-KR-9"]


def ordering(name):
    if name.startswith(("GB", "UniGB")): return "GB1"
    if name.startswith(("B5", "HKscs", "ETen", "CNS", "UniCNS")): return "CNS1"
    if name.startswith(("KSC", "UniKS")): return "Korea1"
    return "Japan1"


def read(res, name):
    for d in DIRS:
        p = os.path.join(res, d, "CMap", name)
        if os.path.exists(p):
            return open(p, encoding="latin-1").read()
    raise SystemExit("no CMap " + name)


def codes(res, name, seen=()):
    """The (code, nbytes) pairs that the CMap and those it adds to map, from the text alone."""
    t = read(res, name)
    out = set()
    m = re.search(r"/(\S+)\s+usecmap", t)
    if m and m.group(1) not in seen:
        out |= codes(res, m.group(1), seen + (name,))
    for blk in re.findall(r"begincidrange(.*?)endcidrange", t, re.S):
        for a, b, _ in re.findall(r"<([0-9a-fA-F]+)>\s*<([0-9a-fA-F]+)>\s*(\d+)", blk):
            n = len(a) // 2
            lo, hi = int(a, 16), int(b, 16)
            if n <= 2:
                out |= {(c, n) for c in range(lo, hi + 1)}
    for blk in re.findall(r"begincidchar(.*?)endcidchar", t, re.S):
        for a, _ in re.findall(r"<([0-9a-fA-F]+)>\s*(\d+)", blk):
            if len(a) // 2 <= 2:
                out.add((int(a, 16), len(a) // 2))
    return out


def pdf(name, cs):
    # One code a line. A Tj of one code each, down the page, in pages of 50 lines.
    pages = [cs[i:i + 50] for i in range(0, len(cs), 50)]
    objs = []
    kids = " ".join("%d 0 R" % (6 + 2 * i) for i in range(len(pages)))
    objs.append("<< /Type /Catalog /Pages 2 0 R >>")
    objs.append("<< /Type /Pages /Kids [%s] /Count %d >>" % (kids, len(pages)))
    objs.append("<< /Type /Font /Subtype /Type0 /BaseFont /Fake-%s /Encoding /%s /DescendantFonts [4 0 R] >>" % (name, name))
    objs.append("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /Fake-%s /CIDSystemInfo << /Registry (Adobe) /Ordering (%s) /Supplement 6 >> /DW 1000 /FontDescriptor 5 0 R >>" % (name, ordering(name)))
    objs.append("<< /Type /FontDescriptor /FontName /Fake-%s /Flags 4 /FontBBox [0 -200 1000 800] /ItalicAngle 0 /Ascent 800 /Descent -200 /CapHeight 700 /StemV 80 >>" % name)
    for i, pg in enumerate(pages):
        body = "BT /F1 10 Tf 10 1000 Td 12 TL\n" + "".join(
            "<%s> Tj T*\n" % ("%0*X" % (2 * n, c)) for c, n in pg) + "ET"
        objs.append("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 1100] /Contents %d 0 R /Resources << /Font << /F1 3 0 R >> >> >>" % (7 + 2 * i))
        objs.append("<< /Length %d >>\nstream\n%s\nendstream" % (len(body), body))
    out = b"%PDF-1.7\n"
    offs = []
    for i, o in enumerate(objs):
        offs.append(len(out))
        out += ("%d 0 obj\n%s\nendobj\n" % (i + 1, o)).encode("latin-1")
    x = len(out)
    out += ("xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)).encode()
    for o in offs:
        out += ("%010d 00000 n \n" % o).encode()
    out += ("trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, x)).encode()
    return out


def lines(cmd):
    r = subprocess.run(cmd, capture_output=True, timeout=600)
    t = r.stdout.decode("utf-8", "replace").replace("\f", "")
    return [l for l in t.split("\n") if l.strip() != ""]


def main():
    res = sys.argv[1]
    names = sys.argv[2:] or NAMES
    bin_ = os.environ.get("PDFZIG_BIN", "zig-out/bin")
    tot = collections.Counter()
    tmp = tempfile.mkdtemp()
    for name in names:
        cs = sorted(codes(res, name))
        path = os.path.join(tmp, name + ".pdf")
        open(path, "wb").write(pdf(name, cs))
        ours = lines([os.path.join(bin_, "pdftext"), "-raw", path])
        pop = lines(["pdftotext", "-raw", path, "-"])
        mu = lines(["mutool", "draw", "-q", "-F", "txt", "-o", "-", path])
        mu = [l.rstrip() for l in mu]
        # Lines of nothing (spaces and the like) are dropped by each program, so the
        # lists are compared as sequences and the lines that differ are counted.
        def compare(a, b):
            sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
            same = sum(x.size for x in sm.get_matching_blocks())
            ex = [(a[i1:i2][:2], b[j1:j2][:2]) for tag, i1, i2, j1, j2 in sm.get_opcodes() if tag != "equal"][:3]
            return same, ex
        if name.endswith("V"):
            # Vertical text comes out in columns, not a line to a code: compare the
            # characters, as multisets.
            def bag(ls):
                return collections.Counter("".join(ls).replace(" ", ""))
            def same_of(a, b):
                return sum((bag(a) & bag(b)).values())
            same_p, ex_p = same_of(ours, pop), []
            same_m, ex_m = same_of(ours, mu), []
        else:
            same_p, ex_p = compare(ours, pop)
            same_m, ex_m = compare(ours, mu)
        print("%-18s codes %6d | lines ours %6d poppler %6d mupdf %6d | same as poppler %6d, as mupdf %6d" % (
            name, len(cs), len(ours), len(pop), len(mu), same_p, same_m))
        for label, ex in (("poppler", ex_p), ("mupdf", ex_m)):
            for a, b in ex:
                print("      vs %s: ours %r, theirs %r" % (label, a, b))
        tot["codes"] += len(cs); tot["poppler"] += same_p; tot["mupdf"] += same_m
    print("total codes %d, same as poppler %d, as mupdf %d" % (tot["codes"], tot["poppler"], tot["mupdf"]))


main()
