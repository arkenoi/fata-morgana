#!/usr/bin/env python3
"""
tbprobe.py - run Tor Browser once (or N times) under Xvfb as an unprivileged
user and record what happened: startup timeline, CPU, processes, memory,
SOCKS/control traffic, screenshots.  Must be run as root (it creates cgroups,
drops page cache, and switches to the unprivileged user itself).

Nothing in here changes a browser preference.  Timing is taken from the X
server side by tools/xwatch.c.

Environment (all optional):
  TBPROBE_BUILD    build/work directory   (default: tbprobe next to $QTB_BUILD)
  TBPROBE_MOUNT    bind mount of $TBPROBE_BUILD reachable by the user (default: /opt/tbprobe)
  TBPROBE_INSTALL  .../tor-browser/Browser (default: $TBPROBE_MOUNT/dist/tor-browser/Browser)
  TBPROBE_LOGS     where run directories go (default: $TBPROBE_BUILD/logs)
  TBPROBE_USER     unprivileged user       (default: tbuser)
  TBPROBE_RUNBASE  tmpfs for HOME/profile  (default: /dev/shm/tbprobe-run)

Examples:
  # 5 warm starts, external tor over TCP SOCKS, fresh profile each time
  tbprobe.py run --label warm-fresh --repeat 5 --socks tcp \
      --env TOR_PROVIDER=none --env TOR_SOCKS_HOST=127.0.0.1 --env TOR_SOCKS_PORT=9150

  # same, page cache dropped globally before every start
  tbprobe.py run --label cold-fresh --repeat 5 --drop global --socks tcp ...

See README.md for the full experiment list.
"""
import argparse
import ctypes
import json
import os
import pwd
import re
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
QTB_BUILD = os.environ.get("QTB_BUILD") or os.path.expanduser("~/.cache/qtb-build")
BUILD = os.environ.get("TBPROBE_BUILD") or os.path.join(os.path.dirname(QTB_BUILD), "tbprobe")
# The build directory may lie below a directory that the unprivileged user
# cannot traverse (it did here).  setup.sh therefore bind-mounts $TBPROBE_BUILD
# at $TBPROBE_MOUNT; the browser is run from there.  (Otherwise just point
# TBPROBE_INSTALL at the install.)
MOUNT = os.environ.get("TBPROBE_MOUNT", "/opt/tbprobe")
INSTALL = os.environ.get("TBPROBE_INSTALL", MOUNT + "/dist/tor-browser/Browser")
LOGS = os.environ.get("TBPROBE_LOGS", BUILD + "/logs")
USER = os.environ.get("TBPROBE_USER", "tbuser")
RUNBASE = os.environ.get("TBPROBE_RUNBASE", "/dev/shm/tbprobe-run")
CG2 = "/sys/fs/cgroup/unified"       # cgroup v2 hierarchy (process tracking, cpu.stat, kill)
CGMEM = "/sys/fs/cgroup/memory"      # cgroup v1 memory controller (peak usage)
XWATCH = os.path.join(BUILD, "bin", "xwatch")
XCLOSE = os.path.join(BUILD, "bin", "xclose")

libc = ctypes.CDLL(None, use_errno=True)


# ----------------------------------------------------------------- helpers
def sh(cmd, **kw):
    return subprocess.run(cmd, shell=isinstance(cmd, str), stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, **kw).stdout


def build_xwatch():
    """Compile the two small X helpers if they are missing or stale."""
    os.makedirs(os.path.dirname(XWATCH), exist_ok=True)
    for binp, name in ((XWATCH, "xwatch.c"), (XCLOSE, "xclose.c")):
        src = os.path.join(HERE, name)
        if os.path.exists(binp) and os.path.getmtime(binp) >= os.path.getmtime(src):
            continue
        subprocess.check_call(["gcc", "-O2", "-o", binp, src, "-lX11"])


def free_display(start=140):
    n = start
    while os.path.exists("/tmp/.X11-unix/X%d" % n) or os.path.exists("/tmp/.X%d-lock" % n):
        n += 1
    return n


def loadavg():
    return open("/proc/loadavg").read().split()[0:3]


def cpu_jiffies():
    """(busy, total) jiffies summed over all CPUs."""
    f = open("/proc/stat").readline().split()[1:]
    v = [int(x) for x in f]
    idle = v[3] + v[4]
    return sum(v) - idle, sum(v)


def file_cached_fraction(path):
    """Fraction of a file's pages that are in the page cache (mincore)."""
    try:
        size = os.path.getsize(path)
        if size == 0:
            return 0.0
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        return None
    try:
        libc.mmap.restype = ctypes.c_void_p
        libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                              ctypes.c_int, ctypes.c_long]
        addr = libc.mmap(None, size, 0, 2, fd, 0)   # PROT_NONE, MAP_PRIVATE
        if addr in (None, ctypes.c_void_p(-1).value):
            return None
        npages = (size + 4095) // 4096
        vec = (ctypes.c_ubyte * npages)()
        libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
        r = libc.mincore(addr, size, vec)
        libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        libc.munmap(addr, size)
        if r != 0:
            return None
        return sum(b & 1 for b in vec) / npages
    finally:
        os.close(fd)


def evict_files(paths):
    """posix_fadvise(DONTNEED) every regular file under the given paths."""
    n = 0
    for p in paths:
        if os.path.isfile(p):
            todo = [p]
        else:
            todo = [os.path.join(d, f) for d, _, fs in os.walk(p) for f in fs]
        for f in todo:
            try:
                if os.path.islink(f) or not os.path.isfile(f):
                    continue
                fd = os.open(f, os.O_RDONLY)
                os.fsync(fd)
                os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
                os.close(fd)
                n += 1
            except OSError:
                pass
    return n


def drop_caches(mode, install, extra):
    if mode == "none":
        return {}
    if mode == "global":
        os.sync()
        with open("/proc/sys/vm/drop_caches", "w") as f:
            f.write("3\n")
    elif mode == "targeted":
        lst = [install] + extra
        clos = os.path.join(BUILD, "closure", "closure-files.txt")
        if os.path.exists(clos):
            # lines look like "RM    /usr/lib/x86_64-linux-gnu/libfoo.so.1  12345"
            for l in open(clos):
                f = l.split()
                if len(f) >= 2 and not l.startswith("#") and f[1].startswith("/") and os.path.isfile(f[1]) \
                        and not f[1].startswith(("/proc/", "/sys/", "/dev/")):
                    lst.append(f[1])
        evict_files(lst)
    return {"libxul_cached_after_drop": file_cached_fraction(os.path.join(install, "libxul.so")),
            "omni_cached_after_drop": file_cached_fraction(os.path.join(install, "omni.ja"))}


def smaps_rollup(pid):
    out = {}
    try:
        for line in open("/proc/%d/smaps_rollup" % pid):
            m = re.match(r"(\w+):\s+(\d+) kB", line)
            if m:
                out[m.group(1)] = int(m.group(2))
    except OSError:
        return None
    return out


def proc_kind(pid):
    """Classify a process: 'firefox.real' (parent), 'content:<type>', or its name."""
    try:
        argv = open("/proc/%d/cmdline" % pid, "rb").read().split(b"\0")
        argv = [a.decode("utf-8", "replace") for a in argv if a]
    except OSError:
        return "?", []
    base = os.path.basename(argv[0]) if argv else "?"
    if "-contentproc" in argv:
        return "content:%s" % argv[-1], argv
    # children of the fork server have a rewritten argv: "<name> <id> <type>"
    if len(argv) == 1 and re.match(r".* \d+ \w+$", argv[0]):
        return "content:%s(forked)" % argv[0].split()[-1], argv
    return base, argv


def cg_procs(cg):
    try:
        return [int(x) for x in open(cg + "/cgroup.procs").read().split()]
    except OSError:
        return []


def cg_cpu(cg):
    d = {}
    try:
        for line in open(cg + "/cpu.stat"):
            k, v = line.split()
            d[k] = int(v)
    except OSError:
        pass
    return d


def my_memcg():
    for line in open("/proc/self/cgroup"):
        _, ctrl, path = line.strip().split(":", 2)
        if ctrl == "memory":
            return CGMEM + path.rstrip("/")
    return CGMEM


# ------------------------------------------------------------ xwatch parsing
def parse_xwatch(path):
    ev = []
    for line in open(path):
        parts = line.split()
        if len(parts) < 2:
            continue
        try:
            t = float(parts[0])
        except ValueError:
            continue
        e = {"t": t, "type": parts[1]}
        for kv in parts[2:]:
            if "=" in kv:
                k, v = kv.split("=", 1)
                e[k] = v
        ev.append(e)
    return ev


def analyse(ev, t0, chrome_thresh, settle):
    """Derive the timeline (seconds after exec) from xwatch events."""
    r = {}

    def rel(e):
        return round(e["t"] - t0, 4)

    def cpu(e):
        try:
            return round(int(e["cpu_usec"]) / 1e6, 3)
        except (KeyError, ValueError):
            return None

    creates = [e for e in ev if e["type"] == "CREATE" and e["t"] >= t0]
    if creates:
        r["t_first_x_window_created"] = rel(creates[0])
    mainw = [e for e in ev if e["type"] == "MAINWIN"]
    if mainw:
        m = mainw[0]
        r["t_window_mapped"] = rel(m)
        r["cpu_at_window_mapped"] = cpu(m)
        r["nprocs_at_window_mapped"] = int(m.get("nprocs", -1))
        r["window_geom_at_map"] = m.get("geom")
    samples = [e for e in ev if e["type"] == "SAMPLE"]
    nb = [e for e in samples if int(e["chrome_colors"]) >= chrome_thresh]
    if nb:
        e = nb[0]
        r["t_first_chrome_paint"] = rel(e)
        r["cpu_at_first_chrome_paint"] = cpu(e)
        r["user_cpu_at_first_chrome_paint"] = round(int(e.get("user_usec", 0)) / 1e6, 3)
        r["sys_cpu_at_first_chrome_paint"] = round(int(e.get("sys_usec", 0)) / 1e6, 3)
        r["nprocs_at_first_chrome_paint"] = int(e.get("nprocs", -1))
        r["chrome_colors_at_first_chrome_paint"] = int(e["chrome_colors"])
    # content area: (1) first change of any kind after the chrome painted (works
    # for flat single-colour pages too), (2) first frame with >= 3 colours.
    if nb:
        first = nb[0]
        chg = [e for e in samples if e["t"] > first["t"] and e["content_hash"] != first["content_hash"]]
        if chg:
            r["t_first_content_change"] = rel(chg[0])
    nbc = [e for e in samples if int(e["content_colors"]) >= 3]
    if nbc:
        r["t_first_content_paint"] = rel(nbc[0])
        r["cpu_at_first_content_paint"] = cpu(nbc[0])
    # "settled": the last time the content band showed a state never seen before
    # (the chrome band is not used here: the blinking caret in the URL bar makes
    # it alternate between two states forever).
    seen = set()
    last_new = None
    for e in samples:
        if e["content_hash"] not in seen:
            seen.add(e["content_hash"])
            last_new = e
    if last_new is not None and nb and last_new["t"] > nb[0]["t"]:
        r["t_settled"] = rel(last_new)
        r["cpu_at_settled"] = cpu(last_new)
    r["n_paint_changes"] = len(samples)
    geoms = [e for e in ev if e["type"] == "CONFIGURE" and mainw and e.get("win") == mainw[0].get("win")]
    if geoms:
        r["window_geom_final"] = geoms[-1].get("geom")
    elif mainw:
        r["window_geom_final"] = mainw[0].get("geom")
    return r


# ------------------------------------------------------------------ one run
def run_once(a, idx):
    label = a.label if a.repeat == 1 else "%s-%02d" % (a.label, idx)
    outdir = os.path.join(a.outdir or LOGS, a.label, "run%02d" % idx if a.repeat > 1 else "")
    os.makedirs(outdir, exist_ok=True)
    pw = pwd.getpwnam(a.user)
    rundir = os.path.join(a.runbase, "%s-%d-%d" % (a.label, os.getpid(), idx))
    shutil.rmtree(rundir, ignore_errors=True)
    os.makedirs(rundir)
    os.chmod(a.runbase, 0o755)
    home = a.home or os.path.join(rundir, "home")
    if a.home_template and not a.home:
        # pre-seeded HOME (fontconfig / mesa caches); copied with mtimes kept
        subprocess.check_call(["cp", "-a", a.home_template, home])
    sockdir = os.path.join(rundir, "s")
    for d in (home, sockdir):
        os.makedirs(d, exist_ok=True)
    install = a.install
    res = {"label": label, "install": install, "launcher": a.launcher, "drop": a.drop, "nice": a.nice,
           "date_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "loadavg_before": loadavg()}

    # ---- profile
    profile = None
    if a.profile:
        profile = a.profile
    elif a.launcher != "stb" and not a.no_profile_arg:
        profile = os.path.join(rundir, "profile")
        os.makedirs(profile)
    if a.profile_template and profile:
        if os.path.isdir(profile) and not os.listdir(profile):
            os.rmdir(profile)
        cp = ["cp", "-a"] if a.template_keep_mtime else ["cp", "-r"]
        subprocess.check_call(cp + [a.profile_template, profile])
    if profile and a.fresh_profile and os.path.isdir(profile):
        shutil.rmtree(profile)
        os.makedirs(profile)
    res["profile"] = profile
    res["profile_template"] = a.profile_template
    for d in [rundir, home, sockdir] + ([profile] if profile and not a.profile_readonly else []):
        sh(["chown", "-R", "%d:%d" % (pw.pw_uid, pw.pw_gid), d])
    if profile:
        os.chmod(profile, 0o700)

    # ---- helper servers
    helpers = []
    socks_tcp = "127.0.0.1:%d" % a.socks_port
    socks_unix = os.path.join(sockdir, "socks.sock")
    ctl_unix = os.path.join(sockdir, "control.sock")
    if a.socks != "none":
        cmd = [sys.executable, os.path.join(HERE, "socks5_logger.py"), "--mode", a.socks_mode,
               "--log", os.path.join(outdir, "socks.jsonl")]
        if a.socks in ("tcp", "both"):
            cmd += ["--tcp", socks_tcp]
        if a.socks in ("unix", "both"):
            cmd += ["--unix", socks_unix]
        for u in a.socks_embed:
            cmd += ["--embed", u]
        if a.socks_page:
            cmd += ["--page", a.socks_page]
        open(os.path.join(outdir, "socks.jsonl"), "w").close()
        helpers.append(subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                                        stderr=open(os.path.join(outdir, "socks.stderr"), "w")))
    if a.control != "none":
        cmd = [sys.executable, os.path.join(HERE, "fake_controlport.py"),
               "--log", os.path.join(outdir, "control.jsonl")]
        if a.control in ("tcp", "both"):
            cmd += ["--tcp", "127.0.0.1:%d" % a.control_port]
        if a.control in ("unix", "both"):
            cmd += ["--unix", ctl_unix]
        open(os.path.join(outdir, "control.jsonl"), "w").close()
        helpers.append(subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                                        stderr=open(os.path.join(outdir, "control.stderr"), "w")))

    # ---- X server
    dpy = free_display()
    xvfb = subprocess.Popen(["Xvfb", ":%d" % dpy, "-screen", "0", a.screen, "-ac", "-nolisten", "tcp",
                             "-nocursor"] + a.xvfb_arg,
                            stdout=open(os.path.join(outdir, "xvfb.log"), "w"), stderr=subprocess.STDOUT,
                            preexec_fn=(lambda: os.nice(a.nice)) if a.nice else None)
    for _ in range(200):
        if os.path.exists("/tmp/.X11-unix/X%d" % dpy):
            break
        time.sleep(0.02)
    display = ":%d" % dpy
    time.sleep(0.2)
    if a.wm:
        helpers.append(subprocess.Popen(a.wm.split(), env={"DISPLAY": display, "PATH": "/usr/bin:/bin",
                                                             "HOME": "/root"},
                                        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        time.sleep(0.5)

    # ---- dbus session bus (optional)
    env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": home, "USER": a.user, "LOGNAME": a.user,
           "DISPLAY": display}
    if a.dbus == "session":
        addr = "unix:path=" + os.path.join(sockdir, "bus")
        helpers.append(subprocess.Popen(
            ["setpriv", "--reuid", str(pw.pw_uid), "--regid", str(pw.pw_gid), "--init-groups",
             "dbus-daemon", "--session", "--nofork", "--address=" + addr],
            stdout=subprocess.DEVNULL, stderr=open(os.path.join(outdir, "dbus.stderr"), "w")))
        env["DBUS_SESSION_BUS_ADDRESS"] = addr
        time.sleep(0.3)

    # ---- environment and command line
    subst = {"@SOCKS_UNIX@": socks_unix, "@CONTROL_UNIX@": ctl_unix, "@RUNDIR@": rundir,
             "@HOME@": home, "@PROFILE@": profile or "", "@INSTALL@": install,
             "@SOCKS_PORT@": str(a.socks_port), "@CONTROL_PORT@": str(a.control_port),
             "@SOCKDIR@": sockdir}

    def sub(s):
        for k, v in subst.items():
            s = s.replace(k, v)
        return s

    for kv in a.env:
        k, _, v = kv.partition("=")
        env[k] = sub(v)
    for k in a.unset:
        env.pop(k, None)
    if a.launcher == "stb":
        cmd = [os.path.join(install, "start-tor-browser"), "--verbose"]
    elif a.launcher == "wrapper":
        cmd = [os.path.join(install, "firefox")]
    else:
        cmd = [os.path.join(install, "firefox.real")]
    if profile and not a.no_profile_arg:
        cmd += ["--profile", profile]
    cmd += [sub(x) for x in a.arg]
    if a.strace:
        # strace runs as the unprivileged user, so it writes into the run dir
        # (tmpfs, owned by that user); the file is moved to outdir afterwards.
        cmd = ["strace", "-f", "-yy", "-s", "200", "-o", os.path.join(rundir, "strace.txt"),
               "-e", "trace=" + a.strace_set] + cmd
    res["cmd"] = cmd
    res["env"] = env
    res["cwd"] = a.cwd or install

    # ---- cgroups
    cgname = "tbprobe-%d-%d" % (os.getpid(), idx)
    cg = os.path.join(CG2, cgname)
    os.makedirs(cg, exist_ok=True)
    memcg = os.path.join(my_memcg(), cgname)
    try:
        os.makedirs(memcg, exist_ok=True)
    except OSError:
        memcg = None

    # ---- page cache
    res.update(drop_caches(a.drop, install, [profile] if (profile and a.profile) else []))

    # ---- watcher
    build_xwatch()
    xlog = os.path.join(outdir, "xwatch.log")
    xw = subprocess.Popen([XWATCH, "-d", display, "-i", str(a.poll_ms), "-t", str(a.timeout + 30),
                           "-c", cg], stdout=open(xlog, "w"), stderr=subprocess.STDOUT)
    while not os.path.getsize(xlog):
        time.sleep(0.01)

    out_f = open(os.path.join(outdir, "browser.out"), "w")
    busy0, total0 = cpu_jiffies()
    stdin_fd = os.open("/dev/null", os.O_RDONLY)

    # ---- fork + exec (t0 is taken immediately before fork)
    t0 = time.monotonic()
    pid = os.fork()
    if pid == 0:
        try:
            with open(cg + "/cgroup.procs", "w") as f:
                f.write(str(os.getpid()))
            if memcg:
                with open(memcg + "/cgroup.procs", "w") as f:
                    f.write(str(os.getpid()))
            if a.hide or a.bind or a.chroot:
                os.unshare(os.CLONE_NEWNS)
                subprocess.check_call(["mount", "--make-rprivate", "/"])
            R = a.chroot.rstrip("/") if a.chroot else ""
            if a.chroot:
                # a private mount namespace: nothing here is visible outside
                no = set(a.chroot_no.split(",")) if a.chroot_no else set()
                mnt = lambda *args: subprocess.check_call(["mount"] + list(args))   # noqa
                if a.chroot_mode == "pivot":
                    mnt("--bind", R, R)        # pivot_root needs a mount point
                if "proc" not in no:
                    mnt("-t", "proc", "proc", R + "/proc")
                if "sys" not in no:
                    mnt("-t", "sysfs", "-o", "ro", "sysfs", R + "/sys")
                if "devshm" in no:
                    mnt("--bind", "/dev", R + "/dev")          # without the /dev/shm submount
                else:
                    mnt("--rbind", "/dev", R + "/dev")
                mnt("-t", "tmpfs", "-o", "mode=1777", "tmpfs", R + "/tmp")
                os.makedirs(R + "/tmp/.X11-unix", exist_ok=True)
                mnt("--bind", "/tmp/.X11-unix", R + "/tmp/.X11-unix")
                # the Tor Browser tree and the run dir (profile, HOME, sockets) keep
                # the same absolute paths inside the chroot
                for d in [MOUNT] + ([] if "devshm" not in no else [a.runbase]):
                    os.makedirs(R + d, exist_ok=True)
                    mnt("--bind", d, R + d)
            for h in a.hide:
                h = R + h
                if os.path.isdir(h):
                    subprocess.check_call(["mount", "-t", "tmpfs", "-o", "ro,size=4k,mode=755",
                                           "none", h])
                elif os.path.exists(h):
                    subprocess.check_call(["mount", "--bind", "/dev/null", h])
            for b in a.bind:
                src, _, dst = b.partition(":")
                subprocess.check_call(["mount", "--bind", src, R + dst])
            if a.chroot and a.chroot_mode == "pivot":
                # pivot_root, not chroot(): a chroot()ed process may not create user
                # namespaces (clone() fails with EPERM), and Firefox then runs its
                # content processes without the namespace layer of its sandbox.
                import ctypes
                libc = ctypes.CDLL(None, use_errno=True)
                os.chdir(R)
                if libc.syscall(155, b".", b".") != 0:          # SYS_pivot_root on x86_64
                    raise OSError(ctypes.get_errno(), "pivot_root")
                if libc.umount2(b".", 2) != 0:                   # MNT_DETACH the old root
                    raise OSError(ctypes.get_errno(), "umount2")
                os.chdir("/")
            elif a.chroot:
                os.chroot(R)
                os.chdir("/")
            if a.nice:
                os.nice(a.nice)
            os.setsid()
            os.dup2(stdin_fd, 0)
            os.dup2(out_f.fileno(), 1)
            os.dup2(out_f.fileno(), 2)
            os.setgroups([pw.pw_gid])
            os.setgid(pw.pw_gid)
            os.setuid(pw.pw_uid)
            os.umask(0o077)
            os.chdir(a.cwd or install)
            os.execve(cmd[0] if os.path.isabs(cmd[0]) else shutil.which(cmd[0]), cmd, env)
        except BaseException as e:   # noqa
            os.write(2, ("tbprobe child failed: %r\n" % (e,)).encode())
        finally:
            os._exit(127)
    res["t0_monotonic"] = t0

    # ---- wait for the window to appear and settle
    deadline = t0 + a.timeout
    status = None
    paint_shot_done = False
    while time.monotonic() < deadline:
        time.sleep(0.05)
        try:
            wp, st = os.waitpid(pid, os.WNOHANG)
            if wp:
                status = st
        except ChildProcessError:
            pass
        ev = parse_xwatch(xlog)
        an = analyse(ev, t0, a.chrome_thresh, a.settle)
        if a.shot_at_paint and not paint_shot_done and "t_first_chrome_paint" in an:
            sh("xwd -root -silent -display %s | convert xwd:- %s" %
               (display, os.path.join(outdir, "shot-at-first-paint.png")))
            paint_shot_done = True
        if "t_settled" in an and time.monotonic() - t0 >= an["t_settled"] + a.settle:
            break
        if a.no_window_ok and time.monotonic() - t0 >= a.no_window_ok and "t_window_mapped" not in an:
            break
        if status is not None and not cg_procs(cg):
            break
    busy1, total1 = cpu_jiffies()
    ev = parse_xwatch(xlog)
    res.update(analyse(ev, t0, a.chrome_thresh, a.settle))
    res["exited_early"] = status is not None and not cg_procs(cg)
    if status is not None:
        res["launcher_exit_status"] = os.waitstatus_to_exitcode(status)
    el = time.monotonic() - t0
    cgc = cg_cpu(cg)
    hz = os.sysconf("SC_CLK_TCK")
    res["other_cpu_load_cores_during_startup"] = round(
        max(0.0, ((busy1 - busy0) / hz - cgc.get("usage_usec", 0) / 1e6) / el), 2) if el > 0 else None

    # ---- idle memory snapshot
    if not res["exited_early"] and a.idle > 0:
        wait = t0 + a.idle - time.monotonic()
        if wait > 0:
            time.sleep(wait)
        res["t_memory_snapshot"] = round(time.monotonic() - t0, 2)
        procs = []
        tot = {"Pss": 0, "Pss_Anon": 0, "Pss_File": 0, "Pss_Shmem": 0, "Rss": 0}
        for p in cg_procs(cg):
            sm = smaps_rollup(p)
            if not sm:
                continue
            kind, argv = proc_kind(p)
            try:
                nthreads = len(os.listdir("/proc/%d/task" % p))
            except OSError:
                nthreads = 0
            procs.append({"pid": p, "kind": kind, "threads": nthreads, "argv": " ".join(argv)[:200],
                          **{k: sm.get(k, 0) for k in tot}})
            for k in tot:
                tot[k] += sm.get(k, 0)
        res["procs_at_idle"] = procs
        res["nprocs_at_idle"] = len(procs)
        res["nthreads_at_idle"] = sum(p["threads"] for p in procs)
        res["pss_total_kb_at_idle"] = tot["Pss"]
        res["pss_anon_kb_at_idle"] = tot["Pss_Anon"]
        res["pss_file_kb_at_idle"] = tot["Pss_File"]
        res["pss_shmem_kb_at_idle"] = tot["Pss_Shmem"]
        res["rss_sum_kb_at_idle"] = tot["Rss"]
        xs = smaps_rollup(xvfb.pid) or {}
        res["xvfb_pss_kb_at_idle"] = xs.get("Pss")
        c = cg_cpu(cg)
        res["cpu_total_at_idle"] = round(c.get("usage_usec", 0) / 1e6, 3)
        if memcg:
            try:
                res["memcg_max_usage_kb"] = int(open(memcg + "/memory.max_usage_in_bytes").read()) // 1024
                res["memcg_usage_kb_at_idle"] = int(open(memcg + "/memory.usage_in_bytes").read()) // 1024
                st = dict(l.split() for l in open(memcg + "/memory.stat"))
                for k in ("cache", "rss", "shmem", "mapped_file"):
                    if k in st:
                        res["memcg_%s_kb_at_idle" % k] = int(st[k]) // 1024
            except OSError:
                pass

    # ---- evidence: screenshot, window tree, properties
    sh("xwd -root -silent -display %s | convert xwd:- %s" %
       (display, os.path.join(outdir, "shot-final.png")))
    open(os.path.join(outdir, "xwininfo.txt"), "w").write(
        sh("xwininfo -display %s -root -tree" % display))
    mainw = [e for e in ev if e["type"] == "MAINWIN"]
    if mainw:
        open(os.path.join(outdir, "xprop-mainwin.txt"), "w").write(
            sh("xprop -display %s -id %s" % (display, mainw[0]["win"])))
    if a.after:
        env2 = dict(os.environ, DISPLAY=display, TBPROBE_OUTDIR=outdir, TBPROBE_RUNDIR=rundir,
                    TBPROBE_PROFILE=profile or "", TBPROBE_HOME=home)
        res["after_output"] = sh(a.after, env=env2)[-4000:]
    if a.hold:
        print("holding: DISPLAY=%s rundir=%s cgroup=%s ; press Enter to tear down" % (display, rundir, cg))
        sys.stdin.readline()

    # ---- teardown
    if a.quit_gracefully:
        # Ask the main window to close with WM_DELETE_WINDOW (tools/xclose.c).
        # Closing the last window makes Firefox quit cleanly: prefs flushed,
        # sqlite WALs checkpointed, startup cache written, lock removed.
        # (SIGTERM is NOT a clean shutdown: tested, it leaves WAL files and
        # .startup-incomplete behind.)
        tq = time.monotonic()
        if mainw:
            sh([XCLOSE, "-d", display, mainw[0]["win"]])
        for _ in range(600):
            if not [p for p in cg_procs(cg) if proc_kind(p)[0] not in ("dbus-daemon", "dbus-launch")]:
                break
            time.sleep(0.05)
        left = [proc_kind(p)[0] for p in cg_procs(cg)]
        res["graceful_quit_ok"] = not [k for k in left if k not in ("dbus-daemon", "dbus-launch")]
        res["graceful_quit_seconds"] = round(time.monotonic() - tq, 2)
        res["procs_left_after_quit"] = left
    try:
        with open(cg + "/cgroup.kill", "w") as f:
            f.write("1")
    except OSError:
        for p in cg_procs(cg):
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass
    for _ in range(100):
        if not cg_procs(cg):
            break
        time.sleep(0.05)
    xw.terminate()
    for h in helpers:
        h.terminate()
    xvfb.terminate()
    for p in [xw, xvfb] + helpers:
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            p.kill()
    for d in (cg, memcg):
        try:
            if d:
                os.rmdir(d)
        except OSError:
            pass
    out_f.close()
    res["loadavg_after"] = loadavg()
    try:
        res["browser_out_lines"] = sum(1 for _ in open(os.path.join(outdir, "browser.out"), errors="replace"))
    except OSError:
        pass
    # ---- keep artefacts
    if a.save_profile and profile and os.path.isdir(profile):
        dst = os.path.join(outdir, "profile-after")
        shutil.rmtree(dst, ignore_errors=True)
        subprocess.call(["cp", "-a", profile, dst])
    if a.save_home:
        dst = os.path.join(outdir, "home-after")
        shutil.rmtree(dst, ignore_errors=True)
        subprocess.call(["cp", "-a", home, dst])
    if a.persist_profile_to and profile:
        shutil.rmtree(a.persist_profile_to, ignore_errors=True)
        subprocess.call(["cp", "-a", profile, a.persist_profile_to])
    if a.strace and os.path.exists(os.path.join(rundir, "strace.txt")):
        shutil.move(os.path.join(rundir, "strace.txt"), os.path.join(outdir, "strace.txt"))
    if not a.keep_rundir:
        shutil.rmtree(rundir, ignore_errors=True)
    else:
        res["rundir"] = rundir
    for name in ("socks.jsonl", "control.jsonl"):
        p = os.path.join(outdir, name)
        if os.path.exists(p):
            res[name.split(".")[0] + "_records"] = sum(1 for _ in open(p))
    json.dump(res, open(os.path.join(outdir, "result.json"), "w"), indent=1, sort_keys=True)
    return res


def summarise(results, keys):
    out = {}
    for k in keys:
        vals = [r[k] for r in results if isinstance(r.get(k), (int, float))]
        if vals:
            out[k] = {"n": len(vals), "median": round(statistics.median(vals), 3),
                      "min": round(min(vals), 3), "max": round(max(vals), 3)}
    return out


SUMMARY_KEYS = ["t_window_mapped", "t_first_chrome_paint", "t_first_content_change",
                "t_first_content_paint", "t_settled",
                "cpu_at_window_mapped", "cpu_at_first_chrome_paint", "cpu_at_settled",
                "nprocs_at_first_chrome_paint", "nprocs_at_idle", "nthreads_at_idle",
                "pss_total_kb_at_idle", "pss_anon_kb_at_idle", "pss_file_kb_at_idle",
                "pss_shmem_kb_at_idle", "xvfb_pss_kb_at_idle", "memcg_max_usage_kb",
                "cpu_total_at_idle", "other_cpu_load_cores_during_startup"]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="sub", required=True)
    r = sub.add_parser("run")
    r.add_argument("--label", required=True)
    r.add_argument("--repeat", type=int, default=1)
    r.add_argument("--install", default=INSTALL)
    r.add_argument("--launcher", choices=("stb", "wrapper", "real"), default="wrapper",
                   help="stb=start-tor-browser --verbose, wrapper=Browser/firefox, real=Browser/firefox.real")
    r.add_argument("--user", default=USER)
    r.add_argument("--runbase", default=RUNBASE)
    r.add_argument("--outdir")
    r.add_argument("--home", help="HOME for the browser (default: fresh dir on tmpfs)")
    r.add_argument("--home-template", help="copy this directory (cp -a) to the fresh HOME before starting")
    r.add_argument("--cwd")
    r.add_argument("--profile", help="use this profile directory (kept between repeats)")
    r.add_argument("--fresh-profile", action="store_true", help="empty --profile before each run")
    r.add_argument("--profile-template", help="copy this directory to the profile before starting")
    r.add_argument("--template-keep-mtime", action="store_true", help="cp -a instead of cp -r")
    r.add_argument("--profile-readonly", action="store_true", help="do not chown the profile to the user")
    r.add_argument("--no-profile-arg", action="store_true", help="do not pass --profile")
    r.add_argument("--env", action="append", default=[], metavar="K=V",
                   help="@SOCKS_UNIX@ @CONTROL_UNIX@ @RUNDIR@ @HOME@ @PROFILE@ @INSTALL@ are substituted")
    r.add_argument("--unset", action="append", default=[])
    r.add_argument("--arg", action="append", default=[], help="extra browser argument")
    r.add_argument("--screen", default="1920x1080x24")
    r.add_argument("--xvfb-arg", action="append", default=[])
    r.add_argument("--wm", help="window manager command to start before the browser")
    r.add_argument("--dbus", choices=("none", "session"), default="none")
    r.add_argument("--socks", choices=("none", "tcp", "unix", "both"), default="none")
    r.add_argument("--socks-mode", choices=("refuse", "hang", "canned"), default="refuse")
    r.add_argument("--socks-port", type=int, default=19150)
    r.add_argument("--socks-embed", action="append", default=[], metavar="URL")
    r.add_argument("--socks-page", help="HTML file served for '/' in canned mode")
    r.add_argument("--control", choices=("none", "tcp", "unix", "both"), default="none")
    r.add_argument("--control-port", type=int, default=19151)
    r.add_argument("--drop", choices=("none", "targeted", "global"), default="none")
    r.add_argument("--idle", type=float, default=15.0, help="seconds after exec for the memory snapshot (0=skip)")
    r.add_argument("--settle", type=float, default=3.0)
    r.add_argument("--timeout", type=float, default=90.0)
    r.add_argument("--no-window-ok", type=float, default=0,
                   help="stop waiting after this many seconds if no window was mapped")
    r.add_argument("--poll-ms", type=int, default=10)
    r.add_argument("--chrome-thresh", type=int, default=8,
                   help="distinct colours in the chrome strips that count as 'painted'")
    r.add_argument("--strace", action="store_true")
    r.add_argument("--strace-set", default="%file,%process,%network,mmap,memfd_create,inotify_add_watch")
    r.add_argument("--chroot", help="run inside this root (see mkroot.py); /proc /sys /dev /tmp are mounted")
    r.add_argument("--chroot-no", default="", help="comma list of proc,sys to leave out")
    r.add_argument("--chroot-mode", choices=("pivot", "chroot"), default="pivot",
                   help="enter the root with pivot_root (default) or plain chroot()")
    r.add_argument("--hide", action="append", default=[], help="mask a path in a private mount namespace")
    r.add_argument("--bind", action="append", default=[], metavar="SRC:DST")
    r.add_argument("--shot-at-paint", action="store_true")
    r.add_argument("--after", help="shell command run (as root) before teardown; gets DISPLAY etc.")
    r.add_argument("--hold", action="store_true")
    r.add_argument("--quit-gracefully", action="store_true")
    r.add_argument("--save-profile", action="store_true")
    r.add_argument("--save-home", action="store_true")
    r.add_argument("--persist-profile-to", help="copy the profile here after the run")
    r.add_argument("--keep-rundir", action="store_true")
    r.add_argument("--pause", type=float, default=1.0, help="seconds between repeats")
    r.add_argument("--nice", type=int, default=0,
                   help="niceness for the browser and Xvfb (negative = shield the measurement from "
                        "unrelated load on a shared machine; recorded in result.json)")
    ra = sub.add_parser("reanalyse", help="recompute the timeline of finished runs from xwatch.log")
    ra.add_argument("dirs", nargs="+")
    ra.add_argument("--chrome-thresh", type=int, default=8)
    a = ap.parse_args()

    if a.sub == "reanalyse":
        for d in a.dirs:
            rj = os.path.join(d, "result.json")
            if not os.path.exists(rj):
                continue
            res = json.load(open(rj))
            for k in [k for k in res if k.startswith(("t_first", "t_settled", "t_window", "cpu_at_"))]:
                del res[k]
            res.update(analyse(parse_xwatch(os.path.join(d, "xwatch.log")), res["t0_monotonic"],
                               a.chrome_thresh, 3.0))
            json.dump(res, open(rj, "w"), indent=1, sort_keys=True)
            print(d, {k: res.get(k) for k in ("t_window_mapped", "t_first_chrome_paint",
                                              "t_first_content_change", "t_first_content_paint",
                                              "t_settled")})
        return

    if os.geteuid() != 0:
        sys.exit("run as root")
    os.makedirs(a.runbase, exist_ok=True)
    results = []
    for i in range(1, a.repeat + 1):
        res = run_once(a, i)
        results.append(res)
        brief = {k: res.get(k) for k in ("t_window_mapped", "t_first_chrome_paint", "t_first_content_paint",
                                         "t_settled", "cpu_at_first_chrome_paint",
                                         "nprocs_at_idle", "pss_total_kb_at_idle", "exited_early",
                                         "other_cpu_load_cores_during_startup", "socks_records")}
        print("[%s #%d] %s" % (a.label, i, json.dumps(brief)), flush=True)
        time.sleep(a.pause)
    summ = summarise(results, SUMMARY_KEYS)
    outdir = os.path.join(a.outdir or LOGS, a.label)
    json.dump({"label": a.label, "n": len(results), "summary": summ,
               "argv": sys.argv}, open(os.path.join(outdir, "summary.json"), "w"), indent=1, sort_keys=True)
    if a.repeat > 1:
        print("== summary %s" % a.label)
        for k, v in summ.items():
            print("  %-40s median %-10s min %-10s max %-10s (n=%d)" % (k, v["median"], v["min"], v["max"], v["n"]))


if __name__ == "__main__":
    main()
