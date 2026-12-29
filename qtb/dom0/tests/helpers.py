"""Shared fixture code: start and stop fake_qubesd.py for one test."""

import json
import os
import signal
import socket
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
DOM0 = os.path.dirname(HERE)
LAUNCH = os.path.join(DOM0, "qtb-launch")
BENCH = os.path.join(DOM0, "qtb-bench")


def take_signals_as_a_terminal_would():
    """Undo ignored signals. A run started with nohup ignores SIGHUP, and a
    background job of a script ignores SIGINT; the programs under test would
    inherit that, and a shell cannot trap a signal that was ignored when it
    started, so the tests that send one would wait for ever."""
    signal.signal(signal.SIGHUP, signal.SIG_DFL)
    signal.signal(signal.SIGINT, signal.default_int_handler)


class FakeQubesd:
    """A fake_qubesd.py process on a socket inside *directory*."""

    def __init__(self, directory, config=None):
        self.socket = os.path.join(directory, "qubesd.sock")
        self.log = os.path.join(directory, "requests.log")
        config_path = os.path.join(directory, "fake-config.json")
        with open(config_path, "w", encoding="utf-8") as config_file:
            json.dump(config or {}, config_file)
        self.process = subprocess.Popen(  # pylint: disable=consider-using-with
            [
                sys.executable, os.path.join(HERE, "fake_qubesd.py"),
                "--socket", self.socket, "--log", self.log, "--config", config_path,
            ],
            stdout=subprocess.PIPE,
            text=True,
        )
        if self.process.stdout.readline().strip() != "ready":
            self.stop()
            raise RuntimeError("fake qubesd did not start")

    def requests(self):
        """The requests received so far, in order."""
        if not os.path.exists(self.log):
            return []
        with open(self.log, encoding="utf-8") as log:
            return [json.loads(line) for line in log]

    def stop(self):
        """Stop our own process (by pid) and reap it."""
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGTERM)
        self.process.wait()
        self.process.stdout.close()


class ScriptedQubesd:
    """A socket inside *directory* whose answers a test writes by hand, for
    what a correct qubesd never sends. *script(connection, request, index)*
    runs for each connection once the client has finished its request; the
    connection is closed when it returns."""

    def __init__(self, directory, script):
        self.socket = os.path.join(directory, "scripted.sock")
        self.script = script
        self.requests = []
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(self.socket)
        self.server.listen(8)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        index = 0
        while True:
            try:
                connection, _ = self.server.accept()
            except OSError:
                return  # stop() closed the socket
            threading.Thread(
                target=self._handle, args=(connection, index), daemon=True
            ).start()
            index += 1

    def _handle(self, connection, index):
        with connection:
            request = b""
            while True:
                chunk = connection.recv(65536)
                if not chunk:
                    break
                request += chunk
            self.requests.append(request)
            try:
                self.script(connection, request, index)
            except OSError:
                pass  # the client gave up first

    def stop(self):
        """Stop accepting; the threads are daemons and end with the test."""
        self.server.shutdown(socket.SHUT_RDWR)
        self.server.close()
        self.thread.join()
        os.unlink(self.socket)
