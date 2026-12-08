# 0010: Asian text and vertical writing

Status: **accepted** by the maintainer, 2026-12-01, with the answers under "Questions". Being
built. It is stage 5 of `docs/ROADMAP.md`, which follows 0009 (JBIG2); stage 6 follows it.

## What the maintainer has said

- Stage 5 is Asian text, after scans (2026-11-28). The data of Chinese, Japanese and Korean
  character maps is **an optional module** (roadmap, answer 3).
- The library comes first and DKDE will adapt to it (2026-11-30): a change to the display
  list is fine if `docs/HANDOFF-viewer.md` says what the viewer must do.
- The library stays LGPL-2.0-or-later (2026-12-01). **Later (2026-12-07):** the licence is now `LGPL-2.1-or-later WITH Simple-Library-Usage-exception`. Data under Adobe's BSD-3-Clause may be
  shipped with it, and **its notice goes with it.**

## Problem

What pdf-zig does today (`src/font.zig`, `src/interp.zig`, `src/text.zig`):

- A composite font whose `/Encoding` is a **predefined CMap** other than `Identity-H` and
  `Identity-V` is read as if every code were its own CID. Two-byte codes happen to work
  for the Unicode maps; Shift-JIS, EUC, Big Five and GBK codes give the wrong CIDs, widths
  and glyphs.
- **Vertical writing** (`WMode 1`, named by a CMap ending in `V` or an embedded one) is
  placed horizontally. `/W2` and `/DW2` are not read. `omissions.vertical_text` says so.
- Unicode comes from `/ToUnicode` only. A font with none, which is how Chinese, Japanese
  and Korean fonts that are not embedded are usually written, has no text: it cannot be
  searched or copied, and a viewer cannot pick a substitute font from it.
- A CMap that says `usecmap` is not followed.

## What the collection shows

All 30,126 files of the maintainer's collection, at most 10 pages of each, counted with
Poppler's `pdffonts` and `pdftotext` (2026-12-01; only counts were kept); and a sample of
2,000 with `pdfsurvey`:

| Found | Files |
|---|---|
| A composite font | 6,970 (23.1%), nearly all `Identity-H` over Latin text |
| `Identity-V` | 84 (0.28%) |
| Chinese, Japanese or Korean text | 166 (0.55%) |
| **A predefined CMap** | **15 (0.05%)**: all with fonts that are not embedded and no `ToUnicode` |
| Of those: a Unicode map (UCS2 or UTF16), Big Five, Shift-JIS, vertical | 11, 8, 3, 2 (names can overlap) |
| A composite font without `ToUnicode` | 374 (1.2%) |
| In the sample of 2,000: a Chinese, Japanese or Korean font, vertical writing | 3 each, none a predefined CMap |

So for this collection the stage is **rare**, and what exists is mostly vertical writing
and fonts not embedded. The design is for PDF files in general, which come from Asian
publishers more than books do.

## What the standard says

ISO 32000-1:2008, read 2026-12-01:

- **9.7.5.2, table 118:** the predefined CMaps by name, for Chinese (Simplified and
  Traditional), Japanese and Korean, each a horizontal (`-H`) and a vertical (`-V`) form.
  `UCS2` names are UCS-2 and `UTF16` names UTF-16BE, both big-endian.
  *PDF 2.0 (ISO 32000-2) may add names: it has not been read.*
- **9.7.4.3:** vertical metrics. `DW2 [v w1]` (default `[880 -1000]`) gives the vertical
  component of the **position vector** and of the **displacement vector**; the position
  vector's horizontal part is half the glyph's width. `W2` gives them per CID, as
  `c [w1 vx vy ...]` or `c_first c_last w1 vx vy`. The glyph is drawn so that its vertical
  origin, the horizontal origin plus the position vector, is where the text position is.
- **9.4.4:** after a glyph, `ty = (w1 - Tj/1000) * Tfs + Tc + Tw` in vertical mode, and
  `tx = 0`. Horizontal scaling `Th` scales the glyph's shape, not the advance.
- **9.10.2:** for a composite font with a predefined CMap (not Identity) **or whose CIDFont
  uses Adobe-GB1, -CNS1, -Japan1 or -Korea1:** the code goes to a CID by the font's CMap,
  and the CID to Unicode by the CMap `<Registry>-<Ordering>-UCS2`.
  `ToUnicode` has priority over this.

## Sources of data

Both are Adobe's, under **BSD-3-Clause**, with a notice that must be kept:

- [`adobe-type-tools/cmap-resources`](https://github.com/adobe-type-tools/cmap-resources),
  release `20231115`: the CMaps from code to CID, per collection (`Adobe-Japan1-7/CMap/`
  and so on, 67 files for Japan1). Also `Adobe-KR-9`, `Adobe-Manga1-0` and
  `Adobe-Identity-0`, which are not in table 118.
- [`adobe-type-tools/mapping-resources-pdf`](https://github.com/adobe-type-tools/mapping-resources-pdf),
  `pdf2unicode/`: `Adobe-CNS1-UCS2`, `Adobe-GB1-UCS2`, `Adobe-Japan1-UCS2`,
  `Adobe-Korea1-UCS2` and `Adobe-KR-UCS2`: the CID to Unicode CMaps that 9.10.2 names.
- For comparison only: **Poppler** and **MuPDF** read the same data from `poppler-data`
  (12 MB as text on the development machine, about 385,000 map entries) and their own.

## Proposal

Three steps, each worth releasing alone. **A needs no data,** and `Identity-V`, which is
the more common in the collection, needs only A.

### A. Vertical writing (core)

- **Font:** read `/W2` and `/DW2`; `Font` gets the vertical metrics of a CID (`w1`, `vx`,
  `vy`), the default `[880 -1000]` and `vx = w0 / 2`. A vertical font is one whose
  `/Encoding` is a CMap named `...-V` or whose CMap stream says `/WMode 1`. Both are read
  now; neither is acted on.
- **Placement** (`interp.zig`): per 9.4.4, with `tx = 0`. `Tc` and `Tw` go into `ty` and
  `Th` does not scale the advance. A `TJ` adjustment moves along `y`.
- **Display list:** `display.Glyph` gains **`y`**, where `x` is already: the offset of the
  glyph's horizontal origin from the run's start, in text space, **with the position
  vector taken off** (`x = -vx*size*th/1000`, `y = running ty - vy*size/1000`). `Text`
  gains `vertical`. A viewer that draws every glyph at `(x, y)` is right for both modes;
  today it assumes `y = 0`. `omissions.vertical_text` is no longer set.
- **Text** (`text.zig`): a vertical run writes downward: its glyphs form **columns that
  are read from the right to the left**, each from the top down. The extractor already
  groups by writing direction in whole degrees; a vertical run is the new case of a
  direction that does not match the glyphs' own. Boxes for selection follow the glyphs.

### B. Predefined CMaps (data module)

- **An interface** like the verifier's and the judge's: `cmap.Provider`, a program's or
  module's answer to "the CMap of this name", with `Document.Options.cmaps` to give it. It
  returns static data, so nothing is copied. Without one, behaviour is today's and
  **`omissions.cmap` says** that a predefined CMap was read as the identity.
- **`pdf_cjk`,** an optional module behind `-Dcjk=true`, is such a provider. It holds
  **table 118's names and the CMaps they `usecmap`,** and no more: not the UTF-8 and
  UTF-32 variants, which no PDF may name, and not `Adobe-Manga1` or `-KR` unless the PDF
  2.0 table lists them (to read).
- **Where the bytes come from:** `build.zig` fetches `cmap-resources` as a **lazy
  dependency** pinned by hash, and a small generator, written in Zig and using
  `cmap.parse`, turns the text CMaps into one packed table. **No blob goes into git,** and
  the release archive stays small. A program that builds with `-Dcjk=true` needs the
  fetch once (`zig fetch` caches it).
- **The packed form:** entries of fixed size, sorted, so a lookup is a binary search over
  static memory and needs no allocation: per CMap its code space ranges, then runs of
  `(first code, last code, first CID)`, and the name of the CMap it `usecmap`s. Eight
  bytes an entry would make the whole about 3 MB (385,000 entries; **an estimate, to be
  measured**). The vertical CMaps are short: they add to their horizontal ones.
- **`usecmap`** is followed in embedded CMaps and in these, to a depth of 8, without a
  cycle. An embedded CMap that names a predefined one gets it from the provider.
- **Notice:** Adobe's `LICENSE.md` is part of the module's package and its documentation,
  as its terms require.

### C. Unicode, and what viewers need to pick a font

- `pdf_cjk` also holds `Adobe-*-UCS2` (the generator reads them from
  `mapping-resources-pdf`, a second lazy dependency).
- `Font.glyphs` fills `Glyph.text` as 9.10.2 says: `ToUnicode` first, then
  code to CID to Unicode, for a predefined CMap **or** a descendant in one of the four
  collections (which finds Unicode for `Identity-H` fonts of those collections too).
- `Font` gets **`collection`**: registry, ordering and supplement from `/CIDSystemInfo`,
  and whether the font is embedded, so that a viewer can choose a system font for
  `Adobe-Japan1` and draw by `Glyph.text`.

### Not in this stage

- Choosing and drawing a substitute font: the viewer's, from `collection` and `text`.
- Shaping, ruby, line breaking, word breaks for search, and Unicode folding of full-width
  and half-width forms (a viewer's search can do the last).
- Right-to-left text (roadmap: first test real files).
- Embedding CFF and OpenType fonts (stage 2's list).

## Limits and safety

Embedded CMaps and `/W2` come from the file: both keep their limits (`CMap.max_entries`,
`max_spaces`, the length of `/W` and `/W2`), a `usecmap` chain has a depth, and a loop is
refused. Vertical metrics that are not finite numbers are the default. The packed data is
ours and trusted, but lookups check their bounds in every build mode like everything else.

## Testing

- **Differential, over whole code spaces:** a generated PDF for each predefined CMap holds
  every code of its code space in a string, with a font that is not embedded. Poppler's
  `pdftotext` and MuPDF's `mutool` give the Unicode they find for each code; pdf-zig's
  must agree wherever they agree with each other, and the rest is looked at by hand. This
  tests the map data, the CID to Unicode step and the code length rules at once.
- **From the standard:** the `W2` example of 9.7.4.3 (CID 120 at `(0, -1000)` with
  position vector `(250, 772)`), the default `DW2`, and the `ty` formula.
- **Positions:** vertical text with known metrics, against `pdftotext -bbox` for the
  boxes and the columns' order, and the real files of the collection with vertical text.
- **The collection:** the 15 files with predefined CMaps and the 84 with `Identity-V`,
  compared with Poppler's text.
- Each safeguard removed in turn, every allocation failing, fuzzing of `/W2` and of CMaps
  with `usecmap`, all build modes and musl, as in 0009.

## Alternatives

| Option | For | Against |
|---|---|---|
| **A module that builds its data from Adobe's release** (proposed) | no blob in git; small archive; the generator is tested | the build needs a fetch with `-Dcjk=true`; the generator is code to keep |
| Commit the packed table | builds offline | about 3 MB in git for good, and again at each Adobe update |
| The caller supplies CMap files | no data to ship | every program must find and keep 12 MB; they differ |
| Always built in | nothing to enable | about 3 MB in every program, for 0.05% of this collection |

## Viewer work (for `docs/HANDOFF-viewer.md`)

- **A:** draw every glyph at `(x, y)`; the display list gains `Glyph.y` and `Text.vertical`.
- **B and C:** build with the module if Asian text matters; pick a system font by
  `Font.collection` where the font is not embedded, and draw by `Glyph.text`; show
  `omissions.cmap` where the module is not there.

## Questions for the maintainer (settled 2026-12-01)

**Answers:** 1. as proposed. 2. **A, B and C in one release.** 3. as proposed. 4. yes. And:
viewer code is not changed here; the library is made as good as it can be and the viewer
adapts.

1. **Data:** build the module's data from Adobe's release as a lazy dependency (proposed),
   or commit the packed table?
2. **Order:** A, then B, then C (proposed), each released alone, or all three in one release?
3. **Maps:** table 118's names and their `usecmap` bases, **and** whatever PDF 2.0 adds once
   read; no UTF-8, UTF-32, Manga or Identity-UTF16 (proposed)?
4. **The display list:** `Glyph.y` and `Text.vertical`, as above?

## As built

### Step A: vertical writing (2026-12-02)

`src/font.zig` (`/DW2`, `/W2`, `Font.verticalMetrics`), `src/interp.zig` (placement),
`src/display.zig` (the new fields), `src/text.zig` (columns), `src/vertical_tests.zig`.
It follows the proposal, with these points that the text did not say:

- **`Glyph` also has `origin_x` and `origin_y`,** the position vector, so that a viewer
  that draws another font's glyph can place it by the pen: pen = `(x + origin_x * size,
  y + origin_y * size)`. Text extraction uses the pen to put glyphs in columns.
- **`Tz` does not scale the position vector.** The standard says that horizontal scaling
  applies to "the horizontal coordinate in text space", which could also mean the vector
  (so the scaled glyph stays centred on its column). **Poppler and MuPDF both leave the
  vector alone** (same ink boxes in a test page with `Tz 75`), so pdf-zig does: files are
  drawn against what readers do. The shape is scaled; the advance is not (9.4.4).
- **A page that mixes vertical and horizontal text** is read one direction at a time: the
  existing rule that groups glyphs by writing direction, now with downward as one. Poppler
  orders by position instead. Left as it is.
- A `/W` or `/W2` list that reaches 200,000 entries now stops the whole parse (it stopped
  only the inner list before, so later entries of other kinds were still read).

**Checked:**

- The tests (`src/vertical_tests.zig`): the `/W2` example of 9.7.4.3, the defaults of
  `/DW2`, the formulas of 9.4.4 with `Tc`, `Tz` and `TJ` (and 9.3.2: a negative `Tc`
  widens vertical text), which fonts are vertical, columns and boxes, a rotated page, and
  hostile `/DW2` and `/W2` (short, mistyped, 400-digit numbers, reversed ranges, 200,000
  entries and more).
- **Against Poppler and MuPDF** (`test/tools/verticalcheck.py`): a page with DejaVu Sans
  embedded as a CIDFont, drawn by each; the ink of each column lies within a pixel at 144
  dpi, with a `/W2` entry for one glyph, `Tc`, `Tz` and a `TJ` number. Poppler's text for
  the same page has the same columns in the same order.
- Each safeguard removed in turn: a test fails for each of 29, after tests were added for
  the ones that first slipped through (the limit on a list, the pen position, a glyph with
  no vertical advance, and numbers that do not fit a float).
- **The collection:** 86 of its 30,126 files have a vertical composite font (compared
  with Poppler's `pdftotext -raw`, characters only, at most 10 pages of each, counts
  only). In 84 the characters differ, and what differs is Japanese text that Poppler
  extracts and pdf-zig does not (hiragana, katakana, punctuation): **fonts without
  `ToUnicode`, which steps B and C are for.** What pdf-zig extracts and Poppler does not
  is small: bullets, soft hyphens, middle dots, a few full stops. **The order of vertical
  text in real files is therefore not yet compared;** it needs the Unicode of step C.
- Debug tests pass. The full set (all build modes, musl) runs before the release.

### Step B: predefined CMaps (2026-12-02)

`src/cmap.zig` (`Provider`, `Packed`, `Mapping`, `resolve`, `pack`), `src/font.zig`,
`src/document.zig` (`Options.cmaps`), `src/cjk/` (module `pdf_cjk`), `build.zig`,
`src/predefined_tests.zig`, `src/cjk/cjk_tests.zig`. As proposed, with these points:

- **`usecmap` and `/WMode`** are now read from every CMap, embedded ones too. An embedded
  CMap may add to a predefined one (it finds it through the provider). A font is vertical
  if its CMap says `/WMode 1`, or its name ends in `V` as before.
- **A chain of CMaps** (`Mapping`) holds at most 9 (`max_chain` 8 beyond the first); a
  name met twice, a name the provider does not have, or no provider ends it with
  `missing` set. The first CMap with an entry wins, and the code space is that of all.
- **`Document.Options.cmaps`** is the provider; without it (or with a name it lacks) the
  codes are read as CIDs as before, and **`omissions.cmap`** is set. `Font.cmap_missing`
  says it of one font.
- **`pdf_cjk`** (`-Dcjk=true`) holds the 59 CMaps of table 118 and those they add to
  (about 1 MB). `src/cjk/generate.zig` reads Adobe's `cmap-resources` 20231115, a lazy
  dependency fetched only with the option, and writes the data at build time; nothing of
  Adobe's is in the repository. Codes of each length are stored as sorted runs
  (`first code, span, first CID`) and found by binary search without allocating.
  CIDs past 65535 are dropped, since no glyph has one. **Adobe's licence text
  (BSD-3-Clause) is in the data and `pdf_cjk.notice()` returns it: a program that includes
  the module must carry it.**
- Not in the data, as decided: UTF-8, UTF-32, Manga and Identity-UTF16 CMaps, and
  `Identity-H` and `-V` (they need none).

**Checked:** `zig build test -Dcjk=true` compares the data with a parse of Adobe's own
text, for every one- and two-byte code of every name in table 118 (with its chain), and
the ends of every longer range; spot values taken from the files; the vertical maps differ
from the horizontal in a small number of codes. Fonts, chains, loops, missing names and
the omission are tested with a provider of the tests' own. Debug tests pass; the full
set runs before the release.

### Step C: Unicode and the collection (2026-12-02)

`src/font.zig` (`Font.collection`, the lookup in `glyphs`), `src/cmap.zig`
(`Provider.unicode`), `src/cjk/` (the data), `build.zig`, `examples/`,
`test/tools/cjkcheck.py`. As proposed, with these points:

- **`Provider.unicode(ordering, cid)`** gives the UTF-8 text of a CID of `Adobe-<ordering>`
  (`Japan1`, `GB1`, `CNS1`, `Korea1`, `KR`). `Glyph.text` is filled from it when there is no
  `ToUnicode` entry, the font is composite, its `/CIDSystemInfo` is Adobe's and one of those
  five, and the CID is not 0. **Not when the font's CMap was missing:** the CIDs are then only
  the codes, and text from them would be wrong.
- **`Font.collection`** (`registry`, `ordering`, `supplement`, `embedded`, `isAdobeCjk()`) is
  read from the descendant's `/CIDSystemInfo`; null if it has none.
- **The data** is a second lazy dependency, `adobe-type-tools/mapping-resources-pdf` pinned at
  a commit, read by the same generator: for each CID, its text. `pdf_cjk` is now 1.8 MB, and
  `notice()` carries both of Adobe's licence texts.

**Checked:**

- `zig build test -Dcjk=true`: every CID of every collection against the `-UCS2` file, and
  values from a separate parse of the files in another language.
- `test/tools/cjkcheck.py`: for each of the 59 names, a PDF with a font that is not embedded,
  showing every code the CMap maps, one to a line. Horizontal maps: the same text as MuPDF for
  97 to 100% of the codes and as Poppler for about 94 to 97%; the differences are choices of the
  mapping tables (such as U+2212 or a hyphen). Vertical maps, as sets of characters: 97 to 99%.
- **The collection** (counts only, at most 10 pages of each): the 86 files with vertical fonts
  have the same text as Poppler's up to normalisation (it writes presentation forms and
  non-breaking hyphens), and **the order of vertical text matches Poppler's in all 86** (at
  least 0.99 alike over the first 6,000 characters). Of the 15 files with predefined CMaps, 9 have
  the same characters, 3 differ by under 1%, and 3 differ by more (letters
  that the two programs map differently). **Not investigated further (2026-12-05):** the collection is
  not at hand, and `cjkcheck.py`, which compares every code of every predefined CMap, shows that such
  differences are choices of the mapping tables, not errors; a book with CJK text will be looked at if one turns up.
  **Looked again (2026-12-07):** 100,000 files of the collection as it is now (read-only, counts only,
  `pdffonts` on the first 10 pages) held 6 with a predefined CMap, built with `-Dcjk=true`. All 6 have
  the same letters and digits as Poppler up to NFKC. Without normalisation, 4 are the same or differ by
  one variation selector. The other 2 differ where pdf-zig writes `_`, `-` and U+3001 for Poppler's
  U+0332, U+2011 and U+FE11, and one of them has 4 more U+2018 than Poppler (not investigated).
  Which files the first 3 were is not known, so they were not matched against these.
- Each safeguard of steps B and C removed in turn: tests were added for nine that slipped
  through (the WMode value, merging of runs whose CIDs are not adjacent, no text for a missing
  CMap or CID 0, the registry and the ordering list, an empty `/CIDSystemInfo`). Two changes
  cannot differ in effect and were left: a limit on a merged run's span (removed, since CIDs
  end at 65535) and the code space of a parsed layer.
- Debug tests pass. The full set runs before the release.
