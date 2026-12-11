# 0029: Decoding JPX (JPEG 2000)

Status: **taken** under the maintainer's instruction of 2026-12-10 for the items after 0.14.0:
write the design, take the recommended option, record it and go on. The maintainer has not read
this text.

## Problem

pdf-zig hands `JPXDecode` data to the caller. It is the main image codec of many scanned books,
and the maintainer chose on 2026-12-10 that pdf-zig has its own decoder, as for JPEG (0028).

## Proposal

`jpx.zig` (and more files beside it as it grows), written from ITU-T T.800 (06/2019), which is
JPEG 2000 part 1, with ISO 32000-1 7.4.9 for what PDF adds. The arithmetic coder of annex C is
the one of JBIG2, which `jbig2_arith.zig` already decodes.

| Handled | Not handled: the data is passed on as `.codec`, as now |
|---|---|
| The codestream of part 1: tiles and tile-parts, all five progression orders and changes of them, precincts, layers, packed packet headers, all code-block styles, region of interest | extensions of part 2 and later parts |
| The 5/3 and 9/7 wavelets, both component transforms, subsampled components | |
| Components of 1 to 16 bits | 17 to 38 bits |
| A JP2 or baseline JPX file: colour specification (enumerated and ICC), palette and component mapping, channel definitions (opacity) | other colour methods, animation and compositing |
| A bare codestream, which PDF does not allow but a reader may meet | |

**In `image.decode`.** The image dictionary's `/ColorSpace`, if there is one, decides how the
samples are read; otherwise the file's own colour specification does, and failing both the number
of channels. `/SMaskInData` takes alpha from an opacity channel. `/Decode` counts only for image
masks (table 89). Samples are given as 8 bits. `DecodeOptions` gets `jpx`, as it has `jpeg`.

**Hostile input.** The image's size, the number of components, tiles, precincts, code-blocks and
layers are all in the header and can be absurd for a tiny file: each is checked against a limit
before memory is taken, and the number of coding passes is bounded by the bit depth. Data that
ends early gives what was decoded and says so.

## Choices taken

1. **Written from the standard,** without reading another decoder's source, as `jpeg.zig` and
   `jbig2.zig` were. The clean-room rule was set for JBIG2; keeping it here costs little.
2. **Decode by default,** with an option to hand the data on, as for JPEG.
3. **8 bits out,** whatever the depth: `image.decode` gives 8-bit RGBA.
4. **Full resolution only at first.** The format allows a smaller picture to be decoded from the
   same data, which a viewer would like for thumbnails and zoomed-out pages; the interface leaves
   room for it and it is not built in these steps.
5. **Pure Zig, one thread, no vector code at first,** measured against OpenJPEG and written here.
6. **A damaged or cut-short image is shown as far as it goes,** not refused, once its header and
   some packet have been read.

7. **Colour in `image.decode`** (step E, taken while writing it): a `/ColorSpace` of the dictionary
   decides how many channels are colour and how they are read; with none, the file's enumerated
   colour space (grey, sRGB, sYCC converted to RGB, CMYK) or the signature of its ICC profile
   gives the count, else the channel count (1, 3 or 4). **The profile itself is not used.**
   Components smaller than the image (subsampling) are taken nearest-pixel. A palette is applied
   through `cmap`; an `Indexed` space takes the raw samples as its indices. An opacity channel
   (`cdef` type 1, or 2 for premultiplied) is alpha only when `/SMaskInData` is above 0 and the
   dictionary has no `/SMask`; premultiplied colours are divided out after conversion to RGB,
   which is exact only for RGB.
8. **A sample limit** beside the pixel limit: `Options.max_samples`, 200 million (pixels times
   components), since planes are held as 16 bits and a tile's working copy as 32.

## Speed and safeguards (measured 2026-12-11)

A 2000 by 1500 RGB picture (Mandelbrot with noise), one tile, five levels, one thread, ReleaseFast,
best of three, on a machine whose load average was about 15 (OpenJPEG 2.5.4 through Pillow measured
at the same time, mean of three, including Pillow's own copy):

| | pdf-zig | OpenJPEG |
|---|---|---|
| Lossless (5.8 MB file) | 1.26 s | 0.74 s |
| Lossy 9/7, ten to one (0.9 MB file) | 0.35 s | 0.19 s |

So about **1.7 times slower**. Nothing is tuned (no vector code, rows and columns filtered one by
one). The numbers are crude: one picture, a busy machine.

Tested: 15 pictures by Pillow and 18 by libopenjp2 through ctypes (every code-block style, a region of
interest, derived quantization, offsets down to one pixel) match OpenJPEG's decoding exactly, but the
two 9/7 ones, which differ by at most 1 in a sample. Hand-built data covers what that encoder cannot
make. 3000 rounds of damaged files and an allocation-failure sweep at every point of five decodes
give no crash and no leak. One guard has no test: a NaN from an overflowing 9/7 sum is turned to 0
before it is made an integer. Not covered by any file: several tile-parts per tile of our own making,
packed packet headers from a real encoder, and subsampled components (not tested at all: their planes are brought to the image's size by taking the nearest sample).

## Steps

One commit each, with tests and a safeguard check.

- **A.** JP2 boxes and the codestream's headers.
- **B.** Packets: tag trees, progression orders, packet headers, which bytes belong to which
  code-block.
- **C.** Code-block decoding: the three coding passes.
- **D.** Dequantisation, wavelets, component transforms: samples out.
- **E.** `image.decode`: colour, palette, opacity.
- **F.** Randomized tests on damaged data; speed measured.

## Testing

Pictures of our own encoded with OpenJPEG through Pillow, compared with what OpenJPEG decodes them
to: equal for the reversible kind, within a stated tolerance for the irreversible one. The worked
example of T.800 J.10 for the first stages. Features that encoder cannot produce are tested with
hand-built data, and which ones were only tested that way is written down here when it is known.
A comparison over the maintainer's collection needs their agreement and reports counts only.
