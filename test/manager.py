#!/usr/bin/env python3
"""Tests dom0/gvpool-manager and gvpool-launch with the real qubesadmin
library against a simulated qubesd (fake_qubesd.py).

PYTHONPATH must lead to qubesadmin (qubes-core-admin-client), xcffib, Xlib.
"""
import asyncio
import contextlib
import importlib.machinery
import importlib.util
import os
import subprocess
import sys
import tempfile
import time
import unittest

import qubesadmin
import qubesadmin.config
from qubesadmin.tools import qvm_start_daemon

from fake_qubesd import Qubesd

DOM0 = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dom0")
loader = importlib.machinery.SourceFileLoader("gvpool_manager", os.path.join(DOM0, "gvpool-manager"))
sys.dont_write_bytecode = True
gm = importlib.util.module_from_spec(importlib.util.spec_from_loader("gvpool_manager", loader))
loader.exec_module(gm)

PROXIES = ["gvp-proxy-1", "gvp-proxy-2"]


class ManagerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = self.dir.name
        self.calls, self.errors = [], []
        qubesadmin.config.QUBESD_SOCKET = f"{d}/qubesd.sock"
        qubesadmin.config.QUBESD_RECONNECT_DELAY = 0.2
        self.qubesd = Qubesd(f"{d}/qubesd.sock", self.calls)
        self.qubesd.add("gvp-backend", klass="DispVM", gui="")
        for name in PROXIES:
            self.qubesd.add(name, tags=["gvp-proxy"], gui="", no_monitor_layout="1")
        self.qubesd.add("work", klass="AppVM")
        self.qubesd.serve()
        # stands for qubes-guid: notes its arguments, leaves a pid file
        guid = f"{d}/guid"
        with open(guid, "w", encoding="ascii") as f:
            f.write(f'#!/bin/sh\necho "$*" >> {d}/guid.log\nfor x; do :; done\ntouch {d}/running.$x\n')
        os.chmod(guid, 0o755)
        qvm_start_daemon.GUI_DAEMON_PATH = guid
        launcher = qvm_start_daemon.DAEMONLauncher
        launcher.guid_pidfile = staticmethod(lambda xid: f"{d}/running.{xid}")
        launcher.guid_config_file = staticmethod(lambda xid: f"{d}/conf.{xid}")
        self.monitors = ["1920 1080 0 0 340 190\n", "1280 1024 1920 0 300 240\n"]
        self.short_life, gm.SHORT_LIFE = gm.SHORT_LIFE, 0
        self.manager_task = None

    async def asyncTearDown(self):
        await self.stop_manager()
        self.qubesd.stop_serving()
        gm.SHORT_LIFE = self.short_life
        self.dir.cleanup()

    def start_manager(self):
        app = qubesadmin.app.QubesLocal()
        launcher = qvm_start_daemon.DAEMONLauncher(app, ["guivm"], vm_names=[], kde=False)
        self.manager = gm.Manager(app, launcher, monitors=lambda: self.monitors)
        self.manager_task = asyncio.ensure_future(self.manager.run(f"{self.dir.name}/gvpool.sock"))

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

    def state(self, name):
        return self.qubesd.vms[name]["state"]

    def starts(self):
        return [dest for method, _, dest in self.calls if method == "admin.vm.Start"]

    async def launch(self):
        p = await asyncio.create_subprocess_exec(
            sys.executable, "-ISs", f"{DOM0}/gvpool-launch", env={"XDG_RUNTIME_DIR": self.dir.name, "PATH": "/nonexistent"},
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        out, err = await asyncio.wait_for(p.communicate(), 10)
        return p.returncode, out.decode().strip(), err.decode().strip()

    async def guids(self, n):
        """arguments of the GUI daemons started, when there are n"""
        def lines():
            try:
                with open(f"{self.dir.name}/guid.log", encoding="ascii") as f:
                    return f.read().splitlines()
            except FileNotFoundError:
                return []
        await self.until(lambda: len(lines()) >= n)
        self.assertEqual(len(lines()), n)
        return lines()

    async def all_run(self):
        await self.until(lambda: all(self.state(n) == "Running" for n in ["gvp-backend", *PROXIES]))

    async def test_backend_first_and_told_the_screen(self):
        self.start_manager()
        await self.all_run()
        self.assertEqual(self.starts()[0], "gvp-backend")
        self.assertEqual(sorted(self.starts()), ["gvp-backend", *PROXIES])
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "3200x1080")
        names = [(m, d) for m, _, d in self.calls]
        self.assertLess(names.index(("admin.vm.feature.Set", "gvp-backend")), names.index(("admin.vm.Start", "gvp-backend")))
        self.assertFalse(os.path.exists(f"{self.dir.name}/guid.log"))
        self.assertEqual(os.stat(f"{self.dir.name}/gvpool.sock").st_mode & 0o777, 0o600)

    async def test_each_launch_gets_its_own_proxy(self):
        self.start_manager()
        await self.all_run()
        self.assertEqual(await self.launch(), (0, "gvp-proxy-1", ""))
        self.assertEqual(await self.launch(), (0, "gvp-proxy-2", ""))
        for line, name in zip(await self.guids(2), PROXIES):
            self.assertIn(f"-N {name} ", line)
            self.assertTrue(line.endswith(f"-d {self.qubesd.vms[name]['xid']}"), line)
        code, _, err = await self.launch()
        self.assertEqual((code, err), (1, "gvpool-launch: all 2 browsers are in use"))
        # one is closed: its proxy comes back with another domain id
        old = self.qubesd.vms["gvp-proxy-1"]["xid"]
        self.qubesd.stop("gvp-proxy-1")
        self.assertEqual(await self.launch(), (0, "gvp-proxy-1", ""))
        new = self.qubesd.vms["gvp-proxy-1"]["xid"]
        self.assertNotEqual(old, new)
        self.assertTrue((await self.guids(3))[2].endswith(f"-d {new}"))

    async def test_launch_waits_for_a_start(self):
        self.qubesd.boot_time = 0.4
        self.start_manager()
        await self.until(lambda: os.path.exists(f"{self.dir.name}/gvpool.sock"))
        self.assertEqual((await self.launch())[0], 0)
        await self.guids(1)

    async def test_everything_restarts_with_the_backend(self):
        self.start_manager()
        await self.all_run()
        await self.launch()
        self.monitors = ["2560 1440 0 0 0 0\n"]
        n = len(self.calls)
        self.qubesd.stop(*PROXIES, "gvp-backend")
        await self.all_run()
        self.assertIn("gvp-backend", [d for m, _, d in self.calls[n:] if m == "admin.vm.Start"])
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "2560x1440")
        self.assertEqual(await self.launch(), (0, "gvp-proxy-1", ""))

    async def test_proxies_of_a_backend_that_died(self):
        self.start_manager()
        await self.all_run()
        await self.launch()
        old = {self.qubesd.vms[n]["xid"] for n in PROXIES}
        self.qubesd.stop("gvp-backend")     # the proxies did not notice
        self.assertEqual((await self.launch())[0], 0)
        self.assertNotIn(int((await self.guids(2))[1].rpartition("-d ")[2]), old)
        await self.all_run()
        self.assertFalse({self.qubesd.vms[n]["xid"] for n in PROXIES} & old)
        order = [(m.rpartition(".")[2], d) for m, _, d in self.calls]
        backend = [i for i, c in enumerate(order) if c == ("Start", "gvp-backend")]
        self.assertEqual(len(backend), 2)
        for n in PROXIES:
            self.assertLess(order.index(("Kill", n)), backend[1])

    async def test_proxies_wait_for_the_backend(self):
        self.qubesd.fail_start = {"gvp-backend"}
        self.start_manager()
        await self.until(lambda: self.starts().count("gvp-backend") >= 2)
        self.assertEqual(set(self.starts()), {"gvp-backend"})
        self.qubesd.fail_start = set()
        await self.all_run()

    async def test_failing_proxy_is_not_started_in_a_loop(self):
        gm.SHORT_LIFE = 10
        self.start_manager()
        await self.all_run()
        t = time.monotonic()
        self.qubesd.stop("gvp-proxy-2")
        await self.until(lambda: self.starts().count("gvp-proxy-2") == 2)
        self.assertGreater(time.monotonic() - t, 0.9)

    async def test_restarted_manager_keeps_what_runs(self):
        self.start_manager()
        await self.all_run()
        await self.launch()
        await self.guids(1)
        await self.until(lambda: os.path.exists(f"{self.dir.name}/running.{self.qubesd.vms['gvp-proxy-1']['xid']}"))
        await self.stop_manager()
        n = len(self.starts())
        self.start_manager()
        await self.until(lambda: os.path.exists(f"{self.dir.name}/gvpool.sock") and self.qubesd.listeners)
        self.assertEqual(await self.launch(), (0, "gvp-proxy-2", ""))
        self.assertEqual(len(self.starts()), n)

    async def test_qubesd_restart(self):
        self.start_manager()
        await self.all_run()
        self.qubesd.stop_serving()
        self.qubesd.vms["gvp-proxy-1"].update(state="Halted", xid=-1)      # nobody hears of it
        self.qubesd.serve()
        await self.all_run()

    async def test_second_manager_refuses(self):
        self.start_manager()
        await self.all_run()
        first = self.manager_task
        self.start_manager()
        with self.assertRaisesRegex(RuntimeError, "another"):
            await self.manager_task
        self.manager_task = first
        self.assertEqual((await self.launch())[0], 0)

    async def test_launch_without_manager(self):
        code, _, err = await self.launch()
        self.assertEqual(code, 1)
        self.assertIn("gvpool-manager does not run", err)

    def test_screen_size(self):
        self.assertEqual(gm.screen_size(["1920 1080 0 0 1 1", "1080 1920 1920 0 1 1"]), (3000, 1920))
        self.assertIsNone(gm.screen_size([]))


if __name__ == "__main__":
    unittest.main()
