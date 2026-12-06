# 0019: JBIG2 Huffman coding, MMR and halftones, and less memory for large symbol sets

Status: **accepted** by the maintainer (2026-12-05), with the three answers as proposed. Stage 6, from decision 0009 step 4, which put this off. **The maintainer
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

## As built: step A, MMR

`ccitt.decodeMmr(a, data, width, height, max)` returns the bitmap (1 is black, padding 0) and the
bytes it took; it is strict (a damaged or short row, or the extension code, is `BadData`; the
lenient `ccitt.decode` is unchanged) and takes an end-of-block code after the last row if there is
one, then pads to a byte. `jbig2.zig` uses it for generic regions with the MMR bit; the template,
typical-prediction and adaptive-pixel fields are **not read** when MMR is set (bits 1 to 3 are
ignored and no adaptive pixels follow). The work of the region's pixels is counted as before.
Only the generic region uses it so far; steps B and C use it for the other places.

**Since checked against T.88's text** (6.2.6 and 7.4.6.2; step B had a copy): the MMR flag makes the
template fields unused and omits the adaptive pixels (the standard says the template field must be 0,
which pdf-zig does not insist on), and the end-of-block code is optional where the byte count is
known. Where it is not known (halftone gray-scale images, step C) it is required.

**Checked:**
- `test/fixtures/jbig2/make_mmr.py` makes two streams with **ImageMagick's libtiff Group 4
  encoder**, written independently of pdf-zig. `mmr.jb2` (ink as black runs) decodes to the page,
  **and Poppler's decoder gives the same pixels**. `mmr_inverted.jb2` (ink as the white runs, which
  is what ImageMagick makes of the same file without `-negate`) decodes to the other side of the
  page, as libtiff reads that stream back; **Poppler 26.01 differs from us and from libtiff in 672
  of 14,601 pixels on it** (they start at row 40, where the page has a band of all ink). Not
  investigated: it could be Poppler's reading of all-white rows or of the end of the data. I
  take libtiff, the second independent reader, as the better evidence.
- Tests with an encoder of our own for T.6 (written from its rules): twelve widths from 1 to 5200
  and seven pictures, with and without the end-of-block code; placement and operator; the bits
  MMR ignores; the extended template still refused; a cut, empty, over-long or oversized stream;
  the count of bytes with trailing data; a region over the work limit while the page is small.
- Each safeguard removed in turn (`test/tools/mutants-mmr.py`): all caught, except two that are
  equivalent (a truncated end-of-block code cannot be formed from the zero bits past the data; the
  last code of a row cannot end in padding), left in the file as comments with the reasons. A
  redundant mask of the padding bits was removed (`appendRow` already leaves them 0 after the flip).

## As built: step B, Huffman coding

`jbig2_huffman.zig` (tables, bit reader, symbol ID lengths) and `jbig2_tables.zig` (B.1 to B.15,
**generated** from the text of T.88 by `test/tools/gen_jbig2_tables.py`; the codes B.3 makes from them
are compared with the codes the standard prints, for all fifteen). `jbig2.zig` reads code table
segments (type 53), Huffman symbol dictionaries (collective bitmaps by MMR or uncompressed, custom
tables, SDREFAGG with one refined symbol or an aggregate, exports by B.1) and Huffman text regions
(all selection fields, custom tables in the order the segment refers to them, a symbol ID table sent
by run codes, refinement with its own arithmetic decoder over RSIZE bytes). Written from T.88 alone.

**Checked:**
- **Annex H of T.88 itself**: pages 1 and 2 of its datastream (Huffman dictionaries, a Huffman text
  region, an MMR generic region) decode to the ITU's reference image **including the halftone
  region** since step C. This is a test now (the standard's bytes, the whole of both pages).
- ITU's conformance data (kept local, not committed; terms unclear): **TT9 and TT10 (generic regions
  by MMR and by arithmetic coding) decode with 0 differing bits.** TT1 is annex H's datastream. **TT2 to
  TT8 do not decode** in pdf-zig, **nor in Poppler or jbig2dec** (which fail in the same places: the
  dictionary's export runs come out wrong after the last symbol, whose glyphs are right). Cause not
  found; not a sign of a Huffman fault since TT3 is arithmetic. Poppler also differs from the
  reference on TT9 (as on the MMR stream of step A).
- Tests with an encoder of our own: text regions over every corner, turning, strip size, operator and
  offset; each standard table for each field; custom tables (with and without OOB); refinement by
  four tables and by B.1 for sizes; 160 symbols with run-coded ID lengths; dictionaries by MMR, with
  and without the end-of-block code, and uncompressed; custom tables; aggregation (one refined, one
  gathered, with refinement inside); refusals for each rule (selection values, tables that are
  missing, spare or the wrong kind, reserved bits, counts, cut data, limits); costs counted;
  every allocation failing; 4000 damaged streams.
- Each safeguard removed in turn (`test/tools/mutants-huffman.py`): all caught after tests were
  added for 24 that the first run missed; two are equivalent (left as comments with reasons).

## As built: step C, halftones

`jbig2.zig`: pattern dictionaries (type 16; the collective bitmap by MMR or arithmetic coding with the
first adaptive pixel at `-HDPW`, which is why `Generic.Pixel` is `i16` now) and halftone regions
(types 20, 22, 23; the gray-scale image of annex C by bit planes from the top, Gray coded; one
arithmetic decoder and one set of statistics across the planes; MMR planes one after another).
`ccitt.decodeMmr` reports whether it saw the end-of-block code, and a halftone MMR plane without it
is `BadData` since the next plane cannot be found. Under MMR the template and skip bits are not read.
A skipped cell costs no decoding and is 0. A value with no pattern is `BadData`. An intermediate
halftone region is kept like the other intermediate regions. Costs: pattern pixels and statistics;
region pixels, cells times planes plus one, statistics, and each drawn pattern.

**Checked:**
- **Annex H of T.88, pages 1 and 2 in full**: the MMR halftone of page 1 and the arithmetic one of
  page 2 decode to the ITU's reference images (they are one picture) with 0 differing pixels.
- Own encoder: dictionaries by every template and by MMR (with and without the end-of-block code),
  patterns of width 1 to 255, 1 to 300 patterns; grids that are turned, offset, tighter than the
  patterns, cut by the region, and touching its edges; all five operators and both default pixels;
  every template with and without skipping; refusals for each rule; exact cost; limits; every
  allocation failing; 4000 damaged streams.
- Each safeguard removed in turn (`test/tools/mutants-halftone.py`): all caught after tests were
  added for the 7 that the first run missed (one of which was a loose cost bound, now exact); two
  are equivalent (MMR ignores the template and skip bits; left as comments with reasons).

## As built: step D, memory (measured, and dropped)

Measured first, as agreed. A real 1728 by 2339 page (ITU's F01_200_TT10, 4.0 million pixels) peaks at
**31 MB** through `pdfimg` (Debug build), of which the 12 MB RGB output is the largest part. The
decoder's own share is one byte per pixel for the page and one for the region being decoded (about
4 MB each); packing them to a bit per pixel would save about 7 MB of the 31 and cost a rewrite of
every pixel loop (the generic region contexts, refinement, drawing, MMR, halftone planes). Symbols
are small beside the page, so packed symbols save little more. At the limit (128 million pixels) a
bitmap is 128 MB, and a stream can hold a few of them; that is bounded by `Limits.max_pixels` and
`max_work`, which a caller can lower, so it is a setting and not a fault. **Not built**: it does not
pay, and the plan said to drop it in that case. Revisit if a real file shows a symbol dictionary
that takes more memory than its page.

