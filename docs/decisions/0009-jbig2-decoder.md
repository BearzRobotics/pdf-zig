# 0009: Decoding JBIG2

Status: **accepted** by the maintainer, 2026-11-29 ("yes to all three" of the questions
at the end). Being built. The maintainer had decided that pdf-zig gets its own decoder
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

## Progress

**Step 1 is built** (2026-11-29): `src/jbig2.zig` and `src/jbig2_arith.zig`: segment
headers, page information, extensions, the arithmetic decoder and generic regions by
every template. `image.decode` does not call it yet: that comes with step 2, since few
files can be decoded before then.

- The arithmetic decoder gives the test sequence of H.2.
- Of ITU's 10 conformance streams, the one that needs no more than step 1
  (`F01_200_TT10`) decodes identically to its bitmap. The other nine are refused as
  unsupported.
- Two streams from `jbig2enc`, with and without typical prediction, decode to the bitmap
  they were made from. Templates 1 to 3 and moved adaptive pixels are tested with the
  tests' own encoder, which writes H.2 too, and its own description of the templates.
  **So for those, no outside data has been decoded yet.**
- Each safeguard was removed in turn: a test fails for each but one. Without the check
  that returns early for a region of no pixels, the tests still pass, taking a minute
  longer in Debug: such a region can have 4,294,967,295 rows.
- 2.1 million changed and cut streams, in ReleaseSafe: no crash.
