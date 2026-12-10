# Verification scripts

Not part of `zig build test`; they compare pdf-zig with poppler (`pdftotext`, `pdfinfo`,
`pdftoppm`) and fuzz it with damaged files. Build the programs first with
`zig build -Doptimize=ReleaseSafe`; the scripts use `zig-out/bin`, or the directory
in `PDFZIG_BIN`. Each exits non-zero if something failed or nothing was run.

| Script | What it does |
|---|---|
| `pagecheck.py LIST` | page count of each PDF in LIST (one path per line) against `pdfinfo` |
| `textcheck.py LIST N` | words of `pdftext -raw` against `pdftotext -raw`; prints the N worst files |
| `renderall.sh LIST` | `pdfinfo -r` on every file: renders every page and decodes images; reports crashes |
| `fuzz.py LIST FILES MUTATIONS SEED` | corrupts real files (flip, truncate, zero, delete) and runs `pdfinfo -r`, `pdfsigs`, `pdfpages`, `pdffill --flatten` and `pdfstamp`; reports crashes, hangs and damaged output |
| `sigcheck.py [LIST]` | signs files with a throwaway key and compares `pdfsigs` with poppler's `pdfsig` (needs `openssl`; uses `qpdf` if present): signatures found, bytes covered, whether that is the whole file, and with `-Dopenssl=true` whether each is intact |
| `verticalcheck.py` | draws a page of vertical text (an embedded DejaVu Sans as a CIDFont with `Identity-V`, `/W2`, `Tc`, `Tz` and `TJ`) with Poppler and with `pdfsvg` and compares where the ink of each column lies (needs fontTools, Poppler, Inkscape) |
| `cjkcheck.py CMAP_RESOURCES_DIR [NAME ...]` | for each predefined CJK CMap of ISO 32000-1 table 118, a PDF with an unembedded font showing every mapped code, with the text of `pdftext` (built with `-Dcjk=true`) against Poppler's and MuPDF's (needs `pdftotext` and `mutool`); counts and a few examples |
| `rendercheck.py [KEEP_DIR]` | pages made for one drawing feature each, rendered by Poppler and from `pdfsvg`'s output (needs Poppler, Inkscape and Pillow), compared pixel by pixel |
| `icccheck.py DIR_OF_PROFILES OUTDIR` | a fill in each ICC profile of a directory, `pdfsvg`'s colour against Little CMS (through Pillow), media-relative; the known differences are named in the script |
| `rtlcheck.py LIST` | files with Hebrew or Arabic text, and whether `pdftext` and Poppler agree on the words and not on the reverse of them; counts only |
| `pubsec-check.py PDFTEXT WORKDIR` | certificate-encrypted files made by pyHanko open with `pdftext -cert` for their recipient only |
| `mutate.py MUTANTS.py [NAME ...]` | removes one safeguard at a time (a list of text replacements) and checks that `zig build test` then fails; see its docstring for the rules; `mutants-expert.py` is the pending list for decision 0012 |
| `survey.py DIR_OR_LIST --sample N` | runs `pdfsurvey` over many files and counts which features they use, and on scanned pages decodes every image and mask (`scan:` words; use a longer `--timeout`); prints counts only, and writes the paths of failures outside the repository |

A good LIST is a large, varied set of PDFs, such as those under `/usr/share`.
