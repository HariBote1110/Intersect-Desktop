#!/usr/bin/env python3
"""Render the Secant firmware boot logo (Logo.bmp) on a black background.

The image replaces MdeModulePkg/Logo/Logo.bmp in the edk2 work tree (see
tools/firmware/build-edk2.sh). It is shown by LogoDxe and, through the ACPI
BGRT table, by Windows while it boots, so it is drawn at native pixel size on
pure black with no scaling.

Output format: 8-bit palettised uncompressed BMP (BI_RGB), the same layout as
the stock Logo.bmp. The artwork is pure grey (R = G = B), so the 256-level
grey palette holds every pixel exactly and the file stays small. BaseBmpSupportLib
accepts 8-bit BMPs with a colour map (TranslateBmpToGopBlt case 8).

Rendering is deterministic: the same Pillow and font produce the same bytes.

Usage: python3 make-logo.py [output.bmp]
Font: /System/Library/Fonts/Helvetica.ttc (face 1 = Helvetica Bold for the
product name, face 0 = Helvetica Regular for the subtitle). The sizes are
chosen so the capital "H" is 64 px high (title) and 22 px high (subtitle).
"""
import os
import sys

from PIL import Image, ImageDraw, ImageFont

FONT_PATH = "/System/Library/Fonts/Helvetica.ttc"
TITLE_FACE = 1      # Helvetica Bold
SUBTITLE_FACE = 0   # Helvetica Regular

# Helvetica's cap height is 72 px at a 100 px em size (measured with Pillow).
CAP_RATIO = 0.72
TITLE_CAP = 64
SUBTITLE_CAP = 22
TITLE_SIZE = round(TITLE_CAP / CAP_RATIO)        # 89
SUBTITLE_SIZE = round(SUBTITLE_CAP / CAP_RATIO)  # 31

TITLE_TEXT = "Intersect"
SUBTITLE_TEXT = "Secant Engine"
TITLE_COLOUR = (255, 255, 255)
SUBTITLE_COLOUR = (176, 176, 176)  # about #B0B0B0

MARGIN = 8
GAP = 26  # from the title baseline to the subtitle's cap top, in pixels

CANVAS_W = 800
CANVAS_H = 300


def render() -> Image.Image:
    title_font = ImageFont.truetype(FONT_PATH, TITLE_SIZE, index=TITLE_FACE)
    subtitle_font = ImageFont.truetype(FONT_PATH, SUBTITLE_SIZE, index=SUBTITLE_FACE)

    canvas = Image.new("RGB", (CANVAS_W, CANVAS_H), (0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    centre_x = CANVAS_W // 2

    # Anchor "ms": horizontally centred, on the baseline.
    title_baseline = 180
    subtitle_baseline = title_baseline + SUBTITLE_CAP + GAP
    draw.text((centre_x, title_baseline), TITLE_TEXT, font=title_font,
              fill=TITLE_COLOUR, anchor="ms")
    draw.text((centre_x, subtitle_baseline), SUBTITLE_TEXT, font=subtitle_font,
              fill=SUBTITLE_COLOUR, anchor="ms")

    # Crop to the ink, then add the margin on every side.
    left, top, right, bottom = canvas.getbbox()
    box = (left - MARGIN, top - MARGIN, right + MARGIN, bottom + MARGIN)
    return canvas.crop(box)


def main() -> None:
    here = os.path.dirname(os.path.abspath(__file__))
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "Logo.bmp")
    # The artwork is grey only, so mode "L" (8-bit, grey palette) is lossless.
    image = render().convert("L")
    image.save(out, format="BMP")
    print(f"make-logo: wrote {out} ({image.width}x{image.height})")


if __name__ == "__main__":
    main()
