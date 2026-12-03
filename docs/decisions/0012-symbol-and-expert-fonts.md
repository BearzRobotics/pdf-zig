# 0012: Symbol, ZapfDingbats, MacExpertEncoding and ligature names

Status: **in progress** (2026-12-02). Stage 6, from the forms leftovers in `docs/ROADMAP.md`:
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
