#!/usr/bin/env python3
"""Tor Browser with the tor unikernel's own code behind it: circuits and a
new identity by its control port.

The tor network and the web behind it are played: local.sh starts the
unikernel's test server (unix/regress/muxd of qubes-mirage-tor), whose exits
connect to the web server in this script.
usage: control.py SOCKET GRANTS-DIR DAEMON-LOG OUT-DIR WEB-PORT
"""
import http.server
import os
import re
import sys
import threading
import time

from keys import CTRL, KEYS, SHIFT, type_text
from fakeproxy import KEYPRESS, SHMIMAGE, WMNAME, Proxy

sock, grants, log, out, port = sys.argv[1:]
failed = 0
served = []


class Web(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        host = self.headers["Host"]
        served.append(host + self.path)
        body = f"<!doctype html><title>Page {host}{self.path}</title><body style='margin:0;background:#123456'>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def daemon():
    return open(log, errors="replace").read()


def until(f, timeout=20):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if f():
            return True
        p.recv(0.1)
    return False


def visit(url, title):
    """an http page; the first time the browser wants to be told that this is meant"""
    p.words(KEYPRESS, 2, 0, 0, 0, CTRL)
    p.key(KEYS["l"])
    p.words(KEYPRESS, 3, 0, 0, 0, CTRL)
    type_text(p, f"http://{url}\n")
    if until(lambda: title in p.title or "Not Available" in p.title) and title not in p.title:
        p.settle()
        p.click(873, 719)       # "Continue to HTTP Site"
        until(lambda: title in p.title)
    return title in p.title


def row(y, x0, x1):
    return p.pixels()[y][x0 * 4:x1 * 4]


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", int(port)), Web).serve_forever, daemon=True).start()
end = time.monotonic() + 60
while "ready after" not in daemon() and time.monotonic() < end:
    if "ended while starting" in daemon():
        sys.exit("no session starts")
    time.sleep(0.1)
check("nothing reaches tor before the window is asked for", "muxd" not in daemon())
p = Proxy(sock, grants, os.getpid())
t = time.monotonic()
p.activate("us++")
p.wait(SHMIMAGE, 30)
print(f"     first picture {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
ok = visit("example.com/", "Page example.com/")
print(f"     page {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
check("a page through the unikernel's mux and SOCKS code", ok, p.title)

# the circuit display: a panel under the first button of the address bar
p.settle()
before = p.pixels()
p.click(135, 64)
p.settle()
after = p.pixels()
p.png(os.path.join(out, "circuit.png"))
rows = sum(a != b for a, b in zip(before, after))
check("circuit display opens", rows > 200, f"{rows} rows changed, see circuit.png")
p.key(9)
p.settle(0.5)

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
print(f"{failed} failed")
sys.exit(bool(failed))
