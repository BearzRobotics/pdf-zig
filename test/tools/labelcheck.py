#!/usr/bin/env python3
"""Compares the page labels that `pdfmeta --labels` prints with pikepdf's (qpdf's, an independent reader).

    labelcheck.py DIR_OR_LIST [--sample N] [--seed S] [--find]

Looks at files that have page labels of their own (`page-labels:` in `pdfmeta`'s output; with
--find, scans the whole set for them first) and counts the files whose labels are all the same,
and those that differ. Counts only; the paths of differing files go to the file named by
LABELCHECK_OUT if set. Needs `pikepdf` and `pdfmeta`. (pypdf is not used: its labels carry on from
the page index after the first page of a range.)
"""
import collections, logging, os, random, subprocess, sys
logging.disable(logging.CRITICAL)
from concurrent.futures import ThreadPoolExecutor
from common import binary, file_list

try:
    import pikepdf
except ImportError:
    sys.exit("labelcheck.py needs pikepdf")


def mine(exe, path):
    r = subprocess.run([exe, path, "--labels"], capture_output=True, timeout=120)
    if r.returncode != 0:
        return None
    text = r.stdout.decode("utf8", "replace")
    if "page-labels:" not in text:
        return "none"
    return [line.partition(": ")[2] for line in text.split("\n") if line.startswith("label ")]


def one(args):
    exe, path = args
    try:
        m = mine(exe, path)
    except (OSError, subprocess.TimeoutExpired):
        return path, "error"
    if m is None:
        return path, "error"
    if m == "none":
        return path, "no labels"
    try:
        with pikepdf.open(path) as pdf:
            ref = [page.label for page in pdf.pages]
    except Exception:
        return path, "pikepdf failed"
    if ref == m:
        return path, "same"
    if len(ref) != len(m):
        return path, "different page count"
    return path, "differ"


def main():
    args = sys.argv[1:]
    n, seed = 1000, 1
    if "--sample" in args:
        i = args.index("--sample"); n = int(args[i + 1]); del args[i:i + 2]
    if "--seed" in args:
        i = args.index("--seed"); seed = int(args[i + 1]); del args[i:i + 2]
    if os.path.isdir(args[0]):
        files = sorted(os.path.join(d, f) for d, _, names in os.walk(args[0]) for f in names if f.lower().endswith(".pdf"))
    else:
        files = file_list(args[0])
    random.Random(seed).shuffle(files)
    files = files[:n]
    exe = binary("pdfmeta")
    counts = collections.Counter()
    bad = []
    with ThreadPoolExecutor(6) as pool:
        for path, verdict in pool.map(one, [(exe, f) for f in files]):
            counts[verdict] += 1
            if verdict in ("differ", "different page count"):
                bad.append(path)
    for k, v in sorted(counts.items()):
        print("%6d  %s" % (v, k))
    out = os.environ.get("LABELCHECK_OUT")
    if out:
        open(out, "w").write("\n".join(bad) + "\n")


main()
