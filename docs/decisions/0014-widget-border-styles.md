# 0014: Border styles of generated widget appearances

Status: **built** (2026-12-03): it changes only the content of generated
appearance streams (no display-list change, no viewer work). Stage 6, from the forms leftovers
("bevelled and inset borders").

## Problem

ISO 32000-1 12.5.4 (Table 166) gives a border style `/BS /S`: **S** solid, **D** dashed (`/D`
array), **B** beveled, **I** inset, **U** underline. pdf-zig's generated appearances for text,
choice and button widgets draw every border solid, so a field that asks for another style looks
different from Poppler's rendering of the same file. The standard says what each style *is* but
not the exact colours of bevels (they are "3-D effect" shades), so the reference is what
viewers do.

## What the viewers do

A page of five text fields without appearance streams (`/MK /BC [0 0 1] /BG`, `/BS /W 4`, one
of each style), drawn at 144 dpi:

- **MuPDF** draws all five solid: it ignores the style.
- **Poppler** draws every style. Its pixels, for a blue border (0, 0, 1):
  - *beveled*: top and left bands (128, 128, 255), which is each component `(c + 1) / 2`;
    bottom and right bands (0, 0, 128), which is `c / 2`; the four bands are trapezoids with
    45° mitred corners, together as wide as the border.
  - *inset*: the same with the two colours exchanged.
  - *underline*: only the bottom edge, as a line as thick as the border, in the border colour;
    the background still fills the box.
  - *dashed*: the border dashed by the `/D` array.

## Proposal

Do what Poppler does, since it is the only one of the two that draws these and the standard's
words fit it.

- `WidgetStyle` gets `border_style`, `border_dash` (the `/D` array, default `[3]`, of at most 8
  positive finite numbers, else the default), and `border_light` / `border_dark`: fill operators
  for the two shades, made from `/MK /BC`. For gray and RGB `light = (c + 1) / 2`, `dark = c / 2`.
  **CMYK is not measured:** more ink is darker, so `light = c / 2` and `dark = (c + 1) / 2`.
- `/BS /S` is read as its first letter (`S D B I U`); anything else is solid. The old array
  `/Border [h v w [dash]]` with a dash array means dashed when `/BS` is absent (12.5.2).
- Radio buttons keep their circle: solid or dashed; the other styles draw solid there.
- Without `/MK /BC` no border is drawn, as before.

Not here: borders of annotations other than widgets (Square, Circle: they use `/BS /W` only).

## As built

`WidgetStyle` (`border_style`, `border_dash`, `border_light`, `border_dark`), `form.drawBorder`
(used by text, choice and button appearances), `src/border_tests.zig`. As proposed, with
these points:

- **Underline is as thick as the border, inside the box.** Poppler's visible line is half as
  thick (2 pt of 4 pt at 144 dpi): its line seems to lie on the bottom edge with half of it
  clipped, which looks like an accident of drawing. The standard says "a single line along the
  bottom" of the border width, so pdf-zig keeps the full width. Pixels elsewhere agree.
- Radio buttons: solid or dashed circle; the 3-D styles and underline draw a solid circle.
- `examples/pdfsvg` does not draw dashes (the display list carries them), so a dashed border
  looks solid in its SVG.

**Checked:**

- Against Poppler on the five-field page: the colours of the bevel and inset bands are within
  one level of Poppler's, in the same places, with the same mitres; about 1.5% of the border pixels
  differ by anti-aliasing. Poppler's dash is `[3 2]` for `/D [3 2]` as here.
- Tests: every style and its letters, unknown or empty names, the `/D` array and its
  limits (empty, zeros, negatives, a string, more than 8, over 1000, not finite), the old
  `/Border` form, the bands' geometry, shades of gray, RGB (clamped) and CMYK, no border
  without a colour or with width 0, a background under every style, check boxes and radio buttons.
- Each safeguard removed in turn (`test/tools/mutants-borders.py`, 30 changes): 27 caught, after
  tests for nine; three cannot differ in effect (a non-finite number also fails the size limit; the
  border colour and its shades are made together; a parsed layer is always the first).
