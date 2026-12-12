# Plan for the missing features

Status: **accepted** by the maintainer, 2026-11-27, after 0.4.0. Brought up to date 2026-12-10,
for 0.14.0: what is left comes first, then the rules and what was done. What is missing today is
in `docs/architecture.md`, "Not supported". What the viewer must do is in
`docs/HANDOFF-viewer.md`.

## Left to do

In this order, the maintainer's standing order. **Design first** where an item changes the display
list or is large. Sizes are relative and are guesses until a design is written: **S** like link
targets, **M** like forms and bookmarks in new documents, **L** like all of page operations.

### 1. Colour: done, released in 0.13.0

Decision 0022: calibrated and ICC colour converted to sRGB with black point compensation, default
colour spaces, output intents, and overprint and transfer settings passed on.

### 2. Other text

| Item | Size | Notes |
|---|---|---|
| `ActualText` (14.9.4) | S to M | done, released in 0.13.0 |
| Right-to-left text: first test real files, then decide | S, then unknown | measured (0023): 0.13% of 3000 files, no reversed order seen; nothing to do now |
| Reading order from the tagged structure (14.8) | L | done (decision 0030), not yet released |

### 3. Around the page: done, released in 0.13.0

Decision 0024: XMP, viewer preferences and the opening action, layers.

| Item | Size |
|---|---|
| XMP metadata (14.3) | S |
| Viewer preferences and the opening destination (no actions are run) | S |
| Layers: list and toggle them; visibility expressions and automatic usage rules (8.11.4) | M |

These are independent and cheap. Any of them can move ahead if the viewer needs it.

### 4. Editing and security: done, released in 0.13.0

Decision 0025: bookmark and annotation editing, generation numbers, editing and writing encrypted
files, the owner password and `/EFF`, certificate encryption (read, in `pdf_openssl`). Password
normalisation (NFKC) is the viewer's.

A damaged file can already be rewritten by importing its pages into a new document, which
keeps what 0003 lists.

### 5. Stage 7: the rest of the standard

The maintainer's decision (2026-12-01): what was "not planned" can be done once the stages
above are through. **Each item needs its own design first,** and none is committed to yet.
The question for each is whether pdf-zig does it, or reads and hands it to the viewer.

| Item | Notes |
|---|---|
| **JavaScript** (form calculations, validation and formatting; actions) | The maintainer will not write an engine, and chose **QuickJS-ng** (2026-12-01): C, MIT, no dependencies, `v0.18.0` of 2026-11-01. Its core is five files of about 72,000 lines (`quickjs.c`, `libregexp.c`, `libunicode.c`, `dtoa.c`, `cutils.c`), built from our own `build.zig` after a `zig fetch`, as an optional module like `pdf_openssl`. **Without `quickjs-libc.c`,** which holds file, process and network access. [mitchellh/zig-quickjs-ng](https://github.com/mitchellh/zig-quickjs-ng) does the same build in about 30 lines. The engine is the smaller part: the larger is Acrobat's object model (`app`, `doc`, `event`, `util`, fields). **pdf.js's scripting** (Apache-2.0, about 133 KB of JavaScript in `src/scripting_api`, made to run in QuickJS) is one way to get it: the host side, the messages and the licence need reading first (decision to come). **Licence (the maintainer, 2026-12-01):** the library stays under the LGPL (then 2.0-or-later; since 2026-12-07 2.1-or-later with the Simple Library Usage Exception). Code under Apache-2.0 goes only into an opt-in module, built by a build option, and a program that builds it distributes the whole under version 3 of the licence, as with `pdf_openssl` (decision 0006). Not legal advice. A sandbox without files or network, and limits on memory and time, are required: such scripts are hostile input |
| Actions | Read them all and report them as data; the viewer runs them. Which ones pdf-zig could run itself (`ResetForm`, `Hide`, `SetOCGState`) is for the design |
| Playing media: sound, movies, screen, 3D and rich media | pdf-zig lists them and hands out the embedded stream and its type and options; the viewer plays them (the maintainer: ffmpeg and the like) |
| XFA forms | A separate form technology, large; deprecated in PDF 2.0 (not checked). The maintainer wants it (2026-12-10). **Public samples:** the `xfa` entries of pdf.js 6.5.438's `test/test_manifest.json` link to them; keep them out of the repository. Of the 58 fetched, counted with Poppler and MuPDF, all are dynamic (`NeedsRendering`, one placeholder page), 7 also have AcroForm fields, 51 have JavaScript and a rough text search finds FormCalc in all. So they need XFA's own layout, not only its field values. The set comes from bug reports and is not a sample of forms in general |
| Decoding JPEG and JPX | The maintainer chose our own decoders (2026-12-10). **JPEG:** sequential and progressive are done (decision 0028). **JPX** is decoded too (decision 0029; checked against OpenJPEG; about 1.7 times slower, see the decision) |
| Colour management beyond the screen | Conversion to sRGB is done (0022). What is left: other output profiles, such as the screen's own or a printer's, and showing overprint |
| Redaction | Needs its own proposal: removing content safely means rewriting content streams and pruning resources, and a half-done version is worse than none |
| Document structure extras | Page transitions, thumbnails, article threads, portfolios, document parts, associated files |
| Print production | Trapping, OPI, printer's marks, PDF/X |
| Standards profiles | Checking, and then creating, PDF/A and PDF/UA files |

**Scope of the next release** (the maintainer, 2026-12-10): a core set, which is actions,
JavaScript, listing media with its data, and the cheap read-and-report items (transitions,
thumbnails, article threads, portfolios). The rest of the table comes later. JavaScript is
designed first, with the reading of actions as its first step.

**The core set is done, released in 0.14.0** (decisions 0026 and 0027).

`docs/COVERAGE.md` sets the standard against pdf-zig chapter by chapter.

### Open from finished work

- **An outside review of the security** of signatures and of the decoders, and **a check of PAdES
  conformance**, need others than the author. Sending files to a validator needs the maintainer's
  permission.
- Long-term signatures (the end of decision 0017): the input of the `VRI` key, and whether `/DSS`
  needs an extension declaration in files below PDF 2.0.
- JBIG2: colour and the template of 12 adaptive pixels are not decoded (0019).
- No viewer has yet drawn the commands of 0021, and the real files sampled held no mesh shading.

## The maintainer's answers

1. The DKDE viewer's side is done later by another Claude, from `docs/HANDOFF-viewer.md`,
   which updates it to whatever release is newest then. Display list changes are fine as
   long as that file records them. **Work on this plan does not change viewer code:** it
   is about making the library as good as it can be.
2. Priority: **forms, creating documents, signatures, scans**, in that order. Text in
   other languages comes as it comes.
3. CJK data as an optional module: yes.
4. The maintainer offered their PDF collection for the survey. Only counts are reported:
   no file names, paths or contents go into the repository.
5. (2026-11-30) **The library comes first:** build a good PDF library, and the DKDE viewer
   will be changed to whatever it needs. Viewer work does not hold back a design; it is
   still recorded in `docs/HANDOFF-viewer.md`. After stage 5 comes stage 6, what earlier
   stages left over, and then what was listed as "later", now in the order under "Left to do".

## How the plan works

- **Order:** the maintainer's priorities. The survey may change the order within them.
- **Each stage ends in something usable**, and can be released on its own.
- **Each large item gets a short design in `docs/decisions/` before code**, as 0003 did.
- **Done** means: tests taken from the standard, the existing tests in every build mode, on
  the development machine and on musl (`scripts/test-musl.sh`; the maintainer's decision,
  2026-11-28, replacing x86-linux: their distribution is 64-bit and uses musl),
  comparison with Poppler and MuPDF on real files, fuzzing, and updated docs.
  Real files matter: they found a crash in 0.4.0's form copying that no test had.
- **Viewer work** marks items that pdf-zig cannot finish alone. It draws nothing, so a
  new kind of drawing command shows only once the DKDE viewer draws it.

## Done

| Stage | What | Decisions | Released |
|---|---|---|---|
| 0: measure | `DisplayList.omissions`; the survey program | | 0.5.0 |
| 1: forms | Appearances made while rendering, list boxes, multiple selection, reset, flatten | 0004 | 0.5.0 |
| 2: new documents | Drawing on new and existing pages, embedded TrueType fonts, forms in them | 0005 | 0.5.0, 0.6.0 |
| 3: signatures | Listing; verifying, signer trust and creating | 0006 to 0008 | 0.7.0, 0.8.0 |
| 4: scans | JBIG2's own decoder (not `jbig2dec`, which is packaged as AGPL) | 0009 | 0.9.0 |
| 5: Asian text | Vertical writing, predefined CMaps and Unicode for CJK fonts (optional module `pdf_cjk`) | 0010 | 0.10.0 |
| 6: leftovers, part one | Symbol and expert fonts, Type 3 `d1`, border styles and text margins, document information, page labels and attachments, long-term signatures | 0011 to 0017 | 0.11.0 |
| 6: leftovers, part two | Ed25519 signing, the chain limit of RFC 5035, JBIG2's MMR, Huffman coding and halftones (less memory for symbols was measured and dropped), text from composite fonts without `ToUnicode` | 0018 to 0020 | 0.12.0 |
| After 6: pages look right | Mesh shadings, transparency groups and soft masks, `Matte`, text clipping | 0021 | 0.12.0 |

## Measurements

Surveys of the maintainer's collection, counts only. They say what was true on their date.

### What the survey found (2026-11-27)

A random sample of 2,000 files from the maintainer's collection of books, at most 30 pages
of each, so rare things are undercounted. Books say little about forms and signatures.
No file crashed, timed out or had a page that failed to render; 1,994 opened. Of the rest,
four need a password or an unread security handler and two are damaged files that Poppler
does not open either.

| Found | Files |
|---|---|
| Pages that are scans | 43% (31% have a text layer; the two can overlap) |
| JPEG, JPX, CCITT images | 32%, 28%, 19% |
| **JBIG2 images** | **13%**: pdf-zig could not decode them then |
| Overprint set | 13% (it rarely changes what a screen shows) |
| Text without known Unicode | 9% |
| A form | 5% |
| An annotation or field without an appearance | 3% |
| Transparency groups that matter, soft masks, `/Matte` | 4%, 3%, 1% |
| Signed | under 1% (15 files, all `adbe.pkcs7.detached`) |
| Text clipping, vertical text, mesh shadings, XFA | under 0.5% each |

**Later:** this counted JBIG2 in main images only; see the scan survey below. Much of what this
table lists as missing has since been built.

### What the survey found in scans (2026-11-30)

The same sample of 2,000 books, at most 30 pages of each. A page counted as a scan if it
shows no visible text and one image covers most of it, or several together do. On such
pages every image and its mask were decoded. **No picture was compared with another
renderer here,** except JBIG2 (decision 0009).

- 1,091 files (55%) have such pages. None of those pages failed to render or was marked
  incomplete. A few files had a smaller omission on one: unmapped text or overprint (8
  each), groups, soft masks of graphics state, `Matte` or vertical text (3 each) and text
  clipping (2).
- **Layered scans are common,** and their masks are mostly JBIG2: decoded as soft masks
  in 272 files and as explicit masks in 146.
- Main images left to the caller: JPX (535 files), JPEG (300), JBIG2 (4) and one other.
  Masks left to the caller: JPEG (5) and JPX (4). One JPEG is over `image.max_pixels`.
- 21 files, and 7 more with text, cut scans into pieces.
- **Speed:** 508 files had a JBIG2 image or mask that took over 250 ms to decode, 85 over
  1 s and 2 over 4 s; CCITT took over 250 ms in 14. Measured in ReleaseSafe with four
  files at once, so one alone may be faster. Timed alone in an optimised build, the
  slowest of 204 images took 271 ms, and **3.7 times less after the first speed-up**
  (decision 0009).
- **A correction:** JBIG2 is in about **30%** of the sample's files, not the 13% of the
  first survey, which did not see masks.

### Composite fonts and CJK (2026-12-01)

**What the collection shows (2026-12-01).** All 30,126 files, at most 10 pages of each,
counted with Poppler's `pdffonts` and `pdftotext`; only counts were kept. A composite
font is in 23% of the files, almost all `Identity-H` with Latin text, and 374 (1.2%) have
one without `ToUnicode`. Chinese, Japanese or Korean text is in 166 files (0.55%). **A
predefined CMap is used by 15 files (0.05%), all with fonts that are not embedded and no
`ToUnicode`:** 11 by a Unicode map, 8 by Big Five, 3 by Shift-JIS, 2 vertical. 84 files
use `Identity-V`. A sample of 2,000 found 3 files with CJK fonts and 3 with vertical
writing. So for this collection the stage is rare: its worth is for files elsewhere.
