#!/usr/bin/python3
"""qtb-bench end to end against the fake qubesd, with a real X server.

Xvfb stands in for dom0's X server and fake_guid.py for the guest and its GUI
daemon, so the window detection (CreateNotify, _QUBES_VMNAME, MapNotify,
content sampling) runs for real. What is not real: qubesd, the guest, the
window manager (Xvfb has none) and all durations, which are the delays
configured here. The tests are skipped without Xvfb or python-xlib.
"""

import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from helpers import (  # pylint: disable=wrong-import-position
    BENCH, HERE, FakeQubesd, take_signals_as_a_terminal_would,
)

HAVE_X = bool(shutil.which("Xvfb")) and importlib.util.find_spec("Xlib") is not None
BLANK = 0.25
BOOT = 0.3
REFILL = 0.3
setUpModule = take_signals_as_a_terminal_would


@unittest.skipUnless(HAVE_X, "needs Xvfb and python-xlib")
class BenchTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-bench-test-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.console = os.path.join(self.tmp, "console")
        os.makedirs(self.console)
        read_fd, write_fd = os.pipe()
        self.xvfb = subprocess.Popen(  # pylint: disable=consider-using-with
            ["Xvfb", "-displayfd", str(write_fd), "-screen", "0", "1280x800x24", "-nolisten", "tcp"],
            pass_fds=(write_fd,),
            stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop_xvfb)
        os.close(write_fd)
        with os.fdopen(read_fd) as reader:
            self.display = ":" + reader.readline().strip()
        self.env = dict(os.environ, DISPLAY=self.display)
        self.env.pop("XAUTHORITY", None)
        os.environ["DISPLAY"] = self.display  # inherited by the fake daemon's hook
        self.addCleanup(os.environ.pop, "DISPLAY", None)
        self.daemon = FakeQubesd(self.tmp, self.daemon_config())
        self.addCleanup(self.daemon.stop)

    def daemon_config(self, *guid_options):
        return {
            "pool": 1,
            "max": 1,
            "refill_delay": REFILL,
            "boot_delay": BOOT,
            "on_use": [
                sys.executable, os.path.join(HERE, "fake_guid.py"),
                "--console-dir", self.console, "--blank", str(BLANK), "--lifetime", "3",
                *guid_options,
            ],
        }

    def stop_xvfb(self):
        self.xvfb.terminate()
        self.xvfb.wait()

    def bench(self, *args):
        out = os.path.join(self.tmp, "out-" + args[0])
        result = subprocess.run(
            [
                BENCH, *args, "--settle", "0.1", "--no-journal", "--timeout", "20",
                "--out", out, "--socket", self.daemon.socket, "--console-dir", self.console,
            ],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        data = None
        if os.path.exists(os.path.join(out, "results.json")):
            with open(os.path.join(out, "results.json"), encoding="utf-8") as handle:
                data = json.load(handle)
        return result, data

    def test_hit(self):
        # The boot of the first preload, written before the launch.
        with open(os.path.join(self.console, "guest-disp1000.log"), "w", encoding="ascii") as log:
            log.write("[2026-01-01 00:00:00] qtb 0.412345 init start\n")
            log.write("[2026-01-01 00:00:03] qtb 3.100000 session ready\n")
            log.write("[2026-01-01 00:00:03] some kernel message\n")
        result, data = self.bench("hit", "-n", "2")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(data["window_method"], "python-xlib")
        self.assertEqual(len(data["runs"]), 2)
        self.assertEqual([run["name"] for run in data["runs"]], ["disp1000", "disp1001"])
        for run, values in zip(data["runs"], data["metrics"]):
            self.assertIn("launch pool result=hit", "\n".join(run["launcher"]))
            mapped = values["click -> window mapped"]
            content = values["click -> window content"]
            stable = values["click -> window stable"]
            self.assertLessEqual(values["click -> window created"], mapped)
            # Painted BLANK seconds after mapping; nothing changes afterwards.
            self.assertGreater(content - mapped, BLANK - 0.1)
            self.assertLess(content - mapped, BLANK + 0.4)
            self.assertLess(abs(stable - content), 0.1)
            self.assertLess(values["qubesd: CreateDisposable"], 0.2)
            self.assertIn("click -> guest init activated (arrival in dom0)", values)
            self.assertGreater(values["click -> pool ready again"], REFILL + BOOT - 0.05)
            self.assertEqual(run["window"]["size"], [800, 600])
        self.assertEqual(
            [(line["component"], line["event"]) for line in data["runs"][0]["boot_history"]],
            [("init", "start"), ("session", "ready")],
        )
        self.assertEqual(
            [line["event"] for line in data["runs"][0]["guest"]], ["activated"]
        )
        self.assertIn("click -> window mapped", result.stdout)
        self.assertIn("pool result per run: hit hit", result.stdout)
        self.assertNotIn("WARNING", result.stdout)
        # Each used disposable was killed afterwards.
        kills = [r["dest"] for r in self.daemon.requests() if r["method"] == "admin.vm.Kill"]
        self.assertEqual(kills, ["disp1000", "disp1001"])

    def test_events_that_belong_to_no_window_are_ignored(self):
        # MappingNotify reaches every X client and names no window.
        self.daemon.stop()
        self.daemon = FakeQubesd(self.tmp, self.daemon_config("--remap-keyboard"))
        self.addCleanup(self.daemon.stop)
        result, data = self.bench("hit", "-n", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("click -> window content", data["metrics"][0])

    def test_cold_empties_and_restores_the_pool(self):
        result, data = self.bench("cold", "-n", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        sets = [
            r["payload"]
            for r in self.daemon.requests()
            if r["method"] == "admin.vm.feature.Set" and r["arg"] == "preload-dispvm-max"
        ]
        self.assertEqual(sets, ["0", "1"])
        values = data["metrics"][0]
        self.assertIn("launch pool result=miss", "\n".join(data["runs"][0]["launcher"]))
        self.assertGreater(values["qubesd: Start"], BOOT - 0.05)
        self.assertGreater(values["click -> window mapped"], BOOT - 0.05)
        events = [line["event"] for line in data["runs"][0]["guest"]]
        self.assertEqual(events[0], "start")
        self.assertEqual(events[-1], "activated")
        self.assertEqual(len(events), 9)
        self.assertNotIn("click -> pool ready again", values)
        self.assertIn("pool result per run: miss", result.stdout)

    def test_cold_waits_until_the_discarded_preload_is_gone(self):
        cleanup = 0.8
        self.daemon.stop()
        self.daemon = FakeQubesd(
            self.tmp, dict(self.daemon_config(), cleanup_delay=cleanup)
        )
        self.addCleanup(self.daemon.stop)
        result, _ = self.bench("cold", "-n", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = self.daemon.requests()
        emptied = next(
            r["t"] for r in requests
            if r["method"] == "admin.vm.feature.Set" and r["payload"] == "0"
        )
        launched = next(
            r["t"] for r in requests if r["method"] == "admin.vm.CreateDisposable"
        )
        self.assertGreater(launched - emptied, cleanup)

    def test_interrupt_restores_the_pool(self):
        def pool_sizes():
            return [
                r["payload"]
                for r in self.daemon.requests()
                if r["method"] == "admin.vm.feature.Set" and r["arg"] == "preload-dispvm-max"
            ]

        process = subprocess.Popen(  # pylint: disable=consider-using-with
            [
                BENCH, "cold", "-n", "3", "--settle", "30", "--no-journal",
                "--out", os.path.join(self.tmp, "out-interrupted"),
                "--socket", self.daemon.socket, "--console-dir", self.console,
            ],
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.monotonic() + 10
        while pool_sizes() != ["0"] and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(pool_sizes(), ["0"])
        process.send_signal(signal.SIGINT)
        self.assertEqual(process.wait(timeout=10), 1)
        self.assertEqual(pool_sizes(), ["0", "1"])

    def test_refill(self):
        result, data = self.bench("refill", "-n", "1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        refill = data["metrics"][0]["click -> pool ready again"]
        self.assertGreater(refill, REFILL + BOOT - 0.05)
        self.assertLess(refill, REFILL + BOOT + 1.0)

    def test_xdotool_fallback(self):
        if not shutil.which("xdotool"):
            self.skipTest("xdotool is not installed")
        result, data = self.bench("hit", "-n", "1", "--window-method", "xdotool")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(data["window_method"], "xdotool polling")
        values = data["metrics"][0]
        self.assertIn("click -> window mapped", values)
        self.assertNotIn("click -> window content", values)

    def test_without_any_window_method(self):
        result, data = self.bench("hit", "-n", "1", "--window-method", "none")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("click -> window mapped", data["metrics"][0])
        self.assertIn("qubesd: CreateDisposable", data["metrics"][0])

    def test_status_of_an_empty_pool_says_how_to_fill_it(self):
        self.daemon.stop()
        # A pool that lost its members: the size is set and nothing is there.
        config = dict(self.daemon_config(), pool=0)
        config["max"] = 2
        config["features"] = {"qtb-image-browser": "16.0.4", "qtb-image-date": "2026-12-07"}
        self.daemon = FakeQubesd(self.tmp, config)
        self.addCleanup(self.daemon.stop)
        result, _ = self.bench("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Tor Browser 16.0.4, built on 2026-12-07", result.stdout)
        self.assertIn("ready for a hit:     no", result.stdout)
        commands = [line.split()[1:] for line in result.stdout.splitlines() if line.startswith("    ")]
        self.assertEqual(
            commands,
            [["qtb-dvm", "preload-dispvm-max", "0"], ["qtb-dvm", "preload-dispvm-max", "2"]],
        )

    def test_status(self):
        result, _ = self.bench("status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("preload-dispvm-max:  1", result.stdout)
        self.assertIn("preloaded:           disp1000 Paused", result.stdout)
        self.assertIn("ready for a hit:     yes", result.stdout)
        self.assertNotIn("The pool is empty", result.stdout)

    def test_failing_launcher_is_reported(self):
        self.daemon.stop()
        self.daemon = FakeQubesd(
            self.tmp,
            {
                "pool": 1,
                "max": 1,
                "faults": {
                    "admin.vm.CreateDisposable": {"error": ["QubesMemoryError", "no memory"]}
                },
            },
        )
        self.addCleanup(self.daemon.stop)
        result, data = self.bench("hit", "-n", "1")
        self.assertEqual(result.returncode, 1)
        self.assertIn("WARNING: failed or timed-out runs: [1]", result.stdout)
        self.assertEqual(data["runs"][0]["launcher_exit"], 1)


class HostileGuest(unittest.TestCase):
    """Text that a disposable can write or choose must not act on the
    terminal the tool runs in."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-bench-test-")
        self.addCleanup(shutil.rmtree, self.tmp)
        loader = importlib.machinery.SourceFileLoader("qtb_bench", BENCH)
        spec = importlib.util.spec_from_loader("qtb_bench", loader)
        self.module = importlib.util.module_from_spec(spec)
        sys.dont_write_bytecode = True  # no __pycache__ beside the scripts
        loader.exec_module(self.module)

    def test_console_lines_with_escape_sequences_are_no_milestones(self):
        path = os.path.join(self.tmp, "guest-disp1.log")
        with open(path, "wb") as console:
            console.write(b"qtb 1.000000 init start\r\n")
            console.write(b"qtb 2.000000 init \x1b]0;title\x07\n")
            console.write(b"qtb 3.000000 \x1b[2J start\n")
            console.write("qtb 4.000000 init a\u202eb\n".encode())
            console.write(b"[ 5.1] qtb 5.000000 session browser-exec pid=7 x=\x1b[1m\n")
            size = console.tell()
        tail = self.module.LogTail(path, 0)
        self.addCleanup(tail.close)
        expected = [("init", "start"), ("session", "browser-exec")]
        for lines in (tail.poll(), self.module.history(path, size)):
            self.assertEqual([(line["component"], line["event"]) for line in lines], expected)

    def test_messages_with_escape_sequences_are_shown_as_text(self):
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            self.module.Bench.log("could not kill disp1: \x1b[2J\nqtb-bench: run 1: hit")
        self.assertEqual(
            errors.getvalue(),
            "qtb-bench: could not kill disp1: ?[2J?qtb-bench: run 1: hit\n",
        )


if __name__ == "__main__":
    unittest.main()
