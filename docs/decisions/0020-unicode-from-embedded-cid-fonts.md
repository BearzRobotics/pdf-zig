# 0020: Text from composite fonts that have no ToUnicode

Status: **built** (2026-12-06). The first of the small items after the scans (0019).

## Problem

A composite (Type 0) font with `Identity-H` or `Identity-V` and no `/ToUnicode` has codes that are CIDs
and CIDs that are glyph numbers (or reach them by `/CIDToGIDMap`). Nothing in the PDF says what
character a glyph is, so `Glyph.text` is empty and the text of the page is lost. Of the 30,126 files of
the collection 374 (1.2%) have such a font, and in a sample of 500 books it is one of the two causes
left of text that is far from Poppler's (the other is encryption). Poppler gets this text, when it does,
from the font program itself.

## What the program can say

1. **TrueType** (`FontFile2`, and `OpenType` in `FontFile3`): the `cmap` table maps characters to
   glyphs, so reading it backwards gives each glyph's character. Many subsets keep a Unicode `cmap`
   because the writer made one for the viewer's sake. A subset that dropped it says nothing there.
2. **`post` table, format 2**: glyph names, which go to Unicode by the Adobe Glyph List, the forms
   `uniXXXX` and `uXXXX` to `uXXXXXX`, and ligature names (`f_f_i` is `ffi`; a suffix after `.` is cut).
3. **Name-keyed CFF** (`FontFile3` `CIDFontType0C` or `OpenType`, whose Top DICT has no `ROS`): the
   charset names each glyph. `font_program.zig` already reads charsets and strings for simple fonts.
4. **CID-keyed CFF** has no names and, outside Adobe's collections (already done by 0010), nothing to
   read. Its text stays empty. That is the honest answer: no guessing from the CID.

## Proposal

- New `src/font_glyphs.zig`: `unicodeOfGlyphs(a, data) ?[]const u21`, the character of each glyph number
  (0 where the program says none), from an sfnt or a bare CFF program. Written from the OpenType
  specification (`cmap` formats 4 and 12, `post` 2) and CFF (TN #5176) only.
  - `cmap` subtables are tried in this order: (3,10) and (0,4) to (0,6) format 12, then (3,1) and
    (0,*) format 4. Several characters for one glyph: the lowest outside the private-use area and the
    controls, else the lowest. Symbol `(3,0)` and Mac `(1,0)` are not used (no Unicode in them).
  - Glyphs that the `cmap` leaves empty get their `post` name if there is one.
- **The glyph of a code:** CIDFontType2: `gidOfCid` (the `CIDToGIDMap`, Identity if absent).
  CIDFontType0 over name-keyed CFF or OpenType: the glyph is the CID. Over CID-keyed CFF: nothing.
- **Order in `Font.glyphs`:** `ToUnicode`, then Adobe's `-UCS2` map for an Adobe collection (0010),
  then this. A `ToUnicode` that does not cover a code is not mixed with the program's answer for it
  (the writer chose what the text is; if it left a hole, the hole stays), as for simple fonts.
- Computed when the font is loaded, only for a composite font that has an embedded program, and no
  `ToUnicode` or an Adobe collection that the CMaps cannot serve. Cached with the font like the rest.
- **Bounds:** the program is untrusted. Table directory at most 64 entries, every offset and length
  checked against the data; at most 65535 glyphs; `cmap` format 4 segments at most 65536, format 12
  groups at most 100,000 and each group's glyph range clipped to the glyph count; `post` names at most
  65535, a name at most 255 bytes. Work is linear in those. A damaged program gives null, not an error.
- No network and no new dependency.

## Testing

- Programs built by the tests (sfnt with `cmap` 4 and 12, `post` 2 with AGL, `uniXXXX`, `uXXXX`,
  ligature and suffixed names; a bare CFF with a name-keyed charset); the order of subtables; the
  private-use rule; the order in `Font.glyphs` against `ToUnicode` and the Adobe collections.
- PDFs made from a real TrueType font, `Identity-H`, with and without `CIDToGIDMap`, compared with
  Poppler's `pdftotext` (the independent check).
- Refusals and bounds: damaged and cut programs, loops in offsets, huge counts, glyph numbers out of
  range; every allocation failing; damaged programs by the thousand.
- Each safeguard removed in turn (`test/tools/mutants-glyphs.py`), as before.

## As built

`font_glyphs.zig` (`unicodeOfGlyphs`), `font_glyphs_mac.zig` (the 258 Macintosh standard names, which
fonts that dropped their `cmap` use for Latin text), `font_program.cffNames` and `isCidKeyed`, and
`Font.loadCidText` (the text by CID, through the `CIDToGIDMap`). Differences from the proposal:
the Macintosh names are read (the first version skipped them, and a font without `cmap` then lost its
Latin text); the guards the mutants showed redundant were removed (table and record counts, which the
data length already bounds; the CFF and `post` glyph caps, which 16-bit numbers bound); the order of
`cmap` subtables does not matter, since the lowest character wins.

**Checked:**
- **Real fonts:** PDFs made from DejaVu Sans and Liberation Sans (whole fonts, `Identity-H`, no
  `ToUnicode`, with and without a `CIDToGIDMap`, and Liberation with its `cmap` removed) give back the
  exact text. Poppler's `pdftotext` gives wrong text for all of them, so it is no check here.
- **Library sample** (read-only, counts only): of 68,000 files, 53 have an embedded composite font
  without `ToUnicode` that `pdffonts` reports. pdf-zig's text changed for 2 of them, both from none to
  the right text (about 24,000 letters each); the other 51 are unchanged, so nothing got worse.
- Tests with programs built by the tests (`cmap` formats 4 and 12, `post` 2, CFF charsets of formats
  0, 1 and ISOAdobe, OpenType); the order and rules for choosing a character; bounded work; damaged
  programs (every prefix, every byte changed, 3000 random); every allocation failing; PDF-level tests
  (`ToUnicode` used alone, the map, glyphs and CIDs out of range).
- Each safeguard removed in turn (`test/tools/mutants-glyphs.py`): all caught after tests were added
  for those the first run missed; two are equivalent (left as comments with reasons).
- The Macintosh name table equals the standard order in fontTools, checked once, outside the repository.
