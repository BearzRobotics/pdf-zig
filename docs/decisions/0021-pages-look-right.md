# 0021: Pages look right: mesh shadings, transparency, matte and text clipping

Status: **accepted** by the maintainer, 2026-12-07: steps A to D in 0.12.0, and the two items under
"Not in this proposal" later. The first group after stage 6 (`docs/ROADMAP.md`).

## Problem

The display list leaves out, or only approximates, these (`display.Omissions`). The share of files
is from the survey of 2,000 books of 2026-11-27 (at most 30 pages of each):

| What | Today | Files |
|---|---|---|
| Transparency groups that matter | each part gets the group's alpha and blend mode on its own, so overlaps show through | 4% |
| Soft mask in the graphics state | content is drawn unmasked (shadows and fades become solid) | 3% |
| `Matte` of an image soft mask | not undone: a fringe of the matte colour | 1% |
| Text clipping, modes 4 to 7 | no clip: what should show only inside letters covers the page | under 0.5% |
| Shadings of type 1 and 4 to 7 | nothing is drawn | under 0.5% |

## Proposal

Four steps, one commit each, in the roadmap's order. pdf-zig still draws nothing: it describes.

### A. Shadings of type 1 and 4 to 7 become triangles (8.7.4.5)

- `display.ShadingKind` gains `mesh`; `display.Shading` gains `triangles: []const [3]Vertex`, a
  vertex being a point and an RGB colour. A viewer fills each triangle with linear interpolation
  of the three colours, later ones over earlier ones. `Background`, `BBox`, patterns and `sh` work
  as for types 2 and 3.
- **The library does the geometry and the colour rules,** so a viewer needs one new primitive.
  Triangles are split where interpolating RGB would be wrong: the colour at the middle of an edge,
  computed as the standard says (through the shading's function, or in its colour space), differs
  from the average of the ends by more than 1/128 in a channel.
- Types 4 and 5: the stream's triangles. Types 6 and 7: each patch is evaluated on a grid whose
  fineness follows from how curved its sides are, relative to the size of the shading. A Coons
  patch is turned into a tensor patch with the standard's four formulas, so there is one evaluator.
  Rows are emitted with `v` rising, which gives the standard's rule for folded patches.
  Type 1: a grid over the domain (at least 32 by 32, since the function need not be continuous),
  refined by the same colour test, then `Matrix`.
- **Limits:** the data is untrusted. At most 200,000 triangles for a page (about 20 MB), a split
  depth of 6, a patch grid of at most 32 by 32, and the work counts against the page's work limits
  (0002). A shading over the limit is first made coarser; if that is not enough it is left out and
  `omissions.shading` is set.

### B. Transparency groups and soft masks (11.4, 11.6)

- Two commands, `begin_group` and `end_group`, which nest and are balanced like `save` and
  `restore`. `begin_group` carries `alpha`, `blend`, `isolated`, `knockout` and an optional mask.
  The viewer draws what lies between into a separate layer and composites that layer once.
- **Inside a group** alpha is 1, the blend mode `Normal` and there is no soft mask (11.6.6). Today
  the content inherits the outer values.
- A group is emitted only where it can show: the form is a transparency group and has alpha below
  1, another blend mode, a soft mask or `K`, or is isolated and uses a blend mode inside.
- `isolated` is also set when nothing inside uses a blend mode, where the two give the same
  result. So a viewer needs the harder non-isolated compositing only for real blending against
  what is below.
- **A soft mask in the graphics state masks one object at a time** (11.6.4.3), so each object
  painted under one is wrapped in a group of its own, which takes the mask and the blend mode. A
  viewer then has one place where masks apply. An image's own `SMask` or `Mask` overrides it.
- **The mask** is `{ kind: alpha or luminosity, list, bbox, backdrop colour, transfer }`: `list`
  is the mask's group, interpreted with the matrix in force at `gs`, and `transfer` the `TR`
  function sampled at 256 points. A viewer renders `list` (over the backdrop colour for
  luminosity), takes alpha or luminosity, and applies `transfer`.
- **Limits:** a mask is interpreted once for each `gs` that sets it; masks within masks count
  against the nesting limit; a form that masks itself is refused; commands count against the
  page's limits.
- **Not done:** blending is in RGB. A group's `CS` (CMYK blending) is not honoured, so some blend
  modes differ from a printer's result. `AIS` is not read. `omissions.group` and
  `omissions.soft_mask` stay as fields, and are no longer set except when a limit is hit.

### C. `Matte` (11.6.5.3)

`image.zig` undoes the preblending, `c = m + (c' - m) / alpha`, where it applies the mask. It is
done on RGB, with the matte colour converted, so that it works the same for samples the viewer's
codec decoded. That is exact for gray and RGB images and **approximate** for CMYK, Lab, Indexed
and Separation, where the standard wants it done before conversion; `omissions.matte` stays set
for those. No viewer work.

### D. Text clipping, rendering modes 4 to 7 (9.3.6)

The library has no glyph outlines, so it says which glyphs make the clip: a command `clip_text`
with the text runs of one text object, emitted at `ET`, after the runs' own commands (which paint
for modes 4 to 6). The viewer intersects the clip with the union of those glyphs' shapes until
`restore`. `omissions.text_clip` is no longer set.

## Not in this proposal

The other two rows of the roadmap's table, **which change nothing on screen until the viewer can
use them:**

- **ICC profiles, default colour spaces and output intents.** Colours of paths and text are
  converted to RGB in the library; using a profile needs the viewer to have a colour engine and
  the display list to carry the original components, a large change.
- **Overprint and transfer settings** passed on. A screen rarely shows overprint.

## Viewer work (`docs/HANDOFF-viewer.md`)

A viewer built with an earlier release **will not compile** against these without handling the new
cases: a mesh shading (fill triangles; draw without anti-aliasing or slightly enlarged, or seams
show), `begin_group` and `end_group` with masks, and `clip_text`.

## Testing

- From the standard: edge flags of types 4, 6 and 7 (tables 85 and 86), lattice rows, the Coons to
  tensor formulas, the matte formula, which runs form a text clip.
- Hostile input: cut streams, bad bit widths, `Decode` of the wrong length, huge grids, masks that
  use themselves, every allocation failing, fuzzing; each safeguard removed in turn.
- **An independent check of looks:** `pdfsvg` learns the new commands, and a new tool in
  `test/tools/` compares its rendered pages with Poppler's `pdftoppm` on pages made for each
  feature. This checks the library's description, not any viewer.
- The library of books, read-only and counts only, with the maintainer's permission: no crashes or
  limits hit on files that use these.

## Alternatives

| Option | For | Against |
|---|---|---|
| **Triangles for all five shading types** (proposed) | one primitive for the viewer; hostile data is handled once | not resolution independent: very large zoom can show facets |
| Hand patches and functions to the viewer | exact at any zoom | every viewer needs a function evaluator and five formats |
| Draw groups and masks to pixels in the library | no viewer work | pdf-zig would need a rasterizer |
| A mask field on every drawing command | fewer commands | two places for a viewer to apply masks |

## As built

### Step A: shadings as triangles (2026-12-07)

`src/mesh.zig`, `src/interp.zig` (`buildShading`, `buildMesh`, `Options.max_triangles`),
`src/display.zig` (`ShadingKind.mesh`, `Vertex`, `Triangle`), `src/mesh_tests.zig`,
`examples/pdfsvg.zig`, `test/tools/rendercheck.py`. As proposed, with these points:

- A function of `t` also splits a triangle whose corners are more than an eighth of the range of
  `t` apart, since it may change and change back between them.
- The budget is two numbers for a page: triangles returned (`max_triangles`) and triangles looked at
  (five times that), so that attempts that fail are bounded too. A mesh stream's bytes count against
  `max_content_bytes` each time it is painted.
- Each vertex, and each patch, starts on a byte. Data cut short keeps the whole triangles before the
  cut; a shading that yields none is left out and `omissions.shading` is set.
- An `Indexed` space is looked up at the corners and interpolated as RGB.

**Checked:** tests from the edge flags of figures 25 and 31 and tables 85 and 86, the Coons surface
`SC + SD - SB` against the tensor patch with the standard's inner points, damaged data of every type,
every allocation failing. `rendercheck.py`: types 1 and 4 to 7 differ from Poppler 26.01 in about 1%
of pixels, at edges.

### Step B: transparency groups and soft masks (2026-12-07)

`src/display.zig` (`Group`, `SoftMask`, `begin_group`, `end_group`), `src/interp.zig` (`emit`,
`formOp`, `softMask`), `src/group_tests.zig`, `examples/pdfsvg.zig`, `examples/pdfdump.zig`. As
proposed, with these points:

- **A mask has no `bbox` of its own:** its commands begin with the clip of the group's `BBox`, and
  the renderer's layer is filled with the backdrop all over, which gives the value outside the box.
- A mask is cached by its dictionary, the resources where it was set and the matrix (up to 256 for a
  page), so that a repeated `gs` does not run the group again.
- A mask that cannot be made leaves the content unmasked and sets `omissions.soft_mask`; a `TR`
  that cannot be used is taken as unchanged and sets it too.
- `Text.alpha` and the like inside a group are 1, and a group of one object around masked content
  takes that object's blend mode.

**Checked:** tests of each rule above, masks made of themselves and chains past the nesting limit,
the command limit, hidden layers. `rendercheck.py`: group alpha and blending, luminosity and alpha
masks, `BC` and per-object masking differ from Poppler 26.01 in under 2% of pixels, at edges.
`TR` is checked by test only: `pdfsvg` does not draw it.

### Step C: `Matte` (2026-12-07)

`src/image.zig` (`matteColor`, `applyAlpha`, `PendingMask.matte`), `src/interp.zig` (`noteImage`).
As proposed. For an `Indexed` image the matte is read in the colours of the table. A `Matte` that
cannot be read, or on a `Mask` rather than an `SMask`, is ignored.

**Checked:** tests with samples blended by the standard's formula, the same through a mask the
caller decodes, and `rendercheck.py` against Poppler 26.01 on a faded image with a red matte.

### Step D: text clipping (2026-12-07)

`src/display.zig` (`ClipText`, `clip_text`), `src/interp.zig`, `src/textclip_tests.zig`. As
proposed, with these points:

- The clip is given even where optional content hides the text, as for path clips.
- A text object belongs to its content stream; one that never ends does not clip.
- Only a viewer knows whether a glyph has an outline, so the rule that glyphs without one do not
  clip is the viewer's.
- **A change of behaviour:** a Type 3 font is now painted in mode 7, since only mode 3 means
  anything to it (9.3.6). Poppler paints it; MuPDF does not. See INTERP-16 in `docs/bugs/interp.md`.

**Checked:** tests of which runs clip and when; `rendercheck.py`: stripes through large letters
differ from Poppler 26.01 in under 3% of pixels, at edges.

### Safeguard check (2026-12-07)

The guards of all four steps were removed in turn (`test/tools/mutants-mesh.py`, 23, and
`mutants-transparency.py`, 30). The first run found 16 that no test noticed or that did not compile;
tests were added, and a second run of those 16 caught them all.

### Real files and fuzzing (2026-12-08)

A sample of 2,000 files of the maintainer's collection (read-only, counts only, at most 30 pages of
each): all opened, none crashed, timed out, failed a page, hit a limit or took over a second to
render a page. Files that use them: `Matte` 254 (all on gray or RGB images, all decoded), transparency
groups 7, soft masks 3, text clipping 1, mesh shadings none. This sample has few scans, and differs
from that of 2026-11-27. 0.11.0 on the same files flagged a soft mask in one more: there the only
thing painted under it is an image with its own mask, which takes its place.

So **mesh shadings have not met a real file here**, and a viewer has drawn none of this yet.

Fuzzing: 23,700 runs of `pdfsurvey` and `pdfsvg` on damaged copies of the pages of `rendercheck.py`
(ReleaseSafe), no crashes or hangs.
