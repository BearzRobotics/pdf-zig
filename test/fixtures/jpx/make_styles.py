# SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
# Run: python3 -I make_styles.py <directory>
# Pillow cannot set the code-block style, so these are encoded by OpenJPEG's
# library through ctypes (parameters laid out as in openjpeg.h 2.5, with the
# offsets found from the defaults). Each decoded again by Pillow as reference.
import ctypes, struct, sys
from PIL import Image
out = sys.argv[1]
lib = ctypes.CDLL("libopenjp2.so.7")
for name in ("opj_image_create", "opj_create_compress", "opj_stream_create_default_file_stream"):
    getattr(lib, name).restype = ctypes.c_void_p
for name in ("opj_setup_encoder", "opj_start_compress"):
    getattr(lib, name).argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
for name in ("opj_encode", "opj_end_compress"):
    getattr(lib, name).argtypes = [ctypes.c_void_p, ctypes.c_void_p]
lib.opj_stream_create_default_file_stream.argtypes = [ctypes.c_char_p, ctypes.c_int]

class Comp(ctypes.Structure):
    _fields_ = [(n, ctypes.c_uint32) for n in "dx dy w h x0 y0 prec bpp sgnd resno factor".split()] + \
               [("data", ctypes.POINTER(ctypes.c_int32)), ("alpha", ctypes.c_uint16)]

handler = ctypes.CFUNCTYPE(None, ctypes.c_char_p, ctypes.c_void_p)
report = handler(lambda message, _: print(message.decode().strip()))

def pixel(x, y, c, noise):
    v = [(x * 7 + y * 3) % 256, (x * x + y * 5) % 256, 255 if (x // 5 + y // 3) % 2 else 20][c]
    if noise:
        v = (v + ((x * 2654435761 + y * 40503 + c * 977) >> 7) % 61) % 256
    return v

def encode(path, w, h, mode, irreversible=0, roi=0, noise=False, x0=0, y0=0, resolutions=4):
    n = 3
    parameters = ctypes.create_string_buffer(40000)
    lib.opj_set_default_encoder_parameters(parameters)
    p = bytearray(parameters.raw)
    struct.pack_into("<i", p, 4796, 1)             # tcp_numlayers
    struct.pack_into("<i", p, 20, 1)               # cp_disto_alloc: by rate
    struct.pack_into("<f", p, 4800, 0.0)           # tcp_rates[0]: lossless
    struct.pack_into("<i", p, 5600, resolutions)            # numresolution
    struct.pack_into("<i", p, 5612, mode)          # code-block style
    struct.pack_into("<i", p, 5616, irreversible)
    if roi:
        struct.pack_into("<ii", p, 5620, 0, roi)   # roi_compno, roi_shift
    ctypes.memmove(parameters, bytes(p), len(p))
    cp = (ctypes.c_uint32 * (9 * n))()
    for i in range(n):
        cp[i * 9:i * 9 + 9] = [1, 1, w, h, 0, 0, 8, 8, 0]
    image = lib.opj_image_create(n, cp, 1)
    head = (ctypes.c_uint32 * 6).from_address(image)
    head[0], head[1] = x0, y0
    head[2], head[3] = x0 + w, y0 + h
    comps = ctypes.POINTER(Comp).from_address(image + 24)
    for c in range(n):
        for y in range(h):
            for x in range(w):
                comps[c].data[y * w + x] = pixel(x, y, c, noise)
    codec = lib.opj_create_compress(0)
    lib.opj_set_error_handler.argtypes = lib.opj_set_warning_handler.argtypes = [ctypes.c_void_p, handler, ctypes.c_void_p]
    lib.opj_set_error_handler(codec, report, None)
    lib.opj_set_warning_handler(codec, report, None)
    assert lib.opj_setup_encoder(codec, parameters, image)
    stream = lib.opj_stream_create_default_file_stream(path.encode(), 0)
    assert lib.opj_start_compress(codec, image, stream)
    assert lib.opj_encode(codec, stream)
    assert lib.opj_end_compress(codec, stream)
    lib.opj_stream_destroy.argtypes = [ctypes.c_void_p]
    lib.opj_stream_destroy(stream)

def derived(source, target):
    # The same data with one quantization step for the lowest band, from which
    # the others are derived (E-5): OpenJPEG decodes it as the reference.
    data = open(source, "rb").read()
    at = data.index(b"\xff\x5c")
    length = struct.unpack(">H", data[at + 2:at + 4])[0]
    style = data[at + 4]
    first = data[at + 5:at + 7]
    assert style & 31 == 2
    patched = b"\xff\x5c" + struct.pack(">H", 5) + bytes([(style & 0xe0) | 1]) + first
    open(target, "wb").write(data[:at] + patched + data[at + 2 + length:])

cases = {
    "style_bypass": (37, 29, 1, {}),
    "style_reset": (37, 29, 2, {}),
    "style_termall": (37, 29, 4, {}),
    "style_causal": (37, 29, 8, {}),
    "style_pterm": (37, 29, 16, {}),
    "style_segment": (37, 29, 32, {}),
    "style_bypass_termall": (37, 29, 5, {}),
    "style_all": (37, 29, 63, {}),
    "roi": (37, 29, 0, {"roi": 6}),
    "noise_bypass": (61, 45, 1, {"noise": True}),
    "noise_plain": (61, 45, 0, {"noise": True}),
    "noise_causal_segment": (61, 45, 8 | 32, {"noise": True}),
    "lossy_noise": (61, 45, 0, {"noise": True, "irreversible": 1}),
    "tiny_offset": (1, 1, 0, {"x0": 1, "y0": 1, "resolutions": 2}),
    "thin_offset": (1, 9, 0, {"x0": 1, "resolutions": 2}),
    "wide_offset": (9, 1, 0, {"y0": 1, "resolutions": 2}),
    "odd_offset": (13, 7, 0, {"x0": 3, "y0": 5, "resolutions": 2}),
}
for name, (w, h, mode, options) in cases.items():
    path = f"{out}/{name}.j2k"
    encode(path, w, h, mode, **options)
    decoded = Image.open(path)
    decoded.load()
    assert decoded.size == (w, h) and decoded.mode == "RGB", (name, decoded.size, decoded.mode)
    open(f"{out}/{name}.raw", "wb").write(decoded.tobytes())

derived(f"{out}/lossy_noise.j2k", f"{out}/derived.j2k")
decoded = Image.open(f"{out}/derived.j2k")
decoded.load()
open(f"{out}/derived.raw", "wb").write(decoded.tobytes())
