#!/usr/bin/env python3
"""
session-check.py - pointers and sound in the whole guest, seen from outside.

  session-check.py IMAGE OUTDIR      called by session-check.sh

Starts the image's own /sbin/init with the rig of test/native (namespaces of
this machine, no Xen; its README.md says what is replaced), hands the browser
out and looks at two things that only the whole guest can show:

  pointers  the mouse goes over boxes with every pointer shape of CSS
            (tools/ui-page.html).  For the shapes in the GUI agent's table
            the agent must tell the GUI daemon the right one.
  sound     no sound server when the browser is ready, nor when a page
            without sound has loaded; after a click on tools/audio-page.html
            one, as uid 1000, adopted by qtb-session, and a clock that keeps
            time.  When the browser is closed while the sound plays, the
            guest ends as it does without.

"ok" or "FAIL" and a description per check.  Root, standard library only.
"""
import os
import re
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.join(HERE, "..", "tools")
NATIVE = os.path.normpath(os.path.join(HERE, "..", "..", "..", "test", "native"))
sys.path.insert(0, NATIVE)
import guest       # noqa: E402  (test/native)
import guid_stub   # noqa: E402  (test/native)

# As served by the canned SOCKS stub; common.sh has the same address.
URL = os.environ.get("QTB_PROBE_URL", "")
# The boxes of tools/ui-page.html, nine in a row, and what the agent's table
# makes of them: CURSOR_X11 (256) + the glyph of X's cursor font.  None: the
# table lacks the name (or, for the animated two, X tells the agent none), and
# dom0 shows its default pointer.
SHAPES = (("default", None), ("none", None), ("context-menu", None), ("help", None), ("pointer", 316),
          ("progress", None), ("wait", None), ("cell", 346), ("crosshair", 286),
          ("text", 408), ("vertical-text", None), ("alias", None), ("copy", None), ("move", None),
          ("no-drop", None), ("not-allowed", None), ("grab", None), ("grabbing", 316),
          ("all-scroll", 308), ("col-resize", 364), ("row-resize", 372), ("n-resize", 394), ("e-resize", 352),
          ("s-resize", 272), ("w-resize", 326), ("ne-resize", 392), ("nw-resize", 390),
          ("se-resize", 270), ("sw-resize", 268), ("ew-resize", 364), ("ns-resize", 372))
passed = []


def check(what, good, detail=""):
    passed.append(bool(good))
    print("%s %s%s" % ("ok  " if good else "FAIL", what, "" if good or detail == "" else ": %s" % (detail,)),
          flush=True)


class Guest(guest.Guest):
    def start_guid(self):
        """As in the rig, but with this file's main_stub(), which also records the shape of a pointer."""
        self.guid_log = os.path.join(self.out, "guid.jsonl")
        with open(self.guid_log, "w") as log:
            self.guid = self.spawn(
                "guid", [sys.executable, "-B", os.path.abspath(__file__), "--stub",
                         os.path.join(self.shared, "vchan-6000.sock"), *map(str, guest.SCREEN)],
                stdin=subprocess.PIPE, stdout=log, text=True)

    def sound_servers(self):
        """[(uid, name of the parent)] of every sound server in the guest."""
        seen = {}
        for pid in self.procs_in():
            try:
                with open("/proc/%d/status" % pid) as f:
                    seen[pid] = dict(re.findall(r"^(Name|PPid|Uid):\t(\S+)", f.read(), re.M))
            except OSError:
                continue            # it has ended
        return [(int(p["Uid"]), seen.get(int(p["PPid"]), {}).get("Name"))
                for p in seen.values() if p["Name"] == "pulseaudio"]

    def quit(self):
        """Close the window as a window manager does; the exit status of the guest."""
        subprocess.run([os.environ["QTB_XCLOSE"], "-d", self.display(), str(self.window)], check=True)
        try:
            return self.nsrun.wait(20)
        except subprocess.TimeoutExpired:
            return "still running after 20 s"


def main_stub():
    details = guid_stub.details

    def with_cursor(msg, body):
        return {"cursor": struct.unpack_from("<I", body)[0]} if msg == "CURSOR" else details(msg, body)
    guid_stub.details = with_cursor
    del sys.argv[1]
    return guid_stub.main()


def handed_out(g):
    g.start()
    g.to_ready()
    check("no sound server when the browser is ready", not g.sound_servers(), g.sound_servers())
    g.start_guid()
    g.connect_guid()
    g.wait("init", "activated", 20)
    time.sleep(1)
    g.type_url(URL)
    time.sleep(6)


def check_pointers(g):
    handed_out(g)
    for i, (name, wanted) in enumerate(SHAPES):
        before = len(g.guid_messages())
        g.xdotool("mousemove", 50 + 100 * (i % 9), 110 + 40 * (i // 9))
        time.sleep(0.4)
        told = [m["cursor"] for m in g.guid_messages()[before:] if m["msg"] == "CURSOR"]
        if wanted is not None:
            check("pointer %s reaches the GUI daemon as %d" % (name, wanted), told[-1:] == [wanted], told)
    check("no sound server after a page without sound", not g.sound_servers(), g.sound_servers())


def check_sound(g):
    handed_out(g)
    g.xdotool("mousemove", 700, 600)
    g.xdotool("click", 1)
    time.sleep(13)
    said = [r["report"] for r in g.stub_records() if (r.get("report") or {}).get("stage") == "audio"]
    check("after a click the page's sound runs in real time",
          said and said[0]["state"] == "running" and abs(said[0]["rate"] - 1) < 0.03, said)
    check("one sound server, uid 1000, adopted by qtb-session",
          g.sound_servers() == [(1000, "qtb-session")], g.sound_servers())
    g.xdotool("click", 1)
    time.sleep(1)
    status = g.quit()
    time.sleep(0.3)                 # the console's last lines
    why = [ln["f"].get("reason") for ln in g.lines if (ln["who"], ln["what"]) == ("init", "poweroff")]
    # In a PID namespace reboot(RB_POWER_OFF) ends PID 1 by SIGINT.
    check("closing the browser while sound plays ends the guest", (status, why) == (130, ["session-exit"]),
          (status, why))


def main():
    if sys.argv[1:2] == ["--stub"]:
        return main_stub()
    if len(sys.argv) != 3 or not URL:
        sys.exit(__doc__)
    guest.pin_harness()
    for name, page, look in (("pointers", "ui-page.html", check_pointers), ("sound", "audio-page.html", check_sound)):
        out = os.path.join(sys.argv[2], name)
        os.makedirs(out)
        g = Guest(sys.argv[1], out, page=os.path.join(TOOLS, page))
        try:
            look(g)
        except (guest.RunFailed, subprocess.SubprocessError, OSError) as e:
            check("%s: runs to its end" % name, False, e)
        finally:
            g.stop()
    print("SUMMARY passed=%d failed=%d" % (sum(passed), len(passed) - sum(passed)))
    return 0 if all(passed) else 1


if __name__ == "__main__":
    sys.exit(main())
