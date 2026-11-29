#!/usr/bin/env python3
"""Writes the colour I-beam cursor that the Intersect guest tools use for Text Select.

Windows' default I-beam is a monochrome (AND/XOR) cursor. viogpudo's hardware cursor refuses
monochrome shapes, so Windows falls back to a slow software cursor over text. This script makes a
32-bit (ARGB) .cur with the standard I-beam look: a white I-beam with a 1 px opaque black outline.

Output: Packaging/GuestTools/cursors/intersect-ibeam.cur by default, or the path given with --out.
The output depends only on this file, so the same bytes come out on every run. Standard library only.

Each image is a BMP entry (BITMAPINFOHEADER, bottom-up BGRA pixels, then an all-zero 1 bpp AND mask,
which is ignored when alpha is used). PNG-compressed entries are not written.
"""

import argparse
import os
import struct

SIZES = (32, 48, 64)

WHITE = (255, 255, 255, 255)
BLACK = (0, 0, 0, 255)
CLEAR = (0, 0, 0, 0)

ICON_DIR_HEADER = 6
ICON_DIR_ENTRY = 16
BITMAP_INFO_HEADER = 40


def stroke_width(size):
    """Stem and serif thickness: 1 px at 32, 2 px at 48 and 64 (size / 32, rounded half up)."""
    return max(1, (size + 16) // 32)


def draw_white_ibeam(size):
    """Returns the set of white pixels (x, y) and the hotspot (x, y) for one size.

    The stem is centred horizontally, spans the middle half of the height, and has a horizontal
    serif at the top and at the bottom. The serifs are about 0.22 x size wide in total.
    """
    width = stroke_width(size)
    top = int(size * 0.25 + 0.5)
    bottom = size - 1 - top
    stem_x0 = (size - width) // 2
    serif_total = max(width, int(size * 0.22 + 0.5))
    serif_half = (serif_total - width) // 2
    serif_x0 = stem_x0 - serif_half
    serif_x1 = stem_x0 + width - 1 + serif_half

    white = set()
    for y in range(top, bottom + 1):
        for x in range(stem_x0, stem_x0 + width):
            white.add((x, y))
    serif_rows = list(range(top, top + width)) + list(range(bottom - width + 1, bottom + 1))
    for y in serif_rows:
        for x in range(serif_x0, serif_x1 + 1):
            white.add((x, y))

    hotspot = (stem_x0 + (width - 1) // 2, size // 2)
    return white, hotspot


def render(size):
    """Returns the rows of the image, top row first, as RGBA tuples, and the hotspot."""
    white, hotspot = draw_white_ibeam(size)
    rows = []
    for y in range(size):
        row = []
        for x in range(size):
            if (x, y) in white:
                row.append(WHITE)
                continue
            outlined = any(
                (x + dx, y + dy) in white
                for dx in (-1, 0, 1)
                for dy in (-1, 0, 1)
                if (dx or dy)
            )
            row.append(BLACK if outlined else CLEAR)
        rows.append(row)
    return rows, hotspot


def encode_bmp_image(size, rows):
    """A BMP entry for one cursor image: BITMAPINFOHEADER, BGRA pixels bottom-up, and the AND mask."""
    mask_stride = ((size + 31) // 32) * 4
    mask_bytes = mask_stride * size
    pixel_bytes = size * size * 4
    header = struct.pack(
        "<IiiHHIIiiII",
        BITMAP_INFO_HEADER,  # biSize
        size,  # biWidth
        size * 2,  # biHeight: the XOR and AND masks together
        1,  # biPlanes
        32,  # biBitCount
        0,  # biCompression: BI_RGB
        pixel_bytes + mask_bytes,  # biSizeImage
        0,  # biXPelsPerMeter
        0,  # biYPelsPerMeter
        0,  # biClrUsed
        0,  # biClrImportant
    )
    body = bytearray()
    for row in reversed(rows):
        for r, g, b, a in row:
            body += bytes((b, g, r, a))
    body += bytes(mask_bytes)
    return header + bytes(body)


def build_cursor():
    """The whole .cur file: ICONDIR, one ICONDIRENTRY per size, then the images in the same order."""
    images = []
    for size in SIZES:
        rows, (hotspot_x, hotspot_y) = render(size)
        images.append((size, hotspot_x, hotspot_y, encode_bmp_image(size, rows)))

    out = bytearray(struct.pack("<HHH", 0, 2, len(images)))  # reserved, type 2 = cursor, count
    offset = ICON_DIR_HEADER + ICON_DIR_ENTRY * len(images)
    entries = bytearray()
    data = bytearray()
    for size, hotspot_x, hotspot_y, image in images:
        dimension = size if size < 256 else 0
        entries += struct.pack(
            "<BBBBHHII",
            dimension,  # width (0 means 256)
            dimension,  # height
            0,  # colour count: 0 for images with more than 256 colours
            0,  # reserved
            hotspot_x,
            hotspot_y,
            len(image),
            offset,
        )
        data += image
        offset += len(image)
    out += entries
    out += data
    return bytes(out)


def default_output():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    return os.path.join(repo_root, "Packaging", "GuestTools", "cursors", "intersect-ibeam.cur")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--out", default=default_output(), help="where to write the .cur file")
    args = parser.parse_args()

    os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
    with open(args.out, "wb") as handle:
        handle.write(build_cursor())
    print(f"wrote {args.out}")


if __name__ == "__main__":
    main()
