# 0019: JBIG2 Huffman coding, MMR and halftones, and less memory for large symbol sets

Status: **proposed**. Stage 6, from decision 0009 step 4, which put this off. **The maintainer
wants it built** (2026-12-05) although the sample shows almost no use: this note is about how,
not whether.

## Problem

`jbig2.zig` (decision 0009, steps 1 to 3) decodes arithmetic-coded generic regions, symbol
dictionaries and text regions, with refinement and aggregation. It answers `error.Unsupported`,
and `image.decode` hands the data on as `.codec`, for:

1. **Huffman coding** of symbol dictionaries and text regions (flags `SDHUFF`, `SBHUFF`), with
   the standard tables B.1 to B.15 and custom tables (segment type 53). Lines 335, 449, 593.
2. **MMR** (T.6) generic regions, and MMR bitmaps inside symbol dictionaries (the collective
   bitmap of a height class), pattern dictionaries and halftone regions (line 127 and others).
3. **Halftones**: pattern dictionaries (type 16) and halftone regions (types 20, 22, 23), whose
   gray-scale image (annex C) is itself coded with the generic procedure, arithmetic or MMR.
4. **Memory for large symbol sets.** A `Bitmap` keeps one byte for each pixel, so a dictionary
   of many symbols costs eight times what the pixels need, and a file with a big dictionary
   reaches `Limits.max_pixels` or `max_work` sooner than it must (decision 0009's sample: one
   file past the default limits).

Still unsupported after this, as decision 0009 says: colour, and the 12-adaptive-pixel
template (a later amendment). Not here: the generic refinement region of type 40 to 43 if it is
not already handled (to be checked when building), and the extension segments.

**What the sample says** (0009, corrected): 598 files with JBIG2; no Huffman, no MMR; one
halftone file. So there are no real files to test against locally; see Testing.

## Read for this note

Not yet read for it, and to be read **from the text of T.88 only** (no other decoder's source,
as in 0009): 6.2.6 (MMR in a generic region and how many bytes it consumes), 6.4 and 6.5 (text
region and symbol dictionary with Huffman), 7.4.2.1 and 7.4.3.1 (their flags and table
selection), Annex B (tables and custom table segments), 6.6 and 6.7 (pattern dictionary and
halftone region), Annex C (gray-scale image). `ccitt.zig` is T.4/T.6 and must be checked
against what MMR needs: JBIG2's MMR has no end-of-line codes and ends with an optional EOFB,
and some uses need the **count of bytes consumed**, which `ccitt.decode` does not return.

## Proposal

Four steps, one commit each, in this order (each is independent of the later ones):

**A. MMR.** A function in `ccitt.zig` (or a small layer over its row decoder) that decodes
`width` by `height` T.6 data and returns the bitmap and the bytes consumed, never reading past
its input; used for the MMR generic region, and the collective bitmap of a Huffman symbol
dictionary (whose size `BMSIZE` is given). It comes first because it is smallest, and halftones
use it.

**B. Huffman.** `jbig2_huffman.zig`: the standard tables as data, custom table segments
(checked: the number of lines, the lengths, the prefix code assignment of B.3, out-of-range and
lower-range lines), and a bit reader. Then the Huffman paths of the symbol dictionary (height
classes, widths, the collective bitmap, export flags) and the text region (symbol ID table of
run codes, the strips, the instances, refinement within them). The arithmetic and Huffman paths
share the structure, so the existing code is refactored behind one "integer source" so as not to
write the logic twice.

**C. Halftones.** Pattern dictionaries (a collective bitmap cut into patterns, arithmetic or
MMR) and halftone regions (grid vectors, the gray-scale image by bit planes with gray coding,
the pattern placement with a combination operator, `HENABLESKIP`).

**D. Memory.** Measure first, on the sampled file past the default limits and on a synthetic
dictionary of 10,000 symbols: where the bytes are (symbols, regions, the page) and the time
for each. Then, if it pays: **symbols kept as packed bits** (one bit a pixel; unpacked a row at
a time for composition and into a temporary for refinement), which is the eighth of the memory
for what is most of a big dictionary. The page and the regions stay one byte a pixel, since
contexts read them pixel by pixel and the speed work of 0009 rests on that. If the measure says
otherwise, this step changes or is dropped, and the note says so.

### Limits and safety

As in 0009: no recursion on references; every count and size checked before memory is asked
for; work counted (`item_cost`) for each table line, each code read, each pattern placed and
each gray-scale pixel; no `@setRuntimeSafety(false)`. New ones: custom tables cap their lines;
the prefix tree is built with its size known and can be incomplete or oversubscribed only as T.88
allows (else `BadData`); an MMR run cannot go beyond its row; a halftone grid is checked against
the region's size before placing, and a grid of many cells over small patterns counts as work.

### Testing

- **No sampled file has any of it**, so test streams are made here. `jbig2enc` writes only
  arithmetic coding. So: **encoders in the tests** (a Huffman and an MMR writer of our own, kept
  small and checked against hand-computed examples from T.88's own text, including its annex H
  examples as far as I can read them), streams built by hand for each refusal and limit, and
  round trips from our own bitmaps.
- **Cross-check with Poppler** (`pdfimages`, local) on PDFs we wrap around those streams, pixel
  for pixel: this checks the writers and the decoder against an independent reading of the
  standard, which is what matters because both of ours come from my reading of the same text.
  MuPDF is not installed here; if it is, the same.
- ITU's conformance data, by a test that runs when pointed at a local copy (not committed;
  terms unclear), if the maintainer has it or can fetch it.
- Fuzzing the new paths, each safeguard removed in turn (`test/tools/mutate.py`), every
  allocation failing, Debug and the full release matrix with musl, as for the rest.

## Not here

Colour; the 12-adaptive-pixel template; extension segments; a JBIG2 encoder in the library (the
test writers stay in test code); any claim that all of T.88's base standard is covered before
the Poppler comparison says so.

## Questions for the maintainer

1. **Order A, B, C, D** (proposed), each its own commit and each ready for a release on its own?
2. **D measured first, and dropped if it does not pay** (proposed)?
3. **Poppler as the independent check** is enough where no real files exist (proposed)? ITU's
   data would be better if you can supply it.
