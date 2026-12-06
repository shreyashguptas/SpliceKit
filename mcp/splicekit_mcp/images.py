"""MCP image content helpers and a dependency-free PNG encoder."""

import base64
import os
import struct
import zlib

from .sdk import Image


def _image_content(path=None, data=None, fmt=None):
    """MCP image content (the SDK's Image helper) for a local file or raw bytes, or None
    when an image cannot be returned: no Image class, the file does not exist, or empty
    data. Tools that return images carry NO return annotation on purpose: the SDK emits
    mixed text + image content only for unannotated tools (a `-> str` tool returning a
    list fails output validation)."""
    if Image is None:
        return None
    try:
        if data:
            return Image(data=data, format=(fmt or "jpeg"))
        if path and os.path.isfile(path):
            return Image(path=path)
    except Exception:
        return None
    return None


def _maybe_with_image(text, image):
    """[text, image] when an image is available, otherwise just the text."""
    return [text, image] if image is not None else text


def _decode_base64_image(b64):
    """Bytes for a base64 image string from the bridge; b'' when it is missing or invalid."""
    if not b64 or not isinstance(b64, str):
        return b""
    try:
        return base64.b64decode(b64)
    except Exception:
        return b""


def _png_encode(width: int, height: int, rgb: bytearray) -> bytes:
    """A minimal PNG (8-bit RGB, no filtering) from a packed RGB buffer."""
    stride = width * 3
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        raw += rgb[y * stride:(y + 1) * stride]

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes(raw), 6))
            + chunk(b"IEND", b""))


_PNG_CHANNELS = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}   # colour type -> samples per pixel


def _png_decode(data: bytes):
    """Decode a non-interlaced PNG (8- or 16-bit greyscale, grey+alpha, RGB, RGBA, or 8-bit
    palette) with the standard library only. Returns (width, height, rgb) where rgb is a
    bytearray of 8-bit R, G, B triples (16-bit samples keep their high byte; alpha is
    dropped, since a rendered frame is opaque). Raises ValueError for anything else."""
    if not data or data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG file")
    pos = 8
    ihdr = None
    palette = None
    idat = bytearray()
    while pos + 8 <= len(data):
        length, tag = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if tag == b"IHDR":
            ihdr = struct.unpack(">IIBBBBB", body[:13])
        elif tag == b"PLTE":
            palette = bytes(body).ljust(768, b"\0")   # an index past the palette reads black
        elif tag == b"IDAT":
            idat += body
        elif tag == b"IEND":
            break
    if ihdr is None:
        raise ValueError("PNG has no IHDR chunk")
    width, height, depth, ctype, _comp, _filt, interlace = ihdr
    if interlace:
        raise ValueError("interlaced PNG is not supported")
    if ctype not in _PNG_CHANNELS:
        raise ValueError(f"PNG colour type {ctype} is not supported")
    if depth not in (8, 16) or (ctype == 3 and depth != 8):
        raise ValueError(f"PNG bit depth {depth} (colour type {ctype}) is not supported")
    if ctype == 3 and not palette:
        raise ValueError("palette PNG without a PLTE chunk")
    if width <= 0 or height <= 0:
        raise ValueError("PNG has no pixels")

    channels = _PNG_CHANNELS[ctype]
    bpp = channels * depth // 8          # bytes per complete pixel (the filter unit)
    stride = width * bpp
    raw = zlib.decompress(bytes(idat))
    if len(raw) < height * (stride + 1):
        raise ValueError("PNG image data is truncated")

    out = bytearray(width * height * 3)
    prev = bytearray(stride)
    o = 0
    for y in range(height):
        start = y * (stride + 1)
        ftype = raw[start]
        line = bytearray(raw[start + 1:start + 1 + stride])
        if ftype == 1:      # Sub
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xFF
        elif ftype == 2:    # Up
            line = bytearray((a + b) & 0xFF for a, b in zip(line, prev))
        elif ftype == 3:    # Average
            for i in range(min(bpp, stride)):
                line[i] = (line[i] + (prev[i] >> 1)) & 0xFF
            for i in range(bpp, stride):
                line[i] = (line[i] + ((line[i - bpp] + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:    # Paeth (the first pixel has no left neighbour: its predictor is "up")
            for i in range(min(bpp, stride)):
                line[i] = (line[i] + prev[i]) & 0xFF
            for i in range(bpp, stride):
                a = line[i - bpp]
                b = prev[i]
                c = prev[i - bpp]
                pa = b - c if b >= c else c - b             # |p - a| with p = a + b - c
                pb = a - c if a >= c else c - a             # |p - b|
                pc = a + b - c - c
                pc = pc if pc >= 0 else -pc                 # |p - c|
                if pa <= pb and pa <= pc:
                    line[i] = (line[i] + a) & 0xFF
                elif pb <= pc:
                    line[i] = (line[i] + b) & 0xFF
                else:
                    line[i] = (line[i] + c) & 0xFF
        elif ftype != 0:
            raise ValueError(f"PNG row {y} has unknown filter type {ftype}")
        prev = line

        # 8-bit samples of this row: 16-bit keeps the high byte of each sample.
        samples = line if depth == 8 else line[0::2]
        if ctype == 2:
            out[o:o + width * 3] = samples
        elif ctype == 6:
            out[o + 0:o + width * 3:3] = samples[0::4]
            out[o + 1:o + width * 3:3] = samples[1::4]
            out[o + 2:o + width * 3:3] = samples[2::4]
        elif ctype == 0:
            out[o + 0:o + width * 3:3] = samples
            out[o + 1:o + width * 3:3] = samples
            out[o + 2:o + width * 3:3] = samples
        elif ctype == 4:
            grey = samples[0::2]
            out[o + 0:o + width * 3:3] = grey
            out[o + 1:o + width * 3:3] = grey
            out[o + 2:o + width * 3:3] = grey
        else:               # palette
            row = bytearray(width * 3)
            for x, index in enumerate(samples):
                row[x * 3:x * 3 + 3] = palette[index * 3:index * 3 + 3]
            out[o:o + width * 3] = row
        o += width * 3
    return width, height, out
