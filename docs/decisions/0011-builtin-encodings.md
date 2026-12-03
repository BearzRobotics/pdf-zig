# 0011: Text from the built-in encoding of embedded fonts

Status: **built** (2026-12-02): small, with one reading, so design and code came together. It is
the first item of stage 6 (leftovers), found while checking three files of the collection
against Poppler after 0.10.0.

## Problem

An embedded Type 1 or CFF font with no `/Encoding` uses the encoding inside the font
program (ISO 32000-1 9.6.6.2). `Font` guessed Unicode for such codes from StandardEncoding
("which only the renderer reads", `src/font.zig`). TeX fonts are all of this kind: in one
file of the collection an en dash comes out as `{`, quotes as `"`, and the ligature `ffi` is
lost, where Poppler reads the program's own names.

How much it matters: of 499 files sampled, 4 (0.8%) lose more than 1% of their letters
against Poppler, and of those one is this problem. The others are a file that cannot be
decrypted, and two with Identity-H CID fonts without `ToUnicode` (see below).

## Proposal

- New `src/font_program.zig`: `encodingOf(data, kind) ?[256]u21`, the Unicode value of each
  code from the program's own encoding, or null if it uses StandardEncoding (or the
  program cannot be read).
  - **Type 1** (`FontFile`, also PFB): in the clear text before `eexec`, `/Encoding
    StandardEncoding def` or `dup <code> /<name> put` lines up to `def`.
  - **CFF** (`FontFile3` `Type1C`, and `OpenType` with a `CFF ` table is not read): the
    Encoding table (formats 0 and 1, with supplements) and the charset (formats 0 to 2, and
    ISOAdobe), names from the standard strings and the String INDEX. The predefined
    Standard and Expert encodings give null.
- Names go to Unicode by `encoding.unicodeOfName` (the Adobe Glyph List).
- `Font.loadSimple` applies it when `built_in` (an embedded symbolic font with no base
  encoding); `/Differences` still win. Only `Glyph.text` changes; widths and drawing do not.
- Limits: all reads are bounds-checked; at most 256 codes; the Type 1 scan reads at most 64 KiB
  of clear text; a CFF table that points outside the data gives null.

## Not in this change

- CID fonts without `ToUnicode` (Identity-H over a TrueType or CFF font): the glyph names in
  the program (`post` table, CFF charset) could give Unicode. Poppler's own result for
  the files seen is wrong (shifted letters), so there is nothing sound to compare with;
  left for stage 6's text items.
- Vertical presentation forms (U+FE10..): Poppler writes `︐` where pdf-zig writes the
  base character `，` from Adobe's UCS2 map. pdf-zig keeps the base character, which is what a
  search needs; recorded here so that it is not taken for a bug.

## As built

`src/font_program.zig` (`type1`, `cff`), the call in `Font.loadSimple` (`programEncoding`), and
tests in `src/font_program.zig` and `src/predefined_tests.zig`. As proposed. The program's name
wins over the guess from StandardEncoding for the codes it names; `/Differences` win over both;
a named base encoding (`/WinAnsiEncoding`) is not touched.

**Checked:**

- Tests: Type 1 raw and PFB (first segment only), `StandardEncoding`, the 64 KiB limit, the
  end at `def` or `eexec`; CFF encoding formats 0 and 1, supplements, charset formats 0 and 1,
  ISOAdobe, custom strings, the predefined encodings, damage at every length and byte; the
  DICT number forms; and a font in a PDF.
- The one file of the collection with the problem: its characters differ from Poppler's by 0.3%
  instead of 4.4% (what is left is a grave accent that Poppler keeps and pdf-zig reads as a
  left quote, and control characters).
- A sample of 500 files compared by letters: 4 (0.8%) lose more than 1% against Poppler,
  the same four before and after (the cause is something else in each).
- Each safeguard removed in turn: eight of the ten changes that compile are caught
  by a test, after tests were added for four; one cannot differ in effect (the explicit
  `StandardEncoding` check, since a table with no names gives null anyway).
- Debug tests pass; the full set runs before a release.
