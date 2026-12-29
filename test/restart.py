#!/usr/bin/env python3
"""The tor qube goes away while a page is open, stays away, and comes back.

local.sh starts the calls through a script that writes each one into the
daemon's log and refuses it while the file TOR-OFF exists, as dom0 does.
usage: restart.py SOCKET GRANTS-DIR DAEMON-LOG OUT-DIR WEB-PORT TOR-OFF CONTROL(0|1)
"""
import os
import re
import signal
import sys
import time

from browsing import Browser, check, finish, served, web

sock, grants, log, out, port, off, control = sys.argv[1:]
NOTE = "Waiting for the tor qube - "
web(port)
p = Browser(sock, grants, log)


def calls():
    """(process, arguments) of every call so far"""
    return re.findall(r"^tor call (\d+): (.*)$", p.daemon(), re.M)


def tor_qube(on):
    if on:
        os.unlink(off)
    else:
        open(off, "w").close()
        os.kill(int(calls()[-1][0]), signal.SIGKILL)


def bar():
    """Tor Browser's own message, a bar that moves the page down"""
    return bytes(p.pixels()[140][700 * 4:700 * 4 + 3]) != b"\x56\x34\x12"


def retry():
    p.click(120, 150)
    p.settle(0.5)


check("no call while the browser waits", not calls())
open(off, "w").close()
p.show()
check("a browser that is handed out without a tor qube says so", p.until(lambda: p.title.startswith(NOTE), 10), p.title)
p.settle(0.5)
p.png(os.path.join(out, "without.png"))
tor_qube(True)
check("and stops saying so when there is one", p.until(lambda: p.title and not p.title.startswith(NOTE), 15), p.title)
check("a page", p.visit("example.com/", "Page example.com/"), p.title)
check("no message meanwhile", not p.title.startswith(NOTE), p.title)
check("the first call may start the tor qube, later ones may not",
      calls()[0][1] == "qtb.SocksMux" and len(calls()) > 1 and all(a == "qtb.SocksMux+again" for _, a in calls()[1:]), calls())

n = len(calls())
t = time.monotonic()
tor_qube(False)
check("the tor qube goes away: the title says so, and still which page it is",
      p.until(lambda: p.title.startswith(NOTE + "Page example.com/"), 10), f"{p.title} ({time.monotonic() - t:.1f} s)")
p.settle(0.5)
p.png(os.path.join(out, "gone.png"))
end = time.monotonic() + 12
while time.monotonic() < end:
    p.recv(0.1)
tries = len(calls()) - n
check("it is asked for again and again, but not all the time", 3 <= tries <= 9, f"{tries} times in 13 s")
if control == "1":
    check("the browser says it too", bar(), "see gone.png")
    retry()
    p.png(os.path.join(out, "retrying.png"))
else:
    p.go("example.com/lost")
    p.settle()
    p.png(os.path.join(out, "lost.png"))
    check("a page does not load then", "Page" not in p.title and p.title.startswith(NOTE), p.title)

t = time.monotonic()
tor_qube(True)
check("it comes back: the message goes", p.until(lambda: not p.title.startswith(NOTE), 15), f"{p.title} ({time.monotonic() - t:.1f} s)")
if control == "1":
    check("its bar goes by itself, because its button was pressed while it waited", p.until(lambda: not bar(), 5))
check("the next page loads", p.visit("example.com/back", "Page example.com/back"), p.title)
check("nothing of the one that was lost reached the web", "example.com/lost" not in served, served)
if control == "1":
    check("circuit display", p.circuit(os.path.join(out, "circuit.png")) > 200, "see circuit.png")
    # and once more, short, with the button pressed only afterwards
    tor_qube(False)
    p.until(lambda: p.title.startswith(NOTE), 10)
    tor_qube(True)
    p.until(lambda: not p.title.startswith(NOTE), 15)
    check("pages load even before the button is pressed", p.visit("example.com/more", "Page example.com/more"), p.title)
    p.settle()
    check("but the bar stays until then", bar())
    retry()
    check("and goes", p.until(lambda: not bar(), 5))
    p.png(os.path.join(out, "after.png"))
p.close()
finish()
