"""
picture.py - what a picture taken by xshot shows, and saving it as PNG.

A picture is the tuple guest.Guest.shot() returns: (file, begin, end, width,
height), the file holding width * height pixels of four bytes, blue first.

Two measures decide whether a window is painted:
  colors   distinct colours on lines through the toolbars ("chrome": rows 6 to
           86) and through the page ("content": rows at 30, 45, 60, 75 and
           90 % of the height), the lines docs/tb-probe/tools/xwatch.c looks
           at. A window that was mapped and not drawn has one colour.
  differs  the share of the window's pixels that differ from a later picture
           of the same window, when nothing is left to be drawn. The caret in
           the address bar blinks: a few dozen pixels.

Standard library only.
"""
import struct
import zlib

CHROME_COLORS = 8       # as tools/tbrun.py: below this the toolbars are not drawn
CONTENT_COLORS = 3
MAX_DIFFERENCE = 0.001  # of the window: 1400 pixels of a 1400x1000 one


def load(shot):
    path, _begin, _end, width, height = shot
    with open(path, "rb") as f:
        data = f.read()
    if len(data) != width * height * 4:
        raise ValueError("%s: %d bytes, expected %d" % (path, len(data), width * height * 4))
    return data, width, height


def colors(data, width, rows):
    seen = set()
    for y in rows:
        line = data[y * width * 4:(y + 1) * width * 4]
        seen.update(p & 0xffffff for p in struct.unpack("<%dI" % width, line))
    return len(seen)


def difference(one, other, width, height):
    """Share of pixels that differ; whole equal rows are the common case."""
    count = 0
    for y in range(height):
        a, b = (d[y * width * 4:(y + 1) * width * 4] for d in (one, other))
        if a != b:
            fmt = "<%dI" % width
            count += sum((p ^ q) & 0xffffff != 0
                         for p, q in zip(struct.unpack(fmt, a), struct.unpack(fmt, b)))
    return count / (width * height)


def describe(shot, later):
    """Is the window of `shot` painted, judged by itself and by `later`?"""
    data, width, height = load(shot)
    final, fw, fh = load(later)
    chrome = colors(data, width, range(6, min(87, height), 8))
    content = colors(data, width, [height * p // 100 for p in (30, 45, 60, 75, 90)])
    differs = difference(data, final, width, height) if (width, height) == (fw, fh) else 1.0
    return {"chrome_colors": chrome, "content_colors": content, "differs": round(differs, 6),
            "painted": chrome >= CHROME_COLORS and content >= CONTENT_COLORS and differs <= MAX_DIFFERENCE}


def new_window(events, since, old):
    """
    What xwatch (parsed by tbrun.parse_xwatch) saw after the moment `since`,
    when a browser restarts itself: when the window `old` went, the new
    window, when both its toolbars and its page were first drawn, and when
    the picture last changed. None before all that is there.
    """
    events = [e for e in events if e["t"] >= since]
    mapped = next((i for i, e in enumerate(events) if e["type"] == "MAINWIN"), None)
    if mapped is None:
        return None
    gone = [e["t"] for e in events if e["type"] in ("UNMAP", "DESTROY") and int(e["win"], 16) == old]
    samples = [e for e in events[mapped:] if e["type"] == "SAMPLE"]
    painted = [e["t"] for e in samples
               if int(e["chrome_colors"]) >= CHROME_COLORS and int(e["content_colors"]) >= CONTENT_COLORS]
    if not painted:
        return None
    return {"window": int(events[mapped]["win"], 16), "mapped": events[mapped]["t"],
            "old_gone": gone[0] if gone else None, "painted": painted[0], "last_change": samples[-1]["t"]}


def save_png(shot, dest):
    data, width, height = load(shot)
    rgb = bytearray(width * height * 3)
    rgb[0::3], rgb[1::3], rgb[2::3] = data[2::4], data[1::4], data[0::4]
    rows = b"".join(b"\0" + rgb[y * width * 3:(y + 1) * width * 3] for y in range(height))

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    with open(dest, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))
