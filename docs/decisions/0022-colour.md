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
