# guest/agents: Qubes guest agents and the X server side (stage 20-agents)

This component builds everything in the qtb guest image that talks to dom0
on behalf of Qubes, and the X server set-up around it:

| What | Source | Staged as |
|---|---|---|
| vchan library | qubes-core-vchan-xen, release4.3 | `/usr/lib/x86_64-linux-gnu/libvchan-xen.so.1` |
| qubesdb daemon and tools | qubes-core-qubesdb, release4.3 | `/usr/bin/qubesdb-daemon`, `/usr/bin/qubesdb-cmd` (+ `-read`, `-multiread`, `-list`, `-write`, `-rm`, `-watch` links), `libqubesdb.so` |
| qrexec agent and client | qubes-core-qrexec, release4.3, one local patch | `/usr/lib/qubes/qrexec-agent`, `/usr/bin/qrexec-client-vm`, `libqrexec-utils.so.4` |
| GUI agent | qubes-gui-agent-linux, main (4.4.2) + qubes-gui-common, one local patch | `/usr/bin/qubes-gui` |
| Xorg video and input drivers | same | `/usr/lib/xorg/modules/drivers/{dummyqbs_drv.so,qubes_drv.so}`, `/usr/lib/libxf86-qubes-common.so` |
| X server starter | `src/qubes-run-xorg.c` | `/usr/bin/qubes-run-xorg` |
| keymap compiler wrapper | `src/qtb-xkbcomp.c`, `src/default-keymap.xkb` | `/usr/bin/xkbcomp`, `/usr/share/qtb/xkb/default.{xkb,xkm}`, `/usr/lib/qtb/xkbcomp.real` |
| monitor layout service | `src/qtb-set-monitor-layout.c` | `/usr/lib/qtb/qtb-set-monitor-layout`, `/etc/qubes-rpc/qubes.SetMonitorLayout` (link) |
| keyboard layout hooks | `src/qtb-keymap.c` | `/usr/lib/qtb/on-x-ready`, `/usr/lib/qtb/on-activated` (link to it) |

Left out on purpose: PulseAudio/PipeWire modules, the Python tools,
`qubes-gui-runuser`, the qrexec fork server, everything that needs PAM or
systemd, and all of qubes-linux-utils (nothing built here needs it).

`DESIGN.md` at the top of the repository is the contract; sections 3 and 9
and the interface list describe how these pieces are used.

## Building

Needs root on a Debian/Ubuntu machine with `debootstrap`,
`debian-archive-keyring`, `git`, `gpg`, `unshare`; the tests also need
`erofs-utils`, and `shellcheck` checks the scripts. Variables: `QTB_BUILD`
(build directory), `QTB_REFS` (clones of the Qubes repositories:
`guest-r43/qubes-core-{vchan-xen,qubesdb,qrexec}`, `qubes-gui-agent-linux`,
`qubes-gui-common`; `../../fetch.sh` makes them, each with the pinned commit
and its signed tag).

    ./mkchroot.sh          # once: Debian trixie build chroot, about 1.1 GB
    ./sources.sh check     # optional: only look at the Qubes sources, 1 s
    ./build.sh             # sources -> stage and runtime root, about 55 s
    ./build.sh --assemble  # only redo the stage and the runtime root

`mkchroot.sh` runs debootstrap (minbase, trixie) with the Debian archive
keyring and stops unless debootstrap reports a valid Release signature; apt
inside the chroot keeps its signature checks. `build.sh` never builds inside
the reference clones: `sources.sh` checks the pinned commits and their
signatures (next section) and exports them to `$QTB_BUILD/agents/work/src`;
branch, version, commit and signer are recorded in
`$QTB_BUILD/agents/versions.txt`. The chroot sees the repository read-only
and the clones not at all. The files in `patches/` are applied to the exported
sources without fuzz; a patch that is missing, does not match exactly or is
already in the source ends the build before a stage is made (tried with a
changed context line and with the file removed).

The new stage is made next to the old one, checked there, and put in its
place by `../swap-stage.sh`, which holds `$QTB_BUILD/stage.lock` for that
moment only (`../rootfs/README.md`, "Stage lock"). A build that fails its
checks leaves the old stage as it was. `test/stage-swap-check.sh agents`
(top of the repository) tests this.

Checked once: `mkchroot.sh` (78 s with a warm package proxy), `build.sh`
(28 s) and the native test, run from nothing with a different `QTB_BUILD`,
gave the same package set and the same 18 stage files, bit for bit. (One of
them, the compiled keymap, matched by chance: see "Keymap: prebuilt". Since
that was fixed, four builds with environments of different length, and one
in another `QTB_BUILD` directory, gave identical stages.)

### Sources and signatures

`sources.txt` pins the commit of each of the five Qubes repositories and says
what vouches for it. `sources.sh`, which `build.sh` runs before it touches
the results of the last build, stops unless all of this holds:

1. The clone below `$QTB_REFS` is at the pinned commit. What else is in its
   work tree does not matter: only the commit is used.
2. The signed tag that belongs to the commit is there. A shallow clone may
   not have it; it is then fetched from `https://github.com/QubesOS/<name>`.
   Tag and commit go into an empty repository in `$QTB_BUILD/agents/git`, not
   into the clone; there git computes every object's name from its content.
3. The tag names itself what `sources.txt` says and is on the pinned commit.
4. `git verify-tag` accepts its signature with a keyring that holds nothing
   but the keys in `keys/`, and the primary key that made it is a developer's
   one listed in `sources.sh`. An expired or revoked key is not accepted.
5. The files in `keys/` hold exactly the keys listed there by fingerprint,
   and the developer's key carries a valid certification by the Qubes Master
   Signing Key that the master key has not withdrawn since.

| File in `keys/` | Fingerprint | SHA-256 of the file |
|---|---|---|
| `qubes-master-key.asc`, Qubes Master Signing Key | `427F 11FD 0FAA 4B08 0123 F01C DDFA 1A3E 3687 9494` | 636483a85ff5953f3db25e5f95c759151bf028698c51ba4c93520b79935bcc2c |
| `marmarek-qubes-code-signing-keys.asc`, Marek Marczykowski-Górecki (Qubes OS signing key) | `0064 428F 4554 51B3 EBE7 8A7F 0639 38BA 42CF A724` | f2f4dfc32c6d329dd8bc36a536771f99fc5dab7b64df8cfc17423a4660e8a9b9 |

Both are byte for byte the files `keys/master-key/qubes-master-key.asc` and
`keys/core-devs/marmarek-qubes-code-signing-keys.asc` of
`https://github.com/QubesOS/qubes-secpack`, commit
32b11ee0eeb16f630e806f228e47c63baf928b3c, fetched over https. That commit and
its tag `marmarek_sec_32b11ee0` are signed by
`2D17 71FE 4D76 7EDC 76B0 89FA D655 A4F2 1830 E06A` (Marek's security pack
key, in the same repository, certified by the master key).

The fingerprint of the master key is what everything hangs on. It was found
to be the same in these places (all read from one machine, over https, on
24 December 2026):

* the security pack;
* `https://keys.qubes-os.org/keys/qubes-master-signing-key.asc` (the same
  file);
* the page "Verifying signatures" on `doc.qubes-os.org`, and its source in a
  clone of `QubesOS/qubes-doc`;
* the keys served for it by `keys.openpgp.org` and `keyserver.ubuntu.com`;
* `QubesOS/qubes-builderv2`, whose scripts carry it;
* the collection `distribution-gpg-keys` that Fedora ships as a package
  (`github.com/xsuchy/distribution-gpg-keys`, commit
  3508596106f4cab6b00c9183eb1772fd50329604), which has the same developer's
  key too.

The last is the only one that people outside the Qubes project maintain
(the key servers pass on what anybody uploads), and one machine's view of
the network is one view. Whoever builds this should compare the fingerprint
with a source of their own. Every qube of an installed Qubes OS except dom0
has the key as `/usr/share/qubes/qubes-master-key.asc` (says "Verifying
signatures"; not looked at here).

What the signatures were found to be: the three release4.3 repositories have
a release tag on the pinned commit, and the commit is signed by the same key
as well. `qubes-gui-agent-linux` and `qubes-gui-common` are taken from `main`,
where the maintainer signs a tag `mm_<commit>` for each state he pushes. The
pinned commit of `qubes-gui-common` itself carries a contributor's signature
(`1167 A6C4 E29A C50A 0158 1561 1B7C B2BB 430D 19F1`, not a key of the
security pack); what counts here is the maintainer's tag on it. So each of the
five has a signed tag of a Qubes developer, and none is pinned by its hash alone.

This says who released the source, not that it is free of faults, and it is
as strong as git's object names, which are SHA-1 (git refuses the known
collision attacks).

#### Building other commits

1. Update the clones and check out in each what is to be built.
2. `./sources.sh current > my-sources.txt` prints a pin file for what is
   checked out. It checks nothing. Review it: for each source the last
   column is `tag:<name>` (a tag on the commit), or `commit` if the clone
   has none, which means the commit itself must be signed. For a commit
   nobody has signed, one of your own for instance, write `unsigned` there.
3. `QTB_QUBES_PINS=$PWD/my-sources.txt ./sources.sh check`, then `build.sh`
   with the same variable (the `build.sh` at the top of the repository passes
   it on). To keep the choice, replace `sources.txt` with the file.

An `unsigned` source is built with a warning and is recorded in
`versions.txt` as `NOT VERIFIED`. The variable changes which commits are
wanted, not whose signature counts: that is `DEVELOPER_KEYS` in `sources.sh`.

### Results of the build

| Path | Content |
|---|---|
| `$QTB_BUILD/stage/20-agents/` | the files above at their final paths |
| `$QTB_BUILD/stage/20-agents.perms` | empty: every staged file is root:root with its own mode |
| `$QTB_BUILD/stage/20-agents.pkgs` | Debian trixie packages needed at run time, one per line (50) |
| `$QTB_BUILD/stage/20-agents.files` | the exact Debian files needed (383 paths, 18.2 MB): Xorg, setxkbmap, every library the staged programs and those two load, the xkb data |
| `$QTB_BUILD/agents/runtime-root/` | a self-sufficient root (25 MB) made of the stage, those Debian files, busybox and the test programs; only the tests use it |
| `$QTB_BUILD/agents/{stage-files,stage-sha256,stage-pkgs-versions,chroot-packages}.txt` | records of what was built from what |

All C code of this component is compiled with `-Wall -Wextra -Werror -O2`
and Debian's `hardening=+all` flags. The three programs on the start path
that need no library (`qubes-run-xorg`, the `xkbcomp` wrapper,
`on-x-ready`) are static PIE programs linked against musl; the upstream
programs keep their own warning flags plus the same hardening flags.

## Decisions

### Xen libraries: Debian trixie's (Xen 4.20 userland)

The Qubes R4.3 package repository for Debian 13 (`r4.3/vm`, suite `trixie`)
ships no Xen libraries; its `libvchan-xen1 4.2.8-1+deb13u1` depends on
Debian's `libxenmisc4.20` and `libxenstore4`. Building against Debian's
libxen 4.20.4 therefore gives the same library set as a stock Qubes Debian
13 template, and nothing has to be built from Xen sources. It also runs
under an older hypervisor because a guest only uses stable interfaces here:
grant and event channel devices, xenstore through `/dev/xen/xenbus`. The
one version-bound `libxenctrl` call in libvchan (`xc_domain_getinfo_single`,
a domctl) is refused in an unprivileged domain whatever the version, and
libvchan then falls back to `xc_evtchn_status`, as its source says. Shown
on the bench: Xen 4.17 hypervisor and dom0 tools, 4.20 libraries in the
guest, all checks pass.

`libgcc_s.so.1` is needed although no program lists it: glibc loads it for
`pthread_cancel()`, which libxenstore uses. Without it qubesdb-daemon and
every qrexec connection abort ("libgcc_s.so.1 must be installed for
pthread_cancel to work"; seen on the bench). It is in `20-agents.files` and
`.pkgs`; a check of DT_NEEDED entries alone cannot find it.

### qrexec without PAM: one patch

`patches/qrexec-agent-nopam-setuid.patch` (its header has the details).
Upstream's build without PAM runs every service as root, whatever user dom0
asked for, and needs `/bin/su` for plain commands. The patch makes that
branch look the user up, set groups, gid and uid, and execute services
directly with `execve()` instead of through `/bin/sh -lc`. Consequences:

* a file in `/etc/qubes-rpc/` must be executable by itself (ELF, or a
  script whose interpreter exists);
* services called by dom0 without a user run as `user` (uid 1000, no
  supplementary groups); `root` calls run as root;
* plain commands (`qvm-run`, used by the bench only) run through the
  user's shell from `/etc/passwd`;
* a call for a user that `/etc/passwd` does not have is refused (exit
  status 125; bench check), never run under another identity;
* the supplementary groups of a call are what `/etc/group` lists for that
  user (`initgroups()`), unlike the identities of Xorg and qtb-socks, which
  are set by number. For `user` the image must list none: a `user` entry in
  group `qubes` there would hand every default-user service the qrexec and
  qubesdb sockets and the Xen devices. Stage `10-base` lists none (read,
  not enforced by a test of this component).

### GUI agent: strings an X client chooses

`patches/gui-agent-client-strings.patch` (its header has the details; written
so that it can be sent upstream, not submitted). The agent is root and
names X atoms in its messages. An atom is up to 64 KiB of text chosen by any
X client, `XGetAtomName()` returns a copy that has to be freed, and no message
freed it. Two of the messages came at the default log level, for events every
client can send as fast as it likes: "Not supported selection_req target" and
"toggle window ... not supported". The patch prints these two only with `-v`,
frees the names everywhere, and frees four results of `XGetWindowProperty()`
or `XGetWMName()` that were forgotten when the property was empty or of
another type (`_NET_WM_NAME`, `WM_NAME`, `_XEMBED_INFO`, the size query of a
selection). What the agent sends to the GUI daemon and to clients is the
same. Before and after: "Bench with a GUI daemon" below.

Read in the same file and left alone, because it is not about that:

* messages with fixed text remain at the default level where a client can
  cause them ("ERROR reading WM_PROTOCOLS", "unhandled tray opcode",
  "invalid window state command"). They are short; the log has a bound;
* the `_XEMBED_INFO` branch of `process_xevent_property()` tests `if (ret &&
  ...)` where success is 0, so a changed `_XEMBED_INFO` has no effect;
* `handle_window_flags()` collects atoms in an array of 12 entries. Whether
  a client can make it write more was not tried.

### Who may use qrexec and qubesdb from inside the guest

The agent creates its socket for `qrexec-client-vm`
(`/run/qubes/qrexec-agent`) with umask 0 and has no option for its mode,
only for its path. No patch is needed all the same: the directory decides.
The init has to create `/run/qubes` as root:qubes (gid 98) mode 0750 before
it starts the agents (qtb-init does). Then root and processes with group
qubes (qtb-socks and the `qrexec-client-vm` it runs) reach the sockets,
`user` and the X server do not. The same directory holds the qubesdb
sockets, so `user` cannot read qubesdb either; that is what the snapshot
`/run/qtb/qdb` is for. All of this is checked on the bench.

The fork server is not built; `qrexec-agent --no-fork-server` skips the
connection attempt the agent otherwise makes (and sees fail) per call.
The option exists in release4.3 (agent 4.3.15, `agent/qrexec-agent.c`).

### Who needs which Xen device

The kernel runs with `xen_privcmd.unrestricted`: whoever can open
`/dev/xen/privcmd` can make every hypercall the domain may make. What the
two unprivileged identities of the image need was read from the sources
and then traced on the Xen bench (`tests/bench-test.sh --strace`, strace
of every `open`/`openat` from the start of the process):

| Process | Identity | Opens in `/dev/xen` | Why |
|---|---|---|---|
| Xorg with `dummyqbs` and the `qubes` input driver | 990:990, no groups | `gntalloc`, once | the video driver shares window contents (`xengntshr_*`); the input driver talks to qubes-gui over a unix socket only |
| `qrexec-client-vm` calling a service | 991:991, groups 98 and 990 | `gntalloc` (1), `evtchn` (1), `xenbus` (3), `privcmd` (4), `hypercall` (2) | it is the vchan *server* of the call's data channel (`libxenvchan_server_init`: grant allocator, event channel, xenstore); the Qubes wrapper `libvchan_server_init` also calls `xc_interface_open` (privcmd, hypercall buffers) to ask Xen whether the peer domain is alive |

Neither asks for `gntdev` (mapping pages another domain granted): in this
image only vchan clients do, and those are root's (qrexec-agent for calls
from dom0, qubes-gui, qubesdb-daemon). Hence the layout qtb-init sets and
`tests/bench-init` copies:

* `gntalloc` root:qtbx 0660: the X server's own group, which qtb-init also
  gives to qtb-socks;
* `evtchn`, `xenbus`, `privcmd`, `hypercall` root:qubes 0660: qtb-socks;
* `gntdev` and anything else root 0600.

Xorg therefore runs without any supplementary group: no hypercalls, no
event channels, no xenstore, no `/run/qubes`. The bench checks each
identity against the real nodes (which it can open, and that a qrexec call
works with groups 98,990, fails without 990, and is impossible for the X
server's identity and for `user`). What could not be reduced: privcmd for
qtbnet, without patching the Qubes vchan library.

### The X server: what it needs

Xorg 21.1.16 with this configuration loads exactly two module files, the
two Qubes drivers (`fb` and `ramdac` are part of the server binary). Not
needed and not in the file list:

* `glamoregl` (and with it libepoxy, libgbm, libEGL): the video driver
  refers to glamor only for GPU pass-through. The driver is built without
  immediate binding so that it loads without the module; the variant with
  immediate binding fails with an undefined symbol (native test E1). The
  driver's attempt to open `/dev/dri/renderD128` fails and is logged as
  `(EE) ... Open render /dev/dri/renderD128 fail`: expected, the kernel has
  no DRM.
* font files: the font path is `built-ins` only and the compiled-in default
  directories are switched off (`UseDefaultFontPath false`).
* `/usr/lib/xorg/protocol.txt` (one warning in the log, names of requests
  in error messages only).
* xkb data for the default layout: with the prebuilt keymap the server
  opens a single file below `/usr/share/X11/xkb`, `rules/evdev`. The rest
  of xkb-data (without its XML descriptions) is listed because any other
  layout needs it.

GLX follows the image. If `/usr/lib/xorg/modules/extensions/libglx.so`
exists, the server loads it as it does by default and renders in software
(needs Mesa's `swrast_dri.so`, libgallium, LLVM: 214 MB of files in the
test); if not, `qubes-run-xorg` disables the module so that the server does
not log a missing module as an error. `20-agents.files` does not list the
GLX module, and the image has none: the browser renders WebGL inside its own
processes, through EGL and llvmpipe, and does not need the server's GLX. This
was measured with the browser itself: a page reads the same 587 values from it
as from a stock browser on a server with GLX, but for the time of day
(`guest/rootfs/README.md`, "What a page can observe"). The variant with the module is only tested
(`native-test.sh --glx`).

Files a server start opens (35, all libraries except the two drivers,
`rules/evdev` and the prebuilt keymap) are listed by the native test in
`$QTB_BUILD/agents/test-native/files-opened-at-start.txt`.

Things that must not be "optimised":

* `AutoAddDevices false` makes the server demand `kbd` and `mouse` drivers
  and changes its default keyboard rules from `evdev` to `base`.
* Without `-noreset` the server resets itself when its last client
  disconnects, which re-initialises the input devices; the agent accepts
  the input driver's connection only once. A client that merely probes the
  display before qubes-gui has connected would trigger that (the native
  test hung this way, with the stand-in agent, before the option was
  added).

The server cannot be told not to look for a D-Bus system bus. It retries
every 10 s and logs one `(EE) dbus-core: error connecting to system bus`
line each time (186 bytes; about 1.6 MB a day in `/run/qtb/xorg/Xorg.0.log`
on tmpfs if the VM runs that long).

### qubes-run-xorg

Replaces the stock shell script (which sources an init library, calls
qubesdb-read three times and runs sed, loginctl, a PAM helper, a login
shell, xinit and Xsession). It

1. takes `W` and `H` from the environment (both valid, 320x200 to
   8192x8192, or else 1920x1080) and `GUI_DOMID` (set by qubes-gui);
2. writes `/run/qtb/xorg.conf` with the stock arithmetic: mode
   `QB<W>x<H>`, 3 pixels of blanking, clock `50*(W+3)/1000` MHz capped at
   300, sync ranges that fit only this mode, video memory for the screen
   plus one 1920x1080 screen. The qubesdb keys `/qubes-gui-videoram-min`
   and `-overhead` are not read; the driver enlarges its buffer on a later
   resize (bench: 1600x900 start, then 2944x1200);
3. waits until qubes-gui listens on `/run/xf86-qubes-socket` (below), then
   makes the socket qtbx's, mode 0600; if nobody listens after 5 s it
   exits with status 1 and starts no server;
4. creates `/tmp/.X11-unix` (root, 1777) and `/run/qtb/xorg` (qtbx, 0750);
5. drops all supplementary groups, sets gid and uid to qtbx (990), sets
   no-new-privs, and executes
   `/usr/lib/xorg/Xorg :0 -nolisten tcp -noreset -config /run/qtb/xorg.conf -logfile /run/qtb/xorg/Xorg.0.log`.

No VT is involved (the video driver declares `HW_SKIP_CONSOLE`, so the
server never opens a console device), no TCP listener exists, local clients
of any uid may connect (no authorisation file, local connections only).
It prints two lines in the project's log format to `/dev/console`:
`run-xorg start w= h= gui_domid=` and
`run-xorg exec input_socket_wait_us=`; a start that is given up is
`run-xorg fatal msg="..." errno=`. `qubes-run-xorg --dump-config`
prints the configuration and does nothing else.

### The input driver's one-second sleep

qubes-gui starts `qubes-run-xorg` first and creates and listens on the
input socket afterwards. The input driver connects when the server
initialises its devices; if that fails it logs "cannot open device;
sleeping..." and sleeps a full second. The stock start puts a shell, a
login shell and xinit between the two; a direct exec of Xorg reaches its
input devices about 10 ms after the fork on a fast machine, and nothing
guarantees that the agent has got to `listen()` by then when the machine
is busy. Prevention without touching the agent: `qubes-run-xorg` polls
`/proc/net/unix` every 0.5 ms until the socket is in the listening state.
Native test: with the agent's socket delayed by 300 ms the wait is 300 ms
and the driver never sleeps; with the wait bypassed the driver sleeps and
connects after 1000 ms or more. In normal runs the socket was listening
0.1 ms (native, stand-in agent) and 16 to 39 ms (bench, real agent,
emulated; 170 ms in one run) after `qubes-run-xorg` started, long before
Xorg needs it; the sleep was never observed with the real agent, the wait
is a guard.

The wait ends after 5 s, and then no server is started: `qubes-run-xorg`
logs `run-xorg fatal msg="nobody listens on /var/run/xf86-qubes-socket
after 5000 ms" errno=110` and exits 1, the agent sees its X server process
end and exits, and qtb-init powers the qube off with the agent's last
lines in its log. Starting the server instead, as an earlier version did,
cannot work since the server left group qubes: the socket the agent
creates later is root:qubes 0770, only this program hands it to qtbx, and
the input driver would retry once a second for good (native test E2b,
which failed that way before the change: the driver had slept 6 times and
the server was still waiting 10 s after the start). A 5 s gap between the
agent's fork and its `listen()` was never seen; if it happens the qube is
lost either way, now at once and with the reason on the console.

### Keymap: prebuilt, with a wrapper

At every start Xorg runs `/bin/sh -c '"/usr/bin/xkbcomp" -w 1
"-R/usr/share/X11/xkb" -xkm "-" -em1 ... "/tmp/server-0.xkm"'` once and
feeds it a keymap description on stdin. Measured natively: 9 to 14 ms per
call for the real compiler, of a server start of about 22 ms.

`/usr/bin/xkbcomp` in the stage is therefore a small static program: if
the call has exactly the server's shape and stdin is byte for byte the
description of the default keymap (`evdev`, `pc105`, `us`), it writes the
keymap compiled at build time; in every other case it executes the real
compiler (`/usr/lib/qtb/xkbcomp.real`, a copy of Debian's program) with
the same arguments and input. xkbcomp writes padding bytes it never
initialised (136 of the 12052 bytes varied), whose content depends on the
address of its stack and on the length of its arguments and environment: 30
plain runs gave four different files, 12, 10, 4 and 4 times. The build therefore compiles the default keymap
with a fixed command line, an empty environment and without address
randomisation (`setarch -R`), twice, and compares the files as well as the
decompiled text. Where randomisation cannot be switched off it says so and
the file varies as before; a build machine with another kernel may give
other padding too. The
stage deliberately replaces the `/usr/bin/xkbcomp` of Debian's
x11-xkb-utils: stage 20 has to be merged after the base.

Xorg still starts `/bin/sh` for this (`popen`), so `/bin/sh` must exist; the
image's busybox sh is enough.

### Monitor layout and keyboard layout

`qubes.SetMonitorLayout` is a C port of the stock Python service (libXrandr
and libxcvt): lines `W H X Y [W_MM H_MM]` on stdin, one `DUMMY<n>` output
per line, modes named `QB<W>x<H>` with CVT timings (the width is forced
back to the requested value when CVT rounds it to a multiple of 8),
physical size as output properties, unused outputs off, screen size set to
the bounding box, all inside one server grab. Bad input is refused with
exit status 1 before anything is changed.

`/usr/lib/qtb/on-x-ready` (run by qtb-session once it has its X
connection) and `/usr/lib/qtb/on-activated` (run by qtb-init when a GUI
daemon has connected, after it brought `keyboard-layout` in `/run/qtb/qdb`
up to date) are one program. It reads `keyboard-layout` from the snapshot
(accepted spellings: with or without leading `/`, with or without spaces
around `=`), in dom0's `layout+variant+options` format, and makes the
server's layout that one:

* What the server has is recorded in `/run/qtb/session/keymap` (one line
  `layout|variant|options`, written by the hook after a successful change;
  no file means the layout the server starts with, `us`). If the snapshot
  asks for what is recorded, the program exits 0 after reading two small
  files: no X connection, no child process. That is the case at both
  moments for a disposable used under the layout it was preloaded under,
  and for `us` nothing is ever run or written.
* Otherwise it runs `/usr/bin/setxkbmap -display :0 -layout L,us -variant
  V, -option '' [-option O]` and waits for it. Layouts other than `us` and
  `si` get `us` as second group, as in the stock `qubes-keymap.sh`. Unlike
  the stock script it always passes variant and options (an empty
  `-option` clears the old ones), so that going from `de+nodeadkeys` back
  to `us` really gives `us`. The record is written only when setxkbmap
  returned 0; exit status 1 otherwise.
* The two hooks can overlap (a GUI daemon that connects while the session
  starts): the record file is locked (`flock`) for the whole run, the
  second one waits and then finds the work done.
* Values with characters outside `[A-Za-z0-9_:,.()-]`, a field starting
  with `-`, or longer than 255 bytes are refused (exit 1).

The server compiles a new keymap with the real compiler. `on-x-ready -n`
prints `unchanged` or the command it would run, `-n VALUE` the command for
a value. Not followed: a layout change in dom0 while the GUI daemon stays
connected (the stock script keeps a qubesdb watch for that).

## What the init has to provide

* `/etc/passwd` and `/etc/group` with qtbx (990:990), group qubes (98),
  user (1000:1000); the GUI agent looks group `qubes` up by name. Nothing
  here reads group *members* from `/etc/group` (qtb-init and
  `qubes-run-xorg` set groups by number); a file that matches what they
  set has `qubes:x:98:qtbnet` and `qtbx:x:990:qtbnet`, as `tests/group`.
* `/run/qubes` root:qubes 0750; the Xen devices as in "Who needs which
  Xen device"; `/run/qtb`; a writable `/tmp`; `/var/run` -> `/run`
  (`/var/log/qubes` -> `/run/qubes` comes with this stage, qubesdb-daemon
  writes its log there).
* `qrexec-agent --no-fork-server` and `qubesdb-daemon 0` as root;
  `qubes-gui -d <xid>` as root with `W`, `H` and `DISPLAY=:0` in its
  environment.
* `/usr/lib/qtb/on-x-ready` and `/usr/lib/qtb/on-activated` as `user` with
  `DISPLAY=:0`, the first once the server answers; `/run/qtb/qdb` readable
  by `user`; `/run/qtb/session` writable by `user` (without it the hooks
  still work but cannot record, and treat the server as freshly started).
* "The X socket exists" is earlier than "the server answers": the socket
  appears before input devices and keymap are set up.

## Tests

### Sources (`tests/sources-test.sh`)

`sources.sh` against clones made for the test, below
`$QTB_BUILD/agents/sources-test`; no root, about 20 s. 36 checks: the pins as
they are are accepted, all five by a signed tag, and what is exported is what
the commit has. Refused, each for its own reason: a clone at another commit
or missing; a file exchanged inside a clone that still claims the right
commit; a tag without a signature, signed by a stranger, changed after it was
signed, with a good signature but another name, or on another commit; a
commit signed by somebody who is not a Qubes developer; a malformed or empty
pin file; a developer's key exchanged, with a second key in its file,
without the master key's certification, or with one that was withdrawn; a tag
signed by a developer's key that is revoked; a tag signed by the master key,
which is there to certify and not to sign sources. (A tag by an expired key was
refused, too, when tried by hand.) Uncommitted changes in a clone stay
out. The way to build other commits works, with a warning for an unsigned
one. A tag the clone does not have is fetched from github.com (the one check
that needs the network; `--offline` leaves it and its message out). With any
one of the seven checks in `sources.sh` taken out, at least one of these
fails.

### Native (`tests/native-test.sh`)

Runs `tests/native-inner.sh` inside the runtime root, in private mount,
network and pid namespaces, through an overlay whose upper layer is memory.
No Xen: `tests/fake-gnttab.c` replaces the grant library and
`tests/fake-agent.c` stands in for qubes-gui (it starts `qubes-run-xorg`
and owns the input socket exactly as the agent does). 141 checks:

* A: configuration against the stock script's arithmetic for ten sizes,
  defaults for missing or bad `W`/`H`, GLX rule;
* B: the keyboard hooks without a server: the command for several qubesdb
  values, refused values, the four spellings of the snapshot line, and,
  under strace against a display that does not exist, what a run costs:
  with no snapshot, the default layout, or a layout equal to the record
  the hook executes nothing, connects to nothing and forks nothing (so an
  unchanged layout at activation is two file reads); a changed layout runs
  exactly `setxkbmap` with the expected arguments, and a failed change is
  not recorded; damaged and empty records; no state directory;
* C: the keymap wrapper (hit, miss, symlink at the output path,
  pass-through of other calls, oversized input);
* D: Xorg under `qubes-run-xorg`: uid, gid, no supplementary group, no-new-privs, direct
  child of the agent, screen size, a window mapped by uid 1000 and by uid
  991, default keymap, no TCP listener, permissions, log free of
  unexpected errors, no sleep in the input driver;
* D2: `qubes.SetMonitorLayout` (smaller, larger with physical size, two
  monitors, back to one, a width that is no multiple of 8, bad input);
* D3: the hooks against the server: `us` leaves keymap and record alone;
  `de+nodeadkeys+` at x-ready is applied and recorded; activation with the
  same layout runs nothing; activation with `us` restores layout and
  variant; an option (`compose:ralt`) is set and cleared again by `fr`;
  both hooks started at once run `setxkbmap` once;
* E: variants (driver with immediate binding, start without the socket
  wait, an agent that listens only after 5.5 s, number of xkbcomp runs per
  start, files opened, smallest and a large size, D-Bus retry lines, a log
  directory that is full before the server starts);
* F, G: timings.

`tests/native-test.sh --glx` runs the same with the GLX module and Mesa's
software renderer copied from the build chroot into the overlay.

### Xen bench (`tests/bench-test.sh`)

Builds an erofs image from the runtime root (init: `tests/bench-init`, a
shell script that follows qtb-init's order), boots it with the production
kernel as a PVH guest on the Xen-in-QEMU bench (`test/xen-harness`, Xen
4.17) under the bench lock, and runs `tests/bench-dom0.sh` in dom0. 65
checks (two more with `--strace`): commands and services from dom0 as root and
as `user` (uid 1000, no supplementary group, service executed without a
shell), a service call for a user the guest does not have (exit status
125, service not executed), what a command run as `user` inherits (no Xen
device, no qrexec socket), qubesdb read, the snapshot, a call from the
guest to dom0 as root;
the Xen devices (which nodes exist; which of them the browser user, the X
server's identity and qtb-socks's identity can open read-write; a qrexec
call under qtb-socks's identity works and, traced, opens grant allocator,
event channel, xenstore, privcmd and hypercall but not gntdev, with no
open refused; the same call fails without group qtbx, and under the X
server's identity, and as `user`, with nothing reaching dom0); `user`
refused by qubesdb; agent status `started`, Xorg as qtbx without
supplementary group, as direct child of qubes-gui, holding no Xen device
open but the grant allocator; the requested screen size seen by uid 1000,
a window mapped by uid 1000 and its pixmap shared through
`/dev/xen/gntalloc`, no sleep in the input driver, no unexpected errors in
the Xorg log, that log on a tmpfs of its own, no TCP listener, the keyboard layout from qubesdb; activation
(dom0 leaves the layout: the hook runs nothing; dom0 writes `fr++` to
qubesdb: the guest reads it, the hook runs `setxkbmap`, the server has the
layout, the record is written, on a tmpfs mounted over `/run/qtb/session`
with qtb-init's options; the same again: nothing; back to `us++`);
`qubes.SetMonitorLayout` through qrexec (one monitor, two monitors with
physical size, bad input, back). With `--strace` qubes-gui and the server
it starts run under strace from their first instruction, and the two extra
checks are that Xorg and its threads open `/dev/xen/gntalloc` and no
other Xen device, and that the trace covers the server's start.

    tests/bench-test.sh --tag de --layout 'de+nodeadkeys+' --screen 1366x768
    tests/bench-test.sh --tag us                  # default layout, timing
    tests/bench-test.sh --tag real --real-xkbcomp # same with the real compiler
    tests/bench-test.sh --tag strace --strace     # which devices Xorg opens

The identities are set by number with `tests/runas.c` (uid, gid, groups),
as qtb-init and `qubes-run-xorg` set them; nothing in these checks depends
on `/etc/group`. The activation steps are done by the test the way
qtb-init does them (`qubesdb-read /keyboard-layout`, snapshot, hook as
`user`); qtb-init's own code for it is tested in `guest/init`.

Results are in `$QTB_BUILD/agents/test-bench/<tag>/` (`summary.txt`,
`checks.txt`, guest logs, the harness output in `run/`).

### Bench with a GUI daemon (`tests/guid-test.sh`)

The agent handles X events only once a GUI daemon is connected. This test
boots the same runtime root on the same bench, starts the release4.3
`qubes-guid` (4.3.21, built by `test/e2e`) in dom0 and then runs
`tests/guid-dom0.sh`:

* `tests/xflood.c`, an X client of uid 1000, repeats each of the six events
  the patch is about, 300 times with an atom name of 60000 bytes or 10000
  times for the leaks of a few bytes, and synchronises with the agent as it
  goes, so that all of them were handled when it ends. The agent's log may
  grow by at most 200 bytes and its resident memory by at most 128 kB;
* Xorg is killed (SIGKILL) while the daemon is connected: the agent must end;
* the daemon is stopped, a second agent started, and its Xorg killed while
  it waits for a daemon. What the agent does then is reported, not judged.

`--agent FILE` runs it with another build of `qubes-gui`. Results are in
`$QTB_BUILD/agents/test-guid/<tag>/`.

## Measurements

Every figure below was measured on the shared build machine (4 cores,
"Intel Xeon @ 2.10GHz", load average 3 to 5 from other work while
measuring). None is from Qubes OS or from hardware virtualisation.

### Native (no Xen, no emulation)

Conditions: `tests/native-test.sh`, chroot into the runtime root, grant
library and GUI agent replaced by stand-ins, 1920x1080, files in the page
cache. "Server start" is from the first line of `qubes-run-xorg` to the
moment a client of uid 1000 that was already waiting gets its connection
answered, so it includes the keymap.

| What | Value |
|---|---|
| keymap compiler, one call as the server makes it (`/bin/sh -c`, mean of 100, six series) | real xkbcomp 9.2 to 14.1 ms; wrapper with prebuilt keymap 0.9 to 1.7 ms |
| server start, prebuilt keymap (two series of 25) | median 12.4 and 12.6 ms (min 10.1, max 24.2) |
| server start, real xkbcomp (two series of 25) | median 21.8 and 22.8 ms (min 19.0, max 36.7) |
| of which `qubes-run-xorg` before the exec | 0.09 to 0.16 ms (median per series) |
| server start with GLX and Mesa llvmpipe, prebuilt keymap (two series of 25, `--glx`) | median 12.9 and 15.0 ms (min 11.2, max 33.1) |
| Xorg resident memory after start, no windows | 19.6 to 19.8 MB; with GLX 21.5 to 21.6 MB |
| dynamic loader's own figure for start-up (`LD_DEBUG=statistics`) | Xorg 0.43 to 0.59 M cycles (2982 relocations), qubes-gui 0.33 to 0.52 M (1650), qrexec-agent 0.15 to 0.24 M (769): 0.3 ms or less each at 2.1 GHz |
| D-Bus retry lines in the Xorg log | 4 in 21 s, 186 bytes each |

Re-run with the current build (two series of 15 each, load average 2.6
to 3.7): server start with the prebuilt keymap median 11.3 and 12.8 ms
(min 10.1, max 19.5), with the real xkbcomp 21.7 and 20.5 ms (min 18.6,
max 43.5), with GLX and the prebuilt keymap 14.6 ms (one series; min 13.0,
max 19.0); keymap compiler call 9.9 and 10.2 ms real, 1.1 and 1.2 ms
wrapper.

The prebuilt keymap saves about 9 to 10 ms of a 22 ms server start. That
is why the wrapper is shipped instead of plain xkbcomp. Loading GLX costs
little here (0 to 3 ms, 1.8 MB); the series overlap.

### Xen bench (emulated)

Conditions: `tests/bench-test.sh`; Xen 4.17 inside QEMU 8.2.2 with TCG (no
hardware virtualisation, shadow paging), dom0 with 1 vCPU, the guest a PVH
domain with 2 vCPUs and 400 MB, production kernel
(`$QTB_BUILD/../kernel/out/vmlinux.pvh`, 6.18.71), root file system an
uncompressed 24 MB erofs image of the runtime root, init = the shell script
`tests/bench-init` (not qtb-init), screen 1600x900 unless noted. Times are
differences of the guest's CLOCK_MONOTONIC between log lines. Compared
with the native figures above the same steps take 40 to 170 times longer
here (keymap compiler call: 10 ms against 420 ms; server start: 12.5 ms
against 2.2 s), unevenly, and runs differ by up to a factor of two. The
two tables below are from eight runs (one boot each) of the build before
the hooks and the device layout were changed; each passed the 34 checks
the test had then. The runs of the current build follow them.

Runs with the prebuilt keymap (ms):

| Run | us1 | us2 | us3 | de | de-final | median |
|---|---|---|---|---|---|---|
| init start -> qrexec-agent started | 361 | 363 | 338 | 534 | 480 | 363 |
| init start -> qubesdb synchronised | 854 | 828 | 928 | 1233 | 1210 | 928 |
| init start -> qubes-gui executed | 1171 | 1135 | 1249 | 1668 | 1591 | 1249 |
| **init start -> X socket exists** | 2485 | 3050 | 3064 | 3176 | 3210 | 3064 |
| init start -> server answers a client | 3638 | 4053 | 4310 | 4339 | 4372 | 4310 |
| init start -> gui-agent status "started" | 3822 | 4115 | 4421 | 4417 | 4483 | 4417 |
| qubes-gui executed -> qubes-run-xorg starts | 592 | 668 | 617 | 475 | 793 | 617 |
| qubes-run-xorg (config, socket wait, privilege drop) | 72 | 54 | 27 | 19 | 22 | 27 |
| of which waiting for the input socket | 39 | 37 | 17 | 16 | 17 | 17 |
| Xorg executed -> X socket exists | 650 | 1193 | 1171 | 1014 | 804 | 1014 |
| Xorg executed -> server answers a client | 1803 | 2196 | 2418 | 2176 | 1967 | 2176 |
| server answers -> status "started" | 184 | 62 | 111 | 78 | 111 | 111 |

`de` and `de-final` have `/keyboard-layout` = `de+nodeadkeys+` (the hook
then runs setxkbmap after the server is up; not part of the rows above)
and `de-final` a 1366x768 screen. `us1` and `de` ran the build before the
last change to `qubes-run-xorg` (the GLX rule), the others the final one.

Runs with the real xkbcomp in place of the wrapper (`--real-xkbcomp`, ms):

| Run | real1 | real2 | real3 | median |
|---|---|---|---|---|
| init start -> X socket exists | 5386 | 3524 | 3407 | 3524 |
| init start -> server answers a client | 7076 | 5124 | 4971 | 5124 |
| Xorg executed -> X socket exists | 839 | 1239 | 1013 | 1013 |
| Xorg executed -> server answers a client | 2529 | 2839 | 2576 | 2576 |

(`real1` lost 2.5 s before the agents were up: qubesdb synchronised only
3419 ms after init start. Nothing in the guest differs at that point; such
outliers are what the emulation produces.)

Keymap compiler alone, in the same guests after the tests, five calls each
through `/bin/sh -c` (ms per call): real xkbcomp 393 to 425 in seven runs
and 511 in one; wrapper 48, 57, 63, 66, 74.

Reading: from Xorg's exec to the X socket takes about 1.0 s emulated and
does not depend on the keymap (the socket is created before input devices
are set up); the keymap falls into the following 1.0 to 1.6 s, where the
wrapper saves about 0.35 s per start (difference of the medians 0.40 s,
per-call difference 0.36 s). The 0.6 s between the exec of qubes-gui and
the first line of `qubes-run-xorg` is two process starts (exec and dynamic
loading of qubes-gui, fork, exec of the static starter); natively the
dynamic loader reports 0.2 ms for qubes-gui, the whole step was not
measured natively.

Memory in the guest after the tests (one small window): Xorg 24.9 to
25.1 MB resident, qubes-gui 3.7 to 4.0 MB, qrexec-agent 2.7 to 2.8 MB.

Runs of the current build (Xorg without group qubes, the device layout
above, both hooks; kernel with `CONFIG_TMPFS_XATTR`, `vmlinux.pvh` sha256
ba2a5033...). Five runs, one boot each: `us-a`, `us-b` and `real-a` at
1600x900, `de-a` with `de+nodeadkeys+` at 1366x768 (60 checks passed each),
`strace-us` under strace (62 checks passed; its times mean nothing and are
left out). The build machine was busier than for the tables above (other
builds and benches; load average 2.6 to 4.5), and every step is slower by a
similar factor, including those this change did not touch (the keymap
compiler alone: 538 to 691 ms per call in three runs and 1238 in one,
against 393 to 425 and once 511 before), so
these figures do not show a cost of the change; they are listed so that
the numbers of this build exist (ms):

| Run | us-a | us-b | de-a | real-a (real xkbcomp) |
|---|---|---|---|---|
| init start -> qrexec-agent started | 691 | 694 | 1151 | 849 |
| init start -> qubesdb synchronised | 1543 | 1568 | 3475 | 1737 |
| init start -> qubes-gui executed | 2121 | 2422 | 4053 | 2228 |
| init start -> X socket exists | 4389 | 6330 | 7331 | 4719 |
| init start -> server answers a client | 5826 | 7889 | 9145 | 7134 |
| init start -> gui-agent status "started" | 5922 | 7973 | 9311 | 7276 |
| Xorg executed -> X socket exists | 1327 | 1573 | 2177 | 1503 |
| Xorg executed -> server answers a client | 2764 | 3132 | 3992 | 3918 |
| server answers -> status "started" | 97 | 84 | 166 | 142 |

"server answers -> status started" is the time a client that connects as
early as it can is ahead of the agent: 62 to 184 ms in the earlier runs,
84 to 166 ms here (emulated). qtb-session now waits for it.

Final sources, after the review changes (`qubes-run-xorg` gives up when
nobody listens on the input socket; the bench init mounts `/run/qtb/session`
and `/run/qtb/xorg` as qtb-init does; reproducible keymap; more checks), one
run each on an otherwise idle machine:

| Run | Result | Load average at the start |
|---|---|---|
| `native-test.sh` | 141 passed, 0 failed | 0.1 |
| `native-test.sh --glx` | 141 passed, 0 failed | 0.2 |
| `bench-test.sh`, 1600x900, `us++` | 65 passed, 0 failed | 1.3 |
| `bench-test.sh`, 1366x768, `de+nodeadkeys+` | 65 passed, 0 failed | 1.7 |
| `bench-test.sh --strace`, 1600x900, `us++` | 67 passed, 0 failed | 1.3 |

Guest times of the two bench runs without strace (ms, emulated, one boot
each, prebuilt keymap; `us` / `de`): init start -> qrexec-agent started 539 /
592, -> qubesdb synchronised 1152 / 1316, -> X socket exists 2643 / 3120, ->
server answers a client 3673 / 4258, -> status "started" 3740 / 4339; Xorg
executed -> server answers a client 1588 / 1899; keymap compiler alone, real
434 / 446 per call, wrapper 67 / 64. The steps before the X server took
longer than the medians of the first table, the server itself less; the
slower figures in between fit the machine's load at the time. The counts of
60 and 62 above are those of the runs they belong to.

With the patched GUI agent (the only staged file that changed; same size), one
run each on a machine with other work on it, `vmlinux.pvh` sha256 3b9d6bbe...:

| Run | Result | Load average at the start |
|---|---|---|
| `native-test.sh` | 141 passed, 0 failed | 1.9 |
| `native-test.sh --glx` | 141 passed, 0 failed | 2.5 |
| `bench-test.sh`, 1600x900, `us++` | 65 passed, 0 failed | 1.6 |
| `bench-test.sh`, 1366x768, `de+nodeadkeys+` | 65 passed, 0 failed | 1.9 |
| `bench-test.sh --strace`, 1600x900, `us++` | 67 passed, 0 failed | 1.8 |
| `guid-test.sh` | 27 passed, 0 failed | not recorded |

Server start in these runs (medians of 15, native): 12.0 ms with the prebuilt
keymap, 23.1 ms with the real xkbcomp; 13.2 and 21.6 ms with GLX. On the bench
(`us` / `de`, ms, emulated): init start -> X socket exists 3342 / 3264, ->
status "started" 4526 / 4474; Xorg executed -> server answers a client 2089 /
1980.

Last run of everything, after the sources were pinned and verified by
`sources.sh` (the stage is bit for bit the one before: 18 files, same
SHA-256), one run each, `vmlinux.pvh` sha256 7ba9e756..., on a machine with
much other work on it:

| Run | Result | Load average at the start |
|---|---|---|
| `sources-test.sh` | 36 passed, 0 failed (32 in that run; four checks were added since) | not recorded |
| `native-test.sh` | 141 passed, 0 failed | 5.3 shortly before |
| `native-test.sh --glx` | 141 passed, 0 failed | not recorded |
| `bench-test.sh`, 1600x900, `us++` | 65 passed, 0 failed | 3.7 |
| `bench-test.sh`, 1366x768, `de+nodeadkeys+` | 65 passed, 0 failed | 4.9 |
| `bench-test.sh --strace`, 1600x900, `us++` | 67 passed, 0 failed | 4.5 |
| `guid-test.sh` | 27 passed, 0 failed | 5.4 |

The times of these runs say nothing about the agents, whose files are the
same: status "started" came 17.8 s (`us`) and 6.3 s (`de`) after init start
on the bench, and natively the server start took 14.2 ms (median of 15) with
the prebuilt keymap and 23.8 ms with the real xkbcomp.

What the device experiment showed on the bench, in all five runs: the
identity 990:990 without groups can open `gntalloc` and nothing else; Xorg
starts, serves clients, and the grant mappings in its address space go
from 1 to 2 when a client maps a window; under strace from its first
instruction (run `strace-us`, Xorg pid and its one thread) the only node
of `/dev/xen` it opens is `gntalloc`, once, and no open is refused; qubes-gui
(root) opens `gntalloc`, `evtchn`, `xenbus`, `privcmd`, `hypercall`;
`qrexec-client-vm dom0 test.Echo` as 991:991 with groups 98,990 works and
opens `gntalloc` x1, `evtchn` x1, `xenbus` x3, `privcmd` x4, `hypercall`
x2; with group 98 alone it fails and nothing reaches dom0; uid 1000 opens
no node.

### GUI agent, floods from an X client

`tests/guid-test.sh` on the Xen bench, a real `qubes-guid` connected, agent at
its default log level, one run each; the column "unpatched" is the same source
and compiler without the patch (sha256 d000d851...), run with `--agent`.
Growth of the agent's log and resident memory:

| Events | Unpatched | Patched |
|---|---|---|
| 300 `SelectionRequest`, atom name of 60000 bytes | log +18.01 MB, memory +17584 kB | 0, 0 |
| 300 `_NET_WM_STATE` toggles, same name | +18.03 MB, +17580 kB | 0, 0 |
| 10000 `_NET_WM_NAME` of another type | 0, +316 kB | 0, 0 |
| 10000 empty `WM_NAME` | 0, +312 kB | 0, 0 |
| 10000 empty `_XEMBED_INFO` | 0, +312 kB | 0, 0 |
| 10000 `SelectionNotify` (size query) | 0, +316 kB | 0, 0 |
| checks | 19 passed, 8 failed | 27 passed, 0 failed |

In the patched run the log stayed at 914 bytes and the memory at 3884 kB from
the first flood to the last.
The client of an earlier review, which first showed the problem (300 events
to each window on the root window, same name; the guest and dom0 script of
that review, agent replaced): log 2124 bytes and 4260 kB before and after with
the patched agent; with the agent of that review 2124 bytes to 18.0 MB, and
4428 to 22116 kB then and up to 21932 kB when repeated.
Xorg killed while the daemon is connected: both agents end. Killed while the
agent waits for a daemon: both are still there 20 s later.

### Keyboard hook

The hook at activation with an unchanged layout, natively: 0.22 to 0.24 ms
per run from a shell loop of 1000, fork and exec included (three series,
load average 3.7; `/bin/true` in the same loop: 1.0 ms). It was not timed
on the bench.

## Versions

Built from (branch, version file, commit, signed tag that was verified):

    qubes-core-vchan-xen     release4.3  4.2.8   a1337c282ffefcfc13a570683c57bc04813038db  v4.2.8
    qubes-core-qubesdb       release4.3  4.3.4   ec6e82998c4a86d99ad7bd0ba1173a75c0029ba9  v4.3.4
    qubes-core-qrexec        release4.3  4.3.15  205db68abd6d89dff1bc03bce8ce0c88749b7248  v4.3.15
    qubes-gui-agent-linux    main        4.4.2   da90c4ff73e9db5f6a25971af29737cce039d149  mm_da90c4ff
    qubes-gui-common         main        4.4.0   f8237f662f1b8dd66388bad6616b5764be705a14  mm_f8237f66

These are the pins of `sources.txt`; see "Sources and signatures".

Local patches: `patches/qrexec-agent-nopam-setuid.patch` (qubes-core-qrexec),
`patches/gui-agent-client-strings.patch` (qubes-gui-agent-linux).

Build chroot: Debian 13.8 (trixie, with trixie-security and
trixie-updates), 291 packages, made by debootstrap 1.0.134ubuntu2 with
debian-archive-keyring 2023.4ubuntu1 (Release signature valid, key
4CB50190207B4758A3F73A796ED0E7B82643E131). Versions that matter:

    gcc-14 14.2.0-19            binutils 2.44-3          musl 1.2.5-3.1~deb13u1
    libc6 2.41-12+deb13u6       libgcc-s1 14.2.0-19
    libxen* 4.20.4+63-g7abfd2bce2-0+deb13u1 (libxen-dev, libxenmisc4.20, libxenstore4,
        libxengnttab1, libxenevtchn1, libxencall1, libxenforeignmemory1,
        libxendevicemodel1, libxentoolcore1, libxentoollog1)
    xserver-xorg-core, xserver-xorg-dev 2:21.1.16-1.3+deb13u4
    x11-xkb-utils 7.7+9         xkb-data 2.42-1          libxkbfile1 1:1.1.0-1+b4
    libx11-6 2:1.8.12-1         libxrandr2 2:1.5.4-1+b3  libxcvt0 0.1.3-1
    busybox-static 1:1.37.0-6+b9 (tests only)

The full list is written to `$QTB_BUILD/agents/chroot-packages.txt`, the
versions of the 50 run-time packages to `stage-pkgs-versions.txt`.

Read, not built (to establish the facts about Xorg quoted above), fetched
with `apt-get source --download-only` inside the chroot, i.e. checked
against the signed archive index:

    59fa52b63f6f8747ee2c4716decb29ced249c4c574e2a18c96b7d3b1420f7fd9  xorg-server_21.1.16.orig.tar.gz
    ad8b35823a0b82323ecdb3b3a6896d652106ed89ec927e49016c9eaefa35bf6b  xorg-server_21.1.16-1.3+deb13u4.diff.gz
    ef0e04fe6c415f94d8a90b5305974427825865e76ed61154005565be8602a2ef  xorg-server_21.1.16-1.3+deb13u4.dsc

Also read once: the package index of the Qubes R4.3 Debian 13 repository
(`https://deb.qubes-os.org/r4.3/vm/dists/trixie/main/binary-amd64/Packages`,
133250 bytes, SHA-256
4d0270e80a2c314ba405907f1cee898d03f1b42b09d7e4a427d431476e0babc8 as
fetched over https; its signature was not checked because nothing was
installed from it).

## Stage files

Size in bytes; all root:root, programs 0755, libraries, drivers and data
0644. SHA-256 of each file: `$QTB_BUILD/agents/stage-sha256.txt`.

         link  /etc/qubes-rpc/qubes.SetMonitorLayout -> /usr/lib/qtb/qtb-set-monitor-layout
        27128  /usr/bin/qrexec-client-vm
        69376  /usr/bin/qubes-gui
        71456  /usr/bin/qubes-run-xorg
        18568  /usr/bin/qubesdb-cmd
        34872  /usr/bin/qubesdb-daemon
         link  /usr/bin/qubesdb-list -> qubesdb-cmd
         link  /usr/bin/qubesdb-multiread -> qubesdb-cmd
         link  /usr/bin/qubesdb-read -> qubesdb-cmd
         link  /usr/bin/qubesdb-rm -> qubesdb-cmd
         link  /usr/bin/qubesdb-watch -> qubesdb-cmd
         link  /usr/bin/qubesdb-write -> qubesdb-cmd
        38680  /usr/bin/xkbcomp
        14144  /usr/lib/libxf86-qubes-common.so
         link  /usr/lib/qtb/on-activated -> on-x-ready
        55328  /usr/lib/qtb/on-x-ready
        18480  /usr/lib/qtb/qtb-set-monitor-layout
       218040  /usr/lib/qtb/xkbcomp.real
        35144  /usr/lib/qubes/qrexec-agent
        59288  /usr/lib/x86_64-linux-gnu/libqrexec-utils.so.4
        18240  /usr/lib/x86_64-linux-gnu/libqubesdb.so
        22336  /usr/lib/x86_64-linux-gnu/libvchan-xen.so.1
        35816  /usr/lib/xorg/modules/drivers/dummyqbs_drv.so
        22912  /usr/lib/xorg/modules/drivers/qubes_drv.so
          314  /usr/share/qtb/xkb/default.xkb
        12052  /usr/share/qtb/xkb/default.xkm
         link  /var/log/qubes -> /run/qubes

18 regular files, 772174 bytes; 9 symbolic links.

## Known limits

* Timings on the bench are emulated (Xen inside QEMU TCG) and vary by a
  factor of two between runs; only differences that repeat mean anything.
* Nothing here was run on Qubes OS, on hardware, or under the Xen version
  of R4.3.
* Only `guid-test.sh` runs a GUI daemon, and it looks at the agent's log and
  memory: the
  protocol exchange with dom0, window contents, input events and the
  clipboard are not covered here. `test/e2e` covers the first three, with
  its own builds in `gui-smoke.sh` and with this stage in the real image in
  `qtb-e2e.sh`; `qtb-e2e.sh --scenario everyday` covers the clipboard, with a
  stub for the policy question.
* The D-Bus retry line in the Xorg log every 10 s cannot be switched off.
  qtb-init gives the log directory a tmpfs of 4 MiB: at 1.6 MB a day it is
  full after two to three days of running time (a paused qube writes
  nothing), and later lines are lost. The server does not mind: with a log
  directory that is full from the start it comes up, serves clients and
  ends normally (native test E5).
* An X client can still make `qubes-gui` print short messages of fixed text
  (above, "GUI agent"), and so fill `/run/qtb/log`, which qtb-init bounds.
  The leaks that were found by reading are patched and tested; that there is
  no other one is not claimed.
* `qubes-run-xorg` accepts sizes up to 8192x8192 while qtb-init passes on
  `vm-config/qtb-screen` up to 16384x16384: a larger request gives a
  1920x1080 server and a `run-xorg bad-size` line.
* A keyboard layout change in dom0 is picked up once, at activation; later
  changes are not followed. The hooks trust their record: a client that
  changes the keymap itself (another `setxkbmap`) is not noticed.
* With a non-default layout the keymap is compiled by the real compiler
  after the server is up (`setxkbmap`); natively that is about 10 ms per
  compilation, on the bench 0.4 to 0.7 s emulated. Only `us` is prebuilt.
* The X server has its built-in fonts only (`fixed`, `cursor`); a client
  that asks for other core fonts gets an error.
* The compiled keymap passes through `/tmp/server-0.xkm` in the shared
  `/tmp` (the wrapper refuses to follow a link there; the server removes
  the file after loading it).
* The prebuilt keymap is tied to the xkb-data and Xorg versions of the
  build chroot; any difference in what the server sends makes the wrapper
  fall back to the real compiler (slower, never wrong).
