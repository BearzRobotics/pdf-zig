# SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
# Run: python3 -I make.py <directory>
# Test images of our own, encoded by OpenJPEG through Pillow, with OpenJPEG's
# decoding of each as the reference.
import sys
from PIL import Image
out = sys.argv[1]

def picture(mode, w, h):
    im = Image.new("RGBA", (w, h))
    for y in range(h):
        for x in range(w):
            im.putpixel((x, y), ((x * 7 + y * 3) % 256, (x * x + y * 5) % 256,
                                 255 if (x // 5 + y // 3) % 2 else 20, (x * 11 + y) % 256))
    if mode == "I;16":
        deep = Image.new("I;16", (w, h))
        for y in range(h):
            for x in range(w):
                deep.putpixel((x, y), (x * 1700 + y * 300) % 65536)
        return deep
    return im.convert(mode) if mode != "RGBA" else im

cases = {
    "gray": ("L", "jp2", {}),
    "rgb": ("RGB", "jp2", {"mct": 1}),
    "rgba": ("RGBA", "jp2", {}),
    "deep": ("I;16", "jp2", {}),
    "bare": ("RGB", "j2k", {}),
    "lossy": ("RGB", "jp2", {"irreversible": True, "quality_mode": "rates", "quality_layers": [6], "mct": 1}),
    "tiles": ("RGB", "jp2", {"tile_size": (16, 16)}),
    "layers": ("RGB", "jp2", {"quality_mode": "rates", "quality_layers": [40, 10, 1]}),
    "rlcp": ("RGB", "jp2", {"progression": "RLCP", "quality_mode": "rates", "quality_layers": [20, 1]}),
    "rpcl": ("RGB", "jp2", {"progression": "RPCL", "precinct_size": (16, 16), "codeblock_size": (8, 8), "num_resolutions": 3}),
    "pcrl": ("RGB", "jp2", {"progression": "PCRL", "precinct_size": (16, 16), "codeblock_size": (8, 8), "num_resolutions": 3}),
    "cprl": ("RGB", "jp2", {"progression": "CPRL", "tile_size": (24, 24), "precinct_size": (16, 16), "codeblock_size": (8, 8), "num_resolutions": 3}),
    "offset": ("RGB", "jp2", {"offset": (5, 3), "tile_offset": (1, 2), "tile_size": (20, 20)}),
    "offset_rpcl": ("RGB", "jp2", {"offset": (13, 11), "tile_offset": (2, 1), "tile_size": (28, 28), "progression": "RPCL", "precinct_size": (16, 16), "codeblock_size": (8, 8), "num_resolutions": 3}),
    "offset_pcrl": ("RGB", "jp2", {"offset": (13, 11), "tile_offset": (2, 1), "tile_size": (28, 28), "progression": "PCRL", "precinct_size": (16, 16), "codeblock_size": (8, 8), "num_resolutions": 3}),
}
for name, (mode, kind, options) in cases.items():
    path = f"{out}/{name}.{kind}"
    picture(mode, 37, 29).save(path, **options)
    decoded = Image.open(path)
    decoded.load()
    data = decoded.tobytes()
    open(f"{out}/{name}.raw", "wb").write(data)
