"""
guest.py - one start of the guest's userland from the real image, observed.

Guest() prepares a run directory, a loop device on the image and a cgroup,
starts nsrun (which mounts the image and executes its /sbin/init in new
namespaces) and follows the console. What is replaced, and by what, is the
list REPLACED below; README.md explains it.

Everything of this file and its helpers runs on HARNESS_CPUS, the guest on
its own CPUs. The clock of all times is CLOCK_MONOTONIC, which is not
namespaced: guest and harness read the same one.

Standard library only; root needed.
"""
import base64
import json
import os
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(REPO, "guest", "rootfs", "tools"))
import memsample                    # noqa: E402  (PSS of a cgroup's processes)
import tbrun                        # noqa: E402  (evict, resident_pages, parse_xwatch)

BUILD = os.path.join(os.environ.get("QTB_BUILD", os.path.expanduser("~/.cache/qtb-build")), "native")
BIN = os.environ.get("QTB_NATIVE_BIN", os.path.join(BUILD, "bin"))
RUNBASE = os.environ.get("QTB_NATIVE_RUNBASE", "/dev/shm/qtb-native")
CG2 = os.environ.get("QTB_CGROUP2", "/sys/fs/cgroup/unified")
STUB = os.path.join(REPO, "docs", "tb-probe", "tools", "socks5_logger.py")
MUXD = os.path.join(REPO, "torvm", "qtb-muxd")

GUEST_CPUS = os.environ.get("QTB_NATIVE_CPUS", "2,3")
HARNESS_CPUS = os.environ.get("QTB_NATIVE_HARNESS_CPUS", "0,1")
SCREEN = tuple(int(n) for n in os.environ.get("QTB_NATIVE_SCREEN", "1920x1080").split("x"))

LIB = "/usr/lib/x86_64-linux-gnu/"
# (stand-in in BIN, path in the image). Nothing else of the image is covered,
# but for the empty prefetch list of the runs without warmer and the three
# files in /sys that say how many CPUs there are.
REPLACED = (
    ("standin", "/usr/lib/qubes/qrexec-agent"),
    ("standin", "/usr/bin/qubesdb-daemon"),
    ("standin", "/usr/bin/qubesdb-cmd"),        # -multiread, -read, -rm are links to it
    ("clientvm", "/usr/bin/qrexec-client-vm"),
    ("libvchan-xen.so.1", LIB + "libvchan-xen.so.1"),
    ("libxengnttab.so.1", LIB + "libxengnttab.so.1.2"),
)
PREFETCH_LIST = "/etc/qtb/prefetch.list"
# The one file of preferences outside the browser's archives. A run with other
# preferences replaces it; the line it has in the image is repeated.
PREFS_FILE = "/opt/tor-browser/Browser/defaults/pref/channel-prefs.js"
PREFS_LINE = 'pref("app.update.channel", "release");\n'
# What qtb-init sets in a guest. No namespace separates these from the build
# machine: nsrun hides them, Guest looks whether that worked.
SYSCTL_DIR = "/proc/sys/"
SYSCTLS = ("fs/protected_symlinks", "fs/protected_hardlinks", "fs/protected_regular",
           "fs/protected_fifos", "kernel/kptr_restrict", "kernel/dmesg_restrict", "net/core/bpf_jit_harden")
# Not only at the start of a line: in debug mode the browser writes to the
# console too, and a milestone can follow output of its that has no line end.
LINE = re.compile(r"qtb (\d+\.\d{6}) (\S+) (\S+) ?(.*)$")
TICK = os.sysconf("SC_CLK_TCK")


class RunFailed(Exception):
    """The run did not get as far as the caller needed it to."""


def pin_harness():
    """Keep this process and what it starts off the guest's CPUs."""
    os.sched_setaffinity(0, {int(c) for c in HARNESS_CPUS.split(",")})


def host_sysctls():
    """This machine's values of what qtb-init would set, {name: text}."""
    values = {}
    for name in SYSCTLS:
        with open(SYSCTL_DIR + name) as f:
            values[name] = f.read().strip()
    return values


def restore_sysctls(before):
    """Put changed values back; returns the names of those that had changed."""
    now = host_sysctls()
    changed = [name for name in SYSCTLS if now[name] != before[name]]
    for name in changed:
        with open(SYSCTL_DIR + name, "w") as f:
            f.write(before[name])
    return changed


def cpu_ticks(cpus):
    """Busy ticks of the given CPUs since boot (/proc/stat)."""
    names = {"cpu%s" % c for c in cpus.split(",")}
    busy = 0
    with open("/proc/stat") as f:
        for line in f:
            w = line.split()
            if w and w[0] in names:
                v = [int(x) for x in w[1:9]]
                busy += sum(v) - v[3] - v[4]
    return busy


def qemu_count():
    """Emulated benches of others at this moment: they share the machine."""
    n = 0
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open("/proc/%s/comm" % p) as f:
                n += f.read().startswith("qemu-system")
        except OSError:
            continue
    return n


def parse_line(text):
    """A milestone line as a dictionary, or None."""
    m = LINE.search(text)
    if not m:
        return None
    fields = dict(p.partition("=")[::2] for p in m.group(4).split(" ") if "=" in p)
    return {"t": float(m.group(1)), "who": m.group(2), "what": m.group(3), "f": fields, "text": m.group(0)}


def group_ticks(pids, pgid):
    """
    (ticks, processes) of a process group, counted as qtb-session does:
    utime+stime+cutime+cstime from /proc/PID/stat.
    """
    total = n = 0
    for p in pids:
        try:
            with open("/proc/%d/stat" % p) as f:
                w = f.read().rpartition(")")[2].split()
        except OSError:
            continue
        if int(w[2]) == pgid:
            total += sum(int(x) for x in w[11:15])
            n += 1
    return total, n


class Guest:
    """
    image      the root image (a private copy, see run.sh)
    out        directory for the run's logs and pictures
    warmer     False: the image's prefetch list is covered by an empty file
    cold       True: the image file is evicted from the page cache first
    ram_mib    what sysinfo() reports in the guest; 0: the machine's own
    page       HTML file the canned SOCKS stub serves
    prefs      preferences of the browser to set differently, {name: number};
               None leaves the image's file alone
    """

    def __init__(self, image, out, warmer=True, cold=False, ram_mib=2000, page=None, prefs=None):
        self.image, self.out, self.prefs = image, out, prefs
        self.warmer, self.cold, self.ram_mib = warmer, cold, ram_mib
        self.page = page or os.path.join(HERE, "page.html")
        self.dir = os.path.join(RUNBASE, "run-%d" % os.getpid())
        self.shared = os.path.join(self.dir, "shared")
        self.cg = os.path.join(CG2, "qtb-native-%d" % os.getpid())
        self.lines, self.cond = [], threading.Condition()
        self.procs, self.threads = [], []
        self.loop = self.pid = self.pidfd = self.nsrun = self.xshot = self.guid = None
        self.browser = self.window = None
        self.samples, self.sampling = [], False
        self.stopping = False
        self.x_link = None
        self.sysctls = None
        self.facts = {}

    # ------------------------------------------------------------- set-up
    def write_shared(self, name, text, mode=0o644):
        path = os.path.join(self.shared, name)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, mode)
        return path

    def prepare(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.shared)
        os.makedirs(self.out, exist_ok=True)
        os.chmod(self.shared, 0o755)
        # A seed of real randomness: qtb-init credits it to the kernel's
        # generator, which here is this machine's.
        seed = base64.b64encode(os.urandom(64)).decode()
        self.write_shared("qdb.txt", "".join("%s = %s\n" % kv for kv in (
            ("name", "disp1234"), ("default-user", "user"), ("qubes-gui-domain-xid", "0"),
            ("qubes-random-seed", seed), ("keyboard-layout", "us++"),
            ("vm-config/qtb-net", "mux"), ("vm-config/qtb-screen", "%dx%d" % SCREEN))))
        for name in ("online", "possible", "present"):
            self.write_shared("cpu-" + name, "0-%d\n" % (len(GUEST_CPUS.split(",")) - 1))
        self.root = os.path.join(self.dir, "root")
        os.mkdir(self.root)
        self.console = os.path.join(self.dir, "console")
        os.mkfifo(self.console, 0o600)

    def start_outside(self):
        """tor's stand-in and the listening end of the qrexec stand-in."""
        self.stub_log = os.path.join(self.out, "socks.jsonl")
        stub_sock = os.path.join(self.dir, "tor.sock")
        open(self.stub_log, "w").close()
        self.spawn("stub", [sys.executable, "-I", STUB, "--unix", stub_sock, "--mode", "canned",
                            "--log", self.stub_log, "--page", self.page], stdout=subprocess.DEVNULL)
        path = os.path.join(self.shared, "muxd.sock")
        self.mux_listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.mux_listener.bind(path)
        os.chmod(path, 0o666)
        self.mux_listener.listen(8)
        self.thread(self.serve_mux, stub_sock)
        deadline = time.monotonic() + 10
        while not os.path.exists(stub_sock):
            if time.monotonic() > deadline:
                raise RunFailed("the SOCKS stub did not start")
            time.sleep(0.01)

    def serve_mux(self, stub_sock):
        while True:
            try:
                conn, _ = self.mux_listener.accept()
            except OSError:
                return
            self.spawn("muxd", ["/usr/bin/python3", "-I", MUXD, "--socks", stub_sock],
                       stdin=conn, stdout=conn)
            conn.close()

    def spawn(self, name, cmd, **kw):
        with open(os.path.join(self.out, name + ".err"), "a") as err:
            p = subprocess.Popen(cmd, stderr=err, **kw)
        self.procs.append(p)
        return p

    def thread(self, target, *args):
        t = threading.Thread(target=target, args=args, daemon=True)
        t.start()
        self.threads.append(t)

    def attach(self):
        self.loop = subprocess.check_output(
            ["losetup", "--find", "--show", "--read-only", self.image], text=True).strip()
        if self.cold:
            tbrun.evict([self.image])
        else:
            with open(self.image, "rb") as f:
                while f.read(1 << 20):
                    pass
        have, total = tbrun.resident_pages(self.image)
        self.facts["image_cached_before"] = round(have / total, 4)

    # -------------------------------------------------------------- start
    def start(self):
        self.prepare()
        self.start_outside()
        self.attach()
        os.mkdir(self.cg)
        fd = os.open(self.console, os.O_RDWR | os.O_NONBLOCK)
        self.thread(self.follow_console, fd)
        with open("/proc/loadavg") as f:
            self.facts["loadavg"] = [float(x) for x in f.read().split()[:3]]
        self.facts["qemu_running"] = qemu_count()
        self.busy0, self.t_busy0 = cpu_ticks(GUEST_CPUS), time.monotonic()
        cmd = [os.path.join(BIN, "nsrun"), "--dev", self.loop, "--root", self.root,
               "--console", self.console, "--shared", self.shared, "--cgroup", self.cg,
               "--cpus", GUEST_CPUS, "--ram-mib", str(self.ram_mib)]
        for src, dst in REPLACED:
            cmd += ["--bind", "%s:%s" % (os.path.join(BIN, src), dst)]
        if not self.warmer:
            cmd += ["--bind", "%s:%s" % (self.write_shared("empty", ""), PREFETCH_LIST)]
        if self.prefs:
            text = PREFS_LINE + "".join('pref("%s", %d);\n' % kv for kv in self.prefs.items())
            cmd += ["--bind", "%s:%s" % (self.write_shared("prefs.js", text), PREFS_FILE)]
        self.sysctls = host_sysctls()
        self.nsrun = self.spawn("nsrun", cmd, stdout=subprocess.PIPE, text=True)
        first = self.nsrun.stdout.readline().split()
        if len(first) != 2 or first[0] != "pid":
            raise RunFailed("nsrun failed, see %s/nsrun.err" % self.out)
        self.pid = int(first[1])
        self.pidfd = os.pidfd_open(self.pid)

    def follow_console(self, fd):
        buf = b""
        with open(os.path.join(self.out, "console.log"), "w") as log:
            while not self.stopping:
                if not select.select([fd], [], [], 0.2)[0]:
                    continue
                t = time.monotonic()
                buf += os.read(fd, 65536)
                *whole, buf = buf.split(b"\n")
                for raw in whole:
                    text = raw.decode("utf-8", "replace").rstrip("\r")
                    log.write(text + "\n")
                    log.flush()
                    line = parse_line(text)
                    if line:
                        line["seen"] = t
                        with self.cond:
                            self.lines.append(line)
                            self.cond.notify_all()
        os.close(fd)

    def wait(self, who, what, timeout=60, after=0.0):
        """The first line "who what" written after `after`; waits for it."""
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                for line in self.lines:
                    if (line["who"], line["what"]) == (who, what) and line["t"] >= after:
                        return line
                left = deadline - time.monotonic()
                if left <= 0 or self.nsrun.poll() is not None:
                    raise RunFailed("no '%s %s' within %d s (see %s/console.log)"
                                    % (who, what, timeout, self.out))
                self.cond.wait(min(left, 0.5))

    # --------------------------------------------------------- observation
    def procs_in(self):
        return memsample.cg_procs(self.cg)

    def cpu_seconds(self):
        return tbrun.cg_cpu(self.cg).get("usage_usec", 0) / 1e6

    def host_pid(self, nspid):
        """The pid on this side of a process the guest calls nspid."""
        for p in self.procs_in():
            try:
                with open("/proc/%d/status" % p) as f:
                    for line in f:
                        if line.startswith("NSpid:") and line.split()[-1] == str(nspid):
                            return p
            except OSError:
                continue
        raise RunFailed("no process with pid %s in the guest" % nspid)

    def display(self):
        """
        A display name for the guest's X server. Its socket is in another
        mount namespace; a link in this one, under a number of its own,
        leads to it.
        """
        number = 1000 + os.getpid()
        self.x_link = "/tmp/.X11-unix/X%d" % number
        if not os.path.islink(self.x_link):
            os.makedirs("/tmp/.X11-unix", mode=0o1777, exist_ok=True)
            os.symlink("/proc/%d/root/tmp/.X11-unix/X0" % self.pid, self.x_link)
        return ":%d" % number

    def start_sampler(self, period):
        """
        From now on, every `period` s: time, CPU seconds of the whole guest,
        ticks and number of processes of the browser's process group.
        """
        pgid = self.browser
        self.sampling = True

        def sample():
            due = time.monotonic()
            while self.sampling:
                pids = self.procs_in()
                ticks, n = group_ticks(pids, pgid)
                self.samples.append((round(time.monotonic(), 4), round(self.cpu_seconds(), 4), ticks, n))
                due += period
                time.sleep(max(0.0, due - time.monotonic()))
        self.thread(sample)

    def start_xshot(self):
        self.xshot = self.spawn("xshot", [os.path.join(BIN, "xshot")], stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, text=True, bufsize=1,
                                env=dict(os.environ, DISPLAY=self.display()))
        if not self.xshot.stdout.readline().startswith("connected"):
            raise RunFailed("xshot could not connect to the guest's X server")

    def ask_xshot(self, command):
        self.xshot.stdin.write(command + "\n")
        answer = self.xshot.stdout.readline().split()
        if not answer or answer[0] == "error":
            raise RunFailed("xshot: '%s' failed" % command)
        return answer

    def shot(self, name):
        """A picture of the browser's window: (path, begin, end, width, height)."""
        path = os.path.join(self.dir, name + ".raw")
        a = self.ask_xshot("shot %x %s" % (self.window, path))
        return path, float(a[1]), float(a[2]), int(a[3]), int(a[4])

    def to_ready(self, timeout=60, sample=0.05, on_mapped=None):
        """
        Follow the start to "session ready" and return that line. CPU seconds
        are read when it arrives. sample: period of start_sampler() from
        "window-mapped" on, None for none.
        """
        self.wait("session", "x-ready", timeout)
        self.start_xshot()
        self.browser = self.host_pid(self.wait("session", "browser-exec", timeout)["f"]["pid"])
        mapped = self.wait("session", "window-mapped", timeout)
        self.window = int(mapped["f"]["id"], 16)
        if sample:
            self.start_sampler(sample)
        if on_mapped:
            on_mapped()
        ready = self.wait("session", "ready", timeout)
        self.facts["cpu_seconds_to_ready"] = round(self.cpu_seconds(), 3)
        busy = (cpu_ticks(GUEST_CPUS) - self.busy0) / TICK
        self.facts["foreign_cpu_share"] = round(
            max(0.0, busy - self.facts["cpu_seconds_to_ready"])
            / (time.monotonic() - self.t_busy0) / len(GUEST_CPUS.split(",")), 3)
        self.facts["processes_at_ready"] = len(self.procs_in())
        self.facts["read_from_image_mib"] = None
        if self.cold:
            self.facts["read_from_image_mib"] = tbrun.resident_pages(self.image)[0] * 4096 >> 20
        return ready

    def milestones(self):
        """Seconds since "init start" of the lines DESIGN.md names."""
        t0 = self.wait("init", "start", 1)["t"]
        out = {}
        for who, what in (("init", "qrexec-agent-started"), ("init", "qubesdb-synced"),
                          ("init", "gui-agent-started"), ("run-xorg", "exec"),
                          ("init", "gui-started"), ("session", "x-ready"),
                          ("session", "browser-exec"), ("session", "window-mapped"),
                          ("session", "ready")):
            for line in self.lines:
                if (line["who"], line["what"]) == (who, what):
                    out[what] = round(line["t"] - t0, 6)
                    break
        return out

    def socks_log(self):
        """The lines of qtb-socks, which are in a log file of the guest."""
        path = "/proc/%d/root/run/qtb/log/qtb-socks.log" % self.pid
        try:
            with open(path) as f:
                return [ln for ln in map(parse_line, f.read().splitlines()) if ln]
        except OSError:
            return []

    # -------------------------------------------------------------- actions
    def start_guid(self):
        """The GUI daemon's stand-in, waiting for connect_guid()."""
        self.guid_log = os.path.join(self.out, "guid.jsonl")
        with open(self.guid_log, "w") as log:
            self.guid = self.spawn(
                "guid", [sys.executable, "-I", os.path.join(HERE, "guid_stub.py"),
                         os.path.join(self.shared, "vchan-6000.sock"), str(SCREEN[0]), str(SCREEN[1])],
                stdin=subprocess.PIPE, stdout=log, text=True)

    def connect_guid(self):
        t = time.monotonic()
        self.guid.stdin.write("go\n")
        self.guid.stdin.flush()
        return t

    def close_window(self):
        """
        The user closes the browser's window: dom0's daemon tells the GUI
        agent. The moment is the message "close-sent" of guid_messages().
        """
        self.guid.stdin.write("close %d\n" % self.window)
        self.guid.stdin.flush()

    def wait_gone(self, timeout=30):
        """
        Waits for the guest's end by itself and returns its time: PID 1 has
        ended, which the kernel lets happen only after every other process of
        the namespace.
        """
        if not select.select([self.pidfd], [], [], timeout)[0]:
            raise RunFailed("the guest still runs after %d s" % timeout)
        return time.monotonic()

    def guid_messages(self):
        with open(self.guid_log) as f:
            return [json.loads(line) for line in f if line.endswith("\n")]

    def stub_records(self):
        with open(self.stub_log) as f:
            return [json.loads(line) for line in f if line.endswith("\n")]

    def stop_all(self):
        """
        SIGSTOP every process of the guest, PID 1 included (allowed from the
        parent PID namespace); returns when each is stopped.
        """
        deadline = time.monotonic() + 5
        while True:
            pids = self.procs_in()
            states = []
            for p in pids:
                try:
                    with open("/proc/%d/stat" % p) as f:
                        state = f.read().rpartition(")")[2].split()[0]
                    if state not in "TZ":
                        os.kill(p, signal.SIGSTOP)
                    states.append(state)
                except (OSError, IndexError):
                    continue
            if all(s in "TZ" for s in states):
                return len(states)
            if time.monotonic() > deadline:
                raise RunFailed("the guest's processes did not stop")
            time.sleep(0.002)

    def continue_all(self):
        t = time.monotonic()
        for p in self.procs_in():
            os.kill(p, signal.SIGCONT)
        return t

    def freeze(self, on):
        """The other way to stop everything: the cgroup freezer."""
        t = time.monotonic()
        with open(self.cg + "/cgroup.freeze", "w") as f:
            f.write("1" if on else "0")
        want = "frozen 1" if on else "frozen 0"
        while want not in open(self.cg + "/cgroup.events").read():
            time.sleep(0.001)
        return t

    def click(self, x, y):
        """
        A click at a point of the screen, the pointer moved there in two
        steps: a menu that has just opened looks at the motion. Returns the
        time just before the button is released, which is when a click counts.
        """
        self.xdotool("mousemove", x - 9, y - 5)
        time.sleep(0.1)
        self.xdotool("mousemove", x, y)
        time.sleep(0.15)
        self.xdotool("mousedown", 1)
        time.sleep(0.05)
        t = time.monotonic()
        self.xdotool("mouseup", 1)
        self.facts["mouseup_ms"] = round((time.monotonic() - t) * 1000, 1)
        return t

    def xdotool(self, *args):
        subprocess.run(["xdotool"] + [str(a) for a in args], check=True, stdout=subprocess.DEVNULL,
                       env=dict(os.environ, DISPLAY=self.display()))

    def type_url(self, url, new_tab=False):
        """
        What a user does, with the hesitation taken out: address bar (or a new
        tab), the address, Return. Returns the time just before Return.
        """
        self.xdotool("windowfocus", "--sync", self.window)
        self.xdotool("key", "ctrl+t" if new_tab else "ctrl+l")
        time.sleep(0.5 if new_tab else 0.1)
        self.xdotool("type", "--delay", "2", url)
        time.sleep(0.1)
        t = time.monotonic()
        self.xdotool("key", "Return")
        self.facts["return_key_ms"] = round((time.monotonic() - t) * 1000, 1)
        return t

    # --------------------------------------------------------------- memory
    def memory(self):
        """PSS by kind of process and use of every tmpfs of the guest, in kB."""
        plist, total = memsample.pss(self.cg)
        kinds = {}
        for p in plist:
            kind = p["kind"] if p["kind"] in ("Xorg", "qubes-gui") else (
                "browser" if self.is_browser(p["pid"]) else "other")
            kinds[kind] = kinds.get(kind, 0) + p["Pss"]
        tmpfs = {}
        with open("/proc/%d/mountinfo" % self.pid) as f:
            for line in f:
                w = line.split()
                fstype = w[w.index("-") + 1]
                if fstype != "tmpfs" or w[3] != "/" or w[4] == "/dev":
                    continue        # the harness's own (its files are bind mounts)
                st = os.statvfs("/proc/%d/root%s" % (self.pid, w[4]))
                tmpfs[w[4]] = (st.f_blocks - st.f_bfree) * st.f_frsize // 1024
        return {"processes": len(plist), "pss_kb": total["Pss"], "anon_kb": total["Pss_Anon"],
                "file_kb": total["Pss_File"], "shmem_kb": total["Pss_Shmem"], "kinds_kb": kinds,
                "tmpfs_kb": tmpfs, "tmpfs_total_kb": sum(tmpfs.values()),
                "list": [(p["kind"], p["Pss"]) for p in plist]}

    def is_browser(self, pid):
        try:
            return os.getpgid(pid) == self.browser
        except OSError:
            return False

    # ----------------------------------------------------------------- end
    def stop(self):
        self.sampling = False
        self.stopping = True
        try:
            if os.path.isdir(self.cg):
                with open(self.cg + "/cgroup.kill", "w") as f:
                    f.write("1")
        finally:
            if self.nsrun:
                try:
                    self.nsrun.wait(15)
                except subprocess.TimeoutExpired:
                    self.nsrun.kill()
            if hasattr(self, "mux_listener"):
                self.mux_listener.close()
            for p in self.procs:
                if p.poll() is None:
                    p.terminate()
            for p in self.procs:
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    p.kill()
            for t in self.threads:
                t.join(0.5)
            if self.pidfd is not None:
                os.close(self.pidfd)
                self.pidfd = None
            self.release()

    def release(self):
        """Give the loop device and the cgroup back; both need the guest gone."""
        if self.x_link and os.path.islink(self.x_link):
            os.unlink(self.x_link)
        deadline = time.monotonic() + 15
        while self.loop and subprocess.run(["losetup", "--detach", self.loop], check=False).returncode:
            if time.monotonic() > deadline:
                raise RunFailed("could not detach " + self.loop)
            time.sleep(0.1)
        while os.path.isdir(self.cg):
            try:
                os.rmdir(self.cg)
            except OSError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.05)
        shutil.rmtree(self.dir, ignore_errors=True)
        try:
            os.rmdir(RUNBASE)
        except OSError:
            pass                # another harness is using it
        if self.sysctls:
            changed = restore_sysctls(self.sysctls)
            if changed:
                raise RunFailed("the guest changed this machine's %s (put back): nsrun does not hide what "
                                "qtb-init sets, see guest/init/tests/nosysctl.h" % ", ".join(changed))
