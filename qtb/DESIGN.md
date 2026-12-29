# qtb: a launcher OS for Tor Browser on Qubes OS

Status: prototype specification. This file is the contract between the
components in this repository. Where a statement is a measured or
source-verified fact, the evidence is in `docs/`; where it is a design choice,
the reason is given here.

Target: Qubes OS R4.3.x (Xen 4.19, dom0 untouched apart from configuration,
a kernel directory, one policy file, a menu entry and two small Python
programs). Tor runs in another qube
("the tor qube": sys-whonix or any qube running tor). The guest contains
nothing but what is needed to show Tor Browser and to talk qrexec.

## 1. The idea in five lines

1. Booting fast is the smaller lever. A cold disposable on R4.3.2 spends about
   2 s in dom0 before the guest runs. The guest can remove a part of that
   (kernel decompression, initramfs, modules disk; how much is unmeasured),
   but the serial chain in qubesd stays.
2. R4.3 *preloaded disposables* take VM creation and boot off the click path:
   dom0 boots the next disposable in the background, waits until the guest's
   `qubes.WaitForRunningSystem` service returns, and pauses the VM.
3. The guest decides when that service returns. qtb returns when Xorg is up,
   Tor Browser has mapped its window and the browser is quiet, or 20 s after
   the map if it does not become quiet (on the emulated bench always the
   latter). The paused VM therefore already contains a running browser.
4. A click is then: unpause, dom0 starts `qubes-guid`, the window is announced
   and shown. For that the guest must start Xorg *before* the GUI daemon
   connects, which the R4.3 GUI agent does not do and the R4.4 agent does.
   The guest's share of a click is a few milliseconds (native measurement).
   dom0's share (launcher, qubesd, `qvm-start-daemon`, `qubes-guid`, window
   manager) has not been measured with this guest. For stock R4.3.2 guests
   everything up to the daemon's connection fits into 1.5 to 3.0 s on Qubes'
   CI laptop, so less than that is expected; nothing here shows how much less.
5. The minimal OS still matters for pool misses and for how quickly the pool
   refills: module-less kernel without initramfs, erofs root, a small static
   PID 1 that starts the qrexec agent first, no systemd/udev/D-Bus/PAM.

## 2. Qubes objects

| Object | Class | Purpose |
|---|---|---|
| `qtb-template` | TemplateVM | holds the root image (raw erofs on the root volume) |
| `qtb-dvm` | AppVM, `template_for_dispvms=True` | disposable template; carries all settings and the preload pool |
| `dispNNNN` | DispVM | one browser session; destroyed when the browser exits |

Settings. The installer sets the VM properties and the `qrexec`, `gui` and
`supported-rpc.*` features on `qtb-template`; `qtb-dvm` and the disposables
inherit them (`dom0/NOTES.md` section 3), and a local value on `qtb-dvm` would
hide the template's. `label`, `netvm` and `audiovm` are set on both, because
the latter two are not inherited from a template. Nothing relies on a global
default:

* `virt_mode=pvh`, `kernel=qtb-<kver>`, feature `no-default-kernelopts=1`, and
  `kernelopts` = the two files of the kernel directory
  (`default-kernelopts-common.txt`, `default-kernelopts-nopci.txt`) joined with
  single spaces. With `no-default-kernelopts` Qubes passes `kernelopts` and
  nothing else, so the files are only the source of that value.
* `memory=<M>` (default 2000), `maxmem=0` (fixed memory: no balloon-down
  before the pause, no meminfo-writer in the guest), `vcpus=2`. Every paused
  pool member holds the full `<M>`. 700 MiB is the smallest value at which a
  six-tab test session ran without visible cost, 800 MiB the recommended
  minimum (one step of margin: native, memory-limited cgroup, and the 100 MiB
  for the guest outside the browser are an estimate); at 600 MiB the browser
  thrashes, at 500 MiB it stops responding without an OOM kill. The installer
  refuses less than 700 and warns below 800. See `guest/rootfs/README.md`.
* `netvm=''` in network modes `mux` and `qrexec`; in mode `tcp` the tor qube
  on `qtb-dvm` and `''` on the template. `audiovm=''`.
* features: `qrexec=1`, `gui=1`, `supported-rpc.qubes.WaitForRunningSystem=1`
  (required for preloading), and `supported-rpc.qubes.WaitForSession=1`,
  `supported-rpc.qubes.SetMonitorLayout=1` (not consulted by release4.3; set
  for later releases).
* on `qtb-dvm`: tag `qtb`; features `preload-dispvm-max=<N>`,
  `vm-config.qtb-screen=<W>x<H>`, `vm-config.qtb-net=<mode>`, and optionally
  `vm-config.qtb-debug=1`, `vm-config.qtb-socks-port=<port>` (mode `tcp`),
  `vm-config.qtb-ready-timeout=<s>` (`install.sh --ready-timeout`).
  `vm-config.*` features are exported only from the qube that carries them,
  so they must be on `qtb-dvm`.
* on `qtb-template`: features `prohibit-start` and `skip-update=1`, so that
  neither the user nor Qubes Update boots an image that would start a browser
  in the template (source reading of release4.3; untested on a real system).
* The release4.3 preload gate is one call: `qubes.WaitForRunningSystem` as the
  qube's default user, within `qrexec_timeout`. No other service gates.
* Emptying the pool (`preload-dispvm-max=0`) is asynchronous in qubesd: the
  list feature is cleared at once and the qubes are killed and removed in the
  background. Feature changes do not refresh existing preloads, so the
  installer empties the pool, waits until the discarded qubes are gone,
  applies its changes and sets `<N>` last. A pool that ran empty because a
  preload failed or memory was short is not refilled by itself either: only
  an event does that, namely the next launch, a boot or resume of the machine,
  a changed template, or a change of the feature's value.
* features that describe the image: `qtb-image-sha256` on `qtb-template`
  (removed before an import and set after it, so that an interrupted import is
  always repeated); `qtb-image-browser` and `qtb-image-date` (version and
  release date of Tor Browser) on `qtb-dvm`. `qtb-launch` reads the date after the launch request has been answered and
  shows a notification when the image is older than 30 days.

Any feature named `vm-config.<x>` appears in the guest's qubesdb as
`/vm-config/<x>`; disposables copy their template's features. That is how
per-machine configuration reaches a guest built from one generic image.

## 3. Guest boot sequence

Kernel command line (from `kernel/qubes-kernel-dir/`):

    root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet xen_privcmd.unrestricted
    xen_gntalloc.limit=1073741824 page_alloc.shuffle=1 clocksource=tsc swiotlb=noforce

The kernel mounts erofs from `/dev/xvda` (whole device, no partition table),
mounts devtmpfs and executes `/sbin/init`, which is `qtb-init`.

`qtb-init` (PID 1, static, root) does, in this order:

1. Mount `/proc`, `/sys`, `/dev/pts`, tmpfs on `/run` (16 MiB), `/tmp`
   (15 % of RAM), `/dev/shm` (25 %), all `nosuid,nodev` (`/dev/pts` without
   `nodev`), and a separate tmpfs
   on `/run/qtb/ovl` (35 %) for the overlay uppers. Every directory below
   `/run` that a less privileged process can fill is a tmpfs of its own (256
   inodes, `noexec`): `/run/qtb/session` (1 MiB, owned by `user`),
   `/run/qtb/socks` (1 MiB, `qtbnet`), `/run/qtb/xorg` (4 MiB, `qtbx` 0750)
   and `/run/qtb/log` (4 MiB, root 0700; an X client can make the GUI agent
   print short messages there). Browser-writable space can neither exhaust RAM nor
   fill the 16 MiB `/run` that PID 1 and the daemons depend on. Create `/run/qubes` as
   `root:qubes` 0750 (the agent's and qubesdb's sockets live there; the
   browser user must not reach them), `/run/qtb` and its subdirectories.
   Set `PR_SET_NO_NEW_PRIVS` (inherited by everything) and the hardening
   sysctls (`fs.protected_symlinks`, `fs.protected_hardlinks` = 1,
   `fs.protected_regular`, `fs.protected_fifos` = 2, `kernel.kptr_restrict` = 2,
   `kernel.dmesg_restrict` = 1, `net.core.bpf_jit_harden` = 2).
2. Set owner and mode on each `/dev/xen/*` node (table under Users).
3. **Start `qrexec-agent`** (root). Nothing else in the guest is on dom0's
   critical path: dom0 considers the qube started when the agent's vchan
   (port 512) completes its handshake.
4. Start the page-cache warmer: a child (uid 1000) that reads the files
   listed in `/etc/qtb/prefetch.list` sequentially (libxul.so, omni.ja, ...).
   `qtb.prefetch=0` on the kernel command line switches it off. Whether it
   helps depends on the disk: in the native measurements on a cold cache the
   lean image's window came 0.17 s earlier with it, for the default image
   there was no clear difference (`test/native/README.md`). It affects cold
   starts and pool filling only, never a pool hit.
5. Mount the writable overlays (section 5).
6. Run `qubesdb-daemon 0` (returns when the database is synchronised), then
   read all keys once with `qubesdb-multiread /` and write the interface keys
   and `/vm-config/*` to `/run/qtb/qdb` (never the random seed, which is also
   removed from qubesdb afterwards).
7. Mix `/qubes-random-seed` into the kernel RNG. Apply the clock offset
   (section 8).
8. Start `qubes-gui -d <gui domid>` (root) with `W`, `H` in the environment.
   It forks `/usr/bin/qubes-run-xorg`, which writes the Xorg configuration to
   `/run/qtb/xorg.conf` and executes Xorg as user `qtbx`.
9. Start `qtb-socks` as user `qtbnet` (section 7).
10. Bring `lo` up; in network mode `tcp` only, configure `eth0` (never
    waiting in PID 1).
11. Start `qtb-session` as user `user` (section 4).
12. Main loop: reap children; watch `/run/qubes/gui-agent.status`; create
    `/run/qtb/gui-started` (0644) the first time it reads `started` or
    `connected`; on `connected` activate (section 6); restart `qrexec-agent`
    and `qtb-socks` if they die.
13. Power off (log, `sync`, `reboot(RB_POWER_OFF)`) when `qtb-session` exits
    (`reason=session-exit`), when `qubes-gui` exits (`gui-agent-exit`), on
    SIGTERM/SIGINT, or through `/sbin/poweroff`. If Xorg dies before a GUI
    daemon has connected, the agent does not notice; the browser does, and the
    reason is `session-exit`. The domain disappears and
    qubesd removes the disposable.

`/sbin/poweroff` must exist: `qvm-shutdown` makes the kernel execute exactly
that path (`CONFIG_STATIC_USERMODEHELPER_PATH`). It is a static program that
logs, calls `sync()` and `reboot(RB_POWER_OFF)`. Because every usermode-helper
call of the kernel ends up there, it acts only when called as root under the
name `poweroff`, `halt` or `reboot`.

Daemon output goes to `/run/qtb/log/<name>.log` (root only), to the console in
debug mode; the last lines are quoted on the console when a daemon fails.
The image must provide `/var/run -> /run` and a writable `/var/log/qubes`
(a link to `/run/qubes`, shipped by `20-agents`).

### Users

| User | uid:gid | Supplementary groups | Runs |
|---|---|---|---|
| root | 0:0 | | qtb-init, qrexec-agent, qubesdb-daemon, qubes-gui |
| qtbx | 990:990 | none | Xorg |
| qtbnet | 991:991 | qubes (98), qtbx (990) | qtb-socks, qrexec-client-vm |
| user | 1000:1000 | none | qtb-session, Tor Browser |

The browser user is deliberately not in group `qubes`: it cannot open
`/dev/xen/*` (the kernel runs with `xen_privcmd.unrestricted`), cannot enter
`/run/qubes`, and so can neither make qrexec calls nor read qubesdb. The
image contains no setuid binaries, no `su`, no `sudo`.

Xen device nodes, each open to exactly the processes that need it (traced
on the bench):

| Node | Owner | Mode | Opened by |
|---|---|---|---|
| `gntalloc` | root:qtbx | 0660 | Xorg (window buffers), qrexec-client-vm |
| `evtchn`, `xenbus`, `privcmd`, `hypercall` | root:qubes | 0660 | qrexec-client-vm |
| `gntdev` and anything else | root | 0600 | nobody unprivileged |

Xorg, the process the browser talks to directly, thus reaches no hypercall
interface. `qtbnet` keeps `privcmd` because libvchan's server side opens it to
ask whether the peer is alive; removing it would need a patch to that library.

### Log lines

Every component writes milestone lines to `/dev/console` (hvc0, which dom0
stores in `/var/log/xen/console/guest-<name>.log`), one line each:

    qtb <CLOCK_MONOTONIC seconds, 6 decimals> <component> <event> [key=value ...]

Mandatory events: `init start`, `init qrexec-agent-started`,
`init qubesdb-synced`, `init gui-agent-started`, `session x-ready`,
`session browser-exec`, `session window-mapped`, `session ready`,
`init activated`, `init poweroff reason=<...>`. With `/vm-config/qtb-debug=1`
(or `qtb.debug` on the kernel command line) components may log more; the
qubesdb flag is known only after step 6, the command-line flag from the start. These
lines are the measurement interface: `dom0/qtb-bench` and `test/e2e` parse
them.

## 4. Session and readiness

`qtb-session` (static, uid 1000):

1. Wait for `/run/qtb/gui-started` (created by `qtb-init` when the GUI
   agent's status is `started`), then connect to `/tmp/.X11-unix/X0` (raw X11
   protocol, no Xlib; connecting, not testing for the socket, because the
   server answers clients later than the socket appears). Select
   `SubstructureNotify` on the root window. Log `x-ready`.

   The wait for the agent is required: the agent learns of windows only from
   root-window events it selects just before it writes `started`, and it
   never enumerates existing windows on a first connection. A window created
   earlier is never shown by any GUI daemon (seen on the bench).
2. Fork and execute the browser (section 5). Log `browser-exec`.
3. When a top-level window larger than 200x100 is mapped, log
   `window-mapped`.
4. Wait for quiescence: the browser's process group used less than 5 % of one
   CPU in each of four consecutive 250 ms intervals, or 20 s have passed since
   the map. Create `/run/qtb/session/ready`, log `ready`. Four, because the
   browser is silent for 0.20 to 0.41 s (0.44 s in an earlier series) between
   painting and starting its spare content processes from a 1 s timer, and a
   faster CPU makes that silence longer; two intervals were too few in a model
   of one.
5. Wait for the browser to exit; exit with its status. If the browser exits
   before step 4, create `/run/qtb/session/failed` first.

   A restart from inside the browser is not an exit. Changing the security
   level or the language makes Firefox fork a new detached browser and end the
   old process with status 0. `qtb-session` is the child subreaper
   (`PR_SET_CHILD_SUBREAPER`): when the browser has ended with status 0, it
   looks for a child of its own in the browser's process group that runs the
   same executable and is no content process, makes it the browser
   (`browser-restarted pid=`) and goes on waiting. Without this the qube would
   power off, and no security level but Standard could ever be used, because
   every session starts from the seed.

`/usr/lib/qtb/qtb-ready [timeout_s]` (static) blocks until
`/run/qtb/session/ready` exists (exit 0), `failed` exists (exit 1), or the
timeout expires (exit 0 if `/run/qtb/gui-started` exists, else 1). The timeout
is the argument, else `/vm-config/qtb-ready-timeout` (1 to 86400 s; the
emulated bench needs more), else 45 s. The qrexec services ignore the argument
the agent passes them. `qtb-session` itself waits up to 120 s for
`/run/qtb/gui-started` and then up to 10 s for the X connection.

qrexec services in `/etc/qubes-rpc/` (executables):

| Service | Behaviour |
|---|---|
| `qubes.WaitForRunningSystem` | `qtb-ready` — the preload checkpoint |
| `qubes.WaitForSession` | `qtb-ready` |
| `qubes.SetMonitorLayout` | resize the X screen to the layout on stdin |
| `qubes.WaitForNetworkUplink` | mode `tcp`: (re)configure `eth0`, wait for carrier; else exit 0 |
| `qubes.SuspendPre`, `qubes.SuspendPost`, `qubes.SuspendPreAll`, `qubes.SuspendPostAll` | exit 0 |
| `qubes.VMShell`, `qubes.VMRootShell` | only if `/run/qtb/debug` exists: `exec /bin/sh`; else exit 126 |

Services are symlinks to static programs (`qtb-ready`, `qtb-rpc`) or
self-executable files: the agent executes them directly, without a shell or a
login profile. The agent forks `logger` for the stderr of every service call;
the image ships a stub `/usr/bin/logger` that copies stdin to `/dev/kmsg` in
debug mode and discards it otherwise.

## 5. Tor Browser

* Installed from the signed upstream tarball at `/opt/tor-browser/Browser`,
  minus `Browser/TorBrowser/Tor` (bundled tor and pluggable transports; never
  executed with `TOR_PROVIDER=none`). No upstream file is changed; one file is
  added, `Browser/distribution/policies.json` (see updates below). Any active
  policy makes Firefox switch off Web Serial, which a page can see
  (`'serial' in navigator`), so the file also sets
  `DefaultSerialGuardSetting` to 3 (ask), the browser's own default. The
  parity test compares the image with a stock browser started by its own
  start script without the file.
* Started as `./firefox.real` with cwd `/opt/tor-browser/Browser`, no
  arguments, and exactly this environment:

      PATH=/usr/bin:/bin HOME=/home/user USER=user LOGNAME=user DISPLAY=:0
      TOR_PROVIDER=none TOR_SOCKS_IPC_PATH=/run/qtb/socks/socks.sock
      DBUS_SESSION_BUS_ADDRESS=disabled: GSETTINGS_BACKEND=memory

  (`GSETTINGS_BACKEND=memory` is what upstream's start script exports; it
  comes from `/etc/qtb/browser.env`.)

  `TOR_PROVIDER=none` is mandatory in 16.0: with `TOR_SKIP_LAUNCH=1` alone the
  browser waits for a control port and never applies the SOCKS settings.
* The profile is the default portable one,
  `Browser/TorBrowser/Data/Browser/profile.default`, with caches in
  `.../Caches/profile.default`. Both live on erofs as a *seed* produced at
  image build time (two clean runs at the final path, 1920x1080 screen), and
  are made writable by an overlay: lower = the erofs directory
  `/opt/tor-browser/Browser/TorBrowser/Data`, upper and work directories on
  tmpfs under `/run/qtb/ovl`, mounted on the same path. `/home/user` gets the
  same treatment (it carries the seeded fontconfig cache, Mesa's shader cache
  and the tarball's GTK `settings.ini`). The overlay upper needs extended
  attributes on tmpfs (`CONFIG_TMPFS_XATTR=y`): without them, removing or
  renaming a directory that came with the image fails with EIO. With them the
  overlays are mounted `redirect_dir=on,metacopy=on`.
* Per-profile random identifiers that a seed would otherwise share between all
  sessions (WebExtension UUIDs and the caches keyed by them, `nimbus.profileId`,
  `toolkit.profiles.storeID`, the Profile Groups database, sync GUIDs, the
  GUIDs in places/favicons/bookmark backups) are removed from the seed so that
  each boot generates its own. `guest/rootfs/README.md` lists what is scrubbed
  and what that costs.
* Nothing web-visible is changed for speed. The default image keeps Mesa
  llvmpipe (WebGL) and the system FFmpeg (H.264), because removing them changes
  what a page can observe. `QTB_LEAN=1` builds the smaller variant and says so.
  The X server's own GLX module is not shipped: WebGL does not use it, no
  probe value depends on it, and the browser used 43 MiB less memory at idle
  against a server without GLX (native, 5 runs each).
* `guest/rootfs/tests/probe-parity.sh` compares 587 values that a page can
  read with a stock Tor Browser started by its own start script. In the default
  image only the two that measure time differ; in the lean image 97 more do
  (WebGL, H.264, AAC).
* The profile seed carries `onion-aliases.json` with SecureDrop's signed rule
  set (`*.securedrop.tor.onion` names), fetched and verified at image build
  time against the key the browser itself contains (`QTB_ONION_ALIASES`: `1`
  downloads, `cached` uses the last verified download, `0` leaves them out).
  Stock Tor Browser fetches the rules at start and retries after 24 h; behind the activation gate that
  one request of a pool member always fails, and the names would not work. The
  browser keeps the seeded rules when an update fails.
* Tor Browser starts three spare content processes even in a 2000 MiB guest
  (its low-memory limit overflows to 0 in 32 bits). One spare process would
  save about 13 MiB, at idle and with five tabs; the stock value is kept,
  because that is not worth a deviation from upstream preferences.
* Updates are disabled by policy (`DisableAppUpdate`, and `ExtensionUpdate`
  false for the bundled NoScript): the image is read-only and every session
  starts from the same seed, so an update would be fetched again in every
  session. Updating means rebuilding the image; an image must not be kept
  past the next Tor Browser release. `docs/install.md` says so at the top, the
  installer repeats it, and `qtb-launch` warns about an old image.
* Sound: pages find a working audio device that plays into nothing (a sound
  server with a null sink, started on demand, never on the start path).
  Without one, `AudioContext.resume()` never settles and audible media fail,
  which a page can see after any click and which stalls pages that wait for
  it. Audible output through an audio qube is not provided.
* The whole cursor theme is shipped, not only the shapes that the traced runs
  happened to show.
* Not provided in the prototype: audible sound, file copy to and from other
  qubes (a download can be saved but neither opened nor taken out, and it is
  gone when the qube ends), printing to a printer, clock synchronisation.
  Compared with a Whonix-Workstation disposable there is also no sdwdate, no
  control port (New Identity cannot ask tor for new circuits; it gets them
  through new SOCKS credentials), and no AppArmor confinement of the browser
  (the kernel has no mandatory access control).

## 6. Activation gate

A preloaded browser must not talk to tor before a human asked for it: pool
members are started seconds after the previous launch, or when dom0 boots, and may
sit paused for hours.

* `qtb-socks` accepts the browser's connections on
  `/run/qtb/socks/socks.sock` but, while `/run/qtb/activated` does not exist,
  closes each one immediately without forwarding a byte.
* `qtb-init` creates `/run/qtb/activated` when the GUI agent reports that a GUI
  daemon has connected (`/run/qubes/gui-agent.status` contains `connected`).
  dom0 starts the GUI daemon for a preloaded disposable only when it is handed
  out, and for a cold start right after qrexec connects. Activation is sticky.
* `/run/qtb` is root-owned: the browser user cannot open the gate.
* On activation, after opening the gate, `qtb-init` re-reads
  `/keyboard-layout` (2 s limit) and runs `/usr/lib/qtb/on-activated`, so a
  browser preloaded under another layout follows the current one. This happens
  once: activation is sticky, so a later daemon reconnect or layout change is
  not followed.
* In mode `mux` the idle qrexec call to the tor qube exists from boot (it
  carries no tor traffic before activation). Consequence: filling the pool
  starts the tor qube if it is not running, because an allow rule autostarts
  its target. `install.sh --no-autostart` writes `autostart=no` on the two
  allow lines: then nothing of qtb starts the tor qube, and a browser shows a
  proxy error until the user does, after which it connects within about 5 s.

## 7. Reaching tor

`qtb-socks` listens on the unix socket and forwards byte-transparently. Tor
Browser's stream isolation (SOCKS5 username `<first-party>:<context>` and a
nonce password) therefore reaches tor unchanged. The mode comes from
`/vm-config/qtb-net`:

| Mode | netvm | Transport | Notes |
|---|---|---|---|
| `mux` (default) | none | one long-lived qrexec call `qtb.SocksMux` to `@default`, multiplexed | no IP stack use, no per-connection policy evaluation |
| `qrexec` | none | one qrexec call `qtb.Socks` per SOCKS connection | no qtb code in the tor qube; 16.9-22.6 ms per connection (published, sequential calls), stalls while qubesd is busy |
| `tcp` | tor qube | TCP to `<qubes-gateway>:<port>` (default 9150) | vif attach at start, in-kernel wait for the netvm |

dom0 policy redirects `@default` to the tor qube, so the guest never learns its
name:

    qtb.SocksMux + @tag:qtb @default allow target=<torvm>
    qtb.Socks    + @tag:qtb @default allow target=<torvm>
    qtb.SocksMux * @anyvm @anyvm deny
    qtb.Socks    * @anyvm @anyvm deny
    qtb.SocksMux * @anyvm @adminvm deny
    qtb.Socks    * @anyvm @adminvm deny
    qubes.ClipboardPaste * @tag:qtb @anyvm ask
    *            * @tag:qtb @anyvm deny notify=no
    *            * @tag:qtb @adminvm deny notify=no

The services take no argument (`+`). The last two lines make a browser qube
unable to call anything else: without them the system's default policy would
let it, like any disposable, start further disposables of its own template,
ask dom0 for the time, and raise file-copy prompts. The guest itself calls
nothing but the two services. The `qubes.ClipboardPaste` line keeps the stock
rule for text copied out of the browser: when the user presses Ctrl+Shift+V in
another qube, dom0's GUI daemon evaluates this service in the name of the qube
the text comes from, and "ask" counts as consent given by the shortcut.

`qtb-socks` runs `qrexec-client-vm --use-stdin-socket @default <service>`:
without the flag the client answers the remote end of stream by closing
stdout, which does nothing when stdin and stdout are one socket.

In the tor qube:

* a dedicated listener
  `SocksPort unix:/run/tor/qtb-socks.sock WorldWritable IPv6Traffic PreferIPv6 KeepAliveIsolateSOCKSAuth ExtendedErrors`
  (the flags Tor Browser gives its own tor). Outside Whonix the line is
  written as `+SocksPort`, because a plain one in `torrc` would replace the
  listeners of the distribution's defaults file;
* `qtb.Socks`: a socket-backed qrexec service (symlink to that socket, with
  `skip-service-descriptor=true` and `exit-on-service-eof=true`);
* `qtb.SocksMux`: `qtb-muxd`, a Python 3 standard-library program that speaks
  the mux protocol on stdin/stdout and opens one connection to the SOCKS socket
  per stream. It parses input from the browser qube and is written to treat
  every byte as hostile. The service passes on nothing from the caller. It allows two concurrent
  sessions per source qube; the tor qube can allow more (gvpool needs one per
  browser), see `torvm/qubes-rpc/qtb.SocksMux`.
* tor exits when it cannot create a listener (as root only at the next reload,
  not at start), and `tor --verify-config` does not notice. Debian's and Whonix's AppArmor
  profiles name every socket tor may create, so `torvm/install.sh` adds the
  rule first, then the snippet, and verifies. The listener is taken out again
  only when tor refuses the configuration with the snippet and accepts it
  without; refused either way it stays, with a notice (on Whonix that is the
  normal state early in the boot, before tor's generated include exists).
* The rule and snippet are re-applied before every tor start, because a
  package upgrade can put the AppArmor file back: mode `system` (template or
  standalone) installs `qtb-tor-setup.service`, pulled in by `tor.service` and
  `tor@default.service` with `Wants=`, so that a failing repair leaves tor
  running without the qtb listener; mode `appvm` (sys-whonix, files under
  `/usr/local`) uses a boot hook in `/rw/config/rc.local-early.d` that queues
  the same step. tor keeps an already open listener across a reload even when
  it could no longer create it; only a start or a new listener is at risk.

### Mux protocol (version 1)

All integers little-endian. After connecting, each side sends the 8 bytes
`QTBMUX1\n`. Then frames:

    u32 stream_id | u8 type | u8 flags (0) | u16 length | payload[length]

`length` is at most 16384. Types:

| Type | Name | Direction | Payload |
|---|---|---|---|
| 1 | OPEN | client to server | none; stream ids are chosen by the client, nonzero, strictly increasing within a session |
| 2 | DATA | both | bytes |
| 3 | EOF | both | none; sender will send no more DATA (half close) |
| 4 | RESET | both | none; stream is dead in both directions |
| 5 | WINDOW | both | u32 credit: receiver has consumed this many DATA bytes |

Flow control is per stream and per direction: a sender may have at most
262144 bytes of DATA outstanding (sent and not yet credited). Credit is
returned in steps of a quarter window and not after the peer's EOF. The
server allows at most 256 concurrent streams and answers an OPEN beyond that
with RESET; the client opens at most 240 (and at most 100 concurrent calls in
mode `qrexec`, below the target's limit of 128 qrexec ports, which all qubes
that call the tor qube share).

A frame of any type for a stream that was opened earlier and is now finished
is ignored (DATA in flight when the other side resets is legitimate). These
end the whole session: a malformed frame, an unknown type, nonzero flags, a
frame for a never-opened id, an id that does not increase, OPEN with id 0 or
a payload or from the server, EOF/RESET with a payload, WINDOW whose length
is not 4 or whose credit exceeds what is outstanding, DATA beyond the window,
DATA after the sender's own EOF, a second EOF. Zero-length DATA and zero
credit are no-ops. A stream is finished when both sides have sent EOF or
either sent RESET.

`qtb-socks` starts the mux session at boot (before the pause; an idle session
carries no traffic) and re-establishes it when it breaks (first retry after
200 ms, backing off to 5 s). While the session is down, clients wait in the
listen backlog during the first three failed attempts and are refused after
that. The server ends a session that has not sent its greeting within 10 s.
Version 1 has no keep-alive: a server that accepts the session and then stops
reading stalls all streams until the qrexec call ends.

## 8. Clock and randomness

* No clock synchronisation service. Xen provides wall-clock time at boot.
* `qtb-init` shifts `CLOCK_REALTIME` once by a uniformly random offset in
  [-1 s, +1 s], so that sessions cannot be linked with each other or with
  other qubes by dom0's exact clock error. The range is about what sdwdate
  leaves on a Whonix qube. Whonix's boot clock randomisation uses +-180 s, but
  sdwdate corrects it afterwards; here nothing would, and a page can read the
  clock to about 0.1 s, so an offset of minutes would itself mark a session
  across sites and circuits.
* A paused guest's clocks step forward by the pause length on unpause (native
  TSC); nothing needs to be resynchronised.
* `/qubes-random-seed` is credited to the kernel RNG. Every disposable is a
  separately booted VM: no snapshot is ever resumed twice, so RNG, ASLR and NSS
  state are never duplicated.

## 9. Screen size

The first Tor Browser window is sized once, from the X screen at creation
(1400x900 content on 1920x1080; smaller buckets on smaller screens). A
preloaded browser is created before dom0 knows where it will appear, so the
installer writes the real monitor size into `vm-config.qtb-screen`, and
`qtb-init` passes it to the GUI agent as `W`/`H`. Fallback: 1920x1080.
`qubes.SetMonitorLayout` resizes the X screen later; the window keeps its size.

## 10. dom0 side

* `dom0/install.sh` creates the objects of section 2 from a dist bundle,
  installs the kernel directory in `/var/lib/qubes/vm-kernels/`, the policy
  file `/etc/qubes/policy.d/30-qtb.policy`, `qtb-launch`, `qtb-bench` and a
  menu entry. `dom0/uninstall.sh` removes all of it.
* `qtb-launch` is a short Python script with no imports outside the standard
  library. It sends `admin.vm.CreateDisposable` for `qtb-dvm` to
  `/var/run/qubesd.sock`, then `admin.vm.Start` for the returned name. On a
  pool hit all the work happens inside `CreateDisposable` (unpause, and the
  flag reset that makes dom0 start `qubes-guid`); `Start` on a qube that is
  not halted succeeds and does nothing. On a miss the disposable is returned
  halted and `Start` boots it. No qrexec call into the guest is needed: the
  browser is already running, and the guest powers itself off when the
  browser exits.
* dom0 gets no compiled code from this project.
* The dist bundle (`dom0/mkdist.sh`): `SHA256SUMS`, `qtb-root.img`,
  `qtb-image.info` (browser version and release date),
  `vm-kernels/qtb-<kver>/{vmlinuz,default-kernelopts-common.txt,default-kernelopts-nopci.txt}`,
  `dom0/{install.sh,uninstall.sh,qtb-launch,qtb-bench,30-qtb.policy.in,qtb-tor-browser.desktop}`.
  Everything the installer creates carries a marker (feature `qtb-managed`,
  marker lines, `.qtb-managed` in the kernel directory); uninstall removes
  only marked objects.

## 11. Repository layout and build interfaces

    kernel/            guest kernel: config fragments, patch, build and test scripts
    guest/init/        qtb-init, qtb-session, qtb-ready, poweroff, logger stub, RPC services
    guest/agents/      build of vchan, qubesdb, qrexec, GUI agent, Xorg drivers; qubes-run-xorg
    guest/socks/       qtb-socks
    guest/rootfs/      Debian trixie file closure, Tor Browser install, seed profile, image assembly
    torvm/             qtb-muxd, service files, torrc snippet, installer for the tor qube
    dom0/              install/uninstall, qtb-launch, qtb-bench, policy
    test/run-all.sh    every component's checks
    test/native/       the finished image started natively, and its measurements
    test/xen-harness/  Xen-in-QEMU bench
    test/e2e/          end-to-end tests on the bench
    docs/              research report, installation, measurement protocol, probes,
                       screenshots, notes for other projects
    fetch.sh build.sh  the downloads; the whole build

Build variables (all scripts honour them):

* `QTB_BUILD`: build directory, outside the repository
  (default `$HOME/.cache/qtb-build`; the kernel is built next to it, in
  `$(dirname $QTB_BUILD)/kernel`).
* `QTB_DL`: downloads: the kernel and Tor Browser archives with their
  signatures, the Tor Browser signing key, SecureDrop's rule set.
* `QTB_REFS`: clones of the Qubes sources.
* `QTB_QUBES_PINS`: another list of pinned commits than
  `guest/agents/sources.txt`. `QTB_CGROUP2`: where cgroup v2 is mounted.

Each guest component has `build.sh`, which builds from scratch into
`$QTB_BUILD/<component>/` and populates its stage directory
`$QTB_BUILD/stage/<NN-name>/` with files at their final paths, ownership and
modes recorded in `$QTB_BUILD/stage/<NN-name>.perms` (lines
`path uid gid mode`, for entries that are not `0 0` with the file's own mode):

| Stage | Owner | Content |
|---|---|---|
| `10-base` | guest/rootfs | pruned Debian trixie closure, `/etc/passwd`, `/etc/group`, directories |
| `20-agents` | guest/agents | Qubes agents, Xorg drivers and configuration, `qubes-run-xorg`, X helper tools |
| `30-init` | guest/init | `/sbin/init`, `/sbin/poweroff`, `/usr/lib/qtb/*`, `/etc/qubes-rpc/*`, `/usr/bin/logger` |
| `40-socks` | guest/socks | `/usr/lib/qtb/qtb-socks` |
| `50-tb` | guest/rootfs | `/opt/tor-browser`, seeded profile, `/home/user`, `/etc/qtb/prefetch.list` |

`guest/agents/build.sh` also writes `$QTB_BUILD/stage/20-agents.pkgs` (the
Debian packages its binaries need at run time) and `20-agents.files` (the
exact Debian paths behind them, used to prune the base). `libgcc_s.so.1` is
required although no `DT_NEEDED` entry names it: glibc loads it for thread
cancellation, and without it qubesdb and every qrexec connection fail.

`guest/rootfs/mkimage.sh` merges the stages in order (on a path conflict the
later stage wins: `20-agents` replaces `/usr/bin/xkbcomp` with a wrapper that
answers the default keymap from a prebuilt file), sets owners from `.perms`,
verifies that every ELF file's `DT_NEEDED` entries resolve inside the image,
and writes `$QTB_BUILD/out/qtb-root.img` (erofs) with a manifest that records
a content hash of every stage. The image has a merged `/usr`. The lean variant
is written to `out/qtb-root-lean.img` from `$QTB_BUILD/rootfs/lean/`.
Uncompressed is the default; `QTB_EROFS_COMPRESS=lz4hc` saves 41 % of the size,
costs 0.12 to 0.16 s to the window on fast storage and wins on a disk of
150 MB/s (native measurements; zstd was never faster).

Stages are prepared next to the old one and swapped in as a whole by
`guest/swap-stage.sh`, under `flock -x $QTB_BUILD/stage.lock`; readers take
`flock -s`, and `mkimage.sh` refuses to write an image if a stage changed
during the merge.

`/etc/qtb/prefetch.list`: one absolute path per line, `#` comments, less than
64 KiB, every file readable by uid 1000.

The kernel build writes the Qubes kernel directory to
`$QTB_BUILD/out/qubes-vm-kernel/qtb-<kver>/`, where `dom0/mkdist.sh` expects
it. The top-level `build.sh` runs all component builds in order and ends with
the dist bundle: `$QTB_BUILD/dist`, or `$QTB_BUILD/dist-lean` with
`QTB_LEAN=1`. Two builds from the same inputs give the same kernel, base,
agents, init and socks bytes; the profile seed differs in every build. (The
kernel is configured with `RUSTC`, `BINDGEN` and `PAHOLE` switched off:
Kconfig otherwise records their versions in the image.)
`test/run-all.sh` runs every native suite, with `--bench` the emulated ones.

Static programs (`guest/init`, `guest/socks`) are built with `musl-gcc` and
depend on nothing in the image except documented command-line tools
(`qubesdb-daemon`, `qubesdb-multiread`, `qrexec-client-vm`). Programs that
link Qubes or X libraries are built inside a Debian trixie chroot by
`guest/agents`.

### Interfaces between components

These are fixed so that components can be built and tested independently.

* **qubesdb keys** `qtb-init` reads (from `qubesdb-multiread /`):
  `/qubes-gui-domain-xid`, `/qubes-random-seed`, `/qubes-ip`, `/qubes-gateway`,
  `/keyboard-layout`, `/vm-config/qtb-screen` (`<W>x<H>`),
  `/vm-config/qtb-net` (`mux`, `qrexec` or `tcp`; default `mux`),
  `/vm-config/qtb-socks-port` (mode `tcp`; default 9150),
  `/vm-config/qtb-debug`, `/vm-config/qtb-ready-timeout` (1 to 86400 s;
  default 45).
  The parsed result is written to `/run/qtb/qdb` as `key=value` lines (mode
  0644) for the other components.
* **`qubes-gui`** is started as `/usr/bin/qubes-gui -d <xid>` with `W`, `H`
  and `DISPLAY=:0` in the environment. `/usr/bin/qubes-run-xorg` is provided
  by `guest/agents`; it must end in an `exec` of Xorg (the agent tracks that
  pid), run Xorg as `qtbx` without supplementary groups, serve display `:0` on
  `/tmp/.X11-unix/X0`, and accept local connections from any uid. If the agent
  does not open its input socket within 5 s, it exits with status 1 rather
  than start a server that could never receive input.
* **`qtb-socks`** command line:
  `qtb-socks -m <mux|qrexec|tcp> [-H <host> -P <port>] [-l <listen path>] [-g <gate path>] [-q <qrexec-client-vm path>] [-v]`.
  Defaults: listen `/run/qtb/socks/socks.sock` (mode 0666; `qtb-init` creates
  `/run/qtb/socks` owned by `qtbnet`), gate `/run/qtb/activated`,
  qrexec client `/usr/bin/qrexec-client-vm`, target `@default`, services
  `qtb.SocksMux` and `qtb.Socks`. It watches the gate path with inotify.
* **Browser command**: `qtb-session` reads `/etc/qtb/browser.cmd` (line 1:
  working directory; each further line: one argv element) and
  `/etc/qtb/browser.env` (extra `KEY=VALUE` lines appended to the environment
  of section 5). Both are shipped by `guest/rootfs` in stage `50-tb`. If
  `browser.cmd` is missing: cwd `/opt/tor-browser/Browser`, argv
  `./firefox.real`.
* **Hooks** (optional executables, run as `user` with `DISPLAY=:0`, not waited
  for): `/usr/lib/qtb/on-x-ready` (by `qtb-session`, after `x-ready`) and
  `/usr/lib/qtb/on-activated` (by `qtb-init`, on activation). `guest/agents`
  uses them to apply the keyboard layout from `/run/qtb/qdb`, and keeps a
  record of the applied layout in `/run/qtb/session/keymap` so that an
  unchanged layout costs nothing.
* **RPC services**: `guest/init` ships all services of section 4 except
  `qubes.SetMonitorLayout`, which `guest/agents` ships (it needs X tools).
* **Shell**: `/bin/sh` is busybox (static, from stage `10-base`), available to
  service scripts and to the debug shell. Nothing of ours on the start path
  depends on it. One exception cannot be avoided without patching Xorg: the
  server runs the keymap compiler through `popen` at each start.
* **`/run/qtb/qdb`** lines are `key=value` without a leading slash, as
  `qubesdb-multiread` names the keys (readers accept both spellings).
* **Xorg** runs as
  `/usr/lib/xorg/Xorg :0 -nolisten tcp -noreset -config /run/qtb/xorg.conf -logfile /run/qtb/xorg/Xorg.0.log`
  with screen-saver and DPMS timers off (a long pause would otherwise look
  like hours of idle time).
* **`qrexec-agent`** runs service executables as the requested user by
  `setuid` (no PAM): `user` (uid 1000) for dom0's default-user calls, root for
  root calls.

Source versions: guest qrexec, qubesdb and vchan from the `release4.3`
branches, qrexec-agent with one local patch (setuid without PAM); the GUI
agent (4.4.2) and qubes-gui-common from `main`, for the agent's
Xorg-before-daemon start order, the agent with one local patch (it no longer
logs or leaks strings that an X client chooses). Nothing of qubes-linux-utils
is used. The commits are pinned and their signatures checked against Qubes
developer keys at build time (`guest/agents/README.md`).

## 12. What can and cannot be verified without Qubes hardware

Verified in this repository's bench (Xen 4.17 in QEMU without hardware
virtualisation): boot of the kernel as a PVH guest, qrexec in both directions,
the release4.3 GUI daemon (4.3.21) showing a window that the main-branch
agent (4.4.2) had mapped before any daemon existed, across pause and unpause,
the same with the real image and Tor Browser, pages loaded through the real
qrexec, and whatever else `test/e2e` covers. dom0 is a script there, without
qubesd, and tor is a SOCKS stub; no test has fetched a page through the Tor
network. The quiescence rule never fired
there (always the 20 s cap); it does natively. Timings from the bench are emulated and
are only meaningful as A/B comparisons under identical conditions. End-to-end
tests that connect a GUI daemon must also assert that it logged no failed
shared-memory attach: a failed first mapping in dom0 leaves a blank window
that a "window mapped" check does not catch.

Not verifiable here, and therefore the first things to measure on a real
R4.3 machine (`docs/measure-on-qubes.md`): click-to-window on a pool hit; a
page through the real tor qube;
the 4.4 GUI agent against the real R4.3 GUI daemon; kernel boot with Xen 4.19;
RAM per paused browser; behaviour after a long pause; pool refill interference.
