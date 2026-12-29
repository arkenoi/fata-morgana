#!/usr/bin/python3
"""PATH shims for the dom0 tools that install.sh and uninstall.sh call.

The test-suite links this file under the names qvm-check, qvm-create,
qvm-features, qvm-kill, qvm-ls, qvm-pool, qvm-prefs, qvm-remove, qvm-run,
qvm-tags, qvm-volume, qubes-prefs, qubesd-query, sudo, xrandr and
qubes-policy-lint into a directory that it puts first in PATH. Each call is appended to $MOCK_LOG (one JSON list per line) and acts on
a small model of a Qubes system kept in $MOCK_STATE (JSON).

The model follows what the real tools do as far as the scripts depend on it;
the source references are in ../NOTES.md:

* "qvm-prefs VM" lists properties as "name  D|-  value";
* "qvm-features VM FEATURE" prints the value, status 1 when unset; a value
  must be printable ASCII (qubesd, admin.vm.feature.Set);
* the kernel property only accepts an installed kernel directory (stricter
  than qubesd, which checks the directory when a qube starts: this way a
  wrong installation order fails the tests);
* writing a feature the value it already has does nothing (qubesd returns
  early, on_feature_set_preload_dispvm_max in qubes/vm/mix/dvmtemplate.py);
* preload-dispvm-max needs the qrexec and supported-rpc features on the
  template, fills the pool with paused disposables when raised and removes
  them when set to 0 (optionally only after $MOCK_POOL_LAG further queries,
  to exercise the installer's wait loop);
* with $MOCK_CLEANUP_LAG=N the discarded disposables leave the preload list
  at once but stay listed by qvm-ls and qvm-check for N further calls of
  those two tools. That is the order qubesd works in: remove_preload_excess
  (qubes/vm/mix/dvmtemplate.py) rewrites the list and only schedules the
  kill and removal of each qube;
* qvm-volume import refuses a qube that is not halted and records size and
  hash of what it was given. It works in the two steps of qubesd, ImportBegin
  and ImportEnd (qubes/api/internal.py), with the state of an LVM pool in
  between: after a begin without an end every further begin is refused, and
  an end without a begin as well (qubes/storage/lvm.py);
* with $MOCK_IMPORT_SERVICE=PATH the copy between the two steps is made by
  that program, the real /etc/qubes-rpc/admin.vm.volume.ImportWithSize from
  qubes-core-admin, started the way qvm-volume starts it in dom0
  (qubesadmin/app.py); it calls "qubesd-query" and "sudo dd", which end up
  here again. With $MOCK_IMPORT_HOLD=FILE qvm-volume then sends the first
  half, creates FILE and waits, for a test to interrupt it; it sends the
  rest when the test removes FILE. $MOCK_IMPORT_DRIVER=reflink gives the
  one answer that is different on a file-reflink or ZFS pool;
* qubesd-query answers ImportBegin and ImportEnd only, in the format of
  qubes/api/__init__.py;
* qvm-pool info reports the space of the one storage pool: 100 GiB, 10 GiB
  used, or $MOCK_POOL_FREE bytes free, or nothing with MOCK_POOL_FREE=unknown;
* qvm-remove refuses a qube that a setting of another qube or of the system
  refers to (on_domain_pre_deleted in qubes/app.py). Nothing refuses to
  remove a kernel that a qube uses;
* qvm-run runs the command here, as the build qube of the tests.

$MOCK_FAIL="<tool> <first argument>" makes that call fail, to test how the
scripts behave when a step in the middle goes wrong. After a call of
$MOCK_DOWN_AFTER=<tool> every tool fails, as when qubesd has stopped; the file
$MOCK_STATE.down says so until it is removed.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

GLOBALS = {
    "default_dispvm": "default-dvm",
    "management_dispvm": "default-mgmt-dvm",
    "default_kernel": "6.12.47-1.fc41",
    "default_pool_root": "vm-pool",
}
GIB = 1 << 30
DEFAULTS = {
    "virt_mode": "pvh",
    "kernel": GLOBALS["default_kernel"],
    "kernelopts": "swiotlb=2048",
    "memory": "400",
    "maxmem": "4000",
    "vcpus": "2",
    "netvm": "sys-firewall",
    "audiovm": "dom0",
    "guivm": "dom0",
    "template_for_dispvms": "False",
    "provides_network": "False",
    "qrexec_timeout": "60",
}
# Properties a template-based qube takes from its template by default.
INHERITED = ("virt_mode", "kernel", "kernelopts", "memory", "maxmem", "vcpus")
XRANDR_OUTPUT = """\
Screen 0: minimum 320 x 200, current 4480 x 1440, maximum 16384 x 16384
HDMI-1 connected 2560x1440+1920+0 (normal left inverted right x axis y axis) 597mm x 336mm
   2560x1440     59.95*+
eDP-1 connected primary 1920x1200+0+0 (normal left inverted right x axis y axis) 302mm x 189mm
   1920x1200     60.00*+
DP-1 disconnected (normal left inverted right x axis y axis)
"""


def fail(tool, message, status=1):
    sys.stderr.write("{}: error: {}\n".format(tool, message))
    sys.exit(status)


class State:
    """The model, loaded from and saved to $MOCK_STATE."""

    def __init__(self):
        self.path = os.environ["MOCK_STATE"]
        with open(self.path, encoding="utf-8") as state_file:
            self.data = json.load(state_file)
        self.vms = self.data["vms"]

    def save(self):
        with open(self.path, "w", encoding="utf-8") as state_file:
            json.dump(self.data, state_file, indent=1, sort_keys=True)

    def vm(self, tool, name):
        if name not in self.vms:
            fail(tool, "no such domain: {!r}".format(name), 2)
        return self.vms[name]

    def pref(self, name, prop):
        """Return (flag, value) the way qvm-prefs lists it."""
        vm = self.vms[name]
        if prop in vm["prefs"]:
            return "-", vm["prefs"][prop]
        template = vm.get("template")
        if template and prop in INHERITED:
            return "D", self.pref(template, prop)[1]
        if prop == "kernel":
            return "D", self.glob("default_kernel")
        return "D", DEFAULTS[prop]

    def tick(self):
        """One step of the background removal of discarded preloads."""
        pending = [n for n, vm in self.vms.items() if "cleanup_after" in vm]
        for name in pending:
            self.vms[name]["cleanup_after"] -= 1
            if self.vms[name]["cleanup_after"] <= 0:
                del self.vms[name]
        if pending:
            self.save()

    def feature_with_template(self, name, feature):
        while name:
            vm = self.vms[name]
            if feature in vm["features"]:
                return vm["features"][feature]
            name = vm.get("template")
        return None

    def glob(self, name):
        """A property of the system, as qubes-prefs prints it."""
        return self.data.get("globals", {}).get(name, GLOBALS.get(name))

    def default_dispvm(self, name):
        """Return (explicit, value)."""
        vm = self.vms[name]
        if "default_dispvm" in vm["prefs"]:
            return True, vm["prefs"]["default_dispvm"]
        if vm["class"] == "DispVM":
            return False, vm.get("template")
        return False, self.glob("default_dispvm")

    def management_dispvm(self, name):
        """The value; a qube has the one of its template by default."""
        vm = self.vms[name]
        if "management_dispvm" in vm["prefs"]:
            return vm["prefs"]["management_dispvm"]
        if vm.get("template"):
            return self.management_dispvm(vm["template"])
        return self.glob("management_dispvm")

    def set_pool(self, tool, dvm, value):
        """Side effects of the preload-dispvm-max feature."""
        if not value.isdigit():
            fail(tool, "Invalid preload-dispvm-max value: not a digit")
        if not self.feature_with_template(dvm, "qrexec"):
            fail(tool, "Qube does not support the RPC 'qrexec' feature")
        if not self.feature_with_template(
            dvm, "supported-rpc.qubes.WaitForRunningSystem"
        ):
            fail(tool, "Qube does not support the RPC 'qubes.WaitForRunningSystem'")
        features = self.vms[dvm]["features"]
        queue = [n for n in features.get("preload-dispvm", "").split(" ") if n]
        want = int(value)
        linger = int(os.environ.get("MOCK_CLEANUP_LAG", "0"))
        for name in queue[want:]:
            if linger > 0:
                self.vms[name]["cleanup_after"] = linger
            else:
                del self.vms[name]
        if len(queue) > want:
            self.data["pool_lag"] = {
                "left": int(os.environ.get("MOCK_POOL_LAG", "0")),
                "stale": " ".join(queue),
            }
        queue = queue[:want]
        while len(queue) < want:
            self.data["next_dispid"] = self.data.get("next_dispid", 4000) + 1
            name = "disp{}".format(self.data["next_dispid"])
            self.vms[name] = {
                "class": "DispVM",
                "state": "Paused",
                "template": dvm,
                "prefs": {},
                "features": {"internal": "1"},
                "tags": list(self.vms[dvm]["tags"]),
            }
            queue.append(name)
        features["preload-dispvm"] = " ".join(queue)


def positional(argv, flags=()):
    """Split argv into flag options and positional arguments."""
    seen = set()
    rest = []
    for arg in argv:
        if arg in flags:
            seen.add(arg)
        elif arg == "--":
            continue
        else:
            rest.append(arg)
    return seen, rest


def qvm_check(state, argv):
    flags, rest = positional(argv, ("--quiet", "-q", "--running"))
    if len(rest) != 1 or rest[0] not in state.vms:
        return 1
    if "--running" in flags and state.vms[rest[0]]["state"] == "Halted":
        return 1
    return 0


def qvm_features(state, argv):
    flags, rest = positional(argv, ("--unset",))
    if not rest:
        fail("qvm-features", "the following arguments are required: VMNAME", 2)
    vm = state.vm("qvm-features", rest[0])
    features = vm["features"]
    if "--unset" in flags:
        features.pop(rest[1], None)
        state.save()
    elif len(rest) == 1:
        for name in sorted(features):
            print("{}  {}".format(name, features[name]))
    elif len(rest) == 2:
        if rest[1] not in features:
            return 1
        lag = state.data.get("pool_lag")
        if rest[1] == "preload-dispvm" and lag and lag["left"] > 0:
            lag["left"] -= 1
            state.save()
            print(lag["stale"])
        else:
            print(features[rest[1]])
    else:
        if rest[1] in ("preload-dispvm", "preload-dispvm-completed"):
            fail("qvm-features", "Got empty response from qubesd.")
        if not re.fullmatch(r"[\x20-\x7e]*", rest[2]):
            fail("qvm-features", "Got empty response from qubesd.")
        if features.get(rest[1]) == rest[2]:
            return 0
        # On dom0 it is the size of another pool (see install.sh).
        if rest[1] == "preload-dispvm-max" and rest[0] != "dom0":
            state.set_pool("qvm-features", rest[0], rest[2])
        features[rest[1]] = rest[2]
        state.save()
    return 0


def qvm_prefs(state, argv):
    _, rest = positional(argv)
    name = rest[0]
    vm = state.vm("qvm-prefs", name)
    if len(rest) == 1:
        props = sorted(set(DEFAULTS) | set(vm["prefs"]) | {"label"})
        for prop in props:
            flag, value = state.pref(name, prop)
            print("{:22s}  {}  {}".format(prop, flag, value))
    elif len(rest) == 2:
        print(state.pref(name, rest[1])[1])
    else:
        prop, value = rest[1], rest[2]
        if prop not in DEFAULTS and prop != "label":
            fail("qvm-prefs", "no such property: {!r}".format(prop), 2)
        if prop == "kernel":
            kernels = os.environ.get("QTB_DESTDIR", "") + "/var/lib/qubes/vm-kernels"
            if not os.path.exists(os.path.join(kernels, value, "vmlinuz")):
                fail("qvm-prefs", "Kernel {!r} not installed".format(value))
        if prop == "kernelopts" and len(value) > 512:
            fail("qvm-prefs", "Kernel options too long")
        if prop in ("netvm", "audiovm", "guivm"):
            if value == "":
                value = "None"
            elif value not in state.vms:
                fail("qvm-prefs", "no such domain: {!r}".format(value))
        vm["prefs"][prop] = value
        state.save()
    return 0


def qvm_create(state, argv):
    options = {}
    rest = []
    index = 0
    while index < len(argv):
        if argv[index] in ("--class", "--template", "--label"):
            options[argv[index]] = argv[index + 1]
            index += 2
        else:
            if argv[index] != "--":
                rest.append(argv[index])
            index += 1
    name = rest[0]
    if name in state.vms:
        fail("qvm-create", "VM {} already exists".format(name))
    vm = {
        "class": options.get("--class", "AppVM"),
        "state": "Halted",
        "prefs": {"label": options["--label"]},
        "features": {},
        "tags": [],
        "volumes": {},
    }
    if "--template" in options:
        state.vm("qvm-create", options["--template"])
        vm["template"] = options["--template"]
    state.vms[name] = vm
    state.save()
    return 0


def qvm_tags(state, argv):
    _, rest = positional(argv)
    vm = state.vm("qvm-tags", rest[0])
    command = rest[1] if len(rest) > 1 else "list"
    if command == "list":
        if len(rest) > 2:
            if rest[2] not in vm["tags"]:
                return 1
            print(rest[2])
        else:
            for tag in sorted(vm["tags"]):
                print(tag)
    elif command == "add":
        vm["tags"] = sorted(set(vm["tags"]) | set(rest[2:]))
        state.save()
    elif command == "del":
        vm["tags"] = [tag for tag in vm["tags"] if tag not in rest[2:]]
        state.save()
    else:
        fail("qvm-tags", "invalid choice: {!r}".format(command), 2)
    return 0


def qvm_ls(state, argv):
    fields = "NAME,STATE,CLASS"
    for index, arg in enumerate(argv):
        if arg == "--fields":
            fields = argv[index + 1]
    for name in sorted(state.vms):
        vm = state.vms[name]
        row = {
            "NAME": name,
            "STATE": vm["state"],
            "CLASS": vm["class"],
            "TEMPLATE": vm.get("template", "-"),
            "DEFAULT_DISPVM": state.default_dispvm(name)[1] or "-",
            "MANAGEMENT_DISPVM": state.management_dispvm(name) or "-",
            "KERNEL": "-" if vm["class"] == "AdminVM" else state.pref(name, "kernel")[1] or "-",
        }
        print("|".join(row[field] for field in fields.split(",")))
    return 0


class ImportRefused(Exception):
    """A QubesException from one of the two steps of an import."""


def import_begin(state, name, volume, size):
    vm = state.vms[name]
    vid = "qubes_dom0/vm-{}-{}".format(name, volume)
    if vm["state"] != "Halted":
        raise ImportRefused("Domain is powered on: {!r}".format(name))
    record = vm.setdefault("volumes", {}).setdefault(volume, {"imports": 0})
    if "importing" in record:
        raise ImportRefused("Import operation in progress on {}".format(vid))
    record["importing"] = "{}.import-{}-{}".format(state.path, name, volume)
    with open(record["importing"], "wb") as target:
        target.truncate(size)
    state.save()
    return "{} {}".format(size, record["importing"])


def import_end(state, name, volume, payload):
    record = state.vms[name].get("volumes", {}).get(volume, {})
    path = record.pop("importing", None)
    if path is None and (
        payload == b"ok" or os.environ.get("MOCK_IMPORT_DRIVER") != "reflink"
    ):
        raise ImportRefused(
            "No import operation in progress on qubes_dom0/vm-{}-{}".format(name, volume)
        )
    if payload == b"ok":
        with open(path, "rb") as image:
            data = image.read()
        record["size"] = len(data)
        record["sha256"] = hashlib.sha256(data).hexdigest()
        record["imports"] += 1
    if path is not None:  # removing a file that is not there is no error
        os.unlink(path)
        state.save()
    if payload != b"ok":
        raise ImportRefused(
            "Data import failed: {}".format(payload.decode("ascii").partition("\n")[2])
        )
    return ""


def import_by_service(name, volume, path):
    """The way through the real service script; its answer is qubesd's."""
    size = os.path.getsize(path)
    hold = os.environ.get("MOCK_IMPORT_HOLD")
    with open(path, "rb") as image, subprocess.Popen(
        [os.environ["MOCK_IMPORT_SERVICE"], volume],
        env=dict(
            os.environ,
            QREXEC_REMOTE_DOMAIN="dom0",
            QREXEC_REQUESTED_TARGET=name,
            MOCK_NESTED="1",
        ),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
    ) as service:
        try:
            service.stdin.write(b"%d\n" % size)
            service.stdin.write(image.read(size // 2))
            service.stdin.flush()
            if hold:
                with open(hold, "w", encoding="ascii"):
                    pass
                deadline = time.monotonic() + 60
                while os.path.exists(hold) and time.monotonic() < deadline:
                    time.sleep(0.05)
            service.stdin.write(image.read())
            service.stdin.close()
        except BrokenPipeError:
            pass  # refused at the begin; the answer says why
        return service.stdout.read()


def qvm_volume(state, argv):
    _, rest = positional(argv)
    name, _, volume = (rest[1] if len(rest) > 1 else "").partition(":")
    vm = state.vm("qvm-volume", name)
    if rest[0] == "info" and rest[2:] == ["pool"]:
        if vm["class"] == "TemplateVM" and volume == "root":
            print(GLOBALS["default_pool_root"])
            return 0
    if rest[0] != "import" or len(rest) != 3:
        fail("qvm-volume", "the mock implements 'import' and 'info ... pool'", 2)
    if os.environ.get("MOCK_IMPORT_SERVICE"):
        answer = import_by_service(name, volume, rest[2])
        if not answer.startswith(b"0\0"):
            fields = answer.decode().split("\0")
            fail("qvm-volume", fields[3] if len(fields) > 3 else "Got empty response from qubesd")
        return 0
    try:
        target = import_begin(state, name, volume, os.path.getsize(rest[2])).split(" ")[1]
        shutil.copyfile(rest[2], target)
        import_end(state, name, volume, b"ok")
    except ImportRefused as err:
        fail("qvm-volume", err)
    return 0


def qvm_remove(state, argv):
    flags, rest = positional(argv, ("--force", "-f"))
    if "--force" not in flags and "-f" not in flags:
        fail("qvm-remove", "the mock refuses to prompt; use --force")
    for name in rest:
        state.vm("qvm-remove", name)
        users = [n for n, v in state.vms.items() if v.get("template") == name]
        users += [n for n in state.vms if state.default_dispvm(n) == (True, name)]
        users += [n for n in state.vms if state.management_dispvm(n) == name]
        users = [n for n in users if n != name]  # it may refer to itself
        users += ["@GLOBAL:" + p for p in GLOBALS if state.glob(p) == name]
        if users:
            fail("qvm-remove", "Domain is in use: {!r}; used by {}".format(name, users))
        if state.vms[name]["state"] != "Halted":
            fail("qvm-remove", "Domain is powered on: {!r}".format(name))
        del state.vms[name]
    state.save()
    return 0


def qvm_kill(state, argv):
    _, rest = positional(argv)
    for name in rest:
        vm = state.vm("qvm-kill", name)
        if vm["state"] == "Halted":
            # QubesVMNotStartedError, which qvm_kill.py ignores. A disposable
            # that never ran stays: qubesd removes one when it stops.
            continue
        if vm["class"] == "DispVM":
            del state.vms[name]
        else:
            vm["state"] = "Halted"
    state.save()
    return 0


def sudo(argv):
    """Run the command as the current user. Group "qubes" does not exist on
    the test machine, so the group option of install(1) is dropped."""
    command = list(argv)
    if command and command[0] == "install" and "-g" in command:
        at = command.index("-g")
        del command[at : at + 2]
    return subprocess.call(command)


def policy_lint(argv):
    """The real linter, from the qrexec sources named by $MOCK_QREXEC_SRC."""
    env = dict(os.environ, PYTHONPATH=os.environ["MOCK_QREXEC_SRC"])
    return subprocess.call(
        [sys.executable, "-B", "-m", "qrexec.tools.qubes_policy_lint"] + argv, env=env
    )


def qubes_prefs(state, argv):
    _, rest = positional(argv)
    value = state.glob(rest[0])
    if len(rest) != 1 or value is None:
        fail("qubes-prefs", "the mock only reads {}".format(sorted(GLOBALS)), 2)
    print(value)
    return 0


def qvm_pool(_state, argv):
    if argv != ["info", GLOBALS["default_pool_root"]]:
        fail("qvm-pool", "the mock implements only 'info' of its one pool", 2)
    free = os.environ.get("MOCK_POOL_FREE", str(90 * GIB))
    rows = [("name", argv[1]), ("driver", "lvm_thin"), ("revisions_to_keep", "1")]
    if free != "unknown":
        rows += [("size", 100 * GIB), ("usage", 100 * GIB - int(free))]
    for name, value in rows:
        print("{:20s}  {}".format(name, value))
    return 0


def qubesd_query(state, argv):
    """qubesd-query [--null] [--empty|--single-line] -c SOCKET SRC METHOD DEST ARG"""
    null = "--null" in argv
    rest = [a for a in argv if not a.startswith("--") and a != "-c"]
    payload = b""
    if "--single-line" in argv:
        # Not a byte more: the rest of the input is the image.
        while not payload.endswith(b"\n"):
            byte = os.read(0, 1)
            if not byte:
                return 1
            payload += byte
    elif "--empty" not in argv:
        payload = sys.stdin.buffer.read(65536)
    socket, source, method, dest, volume = rest
    if (socket, source) != ("/var/run/qubesd.internal.sock", "dom0"):
        fail("qubesd-query", "the mock listens on the internal socket only", 1)
    try:
        if method == "internal.vm.volume.ImportBegin":
            answer = import_begin(state, dest, volume, int(payload))
        elif method == "internal.vm.volume.ImportEnd":
            answer = import_end(state, dest, volume, payload)
        else:
            return 1  # qubesd closes the connection
        out = b"0\0" + answer.encode()
    except ImportRefused as err:
        out = b"2\0QubesException\0\0" + str(err).encode() + b"\0"
    sys.stdout.buffer.write(out + (b"\0" if null else b""))
    return 0


def qvm_run(_state, argv):
    _, rest = positional(argv, ("--pass-io", "--no-gui"))
    if rest[0] == "--user":
        del rest[:2]
    # qvm-run --pass-io hands its own stdin on.
    return subprocess.call(["sh", "-c", rest[1]])


TOOLS = {
    "qvm-check": qvm_check,
    "qvm-create": qvm_create,
    "qvm-features": qvm_features,
    "qvm-kill": qvm_kill,
    "qvm-ls": qvm_ls,
    "qvm-pool": qvm_pool,
    "qvm-prefs": qvm_prefs,
    "qvm-remove": qvm_remove,
    "qvm-run": qvm_run,
    "qvm-tags": qvm_tags,
    "qvm-volume": qvm_volume,
    "qubes-prefs": qubes_prefs,
    "qubesd-query": qubesd_query,
}


def main():
    tool = os.path.basename(sys.argv[0])
    argv = sys.argv[1:]
    if "MOCK_NESTED" not in os.environ:  # called by a program under test
        with open(os.environ["MOCK_LOG"], "a", encoding="utf-8") as log:
            log.write(json.dumps([tool] + argv) + "\n")
    if tool == "sudo":
        return sudo(argv)
    if tool == "xrandr":
        if os.environ.get("MOCK_XRANDR") == "fail":
            sys.stderr.write("Can't open display\n")
            return 1
        sys.stdout.write(XRANDR_OUTPUT)
        return 0
    if tool == "qubes-policy-lint":
        return policy_lint(argv)
    if tool not in TOOLS:
        fail(tool, "not implemented by the mock", 127)
    if os.environ.get("MOCK_FAIL") == " ".join([tool] + argv[:1]):
        fail(tool, "failure requested by the test")
    down = os.environ["MOCK_STATE"] + ".down"
    if os.path.exists(down):
        fail(tool, "Failed to connect to qubesd service")
    state = State()
    status = TOOLS[tool](state, argv)
    if os.environ.get("MOCK_DOWN_AFTER") == tool:
        with open(down, "w", encoding="ascii"):
            pass
    if tool in ("qvm-ls", "qvm-check"):
        state.tick()
    return status


if __name__ == "__main__":
    sys.exit(main())
