#!/usr/bin/env python3
"""The short names of onion sites, which Tor Browser has for SecureDrop: each
browser asks for a newer list by itself when its window has been given out,
and takes it only with a good signature.

The image of this test has a list of its own in place of SecureDrop's, with one
name and a key that the test has (seed below, local.sh). socks.py serves what
the browser asks for there.
usage: names.py SOCKET GRANTS-DIR DAEMON-LOG SOCKS-LOG OUT-DIR KEY
       names.py seed KEY       makes the key and prints the file for the profile
"""
import base64
import gzip
import json
import os
import subprocess
import sys
import threading
import time

NAME = "test.securedrop.tor.onion"
OLD, LIST = "old" + "a" * 53 + ".onion", "lst" + "c" * 53 + ".onion"
SCOPE = r"^https?:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*\.securedrop\.tor\.onion\/"
# gvpoold's --start-timeout and what gvp-inner adds: so long after its start a browser asks
DUE = 65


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

sock, grants, log, socks_log, out, key = sys.argv[1:]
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


ready_at = []


def watch():
    while True:
        with open(log, errors="replace") as f:
            n = f.read().count("ready after")
        while len(ready_at) < n:
            ready_at.append(time.monotonic())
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
    t = time.monotonic()
    p.show(safer)
    for w in windows:
        w.close()
    windows[:] = [p]
    return p, before, t


def answers(p, before, want, timeout=DUE + 40):
    """What this browser asks the list's site for, once it is `want` or more."""
    p.until(lambda: len(asked()) >= len(before) + len(want), timeout)
    p.settle(2, 4)
    return asked()[len(before):]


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
p, before, t = window(1)
got = answers(p, before, stamps(2000))
check("a browser asks for a newer list by itself, after its window is given out", got[:1] == stamps(2000)[:1], f"{got} after {time.monotonic() - t:.0f} s")
check("it fetches the newer list and its signature", got == stamps(2000), got)
check("and the name leads where the newer list says", leads(p, "newer") == "new", p.title)

# one that has waited for longer: nothing while it waits, the question as soon as it is woken
offer(3000, "nw2" + "b" * 53 + ".onion")
p, before, t = window(2, late=True)
check("a browser that waits asks for nothing", before == got, before)
got2 = answers(p, before, stamps(3000), 30)
check("one that was woken after its time asks at once", got2 == stamps(3000), f"{got2} after {time.monotonic() - t:.0f} s")
check("and has the newer list", leads(p, "late") == "nw2", p.title)

offer(4000, "bad" + "b" * 53 + ".onion", signed=False)
p, before, t = window(3)
got = answers(p, before, stamps(4000))
check("a list with a wrong signature is fetched", got == stamps(4000), got)
check("and not taken: the name leads where the image's list says", leads(p, "unsigned") == "old", p.title)

offer(900, "bad" + "b" * 53 + ".onion")
p, before, t = window(4)
got = answers(p, before, stamps(900)[:1])
check("an older list is not even fetched", got == stamps(900)[:1], got)
check("and the name leads where the image's list says", leads(p, "older") == "old", p.title)

offer(0, off=True)
p, before, t = window(5)
got = answers(p, before, ["OFF"])
check("the list's site cannot be reached: the browser has tried", got and set(got) == {"OFF"}, got)
check("and the name leads where the image's list says", leads(p, "unreachable") == "old", p.title)

# Tor Browser (Safer): its browser is started when the window is given out, and asks at once
offer(5000, "saf" + "b" * 53 + ".onion")
p, before, t = window(6, safer=True)
got = answers(p, before, stamps(5000), 60)
check("a browser at the level Safer asks when it starts", got == stamps(5000), f"{got} after {time.monotonic() - t:.0f} s")
check("and has the newer list", leads(p, "safer") == "saf", p.title)
p.close()
with open(socks_log) as f:
    print("".join(l for l in f if LIST in l or "securedrop" in l or any(h in l for h in ("old", "new", "nw2", "bad", "saf"))), end="")
finish()
