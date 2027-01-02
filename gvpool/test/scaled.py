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
# Tor Browser rounds the size of its pages, and keeps some distance from the screen's
want = min(1400 * scale, p.w)
check("the window has grown as well", abs(w - want) <= want * 0.07, f"{w}x{h} of {p.w}x{p.h}")
p.chord(CTRL, KEYS["l"])
type_text(p, "http://one" + "a" * 53 + ".onion/\n")
if p.title != "Page one":
    p.wait(WMNAME, 30, lambda _: "Page one" in p.title)
p.settle()
p.png(os.path.join(out, f"scaled-{dpi}-page.png"))
# the page is dark blue at its left edge: what is above it are the browser's bars
rows = [r[40:43] for r in p.pixels()]
blue = rows.index(b"\x56\x34\x12") if b"\x56\x34\x12" in rows else 0
check("the browser's bars are as high as that", abs(blue - 85 * scale) <= 2, f"{blue} rows, usually 85")
text = next((y for y in range(blue, h) if rows[y] == b"\xff\xff\xff"), 0) - blue if blue else 0
check("and so is the text of the page", abs(text - 56 * scale) <= 5 * scale, f"begins at {text}, usually 56")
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
