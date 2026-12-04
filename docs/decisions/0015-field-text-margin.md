# 0015: The margin of field text, and text taller than its box

Status: **built** (2026-12-03). The last of the forms leftovers in stage 6. It changes only the
content of generated text-field appearances: no display-list change, no viewer work.

## Problem

Generated appearances of text fields started the text 2 points from the box edge whatever the
border, so a border wider than 2 points was drawn over by the first letter (found while
comparing border styles, decision 0014). The roadmap also lists "where text taller than its
box goes".

## What the viewers do

A page of five fields (thick border; 24 pt text in a 20 pt box; multi-line 20 pt text; a
multi-line field of 14 pt text taller than its 30 pt box with a 3 pt border; no border), drawn at
144 dpi, ink positions in points from the box's left and bottom:

- **Poppler**: text starts at the border width plus about 2 pt (ink at 7.0 for a 4 pt border, 5.0 for 1 pt,
  3.0 with none, which is the margin plus the letter's left bearing). The first line of a
  multi-line field starts about 2.9 pt below the top whatever the border. A line taller than
  the box is clipped at the box: a single line stays centred (the descender is cut), a multi-line
  field shows the first lines from the top and cuts the last one.
- **MuPDF**: about the same horizontally (a point further in); it centres even multi-line text.

## Proposal

- The room for text is the border's width (when a border is drawn: a colour and width above 0)
  plus 2 points: the text starts there, a centred or right-aligned line may not come nearer, and
  lines wrap in the width that is left. With no border the margin is 2, as before.
- The text is clipped inside the border (inset by its width, and at least 1 point), so no glyph
  is drawn over it.
- The first baseline of a multi-line field stays `h - 2 - size`, as Poppler's does: the
  border width is not added (a glyph's height is under the size, so it does not reach a border of
  ordinary width).
- Text taller than its box is as it was: a single line centred and clipped, a multi-line field
  from the top with the rest clipped. That is Poppler's behaviour, so nothing changes.

## As built

`textForm` in `src/form.zig`; tests there (the margin, the clip, alignment, wrapping). **Checked:**
ink positions on the five-field page: pdf-zig's text is within 0.5 pt of Poppler's horizontally in all
five and within about 1 pt vertically for multi-line text; the first line of a single-line field
sits 0.5 to 1.5 pt higher than Poppler's and 0.5 pt higher than MuPDF's (the viewers centre
differently; not changed). Each safeguard removed in turn
(`test/tools/mutants-text-margin.py`, 9 changes): all caught.
