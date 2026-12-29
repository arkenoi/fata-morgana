#!/usr/bin/python3
"""A stand-in for qubesd's Admin API socket, for tests without Qubes.

It speaks the wire protocol of qubes/api/__init__.py (QubesDaemonProtocol,
core-admin release4.3): the client sends

    <method>+<arg> <src> name <dest> NUL <payload>

and shuts down its write side; the daemon answers "0" NUL <data> on success or
"2" NUL <exception type> NUL <traceback> NUL <message> NUL on a QubesException,
and closes. For PermissionDenied, ProtocolError and unexpected exceptions the
real daemon aborts the connection without a single byte; "abort" faults model
that.

The model behind it is deliberately small: one disposable template with a
preload pool. It implements just what qtb-launch and qtb-bench call, with the
semantics read from the release4.3 sources (see ../NOTES.md):

* admin.vm.CreateDisposable hands out a paused preload (unpausing it) or, when
  the pool is empty, creates a halted disposable that the caller must start;
* admin.vm.Start boots a halted qube and is a silent no-op on any other state;
* using a preload schedules a refill after "refill_delay" seconds, which takes
  "boot_delay" seconds to reach the paused state;
* setting preload-dispvm-max to 0 discards the pool, raising it refills. The
  discarded disposables leave the list at once and exist for "cleanup_delay"
  more seconds, as with qubesd, which removes them in the background.

Every request is appended to the log file as one JSON object with the
CLOCK_MONOTONIC arrival time, so tests can assert on what a client sent and
measure when it sent it.

Configuration is a JSON file (--config), all keys optional:

    {"dvm": "qtb-dvm", "pool": 1, "max": 1,
     "refill_delay": 0.2, "boot_delay": 0.3, "create_delay": 0.0,
     "cleanup_delay": 0.0,
     "features": {"name": "value"},  more features of the disposable template
     "on_use": ["cmd", "arg"],       run when a disposable becomes visible to
                                     the user; QTB_FAKE_VM, QTB_FAKE_KIND
                                     (hit|cold) in its environment
     "faults": {"<method>": {"delay": s, "error": ["Type", "message"],
                             "abort": true, "raw": "<latin-1 bytes>",
                             "hang": true, "times": n}}}
"""

import argparse
import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time

BUFFER_LIMIT = 65536  # QubesDaemonProtocol.buffer_size


class Fault(Exception):
    """A QubesException to be reported to the client."""

    def __init__(self, exc_type, message):
        super().__init__(message)
        self.exc_type = exc_type
        self.message = message


class Abort(Exception):
    """Close the connection without an answer."""


class Model:
    """The qubes and features the fake daemon pretends to manage."""

    def __init__(self, config):
        self.lock = threading.RLock()
        self.config = config
        self.dvm = config.get("dvm", "qtb-dvm")
        self.next_dispid = 1000
        self.vms = {
            "dom0": {"class": "AdminVM", "state": "Running", "features": {}},
            self.dvm: {
                "class": "AppVM",
                "state": "Halted",
                "features": {
                    "preload-dispvm-max": str(config.get("max", 1)),
                    "preload-dispvm": "",
                    **config.get("features", {}),
                },
            },
        }
        self.timers = []
        self.hooks = []
        for _ in range(int(config.get("pool", 0))):
            name = self._new_disp(preload=True)
            self._finish_preload(name)

    def _new_disp(self, preload):
        name = "disp{}".format(self.next_dispid)
        self.next_dispid += 1
        features = {}
        if preload:
            features["internal"] = "1"
            features["preload-dispvm-in-progress"] = "1"
            queue = self._queue()
            queue.append(name)
            self._set_queue(queue)
        self.vms[name] = {
            "class": "DispVM",
            "state": "Transient" if preload else "Halted",
            "template": self.dvm,
            "features": features,
        }
        return name

    def _queue(self):
        value = self.vms[self.dvm]["features"].get("preload-dispvm", "")
        return value.split(" ") if value else []

    def _set_queue(self, queue):
        self.vms[self.dvm]["features"]["preload-dispvm"] = " ".join(queue)

    def _finish_preload(self, name):
        with self.lock:
            vm = self.vms.get(name)
            if vm is None:
                return
            vm["state"] = "Paused"
            vm["features"]["preload-dispvm-completed"] = "1"
            vm["features"]["preload-dispvm-in-progress"] = ""

    def _later(self, delay, func, *args):
        timer = threading.Timer(delay, func, args)
        timer.daemon = True
        self.timers.append(timer)
        timer.start()

    def _refill(self):
        with self.lock:
            want = int(self.vms[self.dvm]["features"].get("preload-dispvm-max") or 0)
            while len(self._queue()) < want:
                name = self._new_disp(preload=True)
                self._later(
                    float(self.config.get("boot_delay", 0.3)),
                    self._finish_preload,
                    name,
                )

    def _on_use(self, name, kind):
        command = self.config.get("on_use")
        if not command:
            return
        env = dict(os.environ, QTB_FAKE_VM=name, QTB_FAKE_KIND=kind)
        # The hook plays the guest and the GUI daemon; it outlives the request.
        self.hooks.append(
            subprocess.Popen(command, env=env)  # pylint: disable=consider-using-with
        )

    def _remove(self, name):
        with self.lock:
            self.vms.pop(name, None)

    def _booted(self, name):
        with self.lock:
            vm = self.vms.get(name)
            if vm is not None:
                vm["state"] = "Running"

    def create_disposable(self, dest, arg, payload):
        """admin.vm.CreateDisposable (qubes/api/admin.py:1322)."""
        if arg not in ("", "preload"):
            raise Abort()
        if payload not in (b"", b"uuid"):
            raise Fault(
                "QubesValueError",
                "Invalid payload for admin.vm.CreateDisposable: "
                "expected the empty string or 'uuid'",
            )
        with self.lock:
            if dest != self.dvm:
                raise Fault(
                    "QubesException",
                    "Refusing to create disposable out of app qube which has "
                    "template_for_dispvms=False",
                )
            if arg == "preload":
                self._refill()
                return ""
            create_delay = float(self.config.get("create_delay", 0.0))
            queue = self._queue()
            if queue:
                name = queue.pop(0)
                self._set_queue(queue)
                vm = self.vms[name]
                vm["state"] = "Running"
                vm["features"].pop("internal", None)
                vm["features"].pop("preload-dispvm-in-progress", None)
                self._later(
                    float(self.config.get("refill_delay", 0.2)), self._refill
                )
                self._on_use(name, "hit")
                return name
            name = self._new_disp(preload=False)
        # Outside the lock: a real miss costs about half a second of qubesd
        # time (appmenus), during which other requests are still answered.
        time.sleep(create_delay)
        return name

    def start(self, dest):
        """admin.vm.Start (qubes/api/admin.py:966, qubes/vm/qubesvm.py:1397)."""
        with self.lock:
            vm = self._vm(dest)
            if vm["state"] != "Halted":
                return ""
            vm["state"] = "Transient"
        time.sleep(float(self.config.get("boot_delay", 0.3)))
        self._booted(dest)
        self._on_use(dest, "cold")
        return ""

    def kill(self, dest):
        """admin.vm.Kill; an unnamed disposable is removed when it stops."""
        with self.lock:
            vm = self._vm(dest)
            if vm["state"] == "Halted":
                raise Fault(
                    "QubesVMNotStartedError",
                    "Domain is powered off: {!r}".format(dest),
                )
            if vm["class"] == "DispVM":
                del self.vms[dest]
                self._set_queue([n for n in self._queue() if n != dest])
            else:
                vm["state"] = "Halted"
        return ""

    def _vm(self, name):
        vm = self.vms.get(name)
        if vm is None:
            raise Fault("QubesVMNotFoundError", "No such domain: {!r}".format(name))
        return vm

    def vm_list(self, dest):
        """admin.vm.List: one line per qube (qubes/api/admin.py:129)."""
        with self.lock:
            names = sorted(self.vms) if dest == "dom0" else [dest]
            return "".join(
                "{} class={} state={} uuid=00000000-0000-0000-0000-{:012d}\n".format(
                    name, self._vm(name)["class"], self._vm(name)["state"], index
                )
                for index, name in enumerate(names)
            )

    def current_state(self, dest):
        """admin.vm.CurrentState (qubes/api/admin.py:2133)."""
        with self.lock:
            state = self._vm(dest)["state"]
        memory = 0 if state == "Halted" else 2048000
        return "mem={} mem_static_max={} cputime=0 power_state={}".format(
            memory, memory, state
        )

    def feature_get(self, dest, arg):
        """admin.vm.feature.Get (qubes/api/admin.py:1087)."""
        with self.lock:
            features = self._vm(dest)["features"]
            if arg not in features:
                raise Fault(
                    "QubesFeatureNotFoundError",
                    "Feature not set for domain {}: {}".format(dest, arg),
                )
            return features[arg]

    def feature_set(self, dest, arg, payload):
        """admin.vm.feature.Set; only the preload size has side effects."""
        value = payload.decode("ascii")
        with self.lock:
            if arg in ("preload-dispvm", "preload-dispvm-completed"):
                raise Abort()  # PROHIBITED_FEATURES, qubes/ext/admin.py:29
            self._vm(dest)["features"][arg] = value
            if dest == self.dvm and arg == "preload-dispvm-max":
                keep = int(value or 0)
                queue = self._queue()
                cleanup_delay = float(self.config.get("cleanup_delay", 0.0))
                for name in queue[keep:]:
                    if cleanup_delay > 0:
                        self._later(cleanup_delay, self._remove, name)
                    else:
                        self._remove(name)
                self._set_queue(queue[:keep])
                self._refill()
        return ""

    def feature_remove(self, dest, arg):
        """admin.vm.feature.Remove."""
        with self.lock:
            self._vm(dest)["features"].pop(arg, None)
        return ""


class Daemon:
    """Socket front end: framing, faults, request log."""

    def __init__(self, sockpath, logpath, config):
        self.model = Model(config)
        self.faults = dict(config.get("faults", {}))
        self.fault_lock = threading.Lock()
        self.log_lock = threading.Lock()
        self.logpath = logpath
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(sockpath)
        self.server.listen(16)

    def serve(self):
        while True:
            conn, _ = self.server.accept()
            thread = threading.Thread(target=self.handle, args=(conn,), daemon=True)
            thread.start()

    def log(self, record):
        with self.log_lock:
            with open(self.logpath, "a", encoding="utf-8") as logfile:
                logfile.write(json.dumps(record) + "\n")

    def take_fault(self, method):
        """Return the fault configured for *method*, honouring "times"."""
        with self.fault_lock:
            fault = self.faults.get(method)
            if fault is None:
                return None
            if "times" in fault:
                fault["times"] -= 1
                if fault["times"] <= 0:
                    del self.faults[method]
            return dict(fault)

    def handle(self, conn):
        with conn:
            data = b""
            while True:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
                if len(data) > BUFFER_LIMIT:
                    return
            arrival = time.clock_gettime(time.CLOCK_MONOTONIC)
            try:
                header, payload = data.split(b"\0", 1)
                meth_arg, src, dest_type, dest = header.split(b" ", 3)
            except ValueError:
                self.log({"t": arrival, "framing_error": data.decode("latin-1")})
                return
            method, _, arg = meth_arg.decode("ascii").partition("+")
            record = {
                "t": arrival,
                "method": method,
                "arg": arg,
                "src": src.decode("ascii"),
                "dest_type": dest_type.decode("ascii"),
                "dest": dest.decode("ascii"),
                "payload": payload.decode("latin-1"),
                "had_plus": b"+" in meth_arg,
            }
            self.log(record)
            if dest_type != b"name":
                return
            try:
                answer = self.dispatch(method, arg, dest.decode("ascii"), payload)
            except Abort:
                return
            except Fault as fault:
                answer = (
                    b"2\0"
                    + fault.exc_type.encode()
                    + b"\0\0"
                    + fault.message.encode()
                    + b"\0"
                )
            try:
                conn.sendall(answer)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def dispatch(self, method, arg, dest, payload):
        fault = self.take_fault(method)
        if fault is not None:
            if fault.get("hang"):
                threading.Event().wait()
            time.sleep(float(fault.get("delay", 0)))
            if fault.get("abort"):
                raise Abort()
            if "error" in fault:
                raise Fault(fault["error"][0], fault["error"][1])
            if "raw" in fault:
                return fault["raw"].encode("latin-1")
        model = self.model
        if method == "admin.vm.CreateDisposable":
            data = model.create_disposable(dest, arg, payload)
        elif method == "admin.vm.feature.Set":
            data = model.feature_set(dest, arg, payload)
        elif payload:
            raise Abort()  # no_payload=True methods: ProtocolError
        elif method == "admin.vm.Start":
            data = model.start(dest)
        elif method == "admin.vm.Kill":
            data = model.kill(dest)
        elif method == "admin.vm.List":
            data = model.vm_list(dest)
        elif method == "admin.vm.CurrentState":
            data = model.current_state(dest)
        elif method == "admin.vm.feature.Get":
            data = model.feature_get(dest, arg)
        elif method == "admin.vm.feature.Remove":
            data = model.feature_remove(dest, arg)
        else:
            raise Abort()  # "no such method" is a ProtocolError
        return b"0\0" + data.encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--socket", required=True, help="socket path to create")
    parser.add_argument("--log", required=True, help="request log (JSON lines)")
    parser.add_argument("--config", help="JSON configuration file")
    args = parser.parse_args()
    config = {}
    if args.config:
        with open(args.config, encoding="utf-8") as config_file:
            config = json.load(config_file)
    # Installed before the socket exists, and everything after it inside the
    # try block: a test may stop us the moment it has read "ready", and the
    # socket path must be free again for the next instance.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        daemon = Daemon(args.socket, args.log, config)
        # Tests wait for this line before they connect.
        print("ready", flush=True)
        daemon.serve()
    finally:
        try:
            os.unlink(args.socket)
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    main()
