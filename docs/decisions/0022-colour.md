# 0022: Colour: ICC profiles, default colour spaces, output intents, overprint

Status: **accepted** by the maintainer, 2026-12-08, with the output intent used unless turned off. Section 1 of "Left to do" (`docs/ROADMAP.md`); put off by 0021.

## Problem

`color.zig` treats an `ICCBased`, `CalGray` or `CalRGB` space as the device space with as many
components: the profile, gamma and matrix are ignored. `DeviceCMYK` is converted with one fixed
table. Default colour spaces (8.6.5.6), output intents (14.11.5) and rendering intents (8.6.5.8)
are not read. Overprint only sets `omissions.overprint`; transfer functions are ignored.

## Proposal

**pdf-zig converts to sRGB itself.** It already converts every colour; it would now do it with the
file's own profile. A viewer changes nothing: the RGB it gets is right. This takes "a colour
management engine" out of stage 7, as far as showing pages needs one (to sRGB only; no conversion
between other spaces, no printing).

### A. Calibrated and ICC spaces (`src/icc.zig`, `color.zig`)

- `CalGray`, `CalRGB`: gamma, matrix and white point (8.6.5.2, 8.6.5.3).
- ICC profiles of version 2 and 4, written from ICC.1: gray and RGB curve-and-matrix profiles
  (`curv`, `para`), and table profiles (`mft1`, `mft2`, `mAB`) for gray, RGB, CMYK and Lab, with a
  connection space of XYZ or Lab. The table for the rendering intent (`ri`, `RI`, an image's
  `Intent`) is taken, with the profile's first as the fallback.
- A profile that cannot be used falls back to its `Alternate`, then to the device space of `N`, as
  today, and sets a new `omissions.color_profile`.
- **Speed:** a profile is read once for a document and sampled into a grid (256 entries for one
  component, 33 per side for three, 17 for four) that images and shadings interpolate in.
- **Limits:** the profile is untrusted: its size, tag count, table sizes and channel counts are
  bounded and checked in every build mode.

### B. Default colour spaces and output intents

- `DefaultGray`, `DefaultRGB`, `DefaultCMYK` of the current resources replace the device space,
  also under `Indexed`, `Pattern`, `Separation` and `DeviceN` (8.6.5.6).
- Without a `DefaultCMYK`, a CMYK `DestOutputProfile` of the output intents is used for
  `DeviceCMYK`. The standard describes it for production and does not require it of a screen; an
  option turns it off.

### C. Overprint and transfer, passed on

New fields with defaults, so nothing breaks: where overprint is on, fill, stroke, text, image and
shading commands carry the overprint mode and, for CMYK and separation colours, the four inks;
a transfer function set by `TR` or `TR2` is given sampled. The RGB colour is not changed. A viewer
may ignore both.

## Testing

- From the standard and ICC.1: each curve and table type, built in the tests (no profile files in
  the repository).
- **An independent check:** against Little CMS (through Pillow) on the profiles installed on the
  development machine, with a stated tolerance.
- Damaged and hostile profiles, every allocation failing, fuzzing, safeguards removed in turn.
- Pages against Poppler (`rendercheck.py`).

## Alternatives

| Option | For | Against |
|---|---|---|
| **Convert in pdf-zig** (proposed) | right colours with no viewer work; images too | several hundred lines that read hostile data; approximates by grid |
| Hand profiles and components to the viewer (the roadmap's first idea) | the viewer can use Little CMS and the screen's own profile | every viewer needs a colour library; the display list must carry components; nothing improves until then |
| Both | most capable | the most work, with no user for the second yet |

## As built

### Step A: calibrated and ICC spaces (2026-12-08)

`src/icc.zig` (new), `src/color.zig` (`Space.icc`, `Calibrated`), `src/interp.zig` (intents),
`src/image.zig`, `src/icc_tests.zig`, `test/tools/icccheck.py`. As proposed, except:

- **No sampled grid:** a profile is evaluated for each colour, which is simpler and exact. Images
  keep the last colour of each of 4,096 slots. A 4 megapixel image (ReleaseSafe) takes as long as a
  device one where colours repeat, and 1.0 to 1.5 s instead of 0.14 s for random noise.
- The initial colour of a four-component ICC space is now all 0, as table 74 says (it was black).
- A rendering intent set after a colour converts that colour again.
- `Matte` is reported as approximate (`omissions.matte`) for calibrated and ICC images too, since it
  is taken out after conversion.

**Black point compensation** (asked of the maintainer and added, 2026-12-08). The first build
converted media-relative only, and Poppler's CMYK patches were up to 17 darker: it asks Little CMS to
map the darkest ink to the screen's black. pdf-zig now does the same for every intent but absolute,
linearly in XYZ. The black is the lightness of the darkest device colour; for a CMYK printer's
profile, of the inks its `B2A0` table gives for black (as ISO 18619 describes); for a perceptual or
saturation table of version 4, the fixed black of ICC.1. One lighter than L* 50 is ignored.

**Checked:** against Little CMS 2.17 with compensation on 152 profiles installed on the development
machine, to sRGB, media-relative: 145 differ by at most 6 of 255 in any channel. Of the other seven,
four CMYK profiles with very coarse tables differ by up to 22 (the two interpolate differently, and
compensation widens it near black); two RGB profiles with only a perceptual table differ by 11,
because Little CMS does not compensate for an intent that has no table of its own; one HDR profile
differs wholly: its curves pass 1, which ICC.1 10.18 says to clip and Little CMS does not. A page of
two profiles against Poppler (`rendercheck.py`) is alike, with a mean difference under 2.

**Also:** damaged and truncated profiles by the thousand, every allocation failing while a page with
these spaces is drawn, and each of the 31 safeguards of `test/tools/mutants-icc.py` removed in turn:
30 are caught (one by a test that no longer ends), and one cannot show on a 64-bit build (the length
check of a `curv` curve, which guards an overflow of 32 bits).

### Step B: default colour spaces and output intents (2026-12-08)

`color.Defaults`, `color.outputIntent`, `interp.Options.output_intent`. As proposed:

- The default spaces are applied after a space is parsed, when it is selected, so the document's
  cache of spaces does not depend on which resources are current.
- The initial colour is that of the device space named (black for `DeviceCMYK`), passed on unchanged.
- Of the output intents (at most 16 are looked at) the first with a CMYK profile that can be read is
  used. Intents of single pages (PDF 2.0) are not read.
- Not covered: the graphics state's initial black, which is never selected from resources, stays
  `DeviceGray`; a default ICC space with a `Range` other than 0 to 1 reads `Indexed` tables and image
  samples over that range.

**Against Poppler 26.01:** a page under a `DefaultCMYK` profile is alike. Poppler does not use the
output intent's profile for the same patches, even with a display profile given; pdf-zig's colours
there are those both give for the same profile as an `ICCBased` space.

The 11 safeguards of this step in `mutants-icc.py` are each caught when removed.

### Step C: overprint and transfer functions, passed on (2026-12-08)

`display.Overprint`, `display.Transfer`, new defaulted fields on the painting commands. As proposed:

- `inks` are given for `DeviceCMYK` and for `Indexed`, `Separation` and `DeviceN` spaces over it
  (through their tint function), also where a default space shows the colour. Mode 1 is reported
  only for `DeviceCMYK`; images and shadings carry neither inks nor mode (8.6.7).
- `TR2` comes before `TR`; of an array of four the first three are used. `Identity`, `Default` and
  a function that cannot be read give none. At most 256 graphics state dictionaries of a page have
  theirs read.
- Black generation, undercolour removal and halftones are not read: they matter only to a printer.
- `omissions.overprint` is still set, since the colours do not show it.

The 10 safeguards of this step in `mutants-icc.py` are each caught when removed.

**The whole of 0022:** 400 PDFs of the development machine render with no crash or failed page (ReleaseSafe).
Not done: a run over the maintainer's collection, other build modes, musl (these come with the release).
