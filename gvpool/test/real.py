#!/usr/bin/env python3
"""By hand, and not for main: as names.py, with SecureDrop's own list and site.

socks.py passes the one host of that list through, from this machine and not
through tor, so the site sees one more fetch of its public list. local.sh has
made the image's list older (time 1, every name to OLD), so that a browser has
a list to fetch and a name tells whether it took it.
usage: real.py SOCKET GRANTS-DIR DAEMON-LOG SOCKS-LOG OUT-DIR IMAGE-LIST DUE
"""
import gzip
import json
import os
import re
import subprocess
import sys
import threading
import time
from urllib.parse import urlsplit

from browsing import Browser, check, finish

sock, grants, log, socks_log, out, image_list, DUE = sys.argv[1:]
DUE = int(DUE)
OLD = "old" + "a" * 53 + ".onion"
with open(image_list) as f:
    channel = json.load(f)["channels"][0]
host = urlsplit(channel["pathPrefix"]).hostname
open(socks_log, "a").close()


def get(name):
    # joined as the browser joins them; with curl, because the site refuses Python's own client
    r = subprocess.run(["curl", "-fsS", "--retry", "2", "--max-time", "40", channel["pathPrefix"] + "/" + name], capture_output=True)
    if r.returncode:
        sys.exit(f"{name} cannot be fetched from here: {r.stderr.decode(errors='replace').strip()}")
    return r.stdout


stamp = int(get("latest-rulesets-timestamp"))
sig = get(f"rulesets-signature.{stamp}.sha256")
site = {}
for rule in json.loads(gzip.decompress(get(f"default.rulesets.{stamp}.gz")))["rulesets"]:
    to = urlsplit(rule["rule"][0]["to"]).hostname if len(rule.get("rule", [])) == 1 else ""
    if re.fullmatch(r"[a-z2-7]{56}\.onion", to or ""):
        site.update({t: to for t in rule["target"]})
image = dict(channel["mappings"])
NAME = next(n for n in image if n in site)
print(f"{host}: its list is of {stamp} with {len(site)} names and a signature of {len(sig)} bytes. The image's is of "
      f"{channel['currentTimestamp']} with {len(image)} names: {sum(site.get(n) != a for n, a in image.items())} of them lead elsewhere today, "
      f"{len(set(site) - set(image))} are new", flush=True)


def through():
    with open(socks_log) as f:
        return [l for l in f if f" {host}:443 THROUGH" in l]


ready_at, started_at = [], []


def watch():
    while True:
        with open(log, errors="replace") as f:
            took = re.findall(r"session \d+ ready after ([0-9.]+) s", f.read())
        for t in took[len(ready_at):]:
            ready_at.append(time.monotonic())
            started_at.append(ready_at[-1] - float(t))
        time.sleep(0.2)


threading.Thread(target=watch, daemon=True).start()
windows = []


def window(n, late=False):
    end = time.monotonic() + 200
    while len(ready_at) < n or (late and time.monotonic() < ready_at[n - 1] + DUE + 10):
        if time.monotonic() > end:
            sys.exit(f"no session {n}")
        for w in windows:
            w.recv(0.1)
        time.sleep(0.1)
    before = len(through())
    p = Browser(sock, grants, log, os.getpid() + n)
    p.n, p.shown = n, time.monotonic()
    p.show()
    for w in windows:
        w.close()
    windows[:] = [p]
    return p, before


def leads(p, tag):
    """where the short name leads: the site whose page is shown"""
    p.until(lambda: False, 8)
    p.visit(NAME + "/", "Page ")
    p.settle()
    p.png(os.path.join(out, f"real-{tag}.png"))
    return (p.title.partition("Page ")[2].split() or [p.title])[0]


# a window right away: its browser asks when its time is over
p, before = window(1)
ok = p.until(lambda: len(through()) > before, DUE + 40)
check(f"a browser connects to {host} by itself", ok, f"about {time.monotonic() - started_at[0]:.0f} s after its start")
got = leads(p, "first")
check(f"it has taken the site's list: {NAME} leads where that says", got == site[NAME], f"{got}, and the image's list says {OLD[:6]}...")

# one that has waited for longer than its time
mine = len(through())
p, before = window(2, late=True)
check("a browser that waits has connected to nobody", before == mine, f"{before} connections, {mine} of the first browser")
ok = p.until(lambda: len(through()) > before, 30)
check("one that was woken after its time connects at once", ok, f"{time.monotonic() - p.shown:.0f} s after the window was asked for")
got = leads(p, "late")
check("and has taken the site's list", got == site[NAME], got)
p.close()
with open(socks_log) as f:
    print("".join(l for l in f if f" {host}:" in l or NAME in l or site[NAME] in l or OLD in l), end="")
finish()
