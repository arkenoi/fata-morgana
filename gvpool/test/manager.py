#!/usr/bin/env python3
"""Tests dom0/gvpool-manager with the real qubesadmin
library against a simulated qubesd (fake_qubesd.py).

PYTHONPATH must lead to qubesadmin (qubes-core-admin-client), xcffib, Xlib.
"""
import asyncio
import contextlib
import datetime
import importlib.machinery
import importlib.util
import os
import pathlib
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest

import qubesadmin
import qubesadmin.config

from fake_qubesd import Qubesd

DOM0 = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dom0")
loader = importlib.machinery.SourceFileLoader("gvpool_manager", os.path.join(DOM0, "gvpool-manager"))
sys.dont_write_bytecode = True
gm = importlib.util.module_from_spec(importlib.util.spec_from_loader("gvpool_manager", loader))
loader.exec_module(gm)


class Qmemman(socketserver.UnixStreamServer):
    """Speaks the protocol of Qubes' qmemman; `free`: MiB for other qubes."""

    class Handler(socketserver.BaseRequestHandler):
        def handle(self):
            request = self.request.recv(1024).decode().strip()
            self.server.requests.append(request)
            self.server.busy = True
            if ":" in request:
                xid, size = map(int, request.split(":"))
                # like the real one: says OK and does nothing for a tenth
                if round(self.server.set.get(xid, 1036) / (size >> 20), 2) > 1.1:
                    self.server.set[xid] = size >> 20
                ok = True
            else:
                ok = int(request) >> 20 <= self.server.free
            self.request.sendall(b"OK\n" if ok else b"FAIL\n")
            self.request.recv(1)
            self.server.busy = False

    def __init__(self, path):
        super().__init__(path, self.Handler)
        self.requests, self.set, self.free, self.busy = [], {}, 100000, False
        threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()


class ManagerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = self.dir.name
        self.calls, self.errors = [], []
        qubesadmin.config.QUBESD_SOCKET = f"{d}/qubesd.sock"
        qubesadmin.config.QUBESD_RECONNECT_DELAY = 0.2
        self.qubesd = Qubesd(f"{d}/qubesd.sock", self.calls)
        self.qubesd.add("gvp-backend", klass="DispVM", gui="")
        self.qubesd.vms["gvp-backend"]["props"].update(memory="1036", maxmem="4220")
        self.qubesd.vms["gvp-backend"]["features"].update(
            {"vm-config.gvp-sessions": "3", "vm-config.gvp-session-mib": "1200", "vm-config.gvp-waiting-mib": "400", "vm-config.gvp-pool": "1"})
        self.qmemman = Qmemman(f"{d}/qmemman.sock")
        gm.QMEMMAN, gm.SHRINK_DELAY, gm.MEMORY_RETRY = f"{d}/qmemman.sock", 0.1, 0.3
        # "xl mem-set XID SIZEm" while qmemman is held, and "xl list XID"
        self.real_root, gm.root = gm.root, self.root
        self.static_max = 1036
        self.told = []
        self.qubesd.add("work", klass="AppVM")
        self.qubesd.serve()
        self.monitors = ["1920 1080 0 0 340 190\n", "1280 1024 1920 0 300 240\n"]
        self.dpi = 96
        self.short_life, gm.SHORT_LIFE = gm.SHORT_LIFE, 0
        self.manager_task = None

    async def asyncTearDown(self):
        await self.stop_manager()
        self.qubesd.stop_serving()
        gm.root = self.real_root
        self.qmemman.shutdown()
        self.qmemman.server_close()
        gm.SHORT_LIFE = self.short_life
        self.dir.cleanup()

    def screens(self):
        if isinstance(self.monitors, Exception):
            raise self.monitors
        return self.monitors

    def start_manager(self):
        app = qubesadmin.app.QubesLocal()
        self.manager = gm.Manager(app, monitors=self.screens, dpi=lambda: self.dpi)
        self.manager.memory.tell = self.told.append
        self.manager_task = asyncio.ensure_future(self.manager.run())

    async def stop_manager(self):
        if self.manager_task:
            self.manager_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self.manager_task
            self.manager_task = None

    async def until(self, what, timeout=5):
        end = time.monotonic() + timeout
        while not what():
            if self.manager_task.done():
                self.manager_task.result()
            self.assertLess(time.monotonic(), end, "waited in vain")
            await asyncio.sleep(0.01)

    def state(self):
        return self.qubesd.vms["gvp-backend"]["state"]

    def starts(self):
        return [dest for method, _, dest in self.calls if method == "admin.vm.Start"]

    async def runs(self, starts):
        await self.until(lambda: self.state() == "Running" and len(self.starts()) >= starts)
        self.assertEqual(self.starts(), ["gvp-backend"] * starts)

    async def test_told_the_screen_before_the_start(self):
        self.start_manager()
        await self.runs(1)
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "3200x1080")
        names = [m for m, _, d in self.calls if d == "gvp-backend"]
        self.assertLess(names.index("admin.vm.feature.Set"), names.index("admin.vm.Start"))

    async def test_starts_again_with_the_new_screen(self):
        self.start_manager()
        await self.runs(1)
        self.monitors = ["2560 1440 0 0 0 0\n"]
        self.qubesd.stop("gvp-backend")
        await self.runs(2)
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "2560x1440")

    async def test_starts_when_the_screen_is_not_known(self):
        features = self.qubesd.vms["gvp-backend"]["features"]
        self.monitors, self.dpi = FileNotFoundError("xrandr"), 0
        self.start_manager()
        await self.runs(1)
        self.assertEqual((features["vm-config.gvp-screen"], features["vm-config.gvp-dpi"]), ("1920x1080", "96"))
        # as large as before, when it was known once
        self.monitors, self.dpi = ["2560 1600 0 0\n"], 168
        self.qubesd.stop("gvp-backend")
        await self.runs(2)
        self.monitors = []
        self.qubesd.stop("gvp-backend")
        await self.runs(3)
        self.assertEqual((features["vm-config.gvp-screen"], features["vm-config.gvp-dpi"]), ("2560x1600", "168"))

    async def test_no_larger_than_a_proxy_can_hold(self):
        self.qubesd.add("fata-morgana", klass="AppVM")
        self.qubesd.vms["fata-morgana"]["props"]["memory"] = "64"
        self.monitors, self.dpi = ["3840 2160 0 0\n"], 1000
        self.start_manager()
        await self.runs(1)
        features = self.qubesd.vms["gvp-backend"]["features"]
        w, h = map(int, features["vm-config.gvp-screen"].split("x"))
        self.assertTrue(1920 <= w < 1940 and 1080 <= h < 1092, (w, h))
        self.assertEqual(features["vm-config.gvp-dpi"], "288")
        self.qubesd.vms["fata-morgana"]["props"]["memory"] = "128"
        self.qubesd.stop("gvp-backend")
        await self.runs(2)
        self.assertEqual(features["vm-config.gvp-screen"], "3840x2160")

    async def test_failing_start_is_not_repeated_in_a_loop(self):
        self.qubesd.fail_start = {"gvp-backend"}
        t = time.monotonic()
        self.start_manager()
        await self.until(lambda: len(self.starts()) == 2)
        self.assertGreater(time.monotonic() - t, 0.9)
        self.qubesd.fail_start = set()
        await self.runs(3)

    async def test_leaves_alone_what_runs(self):
        self.qubesd.run(self.qubesd.start("gvp-backend"))
        self.start_manager()
        await self.until(lambda: self.qubesd.listeners)
        await asyncio.sleep(0.2)
        self.assertEqual(self.starts(), [])
        self.qubesd.stop("gvp-backend")
        await self.runs(1)

    async def test_qubesd_restart(self):
        self.start_manager()
        await self.runs(1)
        self.qubesd.stop_serving()
        self.qubesd.vms["gvp-backend"].update(state="Halted", xid=-1)      # nobody hears of it
        self.qubesd.serve()
        await self.runs(2)

    def root(self, program, *args):
        if program == "xenstore-write":
            self.static_max = int(args[1]) >> 10
            return ""
        command, xid, *size = args
        if command == "mem-set":
            mib = int(size[0].rstrip("m"))
            self.assertTrue(self.qmemman.busy)
            self.assertLessEqual(mib, self.static_max)
            self.qmemman.set[int(xid)] = mib
        return f"Name ID Mem VCPUs\ngvp-backend {xid} {self.now()} 4\n"

    def now(self):
        return self.qmemman.set.get(self.qubesd.vms["gvp-backend"]["xid"], 1036)

    async def size(self, mib):
        await self.until(lambda: self.now() == mib)

    def window(self, name, preload=False):
        self.qubesd.add(name, klass="DispVM")
        self.qubesd.vms[name]["props"]["template"] = "fata-morgana"
        self.qubesd.vms[name]["preload"] = preload
        self.qubesd.run(self.qubesd.start(name))

    async def test_memory_follows_the_windows(self):
        idle, one, two, three = 1036, 2236, 3436, 4220
        self.start_manager()
        await self.runs(1)
        await self.size(idle)
        self.window("disp1", preload=True)          # Qubes starts it in advance
        await asyncio.sleep(0.3)
        await self.size(idle)
        self.qubesd.vms["disp1"]["preload"] = False
        self.qubesd.event("disp1", "property-reset:is_preload", name="is_preload")
        await self.size(one)
        self.assertEqual(self.qmemman.requests[-1], str(1200 << 20))     # first the room
        self.window("disp2")
        await self.size(two)
        self.window("disp3")
        await self.size(three)
        self.window("disp4")                        # is told that all are in use
        await asyncio.sleep(0.3)
        await self.size(three)
        self.qubesd.stop("disp4", "disp3", "disp2")
        await self.size(one)
        self.qubesd.stop("disp1")
        await self.size(idle)
        self.qubesd.stop("gvp-backend")             # starts small again
        await self.runs(2)
        await self.size(idle)
        self.assertEqual(self.told, [])

    async def test_no_size_for_a_stopped_backend(self):
        """Qubes says -1 then, which xl takes for an option."""
        self.start_manager()
        await self.runs(1)
        await self.size(1036)
        backend, asked = self.qubesd.vms["gvp-backend"], []
        gm.root = lambda *args: asked.append(args) or self.root(*args)
        xid, backend["xid"] = backend["xid"], -1    # before anybody hears of it
        self.window("disp1")
        await asyncio.sleep(0.3)
        self.assertEqual(asked, [])
        backend["xid"] = xid
        self.window("disp2")
        await self.size(3436)

    async def test_restarted_beside_open_windows(self):
        """The backend is as large as an earlier manager has left it."""
        self.qubesd.run(self.qubesd.start("gvp-backend"))
        self.window("disp1")
        self.window("disp2")
        xid = self.qubesd.vms["gvp-backend"]["xid"]
        self.start_manager()                        # it begins with the next await
        idle, one, two = map(self.manager.memory.wanted, range(3))
        self.qmemman.set[xid] = two - 3             # xl's figure is not exact
        await self.until(lambda: self.qubesd.listeners)
        await asyncio.sleep(0.5)
        self.assertEqual(self.qmemman.requests, [])
        self.qubesd.stop("disp2")
        await self.size(one)
        await self.stop_manager()
        self.qubesd.stop("disp1")                   # nobody hears of it
        self.start_manager()
        await self.size(idle)
        self.assertEqual(self.qmemman.requests, [f"{xid}:{one << 20}", f"{xid}:{idle << 20}"])
        self.assertEqual(self.told, [])

    async def test_qmemman_leaves_out_a_small_step(self):
        """The backend stays as large as it was, and that is seen."""
        backend = self.qubesd.vms["gvp-backend"]
        backend["props"].update(memory="1180", maxmem="9164")
        backend["features"]["vm-config.gvp-sessions"] = "7"
        self.start_manager()
        await self.runs(1)
        for n in range(1, 8):
            self.window(f"disp{n}")
        await self.size(9164)
        six = self.manager.memory.wanted(6)
        self.qubesd.stop("disp7")
        await self.until(lambda: self.qmemman.requests[-1] == f"{backend['xid']}:{six << 20}")
        await asyncio.sleep(0.3)
        self.assertEqual(self.now(), 9164)
        self.qmemman.free = 0
        asked = len(self.qmemman.requests)
        self.window("disp8")                        # there is room for it already
        await asyncio.sleep(0.5)
        self.assertEqual(self.qmemman.requests[asked:], [])
        self.assertEqual(self.told, [])
        self.qubesd.stop("disp8", "disp6")          # two fewer are a larger step
        await self.size(self.manager.memory.wanted(5))

    async def test_too_little_memory(self):
        self.start_manager()
        await self.runs(1)
        await self.size(1036)
        self.qmemman.free = 1000                    # enough for a browser, not for the next one
        self.window("disp1")
        await self.size(1836)
        self.assertEqual(self.told, [])
        self.qmemman.free = 0
        self.window("disp2")
        await self.until(lambda: self.told)
        self.assertEqual(len(self.told), 1)
        await self.size(1836)
        self.qmemman.free = 3000                    # tried again without an event
        await self.size(3436)

    async def test_without_sudo(self):
        def refused(*_args):
            raise gm.subprocess.CalledProcessError(1, "sudo")
        gm.root = refused
        self.start_manager()
        await self.runs(1)
        self.window("disp1")
        await asyncio.sleep(0.3)
        self.assertEqual(self.qmemman.requests, [])

    async def test_without_qmemman(self):
        gm.QMEMMAN += ".gone"
        self.start_manager()
        await self.runs(1)
        self.window("disp1")
        await asyncio.sleep(0.3)
        self.assertEqual(self.qmemman.set, {})
        self.qubesd.stop("gvp-backend")
        await self.runs(2)

    def test_merge_guards(self):
        a, b, c, d = "ABCD"
        days = lambda: 100
        kept = gm.merge_guards({}, [a], 1000, days)
        self.assertEqual(kept, {a: [1100, 1000]})
        kept = gm.merge_guards(kept, [b, a], 1003, days)
        self.assertEqual(kept, {a: [1100, 1003], b: [1103, 1003]})
        self.assertEqual(list(kept), [a, b])                            # the first one stays the first
        kept = gm.merge_guards(kept, [c, a], 1004, days)
        # a fourth only in place of one that has not been used for a week, the last of those
        self.assertEqual(gm.merge_guards(kept, [d, a, b], 1005, days).keys(), {a, b, c})
        self.assertEqual(list(gm.merge_guards(kept, [d], 1012, days)), [a, b, d])
        # over, but still in use: remembered, and not taken for a new one
        over = gm.merge_guards(kept, [a], 1100, days)
        self.assertEqual(over[a], [1100, 1100])
        self.assertNotIn(a, gm.merge_guards(over, [b], 1101, days))
        self.assertEqual(gm.options_with("--uplink-tx-gso=on --guards=X", ["Y", "Z"]), "--uplink-tx-gso=on --guards=Y,Z")
        self.assertEqual(gm.options_with("--guards=X", []), "")

    async def test_guards(self):
        a, b, c = (x * 40 for x in "ABC")
        ready = lambda *g: f"ready guard={g[0]} circuits=3 consensus-valid-until=1 paths=100% guards={','.join(g)} clients=2"
        said, today = {}, [740000]
        # Liteqube makes this one as a StandaloneVM
        self.qubesd.add("core-tor-u", klass="StandaloneVM", state="Running", gvpool_guards="")
        self.qubesd.add("gvp-tor", klass="AppVM", gvpool_guards="")
        self.qubesd.add("other-tor", klass="AppVM", state="Running")
        for n in "12":
            self.qubesd.add(f"disp{n}", klass="DispVM", state="Running")
            self.qubesd.vms[f"disp{n}"]["props"]["template"] = "gvp-tor"
        app = qubesadmin.app.QubesLocal()
        guards = gm.Guards(app, gm.Memory(app, None).get, status=lambda q: said.get(q, ""), today=lambda: today[0])
        update = lambda: asyncio.get_running_loop().run_in_executor(None, guards.update)
        qubes = "core-tor-u", "gvp-tor", "other-tor"
        options = lambda: [self.qubesd.vms[q]["props"]["kernelopts"] for q in qubes]
        for q in qubes:
            self.qubesd.vms[q]["props"]["kernelopts"] = ""
        said.update({"core-tor-u": "NOT READY (x) " + ready(a)[6:], "other-tor": ready(a)})
        await update()
        self.assertEqual(options(), ["", "", ""])
        said.update({"core-tor-u": ready(a), "disp1": ready(b), "disp2": ready(b, c)})
        await update()
        self.assertEqual(options(), [f"--guards={a}", f"--guards={b},{c}", ""])
        self.assertRegex(self.qubesd.vms["gvp-tor"]["features"]["gvpool-guards"], rf"^{b}:740\d\d\d:740000 {c}:740\d\d\d:740000$")
        done = len(self.calls)
        await update()
        self.assertFalse([m for m, *_ in self.calls[done:] if m.endswith(".Set")])
        # a guard for four months at most, though the tor qube runs on
        today[0] += 121
        await update()
        self.assertEqual(options()[0], "")
        # one that the user names is the only one
        self.qubesd.vms["core-tor-u"]["props"]["kernelopts"] = f"--guard={c}"
        said["core-tor-u"] = ready(b)
        await update()
        self.assertEqual(options()[0], f"--guard={c}")
        # nothing but the exact form is taken from the tor qube
        for text in ready(a).replace("guards=", "guards=--x,"), ready(a.lower()), "ready guards=" + a, "":
            self.assertIsNone(gm.Guards.ANSWER.match(text), text)

    def test_age(self):
        self.assertEqual(gm.verdict(1000, 1000), (True, None))
        self.assertEqual(gm.verdict(1034, 1000), (True, None))
        self.assertEqual(gm.verdict(1035, 1000), (True, 35))
        self.assertEqual(gm.verdict(1070, 1000), (False, 0))
        # an urgent one is waiting since day 1010
        self.assertEqual(gm.verdict(1010, 1000, 1010), (True, 3))
        self.assertEqual(gm.verdict(1013, 1000, 1010), (False, 0))
        self.assertEqual(gm.verdict(1013, 1000, 1010, 1020), (True, 7))
        self.assertEqual(gm.verdict(1100, 1000, None, 1100), (False, 0))

    async def test_an_old_release_is_not_started(self):
        features = self.qubesd.vms["gvp-backend"]["features"]
        features["gvpool-release"] = "2026010112 16.0.4 2026-01-01"
        today, newer = [datetime.date(2026, 1, 20).toordinal()], [""]
        app = qubesadmin.app.QubesLocal()
        said = []
        windows = [1]
        age = gm.Age(app.domains["gvp-backend"], lambda: windows[0], tell=said.append, newer=lambda: newer[0], today=lambda: today[0])
        update = lambda: asyncio.get_running_loop().run_in_executor(None, age.update)
        self.assertTrue(await update())
        self.assertEqual(said, [])
        newer[0] = "2026012012 16.0.5 0\n"
        self.assertTrue(await update())
        self.assertTrue(await update())
        self.assertEqual(len(said), 1)                      # once a day
        self.assertIn("16.0.5 is ready", said[0])
        today[0], newer[0] = datetime.date(2026, 2, 10).toordinal(), ""
        self.assertTrue(await update())
        self.assertIn("40 days old", said[1])
        self.assertNotIn("prohibit-start", features)
        newer[0] = "2026021012 16.0.6 1\n"
        self.assertTrue(await update())
        self.assertEqual(features["gvpool-urgent"], "2026-02-10")
        today[0] += 3
        self.assertFalse(await update())
        self.assertIn("too old", features["prohibit-start"])
        self.assertIn("does not start any more", said[2])
        # a browser that is open stays; the one that waits does not come back
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.until(lambda: "admin.vm.List" in [m for m, *_ in self.calls])
        await asyncio.sleep(0.5)
        self.assertEqual((self.state(), self.starts()), ("Halted", []))
        await self.stop_manager()
        features["gvpool-anyway"] = "2026-02-20"
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.runs(1)
        self.assertNotIn("prohibit-start", features)
        # it runs without a window when its time is over
        await self.stop_manager()
        today[0] += 30
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.until(lambda: self.state() == "Halted")
        await asyncio.sleep(0.5)
        self.assertEqual(self.starts(), ["gvp-backend"])

    async def test_updates(self):
        """An installation from packages: what Qubes Update brings comes into use when no window is open."""
        d, features = pathlib.Path(self.dir.name), self.qubesd.vms["gvp-backend"]["features"]
        self.qubesd.add("gvp-template", klass="TemplateVM")
        self.qubesd.add("fata-morgana", klass="AppVM")
        template = self.qubesd.vms["gvp-template"]
        package, day = d / "package", datetime.date.today().isoformat()
        package.mkdir()

        def ship(number, protocol, code=0):
            (package / "RELEASE").write_text(f"fata-morgana 1\nnumber {number}\nbrowser 16.0.4\nbuilt {day}\nurgent 0\n")
            (package / "PROTOCOL").write_text(f"{protocol}\n")
            (package / "install.sh").write_text(f"#!/bin/sh\necho \"$@\" >> {d}/installed\necho 'x * b c deny' > {d}/policy\nexit {code}\n")
            (package / "install.sh").chmod(0o755)

        self.addCleanup(setattr, gm, "POLICY", gm.POLICY)
        gm.POLICY = (str(d / "policy"), str(d / "none"))
        (d / "policy").write_text("# old\nx * b  c allow\n")
        ship("2026123021", 3)
        features.update({"gvpool-options": "--template gvp-template --keep-guards", "gvpool-packages": "2026123021", "gvpool-release": f"2026123021 16.0.4 {day}"})
        answer, asked, busy, told = [f"fata-morgana-browser 1 installed 16.0.4+2026123021 newest 16.0.4 checked {day} now current protocol 3\n"], [], [False], []
        clock = [1_800_000_000.0]

        def run(name):
            asked.append(name)
            self.qubesd.run(self.qubesd.start(name))
            return answer[0]

        def start():
            self.start_manager()
            u = self.manager.updates
            u.package, u.run, u.updater, u.clock, u.tell = str(package), run, lambda: busy[0], lambda: clock[0], told.append
            return u

        async def looked(times):
            self.manager.updates.look.set()
            await self.until(lambda: len(asked) == times and features.get("gvpool-looked", "0") > "0" and template["state"] == "Halted")
            await asyncio.sleep(0.3)

        # once a day it starts the template, asks, and shuts it down again
        start()
        await self.runs(1)
        await looked(1)
        self.assertEqual((features["gvpool-release"], features["gvpool-state"], features["gvpool-protocol"]), (f"2026123021 16.0.4 {day}", "current 16.0.4", "3"))
        self.assertEqual(template["features"]["vm-config.gvp-protocol"], "3")
        clock[0] += 3600
        await looked(1)
        self.assertEqual(self.starts(), ["gvp-backend"])
        # there is a new one: told, by the part that looks at the age
        answer[0] = f"fata-morgana-browser 1 installed 16.0.4+2026123021 newest 16.0.5 checked {day} now ready protocol 3\n"
        clock[0] += 86400
        await looked(2)
        age = gm.Age(self.manager.vm, lambda: 0, tell=told.append, newer=lambda: self.fail("asks for a bundle"))
        self.assertTrue(await asyncio.get_running_loop().run_in_executor(None, age.update))
        self.assertIn("16.0.5 is ready. Install it with Qubes Update", told.pop())
        # Qubes Update is at work: the template is not shut down under it
        busy[0] = True
        self.qubesd.run(self.qubesd.start("gvp-template"))
        clock[0] += 86400
        self.manager.updates.look.set()
        await asyncio.sleep(0.5)
        self.assertEqual((len(asked), template["state"]), (2, "Running"))
        self.qubesd.stop("gvp-template")
        busy[0] = False
        # installed there, while a window is open: nothing happens to it
        self.window("disp7")
        self.qubesd.vms["gvp-backend"]["outdated"] = True
        await looked(3)
        self.assertEqual(self.starts().count("gvp-backend"), 1)
        self.qubesd.stop("disp7")
        await self.until(lambda: self.starts().count("gvp-backend") == 2 and self.state() == "Running")
        await asyncio.sleep(0.5)
        self.assertEqual(self.starts().count("gvp-backend"), 2)
        self.assertFalse((d / "installed").exists())

        # dom0's package speaks something newer: it waits for the template's part
        ship("2027010112", 4)
        self.manager.updates.look.set()
        await self.until(lambda: template["features"]["vm-config.gvp-protocol"] == "4")
        await asyncio.sleep(0.3)
        self.assertEqual(self.starts().count("gvp-backend"), 2)
        answer[0] = f"fata-morgana-browser 1 installed 16.0.5+2027010112 newest 16.0.5 checked {day} now current protocol 4\n"
        clock[0] += 86400
        self.manager.updates.look.set()
        with self.assertRaises(gm.Restart):
            await asyncio.wait_for(self.manager_task, 5)
        self.manager_task = None
        self.assertEqual((d / "installed").read_text(), "--template gvp-template --keep-guards --yes --from-manager\n")
        self.assertEqual(self.starts().count("gvp-backend"), 2)         # not before the new one is there
        self.assertTrue(told.pop().endswith("\nnew: x * b c deny\ngone: x * b c allow"))
        # one that cannot be installed is told of once, and the browser goes on
        ship("2027010113", 4, code=1)
        start()
        await self.until(lambda: self.starts().count("gvp-backend") == 3 and self.state() == "Running")
        self.assertIn("could not be installed", told.pop())
        self.manager.updates.look.set()
        await asyncio.sleep(0.5)
        self.assertEqual((self.starts().count("gvp-backend"), told), (3, []))
        # an answer that is no answer changes nothing, and is asked for again soon
        was = features["gvpool-release"]
        answer[0], clock[0] = f"fata-morgana-browser 1 installed 99+1 newest x checked {day} now current protocol 4\n", clock[0] + 86400
        await looked(5)
        self.assertEqual(features["gvpool-release"], was)
        clock[0] += gm.CHECK_AGAIN + 60
        await looked(6)

    async def test_age_of_packages(self):
        features = self.qubesd.vms["gvp-backend"]["features"]
        features.update({"gvpool-packages": "2026123021", "gvpool-release": "2026123021 16.0.4 2026-01-01", "gvpool-state": "failed 16.0.5"})
        app, said, today = qubesadmin.app.QubesLocal(), [], [datetime.date(2026, 1, 3).toordinal()]
        age = gm.Age(app.domains["gvp-backend"], lambda: 0, tell=said.append, newer=lambda: self.fail("asks for a bundle"), today=lambda: today[0])
        update = lambda: asyncio.get_running_loop().run_in_executor(None, age.update)
        self.assertTrue(await update())
        self.assertTrue(await update())
        self.assertEqual(len(said), 1)
        self.assertIn("could not be made ready", said[0])
        features["gvpool-state"] = "current 16.0.4"
        today[0] += 1
        self.assertTrue(await update())
        self.assertEqual(len(said), 1)
        today[0] += 40
        self.assertTrue(await update())
        self.assertIn("last known to be the newest 43 days ago", said[1])
        today[0] += 40
        self.assertFalse(await update())
        self.assertIn("Use Qubes Update", features["prohibit-start"])

    def test_screen_size(self):
        self.assertEqual(gm.screen_size(["1920 1080 0 0 1 1", "1080 1920 1920 0 1 1"]), (3000, 1920))
        self.assertIsNone(gm.screen_size([]))
        self.assertIsNone(gm.screen_size(["0 0 0 0"]))
        # two of 4K just fit, a third does not; then a window has room on one
        self.assertEqual(gm.screen_size(["3840 2160 0 0", "3840 2160 3840 0"]), (7680, 2160))
        self.assertEqual(gm.screen_size(["3840 2160 0 0", "3840 2160 3840 0", "3840 2160 7680 0"]), (3840, 2160))
        # Wayland: a laptop at scale 2 makes a 4K monitor at 1 twice as large for X
        self.assertEqual(gm.screen_size(["1920 1080 0 0", "7680 4320 1920 0"]), (5432, 3055))
        for monitors in (["30000 300 0 0"], ["300 30000 0 0"], ["9000 9000 0 0"], ["7680 4320 0 0"]):
            w, h = gm.screen_size(monitors)
            self.assertTrue(200 <= w <= 7680 and 100 <= h <= 4320 and w * h <= 16600000, (w, h))

    def test_xft_dpi(self):
        """against an X server, if there is one"""
        try:
            x = subprocess.Popen(["Xvfb", "-displayfd", "1", "-screen", "0", "640x480x24"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        except FileNotFoundError:
            self.skipTest("no Xvfb")
        before = os.environ.get("DISPLAY")
        try:
            os.environ["DISPLAY"] = ":" + x.stdout.readline().decode().strip()
            self.assertEqual(gm.xft_dpi(), 96)
            c = gm.xcffib.connect()
            for text, dpi in ((b"Xcursor.size:\t24\nXft.dpi:\t144\n", 144), (b"*Xft.dpi: 100\nXft.dpi: 120.5", 120), (b"Xft.dpi: none", 96)):
                atom = gm.xcffib.xproto.Atom
                c.core.ChangePropertyChecked(gm.xcffib.xproto.PropMode.Replace, c.get_setup().roots[0].root, atom.RESOURCE_MANAGER, atom.STRING, 8, len(text), text).check()
                self.assertEqual(gm.xft_dpi(), dpi)
            c.disconnect()
        finally:
            os.environ.pop("DISPLAY")
            if before:
                os.environ["DISPLAY"] = before
            x.terminate()
            x.communicate()


if __name__ == "__main__":
    unittest.main()
