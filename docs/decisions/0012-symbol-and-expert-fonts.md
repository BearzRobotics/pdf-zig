# 0012: Symbol, ZapfDingbats, MacExpertEncoding and ligature names

Status: **built** (2026-12-02 and 03). Stage 6, from the forms leftovers in `docs/ROADMAP.md`:
"Symbol and ZapfDingbats encodings and widths, MacExpertEncoding, `a_b` ligature names".
No display-list change: no viewer work, except that more glyphs have a name and a width.

## Problem

- **Symbol and ZapfDingbats** (ISO 32000-1 9.6.6.1, Annex D.5 and D.6) have encodings built
  into the fonts. Without an embedded program `Font` guessed StandardEncoding, so their text
  was wrong (a check mark in ZapfDingbats `4` read as the digit 4) and every glyph had the
  width 600.
- **MacExpertEncoding** had no table: no code had a value (`src/encoding.zig`).
- **Ligature names** such as `f_f_i` (a glyph named for the characters it joins) have no value
  in `encoding.unicodeOfName`.

## Part 1: Symbol and ZapfDingbats (built)

- `scripts/gen-symbols.py` makes `src/symbol_fonts.zig` from Adobe's Core 14 AFM files (the
  encoding code to glyph name, and the width of each glyph) and Adobe's `zapfdingbats.txt`
  (Unicode of `a1` to `a206`; Symbol's names go through the Adobe Glyph List in `src/agl.zig`).
  Adobe's copyright notice for the AFMs is in the generated file.
- `Font.symbol_font` is set for `/BaseFont` `Symbol`, `SymbolMT`, `Symbol,...` and
  `ZapfDingbats...`, when no font program is embedded. **`/Encoding` names are ignored**, as
  the standard says; `/Differences` apply, by the font's own glyph names. Widths come from the
  table unless the dictionary has `/Widths`; a glyph the table lacks gets 600.
- An embedded font with these names is read like any embedded font (decision 0011).

**Checked:** tests in `src/symbol_tests.zig` (the encoding, widths and Unicode of several glyphs
of each font, the name variants, `/Encoding`, `/Differences`, `/Widths`, an embedded font, a
name that only starts like the font's, and that the generated tables are whole); each
safeguard removed in turn (one cannot differ in effect: the old width of 600 that is now only
for an embedded symbol font).

## Part 2: MacExpertEncoding (built)

- `scripts/gen-expert.py` reads Annex D.4 of the standard's text and writes
  `src/expert_encoding.zig`: the glyph name of each of the 165 codes. The table is a fact of the
  standard (names and codes), not its text. `Base.expert` now has names and Unicode values.
- **Glyph variants have the text of their plain character.** The Adobe Glyph List puts 115 of
  the expert names (`Asmall`, `fouroldstyle`, `dollarsuperior`) in the Private Use area, where
  no program can read them. `encoding.unicodeOfName` now strips `small`, `oldstyle`,
  `superior` and `inferior` and takes the base name's value (`Asmall` is `A`, a small capital
  being a capital letter). `threequartersemdash` is U+2014 and `onefitted` is `1`. `rupiah`
  has no Unicode value and keeps the Private Use one. This applies to any font that names these
  glyphs, not only MacExpertEncoding.

## Part 3: ligature names (built)

- A glyph named for the characters it joins (`f_f_i`, `T_h`, with an optional `.suffix`) has
  the text of its parts (Adobe Glyph List specification). `encoding.textOfLigatureName` makes
  it; `Font.ligatures` holds the text of the codes that `/Differences` name this way, and
  `Glyph.text` uses it. `Font.unicode` of such a code is its first character.
- A `/ToUnicode` entry still comes first.

**Checked:** `src/expert_tests.zig` (the table's size, eight codes by their octal values in the
standard, no value in the Private Use area, the variant rule and its limits, ligature names with
suffixes, empty parts and a buffer that is too small, and a font through a PDF).
**Each safeguard removed in turn** (`test/tools/mutants-expert.py`, 19 changes; run 2026-12-05 after
being owed since the work was done): 17 were caught by the tests. Of the other two, a name that is
only a suffix (`small`) never reaches the variant rule through `unicodeOfName`, so a test of
`variantBase` itself was added (the guard stops it reading the first byte of an empty base) and the
change is now caught; and the guard against an empty part of a ligature name was redundant (an empty
part has no value anyway), so it was removed and `f__i`, `_f` and `f_` are tested to give nothing.
