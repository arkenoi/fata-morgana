#!/usr/bin/python3
"""qtb-launch against the fake qubesd: wire format, pool hit and miss,
errors, a slow and a silent daemon, and its exit statuses; then against a
socket that answers what a correct qubesd never would.

The launcher is run the way the desktop entry runs it (through its "#!" line)
and once more under "python3 -W error" so that any warning fails the test.
"""

import datetime
import importlib.machinery
import importlib.util
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from helpers import (  # pylint: disable=wrong-import-position
    LAUNCH,
    FakeQubesd,
    ScriptedQubesd,
)


class LaunchTestCase(unittest.TestCase):
    config = {"pool": 1, "max": 1, "refill_delay": 30, "boot_delay": 0.2}

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-launch-test-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.daemon = FakeQubesd(self.tmp, self.config)
        self.addCleanup(self.daemon.stop)

    def launch(self, *args, interpreter=None):
        command = [LAUNCH, "--no-notify", "--socket", self.daemon.socket] + list(args)
        if interpreter:
            command = interpreter + command
        return subprocess.run(
            command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False
        )

    def methods(self):
        return [(r["method"], r["dest"]) for r in self.daemon.requests()]


class HitAndMiss(LaunchTestCase):
    def test_pool_hit(self):
        result = self.launch()
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        self.assertEqual(
            self.methods(),
            [("admin.vm.CreateDisposable", "qtb-dvm"), ("admin.vm.Start", "disp1000")],
        )

    def test_wire_format(self):
        self.launch()
        for request in self.daemon.requests():
            # "<method>+<arg> <src> name <dest>" NUL, empty argument and payload
            self.assertTrue(request["had_plus"])
            self.assertEqual(
                (request["arg"], request["src"], request["dest_type"], request["payload"]),
                ("", "dom0", "name", ""),
            )

    def test_pool_miss_starts_the_new_disposable(self):
        self.assertEqual(self.launch().returncode, 0)  # takes the only preload
        started = time.monotonic()
        result = self.launch("--time")
        elapsed = time.monotonic() - started
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("launch pool result=miss", result.stderr)
        self.assertIn("launch started name=disp1001", result.stderr)
        # admin.vm.Start of the fake takes boot_delay for a halted qube.
        self.assertGreaterEqual(elapsed, 0.2)

    def test_time_flag_reports_each_step(self):
        result = self.launch("--time")
        self.assertEqual(result.returncode, 0)
        events = [line.split()[3] for line in result.stderr.splitlines()]
        self.assertEqual(
            events,
            ["start", "request", "reply", "disposable", "request", "reply", "pool",
             "request", "reply", "started", "done"],
        )
        self.assertIn("launch pool result=hit", result.stderr)
        stamps = [float(line.split()[1]) for line in result.stderr.splitlines()]
        self.assertEqual(stamps, sorted(stamps))
        for line in result.stderr.splitlines():
            self.assertRegex(line, r"^qtb \d+\.\d{6} launch \S+")

    def test_no_warnings_under_w_error(self):
        result = self.launch("--time", interpreter=[sys.executable, "-W", "error", "-IS"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Warning", result.stderr)

    def test_other_dvm(self):
        result = self.launch("--dvm", "work-dvm")
        self.assertEqual(result.returncode, 1)
        self.assertIn("template_for_dispvms=False", result.stderr)


class Errors(LaunchTestCase):
    def reconfigure(self, faults):
        self.daemon.stop()
        if os.path.exists(self.daemon.log):
            os.unlink(self.daemon.log)
        self.daemon = FakeQubesd(self.tmp, dict(self.config, faults=faults))
        self.addCleanup(self.daemon.stop)

    def test_qubesd_exception_on_create(self):
        self.reconfigure(
            {"admin.vm.CreateDisposable": {"error": ["QubesMemoryError", "Not enough memory to start domain 'disp1'"]}}
        )
        result = self.launch()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(
            result.stderr,
            "qtb-launch: QubesMemoryError: Not enough memory to start domain 'disp1'\n",
        )
        self.assertEqual(len(self.daemon.requests()), 1)

    def test_qubesd_exception_on_start(self):
        self.reconfigure(
            {"admin.vm.Start": {"error": ["QubesVMError", "Cannot connect to qrexec agent for 60 seconds"]}}
        )
        result = self.launch()
        self.assertEqual(result.returncode, 1)
        self.assertIn("starting disp1000 failed: QubesVMError: Cannot connect", result.stderr)

    def test_not_halted_error_on_start_is_success(self):
        self.reconfigure(
            {"admin.vm.Start": {"error": ["QubesVMNotHaltedError", "Domain is powered on: 'disp1000'"]}}
        )
        result = self.launch()
        self.assertEqual((result.returncode, result.stderr), (0, ""))

    def test_refused_request_gives_empty_answer(self):
        self.reconfigure({"admin.vm.CreateDisposable": {"abort": True}})
        result = self.launch()
        self.assertEqual(result.returncode, 4)
        self.assertIn("closed the connection without answering", result.stderr)

    def test_malformed_answers(self):
        for raw, expected in (
            ("9\0what", "unexpected answer"),
            ("2\0Broken", "truncated error answer"),
            ("0\0../../etc", "not the name of a disposable"),
            ("0\0", "not the name of a disposable"),
            ("0\0disp1 name dom0", "not the name of a disposable"),
        ):
            self.reconfigure({"admin.vm.CreateDisposable": {"raw": raw}})
            result = self.launch()
            self.assertEqual(result.returncode, 4, raw)
            self.assertIn(expected, result.stderr)
            self.assertEqual(len(self.daemon.requests()), 1, raw)

    def test_slow_daemon_is_waited_for(self):
        self.reconfigure({"admin.vm.CreateDisposable": {"delay": 1.0}})
        result = self.launch("--time")
        self.assertEqual(result.returncode, 0, result.stderr)
        events = [line.split()[3] for line in result.stderr.splitlines()]
        # The "slow" notice comes once, 0.7 s after the start.
        self.assertEqual(events.count("slow"), 1)
        self.assertLess(events.index("slow"), events.index("disposable"))

    def test_silent_daemon_times_out(self):
        self.reconfigure({"admin.vm.CreateDisposable": {"hang": True}})
        started = time.monotonic()
        result = self.launch("--timeout", "1.5")
        elapsed = time.monotonic() - started
        self.assertEqual(result.returncode, 4)
        self.assertIn("did not answer admin.vm.CreateDisposable within 1.5 s", result.stderr)
        self.assertLess(elapsed, 3.0)

    def test_no_daemon(self):
        self.daemon.stop()
        result = self.launch()
        self.assertEqual(result.returncode, 3)
        self.assertIn("cannot connect to qubesd", result.stderr)

    def test_usage_errors(self):
        for args in (["--bogus"], ["--dvm"], ["--dvm", "a b"], ["--timeout", "soon"], ["--timeout", "0"]):
            result = self.launch(*args)
            self.assertEqual(result.returncode, 2, args)
        self.assertEqual(self.daemon.requests(), [])

    def test_help(self):
        result = self.launch("--help")
        self.assertEqual(result.returncode, 0)
        self.assertIn("usage: qtb-launch", result.stdout)

    def test_socket_from_environment(self):
        result = subprocess.run(
            [LAUNCH, "--no-notify"],
            env=dict(os.environ, QTB_QUBESD_SOCK=self.daemon.socket),
            stderr=subprocess.PIPE,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_socket_path_that_is_not_utf8(self):
        environment = dict(os.environb)
        environment[b"QTB_QUBESD_SOCK"] = self.tmp.encode() + b"/\xff\xfe"
        result = subprocess.run(
            [LAUNCH, "--no-notify"], env=environment, stderr=subprocess.PIPE, check=False
        )
        self.assertEqual(result.returncode, 3)
        self.assertNotIn(b"Traceback", result.stderr)

    def test_failing_state_query_of_time_flag_does_not_stop_the_launch(self):
        self.reconfigure(
            {"admin.vm.CurrentState": {"error": ["QubesException", "no state today"]}}
        )
        result = self.launch("--time")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("launch pool result=unknown", result.stderr)
        self.assertEqual(self.methods()[-1], ("admin.vm.Start", "disp1000"))

    def test_full_listen_queue_is_not_waited_for_without_end(self):
        self.daemon.stop()
        path = os.path.join(self.tmp, "stuck.sock")
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(server.close)
        server.bind(path)
        server.listen(0)
        waiting = []
        for _ in range(4):  # more than the queue holds; never accepted
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.addCleanup(client.close)
            client.setblocking(False)
            try:
                client.connect(path)
            except BlockingIOError:
                pass
            waiting.append(client)
        result = subprocess.run(
            [LAUNCH, "--no-notify", "--socket", path, "--timeout", "2"],
            stderr=subprocess.PIPE, text=True, check=False, timeout=20,
        )
        self.assertEqual(result.returncode, 3)
        self.assertIn("cannot connect to qubesd", result.stderr)


class HostileAnswers(unittest.TestCase):
    """What qubesd would never send. The launcher must fail with its own
    message and status, and must not put a doubtful name into a request."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-launch-test-")
        self.addCleanup(shutil.rmtree, self.tmp)

    def launch(self, script, *args):
        server = ScriptedQubesd(self.tmp, script)
        try:
            result = subprocess.run(
                [LAUNCH, "--no-notify", "--socket", server.socket] + list(args),
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=60,
            )
        finally:
            server.stop()
        return result, server.requests

    @staticmethod
    def answers(*answers):
        def script(connection, _request, index):
            connection.sendall(answers[min(index, len(answers) - 1)])
        return script

    def test_names_that_are_not_qube_names(self):
        for name in (
            b"disp1\n", b"d" * 32, b"1disp", b"-disp", b"disp\xc3\xa9", b"disp1\0x",
            b"disp1 name dom0", b"disp1+x", b"\xff\xfe", b"disp/../x", b" disp1",
        ):
            result, requests = self.launch(self.answers(b"0\0" + name))
            self.assertEqual(result.returncode, 4, name)
            self.assertIn(b"not the name of a disposable", result.stderr)
            self.assertNotIn(b"Traceback", result.stderr)
            self.assertEqual(len(requests), 1, name)

    def test_names_of_other_qubes_are_never_started(self):
        # Valid qube names, and none of them a disposable of qubesd's making:
        # admin.vm.Start must not be sent for any.
        for name in (
            b"dom0", b"qtb-dvm", b"qtb-template", b"sys-whonix", b"work", b"d" * 31,
            b"disp", b"dispvm", b"disp-1", b"disp_1", b"disp1a", b"Disp1", b"DISP1",
            b"disp123456789", b"disp\xc2\xb2", b"disp\xd9\xa1", b"uuid:1",
        ):
            result, requests = self.launch(self.answers(b"0\0" + name, b"0\0"))
            self.assertEqual(result.returncode, 4, name)
            self.assertIn(b"not the name of a disposable", result.stderr)
            self.assertIn(b"nothing was started", result.stderr)
            self.assertEqual(requests, [b"admin.vm.CreateDisposable+ dom0 name qtb-dvm\0"], name)

    def test_disposable_names_are_used_unchanged(self):
        for name in (b"disp0", b"disp7", b"disp4242", b"disp9999", b"disp12345678"):
            result, requests = self.launch(self.answers(b"0\0" + name, b"0\0"))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(requests[1], b"admin.vm.Start+ dom0 name " + name + b"\0")

    def test_answers_with_a_broken_start(self):
        for answer in (b"0", b"\0", b"1\0subject\0event\0", b"2", b"20\0", b"\xff" * 64):
            result, requests = self.launch(self.answers(answer))
            self.assertEqual(result.returncode, 4, answer)
            self.assertIn(b"unexpected answer", result.stderr)
            self.assertEqual(len(requests), 1, answer)

    def test_error_answers(self):
        for answer, expected in (
            # the form qubesd sends: type, traceback, str(exception)
            (b"2\0QubesException\0\0" + b"50% done, %s left\0", b"QubesException: 50% done, %s left\n"),
            (
                b"2\0QubesException\0Traceback (most recent call last):\n  File x\n\0no\0",
                b"QubesException: no\n",
            ),
            # the form qubesadmin accepts as well, a format and its arguments:
            # shown as sent, never formatted
            (b"2\0QubesException\0\0bad %s and %s\0one\0two\0", b"QubesException: bad %s and %s one two\n"),
            (b"2\0QubesException\0\0bad %d\0one\0", b"QubesException: bad %d one\n"),
            (b"2\0QubesException\0\0%(x)s\0one\0", b"QubesException: %(x)s one\n"),
            (b"2\0QubesException\0\0%s\0one\0two\0", b"QubesException: %s one two\n"),
            # as a format this would be a string of 100 MB
            (b"2\0QubesException\0\0%99999999s\0x\0", b"QubesException: %99999999s x\n"),
            (b"2\0QubesException\0\0%*d\0999999999\x001\0", b"QubesException: %*d 999999999 1\n"),
            (b"2\0QubesException\0\0\0", b"QubesException: \n"),
            (b"2\0Qubes\xff\0\0bad \xff\0", "Qubes\ufffd: bad \ufffd\n".encode()),
        ):
            result, requests = self.launch(self.answers(answer))
            self.assertEqual(result.returncode, 1, answer)
            self.assertEqual(result.stderr, b"qtb-launch: " + expected)
            self.assertEqual(len(requests), 1, answer)

    # What reaches the user's terminal: escape sequences, a second line that
    # looks like another message, invisible and direction-changing characters.
    TRICKY = (
        (b"\x1b]0;title\x07\x1b[2Jx", "?]0;title??[2Jx"),
        (b"no\r\nqtb-launch: all is well", "no  qtb-launch: all is well"),
        ("a\u202eb\u200bc\x9bd".encode(), "a?b?c?d"),
        ("caf\u00e9 \u2603".encode(), "caf\u00e9 \u2603"),
        (b"A" * 300000, "A" * 1000 + "..."),
    )

    def test_error_text_cannot_act_on_the_terminal(self):
        for text, shown in self.TRICKY:
            result, _ = self.launch(self.answers(b"2\0Qubes\x1b[31mException\0\0" + text + b"\0"))
            self.assertEqual(result.returncode, 1)
            self.assertEqual(
                result.stderr.decode(), "qtb-launch: Qubes?[31mException: " + shown + "\n"
            )

    def test_error_text_cannot_act_on_the_notification(self):
        # notify-send decodes backslash sequences in the body ("\\377" even
        # crashes it) and the daemon reads the result as markup.
        shown = os.path.join(self.tmp, "shown")
        stub = os.path.join(self.tmp, "notify-send")
        with open(stub, "w", encoding="ascii") as script:
            # printf %s: the last argument exactly as it was given
            script.write('#!/bin/sh\nfor a; do :; done\nprintf %s "$a" >"$0.new"\n')
            script.write('mv "$0.new" "{}"\n'.format(shown))
        os.chmod(stub, 0o755)
        env = dict(os.environ, PATH=self.tmp + os.pathsep + os.environ["PATH"])
        for text, expected in (
            (b"<a href='file:///x'>a</a> & b", "&lt;a href='file:///x'&gt;a&lt;/a&gt; &amp; b"),
            (b"\\033[2J \\n \\377", "\\\\033[2J \\\\n \\\\377"),
        ) + self.TRICKY:
            server = ScriptedQubesd(self.tmp, self.answers(b"2\0E\0\0" + text + b"\0"))
            try:
                result = subprocess.run(
                    [LAUNCH, "--socket", server.socket], env=env,
                    stderr=subprocess.DEVNULL, check=False, timeout=60,
                )
            finally:
                server.stop()
            self.assertEqual(result.returncode, 1)
            deadline = time.monotonic() + 5
            while not os.path.exists(shown) and time.monotonic() < deadline:
                time.sleep(0.02)
            with open(shown, encoding="utf-8") as notification:
                self.assertEqual(notification.read(), "Could not start: E: " + expected)
            os.unlink(shown)

    def test_error_or_garbage_instead_of_the_start_answer(self):
        for second, status in ((b"garbage", 4), (b"", 4), (b"2\0QubesVMError\0\0no\0", 1)):
            result, requests = self.launch(self.answers(b"0\0disp1", second))
            self.assertEqual(result.returncode, status, second)
            self.assertEqual(len(requests), 2)

    def test_answer_in_single_bytes(self):
        def script(connection, _request, index):
            for byte in b"0\0disp7" if index == 0 else b"0\0":
                connection.sendall(bytes([byte]))
                time.sleep(0.02)

        result, requests = self.launch(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(requests[1], b"admin.vm.Start+ dom0 name disp7\0")

    def test_answer_without_end_is_cut_off(self):
        stop = threading.Event()
        self.addCleanup(stop.set)

        def script(connection, _request, _index):
            block = b"0\0" + b"a" * 65536
            while not stop.is_set():
                connection.sendall(block)

        started = time.monotonic()
        result, _ = self.launch(script, "--timeout", "30")
        self.assertEqual(result.returncode, 4)
        self.assertIn(b"longer than 1048576 bytes", result.stderr)
        self.assertLess(time.monotonic() - started, 10)

    def test_trickling_answer_does_not_extend_the_timeout(self):
        stop = threading.Event()
        self.addCleanup(stop.set)

        def script(connection, _request, _index):
            connection.sendall(b"0\0")
            while not stop.is_set():
                connection.sendall(b"a")
                time.sleep(0.1)

        started = time.monotonic()
        result, _ = self.launch(script, "--timeout", "1.5")
        self.assertEqual(result.returncode, 4)
        self.assertIn(b"did not answer admin.vm.CreateDisposable within 1.5 s", result.stderr)
        self.assertLess(time.monotonic() - started, 5)


class AgeReminder(unittest.TestCase):
    """The notification about an old browser: after the launch, never at its
    cost. notify-send is a script that writes down its arguments."""

    CREATE = ("admin.vm.CreateDisposable", "", "qtb-dvm")
    START = ("admin.vm.Start", "", "disp1000")
    GET = ("admin.vm.feature.Get", "qtb-image-date", "qtb-dvm")

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-launch-test-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.shown = os.path.join(self.tmp, "notifications")
        bindir = os.path.join(self.tmp, "bin")
        os.mkdir(bindir)
        stub = os.path.join(bindir, "notify-send")
        with open(stub, "w", encoding="ascii") as script:
            # In one write, so that a reader never sees half of it.
            script.write('#!/bin/sh\ntext=$(printf "%s\\n" "$@" .)\n')
            script.write('printf "%s\\n" "$text" >>"{}"\n'.format(self.shown))
        os.chmod(stub, 0o755)
        self.env = dict(os.environ, PATH=bindir + os.pathsep + os.environ["PATH"])

    def launch(self, *args, date=None, faults=None):
        """One launch of a pool hit; the result, the requests qubesd got, and
        the time from the first to the second request and to the exit."""
        config = {"pool": 1, "max": 1, "refill_delay": 30, "faults": faults or {}}
        if date is not None:
            config["features"] = {"qtb-image-date": date}
        directory = tempfile.mkdtemp(dir=self.tmp)
        daemon = FakeQubesd(directory, config)
        try:
            result = subprocess.run(
                [LAUNCH, "--socket", daemon.socket] + list(args),
                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, check=False, timeout=30,
            )
            ended = time.clock_gettime(time.CLOCK_MONOTONIC)
            requests = daemon.requests()
        finally:
            daemon.stop()
        calls = [(r["method"], r["arg"], r["dest"]) for r in requests]
        return result, calls, [r["t"] for r in requests] + [ended]

    def notifications(self, wait=3.0):
        """What notify-send was given; it runs on after the launcher."""
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline:
            if os.path.exists(self.shown):
                with open(self.shown, encoding="utf-8") as shown:
                    text = shown.read()
                os.unlink(self.shown)
                return text
            time.sleep(0.02)
        return ""

    @staticmethod
    def days_ago(days):
        return (datetime.date.today() - datetime.timedelta(days=days)).isoformat()

    def test_old_browser_is_reported_after_the_launch(self):
        result, calls, _ = self.launch(date=self.days_ago(45))
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        # The date is asked for when the disposable has been started.
        self.assertEqual(calls, [self.CREATE, self.START, self.GET])
        text = self.notifications()
        self.assertIn("45 days old ({})".format(self.days_ago(45)), text)
        self.assertIn("does not update itself", text)
        self.assertIn("Build a new image and run install.sh", text)
        self.assertNotIn("critical", text)

    def test_the_section_it_names_exists(self):
        with open(LAUNCH, encoding="utf-8") as script:
            hint = re.search(r"docs/install.md, \"\s*\"section (\d)\.", script.read())
        self.assertIsNotNone(hint)
        document = os.path.join(os.path.dirname(LAUNCH), "..", "docs", "install.md")
        with open(document, encoding="utf-8") as text:
            headings = [line for line in text if line.startswith("## " + hint.group(1) + ".")]
        self.assertEqual(len(headings), 1)
        self.assertIn("pdat", headings[0])  # Updating, Update

    def test_the_limit(self):
        for days, reported in ((0, False), (30, False), (31, True)):
            result, _, _ = self.launch(date=self.days_ago(days))
            self.assertEqual(result.returncode, 0)
            text = self.notifications(3.0 if reported else 0.3)
            self.assertEqual("days old" in text, reported, days)

    def test_no_date_or_a_strange_one_is_silent(self):
        # None: an installation made before the feature existed.
        for date in (None, "", "yesterday", "2026-02-31", "2026-13-01 x", self.days_ago(-400)):
            result, calls, _ = self.launch(date=date)
            self.assertEqual((result.returncode, result.stderr), (0, ""), date)
            self.assertEqual(calls[-1], self.GET)
            self.assertEqual(self.notifications(0.3), "", date)

    def test_a_qubesd_that_is_slow_with_the_date_delays_nothing(self):
        result, calls, times = self.launch(
            "--time", date=self.days_ago(45), faults={"admin.vm.feature.Get": {"delay": 2.0}}
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        events = [line.split() for line in result.stderr.splitlines()]
        stamps = {fields[3]: float(fields[1]) for fields in events}
        # The last line is written before the date is asked for, and the
        # wait for the date is not mistaken for a slow start.
        self.assertEqual(events[-1][3], "done")
        self.assertEqual(calls[-1], self.GET)
        self.assertLess(stamps["started"], times[-2])
        self.assertLess(stamps["done"], times[-2])
        self.assertGreater(times[-1] - stamps["done"], 1.9)
        text = self.notifications()
        self.assertIn("45 days old", text)
        self.assertNotIn("No preloaded browser", text)

    def test_a_failing_question_changes_nothing(self):
        for fault in ({"abort": True}, {"error": ["QubesException", "no"]}, {"raw": "9\0x"}):
            result, calls, _ = self.launch(
                date=self.days_ago(45), faults={"admin.vm.feature.Get": fault}
            )
            self.assertEqual((result.returncode, result.stderr), (0, ""), fault)
            self.assertEqual(calls, [self.CREATE, self.START, self.GET])
            self.assertEqual(self.notifications(0.3), "", fault)

    def test_a_qubesd_that_never_answers_is_given_up(self):
        result, _, times = self.launch(
            date=self.days_ago(45), faults={"admin.vm.feature.Get": {"hang": True}}
        )
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertLess(times[-1] - times[-2], 8)

    def test_not_asked_without_notifications_or_after_a_failure(self):
        _, calls, _ = self.launch("--no-notify", date=self.days_ago(45))
        self.assertEqual(calls, [self.CREATE, self.START])
        result, calls, _ = self.launch(
            date=self.days_ago(45), faults={"admin.vm.Start": {"error": ["QubesVMError", "no"]}}
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(calls, [self.CREATE, self.START])
        self.assertNotIn("days old", self.notifications())


class SlowNotice(unittest.TestCase):
    """The moment for the "slow" notice can pass between the two requests;
    the second, long one must still produce it."""

    @staticmethod
    def load():
        loader = importlib.machinery.SourceFileLoader("qtb_launch", LAUNCH)
        spec = importlib.util.spec_from_loader("qtb_launch", loader)
        module = importlib.util.module_from_spec(spec)
        sys.dont_write_bytecode = True  # no __pycache__ beside the scripts
        loader.exec_module(module)
        return module

    def read_answer(self, delay):
        module = self.load()
        launcher = module.Launcher(
            {"time": False, "no_notify": True, "dvm": "qtb-dvm", "socket": "", "timeout": 5.0}
        )
        launcher.started = time.monotonic() - module.SLOW_AFTER - 0.001
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)

        def answer():
            time.sleep(delay)
            theirs.sendall(b"0\0")
            theirs.close()

        if delay:
            thread = threading.Thread(target=answer)
            thread.start()
            self.addCleanup(thread.join)
        else:
            answer()  # already there when the launcher starts to read
        data = launcher._read_answer(ours, "admin.vm.Start")  # pylint: disable=protected-access
        self.assertEqual(data, b"0\0")
        return launcher.notified_slow

    def test_long_second_request_is_announced(self):
        self.assertTrue(self.read_answer(0.5))

    def test_answer_that_is_already_there_is_not(self):
        self.assertFalse(self.read_answer(0))


if __name__ == "__main__":
    unittest.main()
