# Fata Morgana

Disposable Tor Browsers for Qubes OS R4.3 that are already waiting when you
click. In the menu there is one disposable qube, **`fata-morgana`**, with one
shortcut, **Tor Browser**. Each click makes a new instance: a window, a qube
that shows it, a browser that nobody has used, and a tor of its own. Closing
the window ends all four. The
[front page](https://github.com/arkenoi/fata-morgana) shows how the parts fit
together.

Browser and tor are in different qubes, as with Whonix, but this is built to
be fast and convenient, and **it protects you less than Whonix does**;
"Compared with Whonix" below says where. It has three parts:

* **the GUI proxy**, `fata-morgana`: a unikernel with 64 MiB, one disposable
  per window. The browser does not run in it; it only shows its picture.
* **the backend**, `gvp-backend`: one qube for all browsers, each in a gVisor
  sandbox. It keeps one ready and waiting.
* **tor**: a disposable for each browser, the unikernel of
  [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor), or one tor
  qube for all, for instance `sys-whonix`.

    dom0          menu: fata-morgana / Tor Browser        qubes-guid
                    |  qvm-run --dispvm, qubes.StartApp      |  GUI protocol, picture (read only)
    disp1234      Mirage unikernel, one per window ----------+
                    |  qrexec gvp.Display, picture (writable)
    gvp-backend   gvpoold -- gVisor sandbox: X server + Tor Browser
                    |  qrexec qtb.SocksMux, from the handout on
    disp5678      Mirage unikernel, tor client, one per browser
                  or sys-whonix: qtb-muxd -> tor

**It has never run on a real Qubes system.** What has been tested, and where,
is under "Tests" below.

## What a session is

1. Every browser is started from nothing, never from a checkpoint, so no two
   share random numbers, keys or memory.
2. A waiting browser is frozen and has no way to tor. Both change when its
   window is given out.
3. A browser is given out once. When it is closed, its sandbox and its proxy
   are gone.
4. When the last browser that was used is closed, the backend qube is shut
   down and started again. Until that is done (one start of a qube plus one
   of a browser), a click has to wait.
5. With `--own-tor`, a new tor starts at the moment the browser is given out,
   and is gone with it. The window is there at once, but the first page has to
   wait until that tor has started and fetched the list of relays.

When there can be no further browser, a small empty window says why in its
title.

A session gets at most 1500 MiB; one that wants more is ended, no other. The
backend has exactly the memory for the number of sessions chosen, without
ballooning, and gvpoold refuses to start more sessions than fit.

## Files

**Into an open browser:** `qvm-copy` (or "Copy to other qube" in the file
manager) in any qube, and choose the window's `disp1234` as the target. The
files are then in `/home/user/QubesIncoming/<qube>`, where the browser's upload
dialog finds them. dom0 asks as for any other qube.

**Out of it:** when a download is complete, a strip at the lower edge of the
window names it. "Send to qube..." there makes dom0 ask for the target, and
the file lands in that qube's `QubesIncoming` as after `qvm-copy`. "Close" removes
the line, not the file.

* Only files directly in the folder `Downloads` are offered, one at a time.
* 256 MiB may be copied into one session. Its files are in its 1500 MiB of
  memory, downloads too.
* Names must be UTF-8, and symbolic links are not taken.
* Everything is gone when the window is closed. A download that has not been
  sent is not asked about.

Uploading a file is as revealing as it is anywhere else: Tor hides your
address, not what is written in a document.

## Installing

You need the bundles `gvpool-backend.tar.gz` and `gvpool-dom0.tar.gz` (see
"Building"), and one of these for tor:

| | `--own-tor NETVM` | `--tor core-tor-u` | `--tor sys-whonix` |
|---|---|---|---|
| tor | the client of qubes-mirage-tor in OCaml that nobody has reviewed; an observer can tell it from the usual one | the same | C tor, as in Tor Browser itself |
| for each browser | a tor qube of its own, 96 MiB | a client of its own in one qube: own circuits, the same guard | own circuits, because the SOCKS names differ |
| entry guard | **a new one each time**, unless `--tor-guard` names one | stays until the qube is restarted, or pinned | kept for months |
| first page | after a start of tor | at once | at once |
| onion sites | **no** | **no** | yes |
| circuit display, `NEWNYM` | yes | yes, with `--tor-control` | no; New Identity still works, by new SOCKS names |
| set up | nothing: a disposable template `gvp-tor` is made | as its README says; the image has to be built from a version with `qtb.SocksMux`, which release v0.2.0 does not have | as [`torvm/README.md`](https://github.com/arkenoi/fata-morgana/blob/main/qtb/torvm/README.md) in qtb says |
| browsers at once | 30, gvpool's own maximum | 30 | 2, until the tor qube allows more: see below |

**About the guard.** The guard sees your address. Who runs a few of the
relays that can be one gets to see many of your sessions sooner if each picks
at random. C tor keeps one for months for that reason. A disposable has nothing
to keep it in, so name one, with `--tor-guard` and its fingerprint (40 hex
digits); an open browser's tor says which one it has:

    qvm-run --pass-io --no-gui --service disp5678 liteqube.TorStatus

A guard that is named is never replaced: when it goes away, no page loads
until you name another.

For anonymity that matters take `sys-whonix`. It lets a qube have two
browsers; for more, write the number into the file `sessions` beside
`qtb-muxd`, in dom0:

    qvm-run -u root sys-whonix 'echo 30 > /usr/local/lib/qtb/sessions'

**1. The template.** In dom0; the minimal one leaves the most memory for
browsers:

    qvm-template install debian-13-minimal
    qvm-clone debian-13-minimal gvp-template

Copy the backend bundle into it from the qube where you built it, here called
`BUILD` (`qvm-copy gvpool-backend.tar.gz`, target `gvp-template`), then in dom0:

    qvm-run -u root --pass-io gvp-template 'tar -C /var/tmp -xzf /home/user/QubesIncoming/BUILD/gvpool-backend.tar.gz && sh /var/tmp/gvpool-backend/install.sh && rm -r /var/tmp/gvpool-backend'
    qvm-shutdown --wait gvp-template

**2. dom0.** `DIR` is the directory of the bundles in `BUILD`:

    qvm-run --pass-io BUILD 'cat DIR/gvpool-dom0.tar.gz' > gvpool-dom0.tar.gz
    sha256sum gvpool-dom0.tar.gz      # compare with dist/SHA256SUMS
    tar -xzf gvpool-dom0.tar.gz
    # NETVM: the qube that tor reaches the network through, such as sys-firewall
    ./gvpool-dom0/install.sh --template gvp-template --own-tor NETVM
    # or with one tor qube for all:
    ./gvpool-dom0/install.sh --template gvp-template --tor sys-whonix
    ./gvpool-dom0/install.sh --template gvp-template --tor core-tor-u --tor-control

`--tor-control` is only for a tor qube that has a control port behind
`qtb.SocksMux`. With `sys-whonix` the browser would wait for it and load
nothing.

It makes the qubes below, a policy file, the kernels for the unikernels and
`gvpool-manager`, which is started at login and starts the backend again after
its end. `--help` lists the options, among them the number of sessions. Run it
again to change something; that also replaces the fixed proxy qubes
`gvp-proxy-1`... of the first version. `uninstall.sh` removes everything but
the template.

| qube | class | in the menu | memory with 3 sessions |
|---|---|---|---|
| `fata-morgana` | disposable template of the proxies, no netvm | **yes: Tor Browser** | 64 MiB for each window and one started in advance (`--preload`); 128 MiB for screens over 1920x1080 |
| `gvp-tor` | disposable template of the tor qubes, with `--own-tor` | no | 96 MiB for each open browser |
| `gvp-backend` | named disposable of `gvp-dvm`, no netvm | no | 5456 MiB |

**When something does not work:** `journalctl --user -t gvpool-manager` in
dom0, `/var/log/xen/console/guest-disp1234.log` for a proxy or a tor qube, and
in the backend `journalctl -u gvpool`.

**Updates.** Tor Browser does not update itself here: build new bundles, run
`install.sh` in the template and shut the template and the backend down. The
backend's kernel comes from dom0; gVisor's version is pinned in `build.sh`. The
proxy's libraries are pinned there too; for newer ones, put new commits into
`OPAM_REPO` and `OVERLAYS` and run `./build.sh lock`.

## Limits

* One Qubes window per session. Further windows of the browser lie on top of
  each other in it; menus and dialogs are drawn inside it.
* A window can be no larger than the screens were together when the backend
  was started. After connecting a larger monitor, close all browsers once.
* No sound, no camera, no printer.
* A clipboard of more than 256000 bytes arrives empty.
* While there is no connection to the tor qube, the window's title begins with
  "Waiting for the tor qube". The browser asks for one every few seconds
  until it is back. With `--own-tor` that starts a new one; one tor qube for
  all is never started by this when it is off: start it, or open another
  browser, which does. Then load the page again. With a control port Tor
  Browser says so too, in a bar of its own; press its
  button, during the wait or after it, to get the circuit display back.
* The title does not tell whether tor itself is ready. While the unikernel
  still connects to the tor network, pages just take long.
* After a crash of the backend its windows stay, frozen. Closing one ends it
  after 15 seconds.
* No support for a GUI qube (sys-gui); the window is shown by dom0.
* dom0's desktop has to read `/etc/xdg/autostart` (Xfce and KDE do; with i3
  start `gvpool-manager` from its configuration). Without it the first click
  starts the backend and waits for it.

## Compared with Whonix

What is the same: the browser's qube has no network, only a line to the tor
qube, so a browser that is taken over does not learn your address from it.

What is weaker:

* All browsers are in one qube, held apart by gVisor and not by Xen (next
  section). In Whonix, each disposable is a qube.
* Whonix's workstation is hardened and maintained by a team and used by many
  people. This is an experiment that has never run on a real Qubes system.
* With the unikernel as tor qube, anonymity itself rests on an unreviewed
  tor client. Its traffic differs from that of C tor.
* No Tor Browser updates by themselves: an old browser stays old until you
  build new bundles.

This project is not connected with Whonix or the Tor Project.

## Security compared with a disposable per browser

* A web page that takes over the browser is inside gVisor: its system calls
  are answered by gVisor's own kernel. In the backend qube that one is an
  ordinary process: with a user id that no other session has, in namespaces
  of its own, without network, behind a seccomp filter, and unable to write to
  the image that all sessions share. **Behind it is one Linux kernel for all
  open browsers: a hole in that, reachable through the filter, gives access
  to every one of them.** With one qube per browser it would take a hole in
  Xen.
* The backend cannot reach dom0's GUI daemon. A proxy reads its messages,
  checks each and writes new ones. It never looks at the picture.
* The backend has no network. Its only way out is the policy's single line to
  the tor qube, and a waiting session does not have even that.
* The proxies are OCaml without an operating system. They hold no secrets and
  see what is typed into their own browser, nothing else.

If one browser compromising another matters more to you than memory, use one
disposable per browser.

## Building

    sudo QTB_IMAGE=/path/to/qtb-root.img TOR_KERNEL=/path/to/qubes-tor.xen ./build.sh

`qtb-root.img` comes from the build of
[qtb](https://github.com/arkenoi/fata-morgana/tree/main/qtb) and contains Tor Browser. `qubes-tor.xen`
is the image of qubes-mirage-tor, built from a version with `qtb.SocksMux`; it
can be left out, and then there is no `--own-tor`. The header of
`build.sh` lists what else the machine needs. The result is in
`~/.cache/gvpool-build/dist`.

## Tests

| what | how | where |
|---|---|---|
| message formats, limits, rectangles | `cargo test` in `backend/` | anywhere |
| daily use of the real browser: typing, layouts, clipboard, menus, resizing, full screen, closing | `sudo test/local.sh everyday` | real gVisor, simulated proxy |
| circuit display, new circuit, New Identity, with the code of the tor unikernel and a played tor network | `sudo TOR_MUXD=... test/local.sh control` | the same |
| the tor qube is off, comes, goes with a page open, comes back | `sudo TOR_MUXD=... test/local.sh restart`, and `restart plain` without a control port | the same |
| every picture after hundreds of resizes | `sudo test/local.sh pattern 300` | the same |
| files in and out: checksum, limits, refusal, a second attempt, the strip in a resized window | `sudo test/local.sh files` | the same, with a small program in place of the browser |
| manager in dom0 | `test/manager.py` (1) | R4.3's client library, simulated qubesd |
| installers | `sudo test/install.py` (1) | R4.3's `qvm-*` tools, simulated qubesd |
| policy | `test/install.py PolicyTest` (1) | R4.3's policy parser |
| everything together: two proxies, two sessions, handout, input, resizing, page loads, a program that takes all memory it can get, a user of its own for every sandbox, dom0's daemon restarted, the end | `test/bench/run.sh` (2) | Xen in QEMU with R4.3's qubes-guid, qrexec and qubesdb |
| the tor unikernel's service through qrexec, before it has a tor network | `TOR_KERNEL=... test/bench/tor.sh` (2) | the same Xen, without a network |

(1) with `PYTHONPATH` leading to R4.3's `qubes-core-admin-client` and
`qubes-core-qrexec`, and to `xcffib` and `python-xlib`. (2) needs qtb's bench,
looked for in `../fata-morgana/qtb` unless `QTB` says otherwise, and
`test/bench/mk-image.sh`. In place of the browser it shows a still
picture, which can be compared exactly; `--scenario browser` shows Tor Browser
and takes a quarter of an hour. `--scenario browser2`, with two of them, has
not been seen through to its end: the emulator is too slow for it, and once
the emulated Xen crashed.

[`docs/testing.md`](docs/testing.md) has every command from an empty machine
to the checks on a real Qubes system.

**Not run since the proxies became disposables:** the proxy as a real
unikernel, `test/local.sh` other than `files`, and the bench, all of which need
qtb. `files` ran with real gVisor, but in a small image of the host's programs,
not in qtb's. The proxy's
code has been compiled and run only against stand-ins for Mirage's Xen and
Qubes libraries, and the installers and the manager only against stand-ins for
R4.3's tools. The new policy has not been through R4.3's parser.

Not tested, because it needs a real system: the menu entry, `qvm-run --dispvm`
and preloading with a unikernel, a tor disposable for each call,
`install.sh` against a real
qubesd, the systemd unit in a real template, the kernel that Qubes gives the
backend, real tor (with neither tor qube), files to and from a real qube (their
format is written from knowledge of Qubes' `qfile-agent` and `qfile-unpacker`, not
checked against them), several monitors, suspend and resume, and all timings on
real Xen. The clipboard is tested up to the bridge, not through dom0.

Measured with real gVisor on a 4-core cloud machine **without Xen**, with a
stand-in for tor on the same machine:

| | |
|---|---|
| preparing a browser, in the background | 4.5 to 7 s, 5 s of CPU time |
| first picture of a waiting browser after the handout | 9 ms |
| page title after the first key of the address | 0.7 to 1.2 s |
| answer to a resize | 4 to 20 ms |
| memory of one browser, idle | about 370 to 400 MiB with one tab, 570 to 600 MiB with four (*) |

(*) 330 and 530 MiB were measured before each session got its own copy of the
browser's data; the copy added 36 to 67 MiB in the pattern scenario on Xen.

From a click to the window, dom0's part comes on top: a disposable that was
started in advance is resumed, or a new one starts, and qubes-guid has to start
and connect. On the emulated Xen all of it takes 3 to 4 s, most of which is
the emulation; what it is on real hardware is not known.

`docs/design.md` describes how the parts work together.
