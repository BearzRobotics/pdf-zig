#!/usr/bin/env python3
"""Compares the document information that `pdfmeta` prints with Poppler's `pdfinfo`.

    metacheck.py DIR_OR_LIST [--sample N] [--seed S]

For each file and each of Title, Author, Subject, Keywords, Creator and Producer: same text, a
difference, or present in only one. Dates are compared by whether each program has one. Prints
counts only (and writes the paths of differing files outside the repository, to the file
named by METACHECK_OUT, if set). Needs `pdfinfo` (Poppler) and `pdfmeta` (built into
`zig-out/bin`, or PDFZIG_BIN).
"""
import collections, os, random, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from common import binary, file_list

FIELDS = [("Title", "title"), ("Author", "author"), ("Subject", "subject"),
          ("Keywords", "keywords"), ("Creator", "creator"), ("Producer", "producer")]
DATES = [("CreationDate", "created"), ("ModDate", "modified")]


def parse(text):
    out = {}
    for line in text.split("\n"):
        key, sep, value = line.partition(":")
        if sep:
            out[key.strip()] = value.strip()
    return out


def one(args):
    exe, path = args
    try:
        mine = subprocess.run([exe, path], capture_output=True, timeout=60)
        ref = subprocess.run(["pdfinfo", "-enc", "UTF-8", path], capture_output=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return path, None
    if ref.returncode != 0 or mine.returncode != 0:
        return path, None
    m = parse(mine.stdout.decode("utf8", "replace"))
    r = parse(ref.stdout.decode("utf8", "replace"))
    result = {}
    for ref_key, my_key in FIELDS:
        a, b = m.get(my_key, ""), r.get(ref_key, "")
        # Poppler writes control characters as spaces and trims; it keeps trailing NULs, which are dropped here.
        a = " ".join(a.replace("\x00", " ").split())
        b = " ".join(b.replace("\x00", " ").split())
        result[ref_key] = "same" if a == b else ("only pdf-zig" if a and not b else ("only poppler" if b and not a else "differ"))
    for ref_key, my_key in DATES:
        a, b = bool(m.get(my_key)), bool(r.get(ref_key))
        result[ref_key] = "same" if a == b else ("only pdf-zig" if a else "only poppler")
    return path, result


def main():
    args = [a for a in sys.argv[1:]]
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
    counts = collections.defaultdict(collections.Counter)
    bad = []
    with ThreadPoolExecutor(6) as pool:
        for path, result in pool.map(one, [(exe, f) for f in files]):
            if result is None:
                counts["files"]["not compared"] += 1
                continue
            counts["files"]["compared"] += 1
            for key, verdict in result.items():
                counts[key][verdict] += 1
                if verdict in ("differ", "only poppler"):
                    bad.append(path)
    for key, c in counts.items():
        print("%-13s" % key, "  ".join("%s %d" % (k, v) for k, v in sorted(c.items())))
    out = os.environ.get("METACHECK_OUT")
    if out:
        open(out, "w").write("\n".join(sorted(set(bad))) + "\n")


main()
