# Plan for the missing features

Status: **accepted** by the maintainer, 2026-11-27, after 0.4.0. What is missing today is
in `docs/architecture.md`, "Not supported". What the viewer must do is in
`docs/HANDOFF-viewer.md`.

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
   stages left over, and then what was listed as "later", now in the order below.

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

Sizes are relative, and are guesses until the design is written:
**S** like link targets, **M** like forms and bookmarks in new documents, **L** like all of
page operations, **XL** several times that.

## Stage 0: measure

| Item | Size | Notes |
|---|---|---|
| Say what was left out: `DisplayList.incomplete` gains a set of reasons | S | Also lets the viewer tell its user why a page looks wrong |
| Report the rest: soft masks, groups, overprint, clipping text modes, annotations without appearance, JBIG2, unmapped text, vertical fonts, XFA | S | Detection only |
| A survey program in `test/tools/`: for a list of files, how many use each | S | Prints counts, no file contents |

`/usr/share` is mostly TeX manuals and understates scans, office files and forms, so the
survey also runs on a sample of the maintainer's collection.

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
| **JBIG2 images** | **13%**: pdf-zig cannot decode them |
| Overprint set | 13% (it rarely changes what a screen shows) |
| Text without known Unicode | 9% |
| A form | 5% |
| An annotation or field without an appearance | 3% |
| Transparency groups that matter, soft masks, `/Matte` | 4%, 3%, 1% |
| Signed | under 1% (15 files, all `adbe.pkcs7.detached`) |
| Text clipping, vertical text, mesh shadings, XFA | under 0.5% each |

**Later:** this counted JBIG2 in main images only; see stage 4. pdf-zig now decodes most of
it.

**What it meant for the order:** JBIG2 was the most common thing pdf-zig cannot show in
this sample, ahead of forms. The viewer may already decode it itself: its code read
`/JBIG2Globals` when last looked at (whether it decodes JBIG2 was not checked).

## Stage 1: forms

**Progress:** done are appearances made while rendering (decision 0004), list box
appearances when filled, comb dividers, multiple selection, reset and flatten. Open: the
font items, and two matters of style that real files showed: made appearances ignore the
bevelled and inset border styles, and place text taller than its box a little higher than
Poppler and MuPDF do. The pressed appearance stays dropped from filled fields on purpose: kept,
it would show the old value while the field is pressed.

| Item | Size | Viewer work |
|---|---|---|
| **Make missing appearances while rendering** (12.5.5, 12.7.3.3), without changing the file: text and choice fields, check boxes and radio buttons, then markup, shape and note annotations; honour `NeedAppearances` | M | none |
| List box appearances (also fixes `setChoice` leaving none), comb dividers, keep the pressed appearance | S | none |
| Multiple selection, reset, flatten | M | to offer them |
| Symbol and ZapfDingbats encodings and widths (check marks use them), MacExpertEncoding, `a_b` ligature names | S | none |
| Type 3 `d1`: ignore colour inside such glyphs | S | none |

The first item is mostly a restructuring: the code that makes appearances in `form.zig`
and `annot.zig` writes into an edit today, and must also be able to feed the interpreter.
Forms in other scripts than WinAnsi are filled with an embedded font (done in stage 2).

## Stage 2: creating documents (stage B of 0003)

Design: `docs/decisions/0005-drawing-content.md`. **Progress:** B1 (new pages, built-in fonts, images, document information), B2 (stamps on
existing pages), B3 (embedded TrueType fonts) and B4 (forms and text boxes in an embedded
font) are done, and so is carrying document information, page labels and
attachments into new documents (decision 0016).

| Item | Size |
|---|---|
| On new pages: paths, colours, transparency, text in the standard 14 fonts, JPEG and raw images | L |
| The same on top of existing pages (watermarks, page numbers, the invisible text layer of a scan) | M |
| Embed TrueType fonts, with a Unicode map and subsetting; then forms and text boxes in any script | L |
| Document information in new documents, and carrying it, page labels and attachments over (done, decision 0016) | M |

## Stage 3: signatures

Design: `docs/decisions/0006-signatures.md` (accepted). **Progress:** S1 was released in
0.7.0. 0.8.0 has the rest: S2 (the verifier interface and `pdf_openssl`), S3
(`docs/decisions/0008-signer-trust.md`: certificate chains, revocation and trusted time
stamps) and creating signatures (0007). Nobody but its author has reviewed it; the
maintainer decided that releases go on with a notice saying so (0006).

| Step | Size | Notes |
|---|---|---|
| S1: list signatures: who is claimed, which bytes each covers, what changed afterwards (12.8) | M | no cryptography; releasable on its own |
| S2: integrity, through a verifier interface and an optional OpenSSL module | L | check the license combination first |
| S3: the signer's chain and revocation | L | what to trust is the caller's decision |
| Create signatures | XL | design: `docs/decisions/0007-creating-signatures.md` (accepted); built, in 0.8.0 |

This is security code: a wrong "valid" is worse than no answer. Zig's
`std.crypto.Certificate` is not safe for data from a PDF (see 0006). S2 and S3 should be
reviewed by someone else before they are called ready.

## Stage 4: scans

| Item | Size | Notes |
|---|---|---|
| JBIG2 decoding | L | arithmetic coding built; see below |
| What else the survey finds in scanned files | | measured (below); decoding speed improved |

JPEG, JPX and CCITT scans work today (the viewer's codec decodes the first two).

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

### JBIG2

**Decided (the maintainer, 2026-11-29): pdf-zig gets its own JBIG2 decoder.** The input
is hostile and the format's decoders have a record of serious flaws, so it needs limits
on size and work, bounds checks that stay in every build mode, and fuzzing. The design is
`docs/decisions/0009-jbig2-decoder.md` (accepted; **steps 1 to 3 are in 0.9.0**; step 4 is put off), which also records that the
current T.88 and ITU's conformance data can be had, and what the sampled books use: in
598 with JBIG2 (corrected count), only arithmetic coding, mostly symbol dictionaries with
text regions.

The options that were weighed:

- **Use `jbig2dec`:** not recommended. It is packaged as AGPL
  ([AlmaLinux](https://git.almalinux.org/rpms/jbig2dec/raw/branch/c10s/jbig2dec.spec)),
  which would put stricter terms on what ships with it. Its own license file has to be
  read before any decision, and this is not legal advice.
- **Write a decoder** from ITU-T T.88 (chosen): fits the project.
- **Leave it to the viewer**, as with JPEG and JPX today.

## Stage 5: Asian text

Design: `docs/decisions/0010-asian-text.md` (accepted; one release for steps A, B and C).

The maintainer's decision (2026-11-28): this follows stage 4, and the stages are done
**in order**. The items are under "Text" below: predefined CJK CMaps with their data as
an optional module, and vertical writing. What else the stage takes in is to be settled
when it starts.

## Stage 6: what earlier stages left over

The maintainer's decision (2026-11-30). Gathered here; each stage's section above has the
detail.

| From | Left over |
|---|---|
| 1: forms | ~~Symbol and ZapfDingbats encodings and widths, MacExpertEncoding, `a_b` ligature names~~ (done, decision 0012); ~~ignoring colour inside Type 3 `d1` glyphs~~ (done, decision 0013); ~~bevelled and inset borders~~ (done, decision 0014); ~~where text taller than its box goes~~ (done, decision 0015) |
| 2: new documents | ~~Carrying document information, page labels and attachments over~~ (done, decision 0016) |
| 3: signatures | Long-term signatures (PAdES B-LT and B-LTA, decision 0007). Also the limits that 0007 and 0008 record, to be looked at again: no Ed25519 signing, and the chain limit of RFC 5035 is not enforced. **An outside review and a check of PAdES conformance need others than the author;** sending files to a validator needs the maintainer's permission |
| 4: scans | JBIG2's Huffman and MMR coding, halftones and rarer parts (decision 0009, step 4); less memory for large sets of symbols; whatever else stage 4's survey leaves open |
| 5: Asian text | Whatever it leaves open |

## After stage 6

In this order. **Design first** where an item changes the display list or is large.

### Pages look right

| Item | Size | Viewer work |
|---|---|---|
| ~~Function-based and mesh shadings (8.7.4.5, types 1 and 4 to 7). Proposal: turn all five into one list of coloured triangles~~ done (0021) | L | **yes**: draw triangles |
| ~~Transparency groups and soft masks (11.4, 11.6.5): new commands that begin and end a group and name its mask~~ done (0021) | L | **yes, the larger part** |
| ~~`Matte` of image soft masks~~ done (0021) | S | none |
| Colour: hand ICC profiles to the viewer; read default colour spaces and output intents | M | **yes** to use a profile |
| Overprint and transfer settings: pass them on | S | optional |
| ~~Text clipping modes 4 to 7~~ done (0021) | S | **yes**: clip to glyph shapes |

**Design first**, covering both libraries' sides: these change the display list, and the
viewer must then handle the new cases (it will: answer 5). A colour management engine
inside pdf-zig is not proposed.

### Other text

Vertical writing and the predefined CJK CMaps are stage 5; the rest of this table comes
here.

| Item | Size | Notes |
|---|---|---|
| Vertical writing (`WMode 1`, `W2`, `DW2`; 9.7.4.3), in layout, extraction and the display list | M | viewer work to place glyphs |
| Predefined CJK CMaps (9.7.5.2), `usecmap`, and Unicode through the collections' UCS2 maps (9.10.2) | M to L | needs Adobe's data, see below |
| `ActualText` (14.9.4) | S to M | |
| Right-to-left text: first test real files, then decide | S, then unknown | |
| Reading order from the tagged structure (14.8) | L | later, only if wanted |

**Data.** Adobe publishes [the CMaps](https://github.com/adobe-type-tools/cmap-resources)
and [the PDF mapping resources](https://github.com/adobe-type-tools/mapping-resources-pdf)
under BSD-3-Clause, which can ship with an LGPL library. The CMaps that `poppler-data`
installs here are about 12 MB as text; packed they would be much smaller (not measured).
Choices: a separate module that a program opts into (proposed), always built in, or
loaded by the caller from files.

**What the collection shows (2026-12-01).** All 30,126 files, at most 10 pages of each,
counted with Poppler's `pdffonts` and `pdftotext`; only counts were kept. A composite
font is in 23% of the files, almost all `Identity-H` with Latin text, and 374 (1.2%) have
one without `ToUnicode`. Chinese, Japanese or Korean text is in 166 files (0.55%). **A
predefined CMap is used by 15 files (0.05%), all with fonts that are not embedded and no
`ToUnicode`:** 11 by a Unicode map, 8 by Big Five, 3 by Shift-JIS, 2 vertical. 84 files
use `Identity-V`. A sample of 2,000 found 3 files with CJK fonts and 3 with vertical
writing. So for this collection the stage is rare: its worth is for files elsewhere.

### Around the page

| Item | Size |
|---|---|
| ~~Title, author and the other document information~~ (done, 0016); XMP metadata (14.3) | S |
| ~~Page labels (12.4.2)~~ (done, 0016) | S |
| ~~List and extract attachments~~ (done, 0016) | S |
| Viewer preferences and the opening destination (no actions are run) | S |
| Layers: list and toggle them; visibility expressions and automatic usage rules (8.11.4) | M |

These are independent and cheap. Any of them can move ahead if the viewer needs it.

### Editing and security

| Item | Size | Notes |
|---|---|---|
| Bookmarks: rename, move, add under a parent | S | |
| Annotations: shapes, lines, stamps, links; change colour, place and size; remove replies with their parent | M | |
| Compare generation numbers in references | S | check against damaged files first |
| Write encrypted files (AES-256), then edit them | M each | |
| Owner password; embedded-file crypt filter (`/EFF`) | S | |
| Password normalization (NFKC) | S to M | about 77 KB of tables unpacked; the viewer could do it instead |
| Certificate (public-key) encryption (7.6.4) | L | needs CMS parsing and private key decryption |

A damaged file can already be rewritten by importing its pages into a new document, which
keeps what 0003 lists.

## Stage 7: the rest of the standard

The maintainer's decision (2026-12-01): what was "not planned" can be done once the stages
above are through. **Each item needs its own design first,** and none is committed to yet.
The question for each is whether pdf-zig does it, or reads and hands it to the viewer.

| Item | Notes |
|---|---|
| **JavaScript** (form calculations, validation and formatting; actions) | The maintainer will not write an engine, and chose **QuickJS-ng** (2026-12-01): C, MIT, no dependencies, `v0.18.0` of 2026-11-01. Its core is five files of about 72,000 lines (`quickjs.c`, `libregexp.c`, `libunicode.c`, `dtoa.c`, `cutils.c`), built from our own `build.zig` after a `zig fetch`, as an optional module like `pdf_openssl`. **Without `quickjs-libc.c`,** which holds file, process and network access. [mitchellh/zig-quickjs-ng](https://github.com/mitchellh/zig-quickjs-ng) does the same build in about 30 lines. The engine is the smaller part: the larger is Acrobat's object model (`app`, `doc`, `event`, `util`, fields). **pdf.js's scripting** (Apache-2.0, about 133 KB of JavaScript in `src/scripting_api`, made to run in QuickJS) is one way to get it: the host side, the messages and the licence need reading first (decision to come). **Licence (the maintainer, 2026-12-01):** the library stays LGPL-2.0-or-later (since 2026-12-07: 2.1-or-later with the Simple Library Usage Exception). Code under Apache-2.0 goes only into an opt-in module, built by a build option, and a program that builds it distributes the whole under version 3 of the licence, as with `pdf_openssl` (decision 0006). Not legal advice. A sandbox without files or network, and limits on memory and time, are required: such scripts are hostile input |
| Actions | Read them all and report them as data; the viewer runs them. Which ones pdf-zig could run itself (`ResetForm`, `Hide`, `SetOCGState`) is for the design |
| Playing media: sound, movies, screen, 3D and rich media | pdf-zig lists them and hands out the embedded stream and its type and options; the viewer plays them (the maintainer: ffmpeg and the like) |
| XFA forms | A separate form technology, large; deprecated in PDF 2.0 (not checked) |
| Decoding JPEG and JPX | Today the viewer's codec does it. JPEG is the smaller task; JPX is large, like JBIG2 was. "Can we roll it ourselves?" first |
| A colour management engine | A large task; the viewer can use a library for the profiles it is handed meanwhile |
| Redaction | Needs its own proposal: removing content safely means rewriting content streams and pruning resources, and a half-done version is worse than none |
| Document structure extras | Page transitions, thumbnails, article threads, portfolios, document parts, associated files |
| Print production | Trapping, OPI, printer's marks, PDF/X |
| Standards profiles | Checking, and then creating, PDF/A and PDF/UA files |

Before the designs, a chapter-by-chapter table of the standard against pdf-zig (supported,
partly, planned, not yet considered) would replace the lists in this file and in
`docs/architecture.md`.

## Proposed releases

| Release | Contents |
|---|---|
| 0.5.0 | Stage 0 and stage 1: survey and forms |
| 0.6.0 | Stage 2: creating documents (released; carrying information over is still open) |
| 0.7.0 | Stage 3, step S1: listing signatures (released) |
| 0.8.0 | The rest of stage 3: verifying (S2 and S3) and **creating** signatures, with the flatten fix (released) |
| 0.9.0 | Stage 4: scans: JBIG2 decoding (released 2026-12-01) |
| 0.10.0 | Stage 5: Asian text: vertical writing, predefined CMaps, Unicode for CJK fonts (prepared, not yet released) |
| after that | Stage 6: leftovers |
| later | The items after stage 6, in their order, then stage 7 |

Version numbers are a guess; a stage may need more than one release.
