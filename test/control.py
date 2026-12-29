#!/usr/bin/env python3
"""Tor Browser with the tor unikernel's own code behind it: circuits and a
new identity by its control port.

The tor network and the web behind it are played: local.sh starts the
unikernel's test server (unix/regress/muxd of qubes-mirage-tor), whose exits
connect to the web server in this script.
usage: control.py SOCKET GRANTS-DIR DAEMON-LOG OUT-DIR WEB-PORT
"""
import os
import sys
import time

from browsing import Browser, check, finish, web
from fakeproxy import KEYPRESS
from keys import CTRL, KEYS, SHIFT

sock, grants, log, out, port = sys.argv[1:]
web(port)
p = Browser(sock, grants, log)
daemon, until, visit = p.daemon, p.until, p.visit
check("nothing reaches tor before the window is asked for", "muxd" not in daemon())
t = time.monotonic()
p.show()
print(f"     first picture {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
ok = visit("example.com/", "Page example.com/")
print(f"     page {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
check("a page through the unikernel's mux and SOCKS code", ok, p.title)

rows = p.circuit(os.path.join(out, "circuit.png"))
check("circuit display opens", rows > 200, f"{rows} rows changed, see circuit.png")

circuits = daemon().count("circuit built")
p.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
p.chord(CTRL, KEYS["l"])
p.words(KEYPRESS, 3, 0, 0, 0, SHIFT)
check("new circuit for the site", until(lambda: daemon().count("circuit built") > circuits))
p.settle()

p.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
p.chord(CTRL, KEYS["u"])
p.words(KEYPRESS, 3, 0, 0, 0, SHIFT)
p.settle()
p.png(os.path.join(out, "identity.png"))
p.key(KEYS["\n"])
check("a new identity reaches tor", until(lambda: "NEWNYM" in daemon()))
p.settle(2)
check("and the browser goes on", visit("example.com/new", "Page example.com/new"), p.title)
p.png(os.path.join(out, "new.png"))
p.close()
finish()
