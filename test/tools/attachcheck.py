#!/usr/bin/env python3
"""Compares the attachments that `pdfmeta --attachments` lists with those of pikepdf
(`Pdf.attachments`: qpdf's reader, an independent one) and the sizes of their data.

    attachcheck.py DIR_OR_LIST [--sample N] [--seed S]

Counts only: files with attachments, the same set of names (the name tree's keys), the same sizes of data. Paths of differing files go to the file named by ATTACHCHECK_OUT, if set. Needs `pikepdf`
and `pdfmeta`. (The `qpdf` program is not used: it could not open files on the development machine.)
"""
import collections, logging, os, random, subprocess, sys
logging.disable(logging.CRITICAL)
from concurrent.futures import ThreadPoolExecutor
from common import binary, file_list


def mine(exe, path):
    r = subprocess.run([exe, path, "--attachments"], capture_output=True, timeout=120)
    if r.returncode != 0:
        return None
    names = {}
    for line in r.stdout.decode("utf8", "replace").split("\n"):
        if line.startswith("attachment "):
            _, _, rest = line.partition(": ")
            name, _, rest = rest.partition(" | ")
            fname, _, size = rest.partition(" | ")
            names[name] = size.strip()
    return names


def reference(path):
    """name -> size of data, by pikepdf; None if it cannot open the file."""
    import pikepdf
    try:
        with pikepdf.open(path) as pdf:
            out = {}
            for key, spec in pdf.attachments.items():
                try:
                    out[key] = len(spec.get_file().read_bytes())
                except Exception:
                    out[key] = None
            return out
    except Exception:
        return None


def one(args):
    exe, path = args
    try:
        m = mine(exe, path)
    except (OSError, subprocess.TimeoutExpired):
        return path, "error"
    q = reference(path)
    if m is None or q is None:
        return path, "error"
    if not m and not q:
        return path, "no attachments"
    if set(m) != set(q):
        return path, "different names"
    for key in m:
        if m[key] != "-" and q[key] is not None and int(m[key]) != q[key]:
            return path, "different sizes"
    return path, "same"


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
            if verdict.startswith("different"):
                bad.append(path)
    for k, v in sorted(counts.items()):
        print("%6d  %s" % (v, k))
    out = os.environ.get("ATTACHCHECK_OUT")
    if out:
        open(out, "w").write("\n".join(bad) + "\n")


main()
