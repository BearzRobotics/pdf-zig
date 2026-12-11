#!/usr/bin/env python3
"""Removes one safeguard at a time and checks that a test then fails.

    mutate.py MUTANTS.py [NAME ...] [-- zig build flags]

MUTANTS.py defines `M`, a list of `(name, path, [(old, new), ...])`: in the file `path`
(relative to the repository), each `old` must occur exactly once and is replaced by `new`;
then `zig build test` runs. Verdicts: `caught` (a test failed), `NOT CAUGHT` (add a test, or
see whether the change cannot differ in effect), `COMPILE ERROR` (proves nothing: rewrite the
change so that it compiles), `PATTERN COUNT` (`old` is not there exactly once), `TIMEOUT`
(after 20 minutes, or the seconds of `MUTATE_TIMEOUT`).

Rules that cost time to learn:
- The source file is restored after each change, from a copy beside the repository's cache
  in a temporary directory; if the run is killed, check `git diff` before doing anything else.
- A timeout kills the whole process group: the test binary that `zig build` starts would
  otherwise be left running, using a core for hours.
- Do not edit the compiled sources while a run is on, and do not run it when the machine
  is short of memory (a compile of the tests takes up to about 1 GB).
- A baseline that does not compile makes every verdict false: run `zig build test` first.
"""
import os, shutil, signal, subprocess, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


def run_group(cmd, timeout):
    p = subprocess.Popen(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         text=True, errors="replace", start_new_session=True)
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        raise
    return p.returncode, out + err


def main():
    args = sys.argv[1:]
    flags = []
    if "--" in args:
        i = args.index("--")
        flags, args = args[i + 1:], args[:i]
    if not args:
        sys.exit(__doc__)
    ns = {}
    exec(open(args[0]).read(), ns)
    only = args[1:]
    keep = tempfile.mkdtemp()
    for name, path, edits in ns["M"]:
        if only and name not in only:
            continue
        target = os.path.join(ROOT, path)
        original = os.path.join(keep, "orig")
        shutil.copy(target, original)
        text = open(target).read()
        if any(text.count(old) != 1 for old, _ in edits):
            print(f"{name}: PATTERN COUNT", flush=True)
            continue
        for old, new in edits:
            text = text.replace(old, new)
        open(target, "w").write(text)
        try:
            code, out = run_group(["zig", "build", "test", "--summary", "all", *flags], int(os.environ.get("MUTATE_TIMEOUT", "1200")))
            summary = next((l for l in out.split("\n") if l.startswith("Build Summary")), "")
            if "compilation errors" in out:
                verdict = "COMPILE ERROR"
            else:
                verdict = "caught" if code else "NOT CAUGHT"
            print(f"{name}: {verdict} {summary}", flush=True)
        except subprocess.TimeoutExpired:
            print(f"{name}: TIMEOUT", flush=True)
        finally:
            shutil.copy(original, target)
    print("source restored", flush=True)


main()
