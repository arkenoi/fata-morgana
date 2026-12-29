# guest/init: PID 1 and session supervisor of the launcher guest

Six small static programs (C, musl, no dependency on anything in the image
except the external commands named below). They implement sections 3, 4, 6
and 8 of `DESIGN.md` and the interfaces listed in its section 11.

| Installed as | Source | What it does |
|---|---|---|
| `/sbin/init` | `src/qtb-init.c` | PID 1: mounts, device permissions, starts and supervises everything, activation gate, power-off |
| `/usr/lib/qtb/qtb-session` | `src/qtb-session.c`, `src/x11.c` | uid 1000: waits until the GUI agent has started, connects to X, starts the browser, detects its window and quiescence, reports readiness, stays with the browser when it restarts itself |
| `/usr/lib/qtb/qtb-ready` | `src/qtb-ready.c`, `src/qdb.c` | blocks until the session is ready or failed; also `qubes.WaitForRunningSystem`, `qubes.WaitForSession` |
| `/usr/lib/qtb/qtb-rpc` | `src/qtb-rpc.c`, `src/net.c`, `src/qdb.c` | the other qrexec services, selected by the name it is called under |
| `/sbin/poweroff` | `src/poweroff.c` | what the kernel executes for `xl shutdown` / `qvm-shutdown` |
| `/usr/bin/logger` | `src/logger.c` | stub for the `logger` the qrexec agent forks for every service call |

Shared code: `src/common.c` (log lines, small file helpers, running a command
with a deadline), `src/qdb.c` (parser and writer for the qubesdb snapshot, base64),
`src/net.c` (rtnetlink), `src/x11.c` (the few X11 requests the session needs).

## Build

    QTB_BUILD=/path/outside/the/repo ./build.sh        # ./build.sh clean removes the output

Needs `musl-tools`, `gcc`, `linux-libc-dev` (kernel user-space headers; only
`linux/`, `asm/`, `asm-generic/` are made visible to musl-gcc). Every program
is compiled with `-O2 -Wall -Wextra -Werror` plus the warning and hardening
flags at the top of `build.sh`, linked `-static-pie` with full RELRO, and
checked to be static. `_FORTIFY_SOURCE` is not set: musl has no fortified
wrappers.

Output:

* `$QTB_BUILD/init/bin/` the programs, `$QTB_BUILD/init/MANIFEST` tool
  versions and SHA-256 of each program;
* `$QTB_BUILD/stage/30-init/` the files at their final paths. All are
  `root:root`, programs 0755, so `$QTB_BUILD/stage/30-init.perms` is empty.
  The nine service files in `etc/qubes-rpc/` are symbolic links to
  `/usr/lib/qtb/qtb-ready` and `/usr/lib/qtb/qtb-rpc`. The stage is made
  next to the old one and swapped in as a whole by `../swap-stage.sh`, under
  `$QTB_BUILD/stage.lock` (`../rootfs/README.md`, "Stage lock"); `clean`
  takes the lock as well. `test/stage-swap-check.sh init` (top of the
  repository) tests this.

Built with musl 1.2.4 and gcc 13.3 the programs are 22 to 78 KiB each.

## What qtb-init does

In this order; nothing in it waits for a child without a deadline.

1. Refuses to run unless it is PID 1. Opens `/dev/console` (mounts devtmpfs
   first if the kernel did not), logs `init start`, sets `no_new_privs` (it is
   inherited by every process of the guest), umask 022, `RLIMIT_NOFILE`
   1024/524288, takes SIGCHLD/SIGTERM/SIGINT through a signalfd.
2. Mounts (all `nosuid`; all but `/dev/pts` also `nodev`; `/proc`, `/sys`,
   `/dev/pts` also `noexec`):

   | Mount point | Type | Limit |
   |---|---|---|
   | `/proc`, `/sys` | proc, sysfs | |
   | `/dev/pts` | devpts `mode=0620,ptmxmode=0666` | |
   | `/dev/shm` | tmpfs 1777 | 25 % of RAM |
   | `/tmp` | tmpfs 1777 | 15 % of RAM |
   | `/run` | tmpfs 0755 | 16 MiB |
   | `/run/qtb/ovl` | tmpfs 0700 | 35 % of RAM: everything the browser writes to its profile, caches and home |
   | `/run/qtb/session` | tmpfs 0755 of the browser user, also `noexec` | 1 MiB and 256 inodes: the readiness markers and the keyboard hook's record |
   | `/run/qtb/socks` | tmpfs 0755 of qtbnet, also `noexec` | 1 MiB and 256 inodes: qtb-socks's socket |
   | `/run/qtb/log` | tmpfs 0700 of root, also `noexec` | 4 MiB and 256 inodes: the daemons' output |
   | `/run/qtb/xorg` | tmpfs 0750 of qtbx, also `noexec` | 4 MiB and 256 inodes: the X server's log (`qubes-run-xorg` finds the directory and sets the same owner and mode) |

   tmpfs pages are allocated on use; the limits are caps, not reservations,
   and together they are below RAM (75 % + 26 MiB). The last four are the
   directories below `/run` that somebody else than root writes to, or
   whose content grows with what somebody else does. As mounts of their
   own, filling them (with bytes or with empty files) takes nothing from
   `/run`, where PID 1 writes the gate and the snapshot and the daemons
   keep their sockets. `log` is one of them although only root can write
   there: what the daemons print is partly up to others. The GUI agent as
   upstream has it logs text chosen by any X client (below, "Tests"); the
   patched one of stage `20-agents` no longer does, but still prints a line
   for some events a client can cause. If one of these mounts
   fails (`init error what=mount-failed target=...`) the plain directory on
   `/run` is used, without the bound. qtb-init tries a
   `trusted.` extended attribute on the overlay tmpfs; if the kernel has no
   `CONFIG_TMPFS_XATTR`, `init warn what=tmpfs-without-xattr errno=95
   effect=overlay-cannot-remove-image-directories` says so (see step 6 and
   "Known limits"). Directories:
   `/tmp/.X11-unix` root 1777; `/run/qubes` root:qubes 0750;
   `/run/qtb` root 0755; `/run/qtb/session` user 0755 (the root of its
   tmpfs); `/run/qtb/socks` qtbnet 0755; `/run/qtb/xorg` qtbx 0750;
   `/run/qtb/log` and `/run/qtb/ovl` root 0700.
3. Debug mode if `qtb.debug` is on the kernel command line (creates
   `/run/qtb/debug`). Options there count only as whole words
   (`qtb.debug=1` or `xqtb.debug` is another option); the first 4095 bytes
   are looked at.

   Hardening sysctls, before any other program runs:

   | Below `/proc/sys` | Value | Effect |
   |---|---|---|
   | `fs/protected_symlinks`, `fs/protected_hardlinks` | 1 | links planted in `/tmp` or `/dev/shm` are not followed, links to files of others not made |
   | `fs/protected_regular`, `fs/protected_fifos` | 2 | opening somebody else's file or fifo there with `O_CREAT` is refused, for root too |
   | `kernel/kptr_restrict` | 2 | kernel addresses read as 0, for root too |
   | `kernel/dmesg_restrict` | 1 | the kernel log is root's |
   | `net/core/bpf_jit_harden` | 2 | constants in compiled BPF programs are blinded, for everybody's programs. Unprivileged code can load classic BPF (socket and seccomp filters), which the kernel compiles, and choose the constants in it |

   One that this kernel does not have is mentioned in debug mode only (`init
   sysctl-missing name=`); any other failure is a warning (`init warn
   what=sysctl-failed name= errno=`) and the start goes on.

   Host name `host`. Owner and mode of the nodes in `/dev/xen` (see "Who may
   use the Xen devices").
4. Starts `/usr/lib/qubes/qrexec-agent --no-fork-server` (root) and logs
   `init qrexec-agent-started`: first, because dom0 waits for nothing else.
   The option (present in release4.3, agent 4.3.15) skips the connection to
   a fork server this image does not have, which the agent would otherwise
   try for every call.
5. Forks the page-cache warmer (uid 1000; reads the files of
   `/etc/qtb/prefetch.list` front to back; a missing list or file is not an
   error). Not with `qtb.prefetch=0` on the kernel command line, which is
   there for comparing starts with and without it (debug mode logs `init
   prefetch-off`).
6. Mounts the two overlays (lower: the read-only directory, upper and work
   directory on `/run/qtb/ovl/<data|home>/`, upper directory with the owner
   and mode of the lower one) on
   `/opt/tor-browser/Browser/TorBrowser/Data` and `/home/user`. If the
   tmpfs stores extended attributes the options `redirect_dir=on,metacopy=on`
   are added: directories of the image can then be removed and renamed, and
   a change of owner or mode does not copy the file's data. If the kernel
   refuses the options, `init warn what=overlay-features-refused name=...
   errno=... using=plain-overlay` and the overlay is mounted without them;
   without extended attributes they are not asked for (the kernel would
   drop them silently). Debug mode logs `init overlay name= redirect_dir=
   metacopy=`.
7. Runs `/usr/bin/qubesdb-daemon 0` and waits at most 30 s for it to return,
   logs `init qubesdb-synced ms=<n>`; runs `/usr/bin/qubesdb-multiread /`
   (10 s limit), parses it, writes `/run/qtb/qdb`. A value of
   `/vm-config/qtb-ready-timeout` outside 1..86400 is reported (`init warn
   what=bad-qtb-ready-timeout using=default`). If either step fails or
   times out it says so (`init warn what=timeout waiting=qubesdb-daemon ...
   using=defaults`) and continues with the defaults: screen 1920x1080, GUI
   domain 0, mode `mux`.
8. Credits the decoded `/qubes-random-seed` to the kernel RNG
   (`RNDADDENTROPY`, 8 bits per byte) and removes the key from qubesdb in the
   background (`/usr/bin/qubesdb-rm`, optional). Shifts `CLOCK_REALTIME` by a
   uniform random offset in [-1 s, +1 s] in nanosecond steps, drawn with
   `getrandom()` by rejection sampling; if the kernel RNG is not ready within
   3 s the offset is skipped with a warning. The amount is not logged
   (`DESIGN.md` section 8 has the reason for the range).
9. Starts an inotify watch on `/run/qubes`, then `/usr/bin/qubes-gui -d <xid>`
   (root; `W`, `H`, `DISPLAY=:0` in the environment), logs
   `init gui-agent-started`.
10. Starts `/usr/lib/qtb/qtb-socks -m <mode> [-H <gateway> -P <port>] [-v]` as
    qtbnet (991:991, groups 98 and 990). `-H` and `-P` are given in mode
    `tcp` only, from `/qubes-gateway` and `/vm-config/qtb-socks-port`
    (default 9150); `-v` in debug mode. The directory of its gate file,
    `/run/qtb` (root, 0755), exists since step 2.
11. Brings `lo` up. Mode `tcp` only: address `/32` on `eth0`, permanent
    neighbour entry for the gateway (`fe:ff:ff:ff:ff:ff`, the MAC of every Xen
    network backend), link up, host route to the gateway. No default route, no
    DNS. If `eth0` does not exist yet, the uplink service is started in the
    background instead of waiting. In the other modes nothing is configured;
    if qubesdb has `/qubes-ip` anyway: `init warn
    what=netvm-attached-but-unused`.
12. Starts `/usr/lib/qtb/qtb-session` as user (1000:1000, no groups).
13. Main loop: reaps every child; follows `/run/qubes/gui-agent.status`
    (below); restarts `qrexec-agent` and `qtb-socks` if they end (100 ms, doubling up to
    5 s, reset after 10 s of running); powers off when the session ends
    (`init poweroff reason=session-exit status=<n>`), when `qubes-gui` ends
    (`reason=gui-agent-exit ...`; the agent exits when Xorg dies), on
    SIGTERM/SIGINT (`reason=signal-<n>`), or on a fatal error
    (`reason=fatal-...`). When the session ends with a non-zero status or the
    GUI agent ends, the last lines of the daemons' logs are first copied to
    the console as `init log src=<daemon> text=<line>`.

Output of the daemons goes to `/run/qtb/log/<name>.log` (root only), in debug
mode to the console. Every child gets `/dev/null` as stdin, its own session,
cwd `/`, umask 022 and a fixed environment: `PATH` (`/usr/sbin:/usr/bin:/sbin:/bin`
for root, `/usr/bin:/bin` otherwise), `HOME`, `USER`, `LOGNAME`, and for the
session and the hook `DISPLAY=:0`. Privileges are dropped with
`setgroups`/`setgid`/`setuid` before `execve`; all other descriptors of PID 1
are close-on-exec.

### The GUI agent's status file

`/run/qubes` is closed to the browser user, so qtb-init passes on the two
things in `/run/qubes/gui-agent.status` that others wait for:

* The first time the file reads `started` or `connected`: logs `init
  gui-started` and creates `/run/qtb/gui-started` (root, 0644, empty).
  The agent writes `started` after it selected the events of the root
  window; an X client that connects earlier can map a window the agent
  never learns about, which is why qtb-session waits for this file.
* The first time it reads `connected` (a GUI daemon has done its
  handshake): creates `/run/qtb/activated` (root, 0644; the gate qtb-socks
  waits for) and logs `init activated`. Then it runs `/usr/bin/qubesdb-read
  /keyboard-layout` (2 s limit): a preloaded disposable may be used long
  after its boot and under another layout. A different value, or a key
  that is gone, is put into `/run/qtb/qdb` and logged as `init
  keyboard-layout changed=1 value=<v> ms=<n>`; an unchanged value is logged
  in debug mode only (`changed=0`); a failed or late read leaves the
  snapshot alone (`init warn what=timeout|read-failed waiting=qubesdb-read
  ... using=boot-keyboard-layout`). Last it runs `/usr/lib/qtb/on-activated`
  as user with `DISPLAY=:0`, without waiting for it.

Both happen once: the gate is one-way, and a GUI daemon that reconnects
later does not cause a second read or hook run.

### Who may use the Xen devices

The kernel runs with `xen_privcmd.unrestricted`, so the nodes are given out
one by one, by groups the image has anyway:

| Node | Owner, mode | For |
|---|---|---|
| `gntalloc` | root:qtbx 0660 | the X server (its video driver shares window contents through it; the only Xen device it opens) and vchan servers |
| `evtchn`, `xenbus`, `privcmd`, `hypercall` | root:qubes 0660 | the rest of what `qrexec-client-vm` needs |
| `gntdev` and any node not named here | root 0600 | vchan clients, which are root's agents |

The X server runs as qtbx (990:990) without supplementary group (stage
`20-agents`); qtb-socks as qtbnet with groups qubes and qtbx, because
`qrexec-client-vm` is a vchan server (grant allocator, event channel,
xenstore) and the Qubes vchan library also opens the hypercall interface
(`xc_interface_open`, to ask whether the peer domain is alive). privcmd
can therefore not be taken from qtbnet without changing that library. The
browser user is in neither group. What each identity opens was traced on
the Xen bench (`guest/agents/README.md`).

### `/run/qtb/qdb`

Mode 0644, one `key=value` line per key, in the order qubesdb returned them,
key without the leading slash (as `qubesdb-multiread` prints it), value
exactly as that program printed it (its `\xNN` escapes are kept). Only the
keys of the interface list and everything below `/vm-config/` are written;
`/qubes-random-seed` never is. The file is replaced by renaming a complete
new one over it, at boot and again at activation when `/keyboard-layout`
changed: a reader sees the old or the new content, never half of one.
The readers in this directory accept keys with or without the slash.
Example from the Xen bench:

    qubes-gui-domain-xid=0
    keyboard-layout=us++
    vm-config/qtb-screen=1280x800

## qtb-session

As in `DESIGN.md` section 4, with these details: it first waits for
`/run/qtb/gui-started` (inotify on `/run/qtb`, at most 120 s) and only then
connects to the X server, by connecting rather than by looking for the
socket (retried every 2 ms for at most 10 s: the agent says `started` only
when the server answers). It selects `SubstructureNotify` on the root
window *before* it starts the browser (no window can be missed); a window
counts when it is a child of the root, mapped,
not override-redirect and larger than 200x100, also when it reaches that size
after being mapped; windows that existed before the browser was started are
ignored. CPU use is the sum of `utime+stime` of all processes in the browser's
process group, read from `/proc`. The browser is ready after four intervals
of 250 ms in a row (1 s) in each of which that sum grew by less than 5 % of
one CPU, at the latest 20 s after its window was mapped. Four, because the
last work of the browser's start hangs on a 1 s timer and comes after a
silence, 0.20 to 0.44 s long where it was measured (0.20 to 0.41 s in the
last series). The two intervals used before outlast that, but not the longer
silence of a faster CPU (modelled in `test/native/README.md`: they would have
been too early in 6 of 18 starts in the last series and in 15 of 18 in the one
before; four intervals never were). "Ready"
is never earlier than 1 s after the window. That is
time of the preparation, which nobody waits for. If the window goes away
before that, the wait starts again with the next one: "ready" speaks of a
window that is there.

After `ready` the session closes its X connection and depends on the
browser alone: if the X server dies, the browser loses its connection and
exits, and so does the session. Exit status: the browser's, or 128+signal
(127 if the browser could not be executed); after a restart, the last
browser's. If it cannot get that far (no
marker within 120 s: `what=gui-agent-timeout`; no X connection within 10 s
after it: `what=x-server-timeout`; unusable `browser.cmd`) it logs `session
error what=...`, creates `/run/qtb/session/failed` and exits 1. Log lines:
`session gui-agent-ready waited_ms=` (debug mode),
`session x-ready w= h=`, `session browser-exec pid=`,
`session window-mapped id= w= h=` (again for a new window before `ready`),
`session ready quiesced=<0|1> ms_since_map=`, `session browser-restarted pid=`,
`session no-successor us=` (debug mode: how long the end was held up by
looking for a new browser), `session browser-exit status=|signal= ready=<0|1>`.

### A restart from inside the browser

A change of the security level or the language, "Clear startup cache" and
"Refresh" in `about:support` end in the same function of the browser
(`LaunchChild()`, `toolkit/xre/nsAppRunner.cpp`; read in the source of the
shipped version and traced with strace on the shipped binary): the browser
forks, the copy executes `/opt/tor-browser/Browser/firefox.real` with the one
argument `./firefox.real` and no option, and the old process ends with status 0
about 1 ms later. The new one stays in the old one's process group and
session. Nothing tells the parent.

qtb-session is a child subreaper, so the new browser is its child from the
moment `waitpid()` returns the old one. After an exit with status 0, and only
then, it looks through the browser's process group for a child of its own that
runs the same file (device and inode of `/proc/PID/exe`) and is neither a
content process nor the server they are forked from (`-contentproc`) nor a
background task (`--backgroundtask`). That one is the browser from then on.

* **The copy may not have executed anything yet.** It is recognised by the
  kernel's flag "forked but did not exec" or an empty command line. Only
  then, or if a child ended while the group was read (it may have been a new
  browser that has restarted already), the session looks again, every 2 ms
  for at most 1 s. A normal close normally finds nothing undecided and is
  held up by one look at `/proc`.
* **What the old browser leaves behind** (content processes, helpers) is
  neither adopted nor waited for. It is reaped if it ends before the session
  does; when the session ends the guest powers off.
* **Before "ready"** the new browser has to show its own window and get
  quiet; `failed` is not created. "Ready" is reported once, whatever comes
  after it.
* **The CPU sum** covers the new browser without a change, because it is in
  the same process group.
* **Status other than 0, or a signal:** the end, whatever is left behind.
* **At shutdown** nobody signals the browser: `reboot()` ends everything, as
  before.
* **No power comes from this.** The browser user could always keep its
  session alive by not ending the browser. All a process gains by looking
  like a new browser is that qtb-session waits for it.

## Services

| Name | Program | Behaviour |
|---|---|---|
| `qubes.WaitForRunningSystem`, `qubes.WaitForSession` | qtb-ready | waits for `/run/qtb/session/ready` (0) or `failed` (1). Limit: `vm-config/qtb-ready-timeout` from `/run/qtb/qdb` (seconds, 1..86400; anything else counts as not set), default 45; the argument the agent passes (the calling domain) is ignored. When the limit passes: 0 if `/run/qtb/gui-started` exists (the session is up, the browser is not quiet yet), else 1 |
| `qubes.WaitForNetworkUplink` | qtb-rpc | not mode `tcp`: 0 at once. Mode `tcp`: waits up to 8 s (dom0 gives up after 10 s) for `eth0` to exist, configures it from the *current* qubesdb values, waits for carrier. 0 ok, 3 timeout, 1 error; logs `rpc net-uplink result=...` |
| `qubes.SuspendPre`, `SuspendPost`, `SuspendPreAll`, `SuspendPostAll` | qtb-rpc | 0 |
| `qubes.VMShell`, `qubes.VMRootShell` | qtb-rpc | `/run/qtb/debug` exists: `exec /bin/sh`; else 126 |

Called as `qtb-ready [SECONDS]` the argument (0..86400, digits only) takes
precedence over the configured limit. The limit counts from the start of
the program; the snapshot is looked for again at every wake-up until it
exists, because dom0 can call the service before qtb-init has written it.

`/sbin/poweroff` acts only when called as `poweroff`, `halt` or `reboot` by
root: logs `init poweroff reason=helper-<name>`, `sync()`,
`reboot(RB_POWER_OFF)`. `/usr/bin/logger` discards its input, or in debug mode
copies it line by line to `/dev/kmsg` as `qtb-log <tag>: <text>`.

## External commands used

`/usr/lib/qubes/qrexec-agent`, `/usr/bin/qubesdb-daemon`,
`/usr/bin/qubesdb-multiread`, `/usr/bin/qubesdb-rm` (optional),
`/usr/bin/qubesdb-read` (at activation), `/usr/bin/qubes-gui`, `/usr/lib/qtb/qtb-socks`, `/usr/lib/qtb/on-x-ready` and
`/usr/lib/qtb/on-activated` (optional), `/bin/sh` (debug shell only), and the
browser command of `/etc/qtb/browser.cmd`.

What the image must provide for these programs: `/sbin` as a real directory
or a link that still resolves `/sbin/init` and `/sbin/poweroff`; the mount
points `/proc /sys /dev /run /tmp`; `/var/run -> /run` (the Qubes daemons use
`/var/run/qubes`); `/var/log/qubes` writable, e.g. as a link to `/run/qubes`
as stage `20-agents` ships it (`qubesdb-daemon` exits with status 1 if it
cannot append to `/var/log/qubes/qubesdb.dom0.log`; seen on the Xen bench);
`/etc/passwd` and `/etc/group` with the four users (the qrexec agent looks
users up by name; these programs use numeric ids only).

## Tests

All under `tests/`; each runner prints `FAIL` lines and a `SUMMARY`, keeps the
console logs under `$QTB_BUILD/init/test/out/`, and exits non-zero on a
failure. They need root, `busybox-static`, `xvfb`, `x11-apps` (xeyes),
`cpio`; the QEMU and Xen runners also `qemu-system-x86`, `erofs-utils` and the
other tracks' build results.

| Runner | Where it runs | What is real | What is a stand-in |
|---|---|---|---|
| `run-native.sh` | build machine, in mount/PID/network namespaces and a chroot | the six programs, Xvfb, xeyes | kernel (the host's), qrexec-agent, qubesdb, qubes-gui, qtb-socks, browser |
| `run-qemu.sh` | plain QEMU (TCG), kernel `kernel/out-qemu/vmlinux` (production configuration plus a UART), test root as initramfs | the above plus the guest kernel; qtb-init is the real PID 1 | the same stand-ins; no Xen |
| `run-xen.sh` | Xen 4.17 in QEMU (`test/xen-harness`), production kernel `vmlinux.pvh`, test root as erofs on `xvda`, production command line | the above plus Xen and the real `/dev/xen` nodes, the real qrexec-agent, qrexec-client-vm, qubesdb-daemon, qubesdb-multiread, qubesdb-read, qubesdb-rm, and dom0's qrexec-daemon/qubesdb-daemon; in `tcp`: netfront/netback | qubes-gui (starts Xvfb as qtbx), qtb-socks, browser, the hooks |

`mkroot.sh` builds the test root (stage `30-init`, static busybox, Xvfb with
its libraries copied from the build machine, `tests/fakes/*`, `tprobe`).
`tprobe` (`tests/tprobe.c`) is the stand-in browser (an X client that maps a
window of a given size after a given delay, burns CPU, exits on SIGUSR1, or
restarts itself the way the browser does, once or many times, with helper
processes like the browser's left behind) and
prints the identity of the process it runs in. `fakes/inspect` runs inside the
guest once the session is ready and prints the `T ...` lines the checks read.
The stand-in GUI agent (`fakes/qubes-gui`) writes `started` only after an X
client of its own was served, as the real agent does, and can be told to
wait longer (`GUI_STARTED_DELAY`); `fakes/qubesdb-read` answers with the
boot value, another value, "no such key", an error, or not at all.

    QTB_BUILD=... tests/run-native.sh all        # about 4 minutes
    QTB_BUILD=... tests/run-qemu.sh              # 14 boots, 2 to 7 minutes with the machine's load; takes the bench lock
    QTB_BUILD=... tests/run-xen.sh               # 3 bench runs, 5 to 8 minutes; takes the bench lock

The runners share the test root: run one at a time. Paths they take from the
environment (defaults relative to the parent directory `P` of `$QTB_BUILD`):
`QTB_BENCH_LOCK` (`P/bench.lock`; the QEMU and Xen runners re-execute
themselves under `flock` on it), `QTB_KERNEL_QEMU` (`P/kernel/out-qemu/vmlinux`),
`QTB_KERNEL` (`P/kernel/out/vmlinux.pvh`), `HARNESS` (`P/harness`, where
`test/xen-harness` staged the Qubes guest binaries), `QTB_XEN_HARNESS`
(`test/xen-harness` of this repository).

Scenarios of the PID-1 tests (`tests/lib.sh`): `normal` (a GUI daemon
connects, disconnects and connects again; layout unchanged), `debug`,
`guilate` (the agent says `started` 3 s after the X server accepts clients;
dom0's layout has changed by the time of activation;
`vm-config/qtb-ready-timeout` 600), `layouthang` (`qubesdb-read` never
returns), `layoutgone` (the key no longer exists; a refused timeout value),
`qdbhang` (qubesdb-daemon never returns; ends with SIGINT to PID 1),
`qdbfail` (it exits 1; ends with SIGTERM to PID 1), `guidies` (X server
killed, the agent ends with it), `xdies` (X server killed before any GUI
daemon has connected; the agent stays, as the real one does), `restarts`
(agent and socks killed), `relaunch` (the browser restarts itself twice
before it is closed), `browserfails` (browser exits
before a window), `tcp`, `tcplate` (no interface), `tcpnocarrier`. The last
three use a veth pair natively; under QEMU only `tcplate` is possible (that
kernel has no network device outside Xen). Under QEMU only: `reduced`, a
guest without the sysctls and with `qtb.prefetch=0`.

The native runs must not change the build machine: `/proc/sys` in a new PID
namespace is still the machine's own. qtb-init runs there below `tprobe
nosysctl`, a seccomp filter that answers its `open()` of a sysctl with "no
such file" (`tests/nosysctl.h`, which `test/native` uses too); the runner
compares the machine's seven values before and after.
What the sysctls do is therefore tested under QEMU and Xen only.

What the tests of the newer behaviour look at:

* **Restarts of the browser.** Program tests, 40 checks. The stand-in ends
  while its copy executes the same file: after "ready"; with five kinds of
  processes left behind for 20 s (the server of the content processes and one
  forked from it, a background task, another program, a process in a session
  of its own); with a copy that takes its time before `execve()`,
  or fails it, or never gets there (given up after 1 s); three times in a
  row; 200 times without a pause, so that many are gone before the session has
  looked; before any window; while the session waits for quiet; with the
  window closed long before the end; with a new browser that fails; with
  status 3 and with a signal (both are the end). `relaunch`, natively and
  under QEMU, and the Xen variant `exit`: qtb-init and the guest go on, and
  the guest ends with the last browser and its status.
* **Clock offset.** `unit-offset` (with the program tests) draws a million
  offsets from the function qtb-init uses: none outside +-1 s, both ends
  reached to 0.1 ms, evenly spread, all nanosecond digits used. QEMU, every
  scenario but `browserfails`: the shift of the wall clock against the
  monotonic one, between the start of qubesdb-daemon and the end, is within
  1 s (both read within microseconds); and the boots differ from each other.
  Xen bench: the guest's clock is within 1 s of dom0's, give or take the
  length of the qrexec call that reads it.
* **Sysctls.** QEMU `normal`: the seven values as the first child of qtb-init
  (the qrexec agent) finds them, and their effect: root cannot open a file
  with `O_CREAT` that uid 1000 planted in `/tmp`, uid 1000 cannot read the
  kernel log. `reduced`: PID 1 is started below the same filter as natively;
  seven `sysctl-missing` lines and a normal start. No warning and no
  `sysctl-missing` in any scenario without debug mode. Xen bench: the seven
  values in the running guest, with the production kernel.
* **`qtb.prefetch=0`.** QEMU `reduced`: `prefetch-off` and no warmer.
  `debug` has `qtb.prefetch=00`, `qtb.prefetch=0,1` and `noqtb.prefetch=0`
  on its command line, and the warmer runs.
* **Four quiet intervals.** Program tests: "ready" of a silent browser comes
  1600 to 3000 ms after the start of the session (window after 700 ms); a
  browser that works 100 ms, is silent for 900 ms and works again for 300 ms
  is ready only after the second work. With two and with three intervals both
  tests fail (1257 and 1507 ms; 754 and 1005 ms after the window instead of
  2514).
* **The X server dies before a GUI daemon exists.** `xdies`, natively and
  under QEMU: the browser exits, `init poweroff reason=session-exit
  status=1`, although the agent still runs. This is how a preloaded qube
  ends; see "Results" for the real programs.
* **Early client.** `guilate`, natively and under plain QEMU: the stand-in
  agent records, at the moment it writes `started`, whether the browser had
  already been run (`browser-ran=0` is required), and the log must have, in
  this order, the agent's `x-accepting`, its `writing-started`, `init
  gui-started`, `session x-ready`, `session browser-exec`, with the X
  connection at least 3 s after the agent's start. In the program tests the
  session is started with the X server up and no marker: after 1.5 s it
  must not have connected or run the browser; then the marker is created
  and it must finish its start. With the marker and no X server it gives up
  after 10 s. On the Xen bench the order of the console lines is checked.
* **Ready timeout.** Program tests: configured 2 s, argument against
  configuration, both key spellings, refused values, snapshot written after
  the service was called, the marker deciding the result at the limit both
  ways. Xen variant `exit`: the browser shows its window after 70 s, the
  limit is 600, and the checkpoint service must return 0 after more than
  45 s and not before the session is ready.
* **Activation.** `normal`, `debug`: unchanged layout, one `qubesdb-read`
  as root, no change logged, the hook sees the boot value, nothing is left
  behind. `guilate`: changed value logged, snapshot and hook have it, other
  keys kept, file still root 0644. `layouthang`: warning after 2 s, gate
  open before that, hook still run with the boot value. `layoutgone`: key
  removed. Xen variant `shutdown`: dom0 really writes another layout to
  qubesdb before the status says `connected`; the other variants leave it.
* **Xen devices.** Natively on stand-in files (ownership, an unknown node
  closed, who can open what); on the Xen bench on the real nodes, opened
  read-write under each identity, plus a qrexec call to dom0 under
  qtb-socks's identity (works) and under the X server's (must fail).
* **The bounded directories below `/run`.** Every scenario with an
  inspector: `/proc/mounts` shows `session`, `socks`, `log` and `xorg` as
  four tmpfs of their own with the sizes, inode limits, owners and modes of
  the table above, and uid 1000 can create neither `/run/qtb/debug` nor the
  gate nor the marker. `restarts`, `tcp`, `tcplate`, `tcpnocarrier` (no GUI
  daemon connects there, so no hook writes meanwhile): 20 MB are written
  into each of the four, by uid 1000, 991, root and 990, and stop at about
  1, 1, 4 and 4 MiB; while all four are full root creates a file in
  `/run/qtb`; uid 1000 creates empty files until it is refused, which must
  be after 200 to 255. Xen bench: the four mount lines, the writes to
  `session` (default user, over qrexec) and `log`, and root's file, with
  the production kernel. With the binaries before the changes (same tests,
  native): the write filled `/run` so that root could not even store the
  probe's output, and 2000 empty files were accepted (the probe stops
  there).
* **Why the log directory is bounded.** Not part of the test suites: on the
  rig of `test/e2e` (`qubes-gui` 4.4.2 as upstream has it, connected to a real `qubes-guid`
  4.3.21, Xen bench, one run) a client of uid 1000 interned an atom with a
  name of 60000 bytes and sent 300 `SelectionRequest` events for it to each
  window it found on the root window. The agent's log grew from 2 KB to
  18.0 MB, more than `/run` holds, in the 6.7 s (emulated) between two
  looks at it. The agent also leaked the atom's name each time: its resident
  memory went from 4.4 to 22.1 MB. Stage `20-agents` now carries a patch for
  both (`guest/agents/README.md`, "GUI agent"); the bound stays, for what
  other daemons and other messages may do.
* **qtb-session's descriptors.** Every scenario with an inspector: uid 1000
  can neither list `/proc/PID/fd` of qtb-session nor copy its stderr, the
  console, with `pidfd_getfd()`; the browser has stdio and its own X
  connection and no other descriptor. The build machine's kernel has no
  Yama, so the native runs show that this does not depend on it: there the
  binary before the change let uid 1000 list the descriptors, take the
  console and write a line to it. The guest kernel has Yama at scope 1
  (read in a plain QEMU run). Xen bench: listing the descriptors.
* **Overlay options.** The checks pair the kernel's ability with the
  outcome: either both overlays show `redirect_dir=on` and `metacopy=on`,
  an image directory can be removed and renamed, and `chmod` of a 256 KiB
  image file leaves no data in the upper layer; or the warning is there,
  the options are absent and the operations fail. Run against both kernels
  (below).

That these tests fail without the changes was checked by running them
against the previous binaries: program tests 76 passed / 18 failed, five
PID-1 scenarios 388 passed / 73 failed (native). For the restarts: 147 passed
/ 22 failed with the `qtb-session` before the change, and `relaunch` fails
its five checks. Each part of the search is needed, too: without the test for
content processes 4 checks fail, without the one for a copy that has not
executed anything 4, without looking again when a child has just ended 2 (the
200 restarts end early), without the limit of 1 s 1, with any exit status
accepted 4, without starting again when the window goes away 2.

### Results

The summaries of the last run are in
`$QTB_BUILD/init/test/out/{native,qemu,xen}-summary.txt`.

Last full run of this tree (build container: Ubuntu 24.04, host kernel
6.18.44, 4 cores shared with other work, load average 0.9 to 5.8, no KVM;
QEMU 8.2.2 TCG; kernels of the kernel track with `CONFIG_TMPFS_XATTR=y`:
`vmlinux.pvh` sha256 7ba9e756..., `out-qemu/vmlinux` sha256 6088e4fa...):

| Runner | Result | Wall time |
|---|---|---|
| `run-native.sh all` | 1292 passed, 0 failed (170 program checks, 1121 checks in 15 PID-1 scenarios, the build machine's sysctls unchanged) | 4 min 5 s |
| `run-qemu.sh` | 882 passed, 0 failed (14 scenarios, 14 boots) | 7 min 14 s with the wait for the bench lock |
| `run-xen.sh` | 251 passed, 0 failed (variants `shutdown`, `exit`, `tcp`: 78, 82, 91); bench exit status 0 three times | 7 min 37 s with the wait for the bench lock |

These counts do not depend on timing. Up to the run before this one, the
QEMU count was not: 784 or 785. In `browserfails` the machine powers off while
the inspector is still starting, and the check of the clock was made only if
the inspector had got as far as printing the time. The clock is now checked
in all scenarios but that one, whatever the inspector says.

Before the restarts of the browser, the clock offset of 1 s and
`net.core.bpf_jit_harden` the counts were 1143, 785 and 248; before the
other six sysctls, `qtb.prefetch=0`, the four intervals and the scenarios
`xdies` and `reduced` the counts were 1122, 721 and 245. The first QEMU run
with them had 11 failures: one was a wrong expectation of a new check; ten
came from `run-qemu.sh` itself, which could read the console of the previous
run of a scenario and stop the new guest at once. It empties that file first
now.

An earlier native run had shown nine failures, all of the
check that the browser has no descriptor it should not have: it had been
started under `flock`, which leaves its lock file open in the command it
runs, and everything down to the browser inherited it. `native-enter.sh` now
closes such descriptors first; a kernel starts PID 1 with stdio only, and
the QEMU runs never showed one.

Before that the counts grew with two rounds of review, both from clean
builds that reproduced the staged files bit for bit: 1008, 639 and 221 before
`/run/qtb/session` became a mount, 1038, 659 and 230 with it, and 1122, 721
and 245 with the other three mounts, a `qtb-session` that cannot be inspected
by its own uid, and their checks. The new checks do fail without the
changes: `run-native.sh pid1 normal tcp` with the sources before the second
round gave 208 passed, 19 failed (227 and 0 with the final ones).

Against the previous kernels (no `CONFIG_TMPFS_XATTR`; copies kept in the
build directory, `vmlinux.pvh` sha256 30069e0e..., `vmlinux` for QEMU sha256
7090ee60...), before those checks were added and not repeated since:
`run-qemu.sh normal debug` 181 passed, 0 failed;
`run-xen.sh shutdown` 68 passed, 0 failed. There qtb-init warns, mounts
plain overlays (`/proc/mounts` shows neither option), and removing or
renaming an image directory fails with EIO, as before.

What the last Xen runs showed, with qtb-init as PID 1 and the real Qubes daemons:
dom0's `qrexec-daemon` reports the agent (started with `--no-fork-server`)
connected; `qubes.WaitForRunningSystem` called by dom0 before the session
was ready returned 9.4 and 9.6 s later, and 71.0 s later in the variant with
the slow browser and the limit of 600 s, each time 0.12 to 0.20 s after the
`session ready` line reached dom0's console log; the console shows `init
gui-started` before `session x-ready` (24, 32 and 22 ms apart); the seven
sysctls read 1 1 2 2 2 1 2; both
overlays are mounted with `redirect_dir=on,uuid=on,metacopy=on`, an image
directory was removed and made again and another renamed with its content,
and the kernel log has no overlayfs complaint; `/dev/xen` is as in the
table above (six nodes: `evtchn gntalloc gntdev hypercall privcmd xenbus`),
the browser user opens none, 990:990 opens `gntalloc` only, 991 with groups
98,990 opens all but `gntdev`, and `qrexec-client-vm dom0 test.Echo` works
under that identity and fails under the X server's; after dom0 wrote
`de+nodeadkeys+` to qubesdb, activation logged `init keyboard-layout
changed=1 value=de+nodeadkeys+ ms=194` (129 to 246 in earlier runs) and the
snapshot and the hook had the new value; `xl shutdown` produced `init
poweroff reason=helper-poweroff` and the domain was gone 1.3 s later;
closing the stand-in browser produced `init poweroff reason=session-exit
status=0` and the domain was gone 2.3 and 3.0 s later, in the variant `exit`
after that browser had restarted itself once and the guest had gone on; the seed written by
dom0 was credited and its key removed from qubesdb; in mode `tcp` the
interface was configured at boot, and after `xl network-detach` /
`network-attach` `qubes.WaitForNetworkUplink` returned 0 after 0.7 s with
dom0 able to ping the guest again.

**The X server is killed, with the real programs** (experiments, not part of
the suites; Xorg, `qubes-gui`, Tor Browser and qtb-socks as in the image; one
run each unless noted). The guest ended every time; none lingered.

| Xorg gets SIGKILL | Ends with | Natively, until no process is left | Xen bench (emulated), until the domain is gone |
|---|---|---|---|
| as soon as it exists | `gui-agent-exit` | 0.08 s | |
| at `gui-started` | `session-exit status=1` | 0.14 s | |
| at, or 0.4 s after, `browser-exec` (bench: 5 s after) | `session-exit status=1` | 0.12, 0.06 s | 3.7 s |
| at `window-mapped` | `session-exit status=1` | 0.06 s | |
| after `ready`, no GUI daemon: a preloaded qube | `session-exit status=1` | 0.10 s; 0.09 to 0.13 s in four runs | 3.9 s |
| after a GUI daemon has connected | `gui-agent-exit status=1` | 0.02 s; 0.04 s | 3.3 s |

The agent itself does not notice while it waits for a GUI daemon (it had not
20 s later, `guest/agents/tests/guid-test.sh`); it is the browser that loses
its connection, exits and ends the session. Conditions: `qtb-root.img` with
sha256 126b61e3..., built before the change to four intervals and before the
agent was patched, whose code for this is the same; on the bench its kernel
and the release4.3 `qubes-guid`; natively the rig of `test/native`. The second
native figures are with the current `qtb-session` and `qubes-gui` in place of
the image's. A real preloaded qube is paused at that point, so this can only
happen before the pause or after it.

The same three cases on the bench with the finished image that has all of
that (`4a141570...`, kernel `3b9d6bbe...`), one run each: the same reasons, the
domain gone after 2.6, 3.8 and 3.8 s. Natively `test/native/tests-start.py`
repeats the last two with both images in every run of the suite `native`.

In those five native runs the real browser was ready 2005 to 2009 ms after its
window (`quiesced=1`), four intervals and the 1 s of work before them. That is
the usual case, not a constant: in the last native series 34 of 226 starts took
2.25 to 3.0 s (`test/native/README.md`). The kernel counts CPU time in ticks of
10 ms for each process, so that two processes which complete a tick in the same
interval exceed its limit of 12.5 ms, whatever they really used, and the four
intervals start again. What waits for "ready" is the pause of a preloaded qube.

Timings. The first rows are the only ones measured at real hardware speed;
the others are **emulated** (Xen inside QEMU TCG with shadow paging, or
plain TCG) and say something about order and proportion only. The rows of
the Xen bench are from the last run; the native and plain QEMU rows are from
earlier ones unless they say otherwise.

| What | Value | Conditions |
|---|---|---|
| qtb-init: `init start` line to `execve` of the session, all stand-ins returning at once | median 2.3, 2.4 and 2.7 ms in three series of 20 (min 1.5 to 1.8, max 3.3 to 9.7); with the mount of `/run/qtb/session` 2.8 and 2.7 ms in two series (min 2.2, max 3.3 and 3.5), against 2.8 in a series run just before the mount was added; with all four bounded mounts 2.2 ms (min 1.7, max 2.5) in one series on an idle machine; with the current sources 2.0 and 2.2 ms in two series (min 1.6 and 1.5, max 2.8 and 3.4), and 2.3 ms (min 2.0, max 8.0) in the last run, without the sysctl writes, which are refused natively | native: build container, PID/mount namespace, chroot on overlayfs, load average 2.2 to 3.8 |
| `init gui-started` to `session x-ready` | 0.3 to 0.6 ms in three scenarios, 14.5 to 20.0 ms in four | native, one run each, X server = Xvfb. An instrumented run showed the session awake 0.04 ms after qtb-init's line and the rest of the time spent waiting for Xvfb's answer to the connection setup; the real Xorg was not measured here |
| the sysctls, `open`, `write`, `close` each | median 6 to 9 µs in five series of 501, the first round of a series 11 to 107 µs | native: a separate static program with the same calls, writing back the value each one had, for the six there were before `net.core.bpf_jit_harden`; load average 2.0 |
| what a normal close costs: the browser's end is known, to the decision that there is no new browser | 0.12, 0.12, 0.13, 0.20 and 6.9 ms (the last one with two or more looks); stand-in 0.20 to 0.27 ms | native: the real Tor Browser from the image, five starts, window closed and "Quit" confirmed, `test/native`'s rig, load average up to 7.6; `qtb-session` logging `no-successor` outside debug mode |
| the same in the project's last review | 0.13 to 0.25 ms in five closes, 2.5 ms in one after its content processes had been killed, about 26 ms in one, in a session with two restarts (the server the content processes are forked from took that long to end, and had to be looked at again) | the same rig, debug mode; the 26 ms from the times of the console, no debug mode |
| a close, from the window manager's request to the end of the guest | 0.11 to 0.21 s in 45 closes, medians 0.14 to 0.17 s; the browser spends nearly all of it on its own end | native: the last series of `test/native` (`end`, with its conditions), closed through the GUI agent; no Xen, so without what the toolstack needs to take a domain down. Six closes by hand before that took 0.17 to 0.29 s |
| activation: `qubesdb-read` stand-in (a shell script), read to log line | 1 to 7 ms; 16 to 27 ms | native; plain QEMU TCG |
| the same span with the real `qubesdb-read` | 129, 194, 213, 243, 246 ms | Xen bench, five runs |
| `init start` to `init qrexec-agent-started` (guest clock) | 25 to 39 ms; 75 to 126 ms (18 to 36 and 72 to 103 ms in a run before there were sysctls) | last run: plain QEMU TCG, 14 boots; Xen bench, 3 boots |
| unpause to `init start` on dom0's console log | 2.18, 2.40, 2.46 s | Xen bench, 3 runs, dom0 clock |
| unpause to `init qrexec-agent-started` | 2.26, 2.52, 2.55 s | same |
| unpause to dom0's qrexec-daemon reporting the connection | 3.07, 3.48, 3.50 s | same |
| `init qubesdb-synced ms=` (real qubesdb-daemon, guest clock) | 800 to 1037 ms | Xen bench, 3 runs |

The clock offset of the 13 plain QEMU boots that were checked was between
-0.949 and +0.988 s, all different; on the Xen
bench the three boots were between -0.57 and 0.05, 0.29 and 0.90, and -0.43 and
0.20 s off dom0's clock (it cannot be read more exactly through qrexec there).

### Restarts of the real browser

By hand, natively, with the rig of `test/native`: a private copy of the
default image with sha256 4a141570..., the current `qtb-session` mounted over
the image's, the stand-in GUI daemon of that rig connected.

| Done in the browser | Seen |
|---|---|
| security level Standard to Safest, "Save and restart" | `browser-restarted`, the window is back, the shield's panel says Safest |
| in the same session, Safest to Safer | `browser-restarted` again, a second new process |
| then the window closed and "Quit" confirmed | `browser-exit status=0`, `poweroff reason=session-exit status=0` |
| the level changed before "ready" (qtb-session stopped with SIGSTOP after `window-mapped`, 12 s, so that there was time to click) | `browser-restarted`, a second `window-mapped`, then one `ready`, 2005 ms after the new window |
| `about:support`, "Clear startup cache", then "Refresh Tor Browser" | `browser-restarted` each time, the window is back |

With the `qtb-session` before the change, "Clear startup cache" ended in
`browser-exit status=0` and the qube powered off.

The last review did it again with an image built from the current stages
(sha256 39dfe0f8...), natively in the same rig, by hand or with xdotool:

| Done in the browser | Seen |
|---|---|
| Standard to Safest; then the language to Deutsch, "Apply and restart" | `browser-restarted` each time, the window is back, German, still Safest |
| "New identity" | no restart: the same process, a new window; the guest goes on |
| `about:profiles`, "Restart with add-ons disabled", there "Refresh Tor Browser", while a page's sound server was running | `browser-restarted` twice; pages load through the same socket; the sound server ends 20 s after its last client |
| `about:profiles`, another profile launched in a second browser, then the first window closed | `browser-restarted`: the second browser counts now; its window closed: the guest ends |
| window closed; Ctrl+Q with five tabs, confirmed; closed before a GUI daemon ever connected | the guest ends, `browser-exit status=0` |
| the browser killed with SIGSEGV, SIGKILL or SIGTERM; with SIGSEGV after a restart; with SIGKILL right after `browser-restarted` | the guest ends within 0.07 to 0.12 s, `browser-exit` with status 128 + signal |
| the new window closed 0 and 0.6 s after `browser-restarted`; Ctrl+Q and Return hammered through a restart | the guest ends, `browser-exit status=0`, 1.3 to 1.9 s after the request (the new browser starts first) |
| all content processes killed, then the server they are forked from | the guest goes on, the window can still be closed |

And on the Xen bench (emulated), same image, production kernel, real
`qubes-guid` and a window manager in dom0: Standard to Safest and restart, then
`about:profiles`, "Restart normally", then the window closed. Both restarts
were adopted, the windows came back in dom0, and the domain was gone 8.4 s
after the request to close.

## Known limits and things not tested

* **Overlay on a tmpfs without extended attributes.** With a kernel that
  lacks `CONFIG_TMPFS_XATTR` the overlays still mount (the kernel logs
  `overlayfs: failed to set xattr on upper`), files can be created, changed
  and removed, but removing or renaming a *directory that exists in the
  image* fails with EIO, and qtb-init warns at every boot (`init warn
  what=tmpfs-without-xattr`). The current kernel has the option and the
  tests show the operations working; nothing in user space can replace it.
* **Overlay options are asked for by name.** `redirect_dir=on` and
  `metacopy=on` do not need `CONFIG_OVERLAY_FS_REDIRECT_DIR` or `_METACOPY`
  (those only set the defaults; both are off in the kernel configuration).
  With `metacopy=on` a file whose owner or mode was changed keeps its data
  in the image and only its metadata in memory; overlayfs then trusts the
  `trusted.overlay.*` attributes of the upper layer, which only root can
  write and which live in a tmpfs only root can enter.
* **Activation happens once.** The gate is one-way; if a GUI daemon
  disconnects and another connects later (or the same one after a dom0
  layout change), `/keyboard-layout` is not read again and `on-activated`
  is not run again. A layout change while the GUI daemon stays connected is
  not followed either.
* **The layout read can delay the hook by up to 2 s** (plus up to 1 s for
  reaping a `qubesdb-read` that had to be killed); PID 1 does this
  synchronously, after the gate is open, so qtb-socks is not held back, but
  children that end meanwhile are reaped only afterwards. On the Xen bench
  the read took about 0.25 s emulated.
* **qtb-ready at its limit.** When the limit passes and the GUI agent had
  started, the service answers 0 although the browser window is not there
  or not quiet yet: dom0 then pauses a disposable that is less far than
  intended, which is slower on first use but not wrong. The default of 45 s
  is DESIGN's; `vm-config/qtb-ready-timeout` raises it.
* **If the marker cannot be created** (`init error
  what=gui-started-marker-failed`; a full `/run`), the session gives up
  after 120 s and the guest powers off. Not exercised by a test.
* **Stand-ins.** In every test here `qubes-gui`, Xorg (Xvfb instead),
  `qtb-socks`, the hooks and the browser are stand-ins; `test/e2e/qtb-e2e.sh`
  runs the real image with the real ones (its results are in
  `test/e2e/README.md`). That `qubes-gui`
  exits when Xorg dies, that it writes `started` only when it is ready for
  clients, and `connected` only when a GUI daemon connected, is taken from
  `DESIGN.md` and the agent's source, not tested here; what happens when the
  real Xorg dies was tried apart from the suites ("Results"). The
  quiescence rule (5 % of one CPU, four intervals of 250 ms, 20 s cap) was
  exercised with a synthetic client only; `test/native` applies it to the
  real browser.
* **Debug mode from qubesdb comes late.** `/vm-config/qtb-debug=1` is known
  at step 7; the qrexec agent and the warmer are started before that, so
  their output is in `/run/qtb/log/` (agent) or absent (the warmer's
  statistics line). `qtb.debug` on the kernel command line covers everything.
* **A new browser is recognised by what this version does.** If a later Tor
  Browser restarts itself through another file or in another process group,
  the qube powers off at a restart, as it did before. The stand-in tests would
  not notice; changing the security level once in a new version would.
* **A copy of the browser that is forked, never executes anything and stays**
  delays the power-off by 1 s. The real browser was not seen to leave one.
* **Not supervised:** `qubesdb-daemon` after its first synchronisation (if it
  dies, `qubes.WaitForNetworkUplink` uses the addresses of boot time and says
  so), the warmer, the hooks.
* **Gateway change.** `qubes.WaitForNetworkUplink` configures `eth0` for the
  gateway qubesdb names at that moment, but `qtb-socks` keeps the `-H` address
  it was started with (`rpc warn what=gateway-changed-since-boot`). Restarting
  the same tor qube keeps its address; pointing the qube at a different
  gateway needs a new disposable.
* **Memory.** The tmpfs limits are percentages of RAM chosen without a real
  browser run; a download larger than what is left of the 35 % fails with
  "no space left on device". With `maxmem=0` nothing can be swapped or
  ballooned away. Only `/run/qtb/session` has a bound on the number of
  files: `/tmp`, `/dev/shm` and the overlay tmpfs keep the kernel's
  default (one inode per two pages of RAM each), and inodes and directory
  entries are kernel memory that no `size=` counts. A browser user that
  creates empty files by the hundred thousand can therefore take more
  memory than the percentages say and bring the OOM killer on its own
  qube. Not measured.
* **Logs have a bound and no rotation.** When `/run/qtb/log` (4 MiB, shared
  by the daemons) or `/run/qtb/xorg` (4 MiB) is full, further lines are
  lost; nothing is deleted. The X server's log gets there by itself after
  two to three days of running time (D-Bus retry line, see
  `guest/agents/README.md`), an X client can still make the GUI agent print
  some fixed messages and so fill `log`, more slowly than before the agent
  was patched, and the X server can also truncate or fill `qubes-gui.log`
  through the descriptor it inherits. After that the last lines quoted at
  power-off (`init log src=...`) say nothing about the cause.
* **The GUI agent's memory has no bound.** The leaks an X client was found
  able to drive are patched in stage `20-agents`; if another one exists, the
  agent grows until the OOM killer acts, and if that takes the agent, the
  guest powers off (`reason=gui-agent-exit`). It costs only the qube the
  hostile client is in.
* **The console and debug mode.** In debug mode the browser has the console
  as stdout and stderr, so console lines prove nothing then.
* **Screen size bounds differ.** qtb-init accepts `vm-config/qtb-screen`
  up to 16384x16384, `qubes-run-xorg` only up to 8192x8192 and falls back
  to 1920x1080 above that (with a `run-xorg bad-size` line); the
  `gui-agent-started` line then shows a size the server does not have.
* **A stalled X server stalls the session.** After `connect()` succeeded
  `qtb-session` reads the server's setup reply without a limit of its own;
  the 10 s limit covers only connection attempts. `qtb-ready` still
  answers at its own limit, but the guest does not power off by itself.
* **A hung `qubesdb-daemon` delays the browser by 30 s** (the agent, and with
  it dom0's "started", is not delayed). The deadline is generous because a
  qube without qubesdb has no GUI domain id and no seed.
* **Power-off under plain QEMU** ends in `reboot: Power off not available:
  System halted instead`: that machine has no way to power off. Under Xen the
  domain disappears.
* Not tested here: the GUI daemon connecting after a pause (it is in
  `test/e2e/qtb-e2e.sh`). The real Tor Browser is not in these suites; its
  restarts were tried by hand ("Restarts of the real browser"), natively and
  once under Xen.
* **Debug mode: a milestone can be glued to the browser's output.** There the
  browser writes to the console too, and it does not end every message with a
  new line. Seen once per restart: `...accelerate subsequent lookupsqtb
  38553.026152 session browser-restarted pid=303`. Whoever reads a debug
  console must not expect `qtb` at the start of the line; `dom0/qtb-bench`,
  `test/e2e` and `test/native` do not.
* Not tested at all: a real Qubes system of any kind (`qvm-shutdown`,
  qubesd's preload pause and unpause, the Xen version of R4.3), suspend of
  the host, IPv6 (none
  is configured), more than one network interface. Everything above ran in
  the build container, under plain QEMU, or under Xen 4.17 inside QEMU.
