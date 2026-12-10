#!/usr/bin/env python3
"""Checks that src/js/pdfjs/ holds pdf.js's scripting files unmodified (decision 0026).

    pdfjs-check.py PDFJS_SOURCE_DIR

The argument is an unpacked pdf.js source release, the one src/js/pdfjs/README.md names.
Nothing is fetched or run.
"""
import os, sys

HERE = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "src", "js", "pdfjs"))
SHARED = ["math_clamp.js", "scripting_utils.js"]


def read(path):
    with open(path, "rb") as f:
        return f.read()


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    src = os.path.join(sys.argv[1], "src")
    names = ["scripting_api/" + n for n in os.listdir(os.path.join(src, "scripting_api")) if n.endswith(".js")]
    names += ["shared/" + n for n in SHARED]
    held = [d + "/" + n for d in ("scripting_api", "shared") for n in os.listdir(os.path.join(HERE, d))]
    bad = []
    for n in sorted(set(names) | set(held)):
        if n not in held:
            bad.append("missing: " + n)
        elif n not in names:
            bad.append("not in the release: " + n)
        elif read(os.path.join(HERE, n)) != read(os.path.join(src, n)):
            bad.append("differs: " + n)
    if read(os.path.join(HERE, "LICENSE")) != read(os.path.join(sys.argv[1], "LICENSE")):
        bad.append("differs: LICENSE")
    print("\n".join(bad) if bad else f"{len(names)} files and LICENSE are the release's")
    sys.exit(1 if bad else 0)


main()
