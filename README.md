# Fata Morgana

Disposable Tor Browsers for Qubes OS R4.3 that are already waiting when you
click. Browser and tor are in different qubes, as with Whonix, but this is
built to be fast and convenient, and **it protects you less than Whonix
does**; "Compared with Whonix" below says where. The
[front page](https://github.com/arkenoi/fata-morgana) shows how the parts fit
together. Here are two of them:

* **gvpool**, in this repository: the browsers, in gVisor sandboxes. One
  backend qube holds all of them and keeps one ready and waiting; every
  browser window belongs to a proxy qube of its own, a unikernel with 64 MiB.
* **the tor qube**: [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor),
  a tor client that is a unikernel too, or `sys-whonix`.

    dom0        gvpool-launch -> gvpool-manager -> qubes-guid
                                                      |  GUI protocol, picture (read only)
    gvp-proxy-N Mirage unikernel, one per window -----+
                                                      |  qrexec gvp.Display, picture (writable)
    gvp-backend gvpoold -- gVisor sandbox: X server + Tor Browser
                                                      |  qrexec qtb.SocksMux, from the handout on
    core-tor-u  Mirage unikernel, tor client       ---+
    or sys-whonix  qtb-muxd -> tor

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

A session gets at most 1500 MiB; one that wants more is ended, no other. The
backend has exactly the memory for the number of sessions chosen, without
ballooning, and gvpoold refuses to start more sessions than fit.

## Installing

You need the bundles `gvpool-backend.tar.gz` and `gvpool-dom0.tar.gz` (see
"Building"), and a tor qube with the service `qtb.SocksMux`:

| | `core-tor-u` (qubes-mirage-tor) | `sys-whonix` |
|---|---|---|
| tor | a new client in OCaml that nobody has reviewed; an observer can tell it from the usual one | C tor, as in Tor Browser itself |
| onion sites | **no** | yes |
| circuit display, `NEWNYM` | yes, with `--tor-control` | no; New Identity still works, by new SOCKS names |
| circuits of two browsers | never shared: each browser is a client of its own | not shared, because their SOCKS names differ |
| set up | as its README says; the image has to be built from a version with `qtb.SocksMux`, which release v0.2.0 does not have | as [`torvm/README.md`](https://github.com/arkenoi/fata-morgana/blob/main/qtb/torvm/README.md) in qtb says |
| browsers at once | 30, gvpool's own maximum | 2, until the tor qube allows more: see below |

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
    ./gvpool-dom0/install.sh --template gvp-template --tor sys-whonix
    # or, with the unikernel:
    ./gvpool-dom0/install.sh --template gvp-template --tor core-tor-u --tor-control

`--tor-control` is only for a tor qube that has a control port behind
`qtb.SocksMux`. With `sys-whonix` the browser would wait for it and load
nothing.

It makes `gvp-dvm`, `gvp-backend` and `gvp-proxy-1` to `-3`, a policy file, a
kernel directory for the proxies, `gvpool-manager` (started at login) and the
menu entry "Tor Browser (Fata Morgana)". `--help` lists the options, among
them the number of sessions. Run it again to change something;
`uninstall.sh` removes everything but the template.

| qube | class | memory with 3 sessions |
|---|---|---|
| `gvp-backend` | named disposable of `gvp-dvm`, no netvm | 5456 MiB |
| `gvp-proxy-1` ... `-3` | StandaloneVM with the unikernel as kernel, no netvm | 64 MiB each; 128 MiB for screens over 1920x1080 |

**When something does not work:** `journalctl --user -t gvpool-manager` in
dom0, `/var/log/xen/console/guest-gvp-proxy-1.log`, and in the backend
`journalctl -u gvpool`.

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
* No sound, no camera, no file transfer to other qubes. Downloads are gone
  with the session.
* A clipboard of more than 256000 bytes arrives empty.
* While there is no connection to the tor qube, the window's title begins with
  "Waiting for the tor qube". The browser asks for one every few seconds
  until it is back, but never starts a tor qube that is off: start it, or
  open another browser, which does. Then load the page again. With
  `--tor-control` Tor Browser says so too, in a bar of its own; press its
  button, during the wait or after it, to get the circuit display back.
* The title does not tell whether tor itself is ready. While the unikernel
  still connects to the tor network, pages just take long.
* No support for a GUI qube (sys-gui); the window is shown by dom0.
* dom0's desktop has to read `/etc/xdg/autostart` (Xfce and KDE do; with i3
  start `gvpool-manager` from its configuration).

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

    sudo QTB_IMAGE=/path/to/qtb-root.img ./build.sh

`qtb-root.img` comes from the build of [qtb](https://github.com/arkenoi/fata-morgana/tree/main/qtb)
and contains Tor Browser. The header of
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
| manager and launcher in dom0 | `test/manager.py` (1) | R4.3's client library, simulated qubesd |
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

Not tested, because it needs a real system: `install.sh` against a real
qubesd, the systemd unit in a real template, the kernel that Qubes gives the
backend, real tor (with neither tor qube), several monitors, suspend and resume, and all timings on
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

From a click to the window, dom0's part comes on top: qubes-guid has to start
and connect. On the emulated Xen all of it takes 3 to 4 s, most of which is
the emulation; what it is on real hardware is not known.

`docs/design.md` describes how the parts work together.
