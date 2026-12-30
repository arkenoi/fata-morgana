#!/usr/bin/env python3
"""The short names of onion sites, which Tor Browser has for SecureDrop: each
browser asks for a newer list by itself when its window has been given out,
and takes it only with a good signature.

The image of this test has a list of its own in place of SecureDrop's, with one
name and a key that the test has (seed below, local.sh). socks.py serves what
the browser asks for there.
usage: names.py SOCKET GRANTS-DIR DAEMON-LOG SOCKS-LOG OUT-DIR KEY DUE
       names.py seed KEY       makes the key and prints the file for the profile
DUE: the seconds after its start at which a browser asks, which are gvpoold's
--start-timeout and the 5 that gvp-inner adds.
"""
import base64
import gzip
import json
import os
import re
import subprocess
import sys
import threading
import time

NAME = "test.securedrop.tor.onion"
OLD, LIST = "old" + "a" * 53 + ".onion", "lst" + "c" * 53 + ".onion"
SCOPE = r"^https?:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*\.securedrop\.tor\.onion\/"


def seed(key):
    subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:4096", "-out", key], check=True, stderr=subprocess.DEVNULL)
    n = subprocess.run(["openssl", "rsa", "-in", key, "-noout", "-modulus"], check=True, capture_output=True, text=True).stdout
    n = base64.urlsafe_b64encode(bytes.fromhex(n.strip().split("=")[1])).rstrip(b"=").decode()
    channel = {"name": "Test", "pathPrefix": f"http://{LIST}/list", "jwk": {"kty": "RSA", "e": "AQAB", "n": n}, "scope": SCOPE,
               "enabled": True, "mappings": [[NAME, OLD]], "currentTimestamp": 1000}
    # as qtb's onion_aliases.py writes SecureDrop's
    print(json.dumps({"lastCheck": 0, "channels": [channel]}, separators=(",", ":")), end="")


if sys.argv[1] == "seed":
    seed(sys.argv[2])
    sys.exit()

from browsing import Browser, check, finish

sock, grants, log, socks_log, out, key, DUE = sys.argv[1:]
DUE = int(DUE)
served = os.path.join(socks_log + ".d", LIST)
os.makedirs(served)
open(socks_log, "a").close()


def offer(stamp, to=None, signed=True, off=False):
    """What the list's site has from now on: its newest list is of `stamp` and leads the name to `to`."""
    for f in os.listdir(served):
        os.unlink(os.path.join(served, f))
    if off:
        open(os.path.join(served, "off"), "w").close()
        return
    rules = os.path.join(served, f"default.rulesets.{stamp}.gz")
    if to:
        rule = {"name": "Test", "target": [NAME], "rule": [{"from": f"^http[s]?://{NAME}", "to": f"https://{to}"}]}
        text = json.dumps({"timestamp": stamp, "rulesets": [rule]})
        with open(rules, "wb") as f:
            f.write(gzip.compress(text.encode()))
        sig = os.path.join(served, f"rulesets-signature.{stamp}.sha256")
        subprocess.run(["openssl", "dgst", "-sha256", "-sigopt", "rsa_padding_mode:pss", "-sigopt", "rsa_pss_saltlen:32", "-sign", key,
                        "-out", sig, rules], check=True)
        if not signed:
            # the same list to a reader, but not the bytes that were signed
            with open(rules, "wb") as f:
                f.write(gzip.compress((text + " ").encode()))
    with open(os.path.join(served, "latest-rulesets-timestamp"), "w") as f:
        f.write(str(stamp))


def asked():
    """the last parts of the paths the browsers have asked the list's site for, and "OFF" """
    with open(socks_log) as f:
        lines = [l.split(f" {LIST}:80 ", 1)[1].split() for l in f if f" {LIST}:80 " in l]
    return [l[0] if l[0] == "OFF" else l[1].rsplit("/", 1)[-1] for l in lines]


# when each session was seen to be ready, and when it was started by that; the
# first one may have been ready before anybody looked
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


def window(n, safer=False, late=False):
    """The n-th browser, which has waited for more than its time if `late`; closes the one before."""
    end = time.monotonic() + 200
    while len(ready_at) < n or (late and time.monotonic() < ready_at[n - 1] + DUE + 10):
        if time.monotonic() > end:
            sys.exit(f"no session {n}")
        for w in windows:
            w.recv(0.1)
        time.sleep(0.1)
    before = asked()
    p = Browser(sock, grants, log, os.getpid() + n)
    p.n, p.shown = n, time.monotonic()
    p.show(safer)
    for w in windows:
        w.close()
    windows[:] = [p]
    return p, before


def answers(p, before, want, timeout=DUE + 40):
    """What this browser asks the list's site for, once it is `want` or more,
    and how long after the start of the n-th session the first of it came."""
    p.until(lambda: len(asked()) > len(before), timeout)
    first = time.monotonic() - started_at[p.n - 1]
    p.until(lambda: len(asked()) >= len(before) + len(want), 20)
    p.settle(2, 4)
    return asked()[len(before):], first


def in_time(p, first):
    """Not before its time, which could be before the session waits frozen;
    and soon after that, or after the window was asked for if that was later."""
    return DUE - 1 <= first <= max(DUE, p.shown - started_at[p.n - 1]) + 15


def leads(p, name):
    """Where the short name leads: the first letters of the site whose page is shown."""
    p.visit(NAME + "/", "Page ")
    p.settle()
    p.png(os.path.join(out, f"names-{name}.png"))
    return p.title.partition("Page ")[2][:3]


def stamps(n):
    return ["latest-rulesets-timestamp", f"rulesets-signature.{n}.sha256", f"default.rulesets.{n}.gz"]


# a window right away: the question comes when its time is over
offer(2000, "new" + "b" * 53 + ".onion")
p, before = window(1)
got, first = answers(p, before, stamps(2000))
check("a browser asks for a newer list by itself, after its window is given out", got[:1] == stamps(2000)[:1], f"{got}, {first:.1f} s after its start")
check("it fetches the newer list and its signature", got == stamps(2000), got)
check("and the name leads where the newer list says", leads(p, "newer") == "new", p.title)

# one that has waited for longer: nothing while it waits, the question as soon as it is woken
offer(3000, "nw2" + "b" * 53 + ".onion")
p, before = window(2, late=True)
check("a browser that waits asks for nothing", before == got, before)
got2, first = answers(p, before, stamps(3000), 30)
check("one that was woken after its time asks at once", got2 == stamps(3000), f"{got2}, {time.monotonic() - p.shown:.0f} s after the window was asked for")
check("and has the newer list", leads(p, "late") == "nw2", p.title)

# the third session was started under this test's eyes: when its browser asks
offer(4000, "bad" + "b" * 53 + ".onion", signed=False)
p, before = window(3)
got, first = answers(p, before, stamps(4000))
check(f"a browser asks {DUE} s after its start, when it waits frozen or is in use, and not before", in_time(p, first), f"{first:.1f} s")
check("a list with a wrong signature is fetched", got == stamps(4000), got)
check("and not taken: the name leads where the image's list says", leads(p, "unsigned") == "old", p.title)

offer(900, "bad" + "b" * 53 + ".onion")
p, before = window(4)
got, first = answers(p, before, stamps(900)[:1])
check("an older list is not even fetched", got == stamps(900)[:1] and in_time(p, first), f"{got} after {first:.1f} s")
check("and the name leads where the image's list says", leads(p, "older") == "old", p.title)

offer(0, off=True)
p, before = window(5)
got, first = answers(p, before, ["OFF"])
check("the list's site cannot be reached: the browser has tried", got and set(got) == {"OFF"} and in_time(p, first), f"{got} after {first:.1f} s")
check("and the name leads where the image's list says", leads(p, "unreachable") == "old", p.title)

# Tor Browser (Safer): the browser that has waited is ended when the window is
# given out, and the one started in its place asks at once
offer(5000, "saf" + "b" * 53 + ".onion")
p, before = window(6, safer=True, late=True)
got, first = answers(p, before, stamps(5000), 60)
check("a browser at the level Safer asks when it starts, and the one before it has asked for nothing", got == stamps(5000),
      f"{got}, {time.monotonic() - p.shown:.0f} s after the window was asked for")
check("and has the newer list", leads(p, "safer") == "saf", p.title)
p.close()
with open(socks_log) as f:
    print("".join(l for l in f if LIST in l), end="")
finish()
