#!/usr/bin/env python3
"""Render the Secant firmware boot logo (Logo.bmp): the Intersect mark on black.

The image replaces MdeModulePkg/Logo/Logo.bmp in the edk2 work tree (see
tools/firmware/build-edk2.sh). It is shown by LogoDxe and, through the ACPI
BGRT table, by Windows while it boots, so it is drawn at native pixel size on
pure black with no scaling.

The mark is drawn by the brand renderer (Packaging/Branding/render.swift), the
same geometry as the app icon and the SVG masters. The mark is white on black,
about 120 px high, with an 8 px black margin on every side.

Output format: 8-bit palettised uncompressed BMP (BI_RGB), the same layout as
the stock Logo.bmp. The artwork is pure grey (R = G = B), so the 256-level
grey palette holds every pixel exactly and the file stays small. BaseBmpSupportLib
accepts 8-bit BMPs with a colour map (TranslateBmpToGopBlt case 8).

Rendering is deterministic: the same Swift toolchain produces the same bytes.

Usage: python3 make-logo.py [output.bmp]
Needs: swift (Xcode command line tools) and Pillow.
"""
import os
import shutil
import subprocess
import sys
import tempfile

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
# vmm_research/tools/firmware/logo -> repository root (four levels up).
REPO = os.path.normpath(os.path.join(HERE, "..", "..", "..", ".."))
RENDER = os.path.join(REPO, "Packaging", "Branding", "render.swift")

CANVAS_W = 400
CANVAS_H = 300
# One mark unit is LOGO_SCALE px. The ink of the mark is 114 units high (the
# rounded corners and the 10-unit stroke included), so 120 / 114 gives a mark
# about 120 px high and about 184 px wide.
LOGO_SCALE = 120 / 114
MARGIN = 8


def render_mark(png_path: str) -> Image.Image:
    subprocess.run(
        ["swift", RENDER, "mark", png_path, str(CANVAS_W), str(CANVAS_H),
         f"{LOGO_SCALE:.10f}", "white", "black"],
        check=True,
    )
    # The background is opaque black, so the grey conversion is exact.
    return Image.open(png_path).convert("L")


def render() -> Image.Image:
    work = tempfile.mkdtemp(prefix="secant-logo-")
    try:
        canvas = render_mark(os.path.join(work, "mark.png"))
    finally:
        shutil.rmtree(work, ignore_errors=True)
    # Crop to the ink, then add the black margin on every side.
    left, top, right, bottom = canvas.getbbox()
    box = (left - MARGIN, top - MARGIN, right + MARGIN, bottom + MARGIN)
    return canvas.crop(box)


def main() -> None:
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "Logo.bmp")
    image = render()
    image.save(out, format="BMP")
    print(f"make-logo: wrote {out} ({image.width}x{image.height})")


if __name__ == "__main__":
    main()
