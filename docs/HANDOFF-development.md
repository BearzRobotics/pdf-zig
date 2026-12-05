# Handoff: continuing work on pdf-zig

For the next Claude (or person) who works on the library. Written 2026-12-05, at the
release of 0.11.0. For the viewer's side see `HANDOFF-viewer.md`.

## State

- **Released:** 0.11.0 (2026-12-05), stage 6 part one: Symbol/ZapfDingbats/MacExpert fonts (0011,
  0012), the `d1` colour rule (0013), border styles (0014), field text margin (0015), document
  information, page labels and attachments (0016), and long-term signatures: `validation.needed`,
  `dss.add` / `validation.add`, `sign.documentTimeStamp`, `validation.level` and the example
  `pdfvalidate` (0017). Releases so far: see `docs/CHANGELOG.md`. **Releases need the
  maintainer's approval each time**; approval for one does not cover the next.
- **Owed:** the safeguard-removal check for 0012 parts 2 and 3 was not run (the machine was
  short of memory). The 19 changes are in `test/tools/mutants-expert.py`:
  `python3 test/tools/mutate.py test/tools/mutants-expert.py`. Add a test for each that is
  `NOT CAUGHT` (or show that it cannot differ in effect), then update the note in
  `docs/decisions/0012-symbol-and-expert-fonts.md`. Also open: the three CJK files of decision
  0010 (not investigated), and the two open points at the end of decision 0017 (VRI key input,
  extension declaration for `/DSS`).

## How to work

- **Zig 0.17.1.** `zig build test` (add `-Dopenssl=true` for `pdf_openssl`, `-Dcjk=true` for
  `pdf_cjk`; the latter fetches Adobe's data into `zig-pkg/`, which is git-ignored).
  `zig fmt --check build.zig src examples test` must be clean. Examples are in `zig-out/bin`.
- **Matrix before a release:** tests in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall, with
  and without `-Dopenssl=true -Dcjk=true`, from the unpacked release archive, and
  `scripts/test-musl.sh` (Alpine container, needs docker). The target is 64-bit musl and glibc;
  OpenSSL 3.5 LTS only.
- **Release recipe:** commit the work; a "Docs: changelog for X" commit; a "Version X" commit
  (`build.zig.zon`); `git archive --format=tar.gz --prefix=pdf-X/ -o pdf-X.tar.gz HEAD`; test the
  unpacked archive in all modes and on musl; push; `gh release create vX pdf-X.tar.gz --target
  <HEAD> --notes-file notes.md`; download the asset and `cmp` it. Release notes keep the
  notice that the security has **not** been vetted or reviewed, and say what was not checked.
- **Comparing with other programs:** `test/tools/` (see its README): `textcheck.py`,
  `cjkcheck.py`, `verticalcheck.py` and others compare pdf-zig with Poppler and MuPDF. Compare
  letters, not words (Poppler joins words). Real-file checks on the maintainer's collection
  report **counts only**: no file names, paths or contents anywhere in the repository or in
  reports.
- **Safeguard check:** `test/tools/mutate.py`. Mutants that do not compile prove nothing; some
  changes cannot differ in effect (say so in the decision note).
- **Commits** go directly to master, end with the `Co-Authored-By` line the session gives, and
  are pushed at the end of each step the maintainer named.

## Rules that apply (also in `ai/AGENTS.md`)

- Design in `docs/decisions/` before code; update docs with the code; tests derive from the
  standard. Ask "can we write it ourselves?" before adding a dependency. Bounded resources and
  limits in every build mode. Never say tests passed unless they ran. Never call anything
  independently reviewed.
- The viewer **dkde** is a separate repository: do **not** modify it. The library leads and the
  viewer adapts; record the viewer's work in `HANDOFF-viewer.md` in the same commit.
- **Privacy:** the repository is public. Before a commit scan the staged diff for home or
  collection paths, e-mail addresses, private keys, certificates, fonts and bitmaps. pdf-zig
  makes no network requests. Do not upload files to online validators. Data from Adobe and
  others stays out of the repository (fetched at build time, with its notice).
- Do not use `rm -rf` with wildcards. Only kill processes whose working directory is this
  repository, and check `ps` after timeouts (a test binary can outlive its build).

## Things learned

- `packed` is a Zig keyword (the `Layer` tag is `fixed`). Zig 0.17 has no `**` operator and
  puts fetched packages in `zig-pkg/`; a lazy dependency is fetched only when the build asks.
- Poppler and MuPDF both leave the vertical position vector unscaled by `Tz`; pdf-zig does too.
- Poppler writes vertical presentation forms (U+FE10..) where pdf-zig writes the base character
  from Adobe's maps. That is deliberate (decision 0011).
- A sample of 500 books: 0.8% lose over 1% of their letters against Poppler; the causes left
  are Identity-H fonts without `ToUnicode` and unsupported encryption.
