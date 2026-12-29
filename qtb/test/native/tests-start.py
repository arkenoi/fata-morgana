#!/usr/bin/env python3
"""
tests-start.py - starts the finished images on this machine and looks whether
they do what DESIGN.md says. Called by tests.sh.

  tests-start.py DIR IMAGE...

Every image is started twice; "ok" or "FAIL" and a description per check:

  handed out   to "ready" (is it the quiescence rule of DESIGN.md section 4,
               and is the window painted), then a GUI daemon connects; one
               of SecureDrop's onion alias names is typed into the address bar
               and has to arrive at tor's place as the onion address behind
               it; an ordinary X client floods the GUI agent with requests that
               name a 60000-byte atom, which must leave the agent's log and
               memory alone; then the X server is killed, which must end the
               guest
  preloaded    to "ready"; then the X server is killed while no GUI daemon has
               ever connected, which must end the guest, too

and after each: the guest has printed no unexpected warning, and this
machine's own sysctls are what they were. The logs go to DIR.

What stands for Xen's side: README.md. Root, standard library only.
"""
import json
import os
import re
import signal
import subprocess
import sys
import time

import guest
import picture
import rule

FLOOD = 300             # with a name of 60000 bytes: 18 MB, if the agent keeps or logs it
FLOODS = ("selection", "toggle")
ALIASES = "/opt/tor-browser/Browser/TorBrowser/Data/Browser/profile.default/onion-aliases.json"
# Two warnings belong to this rig (README.md): the open files' hard limit of a
# container, and the time of day that the guest must not change.
EXPECTED = re.compile(r"what=(nofile-limit-failed|clock-offset-skipped) ")
passed = []


def check(what, good, detail=""):
    passed.append(bool(good))
    print("%s %s%s" % ("ok  " if good else "FAIL", what, "" if good or detail == "" else ": %s" % (detail,)),
          flush=True)


def process(g, name):
    """The one process of the guest whose program is called NAME."""
    found = []
    for pid in g.procs_in():
        try:
            with open("/proc/%d/comm" % pid) as f:
                if f.read().strip() == name:
                    found.append(pid)
        except OSError:
            continue
    if len(found) != 1:
        raise guest.RunFailed("%d processes called %s" % (len(found), name))
    return found[0]


def rss_kb(pid):
    with open("/proc/%d/status" % pid) as f:
        return next(int(line.split()[1]) for line in f if line.startswith("VmRSS:"))


def agent_state(g, pid):
    """(bytes in the agent's log, resident kB of the agent)"""
    return os.stat("/proc/%d/root/run/qtb/log/qubes-gui.log" % g.pid).st_size, rss_kb(pid)


def check_alias(g, name):
    """The rules in the profile seed, through the browser, qtb-socks and qtb-muxd to the SOCKS stub."""
    what = "%s: an onion alias arrives as the address behind it" % name
    try:
        with open("/proc/%d/root%s" % (g.pid, ALIASES)) as f:
            alias, address = json.load(f)["channels"][0]["mappings"][0]
    except OSError as e:
        check(what, False, "no rules in the seed: %s" % e.strerror)
        return
    before = len(g.stub_records())
    g.type_url("http://%s/" % alias)
    deadline, hosts = time.monotonic() + 20, []
    while not hosts and time.monotonic() < deadline:
        time.sleep(0.1)
        hosts = [r["target"] for r in g.stub_records()[before:] if r.get("target", "").endswith(".onion:80")]
    check(what, hosts and set(hosts) == {address + ":80"}, "%s: asked for %s" % (alias, hosts or "nothing"))


def check_flood(g, name):
    agent = process(g, "qubes-gui")
    env = dict(os.environ, DISPLAY=g.display())
    flood = [os.path.join(guest.BIN, "xflood")]
    # The first of each kind is not counted: it may be the first user of a buffer.
    for kind in FLOODS:
        subprocess.run(flood + [kind, "50"], env=env, check=True, stdout=subprocess.DEVNULL, timeout=60)
        log, rss = agent_state(g, agent)
        subprocess.run(flood + [kind, str(FLOOD)], env=env, check=True, stdout=subprocess.DEVNULL, timeout=60)
        log, rss = [new - old for new, old in zip(agent_state(g, agent), (log, rss))]
        check("%s: %d events of kind \"%s\" leave the GUI agent's log and memory alone" % (name, FLOOD, kind),
              log < 4096 and rss < 2048, "log %+d bytes, resident %+d kB" % (log, rss))


def check_end(g, name, reasons):
    """Xorg dies; the guest has to power itself off."""
    os.kill(process(g, "Xorg"), signal.SIGKILL)
    begin = time.monotonic()
    try:
        status = g.nsrun.wait(20)
    except subprocess.TimeoutExpired:
        status = "still running after 20 s"
    # In a PID namespace reboot(RB_POWER_OFF) ends PID 1 by SIGINT.
    check("%s: the guest ends when the X server is killed" % name, status == 128 + signal.SIGINT, status)
    time.sleep(0.3)             # the console's last lines
    given = [ln["f"].get("reason") for ln in g.lines if (ln["who"], ln["what"]) == ("init", "poweroff")]
    check("%s: it says why" % name, len(given) == 1 and given[0] in reasons, given)
    return time.monotonic() - begin


def check_rule(g, name, ready):
    """
    Did qtb-session wait as long as the rule in DESIGN.md says? The CPU time
    recorded from outside tells when that rule fires, give or take one interval:
    the samples are not taken at the moments at which qtb-session looks.
    """
    interval, _percent, count = rule.IN_USE
    mapped = g.wait("session", "window-mapped")["t"]
    samples = [(t - mapped, cpu, ticks, n) for t, cpu, ticks, n in g.samples]
    expected = rule.fires(samples, *rule.IN_USE)
    given = int(ready["f"]["ms_since_map"]) / 1000
    check("%s: quiet, not timed out" % name, ready["f"]["quiesced"] == "1", ready["text"])
    check("%s: \"ready\" comes after %d quiet intervals of %d ms" % (name, count, interval),
          expected is not None and abs(expected - given) < 1.2 * interval / 1000,
          "%.2f s after the window, by the samples %s" % (given, expected))


def check_console(g, name):
    odd = [ln["text"] for ln in g.lines if ln["what"] in ("warn", "error") and not EXPECTED.search(ln["text"])]
    check("%s: no unexpected warning" % name, not odd, "; ".join(odd[:3]))


def start(image, out, name, handed_out):
    g = guest.Guest(image, out)
    try:
        g.start()
        ready = g.to_ready(sample=0.025)
        if handed_out:
            shot = g.shot("ready")
            time.sleep(1)
            check_rule(g, name, ready)
            check("%s: the window is painted at \"ready\"" % name,
                  picture.describe(shot, g.shot("later"))["painted"])
            g.start_guid()
            g.connect_guid()
            g.wait("init", "activated", 20)
            check_alias(g, name)
            check_flood(g, name)
            check_console(g, name)
            check_end(g, name, ("gui-agent-exit", "session-exit"))
        else:
            check_console(g, name)
            check_end(g, name, ("session-exit",))
    finally:
        g.stop()                # raises if a sysctl of this machine has moved
    check("%s: this machine's sysctls are as before" % name, True)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    guest.pin_harness()
    for image in sys.argv[2:]:
        for what in ("handed out", "preloaded"):
            name = "%s, %s" % (os.path.basename(image), what)
            out = os.path.join(sys.argv[1], name.replace(", ", "-").replace(" ", "-"))
            try:
                start(image, out, name, what == "handed out")
            except (guest.RunFailed, subprocess.SubprocessError, OSError) as e:
                check("%s: runs to its end" % name, False, e)
    print("started %d images, %d of %d checks passed" % (len(sys.argv) - 2, sum(passed), len(passed)))
    return 0 if all(passed) else 1


if __name__ == "__main__":
    sys.exit(main())
