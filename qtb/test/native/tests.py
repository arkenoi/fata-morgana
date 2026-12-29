#!/usr/bin/env python3
"""
tests.py - tests of the harness's own judgement: is a window painted, when
does the quiescence rule fire, what does the stand-in GUI daemon answer, does
a change of this machine's sysctls go unnoticed.
Called by tests.sh. No root and no image needed. Standard library only.
"""
import json
import os
import re
import socket
import struct
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True      # no __pycache__ here or in guest/rootfs/tools, however this is started
import guest                        # noqa: E402
import picture                      # noqa: E402
import report                       # noqa: E402
import rule                         # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
W, H = 1400, 1000


def make_picture(directory, name, chrome, content, spots=0):
    """A window of `chrome` colours in the toolbars, `content` in the page."""
    rows = []
    for y in range(H):
        n = chrome if y < 100 else content
        rows.append(b"".join(struct.pack("<I", 0x101010 * (x * n // W) + (y < 100)) for x in range(W)))
    data = bytearray(b"".join(rows))
    for i in range(spots):          # pixels that differ, spread over the page
        at = ((200 + i // W) * W + i % W) * 4
        data[at] ^= 0xff
    path = os.path.join(directory, name)
    with open(path, "wb") as f:
        f.write(data)
    return path, 0.0, 0.0, W, H


def work(*spans, end=10.0, step=0.025, processes=()):
    """
    Samples of a browser that keeps one CPU busy during the spans (seconds)
    and is silent otherwise; processes: (time, number) from then on.
    """
    out, cpu, t = [], 0.0, 0.0
    while t <= end:
        n = 5
        for when, number in processes:
            n = number if t >= when else n
        out.append((round(t, 4), cpu, int(cpu / rule.TICK + 1e-6), n))
        cpu += step if any(a <= t < b for a, b in spans) else 0
        t += step
    return out


class Picture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.done = make_picture(self.tmp.name, "done", 40, 12)

    def tearDown(self):
        self.tmp.cleanup()

    def painted(self, *what, **kw):
        return picture.describe(make_picture(self.tmp.name, "shot", *what, **kw), self.done)["painted"]

    def test_finished(self):
        self.assertTrue(self.painted(40, 12))

    def test_blank(self):
        self.assertFalse(self.painted(1, 1))

    def test_blank_and_stays_blank(self):
        blank = make_picture(self.tmp.name, "blank", 1, 1)
        self.assertFalse(picture.describe(blank, blank)["painted"])

    def test_page_missing(self):
        self.assertFalse(self.painted(40, 1))

    def test_caret_blinks(self):
        self.assertTrue(self.painted(40, 12, spots=30))

    def test_a_line_of_text_missing(self):
        self.assertFalse(self.painted(40, 12, spots=3000))

    def test_png(self):
        dest = os.path.join(self.tmp.name, "x.png")
        picture.save_png(self.done, dest)
        with open(dest, "rb") as f:
            head = f.read(24)
        self.assertEqual(head[:8] + head[16:24], b"\x89PNG\r\n\x1a\n" + struct.pack(">II", W, H))


class NewWindow(unittest.TestCase):
    """The browser restarts itself: what of xwatch's log is the new window."""
    LOG = """1.000000 READY screen=1920x1080
2.000000 MAP win=0x100 geom=1400x1000+0+0 or=0
2.000000 MAINWIN win=0x100 geom=1400x1000+0+0
2.100000 SAMPLE chrome_colors=60 content_colors=9
4.500000 DESTROY win=0x1ff
5.010000 UNMAP win=0x100
5.020000 DESTROY win=0x100
6.000000 MAP win=0x100 geom=1400x1000+0+0 or=0
6.000000 MAINWIN win=0x100 geom=1400x1000+0+0
6.020000 SAMPLE chrome_colors=1 content_colors=1
6.100000 SAMPLE chrome_colors=60 content_colors=1
6.150000 SAMPLE chrome_colors=60 content_colors=9
6.200000 SAMPLE chrome_colors=61 content_colors=9
7.000000 UNMAP win=0x100
"""

    def look(self, lines=None):
        with tempfile.NamedTemporaryFile("w") as f:
            f.write("".join(self.LOG.splitlines(True)[:lines]))
            f.flush()
            return picture.new_window(guest.tbrun.parse_xwatch(f.name), 4.0, 0x100)

    def test_all(self):
        self.assertEqual(self.look(), {"window": 0x100, "mapped": 6.0, "old_gone": 5.01,
                                       "painted": 6.15, "last_change": 6.2})

    def test_not_before_the_page_is_drawn(self):
        self.assertIsNone(self.look(-3))

    def test_not_the_old_window(self):
        self.assertIsNone(self.look(7))


class Rule(unittest.TestCase):
    def test_never_busy(self):
        self.assertEqual(rule.fires(work(), 250, 5, 2), 0.5)

    def test_waits_for_the_end_of_work(self):
        self.assertEqual(rule.fires(work((0, 0.6)), 250, 5, 2), 1.25)

    def test_work_starts_again(self):
        s = work((0, 0.5), (0.9, 1.0))
        self.assertEqual(rule.fires(s, 250, 5, 2), 1.5)
        self.assertEqual(rule.fires(s, 250, 5, 1), 0.75)

    def test_a_gap_that_is_too_long(self):
        s = work((0, 0.5), (1.3, 1.4), processes=((1.325, 8),))
        self.assertLess(rule.fires(s, 250, 5, 2), 1.3)
        self.assertGreater(rule.fires(s, 250, 5, 4), 1.4)

    def test_one_tick_is_quiet_two_are_not(self):
        one = [(t / 40, 0.0, t // 10, 5) for t in range(400)]
        two = [(t / 40, 0.0, t // 5, 5) for t in range(400)]
        self.assertEqual(rule.fires(one, 250, 5, 2), 0.5)
        self.assertIsNone(rule.fires(two, 250, 5, 2))

    def test_a_sample_just_after_the_boundary_counts(self):
        # Work ends at 0.24; the counter is read at 0.235 and at 0.255.
        s = [(0.0, 0.0, 0, 5), (0.235, 0.0, 20, 5), (0.255, 0.0, 24, 5)]
        s += [(0.255 + k / 40, 0.0, 24, 5) for k in range(1, 40)]
        self.assertEqual(rule.fires(s, 250, 5, 2), 0.75)

    def test_samples_end_too_early(self):
        self.assertIsNone(rule.fires(work((0, 1.0), end=1.1), 250, 5, 2))

    def test_last_launch_and_gap(self):
        s = work((0, 0.5), (0.9, 1.0), (5.0, 5.05), processes=((0.2, 6), (0.95, 9)))
        begin, end = rule.launches(s)
        self.assertAlmostEqual(begin, 0.9, delta=0.06)
        self.assertAlmostEqual(end, 1.0, delta=0.06)
        self.assertAlmostEqual(rule.quiet_gap(s), 0.4, delta=0.07)

    def test_in_use_is_what_qtb_session_does(self):
        """The one thing here that depends on another component's source."""
        with open(os.path.join(guest.REPO, "guest", "init", "src", "qtb-session.c")) as f:
            constants = dict(re.findall(r"^#define (QUIET_\w+)\s+(\d+)$", f.read(), re.M))
        self.assertEqual(rule.IN_USE, tuple(int(constants[k]) for k in (
            "QUIET_INTERVAL_MS", "QUIET_PERCENT", "QUIET_INTERVALS")))
        self.assertIn(rule.IN_USE, rule.CANDIDATES)
        self.assertEqual(len(set(rule.CANDIDATES)), len(rule.CANDIDATES))

    def test_in_use_outlasts_the_known_gap(self):
        # quiet for 0.76 s, the longest gap recorded (README.md)
        s = work((0, 0.25), (1.01, 1.1), processes=((1.05, 8),))
        self.assertGreater(rule.fires(s, *rule.IN_USE), 1.1)
        self.assertLess(rule.fires(s, 250, 5, 2), 1.01)

    def test_last_paint(self):
        self.assertEqual(rule.last_paint([(0.0, 1, 1, "a"), (0.1, 9, 1, "a"), (0.2, 9, 9, "b"), (0.3, 9, 9, "b")]), 0.2)


class Sysctls(unittest.TestCase):
    """What Guest does about a guest that got at this machine's sysctls."""
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.real, guest.SYSCTL_DIR = guest.SYSCTL_DIR, self.tmp.name + "/"
        for name in guest.SYSCTLS:
            os.makedirs(os.path.dirname(guest.SYSCTL_DIR + name), exist_ok=True)
            self.write(name, "0\n")

    def tearDown(self):
        guest.SYSCTL_DIR = self.real
        self.tmp.cleanup()

    @staticmethod
    def write(name, text):
        with open(guest.SYSCTL_DIR + name, "w") as f:
            f.write(text)

    def test_nothing_changed(self):
        self.assertEqual(guest.restore_sysctls(guest.host_sysctls()), [])

    def test_changed_values_are_put_back(self):
        before = guest.host_sysctls()
        self.write("fs/protected_regular", "2\n")
        self.write("kernel/kptr_restrict", "2\n")
        self.assertEqual(guest.restore_sysctls(before), ["fs/protected_regular", "kernel/kptr_restrict"])
        self.assertEqual(guest.host_sysctls(), before)

    def test_the_names_are_those_qtb_init_sets(self):
        with open(os.path.join(guest.REPO, "guest", "init", "src", "qtb-init.c")) as f:
            self.assertEqual(sorted(re.findall(r'\{ SYSCTL_DIR "([a-z/_]+)", ', f.read())), sorted(guest.SYSCTLS))


class Parsing(unittest.TestCase):
    def test_line(self):
        ln = guest.parse_line("qtb 12.500000 session ready quiesced=1 ms_since_map=1504")
        self.assertEqual((ln["t"], ln["who"], ln["what"], ln["f"]),
                         (12.5, "session", "ready", {"quiesced": "1", "ms_since_map": "1504"}))

    def test_line_behind_output_without_a_line_end(self):
        ln = guest.parse_line("[GFX1-]: No GPUs detectedqtb 12.500000 session browser-restarted pid=77")
        self.assertEqual((ln["t"], ln["what"], ln["f"], ln["text"]),
                         (12.5, "browser-restarted", {"pid": "77"}, "qtb 12.500000 session browser-restarted pid=77"))

    def test_a_quoted_line_is_not_taken_for_the_quoting_one(self):
        ln = guest.parse_line("qtb 3.000000 init log name=x qtb 1.000000 session ready")
        self.assertEqual((ln["t"], ln["who"], ln["what"]), (3.0, "init", "log"))

    def test_other_output(self):
        self.assertIsNone(guest.parse_line("(II) Module fb: vendor=\"X.Org Foundation\""))

    def test_differences_are_taken_within_a_round(self):
        def run(n, t):
            return {"n": n, "milestones": {"ready": t}}
        d = report.differences({"lean/cold/warmer": [run(1, 2.0), run(2, 5.0), run(3, 9.0)],
                                "default/cold/warmer": [run(1, 1.9), run(2, 5.2)]}, "ready")
        self.assertEqual(list(d), ["lean instead of default"])
        s = d["lean instead of default"]["*/cold/warmer"]
        self.assertEqual((s["n"], s["later"], round(s["median"])), (2, 1, -50))

    def test_spread(self):
        s = report.spread([3, None, 1, 2], 1)
        self.assertEqual((s["n"], s["median"], s["text"]), (3, 2, "2.0 (1.0-3.0)"))
        self.assertEqual(report.spread([None], 1)["text"], "-")


    def test_steps(self):
        out, text = report.step_table({"a": [{"x_ms": 1, "rate": 0.123}, {"x_ms": 3, "rate": 0.129}]},
                                      (("x_ms", "one"), ("rate", "two")))
        self.assertEqual(out["a"]["x_ms"]["median"], 2)
        self.assertEqual(text.splitlines()[2:], ["| one | 2.0 (1.0-3.0) |", "| two | 0.13 (0.12-0.13) |"])

    def test_screen(self):
        """The size of the guest's screen can be set from outside."""
        for value, size in ((None, "(1920, 1080)"), ("1366x768", "(1366, 768)")):
            env = {k: v for k, v in os.environ.items() if k != "QTB_NATIVE_SCREEN"}
            if value:
                env["QTB_NATIVE_SCREEN"] = value
            out = subprocess.run([sys.executable, "-B", "-c", "import guest; print(guest.SCREEN)"],
                                 cwd=HERE, env=env, capture_output=True, text=True, check=True).stdout
            self.assertEqual(out.strip(), size)


class GuiDaemon(unittest.TestCase):
    def test_conversation(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "s")
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(path)
            listener.listen(1)
            listener.settimeout(10)
            p = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "guid_stub.py"), path, "1920", "1080"],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            p.stdin.write("go\n")
            p.stdin.flush()
            conn, _ = listener.accept()
            conn.settimeout(10)
            conn.sendall(struct.pack("<I", 0x00010009))
            answer = conn.recv(20, socket.MSG_WAITALL)
            self.assertEqual(struct.unpack("<IIIII", answer), (0x00010008, 1920, 1080, 24, 8100))
            conn.sendall(struct.pack("<III", 132, 77, 8) + struct.pack("<II", 0, 0))
            conn.sendall(struct.pack("<III", 147, 77, 20) + struct.pack("<IIIII", 0, 10, 20, 32, 5))
            self.assertEqual(struct.unpack("<III", conn.recv(12, socket.MSG_WAITALL)), (149, 77, 0))
            p.stdin.write("close 77\n")
            p.stdin.flush()
            self.assertEqual(struct.unpack("<III", conn.recv(12, socket.MSG_WAITALL)), (137, 77, 0))
            conn.close()
            listener.close()
            # With stdin still open, as a guest's end finds it.
            self.assertEqual(p.wait(10), 0)
            out, _ = p.communicate(timeout=10)
        messages = [json.loads(line) for line in out.splitlines()]
        self.assertEqual([m["msg"] for m in messages], ["connecting", "handshake", "MAP", "WINDOW_DUMP",
                                                         "close-sent", "end"])
        self.assertEqual((messages[3]["window"], messages[3]["w"], messages[3]["refs"]), (77, 10, 1))


if __name__ == "__main__":
    unittest.main()
