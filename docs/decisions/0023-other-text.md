# 0023: Replacement text (`ActualText`) and right-to-left text

Status: **accepted** by the maintainer, 2026-12-08; the right-to-left scan runs when the machine is quiet. Section 2 of "Left to do" (`docs/ROADMAP.md`).

## Problem

A marked-content sequence may say what its glyphs stand for, with `ActualText` (14.9.4): ligatures
drawn as odd glyphs, a hyphenated "Druk-ker" that is "Drucker", letters drawn twice for a bold
effect. pdf-zig ignores it, so `text.extract`, search and copying give what is drawn.

Right-to-left text (Hebrew, Arabic) has not been looked at: whether the extracted order is right is
not known.

## Proposal

### A. `ActualText` of marked content

- The interpreter reads `ActualText` from the property list of `BDC` (inline or named in
  `Properties`), for any tag: the standard says `Span`, and files use others.
- The **first** glyph shown inside takes the replacement as its `Glyph.text`. The others get empty
  text; a new defaulted field `Glyph.replacement` says which is which. `text.layout` adds their boxes to the first
  one's, so a selection covers the whole of the replaced content.
- The outermost sequence wins when they nest. An empty `ActualText` removes the text.
- Drawing is unchanged, and a viewer that uses `text.layout` needs no change.

Not covered: a sequence that shows no glyphs (letters drawn as paths or images) gives no text, since
there is nothing to place it at; `ActualText` of structure elements, which belongs with reading order
from the tagged structure.

### B. Right-to-left text

Measure first, as the roadmap says: in a sample of real files, count those with Hebrew or Arabic
characters, and compare pdf-zig's text of their pages with Poppler's. Then decide whether anything is
to be done. Counts only are recorded; no names, paths or text.

## Testing

Tests from the standard's example and the cases above; hostile property lists (very long, nested,
unbalanced); safeguards removed in turn; the words of `pdftotext` against `pdftext` on files that use
`ActualText`.

## Alternatives

| Option | For | Against |
|---|---|---|
| **Replace the glyphs' text** (proposed) | no viewer change; copy, search and selection all follow | the replaced text sits in the first glyph's place in reading order |
| New commands around the sequence | the viewer sees the structure | every viewer's switch over commands must change |
| Replace only in `text.extract` | the display list stays as drawn | a viewer that reads `Glyph.text` itself keeps the wrong text |

## As built

### A: `ActualText` (2026-12-08)

`interp.zig`, `display.Glyph`, `text.zig`, `src/actualtext_tests.zig`.

- **Changed from the proposal:** `Glyph.text` is left as drawn, and the replacement is in a new
  `Glyph.actual`. Replacing `text` would have changed what viewers draw, since they pick substitute
  glyphs by it for fonts that are not embedded (`pdfsvg` does too).
- Bounds: one over 64 KiB is ignored, and at most 4 MiB are used on a page, so that a form drawn
  again and again cannot multiply a long one into the text.
- A replaced glyph on another line than the first does not stretch its box there.
- No word break between consecutive sequences is not forced: the usual spacing rule applies.

**Checked:** the 11 safeguards of `test/tools/mutants-actualtext.py` are each caught when removed. A
file made from the cases above gives the same text as Poppler's, except for sequences inside
sequences, where Poppler gives the drawn text and pdf-zig the outer replacement. Of 400 PDFs of the
development machine, 4 change (all one LaTeX package's listings, which mark visible-space dots as
spaces in `ActualText`): pdf-zig now gives the spaces the file says, Poppler the dots.

### B. Right-to-left text: measured, nothing changed

`test/tools/rtlcheck.py` on a random sample of 3000 PDFs of the maintainer's collection (read only; counts only). 2 would not be read; **4 had Hebrew or Arabic text** (0.13%), and Poppler found it in all 4. The Hebrew and Arabic words agree in 1 of the 4 files and differ in 3; in none of them are the differing words mostly the reverse of Poppler's, so there is no sign of text stored in visual order. Over the 4 files pdf-zig gave 11 such words and Poppler 23, 4 of them alike. With so few files this says only that right-to-left text is rare in the collection and that pdf-zig does not reverse it; the cause of the difference in words (shaped Arabic forms and ligatures are the likely one) was not examined. Nothing is to be done now; a file that a user finds wrong is the next place to look.
