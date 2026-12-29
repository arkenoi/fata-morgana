# test/e2e - the GUI path on the Xen bench, and the end-to-end test rig

What this directory is for (DESIGN.md sections 1, 6, 12):

1. **An experiment.** The design rests on one behaviour: a main-branch Qubes
   GUI agent (4.4.x) starts Xorg at boot, a client maps and paints its window
   while no GUI daemon exists, the VM is paused, and when an R4.3 `qubes-guid`
   (4.3.x) connects after the unpause the window is simply there.
   `gui-smoke.sh` tests exactly that on the Xen bench (`../xen-harness`),
   together with input, a daemon restart and the guest's clocks.
2. **A rig.** What end-to-end tests need: a dom0 with an X screen, the
   R4.3 GUI daemon, input injection, screenshots and Python; a library of
   dom0-side shell functions (`lib-e2e.sh`); build scripts for all of it.
3. **The end-to-end test.** `qtb-e2e.sh` boots the image and the kernel of the
   dist bundle, with Tor Browser in it, and takes them through a session: pool
   member, pause, hand-out, a page through qrexec, end; or everyday use, with
   menus, a second window, the Qubes clipboard and a change of the security
   level. See "The real image".

Everything runs in the bench: Xen 4.17 inside QEMU **TCG** (no KVM), PV dom0,
PVH guest. Functional results are real. **Every time is emulated**; between two
sets of runs an hour apart the same intervals differed by a factor of 1.7
because of other load on the host, so only numbers of one set compare.

## The real image: `qtb-e2e.sh`

    ./qtb-e2e.sh --runs 3                                   # pool hit, about 4 minutes per run here
    ./qtb-e2e.sh --scenario miss --end shutdown             # cold start
    ./qtb-e2e.sh --net qrexec                               # one qrexec call per connection
    ./qtb-e2e.sh --pause 180 --layout de++ --image lean
    ./qtb-e2e.sh --at-once                                  # pause right after the checkpoint, as qubesd does
    ./qtb-e2e.sh --scenario everyday                        # menus, windows, clipboard, security level, about 10 minutes
    ./qtb-e2e.sh --suite                                    # the configurations below, about 55 minutes here
    ./qtb-e2e.sh --help                                     # all options

Under test, unchanged: `$QTB_BUILD/out/qtb-root.img` (or the lean image), and
`vmlinuz` and command line from the kernel directory that goes into dom0. The
guest has 2000 MiB and 2 vCPUs. Real on both sides: qrexec, qubesdb, vchan
(guest: from the image; dom0: release4.3), `qubes-guid` 4.3.21 started with
R4.3's command line, and `qubes.SetMonitorLayout` sent at the same moment as
R4.3 does. QubesDB has what dom0 writes, plus one entry only the bench needs:
`/vm-config/qtb-ready-timeout 1500`, because the browser takes a minute to
start here.

dom0 also plays the tor qube: `dom0/qtb-e2e.pre.sh` starts, before the guest is
created, a SOCKS server on `/run/tor/qtb-socks.sock`
(`docs/tb-probe/tools/socks5_logger.py`: logs each request, answers with
`dom0/page.html` itself). In front of it are the files of `torvm/` as they are:
`qtb-muxd` behind `qtb.SocksMux`, and the socket service `qtb.Socks` with its
rpc-config. The bench's allow-all policy maps `@default` to dom0. No tor and no
network are involved.

The steps (`dom0/qtb-e2e.test.sh`; the letters are those of the checks):

* **a, pool hit** dom0 calls `qubes.WaitForRunningSystem` as the default user
  as soon as qrexec works. The guest starts Xorg, then the browser, whose
  window is mapped with no GUI daemon in dom0 and nothing on dom0's screen.
  The call must return 0, and only after `session ready`. The window's pixels
  are hashed in the guest; `xl pause`; sleep; `xl unpause`; guid. Checked: the
  window appears with at least 1000x600 pixels and at least 20 colours on a
  64x48 grid; no window dump failed to map; the pixels in dom0 have the hash
  taken in the guest before the pause; agent status `connected`; `init
  activated` on the console. The hash is taken when two looks at the guest's
  window, 3 s apart, agree: at the checkpoint the browser may still be painting
  here (see "Quiet" below).
  With `--at-once` the pause follows the checkpoint immediately, as qubesd's
  does; then nothing is looked at before it, so the hash and the closed gate are
  not checked.
* **b, gate and tor path** Before the pause: the gate is closed, a SOCKS
  greeting sent as the browser's user gets no byte back, the SOCKS server has
  seen no connection although `qtb-socks` counted attempts of the browser; in
  mode mux the qrexec call stands. Afterwards `http://qtb-one.onion/` is typed
  into the address bar with xdotool in dom0, and the page must become visible;
  then `http://qtb-two.onion/` in a second tab. The record of the SOCKS server
  must show user names that name the site, different ones for the two sites, and
  for an image of a third site the user name of the page that contains it.
  `qrexec-client-vm` runs with `--use-stdin-socket` and with seccomp mode 2
  (read from `/proc` in the guest).
* **c, miss** No checkpoint and no pause: guid starts as soon as qrexec works,
  before the guest has an X server. Then as above.
* **d, end** The window manager's close message, or Ctrl+Q (the browser asks
  first when two tabs are open; Return), or `xl shutdown`. The console must
  give the matching `init poweroff reason=`, the domain must disappear, guid
  and `qtb-muxd` must end.
* **e** `--layout de++`: during the pause dom0's X server gets the layout and
  qubesd's qubesdb entry is rewritten. The address typed afterwards has `z`,
  `y`, `-`, `:` and `/`, which sit on other keys; it must arrive.
* **f, everyday use** (`--scenario everyday`, `dom0/everyday.sh`) A pool hit;
  dom0 has a window manager (openbox). Then, instead of b's two pages, all with
  the pointer and the keyboard of dom0:
  * A page whose script turns it from green to blue and reports to the server
    (`dom0/everyday.html`): it must become blue, and the report arrive.
  * The application menu opens as a window of its own in `qubes-guid`'s border
    (override-redirect; all pixels of the two-pixel border have the label's
    colour). "New Private Window" from it: the menu goes, a second window
    appears, is painted, and has the focus. It is closed; the first one lives on
    and gets the focus back.
  * The context menu of the page, in the same border; "Reload" from it: the page
    is requested again and its script runs again.
  * Ctrl+A, Ctrl+C, then Ctrl+Shift+C: the page's text is in dom0's clipboard
    file, letters outside ASCII included, with this qube as its source. Then a
    text "from the qube work" is put there; Ctrl+Shift+V: guid asks the policy
    for `qubes.ClipboardPaste` from `work` to this qube, and empties dom0's
    file; Ctrl+V: the page reports that text.
  * Shield, "Settings...", "Change security level", "Safest", "Save and restart",
    "Restart Tor Browser": the console says `browser-restarted`; the old window
    goes, a new one appears with the start page and gets the focus; the qube is
    the same one; the profile has the level Safest.
  * The page of the first step again: it is requested, stays green, and its
    script reports nothing in the next 20 s. The shield's panel is opened for the
    picture. Over all this the mux call to the tor qube stood.

  Then d: the window is closed and the qube ends. Every click is followed by a
  wait for its effect. The places of the buttons are those of Tor Browser 16.0 at
  1400x900; a release that moves one makes the step fail that uses it. Control:
  with "Safer" clicked instead of "Safest" (a changed copy of the script, one run,
  mended QEMU) the checks of the level, of the page's colour, of the script's
  silence and of the page's picture fail, 5 of 89, and no other.

For the screenshots with a known content the dom0 script says what they must
show, and the host checks that pixel by pixel (`hostcheck.*`: a number of
colours, a share of one colour, a menu's border). `tools/e2e-timeline.py` merges
the marks of dom0 with the console lines of the guest into `runN/timeline.txt`.

### Results

2026-12-25, with the images and the kernel of the dist bundles: `qtb-root.img`
`39dfe0f8...`, the lean one `47cc0aeb...`, kernel 6.18.71 `3e984cb2...`; full sums
and the command line are in each set's `conditions.txt`. The bench had two of the
host's four cores (`E2E_PREFIX="taskset -c 0,1"`); the other two were used by
other measurements. One `--suite`, then the other sets. Of 16 runs with the bench
as it is 14 passed, with every check (779 checks). **In the other 2, both
everyday use, the guest's kernel panicked**, once as the second window opened and
once as the page was loaded again; they were stopped there. That is a fault of
QEMU ("Known limits"), so the scenario was repeated with a QEMU in which it is
mended (`QEMU_BIN`): all 6 runs passed.

| Configuration (`runs/suite-...`, or as named) | Runs | Passed | Checks per run |
|---|---|---|---|
| `hit`: pool hit, 10 s pause, mode mux, window closed | 3 | 3 | 50 |
| `hit-at-once`: the same, paused the moment the checkpoint returned | 1 | 1 | 41 |
| `miss`: cold start, window closed | 1 | 1 | 35 |
| `miss-shutdown`: cold start, `xl shutdown` | 1 | 1 | 35 |
| `hit-long-pause`: 180 s pause, Ctrl+Q | 1 | 1 | 51 |
| `hit-layout`: layout `de` set during the pause | 1 | 1 | 54 |
| `hit-qrexec`: mode qrexec, `xl shutdown` | 1 | 1 | 46 |
| `hit-lean`: lean image | 1 | 1 | 50 |
| `everyday`: menus, second window, clipboard, security level | 1 | 1 | 89 |
| `final-everyday`: the same again | 3 | 2 | 89 |
| `final-everyday-lean`: the same, lean image | 1 | 0 | - |
| `run-all`: `hit` as the suite `bench-e2e` of `test/run-all.sh` | 1 | 1 | 50 |
| `fixedqemu-everyday`: `everyday`, mended QEMU 9.2.4 | 5 | 5 | 89 |
| `fixedqemu-everyday-lean`: the same, lean image | 1 | 1 | 89 |

Screenshots of these runs, and what each shows, are in `docs/evidence/`.

Two more runs followed when the runner had learnt to stop at a panic, both with the
QEMU that `../xen-harness/build-qemu.sh` now builds, the default image and the same
kernel; they are not in the figures below. A pool hit (`last-hit`): all 50 checks
passed. A control (`last-panic`): in a copy of this directory an NMI from Xen made the
guest's kernel panic 23 s after its start, while the browser was starting (`xl trigger`, and
`sysctl.kernel.panic_on_unrecovered_nmi=1` on the kernel's command line); the run was
over, logs collected, 3.9 s after the panic, and reported as failed.

Pool hit, the 3 runs of the set `suite-hit`, seconds. **All times are emulated**:

| interval | median | min | max |
|---|---|---|---|
| guest unpaused at creation -> `init start` | 2.14 | 1.97 | 2.21 |
| -> qrexec connected in dom0 | 3.07 | 2.89 | 3.27 |
| -> X server up and agent ready (`x-ready`) | 8.24 | 7.55 | 8.68 |
| -> browser executed | 8.26 | 7.57 | 8.75 |
| -> browser's window mapped (no GUI daemon) | 58.9 | 51.7 | 62.0 |
| -> `session ready` (20 s limit, see below) | 79.1 | 71.8 | 82.2 |
| -> checkpoint returned in dom0 | 79.3 | 71.9 | 82.3 |
| **unpause issued -> `xl unpause` returned** | 0.27 | 0.21 | 0.48 |
| -> guid started | 0.35 | 0.24 | 0.55 |
| -> `init activated` (gate open) | 2.51 | 2.30 | 3.18 |
| -> window mapped in dom0 | 2.99 | 2.89 | 3.82 |
| -> content in dom0 | 3.28 | 3.21 | 4.96 |
| guid started -> content in dom0 | 3.04 | 2.86 | 4.42 |
| address entered -> page visible, first site | 31.1 | 30.7 | 46.4 |
| address entered -> page visible, second site | 25.7 | 20.1 | 28.4 |
| close button -> domain gone | 6.60 | 5.95 | 6.91 |

Over all 12 pool hits of the table above, content was in dom0 3.21 to 6.17 s
after the unpause was issued (median 4.03).

Everyday use, 3 runs with the default image and QEMU 8.2.2 (`suite-everyday`,
`final-everyday`), seconds, **emulated**. The pauses of the test (it lets the
pointer rest 4 s before each click) are not in these intervals:

| interval | median | min | max |
|---|---|---|---|
| unpause issued -> content in dom0 (with a window manager) | 5.26 | 4.82 | 6.17 |
| address entered -> page visible, level Standard | 31.3 | 30.4 | 38.7 |
| "Restart Tor Browser" clicked -> browser started again | 7.79 | 7.43 | 10.1 |
| -> its window mapped in dom0 | 51.5 | 49.6 | 63.5 |
| -> its content in dom0 | 77.6 | 74.2 | 102.4 |
| address entered -> page visible, level Safest | 51.4 | 49.1 | 71.4 |
| close button -> domain gone | 8.03 | 6.21 | 9.72 |

What these numbers can tell: the order of the steps; that after the unpause
nothing waits for the browser, only for guid and the agent; and that a hit
skips what a miss has to do (cold start, two runs: 90.9 and 88.6 s from `xl
create` to content in dom0). What they cannot tell: any duration on real hardware,
not even the ratio of two steps, because emulation slows page table and vchan work
far more than arithmetic, and the host was shared.

What the runs showed besides:

* **The seccomp filter and `--use-stdin-socket` hold** with the real
  `qrexec-client-vm` 4.3.15, libvchan and Xen ioctls: one mux call from boot to
  the end of the session, across the pause and across a restart of the browser, no
  reconnect; in mode qrexec one call per connection, each gone when its connection
  ended.
* **The browser does knock at the closed gate**: exactly ten connections right
  after start, all for `securedrop.org:443` (seen in the cold starts, where the
  gate opens in time). They are the browser's onion-alias update. In a pool
  hit they are refused, and **the browser does not try again**: none of the
  hits shows such a request after activation, until the browser is restarted for a
  new security level; then it makes the ten connections once more, and they go
  through. By its source the next try would be 24 hours later
  (`OnionAliasStore.sys.mjs`). The names themselves work without the update: the
  profile seed has the rules (DESIGN.md section 5; tested in
  `test/native/tests-start.py` and `guest/rootfs/tests/alias-check.sh`, not here).
  The browser made no other request of its own in any run.
* **"Quiet" is never reached here**: all 20 runs log `quiesced=0`. The rule
  waits for the browser to be idle, and gives up 20 s after its window; under
  emulation `session ready` is always this limit. The browser is still at work
  then: in the two cold starts its content arrived in dom0 4.11 and 4.33 s after
  `session ready`.
  `hit-at-once` pauses it in that state, and it goes on after the unpause (content
  after 5.13 s; the other hits 3.21 to 6.17 s). When the rule is met on
  a machine without emulation is measured in `test/native/README.md`.
* A test must not take that moment for the end of painting. This one did, and
  compared dom0's picture with a hash taken in the middle of it: one failure in the
  first four runs with these images, with the right picture in dom0. Now it waits
  until the guest's window has stopped changing.
* In 11 of the 14 runs with QEMU 8.2.2, and in 6 of the 6 with 9.2.4, the guest's
  kernel dropped `clocksource=tsc` for `xen` at some moment ("skew is too large",
  0.5 to 5.3 ms in half a second). Both clocks are emulated and the host was
  busy; whether it happens on real hardware has to be looked up there
  (`dmesg | grep clocksource`). Nothing else changed in those runs.
* Ctrl+Q with two tabs asks before quitting (upstream default); the qube ends
  when the question is answered.
* Memory in the guest before the pause: of 1951 MiB (`MemTotal`) 1661 to 1677
  are available; the page cache holds 627 to 639 MiB (lean image, one run: 350).
* Lines that look like errors and are not: `reboot: Power off not available:
  System halted instead` at the end (`kernel/README.md`), Xorg's D-Bus retry
  every 10 s, `Open render /dev/dri/renderD128 fail`, guid's `Failed to
  connect to gui-agent` after `domain dead` (it tries to connect again before
  it exits), and Xen's `can't find all mappings of mfn` (shadow paging).

Not covered: see "Known limits" at the end.

### The runner's own test

`tests/runner-check.sh` (suite `e2e-runner` of `../run-all.sh`; about 15 s, root,
`busybox-static`; no QEMU) runs `qtb-e2e.sh` with a stand-in for the bench. For a
passed run, a failed check, a crash reported by Xen and a panic after the last check it
gets finished results. For a panic during the boot and one during the session the
bench's real `main.sh` and `lib.sh` run the real dom0 scripts of the test in a
directory with busybox, where a stand-in for `xl` writes the kernel's words to the
console and everything else never answers; both runs must be over within 30 s, as
failed, with the logs. 19 checks. Without the watcher, or without the pid it needs, 12
and 6 of them fail.

## The GUI experiment: `gui-smoke.sh`

Agent 4.4.2 (main) in the guest, `qubes-guid` 4.3.21 (release4.3) in dom0,
protocol 1.8:

* A window that was mapped and painted before any GUI daemon existed is shown
  by the daemon when it connects after pause/unpause: right place and size,
  every pixel right, nothing done in the guest. 5 of 5 runs, and again after a
  181 s pause.
* Key press and pointer click injected in dom0 reach the client.
* `/run/qubes/gui-agent.status`: `started` before, `connected` after the
  daemon's connection, `started` again when the daemon is killed, `connected`
  when it is started again, and the window is back with its current content.
* Across a pause the guest's CLOCK_REALTIME, CLOCK_MONOTONIC and CLOCK_BOOTTIME
  all jump forward by the length of the pause (`tsc_mode = "native"`,
  `clocksource=tsc`): nothing stands still for the guest.
* Contrast: with the release4.3 agent (4.3.22) there is no X server in the
  guest until the daemon connects.

Two things had to be got right first; both matter beyond this test:

* **X clients must not start before the agent says `started`**
  (see "Start the clients after the agent").
* **The first grant mapping of an X server process can fail** in dom0, and
  then that window stays blank (see "The first window of an X server"). The
  rig avoids it with one X server option; with the X server's defaults 2 of 5
  runs showed a blank window.

## Files

| File | What |
|---|---|
| `env.sh` | paths (`QTB_BUILD`, `QTB_REFS`, ...), sourced by all host scripts |
| `build-qubes-r43.sh` | vchan, qubesdb, qrexec from the **release4.3** checkouts (the bench's recipe, other sources) -> `$E2E_BUILD/core-r43` |
| `build-dom0-gui.sh` | `qubes-guid`, `shmoverride.so`, `libqubes-pure` from release4.3 -> `$E2E_STAGE/dom0-gui` |
| `build-guest-gui.sh [main\|r43]` | `qubes-gui`, `dummyqbs_drv.so`, `qubes_drv.so`, `libxf86-qubes-common.so` against this host's Xorg SDK -> `$E2E_STAGE/guest-gui-<variant>` |
| `build-tools.sh` | the C helpers in `tools/` |
| `mk-dom0-layers.sh` | the dom0 layers `dom0-gui.cpio.gz`, `dom0-r43.cpio.gz` and `dom0-wm.cpio.gz` |
| `mk-bench-guest.sh [main\|r43]` | the guest of the experiment, an erofs root for the qtb kernel |
| `lib-image.sh` | functions of the two `mk-*` scripts (copy a program with its libraries, pack a layer, ...) |
| `lib-e2e.sh` | dom0-side functions for test scripts |
| `qtb-e2e.sh` | host driver of the end-to-end test: options, qubesdb entries, one bench boot per run, host-side checks, summary |
| `dom0/qtb-e2e.pre.sh` | dom0 before the guest exists: X screen, SOCKS server, services of the tor qube |
| `dom0/qtb-e2e.test.sh` | the session (dom0 half) |
| `dom0/everyday.sh` | everyday use (sourced by `qtb-e2e.test.sh` instead of its two pages) |
| `dom0/page.html`, `dom0/everyday.html` | the page the SOCKS server serves; the one with a script |
| `dom0/policy-stub.py` | scenario everyday: qubesd's policy socket for `qubes-guid`'s question before a paste; writes the question down and says allow |
| `tests/runner-check.sh` | without QEMU: does `qtb-e2e.sh` report bad runs, and does a run end when the guest's kernel panics (below) |
| `gui-smoke.sh` | host driver of the experiment: runs a dom0 test N times under the bench lock, checks screenshots, summarises |
| `dom0/gui-smoke.test.sh` | the experiment (dom0 half) |
| `dom0/attach-stats.test.sh` | how often dom0's X server fails to map a window dump, and on which path |
| `guest/init`, `guest/qubes-run-xorg`, `guest/qubes.SetMonitorLayout` | PID 1, X start script and a service stub of the bench guest |
| `tools/qtb-pattern.c`, `tools/pattern.h` | X client that stands in for the browser: 8x6 colour cells, one changes per key press, one per button press; logs its events |
| `tools/qtb-xprobe.c` | list windows, wait for a window and its content (the pattern, a number of colours, a share of one colour), hash pixels, screenshots, close a window as a window manager does (dom0 and guest) |
| `tools/qtb-sockstry.c` | sends one SOCKS greeting to a unix socket and says what came back (static; copied into the guest) |
| `tools/e2e-timeline.py` | host: timeline of a run, medians over runs |
| `tools/qtb-clock.c` | prints or samples CLOCK_REALTIME / MONOTONIC / BOOTTIME (static) |
| `tools/vchan-trace.c` | preload shim: logs the first transfers of a vchan (the protocol handshake) |
| `tools/crash-trace.c` | preload shim: backtrace on SIGSEGV/SIGBUS/SIGABRT (the images have no debugger) |
| `tools/mmap-trace.c` | preload shim: errno of failing mmap calls (for the X server) |
| `tools/shot-check.py` | host: PPM -> PNG, pixel-exact pattern check of exported screenshots, colour statistics, the border of a menu |

No Qubes GUI source is patched. The only patch in the chain is the bench's own
`qrexec-nopam-setuid.patch`, which `build-qubes-r43.sh` applies unchanged to
qrexec 4.3.15; and because release4.3 keeps `qubes.WaitForSession` in
qubes-core-agent-linux, the script puts that file where the bench's recipe
expects it.

## Build

Host packages beyond those of `../xen-harness`: `shellcheck xutils-dev libtool
libxcursor-dev libunistring-dev libdbus-1-dev libconfig-dev libnotify-dev
libxcb-util-dev libx11-xcb-dev libxcb-shm0-dev libxtst-dev libgbm-dev` (build),
and `xvfb xdotool x11-utils x11-xserver-utils x11-apps xserver-xorg-core
xserver-xorg-dev python3 erofs-utils musl-tools busybox-static openbox
fontconfig fonts-dejavu-core` (copied into the images or used to make them). The bench must be built
(`../xen-harness/run.sh build`) and so must the qtb kernel (`kernel/`), whose
`vmlinux.pvh` is the guest kernel. Nothing is downloaded.

    export QTB_BUILD=... QTB_REFS=...      # env.sh; QTB_REFS: guest-r43/* and the main checkouts
    ./mk-dom0-layers.sh                    # builds what it needs: R4.3 daemons, guid, tools
    ./mk-bench-guest.sh main               # ... and the agent and X drivers
    ./mk-bench-guest.sh r43                # only for the contrast run

Each script can be run on its own and again; the `mk-*` scripts call the
`build-*` scripts whose output is missing, and `build-tools.sh` always; and
`qtb-e2e.sh` calls `mk-dom0-layers.sh` (checked: the three commands above
in an empty build directory, about 3 minutes, then one smoke run with those
images, `runs/from-scratch`, 33 of 33 checks). Sources are copied out of
`$QTB_REFS` before building; all output is under `$QTB_BUILD/benchgui`
(`src`, `stage`, `img`, `logs`, `runs`).

Versions of the recorded runs: qubes-gui-daemon 4.3.21 (89e98a40) with
qubes-gui-common 4.3.1 (66b879e3); qubes-gui-agent-linux 4.4.2 (da90c4ff) with
qubes-gui-common 4.4.0 (f8237f66); contrast agent 4.3.22 (c96eb681);
core-vchan-xen 4.2.8 (a1337c28), core-qubesdb 4.3.4 (ec6e8299), core-qrexec
4.3.15 (205db68a) on both sides; Xen 4.17.3 (Ubuntu); Xorg and Xvfb 21.1.12,
libX11 1.8.7, xdotool 3.20160805, python 3.12.3 (Ubuntu 24.04); dom0 kernel
6.18.71 (bench), guest kernel 6.18.71 (qtb configuration). The package of
every file copied from the host is listed next to the images (`*.packages`).

## The dom0 layers (`run.sh --dom0-layer`)

`../xen-harness/run.sh` has one new option, off by default and repeatable:
`--dom0-layer FILE` appends a cpio archive (optionally gzip) to dom0's
initramfs, after the base image and before the per-run files, and gives dom0
more memory: 192 MiB plus the layer's packed and unpacked size (with `gui` and
`r43` 973 MiB instead of 640, with all three 1065). Without the option nothing changes; `run.sh
selftest` refuses it and still passes (18 checks).

* `dom0-gui.cpio.gz` (30 MiB, 78 MiB unpacked): Xvfb, xkbcomp and XKB data,
  Xlib locale data, setxkbmap, xrandr, xdotool, xwininfo, xprop, xdpyinfo, xwd,
  `qubes-guid` 4.3.21 with `shmoverride.so` and `/etc/qubes/guid.conf`,
  python3.12 with its standard library, the tools of this directory,
  `/etc/qubes-release`, a stand-in label icon.
* `dom0-r43.cpio.gz` (0.1 MiB): release4.3 builds of `libvchan-xen`,
  `libqubesdb`, `qubesdb-daemon`, `qubesdb-*`, `libqrexec-utils`,
  `qrexec-daemon`, `qrexec-client` at the paths where the base image has its
  main-branch builds. Optional: `gui-smoke.sh --dom0 bench` leaves it out.
* `dom0-wm.cpio.gz` (28 MiB, 63 MiB unpacked): openbox 3.6.1 with its theme,
  fontconfig, DejaVu Sans. Only for `qtb-e2e.sh --scenario everyday`.

Screenshots leave the bench through its results disk: `e2e_shot` writes
`$BLOG/shots/NAME.ppm.gz`, which arrives as `<out>/results/bench/shots/...`;
`gui-smoke.sh` converts them to PNG next to the run.

## Running the experiment

    ./gui-smoke.sh --runs 5 --keep-going          # main agent, 10 s pause
    ./gui-smoke.sh --pause 180 --trace            # long pause, handshake logged on both sides
    ./gui-smoke.sh --variant r43                  # contrast: release4.3 agent
    E2E_STATS_FRESH=30 ./gui-smoke.sh --test attach-stats    # see "The first window of an X server"

Each run is one bench boot under the bench lock (`flock $BENCH_LOCK
../xen-harness/run.sh guest ...`), about two minutes here. Results:
`$E2E_RUNS/<label>/summary.txt`; per run `runN/results/bench/e2e-results.txt`
(`check.*`, `t.*`, `hostcheck.*`, `clock.*` lines), `runN/*.png`,
`runN/serial.log`, and the logs of guid, the agent and both X servers.

The steps (`dom0/gui-smoke.test.sh`):

* **a** The guest boots (qtb kernel, the command line of DESIGN.md, erofs root
  on xvda). `guest/init` starts qrexec-agent, `qubesdb-daemon 0`, `qubes-gui -d
  0` with `W`/`H`; the agent runs `qubes-run-xorg`; Xorg runs as `qtbx`. When
  the agent's status file says `started`, the clients start as `user`:
  `qtb-pattern` at 800x600+100+80 and an `xmessage` with three lines of text.
  Checked over qrexec: status is `started`; the guest's window holds the
  pattern. Checked in dom0: no guid process, no window, screen uniformly black.
* **b** `xl pause`, sleep, `xl unpause`, then guid is started at once.
* **c** Without any action in the guest a viewable window titled `qtb-pattern`,
  800x600 at +100+80, appears on dom0's screen and shows the pattern (5 points
  per cell checked in the bench, every pixel again on the host from the
  exported screenshot). The hash of all its pixels equals the hash of the
  guest's window taken in step a; the same holds for the text window. guid's
  log has no failed mapping.
* **e** The status file reads `connected`; `guest/init` logs `init activated`.
* **d** Pointer moved into the window, window focused, key `a` and a click
  injected with xdotool (XTEST): the cells for "keys=1" and "buttons=1" change
  on dom0's screen, and the client's log, read back over qrexec, has exactly
  one key event (keysym 0x61) and one button event at the expected position.
* **e** guid is killed: its window disappears and the status returns to
  `started`. guid is started again: the window is back with the current
  content (keys=1, buttons=1) and the status is `connected`.
* **f** The guest samples its clocks every 250 ms from boot. The largest step
  of CLOCK_REALTIME is the pause; the report says what CLOCK_MONOTONIC and
  CLOCK_BOOTTIME did between the same two samples.

## What was measured

Conditions for everything below: Xen 4.17 in QEMU 8.2.2 TCG (`-cpu qemu64,+svm
-smp 2`), shadow paging, PV dom0 with 1 vCPU and 973 MiB, PVH guest with 2
vCPUs and 512 MiB, `tsc_mode = "native"`; host with 4 cores shared with other
jobs. Times are dom0's CLOCK_MONOTONIC and **emulated**. "mapped" is the first
5 ms poll that sees a viewable window of that name; "content" the first poll
in which the pattern is right. No window manager in dom0.

Main agent, 10 s pause, 5 boots, X server with `-dumbSched`
(`runs/final-main-5`; all 32 checks passed in all 5; the python check came
later and makes 33):

| interval | median | min | max |
|---|---|---|---|
| unpause issued -> window mapped in dom0 | 2.95 s | 2.52 | 3.51 |
| unpause issued -> content correct | 3.30 s | 2.89 | 3.88 |
| guid started -> window mapped | 2.42 s | 1.98 | 2.92 |
| guid started -> content correct | 2.77 s | 2.35 | 3.29 |
| `xl unpause` (call to return) | 0.41 s | 0.32 | 0.52 |
| key injected -> change visible in dom0 | 0.80 s | 0.65 | 0.96 |
| click injected -> change visible in dom0 | 0.82 s | 0.72 | 0.97 |
| guid restarted -> window mapped | 2.26 s | 2.22 | 2.79 |
| guid restarted -> content correct | 2.40 s | 2.33 | 2.98 |

The same test an hour earlier, X server with its default scheduler
(`runs/main-5runs`): guid started -> window mapped 1.37 s (1.19-1.42, 5 runs);
-> content correct 1.61 s (1.51-1.66) in the 3 runs where the content came; in
the other 2 the window stayed blank (below). The harness' own `xl create` took
0.93 s in that set and 1.2-1.7 s in the later one: the host was slower then.
Whether `-dumbSched` costs time as well was not separated from that.

Where the time goes, from the traced run (`runs/final-longpause-trace`,
guid started -> content 1.77 s): 0.55 s until guid, a new process, calls
`libvchan_client_init`; 0.68 s until that has returned and the agent's version
is read; 0.03 s until the first `MSG_CREATE` arrives; 0.27 s until the window
is mapped on dom0's screen; 0.24 s until the pages are mapped and painted.

Long pause (`runs/final-longpause-trace`, traced, one run): paused 181.25 s;
all 32 checks passed; unpause -> mapped 1.85 s, -> content 2.09 s. Guest clocks
across the pause: CLOCK_REALTIME +181.551 s, CLOCK_MONOTONIC +181.551 s,
CLOCK_BOOTTIME +181.551 s between two samples 250 ms apart. In the five 10 s
runs: pause 11.29-11.40 s, all three clocks +11.69 to +11.93 s. From before
the pause to the end of the run the guest's realtime advanced 204.654 s and
its monotonic clock 204.652 s, dom0's realtime 204.29 s over nearly the same
span: the guest's wall clock is still right after the pause, and its
monotonic clock has counted the pause.

Contrast, release4.3 agent (`runs/final-r43`, one run, 25 checks passed):
60 s after boot the guest has no X socket; guid started -> window mapped in
dom0 12.42 s, of which 4.9 s until the X socket exists in the guest and 5.0 s
more until the agent is ready for clients. After that the window, input and
the daemon restart behave as with the main agent (4.3 has no status file).
In the same hour the main agent needed 2.0-2.9 s.

## Protocol versions

From the sources:

* Agent 4.4.2 (`gui-agent/vmside.c`, `handshake()`): sends its version
  `0x00010009` (1.9), reads the daemon's answer, refuses it if it is above
  1.9, has another major number or a minor below 4, then uses it; reads and
  discards `struct msg_xconf` (its X server runs already).
* Daemon 4.3.21 (`gui-daemon/xside.c`, `get_protocol_version()`,
  `send_xconf()`): implements 1.8; reads the agent's version, takes
  `(1, min(agent's minor, 8))`, writes that back, then `msg_xconf`.

So the pair runs **1.8**. Neither program logs it, so `tools/vchan-trace.so`
was preloaded into both for one run (`runs/final-longpause-trace`):

    agent:  write 4 bytes: 09 00 01 00          guid:  read 4 bytes: 09 00 01 00
            read 4 bytes: 08 00 01 00                  write 4 bytes: 08 00 01 00
            read 16 bytes: 80 07 00 00 38 04 00 00 18 00 00 00 a5 1f 00 00   (xconf: 1920x1080, depth 24, 8101 kB)

With 1.8 the daemon acknowledges every window dump (`MSG_WINDOW_DUMP_ACK`,
0x95; seen in the trace), which is what lets the agent's X driver keep the
dumped pages alive until dom0 has mapped them. The release4.3 agent and the
daemon both implement 1.8.

## Start the clients after the agent

The agent learns about windows from the CreateNotify/MapNotify events it
selects on the root window when it has connected to the X server; it writes
`started` to its status file after that (after a round trip, so the selection
is in force). On a first connection it does not enumerate existing windows. A
window created before the selection is unknown to it and is not shown by any
GUI daemon, ever; nothing is logged.

Seen in `runs/race-early-client`: with the clients started as soon as
`/tmp/.X11-unix/X0` existed (the agent needed 5.8 emulated seconds more),
`qtb-pattern`, which maps its window at once, never appeared in dom0, while the
slower `xmessage` did. `guest/init` therefore starts clients when the status
file reads `started` or `connected`; `qtb.early-clients` on the kernel command
line restores the racy order. The file is mode 0644 in `/run/qubes`.

## The first window of an X server

With Xvfb's default settings guid sometimes logs

    xcb_shm_attach_fd failed for window ... BadAccess ... Major opcode: 130  Minor opcode: 6

and that window stays blank (white) until the agent sends another dump of it,
which happens only when the window is configured or mapped again. In the
smoke test this hit 2 of 5 boots (`runs/main-5runs`, run2 and run4).

Cause, confirmed by measurement and by reading the dom0 kernel:

* The X server maps the guest's pages with `mmap()` of a gntdev mapping. In a
  PV dom0 `gntdev_mmap()` registers an MMU notifier; for the first one of a
  process `__mmu_notifier_register()` calls `mm_take_all_locks()`, which
  returns `-EINTR` if a signal is pending. The X server's "smart scheduler"
  is an interval timer that sends it SIGALRM while it is busy.
* `mmap-trace.so` in the X server shows the failing calls: all `errno=4
  (Interrupted system call)`, for 22-page and 469-page mappings alike
  (`runs/attach-smartsched`).
* Counted over all recorded runs with the default scheduler: 8 of 65 first
  connections to an X server process had a failed mapping (in the dedicated
  run 4 of 30, with 5 failed calls: when the first fails the next is again
  the first). After an X server's first successful mapping: 0 of 38
  connections, 0 of 36 windows created live.
* With `-dumbSched` (no timer signal): 0 of 38 first connections, 30 of them
  in the dedicated run (`runs/attach-dumbsched`).

It is neither the guest nor the late connection: any first grant mapping of
an X server process is exposed, a real dom0 included, once per X server. The
window is a system call long and TCG stretches it against the timer, so the
bench shows it often; how often real hardware does was not measured. Nothing
retries: not the kernel, not `shmoverride`, not the X server, not guid.

The rig starts Xvfb with `-dumbSched` (`E2E_XVFB_ARGS` in `lib-e2e.sh`; set it
to the empty string for the X server's default). Tests of the real image
should also assert that `e2e_guid_attach_errors` is 0, as the smoke test does.

## Deviations from a real R4.3 dom0

What R4.3 does (qubes-core-admin-client 4.3.36,
`qubesadmin/tools/qvm_start_daemon.py`): while a disposable is preloaded
(`is_preload`) no GUI daemon is started and no monitor layout is sent. When
it is handed out, qubesd unpauses it and clears the flag; the launcher gets
`property-reset:is_preload`, reads the monitor layout (`xrandr -q`) and runs

    /usr/bin/qubes-guid -N <name> -c <label colour> -i /usr/share/icons/hicolor/128x128/devices/<label icon>.png \
        -l <label index> -q -C /var/run/qubes/guid-conf.<xid> -d <xid>

(`-v -v` instead of `-q` for a debug qube; `-Q` with feature `rpc-clipboard`;
`-n`/`-K` only for HVM), having written the qube's gui-* features to the `-C`
file (libconfig, section `global`). It does not wait for guid, and then calls
the qrexec service `qubes.SetMonitorLayout` with one `W H X Y` line per
monitor.

`e2e_guid_start` uses that command line and that file. The differences:

1. **X server**: Xvfb 21.1.12 (1920x1080, depth 24) instead of dom0's Xorg on
   real graphics, with `-noreset` and **`-dumbSched`** (previous section). It
   has `shmoverride.so` preloaded as dom0's X server has, so guid hands the
   guest's pages to it the same way (gntdev fd over MIT-SHM AttachFd).
2. **No window manager, no desktop**: no reparenting, no decorations, no
   coloured borders; nothing sets the focus (the test uses `xdotool
   windowfocus`); guid logs "Falling back to setting _NET_WM_USER_TIME on the
   root window". A window manager adds work after the map request that is not
   in the numbers. The scenario everyday has one, but not dom0's: openbox
   without the Qubes patches that colour the frames, and without a compositor
   or a panel.
3. **Who starts guid and when**: a shell function, immediately after `xl
   unpause` returned. There is no qubesd, libvirt or `qvm-start-daemon` event
   loop, no `xrandr -q` first; also no qmemman and none of what qubesd does
   around pausing and handing out a preloaded disposable.
4. **`qubes.SetMonitorLayout`**: `gui-smoke.sh` sends it after the
   measurement, and its guest only records it. `qtb-e2e.sh` sends it at once
   after guid's start, as R4.3 does, to the image's own service.
5. **Identity**: guid runs as root (in dom0: the desktop user, group `qubes`);
   the icon is a plain red square at the real path; colour `0xcc0000`, index 1
   as for label red; no gui-* features, so the `global` section is empty.
6. **`/etc/qubes-release`** exists so that guid takes its dom0 path (it writes
   `/qubes-keyboard` from `setxkbmap -print` through `qubesdb-write`). The
   keymap is Xvfb's default (pc105, us).
7. **Userland**: Ubuntu 24.04 libraries (libX11 1.8.7, libxcb, glib, libconfig
   1.5, libnotify 0.8.3) instead of Fedora's; no D-Bus session, no
   notification daemon, no audio daemon; locale C.
8. **Xen 4.17** and `xl` instead of Qubes' Xen 4.19 and libvirt; the bench's
   dom0 kernel (6.18).
9. **qrexec** is built without PAM on both sides, and dom0's policy is the
   bench's allow-all stub. In the scenario everyday `dom0/policy-stub.py` answers
   on the socket where guid asks before a paste; the "other qube" of the
   clipboard is two files that its GUI daemon would have written.

In `gui-smoke.sh` the guest is not the qtb image either: Ubuntu's Xorg 21.1.12
and libraries, a busybox `su` to become `qtbx` (the real image has none), no Tor
Browser.

## Smaller things found on the way

* **Xlib locale data is mandatory for guid.** Without `/usr/share/X11/locale`
  guid 4.3.21 dies of SIGSEGV at the first window title: `handle_wmname()`
  does not check `Xutf8TextListToTextProperty()` and frees an uninitialised
  pointer (`runs/failed-no-xlocale`; backtrace taken with `crash-trace.so`).
* **`libgcc_s.so.1` must be in a guest image** although nothing links it:
  glibc loads it for `pthread_cancel()`, which the vchan client side uses.
  Without it `qubesdb-daemon 0` prints "startup failed" and every qrexec call
  times out in dom0 ("vchan connection timeout").
* An X server resets when its last client leaves; a test X server needs
  `-noreset`.
* guid sets window titles as `UTF8_STRING`; `XFetchName()` does not see them
  (`qtb-xprobe` reads `_NET_WM_NAME`). With the default configuration the
  title is the guest's, without a prefix.
* Xorg as the unprivileged `qtbx` works as DESIGN.md wants it: non-setuid
  `/usr/lib/xorg/Xorg`, absolute `-config` and `-logfile`, group `qubes` for
  `/dev/xen/gntalloc` and the agent's socket; clients of other users connect
  without an authority file.

## Writing a test with another guest image

The bench boots any kernel with any disk image; nothing of
`mk-bench-guest.sh` is needed. For the qtb image:

    flock "$BENCH_LOCK" ../xen-harness/run.sh guest \
        --kernel "$KERNEL_OUT/vmlinux.pvh" \
        --disk /path/to/qtb-root.erofs \
        --cmdline "root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet ..." \
        --mem 2000 --vcpus 2 \
        --dom0-layer "$E2E_IMG/dom0-r43.cpio.gz" --dom0-layer "$E2E_IMG/dom0-gui.cpio.gz" \
        --qdb '/vm-config/qtb-screen 1920x1080' --qdb '/vm-config/qtb-debug 1' \
        --test my-test.sh --file lib-e2e.sh:/bench/lib-e2e.sh \
        --out "$E2E_RUNS/my-test" --timeout 1800

* **QubesDB**: the bench writes what qubesd writes for an AppVM, including
  `/qubes-gui-domain-xid 0`; every `--qdb '/path value'` adds or replaces one
  entry (`/vm-config/qtb-screen`, `/vm-config/qtb-debug`, ...). QEMU's memory
  follows `--mem` and the layers.
* **The test script** is sourced by busybox sh in dom0 once the guest's
  qrexec agent has connected. A minimal one:

      . /bench/lib-e2e.sh
      e2e_xvfb_start 1920x1080
      guest_wait_console 'qtb [0-9.]* session ready' 600    # the image's own log line
      e2e_pause; sleep 30; e2e_unpause
      e2e_guid_start
      e2e_wait_window 'Tor Browser' 120 1000x600            # prints "mapped t=..."; status 1 on timeout
      [ "$(e2e_guid_attach_errors)" = 0 ]
      e2e_shot browser 'Tor Browser'
      e2e_focus 'Tor Browser'; e2e_key ctrl+l; e2e_type 'about:tor'; e2e_key Return
      qrun user 'cat /run/qtb/...'                           # anything over qrexec

  `mark_save NAME` and `e2e_since NAME T` give intervals on dom0's monotonic
  clock; `e2e_result KEY VALUE` writes a line the host finds in
  `results/bench/e2e-results.txt`. `e2e_wait_window NAME SECS MIN KEYS,BUTTONS`
  also waits for the test pattern, `colours:N` for so many colours, and
  `fill:RRGGBB,PERCENT` for a page with that background. `qtb-e2e.sh` is the
  worked example.
* **Before the guest exists**: a script given with `--pre` is sourced in dom0
  before `xl create`, for services the guest calls while it boots.
* **dom0 as the tor qube**: python3 is `/usr/bin/python3` (standard library).
  A qrexec service called by the guest is a file in dom0's `/etc/qubes-rpc/`
  (`--file HOST:/etc/qubes-rpc/NAME`); the bench's policy allows every call.
* **Tracing**: `E2E_GUID_TRACE=1` before `e2e_guid_start` runs guid under
  `vchan-trace.so` and `crash-trace.so` (output in `results/bench/qubes/
  guid.<name>.log` and `guid-stdio.log`); `E2E_XVFB_TRACE=1` before
  `e2e_xvfb_start` runs the X server under `mmap-trace.so` (`xvfb.log`).

## Known limits

* Every time is emulated and depends on the host's load; the bench cannot say
  how long unpause -> window takes on real hardware, only that the sequence
  works and which steps it consists of.
* dom0 is not a Qubes dom0 (list above). In particular no qubesd and not its
  window manager: what `qvm-start-daemon` and a compositor add after the unpause
  is not covered.
* **The guest's kernel can panic here, because QEMU delivers an interrupt twice.**
  "BUG: ENTRY_TRAMPOLINE stack guard page was hit", then "Kernel panic - not
  syncing: Fatal exception in interrupt". With these images and the host's QEMU
  8.2.2 it happened in three of the seven sessions of everyday use (one of them by
  hand), and in none of the other scenarios. The trace shows Xen's callback
  interrupt taken from user mode, and again at the first instructions of its own
  handler, where interrupts are off. The cause is in `helper_vmrun()`;
  `../xen-harness/patches/qemu-svm-injected-intr-once.patch` explains it and mends
  it with one line. Shown with the self-test of the bench, which has nothing of qtb in it, and one
  TCG thread instead of several, which makes the fault frequent
  (`TCG_THREAD=single ../xen-harness/run.sh selftest`, shadow paging): panics with
  this trace in 6 of 8 runs with Ubuntu's QEMU 8.2.2, in 7 of 8 with QEMU 9.2.4 as
  released (but for the harness's patch for HAP), in 0 of 16 with 9.2.4 and the patch.
  Everyday use then ran six times with the mended QEMU without a panic; by itself
  that would be too few runs to prove anything.

  The bench still uses the host's QEMU. `../xen-harness/build-qemu.sh` builds the
  mended one; give its program in `QEMU_BIN` (`../xen-harness/README.md`, "Guest
  kernel panics"). When a kernel panics, the run ends within seconds, as failed, with
  the kernel's words as the failed check `guest-kernel`, and `qtb-e2e.sh` says so. A
  panic with another trace is not explained by this.
* In the experiment the client is a 200-line X program and an `xmessage`; in
  the end-to-end test it is Tor Browser. Of its other windows the application
  menu, the context menu, the shield's panel and a second browser window are
  looked at; submenus, file choosers, printing, notifications, full screen,
  resizing by the frame, the pointer's shape and more than one screen are not.
* One guest; `xl pause` of a guest that was running for seconds. No memory
  ballooning, no suspend, no pause of hours.
* How likely the first grant mapping of an X server fails on real hardware is
  unknown; only the mechanism and the bench's rate were established.
* The release4.3 contrast is one run, and its guest decides when the agent is
  ready for clients by a heuristic (the agent's helper window plus 0.5 s).
* The dom0 daemons of release4.3 were only run in this setup (qrexec calls of
  the tests, qubesdb reads and writes); the bench's self-test certifies the
  base image, not the layer.
* The end-to-end test has no tor, no tor qube of its own (dom0 is the other
  end of the qrexec call) and no policy: the bench allows every call.
* A pause of more than three minutes, and more than one guest at a time, were
  not tried.
