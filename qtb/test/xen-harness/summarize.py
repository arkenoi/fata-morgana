#!/usr/bin/env python3
"""Split a bench serial log by origin and print the timing summary.

usage: summarize.py RUN_DIR GUEST_NAME      (summary goes to stdout)

Reads  RUN_DIR/serial.log   (lines "[HH:MM:SS.mmm +SSSS.mmm] text" written by
                             qemu-run.py; the second field is host seconds
                             since QEMU start)
Writes RUN_DIR/xen.log            "(XEN) ..." and "(dN) ..." lines
       RUN_DIR/dom0.log           dom0 console (hvc0) output
       RUN_DIR/guest-console.log  guest console lines relayed by "bt follow"
       RUN_DIR/events.txt         all @@EVENT lines with both clocks
"""
import re
import sys

run_dir, guest = sys.argv[1], sys.argv[2]
line_re = re.compile(r"^\[(\d\d:\d\d:\d\d\.\d{3}) \+(\d+\.\d{3})\] (.*)$")
event_re = re.compile(r"@@EVENT (\S+) mono=([0-9.]+) wall=([0-9.]+)(.*)$")
gline_re = re.compile(r"^G\[(\S+)\] ([0-9.]+) \| (.*)$")
dguest_re = re.compile(r"^\(d(\d+)\) ")

xen, dom0, gcon, checks, timing = [], [], [], [], []
events = {}          # name -> (host_rel, host_wall, dom0_mono)   first occurrence
events_order = []
guest_events = []    # events printed by the guest itself (guest clock)
first = {}           # misc first-seen host times
selftest = None

with open(f"{run_dir}/serial.log", errors="replace") as f:
    for raw in f:
        m = line_re.match(raw.rstrip("\n"))
        if not m:
            continue
        wall, rel, text = m.group(1), float(m.group(2)), m.group(3)
        if text.startswith("(XEN)") or dguest_re.match(text):
            xen.append(raw)
            if text.startswith("(XEN) Xen version"):
                first.setdefault("xen-banner", rel)
            dm = dguest_re.match(text)
            if dm and dm.group(1) != "0":
                first.setdefault("guest-early-via-xen", (rel, wall, text))
            continue
        g = gline_re.match(text)
        if g:
            gcon.append("[%s +%09.3f dom0=%s] %s\n" % (wall, rel, g.group(2), g.group(3)))
            ge = event_re.search(g.group(3))
            if ge:
                guest_events.append((rel, wall, float(g.group(2)), ge.group(1), float(ge.group(2))))
            continue
        dom0.append(raw)
        e = event_re.search(text)
        if e and e.group(1) not in events:
            events[e.group(1)] = (rel, wall, float(e.group(2)), e.group(4).strip())
            events_order.append(e.group(1))
        if "@@CHECK" in text:
            checks.append(text[text.index("@@CHECK"):])
        if "@@TIMING" in text:
            timing.append(text[text.index("@@TIMING"):])
        if "@@SELFTEST" in text:
            selftest = text[text.index("@@SELFTEST"):]
        if "Linux version" in text:
            first.setdefault("dom0-kernel", rel)

open(f"{run_dir}/xen.log", "w").writelines(xen)
open(f"{run_dir}/dom0.log", "w").writelines(dom0)
open(f"{run_dir}/guest-console.log", "w").writelines(gcon)
with open(f"{run_dir}/events.txt", "w") as f:
    f.write("# name  host-wall  host-seconds-since-qemu-start  dom0-monotonic  extra\n")
    for n in events_order:
        rel, wall, mono, extra = events[n]
        f.write("%-45s %s %10.3f %12.6f %s\n" % (n, wall, rel, mono, extra))
    f.write("# events printed by the guest itself: name host-wall host-rel dom0-mono(guest-console relay) guest-monotonic\n")
    for rel, wall, dmono, name, gmono in guest_events:
        f.write("%-45s %s %10.3f %12.6f guest-mono=%.6f\n" % (name, wall, rel, dmono, gmono))


def ev(name, idx):
    return events[name][idx] if name in events else None


def delta(a, b, idx):
    x, y = ev(a, idx), ev(b, idx)
    return "   n/a" if x is None or y is None else "%8.3f" % (y - x)


con = "first-output:guest-%s.log" % guest
print("=== bench run summary: %s ===" % run_dir)
try:
    print(open(f"{run_dir}/conditions.txt").read().rstrip())
except OSError:
    pass
print("NOTE: QEMU TCG (software emulation, no KVM); Xen + dom0 + guest are all emulated.")
print("      Absolute times are inflated by roughly 1-2 orders of magnitude versus real hardware.")
print()
print("-- bench bring-up (host seconds since QEMU start) --")
for label, key in (("Xen banner", "xen-banner"), ("dom0 kernel first line", "dom0-kernel")):
    print("  %-34s %s" % (label, "%8.3f" % first[key] if key in first else "   n/a"))
for n in ("dom0-init", "dom0-ready", "toolstack-ok"):
    print("  %-34s %s" % (n, "%8.3f" % ev(n, 0) if n in events else "   n/a"))
print()
if "xl-create-issued" in events:
    print("-- guest start (wall-clock timestamps are host time; deltas in seconds) --")
    rows = [("xl create issued", "xl-create-issued"),
            ("xl create returned (paused)", "xl-create-returned"),
            ("qubesdb-daemon (dom0) started", "qubesdb-daemon-started"),
            ("guest unpaused", "guest-unpaused"),
            ("first guest console output", con),
            ("qrexec-agent connected", "qrexec-connected"),
            ("qrexec FAILED/timeout", "qrexec-FAILED")]
    print("  %-32s %-13s %12s %12s" % ("event", "host wall", "host +s", "dom0 +s"))
    for label, name in rows:
        if name not in events:
            if name in ("qrexec-FAILED", "qubesdb-daemon-started"):
                continue
            print("  %-32s %-13s %12s %12s" % (label, "-", "n/a", "n/a"))
            continue
        print("  %-32s %-13s %12s %12s" % (label, ev(name, 1),
                                           delta("xl-create-issued", name, 0).strip(),
                                           delta("xl-create-issued", name, 2).strip()))
    if "guest-early-via-xen" in first:
        rel, wall, text = first["guest-early-via-xen"]
        base = ev("xl-create-issued", 0)
        print("  %-32s %-13s %12.3f %12s   <- %s" % ("first guest output via Xen (0xe9)", wall, rel - base, "-", text[:60]))
    print("  (+s = seconds after 'xl create issued'; 'host' = arrival time of the serial line on the host,")
    print("   'dom0' = dom0 CLOCK_MONOTONIC when the event was recorded)")
    if "guest-unpaused" in events:
        print("  guest-unpaused -> first console output : %s s (dom0 clock)" % delta("guest-unpaused", con, 2).strip())
        print("  guest-unpaused -> qrexec-agent connected: %s s (dom0 clock)" % delta("guest-unpaused", "qrexec-connected", 2).strip())
    print()
if guest_events:
    print("-- events printed by the guest (guest CLOCK_MONOTONIC = seconds since guest kernel boot) --")
    for rel, wall, dmono, name, gmono in guest_events:
        print("  %-32s guest +%8.3f s   (host wall %s)" % (name, gmono, wall))
    print()
if timing:
    print("-- timings reported by dom0 --")
    for t in timing:
        print("  " + t)
    print()
# A guest that dies shows up only in Xen's log.  Under --paging hap one
# unexplained triple fault was seen in a guest that otherwise works (README,
# "Known limits"), so make crashes impossible to miss.
crash_re = re.compile(r"\(XEN\) (d[1-9]\d*v\d+ Triple fault|domain_crash called|Domain [1-9]\d* \(vcpu#\d+\) crashed)")
crashes = [l.rstrip("\n") for l in xen if crash_re.search(l)]
if crashes:
    print("!! GUEST CRASH reported by Xen (%d line(s)); first:" % len(crashes))
    print("   " + crashes[0])
    print("   If it does not reproduce at the same RIP, suspect the emulator: rerun, or use --paging shadow.")
    print()
if checks:
    npass = sum(1 for c in checks if c.startswith("@@CHECK PASS"))
    print("-- checks: %d passed, %d failed --" % (npass, len(checks) - npass))
    for c in checks:
        print("  " + c)
    print()
if selftest:
    print(selftest)
