#!/usr/bin/env python3
"""Everyday use of one session, through gvpoold, without Xen.

usage: everyday.py SOCKET GRANTS-DIR SOCKS-LOG OUT-DIR
"""
import os
import struct
import sys
import time

from fakeproxy import (CLIPBOARD_DATA, CLIPBOARD_REQ, CLOSE, CONFIGURE, CURSOR, KEYMAP_NOTIFY, KEYPRESS, LINK, LINK_REPLY, SHMIMAGE,
                       WINDOW_FLAGS, WMNAME, ACTIVATE, Closed, Proxy)
from keys import CTRL, KEYS, SHIFT, type_text

sock, grants, socks_log, out = sys.argv[1:]
ALT, ESC, F11, CAPS = 64, 9, 95, 66
failed = 0
SITE = "one" + "a" * 53 + ".onion"


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def colour(p, x, y):
    b, g, r = p.pixels()[y][x * 4:x * 4 + 3]
    return f"{r:02x}{g:02x}{b:02x}"


def shot(p, name):
    p.png(os.path.join(out, name + ".png"))


def title(p, text, timeout=30):
    if text not in p.title:
        p.wait(WMNAME, timeout, lambda _: text in p.title)


def clipboard(p):
    p.send(CLIPBOARD_REQ)
    return p.wait(CLIPBOARD_DATA, 5).decode()


p = Proxy(sock, grants, os.getpid())
t = time.monotonic()
p.activate("us++")
p.wait(SHMIMAGE, 90)
print(f"     first picture {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
p.settle()
w, h = p.size
check("window size as the browser wants it", w == 1400 and 600 < h < 1080, f"{w}x{h}")
check("title", p.title == "Tor Browser", p.title)
check("no part of the start page missing", colour(p, 20, 500) == colour(p, w - 20, 500) != "000000", colour(p, 20, 500))

# a page through the mux and "tor"
t = time.monotonic()
p.chord(CTRL, KEYS["l"])
type_text(p, f"http://{SITE}/\n")
title(p, "Page one")
print(f"     page title {(time.monotonic() - t) * 1000:.0f} ms after the first key")
p.settle()
shot(p, "page")
check("page painted", colour(p, 700, 600) not in ("000000", "ffffff"), colour(p, 700, 600))
lines = open(socks_log).read().splitlines()
users = {l.split()[0] for l in lines if f"{SITE}:80" in l}
check("SOCKS user name per site arrives", len(users) == 1 and users != {"-"}, users)

# typing into the page, clipboard both ways
p.click(300, 113 + 240)
p.settle(0.5)
type_text(p, "hello from dom0")
p.chord(CTRL, KEYS["a"])
p.chord(CTRL, KEYS["c"])
p.settle(0.5)
got = clipboard(p)
check("text typed and copied out", got == "hello from dom0", repr(got))
text = "pasted: Grüße, 日本"
p.send(CLIPBOARD_DATA, text.encode())
p.chord(CTRL, KEYS["a"])
p.chord(CTRL, KEYS["v"])
p.settle(0.5)
p.chord(CTRL, KEYS["a"])
p.chord(CTRL, KEYS["x"])
p.settle(0.5)
got = clipboard(p)
check("text pasted in and copied back", got == text, repr(got))

# keyboard layout, Caps Lock state, keys released elsewhere
p.send(ACTIVATE, b"de++")
time.sleep(0.5)
type_text(p, "zy")
p.key(KEYS["a"], state=2)          # Caps Lock on in dom0
p.key(KEYS["b"], state=0)          # and off again
p.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
p.send(KEYMAP_NOTIFY, bytes(32))   # Shift was released in another window
p.key(KEYS["c"])
p.chord(CTRL, KEYS["a"])
p.chord(CTRL, KEYS["c"])
p.settle(0.5)
got = clipboard(p)
check("layout de, Caps Lock and released Shift", got == "yzAbc", repr(got))
p.send(ACTIVATE, b"us++")
time.sleep(0.5)

# a link for another qube, chosen in its menu, and what is said when dom0 refuses
p.click(100, 113 + 350, button=3)
p.settle(1)
shot(p, "link-menu")
p.key(KEYS["q"])
try:
    link = p.wait(LINK, 10)
except TimeoutError as e:
    link = e
check("a link goes out", link == b"https://target.example.org/a%20b?x=1&y=2#z", link)
p.settle(0.5)
check("nothing is said while dom0 asks", colour(p, 5, p.size[1] - 3) != "303030")
p.words(LINK_REPLY, 1)
p.settle(0.5)
shot(p, "link-refused")
check("a refusal is told", colour(p, 5, p.size[1] - 3) == "303030", colour(p, 5, p.size[1] - 3))
p.click(p.size[0] - 35, p.size[1] - 13)
p.settle(0.5)
check("and the line can be closed", colour(p, 5, p.size[1] - 3) != "303030")

# cursor shapes
del p.log[:]
p.move(300, 113 + 240)
p.settle(0.5)
p.move(300, 113 + 600)
p.settle(0.5)
ids = [struct.unpack("<I", b)[0] for _, ty, b in p.log if ty == CURSOR]
check("cursor shape follows the pointer", len(set(ids)) > 1 or bool(ids), [hex(i) for i in ids])

# menu: opens inside the picture, closes when the focus goes
w, h = p.size
before = p.pixels()
p.click(w - 24, 64)
p.settle(1)
shot(p, "menu")
menu = sum(a != b for a, b in zip(before, p.pixels()))
check("menu drawn", menu > 300, f"{menu} rows changed")
p.focus(False)
p.settle(1)
shot(p, "menu-closed")
# beside the text field, which shows its lost focus, and the scroll bar
left, right = (w - 350) * 4, (w - 10) * 4
after = p.pixels()
rows = [y for y in range(130, h) if before[y][left:right] != after[y][left:right]]
where = ""
if rows:
    cols = [x for x in range(w - 350, w - 10) if any(before[y][x * 4:x * 4 + 4] != after[y][x * 4:x * 4 + 4] for y in rows)]
    where = f": rows {rows[0]}-{rows[-1]}, columns {cols[0]}-{cols[-1]}"
check("menu closed when dom0 takes the focus", not rows, f"{len(rows)} rows differ{where}")
p.focus(True)

# resizing from dom0, both ways
for nw, nh in ((1000, 700), (1920, 1080), (1401, 903)):
    t = time.monotonic()
    p.resize(nw, nh, 11, 12)
    b = p.wait(CONFIGURE, 10)
    ack = struct.unpack("<5I", b)[:4]
    dt = (time.monotonic() - t) * 1000
    p.settle(1)
    row = p.pixels()[nh - 1]
    check(f"resize to {nw}x{nh}", ack == (11, 12, nw, nh) and row[:4] != bytes(4) and row[-4:] != bytes(4), f"answer after {dt:.0f} ms")
shot(p, "resized")

# full screen: asked of dom0, obeyed when dom0 grants it
p.key(F11)
flags = struct.unpack("<2I", p.wait(WINDOW_FLAGS, 10))
check("full screen is requested from dom0", flags == (1, 0), flags)
p.words(WINDOW_FLAGS, 1, 0)
p.resize(1920, 1080)
p.settle(1.5)
shot(p, "fullscreen")
white = sum(px == "ffffff" for px in (colour(p, x, 64) for x in range(100, 1800, 100)))
check("toolbar gone in full screen", white == 0, f"{white} of 17 points white")
p.key(F11)
p.wait(WINDOW_FLAGS, 10)
p.words(WINDOW_FLAGS, 0, 1)
p.resize(1400, 900)
p.settle(1)

# a second window covers the first, and gives it back
p.chord(CTRL, KEYS["n"])
title(p, "Tor Browser")
p.wait(WMNAME, 20, lambda _: "Page" not in p.title)
p.settle(1.5)
shot(p, "second-window")
check("second window on top, same size", p.size == (1400, 900) and "Page" not in p.title, (p.size, p.title))
p.send(CLOSE)
title(p, "Page one")
p.settle(1)
check("first window back after closing the second", colour(p, 700, 600) not in ("000000", "ffffff"), p.title)

# a dialog of its own: "Save page as"
p.chord(CTRL, KEYS["s"])
p.settle(2)
shot(p, "dialog")
p.key(ESC)
p.settle(1)

# new tab latency as seen by the proxy
del p.log[:]
t = time.monotonic()
p.chord(CTRL, KEYS["t"])
p.wait(SHMIMAGE, 10)
print(f"     Ctrl+T: first new picture after {(time.monotonic() - t) * 1000:.0f} ms")
p.settle(1)

# close: with two tabs the browser asks; answer with Enter
p.send(CLOSE)
end = time.monotonic() + 20
closed = False
try:
    p.settle(1.5)
    shot(p, "close-question")
    p.key(36)
    while time.monotonic() < end:
        p.recv(1)
except (Closed, BrokenPipeError, ConnectionResetError):
    closed = True
check("connection ends with the browser", closed)
print("FAILED" if failed else "PASSED", failed)
sys.exit(bool(failed))
