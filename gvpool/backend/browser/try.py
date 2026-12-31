#!/usr/bin/env python3
"""Does a new Tor Browser do what everybody needs? Through gvpoold, without a
network. See try.sh.

usage: try.py SOCKET GRANTS-DIR SOCKS-LOG
"""
import os
import sys
import time

from fakeproxy import CLIPBOARD_DATA, CLIPBOARD_REQ, CLOSE, CONFIGURE, SHMIMAGE, WMNAME, Closed, Proxy
from keys import CTRL, KEYS, type_text

sock, grants, socks_log = sys.argv[1:]
SITE = "one" + "a" * 53 + ".onion"
BLANK = (b"\0\0\0", b"\xff\xff\xff")
failed = []


def check(name, ok, note=""):
    if not ok:
        failed.append(name)
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def point(p, x, y):
    return bytes(p.pixels()[y][x * 4:x * 4 + 3])


def browse(number, safer):
    level = "Safer" if safer else "Standard"
    p = Proxy(sock, grants, number)
    try:
        begin = time.monotonic()
        p.activate(safer=safer)
        p.wait(SHMIMAGE, 400)
        p.settle(3, 60)
        check(f"a window at level {level}", p.title.startswith("Tor Browser") and point(p, 20, 500) != BLANK[0],
              f"{p.title!r}, {p.size}, after {time.monotonic() - begin:.0f} s")
        p.chord(CTRL, KEYS["l"])
        type_text(p, f"http://{SITE}/\n")
        if "Page one" not in p.title:
            p.wait(WMNAME, 120, lambda _: "Page one" in p.title)
        p.settle(2, 60)
        check("a page of an onion site", point(p, 700, 600) not in BLANK, p.title)
        if not safer:
            p.click(300, 113 + 240)
            p.settle(0.5)
            type_text(p, "hello from dom0")
            p.chord(CTRL, KEYS["a"])
            p.chord(CTRL, KEYS["c"])
            p.settle(0.5)
            p.send(CLIPBOARD_REQ)
            got = p.wait(CLIPBOARD_DATA, 20)
            check("text typed and copied out", got == b"hello from dom0", got)
            p.resize(1000, 700)
            p.wait(CONFIGURE, 30)
            p.settle(1)
            check("another size", p.size == (1000, 700) and point(p, 990, 600) != BLANK[0], p.size)
        p.png(os.path.join(grants, f"{level}.png"))
        p.send(CLOSE)
        end = time.monotonic() + 60
        while time.monotonic() < end:
            p.recv(1)
        check("the end", False, "the window stays")
    except TimeoutError as e:
        check(f"level {level}", False, e)
        p.png(os.path.join(grants, f"{level}.png"))
    except (Closed, BrokenPipeError, ConnectionResetError):
        # as it should, after CLOSE and not before
        check("the end", not failed and os.path.exists(os.path.join(grants, f"{level}.png")))
    finally:
        p.close()


browse(1, False)
browse(2, True)
with open(socks_log, encoding="latin1") as f:
    asked = [line for line in f if f"{SITE}:80" in line]
check("the page came through the way to tor", len(asked) >= 2, len(asked))
print("FAILED: " + ", ".join(failed) if failed else "PASSED")
sys.exit(bool(failed))
