"""Draws the iPhone app icon: a thick violet ring with a crescent moon in it, on the
app's dark background.

Plain Python (zlib only). Writes an opaque RGB PNG (colour type 2, no alpha: iOS
rounds the corners itself).
Run from anywhere:  python3 ios/design/make_app_icon.py [size] [out.png]
With no arguments it writes the shipped 1024x1024 AppIcon.png into the asset catalog.
Colours are ThemeValues.Palette (ios/App/Sources/UI/ThemeValues.swift).
"""

import math
import struct
import sys
import zlib
from pathlib import Path

BG_TOP, BG_BOTTOM = 0x161B3D, 0x06070F  # bg2 -> bg0, as Theme.background
ACCENT, ACCENT_STRONG = 0x8B7CFF, 0x6D5DF2
MOON = 0xE8EAF6  # text

# Geometry as fractions of the side, so any size draws the same picture.
RING_OUTER, RING_WIDTH = 0.30, 0.115  # ring 60% of the canvas wide
MOON_R, MOON_DX, MOON_DY = 0.125, -0.018, 0.0  # the lit disc, nudged left of centre
CUT_R, CUT_DX, CUT_DY = 0.105, 0.052, -0.040  # the disc taken out of it, up and right

SHIPPED = (
    Path(__file__).resolve().parent.parent
    / "App/Sources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
)


def rgb(c):
    return (c >> 16) & 255, (c >> 8) & 255, c & 255


def mix(a, b, t):
    return tuple(x + (y - x) * t for x, y in zip(a, b))


def cover(d):
    """Pixel coverage of a shape from its signed distance in pixels (negative inside).

    Gives a one-pixel antialiased edge.
    """
    return min(1.0, max(0.0, 0.5 - d))


def draw(size):
    s = float(size)
    c = s / 2
    r_mid, half = (RING_OUTER - RING_WIDTH / 2) * s, RING_WIDTH / 2 * s
    mx, my, mr = c + MOON_DX * s, c + MOON_DY * s, MOON_R * s
    kx, ky, kr = mx + CUT_DX * s, my + CUT_DY * s, CUT_R * s
    top, bottom, a, b, moon = (
        rgb(BG_TOP),
        rgb(BG_BOTTOM),
        rgb(ACCENT),
        rgb(ACCENT_STRONG),
        rgb(MOON),
    )
    rows = []
    for y in range(size):
        py = y + 0.5
        # bg2 at the top fading to bg0 past the middle
        bg = mix(top, bottom, min(1.0, py / s * 1.6))
        row = bytearray(b"\0")  # filter type 0
        for x in range(size):
            px = x + 0.5
            col = bg
            ring = cover(abs(math.hypot(px - c, py - c) - r_mid) - half)
            if ring:
                # accent top-left -> accentStrong bottom-right
                t = min(1.0, max(0.0, ((px + py) / (2 * s) - 0.2) / 0.6))
                col = mix(col, mix(a, b, t), ring)
            crescent = min(
                cover(math.hypot(px - mx, py - my) - mr),
                1.0 - cover(math.hypot(px - kx, py - ky) - kr),
            )
            if crescent > 0:
                col = mix(col, moon, crescent)
            row += bytes(round(v) for v in col)
        rows.append(bytes(row))
    return b"".join(rows)


def png(size, raw):
    def chunk(kind, data):
        return (
            struct.pack(">I", len(data))
            + kind
            + data
            + struct.pack(">I", zlib.crc32(kind + data))
        )

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)  # 8-bit RGB, no alpha
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


if __name__ == "__main__":
    size = int(sys.argv[1]) if len(sys.argv) > 1 else 1024
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else SHIPPED
    data = png(size, draw(size))
    assert data[12:16] == b"IHDR"
    assert struct.unpack(">IIBB", data[16:26]) == (size, size, 8, 2)
    out.write_bytes(data)
    print(f"wrote {out} ({size}x{size}, RGB)")
