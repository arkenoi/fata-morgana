#!/usr/bin/env python3
"""How much memory browsers need under ordinary use, with real sites.

usage: memory.py SOCKET GRANTS-DIR DAEMON-LOG GROUP OUT-DIR WHAT

WHAT  tabs      one window: 1 to 10 tabs of SITES, scrolled; left alone; closed one after the other
      windows   three windows with three tabs each, then closed
      files     downloads, files copied out and in, and one that is too large
      six       one window: 6 tabs, and what the processor has to do then
      limit     tabs until the browser is ended or 30 are open
      start     how long a waiting browser takes to show itself and a page

GROUP is gvpoold's cgroup. All figures are MiB. "need" is what cannot be taken
back without swap: anonymous and shared memory and the kernel's own; "file" is
the cache of the image, which all sessions share and the kernel can drop.
"""
import collections
import glob
import json
import os
import re
import struct
import sys
import threading
import time

from browsing import Browser
from fakeproxy import SHMIMAGE, CLOSE, IN_ACK, IN_BEGIN, IN_DATA, IN_REPLY, OUT_ACK, OUT_BEGIN, OUT_DATA, OUT_REPLY, Closed
from keys import CTRL, KEYS, type_text

sock, grants, log, group, out, what = sys.argv[1:7]
PAGE_DOWN, HOME = 117, 110
# What a person has open: published figures say 3 tabs (Firefox' Test Pilot,
# 2010) to 5 to 10 (a survey, 2023). The first three are "light", six are
# "normal", ten are "much".
SITES = [
    "https://duckduckgo.com/?q=qubes+os",
    "https://en.wikipedia.org/wiki/Onion_routing",
    "https://www.bbc.com/news",
    "https://forum.qubes-os.org/latest",
    "https://account.proton.me/login",
    "https://www.theguardian.com/international",
    "https://www.youtube.com/watch?v=aqz-KE-bpKQ",
    "https://github.com/QubesOS/qubes-issues/issues",
    "https://old.reddit.com/r/Qubes/",
    "https://www.amazon.com/",
]
MORE = [
    "https://www.nytimes.com/", "https://edition.cnn.com/", "https://www.spiegel.de/", "https://stackoverflow.com/questions", "https://arstechnica.com/",
    "https://www.lemonde.fr/", "https://www.torproject.org/", "https://www.reuters.com/", "https://news.ycombinator.com/", "https://www.aljazeera.com/",
    "https://www.wired.com/", "https://www.imdb.com/", "https://www.openstreetmap.org/", "https://archive.org/", "https://www.theverge.com/",
    "https://www.ebay.com/", "https://www.dw.com/en/", "https://lwn.net/", "https://www.debian.org/", "https://www.eff.org/",
]
FILES = "http://files" + "a" * 51 + ".onion"
begin = time.monotonic()


def words(path):
    with open(path) as f:
        return {k: int(v) for k, v in (l.split() for l in f)}


def sample(g):
    s = words(g + "/memory.stat")
    m = lambda k: s.get(k, 0) / 1048576
    need = m("anon") + m("shmem") + m("kernel")
    return dict(t=round(time.monotonic() - begin, 1), current=int(open(g + "/memory.current").read()) / 1048576, peak=int(open(g + "/memory.peak").read()) / 1048576,
                need=need, anon=m("anon"), shmem=m("shmem"), kernel=m("kernel"), tables=m("pagetables"), file=m("file") - m("shmem"),
                swap=int(open(g + "/memory.swap.current").read()) / 1048576 if os.path.exists(g + "/memory.swap.current") else 0,
                stays=m("swapcached"), zswapped=m("zswapped"), zswap=m("zswap"), procs=len(open(g + "/cgroup.procs").read().split()), stall=stalled(g), cpu=words(g + "/cpu.stat")["usage_usec"] / 1e6, refault=s.get("workingset_refault_file", 0))


def stalled(g):
    """seconds in which nothing went on because memory had to be found"""
    try:
        return int(re.search(r"full .*total=(\d+)", open(g + "/memory.pressure").read())[1]) / 1e6
    except OSError:         # a kernel without PSI
        return 0


def sessions():
    return sorted(glob.glob(group + "/session-*"), key=lambda g: int(g.rsplit("-", 1)[1]))


def show(name, g=None):
    for g in [g] if g else sessions():
        try:
            s = sample(g)
        except OSError:
            continue
        print(f"M {name:34} {os.path.basename(g):10} need {s['need']:6.0f} = anon {s['anon']:5.0f} + shmem {s['shmem']:5.0f} + kernel {s['kernel']:4.0f}"
              f" (tables {s['tables']:3.0f}); file {s['file']:4.0f}, swap {s['swap']:4.0f} ({s['zswapped']:.0f} in {s['zswap']:.0f}, {s['stays']:.0f} as it was), all {s['current']:5.0f}, peak {s['peak']:5.0f}, procs {s['procs']:3}, stalled {s['stall']:.1f} s, cpu {s['cpu']:.0f} s", flush=True)


def parts(name, g):
    """who has it: proportional sizes, by program and by kind of mapping"""
    by = collections.defaultdict(lambda: collections.Counter())
    for pid in open(g + "/cgroup.procs").read().split():
        try:
            comm = open(f"/proc/{pid}/comm").read().strip()
            text = open(f"/proc/{pid}/smaps").read()
        except OSError:
            continue
        where = "?"
        by[comm]["n"] += 1
        for l in text.splitlines():
            if m := re.match(r"[0-9a-f]+-[0-9a-f]+ \S+ \S+ \S+ \d+\s*(.*)", l):
                p = m[1]
                where = "anon" if not p or p.startswith("[") else "memfile" if "runsc-memory" in p else "image" if "erofs" in p else "picture" if "gvpool-fb" in p else "other"
            elif l.startswith("Pss:"):
                by[comm][where] += int(l.split()[1]) / 1024
    for comm, c in sorted(by.items(), key=lambda i: -sum(i[1].values())):
        print(f"P {name:34} {comm:16} x{c.pop('n'):3} " + ", ".join(f"{k} {v:.0f}" for k, v in c.most_common()), flush=True)


def watch(path):
    with open(path, "w") as f:
        while True:
            for g in sessions():
                try:
                    f.write(json.dumps({"g": os.path.basename(g)} | {k: round(v, 1) for k, v in sample(g).items()}) + "\n")
                except (OSError, ValueError):
                    pass
            time.sleep(1)


class Window(Browser):
    def __init__(self, domid):
        before = set(self.given())
        super().__init__(sock, grants, log, domid)
        t = time.monotonic()
        self.show()
        self.first = time.monotonic() - t
        self.settle(1.5)
        self.group = next(g for g in sessions() if g not in before and open(g + "/cgroup.freeze").read().strip() == "0")
        used.append(self.group)
        self.tabs = 1
        self.shots = 0

    @staticmethod
    def given():
        return used

    def shot(self, name):
        self.shots += 1
        self.png(f"{out}/{os.path.basename(self.group)}-{self.shots:02}-{name}.png")

    def open(self, url, scroll=8):
        if self.tabs > 1 or not self.title.startswith("Tor Browser"):
            self.chord(CTRL, KEYS["t"])
            self.settle(0.5, 5)
            self.tabs += 1
        else:
            self.chord(CTRL, KEYS["l"])
        old = self.title
        type_text(self, url + "\n")
        t = time.monotonic()
        self.until(lambda: self.title not in (old, "Tor Browser"), 30)
        t = time.monotonic() - t
        self.settle(2, 15)
        for _ in range(scroll):
            self.key(PAGE_DOWN)
            self.settle(0.5, 1.2)
        self.settle(1, 4)
        print(f"  {url} -> {self.title!r} after {t:.1f} s", flush=True)

    def next_tab(self):
        """ms until the title is that of the next tab, and the picture has followed"""
        old = self.title
        t = time.monotonic()
        self.chord(CTRL, PAGE_DOWN)
        self.until(lambda: self.title != old, 20)
        a = time.monotonic() - t
        try:
            self.wait(SHMIMAGE, 5)
        except TimeoutError:
            pass
        b = time.monotonic() - t
        self.settle(1, 4)
        return a * 1000, b * 1000

    def download(self, mib):
        self.chord(CTRL, KEYS["t"])
        self.settle(0.5, 5)
        self.tabs += 1
        type_text(self, f"{FILES}/file/{mib}\n")
        self.rest(5)                # "Save File" can be pressed after a second
        self.shot(f"ask{mib}")
        self.key(36)
        self.rest(3)
        self.shot(f"where{mib}")
        self.key(36)

    def close_tab(self):
        self.chord(CTRL, KEYS["w"])
        self.tabs -= 1
        self.settle(1, 4)

    def rest(self, seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            self.recv(1)

    def end(self):
        try:
            self.send(CLOSE)
            self.settle(1.5, 5)
            if self.tabs > 1:
                self.key(36)
            self.rest(15)
        except (Closed, OSError):
            return True
        return False


def alive(w):
    return os.path.exists(w.group)


def copy_in(p, name, mib):
    data = os.urandom(1 << 20) * mib
    stream = struct.pack("<2IQ4I", len(name) + 1, 0o100644, len(data), 1, 0, 1, 0) + name + b"\0" + data + bytes(32)
    p.send(IN_BEGIN, b"work")
    credit = 131072
    at = 0
    while True:
        while at < len(stream) and credit >= 16384:
            d = stream[at:at + 16384]
            p.send(IN_DATA, d)
            credit -= len(d)
            at += len(d)
        m = p.recv(20)
        if m is None:
            raise TimeoutError("no answer")
        if m[0] == IN_ACK:
            credit += struct.unpack("<I", m[1])[0]
        elif m[0] == IN_REPLY:
            return struct.unpack("<I", m[1][:4])[0]


def copy_out(p):
    """the only line of the panel: "Send to qube..." """
    p.click(p.size[0] - 125, p.size[1] - 13)
    p.wait(OUT_BEGIN, 5)
    n, end = 0, b""
    while end != bytes(32):
        d = p.wait(OUT_DATA, 10)
        n, end = n + len(d), (end + d)[-32:]
        p.words(OUT_ACK, len(d))
    p.send(OUT_REPLY, bytes(16))        # not the right checksum: the file stays in the panel
    p.send(OUT_REPLY)
    return n / 1048576


def tabs():
    w = Window(1001)
    show("window open", w.group)
    parts("window open", w.group)
    for n, url in enumerate(SITES, 1):
        w.open(url)
        w.shot(f"tab{n}")
        show(f"{n} tabs", w.group)
        if n in (1, 3, 6, 10):
            parts(f"{n} tabs", w.group)
        if n in (3, 6):
            w.rest(40)
            show(f"{n} tabs, after 40 s", w.group)
    w.rest(100)
    show("10 tabs, after 100 s", w.group)
    parts("10 tabs, after 100 s", w.group)
    ms = [w.next_tab() for _ in range(w.tabs)]
    print("  back to each tab, ms to the title / the picture:", " ".join(f"{a:.0f}/{b:.0f}" for a, b in ms), flush=True)
    w.shot("back")
    show("10 tabs, all looked at again", w.group)
    while w.tabs > 1:
        w.close_tab()
    w.rest(5)
    show("1 tab left, after 5 s", w.group)
    w.rest(60)
    show("1 tab left, after 65 s", w.group)
    parts("1 tab left, after 65 s", w.group)
    show("the waiting one", sessions()[-1])
    print("closed", w.end(), flush=True)


def six():
    w = Window(1001)
    show("window open", w.group)
    for n, url in enumerate(SITES[:6], 1):
        w.open(url)
        show(f"{n} tabs", w.group)
    w.rest(30)
    show("6 tabs, after 30 s", w.group)
    ms = [w.next_tab() for _ in range(w.tabs)]
    print("  back to each tab, ms to the title / the picture:", " ".join(f"{a:.0f}/{b:.0f}" for a, b in ms), flush=True)
    show("6 tabs, all looked at again", w.group)
    w.shot("back")


def windows():
    ws = []
    for i in range(3):
        ws.append(Window(1001 + i))
        for url in (SITES[i * 3:] + SITES)[:3]:
            ws[-1].open(url)
        ws[-1].shot("last")
        time.sleep(15)
        show(f"{i + 1} windows, 3 tabs each")
        whole(f"{i + 1} windows")
    for w in ws:
        print("closed", w.end(), flush=True)
        time.sleep(5)
        show("one less")
        whole("one less")


def whole(name):
    s = words2("/proc/meminfo")
    print(f"W {name:34} MemAvailable {s['MemAvailable'] / 1024:.0f}, Cached {s['Cached'] / 1024:.0f}, Shmem {s['Shmem'] / 1024:.0f}, AnonPages {s['AnonPages'] / 1024:.0f}, "
          f"PageTables {s['PageTables'] / 1024:.0f}", flush=True)


def words2(path):
    with open(path) as f:
        return {l.split(":")[0]: int(l.split()[1]) for l in f}


def files():
    w = Window(1001)
    for url in SITES[:3]:
        w.open(url)
    show("3 tabs", w.group)
    for mib in (100, 10):
        w.download(mib)
        w.rest(3 + mib / 30)
        w.shot(f"download{mib}")
        show(f"after a download of {mib} MiB", w.group)
        if mib == 100:
            t = time.monotonic()
            print(f"  copied out: {copy_out(w):.0f} MiB in {time.monotonic() - t:.1f} s")
            show("after it was copied out", w.group)
    t = time.monotonic()
    print("  copied in, error", copy_in(w, b"in.bin", 200), f"{time.monotonic() - t:.1f} s")
    w.rest(3)
    w.shot("copied-in")
    show("after 200 MiB copied in", w.group)
    print("  copied in, error", copy_in(w, b"in2.bin", 100))
    show("after 100 MiB more", w.group)
    try:
        w.download(1500)
        for i in range(8):
            w.rest(4)
            w.shot(f"huge{i}")
            show("a download of 1500 MiB", w.group)
            print(f"  title {w.title!r}", flush=True)
        w.key(9)
        w.open(SITES[3])
        w.shot("after-huge")
        show("a page after that", w.group)
    except (Closed, OSError) as e:
        print("  THE BROWSER WAS ENDED", type(e).__name__)


def limit():
    w = Window(1001)
    n = 0
    try:
        for n, url in enumerate(SITES + MORE, 1):
            w.open(url, scroll=4)
            show(f"{n} tabs", w.group)
            print(f"  title {w.title!r}", flush=True)
            if n % 5 == 0:
                w.shot(f"tab{n}")
        w.rest(20)
        parts("at the end", w.group)
        for _ in range(8):          # back to the older ones
            print("  an older tab, ms: %.0f/%.0f" % w.next_tab())
            show("an older tab", w.group)
        w.shot("older")
    except (Closed, OSError) as e:
        print(f"  THE BROWSER WAS ENDED at tab {n}: {type(e).__name__}")


def start():
    for i in range(8):
        w = Window(1001 + i)
        w.chord(CTRL, KEYS["l"])
        type_text(w, FILES + "/\n")
        t = time.monotonic()
        w.until(lambda: "Files" in w.title, 30)
        page = time.monotonic() - t
        w.shot("page")
        print(f"T first picture {w.first * 1000:.0f} ms, page {page * 1000:.0f} ms", flush=True)
        show("a page", w.group)
        w.rest(12)
        show("waiting", sessions()[-1])
        if i < 7:
            w.close()               # another one is there, so gvpoold goes on
            w.group = None


used = []
threading.Thread(target=watch, args=(f"{out}/samples.jsonl",), daemon=True).start()
try:
    {"tabs": tabs, "windows": windows, "files": files, "limit": limit, "start": start, "six": six}[what]()
except (Closed, OSError) as e:
    print(f"THE BROWSER WAS ENDED: {type(e).__name__}")
