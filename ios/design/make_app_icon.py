"""Draws the iPhone app icon: the Cracked Oura mark (ios/design/cracked-mark.png, the
cracked ring with a bar above it) filled with the app's violet accent gradient, its
cracks dark, on the app's navy background. The colour tells it from Oura's own white
mark on black at home-screen size.

Needs Pillow (python3 -m venv <dir> && <dir>/bin/pip install Pillow). Deterministic.
Run from anywhere:  <venv>/bin/python ios/design/make_app_icon.py [size] [out.png]
With no arguments it writes the shipped 1024x1024 AppIcon.png into the asset catalog;
any other size is the 1024 image scaled down, as a preview. Writes opaque RGB (no
alpha: iOS rounds the corners itself). Colours are ThemeValues.Palette
(ios/App/Sources/UI/ThemeValues.swift).
"""

import sys
from pathlib import Path

from PIL import Image, ImageChops

HERE = Path(__file__).resolve().parent
MARK = HERE / "cracked-mark.png"
SHIPPED = HERE.parent / "App/Sources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

BG_TOP, BG_BOTTOM = "#161B3D", "#06070F"  # bg2 -> bg0, as Theme.background
ACCENT, ACCENT_STRONG = "#8B7CFF", "#6D5DF2"
CRACK = "#06070F"  # bg0: the cracks read as gaps in the mark
SIDE = 1024
MARK_HEIGHT = 0.70  # of the side


def gradient(size, mask, top, bottom):
    return Image.composite(
        Image.new("RGB", size, bottom), Image.new("RGB", size, top), mask
    )


def draw():
    vertical = Image.linear_gradient("L").resize((SIDE, SIDE))
    # bg2 at the top fading to bg0 past the middle
    canvas = gradient(
        (SIDE, SIDE), vertical.point(lambda v: min(255, v * 8 // 5)), BG_TOP, BG_BOTTOM
    )

    mark = Image.open(MARK).convert("RGBA")
    mark = mark.crop(mark.getchannel("A").getbbox())
    h = round(SIDE * MARK_HEIGHT)
    w = round(mark.width * h / mark.height)
    mark = mark.resize((w, h), Image.LANCZOS)

    # accent top-left -> accentStrong bottom-right
    v = Image.linear_gradient("L").resize((w, h))
    diagonal = ImageChops.add(
        v, v.transpose(Image.Transpose.ROTATE_90).resize((w, h)), 2
    )
    fill = gradient((w, h), diagonal, ACCENT, ACCENT_STRONG)
    # The mark is white with black cracks: its lightness picks fill or crack.
    inked = Image.composite(fill, Image.new("RGB", (w, h), CRACK), mark.convert("L"))
    canvas.paste(inked, ((SIDE - w) // 2, (SIDE - h) // 2), mark.getchannel("A"))
    return canvas


if __name__ == "__main__":
    size = int(sys.argv[1]) if len(sys.argv) > 1 else SIDE
    out = Path(sys.argv[2]) if len(sys.argv) > 2 else SHIPPED
    icon = draw()
    if size != SIDE:
        icon = icon.resize((size, size), Image.LANCZOS)
    assert icon.mode == "RGB" and icon.size == (size, size)
    icon.save(out, "PNG", optimize=True)
    print(f"wrote {out} ({size}x{size}, RGB)")
