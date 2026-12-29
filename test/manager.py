#!/usr/bin/env python3
"""Tests dom0/gvpool-manager with the real qubesadmin
library against a simulated qubesd (fake_qubesd.py).

PYTHONPATH must lead to qubesadmin (qubes-core-admin-client), xcffib, Xlib.
"""
import asyncio
import contextlib
import importlib.machinery
import importlib.util
import os
import sys
import tempfile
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


class ManagerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = self.dir.name
        self.calls, self.errors = [], []
        qubesadmin.config.QUBESD_SOCKET = f"{d}/qubesd.sock"
        qubesadmin.config.QUBESD_RECONNECT_DELAY = 0.2
        self.qubesd = Qubesd(f"{d}/qubesd.sock", self.calls)
        self.qubesd.add("gvp-backend", klass="DispVM", gui="")
        self.qubesd.add("work", klass="AppVM")
        self.qubesd.serve()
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
        self.manager = gm.Manager(app, monitors=lambda: self.monitors)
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

    def test_screen_size(self):
        self.assertEqual(gm.screen_size(["1920 1080 0 0 1 1", "1080 1920 1920 0 1 1"]), (3000, 1920))
        self.assertIsNone(gm.screen_size([]))


if __name__ == "__main__":
    unittest.main()
