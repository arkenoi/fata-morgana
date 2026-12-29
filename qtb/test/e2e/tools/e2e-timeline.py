#!/usr/bin/env python3
"""Timelines of qtb-e2e.sh runs: dom0's marks and the guest's console lines.

    e2e-timeline.py run RUNDIR
        Merge both sources on dom0's CLOCK_MONOTONIC, write
        RUNDIR/timeline.txt, and append the intervals as
        "t.<name>=<seconds>" lines to the run's e2e-results.txt.

    e2e-timeline.py summary SETDIR
        Median, minimum and maximum of every "t." value over
        SETDIR/run*, and the checks that failed.

Sources, as the bench writes them (../xen-harness/README.md):
  results/bench/marks.txt    "@@EVENT <name> mono=<t> ..." (dom0)
  guest-console.log          "[... dom0=<t>] qtb <guest clock> <component> <event> ..."
  results/bench/watch-*.txt  "mapped t=<t> ...", "content-ok t=<t> ..."

The dom0 time of a console line is when dom0 read it from xenconsoled's log,
a few milliseconds (more under load) after the guest wrote it.  ALL TIMES
ARE EMULATED: Xen inside QEMU without hardware virtualisation.

Standard library only.
"""
import glob
import os
import re
import statistics
import sys

MARK = re.compile(r"^@@EVENT (\S+) mono=([0-9.]+)")
CONSOLE = re.compile(r"dom0=([0-9.]+)\] qtb ([0-9]+\.[0-9]{6}) (\S+ \S+)(.*)$")
WATCH = re.compile(r"^(mapped|content-ok) t=([0-9.]+)")

# interval name -> (from, to); names of marks, or "component event" of a
# console line, or "dom0 window-mapped" / "dom0 window-content".
BOOT = [
    ("create_to_unpaused", "xl-create-issued", "guest-unpaused"),
    ("boot_to_init_start", "guest-unpaused", "init start"),
    ("boot_to_qrexec_agent_started", "guest-unpaused", "init qrexec-agent-started"),
    ("boot_to_qrexec_connected", "guest-unpaused", "qrexec-connected"),
    ("boot_to_gui_agent_started", "guest-unpaused", "init gui-agent-started"),
    ("boot_to_gui_started", "guest-unpaused", "init gui-started"),
    ("boot_to_x_ready", "guest-unpaused", "session x-ready"),
    ("boot_to_browser_exec", "guest-unpaused", "session browser-exec"),
    ("boot_to_window_mapped", "guest-unpaused", "session window-mapped"),
    ("boot_to_ready", "guest-unpaused", "session ready"),
    ("boot_to_checkpoint_returned", "guest-unpaused", "wfrs-returned"),
]
HIT = [
    ("unpause_to_unpause_returned", "unpause-issued", "unpaused"),
    ("unpause_to_guid_start", "unpause-issued", "guid-start"),
    ("unpause_to_activated", "unpause-issued", "init activated"),
    ("unpause_to_window_mapped_in_dom0", "unpause-issued", "dom0 window-mapped"),
    ("unpause_to_content_in_dom0", "unpause-issued", "dom0 window-content"),
    ("guid_start_to_window_mapped_in_dom0", "guid-start", "dom0 window-mapped"),
    ("guid_start_to_content_in_dom0", "guid-start", "dom0 window-content"),
]
MISS = [
    ("create_to_window_mapped_in_dom0", "xl-create-issued", "dom0 window-mapped"),
    ("create_to_content_in_dom0", "xl-create-issued", "dom0 window-content"),
    ("boot_to_activated", "guest-unpaused", "init activated"),
    ("mapped_in_guest_to_mapped_in_dom0", "session window-mapped", "dom0 window-mapped"),
]
# Scenario everyday: the restart that a new security level needs.
RESTART = [
    ("restart_confirmed_to_browser_restarted", "f.restart-confirmed", "session browser-restarted"),
    ("restart_confirmed_to_window_mapped_in_dom0", "f.restart-confirmed", "dom0 restarted-window-mapped"),
    ("restart_confirmed_to_content_in_dom0", "f.restart-confirmed", "dom0 restarted-window-content"),
]


def lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []


def read_run(run):
    """[(dom0 time, guest time or None, name, rest of the line)], in order."""
    events = []
    for line in lines(os.path.join(run, "results/bench/marks.txt")):
        m = MARK.match(line)
        if m:
            events.append((float(m.group(2)), None, m.group(1), ""))
    for line in lines(os.path.join(run, "guest-console.log")):
        m = CONSOLE.search(line)
        if m:
            events.append((float(m.group(1)), float(m.group(2)), m.group(3), m.group(4).strip()))
    for watched, prefix in ("first", ""), ("restarted", "restarted-"):
        for line in lines(os.path.join(run, "results/bench/watch-%s.txt" % watched)):
            m = WATCH.match(line)
            if m:
                name = "window-mapped" if m.group(1) == "mapped" else "window-content"
                events.append((float(m.group(2)), None, "dom0 " + prefix + name, ""))
    for path in sorted(glob.glob(os.path.join(run, "results/bench/watch-[bf].page*.txt"))):
        page = os.path.basename(path)[len("watch-b."):-len(".txt")]
        for line in lines(path):
            m = WATCH.match(line)
            if m and m.group(1) == "content-ok":
                events.append((float(m.group(2)), None, "dom0 %s-visible" % page, ""))
    return sorted(events, key=lambda e: e[0])


def first(events, name):
    for event in events:
        if event[2] == name:
            return event[0]
    return None


def cmd_run(run):
    events = read_run(run)
    if not events:
        print("%s: no events" % run)
        return 1
    zero = first(events, "xl-create-issued") or events[0][0]
    resumed = first(events, "unpause-issued")
    out = [
        "Emulated times (Xen in QEMU TCG, shadow paging), seconds.",
        "create = since 'xl create' was issued, resume = since 'xl unpause' of the pause was issued (both dom0's clock),",
        "guest = the guest's own CLOCK_MONOTONIC, which counts a pause.",
        "",
        "%9s %9s %11s  %s" % ("create", "resume", "guest", "event"),
    ]
    for t, guest, name, rest in events:
        if t < zero:
            continue
        out.append("%9.3f %9s %11s  %s%s" % (
            t - zero,
            "%.3f" % (t - resumed) if resumed is not None and t >= resumed else "",
            "%.3f" % guest if guest is not None else "",
            name if guest is not None else "[dom0] " + name.removeprefix("dom0 "),
            (" " + rest) if rest else ""))
    with open(os.path.join(run, "timeline.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    with open(os.path.join(run, "results/bench/e2e-results.txt"), "a", encoding="utf-8") as f:
        for name, begin, end in BOOT + (HIT if resumed is not None else MISS) + RESTART:
            a, b = first(events, begin), first(events, end)
            if a is not None and b is not None:
                f.write("t.%s=%.3f\n" % (name, b - a))
    return 0


def cmd_summary(directory):
    runs = sorted(glob.glob(os.path.join(directory, "run*/results/bench/e2e-results.txt")),
                  key=lambda p: int(re.search(r"/run([0-9]+)/", p).group(1)))
    values, order = {}, []
    checks = []
    for path in runs:
        ok, bad = 0, []
        for line in lines(path):
            key, _, value = line.partition("=")
            if key.startswith("t."):
                if key not in values:
                    values[key] = []
                    order.append(key)
                try:
                    values[key].append(float(value))
                except ValueError:
                    pass            # "n/a": one of the two moments is missing
            elif key.startswith(("check.", "hostcheck.")):
                if value.startswith("ok"):
                    ok += 1
                else:
                    bad.append(line)
        run = re.search(r"/(run[0-9]+)/", path).group(1)
        checks.append("  %s: %d of %d ok%s" % (run, ok, ok + len(bad), "".join("\n      " + b for b in bad)))
    print("%-42s %8s %8s %8s %3s" % ("interval (seconds, EMULATED)", "median", "min", "max", "n"))
    for key in order:
        v = values[key]
        if v:
            print("%-42s %8.3f %8.3f %8.3f %3d" % (key[2:], statistics.median(v), min(v), max(v), len(v)))
    print("\nchecks:")
    print("\n".join(checks) if checks else "  no run left results")
    return 0


def main(argv):
    if len(argv) == 3 and argv[1] == "run":
        return cmd_run(argv[2])
    if len(argv) == 3 and argv[1] == "summary":
        return cmd_summary(argv[2])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
