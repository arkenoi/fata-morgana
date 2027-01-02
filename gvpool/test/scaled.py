#!/usr/bin/env python3
"""Does the browser draw as large as dom0's desktop asks for?

usage: scaled.py SOCKET GRANTS-DIR OUT-DIR DPI
"""
import os
import sys

from fakeproxy import CLIPBOARD_DATA, CLIPBOARD_REQ, SHMIMAGE, WMNAME, Proxy
from keys import CTRL, KEYS, type_text

sock, grants, out, dpi = sys.argv[1:]
scale = int(dpi) / 96
failed = 0


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}: {note}", flush=True)


p = Proxy(sock, grants, os.getpid())
p.activate("us++")
p.wait(SHMIMAGE, 90)
p.settle()
p.png(os.path.join(out, f"scaled-{dpi}-start.png"))
w, h = p.size
check("the window has grown as well", abs(w - min(1400 * scale, p.w)) <= 2 * scale, f"{w}x{h} of {p.w}x{p.h}")
p.resize(p.w, p.h)
p.settle()
p.chord(CTRL, KEYS["l"])
type_text(p, "http://one" + "a" * 53 + ".onion/\n")
if p.title != "Page one":
    p.wait(WMNAME, 30, lambda _: "Page one" in p.title)
p.settle()
p.png(os.path.join(out, f"scaled-{dpi}-page.png"))
# the page is dark blue at its left edge, and below it grey: what is above it are the browser's bars
rows = [r[40:43] for r in p.pixels()]
blue = rows.index(b"\x56\x34\x12") if b"\x56\x34\x12" in rows else 0
check("the browser's bars are as high as that", abs(blue - 113 * scale) <= 4 * scale, f"{blue} rows, usually 113")
field = next((y for y in range(blue, p.h) if p.pixels()[y][40:43] == b"\xff\xff\xff"), 0) - blue if blue else 0
check("and so is what is in the page", abs(field - 202 * scale) <= 8 * scale, f"the field begins at {field}, usually 200")
# where it is shown is where it is clicked
p.click(round(300 * scale), blue + round(240 * scale))
p.settle(0.5)
type_text(p, "large")
p.chord(CTRL, KEYS["a"])
p.chord(CTRL, KEYS["c"])
p.settle(0.5)
p.send(CLIPBOARD_REQ)
got = p.wait(CLIPBOARD_DATA, 5).decode()
check("typed into the field", got == "large", repr(got))
p.close()
sys.exit(failed > 0)
