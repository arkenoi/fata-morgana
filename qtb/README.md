# qtb: a launcher OS for Tor Browser on Qubes OS

A Qubes R4.3 guest that does one thing: show Tor Browser as soon as possible
after a click. tor runs in another qube (sys-whonix by default). The guest has
its own kernel, a small static PID 1, Xorg, the Qubes agents and the browser,
and nothing else: no systemd, no udev, no D-Bus, no package manager and, by
default, no network interface.

**Status: prototype. It has never run on a real Qubes system, and it has never
fetched a page through the Tor network.** It was built and tested in a
container and on an emulated Xen bench. How long a click takes on real hardware
is the first thing to measure
([`docs/measure-on-qubes.md`](docs/measure-on-qubes.md)). This tree builds Tor
Browser 16.0.4 and Linux 6.18.71.

## The idea

Booting a small OS quickly is not enough: a cold disposable on R4.3 spends
about 2 s in dom0 before the guest runs its first instruction. So the boot is
taken off the click path altogether.

1. R4.3 can *preload* disposables: it boots one in the background, waits until
   the guest says it is ready, and pauses it.
2. qtb says "ready" only when **Xorg and Tor Browser are already running** and
   the browser has painted its window and gone quiet.
3. A click unpauses that qube, and dom0's GUI daemon connects and shows a
   window that already exists. That is a *pool hit*. A click while no browser
   is waiting is a *miss*: a qube has to boot first.

The stock R4.3 guest cannot do this, because its GUI agent starts Xorg only
after the daemon has connected. qtb uses the agent from Qubes' main branch
(4.4.2, meant for R4.4), which starts it before. The small OS still pays off:
it makes the pool refill quickly, it is what you wait for when the pool is
empty, and it leaves a compromised browser less to use.

Until a human has clicked, the browser cannot reach tor: a gate in the guest
stays shut until the GUI daemon connects.

## What was measured

Guest side, natively from the finished image, in namespaces on a 2.1 GHz Xeon
with 2 CPUs. **Kernel boot, Xen and dom0 are not in these numbers**
([`test/native`](test/native/README.md)).

| | median |
|---|---|
| pool hit: resume after a pause of 10 s, until the guest has announced the window's content to the GUI daemon (paused by two methods) | 3.8 and 4.6 ms (6.7 at most) |
| cold start: PID 1 starts until the browser window is mapped | 0.9 to 1.4 s |
| cold start: PID 1 starts until "ready" (painted and quiet) | 3.0 to 3.4 s |
| window closed until no process is left | 0.14 to 0.17 s |
| memory of all processes, idle / five tabs | 448 / 745 MiB |

What this means for a click: on a pool hit the guest costs almost nothing, and
what remains is dom0's work (launcher, qubesd, starting `qubes-guid`, window
manager). That part was never measured with this guest. On Qubes' CI laptop a
stock R4.3.2 guest that was preloaded needs 1.5 to 3.0 s from the request to a
ready GUI session. That contains the daemon's start and connection and, after
it, the start of Xorg and of a session, which qtb does before the pause. So the
daemon should be connected in less time than that; the window manager's work
comes on top. Below one second in all is plausible; nothing here proves it. The
reasoning is in [`docs/research.md`](docs/research.md).

On the emulated bench (Xen 4.17 in QEMU without hardware virtualisation; its
times mean nothing in absolute terms) the real image went through a pool hit,
a cold start, a three-minute pause, a changed keyboard layout, menus, the
clipboard, a change of the security level and all ways to end a session, with
the real `qubes-guid` 4.3.21 and the real qrexec. In the last campaign 14 of 16
runs passed; the other two ended in a panic of the guest's kernel, which is put
down to a fault of QEMU: with one line of QEMU corrected, 6 of 6 runs passed
([`test/e2e`](test/e2e/README.md)). dom0 is a script there, without qubesd, and
tor is a stand-in. The tests with a real tor end at the SOCKS handshake.
Screenshots: [`docs/evidence`](docs/evidence/README.md).

## What you give up

Read this before you use it.

* **No updates.** The whole guest is a read-only image: Tor Browser and
  NoScript, but also Xorg, Mesa, FFmpeg, the Qubes agents and the kernel. After
  every Tor Browser release you have to rebuild and reinstall it. A rebuild
  takes the current Debian packages; the kernel and the Qubes sources stay at
  the versions pinned in this repository until somebody raises them. The
  launcher reminds you once the browser is more than 30 days old.
* **Downloads stay in the qube and vanish with it.** They can be saved, but
  neither opened nor copied to another qube. Files cannot be brought in
  either, so there is nothing to upload.
* **Each waiting browser holds its full memory**, 2000 MiB by default. 800 MiB
  is the recommended minimum.
* The window is made for one screen size, the one given to the installer. A
  keyboard layout that is changed while a browser is open is not followed.
* No audible sound, no printer, no camera. New Identity works through new
  SOCKS credentials, because the guest has no control port to tor.
* No AppArmor around the browser, and no sdwdate. In exchange the guest has, in
  the default mode, no network interface, and dom0's policy lets it call
  nothing but the relay's service in the tor qube.
* The tor qube starts whenever the pool fills, that is, at boot
  (`--no-autostart` changes this).

Can a page tell this browser from a stock Tor Browser? The project's probe
compares 587 values that a page can read; in the default image only the two that
measure time differ. The lean image (`QTB_LEAN=1`: no WebGL, no H.264) can be
told apart.

## Build and install

On Debian or Ubuntu (the whole build was only tried on Ubuntu 24.04), with root
rights and about 15 GB of disk; it takes about 17 minutes on 4 cores, plus the
downloads:

    export QTB_BUILD=$HOME/qtb-build
    ./fetch.sh                                 # sources, signatures, keys
    sudo QTB_BUILD=$QTB_BUILD ./build.sh --check
    sudo QTB_BUILD=$QTB_BUILD ./build.sh

The result is a bundle in `$QTB_BUILD/dist`. Copying it into dom0, preparing
the tor qube (in a clone first) and installing are described step by step in
[`docs/install.md`](docs/install.md). Nothing is compiled in dom0; it gets two
small Python programs, a menu entry, one policy file, a kernel directory and two
qubes, and `uninstall.sh` removes them. The tor qube gets a small Python relay,
one more SOCKS listener and one rule in tor's AppArmor profile; `torvm/` has its
own uninstaller.

Signatures are checked for the Tor Browser archive, the kernel, the Debian
packages, the Qubes sources (pinned commits) and SecureDrop's address list.

## Test

The tests need more than the build does (package names of Ubuntu 24.04), and
the kernel's need a test kernel:

    sudo apt-get install --no-install-recommends gpg-agent shellcheck \
        busybox-static x11-apps tor apparmor pulseaudio libgtk-3-0t64 \
        desktop-file-utils python3-xlib
    sudo QTB_BUILD=$QTB_BUILD kernel/build.sh qemu
    sudo -E test/run-all.sh            # 22 native suites, about 40 minutes
    sudo -E test/run-all.sh --bench    # also the emulated Xen bench, hours

A suite that cannot run counts as failed; the head of `test/run-all.sh` says
what each needs. Ubuntu starts a tor service with the package; stop it first.

## Where things are

| | |
|---|---|
| [`DESIGN.md`](DESIGN.md) | the specification: every decision and its reason |
| [`docs/research.md`](docs/research.md) | the research report: where start time goes on Qubes, with sources |
| [`docs/install.md`](docs/install.md) | build, install, first run, update, removal, troubleshooting |
| [`docs/measure-on-qubes.md`](docs/measure-on-qubes.md) | what to measure on real hardware, and how |
| [`docs/upstream-notes.md`](docs/upstream-notes.md) | defects found in other projects on the way |
| `fetch.sh`, `build.sh` | download and verify the sources; build everything |
| `kernel/` | guest kernel without modules and initramfs |
| `guest/init`, `guest/agents`, `guest/socks`, `guest/rootfs` | PID 1 and session; Qubes agents and Xorg; the relay to tor; the root image |
| `torvm/` | the tor qube's side of the relay |
| `dom0/` | installer, launcher, policy, measuring tool |
| `test/` | native suites, Xen-in-QEMU bench, end-to-end tests |
