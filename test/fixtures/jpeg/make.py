# SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
# Run: python3 -I make.py <directory>
# Test images of our own, encoded by libjpeg through PIL, with libjpeg's decoding
# of each as the reference.
import sys
from PIL import Image
out = sys.argv[1]
def picture(mode, w, h):
    im = Image.new(mode, (w, h))
    n = len(mode) if mode != "L" else 1
    px = []
    for y in range(h):
        for x in range(w):
            v = [(x * 7 + y * 3) % 256, (x * x + y * 5) % 256, 255 if (x // 5 + y // 3) % 2 else 20, (x * 11) % 256]
            px.append(v[0] if n == 1 else tuple(v[:n]))
    im.putdata(px)
    return im
cases = {
    "gray": ("L", dict()),
    "s444": ("RGB", dict(subsampling=0)),
    "s422": ("RGB", dict(subsampling=1)),
    "s420": ("RGB", dict(subsampling=2)),
    "cmyk": ("CMYK", dict()),
    "restart": ("RGB", dict(subsampling=2, restart_marker_blocks=3)),
    "progressive": ("RGB", dict(subsampling=2, progressive=True)),
    "progressive_gray": ("L", dict(progressive=True)),
    "progressive_restart": ("RGB", dict(subsampling=2, progressive=True, restart_marker_blocks=2)),
    "progressive_flat": ("RGB", dict(subsampling=0, progressive=True)),
}
def flat(mode, w, h):
    # Mostly one colour, so that blocks end early, many in a row.
    im = Image.new(mode, (w, h), (90, 140, 200))
    for x in range(w):
        im.putpixel((x, 3), (255, 255, 255))
        im.putpixel((x, h - 2), ((x * 29) % 256, 0, 0))
    return im
for name, (mode, options) in cases.items():
    path = f"{out}/{name}.jpg"
    (flat if name.endswith("flat") else picture)(mode, 37, 29).save(path, quality=85, **options)
    open(f"{out}/{name}.raw", "wb").write(Image.open(path).tobytes())
