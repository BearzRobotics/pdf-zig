#!/usr/bin/env python3
# usage: rtlcheck.py LIST. Which files have right-to-left text (Hebrew, Arabic and
# their presentation forms), and whether `pdftext -raw` and poppler's
# `pdftotext -raw` agree on it. Prints counts only: no names, paths or text.
# Words whose letters are the reverse of one of poppler's are a sign of visual
# order (the text stored as drawn, left to right) where logical order is meant.
import collections, re, subprocess, sys
from common import binary, file_list

RTL = re.compile("[֐-ࣿיִ-﷿ﹰ-﻿]")
WORD = re.compile(r"\w+")

def run(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return r.stdout.decode("utf8", "replace") if r.returncode == 0 else None

exe = binary("pdftext")
seen = with_rtl = refused = poppler_only = same = other = reversed_files = 0
mine_words = ref_words = common_words = 0
for f in file_list(sys.argv[1]):
    seen += 1
    mine = run(["nice", "-n", "10", exe, "-raw", f])
    if mine is None:
        refused += 1
        continue
    if not RTL.search(mine):
        # Poppler might find some that pdf-zig does not.
        continue
    with_rtl += 1
    ref = run(["pdftotext", "-raw", "-enc", "UTF-8", f, "-"])
    if ref is None or not RTL.search(ref):
        poppler_only += 1
        continue
    m = collections.Counter(w for w in WORD.findall(mine.lower()) if RTL.search(w))
    r = collections.Counter(w for w in WORD.findall(ref.lower()) if RTL.search(w))
    both = sum((m & r).values())
    mine_words += sum(m.values())
    ref_words += sum(r.values())
    common_words += both
    if (m - r) or (r - m):
        other += 1
        flipped = sum(1 for w in (m - r) if w[::-1] in r)
        if flipped > len(m - r) / 2:
            reversed_files += 1
    else:
        same += 1
print(f"files {seen} refused {refused} with-rtl {with_rtl} poppler-finds-none {poppler_only}")
print(f"same-words {same} differ {other} mostly-reversed {reversed_files}")
print(f"rtl-words pdf-zig {mine_words} poppler {ref_words} common {common_words}")
