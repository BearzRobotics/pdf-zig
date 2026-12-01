# 0009: Decoding JBIG2

Status: **accepted** by the maintainer, 2026-11-29 ("yes to all three" of the questions
at the end). Steps 1 to 3 are built and released in 0.9.0. The maintainer had decided that pdf-zig gets its own decoder
(docs/ROADMAP.md, stage 4); this says how.

## Problem

13% of the sampled books hold JBIG2 images. pdf-zig hands them to the caller undecoded,
as it does JPEG and JPX, so a caller without a JBIG2 codec shows nothing. JBIG2 data is
hostile input, and the format's decoders have a record of serious flaws: segments refer
to one another, and sizes and counts come from the file.

## What can be had (checked 2026-11-29)

- **The standard:** ITU's package for
  [T.88 (08/2018)](https://www.itu.int/rec/T-REC-T.88-201808-I/en), the current edition,
  downloads without an account and holds its text (180 pages), reference software and
  conformance data: 10 streams with the bitmaps they decode to. The separate PDF link
  gave a server error. The 2000 edition's PDF downloads too.
- **Its terms:** the package's notice licenses the *software* only to put it in a
  conforming implementation, to evaluate it for that, and to test conformance. It grants
  no patent licence. **It does not clearly say what terms the conformance data has.**
- **Patents:** the text has an annex that lists patents. Which of them still apply has
  **not** been checked. This is not legal advice.
- **Other decoders to compare with:** Poppler (`pdfimages`) and MuPDF (`mutool`), both
  installed on the development machine, with the data wrapped in a PDF.
- **An encoder:** `jbig2enc` 0.30 (`jbig2`), which makes generic regions, and symbol
  dictionaries with text regions.

## What the samples use

**Corrected on 2026-11-30:** the files below were chosen by a survey that did not see
JBIG2 **masks**, so most files with JBIG2 were left out. The conclusions hold; the numbers
are under "Corrected sample" at the end.

A random sample of 2,000 of 30,126 books, with Poppler extracting the JBIG2 data of at
most 30 pages of each (2026-11-29): 255 had JBIG2, 11,296 images, and every extracted
stream's segment headers parsed. Only counts were kept. Feature flags were read from the
headers; nothing was decoded.

| Feature | Files of the 255 |
|---|---|
| Symbol dictionary, arithmetic | 226 |
| Text region, arithmetic | 226 |
| Global segments (`/JBIG2Globals`) | 207 |
| Generic region, arithmetic, template 0 | 112 |
| Refinement or aggregate coding in a symbol dictionary | 9 |
| Refinement in a text region | 8 |
| Halftone and pattern dictionary; transposed text region; stripes | 1 each |
| **Huffman coding, MMR, templates 1 to 3, typical prediction, custom tables** | **none** |

A sample says little about other kinds of file, such as office scanners' output.

## Proposal

### What the library does

`src/jbig2.zig` decodes the *embedded organisation* that PDF uses (T.88 D.3): the
globals, then the image's segments, to one bit per pixel. It depends only on an
allocator and its limits, so it can be tested and fuzzed alone.

`image.decode` then handles `JBIG2Decode` as it handles fax data today, and returns
pixels. **If a stream uses something the decoder lacks, it returns `.codec` as today**,
so a caller with its own codec loses nothing. Damaged data and exceeded limits are
errors. The sense of the bits and the other rules of the PDF filter are to be taken from
ISO 32000-1 7.4.7 when building. `DisplayList.omissions.jbig2` is set by the
interpreter, which does not decode, so its meaning has to be settled then too.

**Changed on 2026-11-30** (the maintainer agreed): reaching a limit also returns
`.codec`, no longer an error (see "As built").

**This changes behaviour** for a caller that expects `.codec`: it goes in the change log
and the viewer's handoff.

### Order of building

1. Segment headers, page information, the arithmetic decoder (annex E, with the test
   sequence of H.2), integer decoding (annex A) and generic regions.
2. Symbol dictionaries and text regions, arithmetic. With 1, this covers what most
   sampled files use.
3. Refinement and aggregate coding.
4. The rest of the base standard: Huffman coding and tables, MMR (with `ccitt.zig`),
   halftones and pattern dictionaries, the other templates.

Colour and the 12-adaptive-pixel template, which later amendments added, stay
unsupported (`.codec`). Whether PDF allows them has not been checked.

### Limits and safety

- No recursion on the file's references. A segment may refer only to earlier ones that
  exist and are of a kind it may use.
- Every count and size is checked before memory is asked for, with limits on: segments;
  pixels of a page, a region and a symbol (`image.max_pixels` or less); symbols, and
  their pixels together; symbol instances.
- **A limit on work, not only memory:** a few bytes can ask for very many pixels, or the
  same large symbol placed again and again. Pixels decoded and pixels composed are
  counted against a budget (as in decision 0002).
- Indexing is checked in every build mode: no `@setRuntimeSafety(false)`, and checks
  that matter are written as errors rather than assertions, so ReleaseFast keeps them.

### Testing

- In the repository: streams we make ourselves, from our own bitmaps with `jbig2enc`,
  and small streams built by hand for each refusal and limit.
- **Outside it:** ITU's conformance data, by a test that runs when pointed at a local
  copy. Not committed, since its terms are unclear.
- Comparison with Poppler and MuPDF, pixel for pixel, on those and on the images in a
  sample of the books. Only counts are reported.
- Fuzzing, each safeguard removed in turn, every allocation failing, all build modes and
  musl.
- **The decoder is written from the text of T.88.** ITU's sample software and other
  decoders' source are not read or copied.

## Alternatives

| Option | For | Against |
|---|---|---|
| **Decode inside `image.decode`, fall back to `.codec`** (proposed) | every caller gets it | behaviour changes |
| A separate function the caller must ask for | nothing changes | callers that do nothing still show nothing |
| Build only what the samples use | less code to attack | other files in the world use the rest |

The rest of the standard is more code to get right for rare files. Step 4 can be
decided again when steps 1 to 3 are done.

## Questions for the maintainer (all settled: yes)

1. `image.decode` returns pixels for JBIG2, falling back to `.codec`? (Proposed: yes.)
2. Build all four steps, or stop after 3 and see? (Proposed: do 1 to 3, then decide.)
3. Keep ITU's package out of the repository and use it only locally for conformance
   tests? (Proposed: yes.)

## As built (2026-11-29): steps 1 to 3

`src/jbig2.zig` and `src/jbig2_arith.zig`, and `image.decode` uses them. The decoder is
written from the text of T.88; neither ITU's sample software nor another decoder's source
was read.

- **The sense of the bits:** ISO 32000-1 7.4.7 does not say it. A sample is 0 where
  JBIG2 says 1 (black), as Poppler has it; rendering confirmed black text.
- `DisplayList.omissions.jbig2` is no longer set: the interpreter does not decode, and a
  flag for any JBIG2 image would now mislead.
- A page marked as possibly coloured is `Unsupported`, even without a coloured segment.
- Unsupported data, in a mask too, goes to the caller's codec.
- **So does data that reaches a limit** (changed on 2026-11-30; the maintainer agreed to
  the recommendation). One sampled file does, and a caller with another decoder may still
  show it. **The data is then unscreened:** a limit may be reached because the file was
  made to use up resources, so the caller's decoder needs limits of its own. 0.8.0
  handed all JBIG2 on. The default limits are not raised. An image whose own size is over
  `image.max_pixels` is still `error.TooBig`.

### Checked

- **The standard's own data:** the arithmetic decoder's test sequence (H.2), and page 3
  of the example datastream (H.1: refinement, aggregation, a refined instance), whose
  bytes the tests quote. Poppler decodes that page to the same bytes.
- **Another encoder:** streams from `jbig2enc`: generic regions, with and without
  typical prediction, back to the bitmap they came from; symbols and text, to the bytes
  Poppler decodes them to (`jbig2enc`'s symbol coding is lossy).
- **The tests' own encoder,** with its own description of the templates and of where text
  instances go: templates 1 to 3, moved adaptive pixels, every corner, turned text,
  strips, operators, retained statistics, refinement in both templates. For what only
  this reaches, no outside data has been decoded.
- **The books:** the sample described above, at most 10 pages of each file, compared with
  Poppler image by image. Of 3,490 JBIG2 images, **3,460 are the same pixels and none
  differs** (691 with every bit turned, where `pdfimages` writes them so; presumably
  stencil masks, which was not confirmed). 20 are refused as unsupported (halftones, one
  file). **10 are refused as too large** (one file): its globals hold 576 dictionaries
  with about 957,000 symbols, which one image has decoded whole. With the limits raised
  it matches Poppler, after 1.3 billion units of work and 2.0 GB of memory.
- **ITU's conformance streams** (run locally, not committed): `F01_200_TT10` is
  identical. TT1, TT2 and `F01_200_TT9` need Huffman or MMR coding, and TT8 sets the
  colour flag of its page: unsupported. **TT3 to TT7 give `BadData`.** Poppler 26.01
  fails on TT3 to TT8, reading too many exported symbols from a dictionary, and MuPDF
  1.27 warns the same on TT3 and TT4 (the others were not tried with it). Why the
  streams fail is not known.
- Each safeguard was removed in turn: a test fails for each, with three exceptions that
  show in time only. Without the early return for a region of no pixels the tests take a
  minute longer; without the cost of a class of heights or of an export run they do not
  end. Two checks that others made redundant were removed.
- About 4 million changed and cut streams in ReleaseSafe on the finished decoder (and 2
  million on step 1 alone): no crash.

### Settled on 2026-11-30

The maintainer agreed to these recommendations:

- **Limits:** kept, with the handing on above. Storing symbols as packed bits is left for
  later: it should save much memory (not measured), but alone would not bring that file
  under the limits, and each page would still decode the whole shared set. If more such
  files turn up, keeping decoded globals between images needs its own design.
- **Step 4** (Huffman, MMR, halftones) is **put off:** in the sample, one file of 255
  needs any of it, and it is much more code for hostile data. Revisit if real files show
  more use (the sample is of books only), or if the viewer cannot decode them.

### Corrected sample (2026-11-30)

The same 2,000 books, with files now chosen by every image that `pdfimages -list` shows,
masks among them. **598 files (30%) have JBIG2,** not 255.

Features, from the segment headers of 20,863 images in at most 30 pages of each, all of
which parsed: arithmetic symbol dictionaries and text regions in 568 files, arithmetic
generic regions (template 0) in 379, **refinement or aggregation in 350** (not 9) and
global segments in 207; transposed text and immediate lossless text in 2 each; halftones
and stripes in 1 each. **No Huffman or MMR coding.**

Compared with Poppler, at most 10 pages of each: of 6,588 images, **6,558 are the same
pixels and none differs** (3,779 of them with every bit turned in what `pdfimages`
writes). 20 are unsupported (halftones, one file) and 10 past the default limits (one
file). This replaces the numbers under "As built". The decision to put step 4 off stands.

### Speed (2026-12-01)

The scan survey found JBIG2 slow: 85 of 2,000 files had a decode over a second, measured
in ReleaseSafe with four files at once. Timed one image at a time in ReleaseFast, on 204
images of 40 sampled files, the slowest was 271 ms (3,585 by 4,664 pixels) and nearly all
the time was in working out each pixel's context from its neighbours.

- **The change:** where the adaptive pixels are at their nominal places, as nearly always,
  a context is three runs of pixels from the two rows above and the row itself. Rows from
  the third on keep them as three windows that take one new pixel at a step. Other
  adaptive pixels, and the first two rows, use the general code as before. Safety checks
  are unchanged.
- **Result:** the three slowest of the 204 went from 271, 193 and 155 ms to 72, 65 and
  43. The output is the same bytes on all 204 images, and the Poppler comparison and the
  tests above hold. The tests now move one coordinate of an adaptive pixel at a time.
- **Tried and dropped:** shifting the arithmetic decoder's registers several bits at a
  time. It made no measurable difference.
- **Not done:** a profile of the rest (`perf` is not allowed on the development machine
  and Valgrind cannot run Zig's allocator there, so time was split by timers); one byte
  for each pixel is still used.
