#!/usr/bin/env python3
"""
measure.py - the measurement series of test/native.

  measure.py SERIES [--runs N] [--image-dir DIR] [--results DIR]

Series:
  start    init start to "session ready", eight variants (page cache warm or
           cold, warmer on or off, default or lean image), interleaved; a
           picture of the window at "ready" and one later
  rule     the same start, warm and cold, watched more closely: what the
           quiescence rule sees, when the window stops changing; and with a
           longer delay before the browser starts processes in advance, to
           get the quiet time before that which a faster CPU would have
           (FASTER below)
  hit      from a ready browser through a pause and the arrival of a GUI
           daemon to a loaded page; pauses of three kinds
  memory   PSS and tmpfs at ready, with a page, with five tabs of it; default
           and lean image, and default with one process in advance, not three
  audio    the first sound of a session, which starts the sound server, and a
           second one that finds it running; page cache warm or cold, default
           and lean image
  restart  the security level is changed to Safest by mouse, and the browser
           restarts itself: until its new window is painted; default and lean
  end      dom0's side closes the window: until no process of the guest is
           left; on about:tor, with a page, with five tabs, during a sound
  disk     sequential read speed of the evicted image file

Every run writes one JSON file to RESULTS/<series>/; report.py turns them
into results.json and results.md. A run that fails is recorded as failed and
the series goes on: the report counts them.

Standard library only; root needed. How the guest is started: guest.py.
"""
import argparse
import itertools
import json
import os
import random
import shutil
import statistics
import subprocess
import sys
import time

import guest
import picture

IMAGES = {"default": "qtb-root.img", "lean": "qtb-root-lean.img"}
# The older of the two probe pages, on purpose: README.md, "Files".
PROBE_PAGE = os.path.join(guest.REPO, "docs", "tb-probe", "tools", "probe-page.html")
AUDIO_PAGE = os.path.join(guest.HERE, "audio.html")
LATER = 3.0             # seconds after "ready" of the second picture
PAGE_COLOR = "204080"   # background of page.html
PAUSE = 10.0            # seconds
MIDDLE = (700, 600)     # a point of every page here without anything on it
# The way to the security level, by mouse: points of the browser's window,
# which without a window manager lies in the corner of the screen, and the
# seconds after each click. The last click, "Restart Tor Browser" in the
# question after "Save and restart", is SETTINGS_CONFIRM.
SETTINGS_CLICKS = (((1303, 63), 0.8),       # the shield in the toolbar
                   ((1258, 302), 3.0),      # its panel: "Settings..."
                   ((600, 772), 2.0),       # "Change security level"
                   ((442, 575), 0.7),       # "Safest"
                   ((890, 718), 1.0))       # "Save and restart"
SETTINGS_CONFIRM = (799, 605)
PROFILE = "/opt/tor-browser/Browser/TorBrowser/Data/Browser/profile.default"
SAFEST = 'user_pref("browser.security_level.security_slider", 1);'
DELAY_PREF = "dom.ipc.processPrelaunch.delayMs"             # 1000 in the browser
# The browser starts processes in advance 1 s after a moment before its window
# appears. Here 0.35 s of that second are quiet, so 0.65 s are work, of which
# a CPU that is f times as fast would need 0.65 s / f. The delay that leaves
# this machine the same quiet time is 0.65 + (1 - 0.65 / f) s.
FASTER = {"1.5": 1217, "2": 1325}
NUMBER_PREF = "dom.ipc.processPrelaunch.fission.number"     # 3


def urls(count):
    tool = os.path.join(guest.REPO, "guest", "rootfs", "tools", "probe-urls.py")
    return subprocess.check_output([sys.executable, "-I", tool, str(count)], text=True).split()


def variant_name(image, cache, warmer):
    return "%s/%s/%s" % (image, cache, "warmer" if warmer else "no-warmer")


def base_result(g, ready):
    return {"milestones": g.milestones(), "facts": dict(g.facts),
            "quiesced": int(ready["f"]["quiesced"]), "ms_since_map": int(ready["f"]["ms_since_map"])}


def run_start(a, out, image, cache, warmer):
    g = guest.Guest(os.path.join(a.image_dir, IMAGES[image]), out, warmer=warmer, cold=cache == "cold")
    try:
        g.start()
        ready = g.to_ready()
        at_ready = g.shot("ready")
        time.sleep(max(0.0, ready["t"] + LATER - time.monotonic()))
        later = g.shot("later")
        res = base_result(g, ready)
        res["shot_delay_ms"] = round((at_ready[1] - ready["t"]) * 1000, 1)
        res["at_ready"] = picture.describe(at_ready, later)
        res["cpu_after_ready"] = round(g.cpu_seconds() - g.facts["cpu_seconds_to_ready"], 3)
        res["samples"] = [(round(t - ready["t"], 4), c, k, n) for t, c, k, n in g.samples]
        if a.pictures:
            picture.save_png(at_ready, os.path.join(out, "ready.png"))
        return res
    finally:
        g.stop()


def run_rule(a, out, cache, delay):
    g = guest.Guest(os.path.join(a.image_dir, IMAGES["default"]), out, cold=cache == "cold",
                    prefs={DELAY_PREF: delay} if delay else None)
    shots = {}
    try:
        g.start()
        g.wait("session", "x-ready")
        watch_log = os.path.join(out, "xwatch.log")
        with open(watch_log, "w") as f:
            g.spawn("xwatch", [os.path.join(guest.BIN, "xwatch"), "-d", g.display(), "-i", "20",
                               "-t", "60", "-w", "200", "-h", "100"], stdout=f)
        ready = g.to_ready(sample=0.025, on_mapped=lambda: shots.update(mapped=g.shot("mapped")))
        shots["ready"] = g.shot("ready")
        time.sleep(max(0.0, ready["t"] + a.after - time.monotonic()))
        shots["later"] = g.shot("later")
        res = base_result(g, ready)
        mapped = g.wait("session", "window-mapped")["t"]
        res["samples"] = [(round(t - mapped, 4), c, k, n) for t, c, k, n in g.samples]
        res["mapped_picture"] = picture.describe(shots["mapped"], shots["later"])
        res["at_ready"] = picture.describe(shots["ready"], shots["later"])
        events = guest.tbrun.parse_xwatch(watch_log)
        paint = [(round(e["t"] - mapped, 4), int(e["chrome_colors"]), int(e["content_colors"]),
                  e["content_hash"]) for e in events if e["type"] == "SAMPLE"]
        res["paint"] = paint
        if a.pictures:
            for name, s in shots.items():
                picture.save_png(s, os.path.join(out, name + ".png"))
        return res
    finally:
        g.stop()


def run_hit(a, out, pause):
    """pause: "none", "sigstop" or "freezer"."""
    url = urls(1)[0]
    g = guest.Guest(os.path.join(a.image_dir, IMAGES["default"]), out)
    try:
        g.start()
        ready = g.to_ready(sample=None)
        g.start_guid()
        # dom0 pauses a preloaded qube when qubes.WaitForRunningSystem has
        # returned, which is a few hundred milliseconds after the line.
        time.sleep(0.3)
        res = base_result(g, ready)
        if pause == "sigstop":
            res["stopped_processes"] = g.stop_all()
            time.sleep(PAUSE)
            t0 = g.continue_all()
        elif pause == "freezer":
            g.freeze(True)
            time.sleep(PAUSE)
            t0 = g.freeze(False)
        else:
            t0 = time.monotonic()
        cpu0 = g.cpu_seconds()
        connect = g.connect_guid()
        activated = g.wait("init", "activated", 20)
        # The browser's window as the daemon learns of it.
        deadline = time.monotonic() + 5
        announced = None
        while not announced and time.monotonic() < deadline:
            dumps = [m for m in g.guid_messages() if m["msg"] == "WINDOW_DUMP" and m["window"] == g.window]
            announced = dumps[0]["t"] if dumps else None
            time.sleep(0.002)
        res["connections_before_url"] = len(g.stub_records())
        typing = time.monotonic()
        returned = g.type_url(url)
        res["return_key_ms"] = g.facts.pop("return_key_ms")
        # A point of the page without text.
        seen = g.ask_xshot("wait %x 1300 900 %s 20000" % (g.window, PAGE_COLOR))
        painted = float(seen[1]) if seen[0] == "color" else None
        time.sleep(1)
        records = g.stub_records()
        reports = {r["report"]["what"]: r["t_mono"] for r in records if r.get("report")}
        msgs = g.guid_messages()
        start = {m["msg"]: m["t"] for m in reversed(msgs)}

        gate = next((ln for ln in g.socks_log() if ln["what"] == "gate-open"), None)
        first = min((r["t_mono"] for r in records), default=None)
        after_return = min((r["t_mono"] for r in records if r["t_mono"] >= returned), default=None)
        res.update({
            "pause": pause,
            "resume_to_connect_ms": since(start.get("connecting"), t0),
            "connect_to_handshake_ms": since(start.get("handshake"), start["connecting"]),
            "connect_to_activated_ms": since(activated["t"], start["connecting"]),
            "connect_to_window_dump_ms": since(announced, start["connecting"]),
            "resume_to_activated_ms": since(activated["t"], t0),
            "resume_to_window_dump_ms": since(announced, t0),
            "harness_asked_ms": since(connect, t0),
            "typing_ms": since(returned, typing),
            "first_connection_after_resume_ms": since(first, t0),
            "return_to_connection_ms": since(after_return, returned),
            "return_to_load_event_ms": since(reports.get("load"), returned),
            "return_to_second_frame_ms": since(reports.get("frame"), returned),
            "return_to_painted_ms": since(painted, returned),
            "cpu_seconds_resume_to_painted": round(g.cpu_seconds() - cpu0, 3),
            "connect_to_gate_open_ms": since(gate["t"] if gate else None, start["connecting"]),
            "refused_before_gate": int(gate["f"]["refused_before"]) if gate else None,
            "messages_to_guid": {m: sum(x["msg"] == m for x in msgs) for m in sorted({x["msg"] for x in msgs})},
            "hosts": sorted({r.get("target", "?") for r in records}),
        })
        if a.pictures:
            picture.save_png(g.shot("page"), os.path.join(out, "page.png"))
        return res
    finally:
        g.stop()


def run_memory(a, out, image, prefs):
    g = guest.Guest(os.path.join(a.image_dir, IMAGES[image]), out, page=PROBE_PAGE, prefs=prefs)
    addresses = urls(5)
    try:
        g.start()
        ready = g.to_ready(sample=None)
        res = base_result(g, ready)
        res["steps"] = {"ready": g.memory()}
        g.start_guid()
        g.connect_guid()
        g.wait("init", "activated", 20)
        for i, url in enumerate(addresses):
            before = sum(1 for r in g.stub_records() if r.get("report"))
            g.type_url(url, new_tab=i > 0)
            time.sleep(8)       # the page's last report comes 3.5 s after it loaded
            res.setdefault("reports", []).append(
                sum(1 for r in g.stub_records() if r.get("report")) - before)
            if i in (0, len(addresses) - 1):
                res["steps"]["%d tab%s" % (i + 1, "s" if i else "")] = g.memory()
        if a.pictures:
            picture.save_png(g.shot("tabs"), os.path.join(out, "tabs.png"))
        return res
    finally:
        g.stop()


def hand_out(g):
    """A GUI daemon connects, as when a preloaded qube is handed out."""
    g.start_guid()
    g.connect_guid()
    g.wait("init", "activated", 20)


def since(t, origin):
    return None if t is None else round((t - origin) * 1000, 2)


def wait_report(g, timeout, **what):
    """The first record of the SOCKS stub with a report that has these values."""
    deadline = time.monotonic() + timeout
    while True:
        for r in g.stub_records():
            if r.get("report") and what.items() <= r["report"].items():
                return r
        if time.monotonic() > deadline:
            raise guest.RunFailed("no report %s within %d s" % (what, timeout))
        time.sleep(0.05)


def sound_servers(g):
    """[(pid, PSS in kB)] of the sound servers in the guest."""
    return [(p["pid"], p["Pss"]) for p in guest.memsample.pss(g.cg)[0] if comm(p["pid"]) == "pulseaudio"]


def comm(pid):
    try:
        with open("/proc/%d/comm" % pid) as f:
            return f.read().strip()
    except OSError:
        return None


def run_audio(a, out, image, cache):
    g = guest.Guest(os.path.join(a.image_dir, IMAGES[image]), out, page=AUDIO_PAGE, cold=cache == "cold")
    try:
        g.start()
        res = base_result(g, g.to_ready(sample=None))
        hand_out(g)
        g.type_url(urls(1)[0])
        wait_report(g, 20, what="load")
        time.sleep(2)
        res["servers_before"] = len(sound_servers(g))
        for n, name in ((1, "first"), (2, "second")):
            before, cpu = g.memory(), g.cpu_seconds()
            clicked = g.click(*MIDDLE)
            seen = {what: wait_report(g, 20, what=what, n=n) for what in ("click", "resumed", "sound")}
            time.sleep(1)
            during = g.memory()
            servers = sound_servers(g)
            seen["closed"] = wait_report(g, 20, what="closed", n=n)
            res[name] = {
                "mouseup_ms": g.facts.pop("mouseup_ms"),
                "click_to_page_ms": since(seen["click"]["t_mono"], clicked),
                "click_to_resumed_ms": since(seen["resumed"]["t_mono"], clicked),
                "click_to_sound_ms": since(seen["sound"]["t_mono"], clicked),
                "page_resumed_ms": seen["resumed"]["report"]["ms"],
                "state": seen["resumed"]["report"]["state"],
                "rate": seen["closed"]["report"]["rate"],
                "servers": len(servers),
                "server_pss_kb": sum(pss for _pid, pss in servers),
                "sum_change_kb": sum(during[k] - before[k] for k in ("pss_kb", "tmpfs_total_kb")),
                "cpu_seconds": round(g.cpu_seconds() - cpu, 3)}
            time.sleep(1)
        return res
    finally:
        g.stop()


def run_restart(a, out, image):
    g = guest.Guest(os.path.join(a.image_dir, IMAGES[image]), out)
    try:
        g.start()
        res = base_result(g, g.to_ready(sample=None))
        watch_log = os.path.join(out, "xwatch.log")
        hand_out(g)
        time.sleep(1)
        for point, pause in SETTINGS_CLICKS:
            g.click(*point)
            time.sleep(pause)
        if a.pictures:
            picture.save_png(g.shot("question"), os.path.join(out, "question.png"))
        with open(watch_log, "w") as f:
            g.spawn("xwatch", [os.path.join(guest.BIN, "xwatch"), "-d", g.display(), "-i", "20",
                               "-t", "60", "-w", "200", "-h", "100"], stdout=f)
        time.sleep(0.5)
        cpu0, old = g.cpu_seconds(), g.window
        clicked = g.click(*SETTINGS_CONFIRM)
        res["mouseup_ms"] = g.facts.pop("mouseup_ms")
        adopted = g.wait("session", "browser-restarted", 30)
        deadline, new = time.monotonic() + 30, None
        while not new:
            if time.monotonic() > deadline:
                raise guest.RunFailed("no painted window within 30 s of the restart")
            time.sleep(0.02)
            new = picture.new_window(guest.tbrun.parse_xwatch(watch_log), clicked, old)
        res["cpu_seconds_to_painted"] = round(g.cpu_seconds() - cpu0, 3)
        g.window = new["window"]
        shots = [g.shot("painted")]
        time.sleep(5)
        new = picture.new_window(guest.tbrun.parse_xwatch(watch_log), clicked, old)
        shots.append(g.shot("later"))
        res["picture"] = picture.describe(*shots)
        # The new window usually has the old one's number.
        shown = [m["t"] for m in g.guid_messages()
                 if m["msg"] == "WINDOW_DUMP" and m["window"] == g.window and m["t"] >= new["mapped"]]
        with open("/proc/%d/root%s/prefs.js" % (g.pid, PROFILE)) as f:
            res["level_is_safest"] = SAFEST in f.read()
        res.update({
            "click_to_old_window_gone_ms": since(new["old_gone"], clicked),
            "click_to_browser_restarted_ms": since(adopted["t"], clicked),
            "click_to_window_mapped_ms": since(new["mapped"], clicked),
            "click_to_window_dump_ms": since(shown[0] if shown else None, clicked),
            "click_to_painted_ms": since(new["painted"], clicked),
            "click_to_last_change_ms": since(new["last_change"], clicked)})
        # The new browser is one that works: a page, through the same qtb-socks.
        g.type_url(urls(1)[0])
        res["page_after"] = g.ask_xshot("wait %x 1300 900 %s 20000" % (g.window, PAGE_COLOR))[0] == "color"
        if a.pictures:
            picture.save_png(shots[1], os.path.join(out, "later.png"))
            picture.save_png(g.shot("page"), os.path.join(out, "page.png"))
        return res
    finally:
        g.stop()


def run_end(a, out, image, state):
    """state: "about:tor", "1 page", "5 tabs" or "during a sound"."""
    sound = state == "during a sound"
    pages = {"about:tor": 0, "5 tabs": 5}.get(state, 1)
    g = guest.Guest(os.path.join(a.image_dir, IMAGES[image]), out, page=AUDIO_PAGE if sound else None)
    try:
        g.start()
        res = base_result(g, g.to_ready(sample=None))
        hand_out(g)
        time.sleep(1)
        for i, url in enumerate(urls(pages) if pages else ()):
            g.type_url(url, new_tab=i > 0)
            time.sleep(2)
        if sound:
            g.click(*MIDDLE)
            wait_report(g, 20, what="sound", n=1)
        res["processes"] = len(g.procs_in())
        g.close_window()
        gone = g.wait_gone()
        time.sleep(0.3)         # the last lines of the console and of the daemon
        res["exit_status"] = g.nsrun.wait(10)
        msgs = g.guid_messages()
        closed = next(m["t"] for m in msgs if m["msg"] == "close-sent")
        hidden = [m["t"] for m in msgs if m["msg"] in ("UNMAP", "DESTROY") and m["window"] == g.window
                  and m["t"] >= closed]
        lines = {"%s %s" % (ln["who"], ln["what"]): ln for ln in reversed(g.lines)}
        off = lines["init poweroff"]
        res.update({
            "reason": off["f"].get("reason"),
            "close_to_window_gone_ms": since(hidden[0] if hidden else None, closed),
            "close_to_browser_exit_ms": since(lines["session browser-exit"]["t"], closed),
            "close_to_poweroff_ms": since(off["t"], closed),
            "close_to_end_ms": since(gone, closed)})
        return res
    finally:
        g.stop()


def run_disk(a, image):
    path = os.path.join(a.image_dir, IMAGES[image])
    guest.tbrun.evict([path])
    size, t = 0, time.monotonic()
    with open(path, "rb", buffering=0) as f:
        while True:
            n = len(f.read(1 << 20))
            if not n:
                break
            size += n
    seconds = time.monotonic() - t
    return {"image": image, "mib": round(size / (1 << 20), 1), "seconds": round(seconds, 3),
            "mib_per_s": round(size / (1 << 20) / seconds)}


def plan(series):
    if series == "start":
        return [(variant_name(*v), run_start, v)
                for v in itertools.product(("default", "lean"), ("warm", "cold"), (True, False))]
    if series == "rule":
        return [("warm", run_rule, ("warm", None)), ("cold", run_rule, ("cold", None)),
                *(("warm, as if CPU x" + f, run_rule, ("warm", ms)) for f, ms in FASTER.items())]
    if series == "hit":
        return [(p, run_hit, (p,)) for p in ("sigstop", "none", "freezer")]
    if series == "audio":
        return [("%s, %s" % v, run_audio, v) for v in itertools.product(("default", "lean"), ("warm", "cold"))]
    if series == "restart":
        return [(i, run_restart, (i,)) for i in IMAGES]
    if series == "end":
        return [("%s, %s" % v, run_end, v) for v in (
            ("default", "about:tor"), ("default", "1 page"), ("default", "5 tabs"),
            ("default", "during a sound"), ("lean", "about:tor"))]
    return [("default", run_memory, ("default", None)), ("lean", run_memory, ("lean", None)),
            ("default, 1 in advance", run_memory, ("default", {NUMBER_PREF: 1}))]


DEFAULT_RUNS = {"start": 9, "rule": 9, "hit": 9, "memory": 5, "audio": 9, "restart": 9, "end": 9, "disk": 5}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("series", choices=sorted(DEFAULT_RUNS))
    ap.add_argument("--runs", type=int, help="per variant; defaults: %s" % DEFAULT_RUNS)
    ap.add_argument("--only", metavar="TEXT", help="only the variants whose name contains TEXT")
    ap.add_argument("--image-dir", default=os.path.join(guest.BUILD, "img"))
    ap.add_argument("--results", default=os.path.join(guest.BUILD, "results"))
    ap.add_argument("--after", type=float, default=8.0, help="rule: seconds watched after ready")
    ap.add_argument("--pictures", action="store_true", help="keep PNG pictures (of the first run of a variant)")
    ap.add_argument("--seed", type=int, default=1, help="of the order of the variants within a round")
    a = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("measure.py must run as root")
    guest.pin_harness()
    runs = a.runs or DEFAULT_RUNS[a.series]
    where = os.path.join(a.results, a.series)
    if not a.only:
        shutil.rmtree(where, ignore_errors=True)
    os.makedirs(where, exist_ok=True)
    if a.series == "disk":
        rows = [run_disk(a, i) for _ in range(runs) for i in IMAGES]
        for i in IMAGES:
            speeds = [r["mib_per_s"] for r in rows if r["image"] == i]
            print("disk %s: %s MiB/s, median %d" % (i, speeds, statistics.median(speeds)))
        with open(os.path.join(where, "disk.json"), "w") as f:
            json.dump(rows, f, indent=1)
        return 0
    order = random.Random(a.seed)
    failed = 0
    want_pictures = a.pictures
    for n in range(1, runs + 1):
        round_ = [p for p in plan(a.series) if not a.only or a.only in p[0]]
        order.shuffle(round_)
        for name, function, args in round_:
            slug = "".join(c if c.isalnum() or c == "." else "-" for c in name).replace("--", "-")
            out = os.path.join(where, "logs", "%s-%d" % (slug, n))
            a.pictures = want_pictures and n == 1
            res = {"variant": name, "n": n, "utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
            try:
                res.update(function(a, out, *args))
                brief = res["milestones"]
                print("%s %s %d: window %.3f ready %.3f cpu %.2f" % (
                    a.series, name, n, brief["window-mapped"], brief["ready"],
                    res["facts"]["cpu_seconds_to_ready"]), flush=True)
            except (guest.RunFailed, subprocess.CalledProcessError, OSError) as e:
                failed += 1
                res["failed"] = str(e)
                print("%s %s %d: FAILED: %s" % (a.series, name, n, e), flush=True)
            with open(os.path.join(where, "%s-%d.json" % (slug, n)), "w") as f:
                json.dump(res, f, indent=1)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
