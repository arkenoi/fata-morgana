#!/usr/bin/env python3
"""Two windows at the same time, one of them Safer, and a sandbox that is ended
as its filter of system calls would: what everyday.py leaves out.

usage: windows.py SOCKET GRANTS-DIR OUT-DIR    (as root; waits while GRANTS-DIR/two is there)
"""
import glob
import os
import signal
import sys
import time

from fakeproxy import BUSY, CLOSE, SHMIMAGE, WMNAME, Closed, Proxy

sock, grants, out = sys.argv[1:]
failed = 0


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def window(number, safer=False):
    p = Proxy(sock, grants, number)
    p.activate(safer=safer)
    p.wait(SHMIMAGE, 120)
    p.settle(1, 20)
    return p


def closed(p, timeout=20):
    end = time.monotonic() + timeout
    try:
        while time.monotonic() < end:
            p.recv(1)
    except Closed:
        return True
    return False


def sandboxes():
    found = []
    for d in glob.glob("/proc/[0-9]*"):
        try:
            with open(d + "/cmdline", "rb") as f:
                if f.read().startswith(b"runsc-sandbox"):
                    found.append(int(d[6:]))
        except OSError:
            pass
    return sorted(found)


one = window(1)
Proxy(sock, grants, 2).close()          # one that goes away before it has a browser
two = window(3, safer=True)
check("two windows, one Safer", one.size and two.size, f"{one.size} {two.size}")
mark = os.path.join(grants, "two")
with open(mark, "w", encoding="ascii"):
    pass
while os.path.exists(mark):
    time.sleep(0.2)
two.send(CLOSE)
if not closed(two):
    two.png(os.path.join(out, "not-closed.png"))
    two.close()
    check("one is closed", False, two.title)
else:
    check("one is closed", True)
before = sandboxes()
os.kill(before[0], signal.SIGSYS)
check("a broken sandbox closes its window", closed(one))
time.sleep(2)                           # gvpoold hears of it a moment after the window
late = Proxy(sock, grants, 4) if sandboxes() else None
if late:
    late.activate()
    try:
        check("and there is no new browser", late.wait(BUSY, 20) is not None)
    except (Closed, TimeoutError) as e:
        check("and there is no new browser", isinstance(e, Closed), repr(e))
    late.close()
sys.exit(failed > 0)
