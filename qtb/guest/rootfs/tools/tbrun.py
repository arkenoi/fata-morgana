#!/usr/bin/env python3
"""
tbrun.py - start Tor Browser the way the qtb guest starts it, on this machine,
and record the start.

The root file system the browser sees is assembled in a private mount
namespace: either a read-only overlay of directories (stage directories, the
package pool, extra layers with a seed profile; "--lower", topmost first) or
the erofs image ("--image").  On top of it come the mounts qtb-init makes in
the guest: /proc, /sys, tmpfs on /dev, /tmp and /run, and the two writable
overlays of DESIGN.md section 5 (TorBrowser/Data and /home/user, upper
directories on tmpfs).  The root is entered with pivot_root(), never with
chroot(): a chroot()ed process may not create user namespaces and the
browser's content sandbox would silently lose a layer.

The browser is then executed as uid 1000 exactly as qtb-session does it: cwd
and argv from /etc/qtb/browser.cmd, the environment of DESIGN.md section 5 plus
/etc/qtb/browser.env, DISPLAY=:0.  ":0" inside is an Xvfb on this machine
whose socket is bind-mounted to /tmp/.X11-unix/X0; the network namespace is
private and empty (as in a guest without netvm), so the abstract X socket of
some other display :0 cannot be reached by accident.  Like the guest's X
server, which ships no GLX module (DESIGN.md section 5), the Xvfb runs
without the GLX extension unless --server-glx asks for it.  tor is replaced
by a stub on /run/qtb/socks/socks.sock:
  gate    accept and close at once, what qtb-socks does before activation
  refuse  parse the SOCKS5 request, log the target, answer "refused"
  canned  answer plain HTTP with a fixed page (used for the probe page)
  pool    like gate until the file OUT/activated exists, then like canned: a
          pool member that is handed to a user ("--after" makes the file)
  live    connect to one real host, --live-host, and refuse all others
          (tools/socks_live.py; the one mode that reaches a network)

Timing comes from the X server side (docs/tb-probe/tools/xwatch.c), CPU time
and the process list from a cgroup.  Results go to OUT/result.json next to the
raw logs.  Must run as root.  Standard library only.

Three options make the run resemble a guest of a given size on a given disk.
They use the version 1 "memory" and "blkio" cgroup controllers (mounted at
QTB_CGROUP_MEMORY and QTB_CGROUP_BLKIO, default /sys/fs/cgroup/memory and
/sys/fs/cgroup/blkio):
  --mem-limit-mib N   the browser's processes, the tmpfs pages they write and
                      the page cache their reads fill may use N MiB together;
                      beyond that the kernel drops file pages and finally
                      kills a process, as it would in a guest without swap
  --guest-ram-mib M   /dev/shm, /tmp, /run and the overlay upper directories
                      get the size limits qtb-init gives them in a guest with
                      M MiB (25 %, 15 %, 16 MiB, 35 %)
  --read-mbps R       reads from the image's loop device are throttled to
                      R MB/s (a token bucket on bytes: it stands for a
                      slower disk's transfer rate, not for seek times)
"""
import argparse
import ctypes
import glob
import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import time
import traceback

import memsample
import readlist

HERE = os.path.dirname(os.path.abspath(__file__))
TBPROBE_TOOLS = os.path.normpath(os.path.join(HERE, "..", "..", "..", "docs", "tb-probe", "tools"))
QTB_BUILD = os.environ.get("QTB_BUILD", os.path.expanduser("~/.cache/qtb-build"))
BIN = os.path.join(QTB_BUILD, "rootfs", "bin")
RUNBASE = os.environ.get("QTB_RUNBASE", "/dev/shm/qtb-tbrun")
CG2 = os.environ.get("QTB_CGROUP2", "/sys/fs/cgroup/unified")
MEMCG_ROOT = os.environ.get("QTB_CGROUP_MEMORY", "/sys/fs/cgroup/memory")
BLKCG_ROOT = os.environ.get("QTB_CGROUP_BLKIO", "/sys/fs/cgroup/blkio")

TB_BROWSER = "/opt/tor-browser/Browser"
TB_DATA = TB_BROWSER + "/TorBrowser/Data"
# (name, path) of the writable overlays of DESIGN.md section 5.
OVERLAYS = (("data", TB_DATA), ("home", "/home/user"))
BROWSER_UID = BROWSER_GID = 1000
# DESIGN.md section 5, "exactly this environment".
BASE_ENV = {
    "PATH": "/usr/bin:/bin", "HOME": "/home/user", "USER": "user", "LOGNAME": "user",
    "DISPLAY": ":0", "TOR_PROVIDER": "none",
    "TOR_SOCKS_IPC_PATH": "/run/qtb/socks/socks.sock",
    "DBUS_SESSION_BUS_ADDRESS": "disabled:",
}
DEFAULT_CMD = [TB_BROWSER, "./firefox.real"]
# tmpfs sizes of guest/init/src/qtb-init.c: percent of RAM, and /run in bytes.
GUEST_SHM_PERCENT, GUEST_TMP_PERCENT, GUEST_OVL_PERCENT = 25, 15, 35
GUEST_RUN_BYTES = 16 << 20

STRACE_SET = ("execve,execveat,open,openat,openat2,mmap,chdir,fchdir,stat,lstat,newfstatat,"
              "statx,access,faccessat,faccessat2,readlink,readlinkat,connect,clone,clone3,fork,vfork")

SYS_PIVOT_ROOT = 155     # x86_64
MNT_DETACH = 2

libc = ctypes.CDLL(None, use_errno=True)


def sh(cmd, **kw):
    """Run a command, return its combined output as text."""
    return subprocess.run(cmd, shell=isinstance(cmd, str), stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, check=False, **kw).stdout


def mount(*args):
    subprocess.check_call(["mount"] + list(args))


def build_helpers():
    """Compile the X helpers of the tb-probe tools (they are reused, not copied).
    QTB_X_HELPERS: a directory that has them already, for a machine without gcc."""
    ready = os.environ.get("QTB_X_HELPERS")
    if ready:
        return os.path.join(ready, "xwatch"), os.path.join(ready, "xclose")
    os.makedirs(BIN, exist_ok=True)
    for name in ("xwatch", "xclose"):
        src = os.path.join(TBPROBE_TOOLS, name + ".c")
        dst = os.path.join(BIN, name)
        if not os.path.exists(dst) or os.path.getmtime(dst) < os.path.getmtime(src):
            subprocess.check_call(["gcc", "-O2", "-o", dst, src, "-lX11"])
    return os.path.join(BIN, "xwatch"), os.path.join(BIN, "xclose")


# ------------------------------------------------------------------ helpers
def start_xvfb(screen, glx, extra, outdir):
    """Start Xvfb on a display it picks itself; return (process, display number)."""
    r, w = os.pipe()
    proc = subprocess.Popen(
        ["Xvfb", "-displayfd", str(w), "-screen", "0", screen, "-ac", "-nolisten", "tcp",
         "-nocursor"] + ([] if glx else ["-extension", "GLX"]) + extra,
        pass_fds=(w,), stdout=open(os.path.join(outdir, "xvfb.log"), "w"), stderr=subprocess.STDOUT)
    os.close(w)
    buf = b""
    deadline = time.monotonic() + 20
    while b"\n" not in buf and time.monotonic() < deadline:
        chunk = os.read(r, 16)
        if not chunk:
            break
        buf += chunk
    os.close(r)
    if b"\n" not in buf:
        proc.kill()
        raise RuntimeError("Xvfb did not report a display")
    return proc, int(buf.strip())


def start_stub(mode, sockpath, outdir, a):
    """Start the tor stand-in of a mode on sockpath; return its processes."""
    log = os.path.join(outdir, "socks.jsonl")
    open(log, "w").close()
    others = []
    if mode == "gate":
        cmd = [sys.executable, os.path.join(HERE, "socks_gate.py"), sockpath, log]
    elif mode == "pool":
        # two processes; socks.jsonl has what comes through after activation
        gate = os.path.join(outdir, "activated")
        if os.path.exists(gate):
            os.unlink(gate)
        backend = sockpath + ".backend"
        others = start_stub("canned", backend, outdir, a)
        cmd = [sys.executable, os.path.join(HERE, "socks_gate.py"), sockpath,
               os.path.join(outdir, "gate.jsonl"), "--gate", gate, "--to", backend]
    elif mode == "live":
        cmd = [sys.executable, os.path.join(HERE, "socks_live.py"), sockpath, log, a.live_host]
    else:
        cmd = [sys.executable, os.path.join(TBPROBE_TOOLS, "socks5_logger.py"), "--unix", sockpath,
               "--mode", mode, "--log", log]
        if a.page:
            cmd += ["--page", a.page]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                            stderr=open(os.path.join(outdir, "socks.stderr"), "a"))
    deadline = time.monotonic() + 10
    while not os.path.exists(sockpath):
        if proc.poll() is not None or time.monotonic() > deadline:
            for p in others + [proc]:
                p.kill()
            raise RuntimeError("SOCKS stub did not come up, see socks.stderr")
        time.sleep(0.02)
    return others + [proc]


def cg_cpu(cg):
    out = {}
    try:
        with open(cg + "/cpu.stat") as f:
            for line in f:
                k, v = line.split()
                out[k] = int(v)
    except OSError:
        pass
    return out


def cpu_jiffies():
    with open("/proc/stat") as f:
        v = [int(x) for x in f.readline().split()[1:]]
    return sum(v) - v[3] - v[4]


def parse_xwatch(path):
    events = []
    try:
        f = open(path)
    except OSError:
        return events
    with f:
        for line in f:
            parts = line.split()
            if len(parts) < 2:
                continue
            try:
                ev = {"t": float(parts[0]), "type": parts[1]}
            except ValueError:
                continue
            for kv in parts[2:]:
                k, sep, v = kv.partition("=")
                if sep:
                    ev[k] = v
            events.append(ev)
    return events


def timeline(events, t0, chrome_thresh):
    """Seconds after exec of: window mapped, first chrome paint, first content paint."""
    r = {}

    def cpu(ev):
        return round(int(ev.get("cpu_usec", 0)) / 1e6, 3)

    mainw = [e for e in events if e["type"] == "MAINWIN"]
    if mainw:
        r["t_window_mapped"] = round(mainw[0]["t"] - t0, 4)
        r["cpu_at_window_mapped"] = cpu(mainw[0])
        r["window_id"] = mainw[0].get("win")
        r["window_geom_at_map"] = mainw[0].get("geom")
        conf = [e for e in events if e["type"] == "CONFIGURE" and e.get("win") == mainw[0].get("win")]
        r["window_geom_final"] = conf[-1].get("geom") if conf else mainw[0].get("geom")
    samples = [e for e in events if e["type"] == "SAMPLE"]
    painted = [e for e in samples if int(e["chrome_colors"]) >= chrome_thresh]
    if painted:
        r["t_first_chrome_paint"] = round(painted[0]["t"] - t0, 4)
        r["cpu_at_first_chrome_paint"] = cpu(painted[0])
        r["nprocs_at_first_chrome_paint"] = int(painted[0].get("nprocs", -1))
    content = [e for e in samples if int(e["content_colors"]) >= 3]
    if content:
        r["t_first_content_paint"] = round(content[0]["t"] - t0, 4)
        r["cpu_at_first_content_paint"] = cpu(content[0])
    # "settled": the last time the content band showed something new (the
    # chrome band is useless for this, the caret in the URL bar blinks forever)
    seen, last_new = set(), None
    for e in samples:
        if e["content_hash"] not in seen:
            seen.add(e["content_hash"])
            last_new = e
    if last_new is not None and painted and last_new["t"] >= painted[0]["t"]:
        r["t_settled"] = round(last_new["t"] - t0, 4)
    return r


def evict(paths):
    """Drop the page cache of the given files (and nothing else on the machine)."""
    for p in paths:
        fd = os.open(p, os.O_RDONLY)
        try:
            os.fsync(fd)
            os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
        finally:
            os.close(fd)


def resident_pages(path):
    """(pages in the page cache, pages) of a regular file, via mincore()."""
    size = os.path.getsize(path)
    if size == 0:
        return 0, 0
    fd = os.open(path, os.O_RDONLY)
    try:
        libc.mmap.restype = ctypes.c_void_p
        libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                              ctypes.c_int, ctypes.c_long]
        addr = libc.mmap(None, size, 0, 2, fd, 0)        # PROT_NONE, MAP_PRIVATE
        if addr is None or addr == ctypes.c_void_p(-1).value:
            raise OSError(ctypes.get_errno(), "mmap " + path)
        npages = (size + 4095) // 4096
        vec = (ctypes.c_ubyte * npages)()
        libc.mincore.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
        libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        rc = libc.mincore(addr, size, vec)
        libc.munmap(addr, size)
        if rc != 0:
            raise OSError(ctypes.get_errno(), "mincore " + path)
        return sum(b & 1 for b in vec), npages
    finally:
        os.close(fd)


def resident_report(pid, dest):
    """
    Which pages of which files of the browser's root are in the page cache.
    The files are reached through /proc/PID/root, so this works for a root that
    only exists in the browser's mount namespace.  Meaningful when the root is
    a freshly mounted image: then "resident" means "read during this start".
    """
    root = "/proc/%d/root" % pid
    rows = []
    for top in ("usr", "etc", "opt", "home", "bin", "sbin", "lib", "lib64", "var"):
        base = os.path.join(root, top)
        if os.path.islink(base):
            continue
        for d, _dirs, files in os.walk(base):
            for name in files:
                p = os.path.join(d, name)
                try:
                    if os.path.islink(p) or not stat.S_ISREG(os.lstat(p).st_mode):
                        continue
                    res, total = resident_pages(p)
                except OSError:
                    continue
                if res:
                    rows.append((p[len(root):], res * 4096, total * 4096))
    rows.sort(key=lambda r: -r[1])
    with open(dest, "w") as f:
        f.write("# resident_bytes file_bytes(rounded up to pages) path\n")
        for path, res, total in rows:
            f.write("%d %d %s\n" % (res, total, path))
    return sum(r[1] for r in rows)


# ------------------------------------------------------- inside the namespace
def read_lines(path):
    with open(path) as f:
        return [line.rstrip("\n") for line in f if line.strip()]


def make_mask_layer(maskdir, patterns, lowers):
    """
    A layer of overlayfs whiteouts (character device 0:0) hiding every path of
    the lower layers that matches one of the patterns.  Used to see what the
    browser does when, for example, Mesa is not there.
    """
    hidden = set()
    for low in lowers:
        for pat in patterns:
            for hit in glob.glob(low + pat):
                hidden.add(hit[len(low):])
    for rel in sorted(hidden):
        # a whiteout below an already hidden directory is unnecessary
        if any(rel.startswith(h + "/") for h in hidden):
            continue
        dst = maskdir + rel
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        os.mknod(dst, stat.S_IFCHR | 0o600, os.makedev(0, 0))
    return sorted(hidden)


def throttle_reads(root, blkcg, mbps):
    """
    Limit this process and its children to `mbps` MB/s of reads from the
    block device the file system at `root` is mounted from.
    """
    dev = os.stat(root).st_dev
    with open(blkcg + "/blkio.throttle.read_bps_device", "w") as f:
        f.write("%d:%d %d" % (os.major(dev), os.minor(dev), int(mbps * 1000000)))
    with open(blkcg + "/cgroup.procs", "w") as f:
        f.write(str(os.getpid()))


def tmpfs_size(a, percent):
    """Mount option that bounds a tmpfs as qtb-init would in a guest of --guest-ram-mib."""
    if not a.guest_ram_mib:
        return ""
    return ",size=%d" % (a.guest_ram_mib * 1048576 // 100 * percent)


def assemble_root(a, display, sockdir, ovldir, blkcg):
    """Build the guest's view of the file system under /mnt/root and enter it."""
    flags = os.CLONE_NEWNS | os.CLONE_NEWIPC
    if not a.host_net:
        flags |= os.CLONE_NEWNET
    os.unshare(flags)
    mount("--make-rprivate", "/")
    mount("-t", "tmpfs", "-o", "mode=755", "tbrun", "/mnt")
    root = "/mnt/root"
    os.mkdir(root)
    if a.image:
        mount("-t", "erofs", "-o", "ro,loop", a.image, root)
        if blkcg:
            throttle_reads(root, blkcg, a.read_mbps)
    else:
        layers = [os.path.realpath(x) for x in a.lower]
        for x in layers:
            if ":" in x or "," in x:
                raise RuntimeError("layer path may not contain ':' or ',': " + x)
        if a.mask:
            os.mkdir("/mnt/mask")
            patterns = [p for f in a.mask for p in read_lines(f) if not p.startswith("#")]
            hidden = make_mask_layer("/mnt/mask", patterns, layers)
            with open(os.path.join(a.out, "masked.txt"), "w") as f:
                f.write("\n".join(hidden) + "\n")
            layers.insert(0, "/mnt/mask")
        if len(layers) == 1:
            mount("--bind", layers[0], root)
            mount("-o", "remount,bind,ro", root)
        else:
            mount("-t", "overlay", "-o", "ro,lowerdir=" + ":".join(layers), "overlay", root)

    mount("-t", "proc", "-o", "nosuid,nodev,noexec", "proc", root + "/proc")
    mount("-t", "sysfs", "-o", "ro,nosuid,nodev,noexec", "sysfs", root + "/sys")
    # /dev: the guest has devtmpfs; here a tmpfs with the handful of nodes an
    # unprivileged process can open there, and no /dev/dri.
    mount("-t", "tmpfs", "-o", "mode=755,nosuid", "dev", root + "/dev")
    for node in ("null", "zero", "full", "random", "urandom", "tty"):
        open(root + "/dev/" + node, "w").close()
        mount("--bind", "/dev/" + node, root + "/dev/" + node)
    os.mkdir(root + "/dev/shm")
    mount("-t", "tmpfs", "-o", "mode=1777,nosuid,nodev" + tmpfs_size(a, GUEST_SHM_PERCENT),
          "shm", root + "/dev/shm")
    os.mkdir(root + "/dev/pts")
    mount("-t", "devpts", "-o", "newinstance,ptmxmode=0666,mode=0620", "devpts", root + "/dev/pts")
    os.symlink("pts/ptmx", root + "/dev/ptmx")
    os.symlink("/proc/self/fd", root + "/dev/fd")
    mount("-t", "tmpfs", "-o", "mode=1777,nosuid,nodev" + tmpfs_size(a, GUEST_TMP_PERCENT),
          "tmp", root + "/tmp")
    os.mkdir(root + "/tmp/.X11-unix")
    os.chmod(root + "/tmp/.X11-unix", 0o1777)
    open(root + "/tmp/.X11-unix/X0", "w").close()
    mount("--bind", "/tmp/.X11-unix/X%d" % display, root + "/tmp/.X11-unix/X0")
    mount("-t", "tmpfs", "-o", "mode=755,nosuid,nodev" +
          (",size=%d" % GUEST_RUN_BYTES if a.guest_ram_mib else ""), "run", root + "/run")
    os.makedirs(root + "/run/qtb/socks")
    os.makedirs(root + "/run/qtb/ovl")
    mount("--bind", sockdir, root + "/run/qtb/socks")
    if a.guest_ram_mib:
        # As in the guest: a tmpfs of its own with a size limit.  It exists
        # only in this namespace; the parent looks at it through /proc.
        mount("-t", "tmpfs", "-o", "mode=700,nosuid,nodev" + tmpfs_size(a, GUEST_OVL_PERCENT),
              "ovl", root + "/run/qtb/ovl")
    else:
        # The upper directories live on a tmpfs of the host so that they can
        # be inspected and saved after the browser's namespace is gone.
        mount("--bind", ovldir, root + "/run/qtb/ovl")
    if not a.no_overlay:
        for name, path in a.overlays:
            st = os.stat(root + path)
            upper = "%s/run/qtb/ovl/%s/upper" % (root, name)
            work = "%s/run/qtb/ovl/%s/work" % (root, name)
            os.makedirs(upper)
            os.makedirs(work)
            os.chown(upper, st.st_uid, st.st_gid)
            os.chmod(upper, stat.S_IMODE(st.st_mode))
            opts = "lowerdir=%s,upperdir=%s,workdir=%s" % (root + path, upper, work)
            mount("-t", "overlay", "-o", ",".join([opts] + a.overlay_opt), "overlay", root + path)
    os.chdir(root)
    if libc.syscall(SYS_PIVOT_ROOT, b".", b".") != 0:
        raise OSError(ctypes.get_errno(), "pivot_root")
    if libc.umount2(b".", MNT_DETACH) != 0:
        raise OSError(ctypes.get_errno(), "umount2")
    os.chdir("/")


def prefetch(listfile):
    """What qtb-init's page-cache warmer does: read the listed files in order."""
    readlist.read_list("", listfile)


def child_main(a, display, sockdir, ovldir, cg, memcg, blkcg, ready_w, go_r):
    """Runs in the forked child: build the root, drop privileges, exec the browser."""
    # opened now: after pivot_root the host's cgroup tree is out of reach
    cg_fd = os.open(cg + "/cgroup.procs", os.O_WRONLY)
    out = os.open(os.path.join(a.out, "browser.out"), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    if memcg:
        # from here on: the tmpfs pages and the page cache of this start are
        # charged to the browser, as they would be RAM of its guest
        with open(memcg + "/cgroup.procs", "w") as f:
            f.write(str(os.getpid()))
    assemble_root(a, display, sockdir, ovldir, blkcg)
    cmd = read_lines(a.cmd_file) if os.path.exists(a.cmd_file) else DEFAULT_CMD
    cwd, argv = cmd[0], cmd[1:] + a.arg
    env = dict(BASE_ENV)
    if os.path.exists(a.env_file):
        for line in read_lines(a.env_file):
            k, _, v = line.partition("=")
            env[k] = v
    for kv in a.env:
        k, _, v = kv.partition("=")
        env[k] = v
    if a.prefetch:
        # started by root before the session, as in the guest; it stays outside
        # the browser's cgroup so that its CPU time is not charged to the browser
        if os.fork() == 0:
            try:
                prefetch(a.prefetch)
            finally:
                os._exit(0)
        time.sleep(a.prefetch_lead)
    os.write(cg_fd, str(os.getpid()).encode())
    os.close(cg_fd)
    os.setsid()
    null = os.open("/dev/null", os.O_RDONLY)
    os.dup2(null, 0)
    os.dup2(out, 1)
    os.dup2(out, 2)
    os.setgroups([])
    os.setresgid(BROWSER_GID, BROWSER_GID, BROWSER_GID)
    os.setresuid(BROWSER_UID, BROWSER_UID, BROWSER_UID)
    os.umask(0o022)
    os.chdir(cwd)
    os.write(ready_w, json.dumps({"cwd": cwd, "argv": argv, "env": env}).encode() + b"\n")
    os.read(go_r, 1)
    os.execve(argv[0], argv, env)


# ------------------------------------------------------------------ the run
def run(a):
    os.makedirs(a.out, exist_ok=True)
    xwatch, xclose = build_helpers()
    rundir = os.path.join(RUNBASE, "%s-%d" % (a.label, os.getpid()))
    sockdir, ovldir = rundir + "/socks", rundir + "/ovl"
    os.makedirs(sockdir)
    os.makedirs(ovldir)
    os.chmod(RUNBASE, 0o755)
    cg = os.path.join(CG2, "qtb-tbrun-%d" % os.getpid())
    os.mkdir(cg)
    memcg = blkcg = None
    if a.memcg:
        memcg = os.path.join(MEMCG_ROOT, "qtb-tbrun-%d" % os.getpid())
        os.mkdir(memcg)
        if a.mem_limit_mib:
            with open(memcg + "/memory.limit_in_bytes", "w") as f:
                f.write(str(a.mem_limit_mib * 1048576))
    if a.read_mbps:
        blkcg = os.path.join(BLKCG_ROOT, "qtb-tbrun-%d" % os.getpid())
        os.mkdir(blkcg)
    res = {"label": a.label, "argv": sys.argv, "lower": a.lower, "image": a.image, "server_glx": a.server_glx,
           "date_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "loadavg_before": open("/proc/loadavg").read().split()[:3]}
    procs = []
    pid = 0
    strace = None
    try:
        xvfb, display = start_xvfb(a.screen, a.server_glx, a.xvfb_arg, a.out)
        procs.append(xvfb)
        res["host_display"] = display
        open(os.path.join(a.out, "socks.stderr"), "w").close()
        procs += start_stub(a.socks, sockdir + "/socks.sock", a.out, a)
        os.chmod(sockdir + "/socks.sock", 0o666)

        ready_r, ready_w = os.pipe()
        go_r, go_w = os.pipe()
        pid = os.fork()
        if pid == 0:
            try:
                os.close(ready_r)
                os.close(go_w)
                child_main(a, display, sockdir, ovldir, cg, memcg, blkcg, ready_w, go_r)
            except BaseException:           # noqa: B902 - report, then die without unwinding
                os.write(2, ("tbrun child failed:\n" + traceback.format_exc()).encode())
            finally:
                os._exit(127)
        os.close(ready_w)
        os.close(go_r)
        with os.fdopen(ready_r) as f:
            line = f.readline()
        if not line:
            raise RuntimeError("the child died while assembling the root (see messages above)")
        res.update(json.loads(line))

        if a.strace:
            strace = subprocess.Popen(
                ["strace", "-f", "-y", "-ttt", "-s", "4096", "-e", "trace=" + STRACE_SET,
                 "-e", "signal=none", "-o", a.strace, "-p", str(pid)],
                stdout=subprocess.DEVNULL, stderr=open(os.path.join(a.out, "strace.stderr"), "w"))
            deadline = time.monotonic() + 10
            while "TracerPid:\t0" in open("/proc/%d/status" % pid).read():
                if time.monotonic() > deadline:
                    raise RuntimeError("strace did not attach")
                time.sleep(0.01)
        if a.evict:
            evict(a.evict)
        xlog = os.path.join(a.out, "xwatch.log")
        xw = subprocess.Popen([xwatch, "-d", ":%d" % display, "-i", "10", "-t", str(a.timeout + 60),
                               "-c", cg], stdout=open(xlog, "w"), stderr=subprocess.STDOUT)
        procs.append(xw)
        while not os.path.getsize(xlog):
            if xw.poll() is not None:
                raise RuntimeError("xwatch failed")
            time.sleep(0.01)

        busy0 = cpu_jiffies()
        t0 = time.monotonic()
        os.write(go_w, b"x")
        res["t0_monotonic"] = t0

        # ---- wait until the window is up and the content stopped changing
        deadline = t0 + a.timeout
        exited = False
        tl = {}
        while time.monotonic() < deadline:
            time.sleep(0.05)
            if not memsample.browser_procs(cg):
                exited = True
                break
            tl = timeline(parse_xwatch(xlog), t0, a.chrome_thresh)
            if "t_settled" in tl and time.monotonic() - t0 >= tl["t_settled"] + a.settle:
                break
        elapsed = time.monotonic() - t0
        own = cg_cpu(cg).get("usage_usec", 0) / 1e6
        res["other_load_cores"] = round(max(0.0, ((cpu_jiffies() - busy0) / os.sysconf("SC_CLK_TCK") - own)
                                            / elapsed), 2)
        res["exited_early"] = exited

        # ---- idle: memory, screenshot, optional interaction
        if not exited:
            wait = t0 + a.idle - time.monotonic()
            if wait > 0:
                time.sleep(wait)
            tl = timeline(parse_xwatch(xlog), t0, a.chrome_thresh)
            res["t_snapshot"] = round(time.monotonic() - t0, 2)
            res["cpu_total_at_snapshot"] = round(cg_cpu(cg).get("usage_usec", 0) / 1e6, 3)
            if a.after:
                env = dict(os.environ, DISPLAY=":%d" % display, QTB_WIN=tl.get("window_id", ""),
                           QTB_OUT=a.out, QTB_BROWSER_PID=str(pid), QTB_CG=cg, QTB_MEMCG=memcg or "")
                res["after_output"] = sh(a.after, env=env)[-4000:]
            plist, total = memsample.pss(cg)
            res["procs"] = plist
            res["nprocs"] = len(plist)
            res["pss_kb"] = total["Pss"]
            res["pss_anon_kb"] = total["Pss_Anon"]
            res["pss_file_kb"] = total["Pss_File"]
            res["pss_shmem_kb"] = total["Pss_Shmem"]
            if memcg:
                res["memcg"] = memsample.memcg_stats(memcg)
            res["xvfb_pss_kb"] = (memsample.smaps_rollup(xvfb.pid) or {}).get("Pss")
            # with --guest-ram-mib the upper directories are on a tmpfs of the
            # browser's namespace, reachable while its first process lives
            ovlview = "/proc/%d/root/run/qtb/ovl" % pid if a.guest_ram_mib else ovldir
            res["ovl_upper_kb"] = {}
            for n, _p in a.overlays:
                du = sh(["du", "-sk", "%s/%s/upper" % (ovlview, n)]).split()
                if du and du[0].isdigit():
                    res["ovl_upper_kb"][n] = int(du[0])
            if a.evict:
                # what came back into the page cache since the eviction: the
                # bytes this start read from the disk (read-ahead included)
                res["read_from_disk_bytes"] = sum(resident_pages(p)[0] * 4096 for p in a.evict)
            if a.resident:
                res["resident_bytes"] = resident_report(pid, a.resident)
            sh("xwd -root -silent -display :%d | convert xwd:- %s"
               % (display, shlex.quote(os.path.join(a.out, "shot.png"))))
        res.update(tl)

        # ---- quit: WM_DELETE_WINDOW is the clean way (docs/tb-probe, section 2)
        if not exited and not a.kill and tl.get("window_id"):
            tq = time.monotonic()
            sh([xclose, "-d", ":%d" % display, tl["window_id"]])
            while memsample.browser_procs(cg) and time.monotonic() - tq < 30:
                time.sleep(0.05)
            res["clean_quit"] = not memsample.browser_procs(cg)
            res["quit_seconds"] = round(time.monotonic() - tq, 2)
    finally:
        try:
            with open(cg + "/cgroup.kill", "w") as f:
                f.write("1")
        except OSError:
            for p in memsample.cg_procs(cg):
                os.kill(p, signal.SIGKILL)
        if pid:
            try:
                _, status = os.waitpid(pid, 0)
                res["exit_status"] = os.waitstatus_to_exitcode(status)
            except ChildProcessError:
                pass
        deadline = time.monotonic() + 10
        while memsample.cg_procs(cg) and time.monotonic() < deadline:
            time.sleep(0.05)
        if strace:
            try:
                strace.wait(20)
            except subprocess.TimeoutExpired:
                strace.terminate()
        for p in reversed(procs):
            p.terminate()
        for p in procs:
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
        for d in (cg, memcg, blkcg):
            try:
                if d:
                    os.rmdir(d)
            except OSError:
                pass
        if a.save_ovl:
            shutil.rmtree(a.save_ovl, ignore_errors=True)
            os.makedirs(a.save_ovl)
            for name, _path in a.overlays:
                if os.path.isdir("%s/%s/upper" % (ovldir, name)):
                    subprocess.check_call(["cp", "-a", "%s/%s/upper" % (ovldir, name),
                                           os.path.join(a.save_ovl, name)])
        shutil.rmtree(rundir, ignore_errors=True)
    try:
        with open(os.path.join(a.out, "socks.jsonl")) as f:
            res["socks_connections"] = sum(1 for _ in f)
    except OSError:
        pass
    with open(os.path.join(a.out, "result.json"), "w") as f:
        json.dump(res, f, indent=1, sort_keys=True)
    brief = {k: res.get(k) for k in ("t_window_mapped", "t_first_chrome_paint", "t_first_content_paint",
                                     "cpu_at_first_chrome_paint", "cpu_total_at_snapshot", "nprocs",
                                     "pss_kb", "clean_quit", "exited_early", "other_load_cores",
                                     "socks_connections")}
    print("[%s] %s" % (a.label, json.dumps(brief)), flush=True)
    return 0 if ("t_window_mapped" in res or a.no_window_ok) else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--label", required=True)
    ap.add_argument("--out", required=True, help="directory for result.json and logs")
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--lower", action="append", help="read-only layer of the root, topmost first")
    src.add_argument("--image", help="erofs image to use as the root")
    ap.add_argument("--mask", action="append", default=[], metavar="FILE",
                    help="file with absolute glob patterns to hide from the root (layers only)")
    ap.add_argument("--no-overlay", action="store_true", help="leave Data and /home/user read-only")
    ap.add_argument("--overlay-opt", action="append", default=[], metavar="OPTION",
                    help="experiment: one more mount option for the writable overlays, e.g. metacopy=on")
    ap.add_argument("--rw", action="append", default=[], metavar="PATH",
                    help="experiment: one more writable overlay, on this path of the root")
    ap.add_argument("--cmd-file", default="/etc/qtb/browser.cmd", help="path inside the root")
    ap.add_argument("--env-file", default="/etc/qtb/browser.env", help="path inside the root")
    ap.add_argument("--arg", action="append", default=[], help="extra browser argument")
    ap.add_argument("--env", action="append", default=[], metavar="K=V", help="experiment override")
    ap.add_argument("--socks", choices=("gate", "refuse", "canned", "pool", "live"), default="gate")
    ap.add_argument("--live-host", metavar="HOST:PORT", help="live mode: the only target that is connected to")
    ap.add_argument("--page", help="canned mode: HTML file served for '/'")
    ap.add_argument("--screen", default="1920x1080x24")
    ap.add_argument("--xvfb-arg", action="append", default=[])
    ap.add_argument("--server-glx", action="store_true",
                    help="let the X server offer GLX, as an ordinary desktop's does (the guest's does not)")
    ap.add_argument("--memcg", action="store_true",
                    help="account the browser's memory in a memory cgroup (result key 'memcg')")
    ap.add_argument("--mem-limit-mib", type=int, default=0, metavar="N",
                    help="limit that memory cgroup to N MiB (implies --memcg)")
    ap.add_argument("--guest-ram-mib", type=int, default=0, metavar="M",
                    help="bound the tmpfs mounts as qtb-init does in a guest with M MiB")
    ap.add_argument("--read-mbps", type=float, default=0.0, metavar="R",
                    help="throttle reads from the image's block device to R MB/s (needs --image)")
    ap.add_argument("--host-net", action="store_true", help="do not unshare the network namespace")
    ap.add_argument("--strace", metavar="FILE", help="trace file-related system calls into FILE")
    ap.add_argument("--prefetch", metavar="LIST", help="path inside the root of a prefetch list to read "
                    "in the background, as qtb-init does")
    ap.add_argument("--prefetch-lead", type=float, default=0.0,
                    help="seconds the prefetcher runs before the browser is executed")
    ap.add_argument("--evict", action="append", default=[], metavar="HOSTFILE",
                    help="drop this file's page cache right before the start")
    ap.add_argument("--resident", metavar="FILE", help="write per-file page-cache residency at idle")
    ap.add_argument("--idle", type=float, default=15.0, help="seconds after exec of the snapshot")
    ap.add_argument("--settle", type=float, default=3.0)
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument("--chrome-thresh", type=int, default=8)
    ap.add_argument("--after", help="shell command run at idle with DISPLAY, QTB_WIN, QTB_OUT set")
    ap.add_argument("--kill", action="store_true", help="kill instead of closing the window")
    ap.add_argument("--no-window-ok", action="store_true", help="exit 0 even if no window appeared")
    ap.add_argument("--save-ovl", metavar="DIR", help="copy the overlay upper directories here")
    a = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("tbrun.py must run as root")
    for pat in a.mask:
        if not os.path.exists(pat):
            sys.exit("mask file not found: " + pat)
    if a.mem_limit_mib:
        a.memcg = True
    if a.read_mbps and not a.image:
        sys.exit("--read-mbps needs --image: only a block device can be throttled")
    if (a.socks == "live") != bool(a.live_host):
        sys.exit("--socks live and --live-host belong together")
    if a.guest_ram_mib and a.save_ovl:
        sys.exit("--guest-ram-mib keeps the overlays inside the browser's namespace: --save-ovl cannot be used with it")
    for needed, root in ((a.memcg, MEMCG_ROOT), (a.read_mbps, BLKCG_ROOT)):
        if needed and not os.path.exists(root + "/cgroup.procs"):
            sys.exit("no version 1 cgroup controller at %s (see QTB_CGROUP_MEMORY, QTB_CGROUP_BLKIO)" % root)
    a.out = os.path.abspath(a.out)
    # A standard overlay inside an extra one is dropped: it is writable
    # already, and the kernel refuses a third level of stacking.
    a.overlays = [("rw%d" % i, path) for i, path in enumerate(a.rw)] + [
        (name, path) for name, path in OVERLAYS
        if not any(path == rw or path.startswith(rw + "/") for rw in a.rw)]
    if a.strace:
        a.strace = os.path.abspath(a.strace)
    if a.image:
        a.image = os.path.abspath(a.image)
    os.makedirs(RUNBASE, exist_ok=True)
    sys.exit(run(a))


if __name__ == "__main__":
    main()
