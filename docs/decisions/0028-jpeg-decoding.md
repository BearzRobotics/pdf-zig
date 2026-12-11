# 0028: Decoding JPEG

Status: **taken** under the maintainer's instruction of 2026-12-10 for the items after 0.14.0:
write the design, take the recommended option, record it and go on. The maintainer has not read
this text; changing a choice later is expected to be cheap.

## Problem

pdf-zig hands `DCTDecode` data to the caller (`image.decode` gives `.codec`), so every program
needs a JPEG library to show most photographs and scans. The maintainer chose on 2026-12-10 that
pdf-zig has its own JPEG and JPX decoders.

## Proposal

`jpeg.zig`, written from ITU-T T.81 (the JPEG standard), with Adobe's marker as ISO 32000-1
7.4.8 and its table 13 need it.

| Handled | Not handled: the data is passed on as `.codec`, as now |
|---|---|
| Huffman coding: baseline, extended sequential and progressive | arithmetic coding, lossless and hierarchical modes |
| 8 bits per sample | 12 bits |
| 1, 3 and 4 components; every sampling factor from 1 to 4 | other component counts |
| restart markers, several scans | |
| YCbCr and YCCK to RGB and CMYK, by the Adobe marker, else `/ColorTransform`, else the default of table 13 | |

`jpeg.decode(allocator, data, options)` gives the samples, one byte each, interleaved, with the
width, height and component count. `image.decode` uses it and applies the colour space, decode
array and masks as it already does for a caller's codec (`fromSamples`). A JPEG soft mask is
decoded the same way.

**Hostile input.** The size is checked against `max_pixels` before anything is allocated. A
progressive file may repeat scans without end, so the number of scans is bounded, and the work
done is bounded by the number of blocks times that bound. Data that ends early gives the part
decoded and says so; the rest is grey.

## Choices taken

1. **`image.decode` decodes JPEG by default.** A caller that prefers its own library (for speed)
   can ask for the data as before, through an option. The other choice, decoding only when asked,
   would leave existing callers as they are but make nobody's life easier.
2. **Match libjpeg where the standard leaves room:** the same accurate integer IDCT behaviour is
   aimed at, and subsampled colour is upsampled with the triangle filter that libjpeg uses by
   default, so that pages look as they did. T.81 fixes neither.
3. **Pure Zig, no vector code at first.** Correctness first; measure, then decide.

## Steps

One commit each, with tests and a safeguard check.

- **A.** Markers, tables and sequential Huffman decoding of the coefficients.
- **B.** IDCT, upsampling and colour: samples out; use it in `image.decode`. (A and B were
  committed together: the coefficients alone had nothing to be compared with.)
- **C.** Progressive.
- **D.** Comparison with libjpeg on the test files and on files made with `cjpeg`; randomized
  tests on damaged data; speed measured against libjpeg and written here.

## Testing

Samples compared with libjpeg's output within a stated tolerance, not for equality. The files in
the test set are made by us; a comparison over the maintainer's collection needs their agreement
and reports counts only.

## Measured (2026-12-11)

`ReleaseFast`, best of 15, one thread, on a picture of 2480 by 3508 pixels made for this, against
libjpeg 8.0 as libjpeg-turbo (which uses vector instructions) through Pillow, on a machine that
was busy with other work. Pillow's times include opening the file.

| Picture, quality 85 | pdf-zig | libjpeg-turbo |
|---|---|---|
| RGB, chroma halved both ways | 149 ms | 52 ms |
| the same, progressive | 208 ms | 127 ms |
| RGB, full chroma | 223 ms | 80 ms |
| gray | 33 ms | 8 ms |

Two things were changed after the first measurement, neither of which changes a sample: columns of
a block with nothing past the first coefficient skip the sums, and one component, or three
turned into RGB, has a loop of its own. Vector code is still left out (choice 3): a caller that
needs the speed can take the data and use its own library.

**Compared with libjpeg:** every picture in `test/fixtures/jpeg` is within 3 of libjpeg's samples,
with a mean difference of at most 0.5. No comparison over a collection of real files was made.
