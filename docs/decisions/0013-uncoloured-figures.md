# 0013: Colour inside uncoloured glyphs and patterns

Status: **built** (2026-12-03). Stage 6, from the forms
leftovers in `docs/ROADMAP.md` ("ignoring colour inside Type 3 `d1` glyphs").

## Problem

ISO 32000-1 8.6 and 9.6.5: in a Type 3 glyph description that begins with `d1`, and in the
content stream of an uncoloured tiling pattern (PaintType 2), the glyph or pattern cell "is
executed solely to determine the shape"; its colour is the current colour at the place where it
is painted. Operators that set colour **"shall be ignored"** there (9.6.5; the list under 8.6.8
calls using them an error), and so shall images other than image masks. pdf-zig runs both with
every operator in force, so a glyph that sets its own colour (some TeX bitmap fonts, and
producers that write `d1` carelessly) is drawn in that colour, not the text colour.

## Proposal

- `Run.colors_locked`: set by `d1`, and in the cell of an uncoloured pattern. While set, these
  are skipped: `CS cs SC SCN sc scn G g RG rg K k ri sh`, and an image that is not an image
  mask (inline images too). The graphics state `gs` entries `TR TR2 BG BG2 UCR UCR2 HT` are
  not read by pdf-zig at all, so need nothing.
- It lasts to the end of the glyph (the glyph's `q`/`Q` do not end it, since the standard
  restricts "any glyph description that uses d1"), including a form it draws. A glyph shown inside
  a locked one stays locked; `type3Run` puts the caller's value back after each glyph, and `d1`
  acts only inside a glyph (`Run.in_glyph`), so a stray `d1` on a page locks nothing.
- `d0` glyphs keep their colours.
- No display-list change, so no viewer work.

## As built

`Run.colors_locked` and `Run.in_glyph` in `src/interp.zig`; tests in `src/uncoloured_tests.zig`.
As proposed, plus: a pattern with no `/PaintType` is a coloured one; a Type 3 glyph shown inside a
locked glyph stays locked (otherwise nested content could colour a glyph that must take the
text's colour).

**Checked:** tests for every colour operator class, strokes, `sh`, images and image masks (inline),
`d0` glyphs, a stray `d1` on a page, the end of the lock with the glyph, nested glyphs, and
coloured and uncoloured patterns. Each safeguard removed in turn
(`test/tools/mutants-uncoloured.py`, 17 changes): all caught, after tests were added for six.

## Not decided here

Bevelled and inset borders, and text taller than its box, are the other forms leftovers. They
change what appearances look like and are to be measured against Poppler and MuPDF first;
each will get its own note.
