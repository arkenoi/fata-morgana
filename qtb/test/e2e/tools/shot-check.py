#!/usr/bin/env python3
"""Host-side check of the screenshots a bench run exported.

    shot-check.py png  SHOT.ppm[.gz] OUT.png
        Convert a screenshot to PNG.

    shot-check.py pattern SHOT.ppm[.gz] KEYS,BUTTONS [X,Y,W,H]
        Verify that the picture (or the given rectangle of it) shows the
        qtb-pattern image for these counters.  Unlike the five samples per
        cell that qtb-xprobe takes inside the bench, this looks at EVERY
        pixel.  Prints one line; exit status 0 if all pixels match.

    shot-check.py blank SHOT.ppm[.gz]
        Exit status 0 if all pixels have the same colour (an empty screen).

    shot-check.py content SHOT.ppm[.gz] MIN_COLOURS X,Y,W,H [RRGGBB,PERCENT]
        For pictures that are not known in advance: exit status 0 if the
        rectangle has at least so many different colours, no single colour
        covers more than 95 % of it and, with the last argument, so many
        percent of it have that colour.  Prints what was found.

    shot-check.py frame SHOT.ppm[.gz] X,Y,W,H
        For menus and other windows without a frame of the window manager:
        exit status 0 if the outermost two pixels on each side have the
        label's colour cc0000 throughout, as qubes-guid paints them, and
        there is something (at least 20 colours) inside.

The pattern itself is defined in tools/pattern.h; the constants below must
match it.  Standard library only.
"""
import gzip
import struct
import sys
import zlib

PAT_COLS, PAT_ROWS = 8, 6
# BORDER_WIDTH in gui-daemon/xside.h, and the label colour lib-e2e.sh gives guid.
BORDER, LABEL = 2, bytes((0xCC, 0x00, 0x00))
PALETTE = (0xE6194B, 0x3CB44B, 0xFFE119, 0x4363D8, 0xF58231, 0x911EB4, 0x42D4F4, 0xF032E6)


def read_ppm(path):
    """Return (width, height, bytes) of a binary PPM with 8 bits per channel."""
    opener = gzip.open if path.endswith(".gz") else open
    with opener(path, "rb") as f:
        data = f.read()
    fields = data.split(None, 4)
    if len(fields) != 5 or fields[0] != b"P6" or fields[3] != b"255":
        raise SystemExit(f"{path}: not a binary 8-bit PPM")
    width, height = int(fields[1]), int(fields[2])
    # split() ate the single whitespace byte after "255" together with any
    # pixel bytes that look like whitespace, so take the pixels by length.
    pixels = data[len(data) - width * height * 3:]
    if len(pixels) != width * height * 3:
        raise SystemExit(f"{path}: truncated")
    return width, height, pixels


def write_png(path, width, height, pixels):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    rows = b"".join(b"\x00" + pixels[y * width * 3:(y + 1) * width * 3] for y in range(height))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n"
                + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(rows, 6))
                + chunk(b"IEND", b""))


def cell_colour(col, row, keys, buttons):
    if (col, row) == (0, 0):
        return PALETTE[keys % len(PALETTE)]
    if (col, row) == (PAT_COLS - 1, PAT_ROWS - 1):
        return PALETTE[buttons % len(PALETTE)]
    return PALETTE[(col + 3 * row + 2) % len(PALETTE)]


def check_pattern(width, height, pixels, keys, buttons, rect):
    x0, y0, w, h = rect
    if x0 < 0 or y0 < 0 or x0 + w > width or y0 + h > height:
        raise SystemExit("rectangle outside the picture")
    bad = 0
    first = None
    for row in range(PAT_ROWS):
        top, bottom = row * h // PAT_ROWS, (row + 1) * h // PAT_ROWS
        for col in range(PAT_COLS):
            left, right = col * w // PAT_COLS, (col + 1) * w // PAT_COLS
            want = cell_colour(col, row, keys, buttons)
            want_row = bytes(((want >> 16) & 255, (want >> 8) & 255, want & 255)) * (right - left)
            for y in range(top, bottom):
                start = ((y0 + y) * width + x0 + left) * 3
                got = pixels[start:start + len(want_row)]
                if got != want_row:
                    wrong = sum(1 for i in range(0, len(got), 3) if got[i:i + 3] != want_row[i:i + 3])
                    bad += wrong
                    if first is None:
                        first = f"cell {col},{row} line {y}"
    return bad, first


def check_content(width, height, pixels, min_colours, rect, fill):
    x0, y0, w, h = rect
    if x0 < 0 or y0 < 0 or x0 + w > width or y0 + h > height:
        raise SystemExit("rectangle outside the picture")
    count = {}
    for y in range(y0, y0 + h):
        row = pixels[(y * width + x0) * 3:(y * width + x0 + w) * 3]
        for i in range(0, len(row), 3):
            colour = row[i:i + 3]
            count[colour] = count.get(colour, 0) + 1
    top, most = max(count.items(), key=lambda item: item[1])
    text = f"{len(count)} colours, #{top.hex()} covers {100 * most / (w * h):.1f} %"
    good = len(count) >= min_colours and most <= 0.95 * w * h
    if fill:
        share = 100 * count.get(bytes.fromhex(fill[0]), 0) / (w * h)
        text += f", #{fill[0]} covers {share:.1f} %"
        good = good and share >= float(fill[1])
    return good, text


def check_frame(width, height, pixels, rect):
    x0, y0, w, h = rect
    if x0 < 0 or y0 < 0 or x0 + w > width or y0 + h > height or w <= 2 * BORDER or h <= 2 * BORDER:
        raise SystemExit("rectangle outside the picture, or nothing but a frame")
    inside, wrong = set(), 0
    for y in range(h):
        row = pixels[((y0 + y) * width + x0) * 3:((y0 + y) * width + x0 + w) * 3]
        for x in range(w):
            colour = row[3 * x:3 * x + 3]
            if BORDER <= x < w - BORDER and BORDER <= y < h - BORDER:
                inside.add(colour)
            elif colour != LABEL:
                wrong += 1
    frame = w * h - (w - 2 * BORDER) * (h - 2 * BORDER)
    text = f"{frame - wrong} of {frame} pixels of the border are #{LABEL.hex()}, {len(inside)} colours inside"
    return wrong == 0 and len(inside) >= 20, text


def rectangle(text):
    """X,Y,W,H as numbers.  The script in dom0 has none to give when the window
    or the page it waited for did not appear."""
    try:
        x0, y0, w, h = (int(v) for v in text.split(","))
    except ValueError:
        raise SystemExit("MISMATCH the bench gave no rectangle, what it waited for was not there") from None
    return x0, y0, w, h


def main(argv):
    if len(argv) == 4 and argv[1] == "png":
        write_png(argv[3], *read_ppm(argv[2]))
        return 0
    if len(argv) in (4, 5) and argv[1] == "pattern":
        width, height, pixels = read_ppm(argv[2])
        keys, buttons = (int(v) for v in argv[3].split(","))
        rect = rectangle(argv[4]) if len(argv) == 5 else (0, 0, width, height)
        bad, first = check_pattern(width, height, pixels, keys, buttons, rect)
        total = rect[2] * rect[3]
        if bad:
            print(f"MISMATCH {bad} of {total} pixels differ, first in {first}")
            return 1
        print(f"ok all {total} pixels match the pattern for keys={keys} buttons={buttons}")
        return 0
    if len(argv) == 3 and argv[1] == "blank":
        width, height, pixels = read_ppm(argv[2])
        if pixels == pixels[:3] * (width * height):
            print(f"ok blank {width}x{height} colour #{pixels[:3].hex()}")
            return 0
        print("NOT blank")
        return 1
    if len(argv) in (4, 5, 6) and argv[1] == "content":
        good, text = check_content(*read_ppm(argv[2]), int(argv[3]), rectangle(argv[4] if len(argv) > 4 else ""),
                                   argv[5].split(",") if len(argv) == 6 else None)
        print(("ok " if good else "MISMATCH ") + text)
        return 0 if good else 1
    if len(argv) == 4 and argv[1] == "frame":
        good, text = check_frame(*read_ppm(argv[2]), rectangle(argv[3]))
        print(("ok " if good else "MISMATCH ") + text)
        return 0 if good else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
