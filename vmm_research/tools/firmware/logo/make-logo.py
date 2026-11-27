#!/usr/bin/env python3
"""Render the Secant firmware boot logo (Logo.bmp) on a black background.

The image replaces MdeModulePkg/Logo/Logo.bmp in the edk2 work tree (see
tools/firmware/build-edk2.sh). It is shown by LogoDxe and, through the ACPI
BGRT table, by Windows while it boots, so it is drawn at native pixel size on
pure black with no scaling.

Layout (output pixels, top to bottom, centred on the mark):
  - the Intersect mark, white, about 240 px high (ink height);
  - the wordmark "Intersect", pure white, Helvetica Neue Medium 64 px, letter
    spacing +2 px, 44 px below the mark's ink;
  - "DESKTOP", grey 154 (#9A9A9A), Helvetica Neue Regular 30 px, letter
    spacing +8 px, 16 px below the wordmark's ink.
The whole image is cropped to its ink and given an 8 px black margin on every
side.

The mark is drawn by the brand renderer (Packaging/Branding/render.swift), the
same geometry as the app icon and the SVG masters.

Output format: 8-bit palettised uncompressed BMP (BI_RGB), the same layout as
the stock Logo.bmp. The artwork is pure grey (R = G = B), so the 256-level
grey palette holds every pixel exactly and the file stays small. BaseBmpSupportLib
accepts 8-bit BMPs with a colour map (TranslateBmpToGopBlt case 8).

Rendering is deterministic: the same Swift toolchain, Pillow and font produce
the same bytes.

Usage: python3 make-logo.py [--preview preview.png] [output.bmp]
Needs: swift (Xcode command line tools) and Pillow.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

HERE = os.path.dirname(os.path.abspath(__file__))
# vmm_research/tools/firmware/logo -> repository root (four levels up).
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
RENDER = os.path.join(REPO, "Packaging", "Branding", "render.swift")

FONT_PATH = "/System/Library/Fonts/HelveticaNeue.ttc"

CANVAS = 800  # square working canvas; the mark is centred on it
# One mark unit is LOGO_SCALE px. The ink of the mark is 114 units high (the
# rounded corners and the 10-unit stroke included), so 240 / 114 gives a mark
# about 240 px high and about 368 px wide.
LOGO_SCALE = 240 / 114
MARGIN = 8

WORD_TEXT = "Intersect"
WORD_STYLE = "Medium"
WORD_SIZE = 64
WORD_SPACING = 2
WORD_COLOUR = 255
WORD_GAP = 44  # from the mark's ink bottom to the wordmark's ink top

SUB_TEXT = "DESKTOP"
SUB_STYLE = "Regular"
SUB_SIZE = 30
SUB_SPACING = 8
SUB_COLOUR = 154  # #9A9A9A
SUB_GAP = 16  # from the wordmark's ink bottom to the DESKTOP ink top


def render_mark(png_path: str) -> Image.Image:
    subprocess.run(
        ["swift", RENDER, "mark", png_path, str(CANVAS), str(CANVAS),
         f"{LOGO_SCALE:.10f}", "white", "black"],
        check=True,
    )
    # The background is opaque black, so the grey conversion is exact.
    return Image.open(png_path).convert("L")


def find_face(path: str, style: str) -> int:
    """Return the face index in a .ttc whose Pillow style name is `style`."""
    for index in range(64):
        try:
            font = ImageFont.truetype(path, 16, index=index)
        except OSError:
            break
        if font.getname()[1] == style:
            return index
    raise LookupError(f"no face with style {style!r} in {path}")


def load_font(style: str, size: int) -> ImageFont.FreeTypeFont:
    return ImageFont.truetype(FONT_PATH, size, index=find_face(FONT_PATH, style))


def text_mask(text: str, font: ImageFont.FreeTypeFont, spacing: int) -> Image.Image:
    """Draw `text` with per-glyph letter spacing; return a mask cropped to its ink.

    Each glyph advances by font.getlength(ch) + spacing; there is no spacing
    after the last glyph.
    """
    pad = font.size * 2
    width = int(sum(font.getlength(ch) for ch in text) + spacing * (len(text) - 1)) + 2 * pad
    mask = Image.new("L", (width, font.size * 3), 0)
    draw = ImageDraw.Draw(mask)
    x = float(pad)
    for ch in text:
        draw.text((round(x), font.size), ch, font=font, fill=255)
        x += font.getlength(ch) + spacing
    return mask.crop(mask.getbbox())


def place_centred(canvas: Image.Image, mask: Image.Image, colour: int,
                  centre_x: float, top: int) -> int:
    """Paste `mask` in `colour` with its ink centred on centre_x and its top row at `top`.

    Returns the exclusive bottom row of the pasted ink.
    """
    left = round(centre_x - mask.width / 2)
    canvas.paste(colour, (left, top, left + mask.width, top + mask.height), mask)
    return top + mask.height


def render() -> Image.Image:
    work = tempfile.mkdtemp(prefix="secant-logo-")
    try:
        canvas = render_mark(os.path.join(work, "mark.png"))
    finally:
        shutil.rmtree(work, ignore_errors=True)

    mark_left, mark_top, mark_right, mark_bottom = canvas.getbbox()
    centre_x = (mark_left + mark_right) / 2

    word_font = load_font(WORD_STYLE, WORD_SIZE)
    word_mask = text_mask(WORD_TEXT, word_font, WORD_SPACING)
    word_top = mark_bottom + WORD_GAP
    word_bottom = place_centred(canvas, word_mask, WORD_COLOUR, centre_x, word_top)

    sub_font = load_font(SUB_STYLE, SUB_SIZE)
    sub_mask = text_mask(SUB_TEXT, sub_font, SUB_SPACING)
    place_centred(canvas, sub_mask, SUB_COLOUR, centre_x, word_bottom + SUB_GAP)

    # Crop to the ink, then add the black margin on every side.
    left, top, right, bottom = canvas.getbbox()
    box = (left - MARGIN, top - MARGIN, right + MARGIN, bottom + MARGIN)
    return canvas.crop(box)


def main() -> None:
    parser = argparse.ArgumentParser(description="Render the Secant boot logo.")
    parser.add_argument("output", nargs="?", default=os.path.join(HERE, "Logo.bmp"),
                        help="BMP output path (default: Logo.bmp beside this script)")
    parser.add_argument("--preview", metavar="PNG",
                        help="also save the same image as a PNG")
    args = parser.parse_args()

    # The artwork is grey only, so mode "L" (8-bit, grey palette) is lossless.
    image = render()
    image.save(args.output, format="BMP")
    print(f"make-logo: wrote {args.output} ({image.width}x{image.height})")
    if args.preview:
        image.save(args.preview, format="PNG")
        print(f"make-logo: wrote preview {args.preview}")


if __name__ == "__main__":
    main()
