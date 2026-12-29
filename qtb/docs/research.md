# qtb research report: how fast a Tor Browser launcher qube can start on Qubes OS R4.3

This report gives the evidence behind `DESIGN.md`: what is known about the start time of a
single-purpose Tor Browser qube on Qubes OS R4.3 (Xen 4.19, PVH guest, tor in another qube,
working qrexec and GUI agent). It draws on a source review of Qubes, Xen, Linux, Xorg and Tor
Browser, on published measurements, on a verification pass over both, and on local experiments.

Nothing in this project has run on a real Qubes machine. Every timing of qtb itself is either
missing, was taken in an emulator, or was taken natively in a container without Xen. Section 11
lists what remains unmeasured.

## Results in one page

**The question.** How soon after a click can a qube that does nothing but show Tor Browser be on
the screen of a Qubes R4.3 system, with tor in another qube? And what does a small operating
system of its own contribute to that?

**The answer.** Take the boot off the click path. About 2 s of a cold start on R4.3.2 pass in
dom0 before the guest runs its first instruction, and a guest can shorten only a part of them.
R4.3 can already *preload* disposables: it boots one in the background and pauses it when the
guest says that it is ready. qtb's guest says so when Xorg and Tor Browser run, the window is
painted and the browser has gone quiet. A click then unpauses a qube whose window exists. This
needs the GUI agent of the R4.4 branch in the guest: it starts Xorg before dom0's GUI daemon
connects, the R4.3 agent only afterwards [source reading; sections 2 to 4].

**What a click still costs.** The guest: a few milliseconds. dom0: the launcher, qubesd,
`qvm-start-daemon`, `qubes-guid` and the window manager. This share is unknown. The project had
no Qubes machine, the emulated bench has no qubesd and no `qvm-start-daemon`, and no published
figure isolates these steps (section 10.1).

| What | Figure | Kind |
|---|---|---|
| Stock R4.3.2, cold disposable: request to first service return (Debian, Fedora, Whonix template) | 6.98, 8.70, 9.86 s | published, i3-1315U laptop of the Qubes CI |
| of that, in dom0 before the guest runs | 2.0-2.3 s | published, derived |
| Stock R4.3.2, pool hit: request to GUI session ready (17 first iterations) | 1.5-3.0 s | published, same laptop |
| qtb, pool hit, the guest's share: end of the pause to the window's content announced to the GUI daemon | median 3.8 and 4.6 ms, at most 6.7 (18 runs, pause of 10 s) | native |
| qtb, cold start: first line of PID 1 to the mapped window; to "ready" | 0.94-1.35 s; 3.0-3.4 s | native; without domain build, kernel boot and dom0 |
| qtb, cold start: domain build and kernel boot | unknown | |
| qtb launcher: process start to its request at qubesd's socket | 10 ms | native, not dom0, stand-in for qubesd |
| Bench: `xl unpause` to content in dom0 through the real `qubes-guid`; cold start on the same bench | 3.2-6.2 s; 89 and 91 s | emulated: shows that the sequence works, not how long it takes |
| All processes and tmpfs of the guest, idle; with five tabs | 448 MiB; 745 MiB | native |

[published measurement, sections 2 and 4; measured here, native container and emulated, sections
4, 7 and 10]

**The strongest honest statement about a click.** On a machine like that laptop everything up to
the GUI daemon's connection should take less than the 1.5 to 3.0 s of a stock pool hit, because
that figure also contains an Xorg and a session start, which qtb does before the pause. A
visible window in less than one second is plausible. Neither is shown by a measurement
[inference]. What would refute it: a median "click -> window content" of `qtb-bench hit -n 10`
inside or above that range on such a machine; windows that stay blank; the R4.4 agent failing
against the real R4.3 dom0; pool members paused before their window is painted.

**What the small system contributes.** To a pool hit, next to nothing: a stock template with
the R4.4 agent and a `qubes.WaitForRunningSystem` that waits for the browser should hit as fast
[inference; not tried]. It matters when the pool is empty and while it refills: no kernel to
decompress and one disk less for dom0, no initramfs, no systemd, a browser started within 0.05
to 0.24 s of PID 1 [measured here, native container]. A stock guest needs 4.5 to 7.0 s from its
start to the qrexec agent alone [published measurement]. It also leaves a compromised browser
less to use: no network interface, and a policy that allows it no service but the way to tor.

**What helped, natively:** a profile seeded at build time, 0.5 to 0.7 s (40 %) off the time to
the window; a keymap compiled at build time, 10 ms per Xorg start.

**What did not help, or was not worth it:**

- Reading the browser's files ahead (574 MiB, lean image 293): the window of a cold start came
  0.17 s earlier with the lean image, with no clear difference with the default one, on a disk of
  1.8 GiB/s. It stays on and can be switched off.
- Compressing the image: lz4hc saves 41 % of the size and costs 0.12 to 0.16 s to the window. It
  wins only on slow storage (2.0 against 3.1 s at 150 MB/s). zstd was never faster. Off.
- Calling the browser ready after two quiet intervals of 250 ms instead of four: 0.5 s less
  preparation, but too early in 6 of 18 starts, and in 15 of 18 of an earlier series, in a model
  of a faster CPU.
- Less memory than 700 MiB per qube: at 600 MiB the browser thrashes and tabs fail to load in 2
  of 3 runs, at 500 it stops responding. The default is 2000 MiB, held by every waiting qube.
- One spare browser process instead of three: 13 MiB. `mitigations=off` or `quiet` for the
  kernel: no effect that could be repeated (emulated).
- Refilling the pool at once after a click: slower hits in every published pair of tests.
- Save and restore, Xen's VM fork, hibernation, process checkpoints: absent from R4.3 or slower,
  and one image resumed many times duplicates the state of its random generators.

[measured here, native container unless marked; published measurement and source reading for the
last two; sections 3 to 7]

**What a real machine has to show first,** in this order: that dom0 and Xen 4.19 boot this
kernel and image; that dom0's GUI daemon and window manager show the preloaded window, and not
a blank one; the time from click to content; that the browser goes quiet before it is paused
(`session ready quiesced=1`); how much memory a paused qube needs. `docs/measure-on-qubes.md`
has the commands.

**State of the prototype (2026-12-25).** The finished images ran on the bench as Xen PVH guests:
20 runs passed every check, 18 of them pool hits (pauses of 10 and 180 s, a keyboard layout
changed during the pause, both qrexec modes, the lean image, menus, a second window, the
clipboard, a change of the security level) and two cold starts. Two more runs ended in a
panic of the guest's kernel that is a fault of QEMU [measured here, emulated;
`test/e2e/README.md`]. dom0 there is a script: no qubesd, no `qvm-start-daemon`, Xvfb as the
screen, a SOCKS stub in place of tor, no real qrexec policy. No page was ever fetched through the
Tor network: the tests with a real tor end at the SOCKS handshake, because it had no network
[measured here, native container; `torvm/README.md`, `guest/socks/README.md`].

## Conventions

Each factual statement carries one of five evidence classes in square brackets, usually with its
source:

- **published measurement**: someone else's number, with machine, release and a link or openQA
  job number.
- **source reading**: derived from code or project documentation; repository, version, file and
  line.
- **measured here, native container**: run for this project natively in a Linux container on a
  shared x86-64 host, without Xen.
- **measured here, emulated**: run on the bench, which is QEMU without hardware virtualisation,
  or Xen 4.17 inside that QEMU.
- **inference**: concluded from the other classes, not observed.

A tag covers the text since the previous tag in the same paragraph, list item or table.
"Unverified" marks what the verification pass could not check.

Emulated timings are not Qubes timings. They support only A/B statements under identical
conditions. Within one session single bench runs spread by about +-15 % (maximum over minimum
1.34 in the kernel experiments of section 6.6), with rare large outliers, so differences below
about 30 % between single runs mean nothing. Between sessions on the shared host the same
interval moved by a factor of up to 1.8 within an hour (GUI daemon start to window mapped:
median 1.365 s in one set of five boots, 2.420 s in a later set; `xl unpause` 0.238 s against
0.411 s), so only runs of one set compare [measured here, emulated; `test/e2e/README.md`].

Citations give repository, path and lines. Unless marked otherwise, qubes-core-admin (4.3.55),
qubes-core-admin-client (4.3.36), qubes-gui-agent-linux (4.3.22), qubes-gui-daemon (4.3.21),
qubes-core-qrexec (4.3.15) and qubes-core-agent-linux (4.3.48) are cited at their `release4.3`
heads, and "main" is the 4.4.x head; xen is upstream stable-4.19, linux v6.18.71, xorg-server
21.1.16 and tor-browser the tag `tor-browser-153.9.0esr-16.0-1-build2`. Section 12 lists the
other repositories. The baseline job 209525 ran qubes-core-dom0 4.3.55, qubes-core-admin-client
4.3.36, qubes-core-qrexec 4.3.15 and, in its templates, qubes-core-agent 4.3.48, which are the
versions cited, but qubes-gui-daemon 4.3.20 and qubes-gui-agent 4.3.21, one release behind the
cited heads. `gui-agent/vmside.c` is identical in 4.3.21 and 4.3.22, and the statements cited
from `gui-daemon/xside.c` stand 28 lines earlier in 4.3.20 (the Expose handler cited in section
4.6, 2554-2558, 15 lines earlier) with the same content [published measurement: package lists
of openQA jobs 209525 and 209519; source reading: tags v4.3.20 of qubes-gui-daemon and v4.3.21
of qubes-gui-agent-linux]. The release4.3 heads were not diffed against the packages on the
R4.3.2 ISO. GitHub, Google Groups and patchew pages were read in summarised form, so wording
quoted from them is second-hand. The GitHub issue and pull-request pages could not be opened at
all in the verification pass, so the figures and dates taken from them (qubes-core-admin pull
requests 757 and 760, qubes-gui-agent-linux pull request 251, qubes-issues 2253, 8228, 8551,
10143, 10420 and 10443) are unverified.

## 1. Findings and their evidence

By design the time a user waits comes down to "unpause a qube and attach a GUI daemon". The
guest's part of that is a few milliseconds [measured here, native container]; dom0's part has
only an upper bound up to the daemon's connection, derived from stock guests (section 10.1); a
click-to-window time has not been measured. It takes moving the whole start (domain creation,
kernel boot, Xorg, browser start-up) off the click path with the preloaded disposables of R4.3.
A smaller guest does not get there by itself: on stock R4.3.2 about 2 s of a cold start passes
in dom0 before the guest runs at all [published measurement, derived; section 2.3].

- **Baseline.** On the Qubes CI laptop (i3-1315U, R4.3.2) a cold stock disposable needs 6.98 s
  (debian-13-xfce) to 9.86 s (whonix-workstation-18) from request to first service return, and
  8.16 s to 10.84 s until its GUI session is ready. Of this, about 2.0-2.3 s passes in dom0
  before the guest's first instruction and 4.5-7.0 s in the guest until qrexec connects
  [published measurement: openQA job 209525, section 2].
- **Mechanism.** Preloaded disposables are the only mechanism in R4.3 that takes creation and
  boot off the click path while every instance is still booted separately. Save/restore, Xen VM
  fork, hibernation and process checkpointing are absent from Qubes builds, slower, or resume
  one memory image several times, which duplicates random-generator state and address-space
  layout across browser instances [source reading and inference, section 3].
- **The guest decides what is paused.** dom0 pauses a preload when the guest's
  `qubes.WaitForRunningSystem` service returns. A guest that returns only once Xorg is up and
  the browser window is painted is paused with a running browser [source reading for the pause,
  section 4.1; inference for the consequence, section 4.5].
- **The GUI agent's start order decides whether that is possible.** The R4.3 agent starts Xorg
  only after dom0's GUI daemon has connected, and dom0 starts no daemon for an unused preload.
  The 4.4 agent starts Xorg first. With stock guests the first GUI call on a pool hit takes
  1.45-2.91 s on R4.3.2 over the 17 published first iterations of jobs 209525 and 206382
  (1.52-2.61 s in job 209525 alone, whose ninth GUI preload test failed when a pool hit did not
  return within 60 s) and 0.077-0.309 s on R4.4 [published measurement: first iterations of
  openQA jobs 209525, 206382 and 208129, same machine]. qtb runs the 4.4 agent in an R4.3 guest.
  By source reading it is compatible with the R4.3 daemon and an already mapped window is
  announced without any qrexec call (section 4.6). On the bench this has been run: a window
  mapped and painted before any daemon existed was shown pixel-exact by `qubes-guid` 4.3.21
  connecting to agent 4.4.2 after a pause, in 5 of 5 boots and once after a 181 s pause
  (protocol 1.8 negotiated; stand-in X client, Xvfb as dom0's X server started with
  `-dumbSched`, no qubesd and no `qvm-start-daemon`). Since then the same pair has shown Tor
  Browser from the finished images in all 20 completed runs, 18 of them pool hits with pauses of
  10 and 180 s; two further runs ended in a panic of the guest's kernel caused by QEMU [measured
  here, emulated; `test/e2e/README.md`]. Two conditions came out of it: a window
  created before the agent's status file reads `started` is never announced, and with the X
  server's default scheduler 2 of 5 boots showed a blank window after a failed first grant
  mapping in dom0 [measured here, emulated]. It has not been run on a real R4.3 dom0.
- **Guest.** Qubes needs three daemons in the guest (qrexec-agent, qubesdb-daemon, qubes-gui
  with Xorg), five Xen character devices, a few RPC services and `/sbin/poweroff`. systemd,
  udev, PAM, a D-Bus daemon and Python are avoidable [inference from source reading, section
  5.5]. The real Qubes vchan, qubesdb and qrexec code runs in such a guest on the bench
  [measured here, emulated].
- **Kernel.** A module-less kernel handed to dom0 as an uncompressed ELF removes kernel
  decompression from dom0's domain build, the initramfs and the modules disk. One patch removes
  a timer calibration loop that costs about 100,000 VM exits per boot; the same line exists in
  the Edera kernel tree. Fixed memory avoids populate-on-demand [source reading; measured here,
  emulated; section 6].
- **Browser.** Tor Browser 16.0.4 runs without tor, control port, session bus or window manager
  as `./firefox.real` without arguments and with `TOR_PROVIDER=none`; the default portable
  profile is used because `TorBrowser/Data` is made writable by a tmpfs overlay (`DESIGN.md`
  section 5). A seeded profile cuts start-up CPU by about 40 % (1.35-1.39 against 2.18-2.35
  CPU-s to first paint); a warm start reached a mapped window in about 1.1 s in the probe, in
  0.98 s (0.94-1.04, seven runs) from the finished image, and 1.06 s (0.96-1.22, nine runs)
  after the start of PID 1 with the image's own init, X server and agent [measured here, native
  container, section 7]. With preloading this is paid before the click.
- **Tor.** A unix-socket SOCKS endpoint carried over qrexec keeps the guest free of an IP stack.
  One qrexec call per connection costs 16.9-22.6 ms in the CI's sequential echo test on another
  machine [published measurement, section 2.4]. It should stall while qubesd is busy, because
  every call needs a policy decision that queries qubesd's single event loop [inference from
  source reading, section 8.3]. One long-lived multiplexed call needs no policy decision after
  set-up [source reading, section 8.3]. It works over a real vchan and qrexec 4.3.15 on the
  bench, one call from boot to the end of the session and across the pause [measured here,
  emulated; `test/e2e/README.md`]; what it costs on hardware is unmeasured. The relay alone
  added 0.5 to 0.8 ms per new connection in two runs [measured here, native container, without
  Xen or qrexec; section 8].
- **Not known.** The click-to-window time of this design, the behaviour of the 4.4 agent
  against the R4.3 daemon on a real dom0 (on the bench the pair works, see above), whether the
  first window can come up blank there, whether the custom kernel boots on Xen 4.19, and how
  small a real guest's `memory` can be (natively the browser, X server, agents and tmpfs held
  448 MiB when ready [measured here, native container]; section 11). No total is offered.

## 2. Where start time goes on stock R4.3.2

A cold start is a serial chain in the single-threaded qubesd followed by a guest boot. On the
CI laptop dom0 takes about 2.0-2.3 s before the guest executes, and the stock guest 4.5-7.0 s
more until its qrexec agent connects. A custom guest can shrink the second part and a share of
the first (kernel decompression, disks); it cannot shorten the chain itself.

### 2.1 The chain in qubesd and the GUI chain

`QubesVM.start()` runs, under the qube's startup lock and one after another: storage
verification, start of the netvm if it is down (line 1468), the memory request to qmemman
(1474), storage start (1477), the libvirt definition (1494), `createWithFlags(START_PAUSED)`
(1496), start of the per-domain qubesdb daemon (1552), resume (1566), start of the qrexec
daemon (1576) and the `domain-start` event (1579). Only the storage steps fan out across
volumes. `createWithFlags` is called synchronously in qubesd's one event loop, so no other
request progresses while libxl builds a domain [source reading: qubes-core-admin
qubes/vm/qubesvm.py:1397-1600, qubes/storage/__init__.py:761-775,832-847]. The qrexec daemon
waits for the guest's agent only if the qube has feature `qrexec`; the wait is a xenstore watch,
not a poll [source reading: qubes-core-admin qubes/vm/qubesvm.py:2155-2211; qubes-core-qrexec
daemon/qrexec-daemon.c:289-410, libqrexec/vchan_timeout.c:8-60; qubes-core-vchan-xen
vchan/init.c:202].

`qvm-start-daemon` spawns `qubes-guid` on `domain-start`, that is, after the guest's qrexec
agent has connected, and returns early for a preload. On `domain-start` it makes 14 to 26
uncached feature lookups before the spawn: `gui`, `rpc-clipboard`, and 12 GUI options, each
looked up on the qube and, if unset, on the GUI qube. After the spawn it checks
`no-monitor-layout` and runs `xrandr -q` for `qubes.SetMonitorLayout`. On a pool hit the order
differs: the handler of `property-reset:is_preload` runs `xrandr -q` first, synchronously, then
the same lookups and the spawn [source reading: qubes-core-admin-client
qubesadmin/tools/qvm_start_daemon.py:111-131,198-215,553-602,651-683,717-755,898-927,988-1009].
`qubes-guid` connects as vchan client to (domid, 6000) and, when it runs in dom0, writes the
output of `setxkbmap -print` to the qube's `/qubes-keyboard` with `qubesdb-write` through
`system()`. It then negotiates the protocol version and sends the X configuration [source
reading: qubes-gui-daemon gui-daemon/xside.c:5067,5107-5127]. The R4.3 guest agent creates the
vchan server, waits for the daemon, completes the handshake and only then starts Xorg [source
reading: qubes-gui-agent-linux gui-agent/vmside.c:2729-2759]. dom0 then calls
`qubes.SetMonitorLayout`; a failure is only logged [source reading:
qvm_start_daemon.py:553-602]. On R4.3 with the stock agent, Xorg and every X client therefore
start after dom0's GUI daemon exists.

### 2.2 Published cold-start numbers

All rows: openQA worker hw7 (Star Labs StarBook, i3-1315U, 16 GB, NVMe, LVM thin pool), R4.3.2
with updates from the testing repository (qubes-core-dom0 4.3.55; the stable repository carried
4.3.53 on 2026-12-24), Xen 4.19.6, guest kernel 6.18.68, netvm none, qube memory 400 MiB with
maxmem 4000 MiB (whonix-workstation-18: 500 and 5000 MiB), 2 vCPUs, means over 12 iterations.
Guests boot with non-default kernel options (`xen_scrub_pages=0
systemd.journald.forward_to_console=1 systemd.journald.max_level_console=debug
sysctl.vm.mem_profiling=1` added to the default `swiotlb=2048`) [published measurement: the
`kernelopts` field of the result file; source reading: qubes-core-admin qubes/config.py:74].
Console forwarding and allocation profiling add work and `xen_scrub_pages=0` removes some, so
guest-side times are probably upper bounds; the size of the effect is unmeasured [inference].
The job as a whole has result "failed" and lacks two preload tests, both of which failed on a
pool hit: in the debian-13-xfce GUI test with a pool of 6, `qubes.WaitForSession` on a preloaded
disposable did not return within 60 s in iteration 11; in the whonix-workstation-18 non-GUI test
with a pool of 4, `qubes.WaitForRunningSystem` on a preloaded disposable failed in iteration 3
with output `degraded` [published measurement:
<https://openqa.qubes-os.org/tests/209525/file/system_tests-tests-qubes.tests.integ.dispvm_perf.log>].
The rows come from tests that ran.

| Template | start stage | request to first service return | until `qubes.WaitForSession` returns | published total | published total, GUI test |
|---|---|---|---|---|---|
| debian-13-xfce | 6.143 s | 6.98 s | 8.16 s | 7.782 s | 9.002 s |
| fedora-44-xfce | 7.562 s | 8.70 s | 9.99 s | 9.532 s | 10.900 s |
| whonix-workstation-18 | 8.835 s | 9.86 s | 10.84 s | 10.784 s | 11.856 s |

The published totals include 0.80-1.02 s of disposal clean-up, which the two middle columns
leave out [published measurement: job 209525,
<https://openqa.qubes-os.org/tests/209525/file/system_tests-perf_test_results.txt>]. An earlier
job on the same machine has start-stage medians of 5.841 s, 7.494 s and 8.662 s for debian,
fedora and whonix (job 209525: 6.112, 7.516 and 8.828 s), and 6.71, 8.73 and 9.69 s as mean from
request to first service return [published measurement: job 206382, qubes-core-dom0 4.3.53,
guest kernel 6.18.64,
<https://openqa.qubes-os.org/tests/206382/file/system_tests-perf_test_results.txt>].

### 2.3 Split of a cold start

| Interval in the dom0 journal of job 209525 | Time |
|---|---|
| "Creating directory" (first journal line of the new disposable) to "Starting qube" | per-test means 0.440-0.477 s (single starts 0.381-0.722 s); the client-side `disp` stage of the same tests has means of 0.440-0.476 s |
| "Starting qube" to domain built, still paused | per-test means 1.465-1.750 s (debian 1.530, 1.465; fedora 1.564, 1.486; whonix 1.735, 1.750); single starts 1.243-1.927 s |
| domain built to "Activating qube" (start of the qubesdb daemon and its entries; the resume follows this log line) | per-test means 0.048-0.075 s; single starts 0.033-0.138 s |
| "Activating qube" to first xen-blkback connect | per-test means 0.836-0.950 s; single starts 0.646-1.213 s |
| "Activating qube" to qrexec connected, per-test mean | debian 4.49, 4.63 s; fedora 5.89, 5.93 s; whonix 6.98, 7.00 s |

[published measurement, derived: the six cold tests of
<https://openqa.qubes-os.org/tests/209525/file/system_tests-journalctl.log>, 12 starts per test,
matched iteration by iteration to the result file. The journal has no line for the receipt of
`admin.vm.CreateDisposable`, so the first row starts at the first line qubesd logs for the new
disposable. Disposable names are reused within the job, so instances must not be keyed by name.]

- The first interval contains the application-menu extension, whose `domain-create-on-disk`
  handler awaits `qubes.UpdateAppMenusFor` in the GUI domain [source reading:
  qubes-desktop-linux-common (v4.3.1) qubesappmenusext/__init__.py:59-75,107-109]. A developer
  log has `create_on_disk` at 0.568 s, and on R4.4 the stage is 0.018-0.023 s in the non-GUI
  test and 0.44-0.49 s in the GUI test [published measurement:
  <https://github.com/QubesOS/qubes-core-admin/pull/760>; jobs 209875 and 208129]. The handler's
  share on R4.3.2 was not isolated.
- The stock kernel is XZ-compressed and is decompressed in dom0 during the domain build
  [source reading: xen tools/libs/guest/xg_dom_bzimageloader.c:677-832]. The same payload took
  1.06-1.4 s with userspace `xz` on a 2.1 GHz Xeon (section 6.2), not on the CI laptop, so
  decompression is probably a large share of the 1.47-1.75 s there, though not all of it: whonix
  takes 0.2-0.3 s longer than debian with the same kernel [inference; not measured on Xen].
- The dom0 phase can be far shorter in another configuration. On a ThinkPad T530 with R4.3.0, a
  debian-13-minimal qube with fixed 400 MB, booted through pvgrub2-pvh with 16 qubes listed as
  running (the count of `qvm-ls --running`, which includes dom0 and possibly the measured qube,
  so 14 or 15 others), needed 379 ms from "Starting qube" to "Activating qube" (251 ms to
  "Starting Qubes DB"), after 218 ms from `qvm-run` launch to "Starting qube" [published
  measurement: <https://github.com/3hhh/qubes-performance>, commit 39472e5b,
  samples/4.3/t530_debian-13-minimal_01.txt]. LightVM likewise found `xl` creation time on Xen
  4.8 dominated by xenstore and device set-up, at 80 ms for a unikernel [published measurement:
  <https://www.cs.utexas.edu/~witchel/S25-380L/papers/manco17sosp-lightvm.pdf>]. The 1.5-1.75 s
  of the CI laptop is therefore not a floor [inference].
- Starts during the preload tests are slower: "Starting qube" to domain built has a median of
  2.59 s (maximum 12.88 s, n=386) there against 1.565 s (n=72) in the six cold tests of the same
  journal. Of the 386, the 225 whose build overlaps another disposable's build have a median of
  3.42 s; the 161 that overlap none still have 2.24 s, so overlapping builds are not the only
  cause. The 386 are the starts inside the time windows of the preload tests that the results
  file records, which leaves out those of the failed debian-13-xfce GUI test (section 2.2); by
  the journal's own test markers the preload tests have 404 starts with a median of 2.61 s
  [published measurement, derived].

### 2.4 Cost of one qrexec call

| Path | Conditions | Result |
|---|---|---|
| dom0 to running qube, `qubes.WaitForRunningSystem` | job 209525 (hw7), means, three templates | call 0.017-0.028 s; with the client's lookup stage 0.037-0.053 s |
| dom0 to running qube, `qubes.WaitForSession` | same | call 0.027-0.056 s; with lookup 0.050-0.076 s |
| qube to qube, socket-backed service | jobs 209521, 208451, 207530 (worker hw1, R4.3 with pending updates), 500 sequential calls, four templates | 8.452-11.303 s, i.e. 16.9-22.6 ms per call |
| qube to qube, executable service | same | 12.087-14.891 s, i.e. 24.2-29.8 ms per call |
| qube to qube, executable service as root | same | 27.516-73.161 s, i.e. 55-146 ms per call |

[published measurement:
<https://openqa.qubes-os.org/tests/209521/file/system_tests-perf_test_results.txt> and the jobs
named]

Each qube-to-qube iteration is a complete call: a shell forks `qrexec-client-vm`, and for the
socket-backed service a `socat` in the target forks and executes `/bin/echo` [source reading:
qubes-core-admin tests/qrexec_perf.py:44-66,118-130]. The figure is therefore the duration of a
whole call, not the delay until data flows. Worker hw1 is an HP ProBook 445 G7, not the baseline
laptop [published measurement: dom0 journal of job 209521]. Only sequential calls are published;
throughput in the same jobs is 211-410 MB/s.

## 3. Mechanisms that could skip boot

Preloaded disposables are the only mechanism available on R4.3 that removes domain creation and
boot from the click path and still boots every instance separately. The Qubes developers
reached the same conclusion: "From the evaluated options, only preload queue meets all
requirements" [source reading: qubes-doc
developer/services/disposablevm-implementation.rst:149-197].

| Mechanism | State on R4.3 | Best published figure | Why not |
|---|---|---|---|
| Save/restore of a booted qube (the R3 "savefile") | removed; no save/restore code in qubes-core-admin | R3.2: 4 s for `qvm-run --dispvm date` | restore copies all memory eagerly; one image resumed many times |
| Xen VM fork (memory sharing) | compiled out of the Qubes Xen build; unsupported upstream; Intel only | 0.0007 s per fork, without devices | no grant or event-channel state in the fork, so no disk, network or vchan; one image resumed many times |
| Hibernation in the guest; checkpoint of the browser process | not in tree | none found | domain creation still paid; one image resumed many times |
| One VM shown as several qubes | impossible for the GUI with stock components | n/a | no isolation between the "qubes" (3.4) |
| Preloaded disposables | shipped in R4.3 | section 4.3 | chosen |

### 3.1 Save and restore

Qubes R3 restored a saved image of a booted, idle disposable per request. On a Librem 13 with
SSD, R3.2 needed 4 s for `qvm-run --dispvm date` (25.5 s when the savefile had to be
regenerated) and the R4.0 path without savefile 9.5 s. The savefile was dropped with the move
to PVH for lack of manpower and never supported several vCPUs [published measurement:
<https://github.com/QubesOS/qubes-issues/issues/2253>, 2016].

Restore on Xen copies the whole image into the new domain. In a 2014 thread a 1 GB guest on Xen
4.3.2 took 12.136 s to save and 8.639 s to restore against 0.525 s on KVM (guest type not
stated; the code predates a rewrite of migration), with the explanation "qemu restore is
mmap()ing the restore file... You are never going to manage this under Xen" [published
measurement: <https://lists.xenproject.org/archives/html/xen-devel/2014-08/msg02288.html>,
<https://lists.xenproject.org/archives/html/xen-devel/2014-08/msg02291.html>]. For a unikernel
of a few MB on Xen 4.8, `xl` needed 128 ms to save and 550 ms to restore [published
measurement: LightVM, link in section 2.3]. No figure for a PVH guest on Xen 4.19 was found.
The unpause of a preloaded disposable, by comparison, is logged at 0.041 s, with the remark
"Libvirt unpause takes between 8-12ms" [published measurement:
<https://github.com/QubesOS/qubes-core-admin/pull/760>].

### 3.2 Xen VM fork, hibernation, checkpointing

The Qubes Xen configuration has `# CONFIG_MEM_SHARING is not set` [source reading:
qubes-vmm-xen (4.19.6 and main 4.22.0) config, line 40]. Upstream restricts the feature to HVM
or PVH guests with HAP on Intel and marks it unsupported; the fork copies neither grant
mappings ("We can't fork grant memory from the parent, only regular ram") nor event channels,
so block and network frontends and every vchan are dead in the child, and `xl` has no command
for it [source reading: xen xen/arch/x86/mm/mem_sharing.c:1502-1520,1581,
xen/arch/x86/Kconfig:340-342, SUPPORT.md:390-394, tools/libs/ctrl/xc_memshr.c:242,260]. Its
author reports 0.0007 s per fork, about 1 s once a device model is launched, and that "PVHVM/PVH
Linux guests have not been tested" [published measurement:
<https://patchew.org/Xen/cover.1586185752.git.tamas.lengyel@intel.com/>].

For guest hibernation and for checkpointing the browser process no published latency on Xen
was found. Both still pay domain creation and both resume one image many times [inference,
low confidence].

### 3.3 Why a started browser must not be duplicated

A mechanism that resumes one memory image more than once gives every instance the same state:

- NSS, the browser's cryptographic library, reseeds its deterministic random generator only
  after 2^48 generate calls, so two resumed copies continue the same stream [source reading:
  nss (nss-dev/nss, commit 06c1c667, 2026-12-19) lib/freebl/drbg.c:35-45,685-686; not compared
  with the NSS bundled in Tor Browser 16.0.4].
- The kernel's random pool is shared unless something reseeds it after resume, and the
  address-space layout of every process is identical [inference].
- Xen's VM Generation ID, the usual signal that an image was cloned, exists only for HVM
  guests [source reading: xen tools/libs/light/libxl_dom.c:450-454]; Qubes Linux qubes are PVH.
- Firecracker's documentation states the general rule: "we consider resuming execution from the
  same state more than once insecure" [source reading: firecracker (main)
  <https://raw.githubusercontent.com/firecracker-microvm/firecracker/main/docs/snapshotting/snapshot-support.md>,
  section "Snapshot security and uniqueness"; quotation checked verbatim against the saved
  copy].

A preload pool does not have this problem: each member is booted separately, receives its own
64 random bytes from dom0 in qubesdb and is resumed exactly once [source reading:
qubes-core-admin qubes/vm/qubesvm.py:2802].

### 3.4 Side question: can one VM appear as several qubes?

Not for the GUI, with stock R4.3 or main components, and a patched version would be cosmetic.

- The guest agent serves one vchan per GUI domain on the literal port 6000 and has no port
  option; a vchan is identified in xenstore by peer domain and port only [source reading:
  qubes-gui-agent-linux gui-agent/vmside.c:2628,2729 (main: 3108); qubes-core-vchan-xen
  vchan/init.c:54].
- `qubes-guid` connects to (domid, 6000), accepts one agent domain, has no port option, takes
  the per-domid lock `/run/qubes/guid-booting.<domid>` and exits silently with status 0 (source
  comment: "guid running, nothing to do") if `/run/qubes/guid-running.<domid>` exists [source
  reading: qubes-gui-daemon gui-daemon/xside.c:4125-4131,4285-4311,4891-4911,5067].
- `qvm-start-daemon` starts one daemon per Xen domain id and passes it the name, colour and
  label of the dom0 qube object; the core extension notes "gui-daemon can connect to only one
  domain" [source reading: qubes-core-admin-client
  qubesadmin/tools/qvm_start_daemon.py:651-679,717-755,793; qubes-core-admin
  qubes/ext/gui.py:135]. The only stock case of two daemons for one qube is the reverse: an HVM
  and its stub domain, two domains under one name.
- qrexec identity is one daemon and one socket per domain id, on vchan port 512 [source
  reading: qubes-core-qrexec daemon/qrexec-daemon.c:172-201, libqrexec/qrexec.h:48].

Stock R4.3 does have a one-VM-many-identities mechanism, for qrexec only. A `RemoteVM` with a
`relayvm` is addressed and policy-checked under its own name while the relay qube carries the
traffic; it has no Xen domain id, no GUI domain and no GUI daemon [source reading:
qubes-core-admin qubes/vm/remotevm.py:26-97, qubes/ext/relay.py:25-66, qubes/vm/qubesvm.py:744;
qubes-core-qrexec qrexec/policy/parser.py:825-850,1020-1039,
agent/qrexec-client-vm.c:110,131,266-267].

A patched agent and daemon (second port, second lock key, second Xorg in the guest) could paint
two differently coloured sets of windows from one VM. Both would share one kernel, one network
identity and one qrexec identity, so the coloured border would claim a separation that does not
exist [inference]. The bench ran qubesdb, qrexec and a raw vchan concurrently in one guest
[measured here, emulated], so a further vchan is not expected to meet a kernel limit (defaults:
1024 gntalloc grants, 1023 event channels) [inference; a second agent on a second port was not
run]. Preloaded disposables already give several warm and really separate instances, so the
design does not pursue this.

## 4. Preloaded disposables in detail

A preloaded disposable is an ordinary disposable that qubesd starts ahead of demand, lets run
until one guest service returns, and then pauses with its memory kept. A request unpauses it
and hands it out under the same name, domain id and IP address. The guest's implementation of
that one service decides what is running at pause time. To be paused with a visible browser on
R4.3, the guest must start Xorg before dom0's GUI daemon exists, which the R4.3 agent cannot do
and the 4.4 agent does.

### 4.1 Life cycle on R4.3

- **Fill.** qubesd creates and starts the disposable as in section 2.1. On `domain-start` it
  calls `qubes.WaitForRunningSystem` in the guest as the default user, with the qube's
  `qrexec_timeout` (default 60 s), and then pauses the domain through libvirt, keeping its
  memory [source reading: qubes-core-admin qubes/vm/dispvm.py:491-528,530-595 (service list at
  548, pause at 586), qubes/vm/qubesvm.py:1835-1881, qubes/app.py:945-952].
- **Use.** `request_preload` on the disposable template picks the first member of the
  `preload-dispvm` list that is not outdated and marks it requested; `get_preload` waits until
  it has finished preloading and unpauses it. `use_preload` removes its `internal` flag and
  resets `preload_requested`, which fires `property-reset:is_preload`; it re-applies a deferred
  netvm if one is recorded and schedules the refill after the configured delay [source reading:
  qubes/vm/dispvm.py:424-428,671-683,856-885,897-931, qubes/vm/mix/dvmtemplate.py:723-766].
- **GUI.** `qvm-start-daemon` starts `qubes-guid` from its handler for that property event. The
  event is fired before qubesd awaits the deferred-netvm step (dispvm.py:910-911), so the daemon
  start does not wait for that step [source reading: qubes-core-admin-client
  qubesadmin/tools/qvm_start_daemon.py:988-1009,1087]. That the daemon is actually spawned
  before the step ends is an inference: the handler first runs `xrandr -q` and makes its feature
  lookups (section 2.1).
- **Not ready yet.** A request that arrives while a preload is still starting sets
  `preload_requested`. That cancels qubesd's pending `qubes.WaitForRunningSystem` call and skips
  the pause, so the member is handed out running as soon as its `domain-start` handler ends,
  whether or not the guest's service had returned; for qtb that can be before the browser window
  exists. The request waits at most `int(qrexec_timeout * 1.2)` seconds for that (72 s at the
  default 60) and then falls back to a normal disposable [source reading:
  qubes/vm/dispvm.py:544-595,784-794,856-885 (timeout at 862, fallback at 876-885)].

### 4.2 Gating, settings and memory

- `preload-dispvm-max` is refused unless the disposable template has feature `qrexec` and
  `supported-rpc.qubes.WaitForRunningSystem`; main also requires
  `supported-rpc.qubes.WaitForSession`. A guest may announce `supported-rpc.*` itself (only
  core features and `supported-feature.*` are restricted to templates), but setting the
  features from dom0 needs no guest tool [source reading: qubes-core-admin
  qubes/vm/mix/dvmtemplate.py:219-245,819-830 (main: 853-870),
  qubes/ext/supported_features.py:76-106].
- `preload-dispvm-delay` defaults to 3 s. A positive value refills that long after a use, 0
  refills at once, a negative value refills only when the template's preload list is empty, and
  then after `abs(delay)` seconds. The pool size itself is `preload-dispvm-max`; the number of
  members one refill may start is capped by `int((memory available to qmemman at that moment -
  preload-dispvm-threshold) / template memory)` [source reading:
  qubes/vm/mix/dvmtemplate.py:482-560,579-588, qubes/vm/dispvm.py:924-930]. The installer sets
  the threshold to 5 % of RAM, clamped to 1500-6000 MiB (500 MiB at 8 GB or less) [source
  reading: qubes-mgmt-salt-dom0-virtual-machines qvm/disposable-preload.sls, identical on
  release4.3 and main].
- Preloading (`preload-dispvm-max`, first in qubes-core-admin v4.3.29, 2025-06-26) and the
  threshold (first in v4.3.32, 2025-08-07) were in R4.3.0 (2025-12-21). `preload-dispvm-delay`
  is absent from v4.3.38 (2025-11-09), the last tag before that release, and first appears in
  v4.3.39 (2026-01-07); up to v4.3.38 the refill starts at once after every use, as with delay 0
  [source reading: qubes/vm/mix/dvmtemplate.py and qubes/vm/dispvm.py at tags v4.3.28 to
  v4.3.40]. The delay setting came with the hand-out optimisations of
  [PR #760](https://github.com/QubesOS/qubes-core-admin/pull/760). Which R4.3 point-release
  image first carried 4.3.39, and the merge date of that pull request (2026-01-05 in a
  summarised reading), were not checked against a primary source.
- With dynamic memory, qubesd asks qmemman before the pause to shrink the preload to `max(1.3 x
  used, 200 MiB)`. "Used" excludes the page cache, so the cache that makes a start warm is
  squeezed out [source reading: qubes-core-admin qubes/vm/dispvm.py:598-657,
  qubes/qmemman/algo.py:26-27,54-60; qubes-linux-utils qmemman/meminfo-writer.c:68-69].
  Reported sizes of paused stock preloads with 400 MiB initial memory are 327 and 362 MiB, and
  975 MiB after a host suspend [published measurement, second-hand:
  <https://github.com/QubesOS/qubes-issues/issues/10143>, read through a summary only]. With
  `maxmem` 0 the step is skipped and the member keeps its full `memory`, which is what
  `DESIGN.md` chooses (see also section 6.5). At the moment a member would be paused, all
  processes of the guest (browser, X server, agents, init) together with its tmpfs held 448 MiB
  (446-449) from the default image and 433 MiB (430-434) from the lean one, of which the tmpfs
  is 18.3 and 16.7 MiB; with five tabs 745 and 572 MiB [measured here, native container without
  Xen, 5 runs each; `test/native/README.md`]. Kernel memory and page cache that nobody maps
  come on top. How small `memory` can be was tried in a memory-limited cgroup: with 100 MiB
  assumed for everything but the browser, six tabs loaded without visible cost at 700 and 800
  MiB; at 600 the browser thrashed and a tab failed to load in 2 of 3 runs; at 500 at most two
  of the six tabs loaded [measured here, native container, 3 runs per size;
  `guest/rootfs/README.md`]. A real paused member has not been measured.

### 4.3 Published latency of a pool hit

All rows are stock templates on worker hw7 (section 2.2). Every test qube has `qrexec_timeout`
120 s, not the default 60, and the whonix-workstation-18 tests run with memory 500 MiB and
maxmem 5000 MiB (debian and fedora: 400 and 4000) [published measurement: fields of the result
files]. Published medians run over 12 back-to-back iterations and mix pool hits with iterations
that follow pool exhaustion; only first iterations and minima describe a hit.

R4.3.2, job 209525, first iterations: obtaining the preload took 0.026-0.128 s. The first
non-GUI call took 0.113 s (debian-13-xfce, pool of 4), 0.170 s (debian-13-xfce, pool of 2) and
0.350 s (whonix-workstation-18, pool of 2). The first GUI call, `qubes.WaitForSession`, took
1.533 and 2.023 s on debian-13-xfce, 2.171, 1.618 and 1.516 s on whonix-workstation-18, and
2.571, 2.607 and 2.148 s on fedora-44-xfce; the ninth GUI test (debian-13-xfce, pool of 6)
failed (section 2.2). Minima of the GUI call over all iterations are 1.41-2.26 s across the
eight GUI tests (lowest per template: debian-13-xfce 1.533 s, fedora-44-xfce 2.101 s,
whonix-workstation-18 1.408 s) [published measurement: job 209525].

R4.3.2, job 206382, pool of 4, 12 iterations:

| Template | non-GUI call, median (minimum) | GUI call, median (minimum) |
|---|---|---|
| debian-13-xfce | 0.122 s (0.068 s) | 2.280 s (1.451 s) |
| fedora-44-xfce | 0.55 s (0.17 s) | 3.02 s (2.45 s) |
| whonix-workstation-18 | 0.58 s (0.12 s) | 2.325 s (1.792 s) |

For debian-13-xfce, obtaining the preload had a median of 0.049 s, and the fifth iteration,
after the pool was exhausted, waited 12.117 s [published measurement: job 206382].

R4.4, same machine, Xen 4.22.0:

| Job | Build | First GUI call on a preload |
|---|---|---|
| 208129 (2026-12-08) | R4.4.1 devel with pending updates | debian 0.131, 0.084, 0.107 s; fedora 0.101, 0.077, 0.123 s; whonix 0.207, 0.111, 0.309 s |
| 209875 (2026-12-19) | R4.4.1 with 17 unmerged pull-request commits | 0.074-0.138 s over nine GUI tests |

The cold start stage is not shorter on R4.4 (6.14, 7.98 and 8.84 s in job 208129), and pool
misses in job 209875 still cost 1.1 to 14.5 s to obtain a disposable (65 iterations of 1 s or
more across the preload tests; 1.193-7.985 s in the debian-13-xfce pool-of-4 GUI test; maximum
14.471 s, fedora-44-xfce, pool of 4, GUI) [published measurement:
<https://openqa.qubes-os.org/tests/208129/file/system_tests-perf_test_results.txt>,
<https://openqa.qubes-os.org/tests/209875/file/system_tests-perf_test_results.txt>].

The likely cause of the difference between the R4.3.2 and R4.4 GUI rows is the reordering of
section 4.5: the R4.3 guest starts Xorg and its session after the unpause, the R4.4 guest
before the pause [inference; the releases differ in everything else as well]. The bench
supports it: with the release4.3 agent (4.3.22) the guest had no X server until the daemon
connected and the window was mapped 12.42 s after the daemon start, against 1.98-2.92 s with
the main agent (4.4.2) in five boots of the same session [measured here, emulated, one run of
the 4.3 agent; conditions in section 4.6]. Older in-tree data show the same gap: on R4.3-rc2
(Core Ultra 7 155H, 32 GB, 2025-09-22) the median GUI call on a preload was 1.08-1.73 s slower
than the median non-GUI call for each of seven templates [published measurement:
qubes-core-admin tests-data/dispvm_perf/nv56-mem32.json].

### 4.4 Refill delay

Keeping the default delay, or refilling only when the pool is empty (delay -1.2), gives faster
hits than refilling at once. No delay longer than 3 s was measured. Fastest pool hit (obtain
plus first non-GUI call) in job 209525, 12 back-to-back iterations per test:

| Template, pool size | default delay (3 s) | delay 0 | delay -1.2 |
|---|---|---|---|
| debian-13-xfce, 2 | 0.102 s | 0.179 s | 0.102 s |
| debian-13-xfce, 4 | 0.098 s | 0.283 s | 0.116 s |
| fedora-44-xfce, 2 | 0.219 s | 0.503 s | 0.143 s |
| fedora-44-xfce, 4 | 0.246 s | 0.616 s | 0.175 s |
| whonix-workstation-18, 2 | 0.234 s | 0.532 s | 0.179 s |
| whonix-workstation-18, 4 | no run | 0.364 s | 0.152 s |

Median of the iterations below 3 s, pool of 4: debian 0.178 / 0.714 / 0.299 s; fedora 0.467 /
0.990 / 0.243 s; whonix no run / 0.814 / 0.206 s. With delay 0 fewer iterations of the loop are
multi-second misses (0, 1 and 0 of 12 at 3 s or more with a pool of 4, against 2-3 for the
other settings), but the fastest hit and the median hit are slower in every pair of tests (by
only 0.010 s for whonix with a pool of 2: median 0.609 against 0.599 s). The extra time is in
the service call (median of the hits 0.586 against 0.113 s on debian, 0.909 against 0.418 s on
fedora, pool of 4), not in obtaining the disposable (0.062 against 0.059 s, 0.055 against
0.045 s) [published measurement: job 209525, R4.3.2, Xen 4.19.6, i3-1315U, non-GUI test;
tabulated in the verification pass].

A likely cause is visible in the code: with delay 0 the refill is scheduled at once in qubesd's
single event loop, and starting the new member blocks that loop in `createWithFlags` [source
reading: qubes-core-admin qubes/vm/dispvm.py:924-930, qubes/vm/mix/dvmtemplate.py:516-559,
qubes/vm/qubesvm.py:1496]. The slower stage is the service call, which in the test begins with
an `admin.vm.Start` request to qubesd, as qtb's launcher also does [source reading:
qubes-core-admin-client qubesadmin/app.py:917-919]. That this, and not CPU or disk contention
from the booting member, explains the difference is an inference. For a launcher used one click
at a time the refill would overlap the launch's own GUI attach and first page load, so the
delay should exceed the time to an interactive browser, with a pool of at least 2 to cover a
second click [inference]. The effect on click-to-window for a prelaunched browser is not
measured.

### 4.5 What changed in 4.4

Two changes on main, neither on release4.3, produce the R4.4 numbers:

- The GUI agent starts Xorg first and connects to the daemon afterwards; changelog 4.4.0-1:
  "Delay connecting with gui-daemon until after starting Xorg"
  ([PR #251](https://github.com/QubesOS/qubes-gui-agent-linux/pull/251), merged 2026-03-16)
  [source reading: qubes-gui-agent-linux (main) gui-agent/vmside.c:3033-3121].
- qubesd also waits for `qubes.WaitForSession` before pausing, if the qube has a GUI domain,
  the `gui` feature and `supported-feature.late-gui-daemon`
  ([PR #757](https://github.com/QubesOS/qubes-core-admin/pull/757), merged 2026-04-23) [source
  reading: qubes-core-admin (main) qubes/vm/dispvm.py:714-722].

A guest that implements `qubes.WaitForRunningSystem` itself does not need the second change on
R4.3: the service can simply return later [inference]. The first change has to be in the
guest, which is why `DESIGN.md` builds the GUI agent from main.

### 4.6 The 4.4 agent against the R4.3 daemon

By source reading, a window mapped before the first daemon connection is shown by an R4.3
daemon without any qrexec call. Each step below is a source reading. The chain as a whole has
since been run on the Xen bench; the results follow the list. Agent lines refer to
qubes-gui-agent-linux (main) gui-agent/vmside.c, daemon lines to qubes-gui-daemon
gui-daemon/xside.c.

1. The agent starts Xorg, sets up Composite redirection and `SubstructureNotify` on the root
   window, writes `started` to `/run/qubes/gui-agent.status`, creates its vchan server and
   blocks in `libvchan_wait` without reading its X connection [agent 3033-3119].
2. Clients started in the meantime create and map windows. Xorg keeps the undelivered events
   in a per-client output buffer that grows by `realloc`; the client is dropped only if that
   allocation fails [xorg-server os/io.c:900-943]. This covers only clients started after the
   agent has written `started`. A client that creates its window earlier, between the X socket
   appearing and the agent selecting `SubstructureNotify` on the root window (agent 3052-3054,
   shortly before `started` at 3106), is never announced to any daemon, because a first
   connection enumerates nothing (step 6).
3. When the daemon connects, the agent offers protocol 1.9. The R4.3 daemon speaks 1.8, keeps
   the major version, takes the lower minor, answers 1.8 and sends its X configuration [daemon
   4172-4231]. The agent accepts any 1.x with a minor of at least 4 and not above its own, and
   discards the configuration [agent 2797-2817]. The only addition in 1.9 is a clipboard image
   message, which the agent sends only if the negotiated version allows it [agent 1241,1283;
   qubes-gui-common include/qubes-gui-protocol.h:60-93 on main, 70-72 on release4.3].
4. The agent's main loop then reads the buffered events. `CreateNotify` yields `MSG_CREATE`,
   the window properties and a Damage object; `MapNotify` yields `MSG_MAP` [agent
   579-650,1030-1068].
5. Creating a Damage object on a window makes Xorg report the whole window as damaged
   [xorg-server damageext/damageext.c:215-226,251-252]. The agent answers the resulting
   `DamageNotify` with the grant references of the window pixmap and `MSG_SHMIMAGE` [agent
   383-407]; the daemon also paints from the shared pixmap on Expose [daemon 2554-2558].
6. `send_all_windows_info` runs only on a reconnect and is not involved [agent
   1972-1988,2844-2862].

A static, already painted window should therefore appear without the browser redrawing
[inference from the steps above].

**Bench run.** The chain was run with these parts: Xen 4.17 inside QEMU 8.2.2 without hardware
virtualisation; a PVH guest with 2 vCPUs and 512 MiB on the qtb kernel; a PV dom0 with 1 vCPU
and 973 MiB; the unpatched release4.3 `qubes-guid` 4.3.21 (commit 89e98a40) on Xvfb 21.1.12 at
1920x1080 as dom0's X server, started with `-dumbSched`; no window manager, no qubesd and no
`qvm-start-daemon` (a script starts the daemon after the unpause); GUI agent 4.4.2 from main in
the guest; the stand-in X clients `qtb-pattern` and `xmessage`, not Tor Browser [measured here,
emulated; `test/e2e/README.md`, runs `final-main-5` and `final-longpause-trace`]. Under these
conditions:

- A window mapped and painted before any daemon existed was shown after pause and unpause in 5
  of 5 boots (pauses of 11.3-11.4 s): 800x600 at +100+80, all 480,000 pixels equal to the
  pattern. It was shown once more after a pause of 181 s [measured here, emulated].
- The agent offered protocol 1.9, the daemon answered 1.8, and both sides then used 1.8
  [measured here, emulated: protocol trace of the long-pause run].
- A key press and a pointer click injected into dom0's X server reached the client in 5 of 5
  boots; the change each caused in the window was visible in dom0 a median of 0.80 s (0.65-0.96)
  and 0.82 s (0.72-0.97) after injection, which is the round trip and not the arrival at the
  client [measured here, emulated].
- After the daemon was killed and started again the agent's status file read `started`,
  `connected`, `started`, `connected` in turn and the window returned, mapped 2.26 s and painted
  2.40 s after the restart (medians of 5) [measured here, emulated].
- Emulated intervals, medians of the 5 boots with the range in brackets: `xl unpause` itself
  0.41 s; unpause to window mapped in dom0 2.95 s (2.52-3.51), to window content 3.30 s
  (2.89-3.88); daemon start to mapped 2.42 s (1.98-2.92), to content 2.77 s (2.35-3.29)
  [measured here, emulated]. These are emulator times on a shared host. They are not an estimate
  of the time on hardware and no part of a click-to-window figure.
- Not covered by this experiment, but since by `test/e2e/qtb-e2e.sh` with the finished images:
  Tor Browser as the client; a `qubes.SetMonitorLayout` call to the image's own service right
  after the daemon's start; and, with openbox as window manager in dom0, the application menu,
  the context menu, a second window, the clipboard in both directions (a stub answered the
  daemon's policy question) and a restart of the browser for another security level [measured
  here, emulated; `test/e2e/README.md`].
- Not covered at all: a real R4.3 dom0 with qubesd, `qvm-start-daemon`, its own window manager,
  a compositor and a real Xorg; a layout that changes the size of the screen; file choosers,
  printing, full screen and more than one screen.

**Clients must wait for `started`.** With both clients started as soon as the X socket existed
(the agent needed 5.8 emulated seconds more to write `started`), `qtb-pattern`, which maps its
window at once, never appeared in dom0, while the slower `xmessage` did; nothing was logged
[measured here, emulated; run `race-early-client`, one boot]. The guest therefore waits for
`/run/qubes/gui-agent.status` to read `started`, not for the X socket, before it starts the
browser (`DESIGN.md` section 4).

**The first window of an X server can stay blank.** With Xvfb's default scheduler 2 of 5 boots
showed a window frame without content: `qubes-guid` logged a failed `xcb_shm_attach_fd` and the
window stayed white [measured here, emulated; run `main-5runs`]. The dom0 X server maps the
guest's pages with `mmap` on a gntdev mapping. In a PV dom0 that call registers an MMU
notifier, and for the first notifier of a process the kernel takes all locks of the address
space and returns `EINTR` if a signal is pending; the X server's smart scheduler sends itself
`SIGALRM` from an interval timer while it is busy [source reading: linux
drivers/xen/gntdev.c:1119, mm/mmu_notifier.c:643, mm/vma.c:2286-2339; the bench's dom0 kernel
is the same version, 6.18.71, in a configuration of its own]. A trace inside the X server
showed every failing call returning `EINTR` [measured here, emulated]. Nothing retries, neither
the kernel nor `shmoverride` nor the X server nor the daemon, and the agent sends a new dump of
a window only when it is configured or mapped again or when the daemon reconnects [source
reading and measured here, emulated]. Over all recorded runs with the default scheduler 8 of 65
first connections to an X server process had a failed mapping (4 of 30 in a dedicated run),
against 0 of 38 with `-dumbSched`, which stops the timer signal. After an X server's first
successful mapping 0 of 38 further connections and 0 of 36 windows failed [measured here,
emulated]. Only the first grant mapping of an X server process is exposed, so on a real dom0
the exposure is once per X server, not once per qube; the emulator stretches the system call
against the timer, and how often real hardware hits it was not measured (section 11).

One known wrinkle was not met: the Xorg input driver retries its connection to the agent's
socket with `sleep(1)` if the socket is not bound yet [source reading: qubes-gui-agent-linux
(main) xf86-input-mfndev/src/qubes.c:509-527, gui-agent/vmside.c:76,1990-2040]. In all 23 bench
boots with the 4.4.2 agent whose X server log was kept the first attempt succeeded, although the
bench's start script does not wait for the socket. There, however, the emulated Xorg needed 2.3
to 7.9 s from its first log line to its input devices, so this says nothing about a fast machine
[measured here, emulated]. The `qubes-run-xorg` of the image waits until the agent listens before
it starts Xorg [`guest/agents/README.md`, "The input driver's one-second sleep"].

### 4.7 Screen size of a prelaunched window

The 4.4 agent ignores the daemon's X configuration and starts Xorg through `qubes-run-xorg`,
which uses the environment variables `W`, `H`, `MEM` and `DEPTH` if set and 1920x1080 at depth
24 otherwise [source reading: qubes-gui-agent-linux (main)
appvm-scripts/usrbin/qubes-run-xorg:29-61]. dom0 sends the real monitor layout only through
`qubes.SetMonitorLayout`, which it skips for a preload and sends right after spawning the
daemon at use time [source reading: qubes-core-admin-client
qubesadmin/tools/qvm_start_daemon.py:553-602 (skip at 564-569),726-727,753-755].

Tor Browser sizes its first window once, at creation: the content area is the smaller of
`privacy.window.maxInnerWidth/Height` (1400 and 900) and the available screen minus the browser
chrome, rounded down to multiples of 200x100 [source reading: tor-browser
modules/libpref/init/StaticPrefList.yaml:17955-17963, dom/base/nsContentUtils.cpp:3026-3058,
xpfe/appshell/AppWindow.cpp:1043-1080]. Observed: 1400x900 on a 1920x1080 X screen, 1200x600
on 1280x800, 1000x600 on 1024x768 [measured here, native container].

A prelaunched window is therefore sized for the guest's initial X screen, not for the monitor
it appears on; on a smaller monitor it differs from what a normally started Tor Browser would
choose there [inference]. The size can be delivered per machine without rebuilding the image:
a feature named `vm-config.<name>` is written to qubesdb as `/vm-config/<name>`, and a
disposable copies all features of its template except `preload-dispvm*` [source reading:
qubes-core-admin qubes/ext/vm_config.py:27-72, qubes/vm/dispvm.py:398-404].

### 4.8 The minimal launch action

One Admin API call launches the browser on a pool hit. `admin.vm.CreateDisposable`, sent to
the disposable template, returns a preloaded qube that qubesd has already unpaused and marked
used; marking it used is what makes `qvm-start-daemon` spawn the GUI daemon. On a miss the same
call returns a qube that is created but not started, so the launcher follows with
`admin.vm.Start`. On a hit that second call succeeds and does nothing, because `start()`
returns at once for a qube that is not halted; there is no error to ignore, and the launcher
sends it unconditionally. The qube lives until its guest powers off and `auto_cleanup` removes
it [source reading: qubes-core-admin qubes/api/admin.py:965-979,1322-1355,
qubes/vm/qubesvm.py:1411-1414, qubes/vm/dispvm.py:786-794,838-846,862-875,897-930]. The silent
return was read from the code and modelled in the launcher's tests against a fake qubesd; it was
not observed on a running qubesd.

The Admin API is a plain protocol on `/var/run/qubesd.sock`: send `<method>+<arg> dom0 name
<dest>` and a NUL, then the payload, shut down the write side and read the reply (`0` NUL data,
or `2` NUL exception) [source reading: qubes-core-admin-client qubesadmin/app.py:866-884]. The
dom0 tool `qrexec-client` cannot do this alone, because `@dispvm` targets are resolved only on
the qube-to-qube path [source reading: qubes-core-qrexec
daemon/qrexec-client.c:95-111,330-414].

What a Python client costs on the click path is not published; the nearest figure is the 218 ms
from `qvm-run` launch to "Starting qube" on the T530 (section 2.3). qtb's launcher is a Python
script started with `-IS` that uses the `_socket` module directly. It had its
`admin.vm.CreateDisposable` request on the socket a median of 10.0 ms after process start
(minimum 8.0, 90th percentile 12.6) and exited at 13.7 ms, after both calls and a third one
that asks for the image's date; an empty `python3 -IS -c pass` took 8.8 ms [measured here,
native container: 300 runs, CPython 3.13.18, a fake qubesd that answers at once, load average
about 2.4; `dom0/README.md`]. Medians of earlier series lay between 10.0 and 14.6 ms to the
request [measured here, native container]. This is the launcher's own cost in a container, not
a launch time. Setting the 12 `gui-*` features on the disposable template would save the 12
fallback lookups of section 2.1 [inference; saving not measured].

### 4.9 Limits and failure modes

- Preloads are discarded when their volumes are outdated or one of their properties differs
  from the disposable template's. That is checked when the template or the disposable template
  shuts down and at once when a relevant property changes; after a property change the refill
  waits 30 s. All preloads are also discarded before host suspend (and re-created after
  resume), and incomplete ones at qubesd start [source reading: qubes-core-admin
  qubes/vm/templatevm.py:111-123, qubes/vm/mix/dvmtemplate.py:65-122 (qubesd start),162-169
  (shutdown),171-179 (property change),685-721 (check, discard, delayed refill),
  qubes/vm/dispvm.py:449-481, qubes/api/internal.py:280-282,436-442]. Importing a volume into a
  template that never runs triggers none of these checks (section 9.3) [inference].
- Feature changes on the disposable template do not refresh existing preloads, and emptying the
  pool is asynchronous: setting `preload-dispvm-max` to 0 shortens the `preload-dispvm` list at
  once and schedules the removal of the discarded disposables in the background, so the list is
  empty before the qubes are gone [source reading: qubes/vm/mix/dvmtemplate.py:171-179,246-268,
  518-522,790-818]. The qtb installer therefore empties the pool, waits until the discarded
  qubes no longer exist, applies its changes and sets the pool size last (`DESIGN.md` section
  2). How long the removal takes on a real system was never observed; the installer's wait was
  tested only against a model of qubesd.
- An empty pool is not refilled by itself. Every fill answers an event: the pool size being
  changed, a changed template, boot, resume, or somebody asking the template for a disposable.
  If a fill fails or finds too little memory, nothing tries again before the next event, and
  setting the size to the value it already has is no event [source reading:
  qubes/vm/mix/dvmtemplate.py:247-269,482-577,723-730; `dom0/NOTES.md` section 4]. So the next
  click pays for a cold start and starts the refill 5 s later; to refill without a click, set
  the size to 0 and then to the old one.
- Any unpause marks a preload as used once its qrexec is running, and a service call to a paused
  qube raises an error [source reading: qubes/vm/dispvm.py:671-683,
  qubes/vm/qubesvm.py:1883-1887]. A paused member can therefore not be inspected or kept warm
  from dom0 [inference].
- On a loaded machine with little memory preloading can be slower than not preloading. On an
  X230-based machine with 16 GB (the same amount as hw7) running a 4.3 pre-release in November
  2025, under what the poster calls moderate load, a dom0 call of `qubes.WaitForRunningSystem`
  in a new debian-13-xfce disposable averaged 27.772 s with preloading against 21.076 s without
  (10 runs); with less load 23.12 against 18.6 s (5 runs), and the GUI call on a preload did not
  complete. A qubesd log posted later in the thread shows "Cannot connect to qrexec agent for 60
  seconds" [published measurement: <https://forum.qubes-os.org/t/37033>, posts 15, 24 and 30].
  The installation predates the delay setting (qubes-core-admin 4.3.39), so the refill started
  at once after each use [inference from the dates in section 4.2].
- On R4.3, dom0-side `qubes.WaitForSession` helper processes can accumulate for qubes that have
  no GUI daemon yet (preloads) when the qube calls a dom0 service configured with
  `wait-for-session=1`, for example `qubes.WindowIconUpdater`
  ([qubes-issues #10443](https://github.com/QubesOS/qubes-issues/issues/10443), reported closed
  2026-12-22 as fixed on R4.4, backport pending; second-hand, read through a summary) [source
  reading for the option: qubes-gui-daemon
  window-icon-updater/qubes.WindowIconUpdater.config:1]. qtb is unaffected as long as its guest
  calls no such dom0 service [inference]; its own guest-side implementation of
  `qubes.WaitForSession` is not what avoids the problem.

## 5. The minimum guest

Qubes needs three long-running processes in a guest with qrexec and GUI: `qrexec-agent`,
`qubesdb-daemon` and `qubes-gui`, which starts Xorg. It also needs five Xen character devices,
a few RPC services and a working `/sbin/poweroff`. None of them requires systemd, udev, PAM, a
D-Bus daemon, Python or a login session.

With glibc-linked agents the image must also contain `libgcc_s.so.1`, which no `DT_NEEDED`
entry names: glibc loads it at run time for `pthread_cancel()`, which libxenstore uses. Without
it `qubesdb-daemon 0` fails at start-up and every qrexec data connection times out; the first
bench run of the image's agents failed 33 of 34 checks for this reason [measured here,
emulated; `guest/agents/README.md` describes the failure, the count is from that component's
build record and is not in the README]. Qubes' stub-domain builder copies the file explicitly
for the same reason [source reading: qubes-vmm-xen-stubdom-linux rootfs/gen:99-100].

### 5.1 Daemons and their order

- `qrexec-agent` does not daemonise, has no reference to qubesdb, and is the only thing in the
  guest on dom0's start path: `start()` returns and `domain-start` fires when it connects
  (section 2.1). PID 1 should start it first [source reading: qubes-core-qrexec agent/,
  libqrexec/; no occurrence of qubesdb in either].
- `qubesdb-daemon 0` returns to its parent once the complete database has been received. It
  needs `/var/run/qubes` and `/var/log/qubes` and builds without systemd [source reading:
  qubes-core-qubesdb daemon/db-daemon.c:599-705,946-995,1045-1065]. Whatever reads
  `/qubes-gui-domain-xid`, the IP configuration or `/vm-config/*` depends on it.
- `qubes-gui -d <GUI domain id>` executes `/usr/bin/qubes-run-xorg`, a path fixed in the agent
  and the natural hook for a custom Xorg start [source reading: qubes-gui-agent-linux (main)
  gui-agent/vmside.c:2590, called from 3033].

On the bench the Qubes sources of vchan-xen 4.2.8, qubesdb 4.3.4 and qrexec 4.4.2, built
without systemd and PAM, pass an 18-point self-test (18 of 18 in ten runs of the reproduction),
including qrexec calls in both directions. Guest-initiated calls went through an allow-all
policy stub, so real policy evaluation was not exercised, and the binaries were linked against
Xen 4.17 libraries, not those of R4.3 [measured here, emulated; `test/xen-harness/README.md`].
The image's own agents close most of that gap: qrexec 4.3.15 (release4.3, one local patch),
qubesdb 4.3.4, vchan-xen 4.2.8 and qubes-gui 4.4.2 (main, one local patch), built against
Debian 13's libxen 4.20.4, which is what a stock Qubes Debian 13 template links against, pass
65 checks on the qtb kernel under the bench's Xen 4.17 (two runs of the last build, with the
layouts `us` and `de`), with calls from dom0 as root and as uid 1000 [measured here, emulated;
`guest/agents/README.md`]. The five source commits are pinned, and the build checks their
signed tags against the keys of Qubes developers [source reading: `guest/agents/sources.txt`,
`sources.sh`]. Xen 4.19 remains untested.

The patch to the GUI agent concerns strings that an X client chooses. The unpatched agent
writes the names of unknown atoms, up to 64 KiB each, to its log at the default level and frees
neither them nor some window properties: 300 `SelectionRequest` events of a client without
privileges added 18 MB to the log and as much to the memory of the agent, which runs as root;
with the patch nothing grew [measured here, emulated; `guest/agents/README.md`,
`tests/guid-test.sh`]. One more leak of this kind was found after the images were finished and
is not in the patch: the picture of a pointer larger than 512 pixels, 8 bytes per pixel, each
time such a pointer is shown [source reading: qubes-gui-agent-linux (main)
gui-agent/vmside.c:502-509; `docs/upstream-notes.md`].

### 5.2 Kernel interfaces

The agents use `/dev/xen/evtchn`, `gntalloc` (server side of every vchan, and window sharing in
the Xorg driver), `gntdev`, `privcmd` and `xenbus`. All five drivers can be built in [source
reading: linux drivers/xen/evtchn.c:701, gntdev.c:1186, gntalloc.c:573, privcmd.c:1689,
xenbus/xenbus_dev_frontend.c:708]. Stock guests set mode 0660 and group `qubes` through a udev
rule [source reading: qubes-linux-utils udev/udev-qubes-misc.rules]; without udev PID 1 does
it. qtb is stricter, because the kernel runs with `xen_privcmd.unrestricted`: `gntalloc` is
`root:qtbx` 0660 (the X server's own group, which qtb-socks also has), `evtchn`, `xenbus`,
`privcmd` and `hypercall` are `root:qubes` 0660 (qtb-socks and its `qrexec-client-vm`), `gntdev`
and anything else `root` 0600; the browser's user is in neither group. The sets come from
tracing the X server and `qrexec-client-vm` on the bench [measured here, emulated;
`guest/agents/README.md`]. Two kernel parameters are needed that stock guests get by other
means:

- `xen_privcmd.unrestricted`. On 6.18 stable kernels (checked: .68 and .71; absent in v6.18.0)
  privcmd is restricted by default, and vchan then treats its peer as disconnected. dom0 adds
  the parameter through its default kernel options, which `no-default-kernelopts` removes. The
  parameter is ignored under kernel lockdown, so the kernel must not enable lockdown [source
  reading: linux drivers/xen/privcmd.c:76-79,1705,1725-1737; qubes-core-vchan-xen
  vchan/io.c:249-275; qubes-core-admin qubes/config.py:70-82]. On the bench, without it, the
  qrexec handshake still reports connected, but qubesdb-daemon dies with "FATAL: vchan error
  while waiting for DB sync", the kernel logs "xen:xen_privcmd: No target domain found,
  blocking all hypercalls" and qrexec calls time out [measured here, emulated; reproduced].
- `xen_gntalloc.limit`. The driver's default is 1024 grants; the stock agent start script
  writes 1073741824 to the corresponding sysfs parameter [source reading: linux
  drivers/xen/gntalloc.c:73; qubes-gui-agent-linux
  appvm-scripts/usr/lib/qubes/qubes-gui-agent-pre.sh:31]. Given on the kernel command line the
  value took effect on the bench [measured here, emulated].

### 5.3 How the agent runs a service

A service backed by a unix socket needs no shell, no PAM session and no `exec` of a service
binary [source reading: qubes-core-qrexec libqrexec/exec.c:63-215,776-948,
agent/qrexec-agent.c:154-358]. It is not free of process creation: for every normal call the
agent forks a child that executes `logger` for the service's stderr, socket services included,
and that child exits with status 126 if `logger` is missing [source reading:
libqrexec/open_logger.c:25-32, called from agent/qrexec-agent-data.c:150-161,301-303]. What the
caller sees in that case was not traced; the image ships a stub `logger`.

For executable services a root agent built with PAM opens a PAM session and wraps the call in a
login shell. A non-root agent executes services directly but rejects any request for a user
other than its own [source reading: agent/qrexec-agent.c:174-190]. An agent built without PAM
runs services under its own uid whatever user was requested, and still wraps every executable
service in `/bin/sh -lc` [source reading: agent/qrexec-agent.c:351-361,
libqrexec/exec.c:171-213]. The image's agent is qrexec 4.3.15 with one local patch, not
upstream (`guest/agents/patches/qrexec-agent-nopam-setuid.patch`): as root it switches to the
requested user with `initgroups`, `setgid` and `setuid` and then executes the service file
directly with `execve`, without a shell, so every file in `/etc/qubes-rpc` must be executable
by itself [source reading: the patch]. Default-user calls ran as uid 1000 on the bench
[measured here, emulated]. The bench harness carries an older form of the patch, for 4.4.2,
that keeps the shell wrapper. A service configured with `wait-for-session=1` makes the agent
run `qubes.WaitForSession` first, without a timeout [source reading: qubes-core-qrexec
qubes-rpc-config/README:75, agent/qrexec-agent.c:552-592].

### 5.4 Services dom0 calls, and as which user

| Service | Caller and moment | User |
|---|---|---|
| `qubes.WaitForRunningSystem` | qubesd, before pausing a preload | default user |
| `qubes.WaitForSession` | the agent, before `wait-for-session=1` services; qubesd on main | default user |
| `qubes.SetMonitorLayout` | `qvm-start-daemon`, after spawning the GUI daemon | default user |
| `qubes.WaitForNetworkUplink` | qubesd, when a deferred netvm is applied; timeout 10 s | root |
| `qubes.SuspendPreAll`, `qubes.SuspendPostAll`, `qubes.SuspendPre`, `qubes.SuspendPost`, `qubes.ResizeDisk` | qubesd, at host suspend and volume resize | root |

[source reading: qubes-core-admin qubes/vm/dispvm.py:506-512,548,
qubes/vm/qubesvm.py:1745,1800,1835-1881, qubes/storage/__init__.py:709-710,
qubes/vm/mix/net.py:395-398, qubes/api/internal.py:307-313,405-411; qubes-core-admin-client
qubesadmin/app.py:975, qubesadmin/tools/qvm_start_daemon.py:596]

The stock implementations of the first two call `systemctl` [source reading:
qubes-core-agent-linux qubes-rpc/qubes.WaitForRunningSystem, qubes-rpc/qubes.WaitForSession],
so a guest without systemd supplies its own. qtb answers both with one program that blocks
until its session reports ready or failed. Called by the bench's dom0 before that point, with a
stand-in for the browser that maps its window 8 s after its start, `qubes.WaitForRunningSystem`
returned 9.4 and 9.6 s after the call, and each time 0.12-0.20 s after the session's ready line
(3 boots, one of them with a slower stand-in) [measured here, emulated;
`guest/init/README.md`]. "Ready" means: a window larger than 200x100 is mapped, and after that
the browser's process group used less than 5 % of one CPU in each of four consecutive 250 ms
intervals, or 20 s have passed [source reading: `guest/init/src/qtb-session.c`]. Natively the
rule fired 2.0 s after the window was mapped in 192 of 226 starts, after 2.25 to 3.0 s in the
other 34, and never by the limit; where the window was looked at, in 72 starts, it was
completely painted [measured here, native container; `test/native/README.md`]. Four intervals,
because the browser is silent for 0.20 to 0.41 s between painting and starting its spare
content processes. Two would be enough for that, but not in a model of a faster CPU, in which
the silence is longer: there they fired too early in 6 of 18 starts (15 of 18 in the series
before), four in none [measured here, native container; `test/native/README.md`]. On the bench
the rule never fired: all 20 completed runs with the real browser ended in the 20 s limit, and
in the two cold starts the window's content reached dom0 4.1 and 4.3 s after "ready" [measured
here, emulated; `test/e2e/README.md`]. A machine too slow for the rule therefore pauses a
browser that is still at work. Of the root calls only `qubes.WaitForNetworkUplink` lies on a
launch path (section 8.2). No caller of `qubes.SetDateTime` was found in R4.3 qubesd.

### 5.5 Shutdown, features, and what is left out

A shutdown request arrives as a xenstore write to `control/shutdown`. The kernel calls
`orderly_poweroff(false)`, which runs the usermode helper `/sbin/poweroff`; if that binary is
missing nothing happens, because the forced fallback is taken only when `force` is set [source
reading: linux drivers/xen/manage.c:197-200,216,325, kernel/reboot.c:849,863,887-893]. With a
static `/sbin/poweroff` the bench domain disappeared 0.64-1.70 s after `xl shutdown` [measured
here, emulated]. The qtb kernel also sets `CONFIG_STATIC_USERMODEHELPER` with the path
`/sbin/poweroff`, so every usermode-helper call of the kernel, not only this one, executes that
file with the caller's own argument list [source reading: `kernel/hardening.config`; linux
kernel/umh.c:368-369]. The image's `/sbin/poweroff` therefore acts only when called as root
under the name `poweroff` (`DESIGN.md` section 3).

The image carries none of the stock scripts that announce features, so `qrexec=1`, `gui=1` and
the `supported-rpc.*` entries are set from dom0. Without feature `qrexec` dom0 does not wait
for the agent at all [source reading: qubes-core-admin qubes/vm/qubesvm.py:2155-2211].

Left out, and what replaces each [inference from the readings above]: systemd, by a PID 1
that starts the three daemons, with qubesdb built with `SYSTEMD=0`; udev, by PID 1 setting the
device modes (hot-plug matters only with a netvm); PAM, by an agent built without it or by
socket-backed services; the D-Bus daemon, by nothing (section 7.4); xinit, Xsession and a
window manager, by the agent, which starts Xorg and announces itself as window manager [source
reading: qubes-gui-agent-linux gui-agent/vmside.c:1866]; Python, needed only by stock services
such as `qubes.StartApp`, by nothing.

### 5.6 Prior art

- The Mirage firewall unikernel logs "QubesDB and qrexec agents connected in 0.041 s", counted
  from the start of its own start function; domain build and unikernel boot are excluded
  [published measurement: qubes-mirage-firewall README.md:182, a 2022 sample;
  unikernel.ml:50-62]. No other published handshake time for a minimal guest was found.
- In February 2025 a developer reported, for a stock systemd guest on his machine (release not
  named; the numbers "looked smaller in 4.1 on the same machine"), about 530 ms for a call to a
  running qube and 6 s for a call to a small qube that was not running, "out of which the
  qubes-qrexec-agent.service takes 2,8s to start". The critical chain he attached shows that the
  unit itself takes 20 ms and is started about 2.87 s into user space, after
  `systemd-user-sessions.service`, `network.target`, `qubes-iptables.service` (315 ms) and
  `systemd-binfmt.service` (327 ms) [published measurement:
  <https://groups.google.com/g/qubes-devel/c/eKOYG8BHQ2s/m/Lbn-isFQAQAJ>, 2025-02-09].
- Alpine packages of the Qubes agents with one-command OpenRC scripts exist outside Alpine's
  own repositories ([qports](https://ayakael.net/forge/qports), HEAD b454994 of 2026-11-29).
  At that commit qubes-vm-core, qubes-vm-gui and qubes-vm-qrexec are 4.4.2, qubes-db-vm is
  4.3.3, qubes-libvchan-xen 4.2.8 and qubes-vm-utils 4.3.18 [source reading: the APKBUILD
  files]; compatibility with an R4.3 dom0 was not checked.
- Qubes builds the root filesystem of its Linux stub domain as a library closure with a shell
  PID 1 that starts `qrexec-agent` directly [source reading: qubes-vmm-xen-stubdom-linux
  rootfs/gen, rootfs/init].
- No published start time of a systemd-free Linux qube was found.

## 6. Kernel and early boot

dom0 accepts a kernel directory that contains only `vmlinuz`. If that file is a module-less
kernel in uncompressed ELF form, dom0 decompresses nothing, loads no initramfs and attaches no
modules disk, and the guest mounts its root filesystem directly. One Xen-specific patch removes
a timer calibration loop. Everything measured about this kernel was measured in an emulator; it
has not booted on Xen 4.19 or been offered to a real dom0.

### 6.1 What dom0 requires of a kernel directory

- Only the presence of `vmlinuz` is checked. Without an `initramfs` file no `<initrd>` element
  is generated, and without `modules.img` no fourth disk is attached. Disks are `xvda` (root),
  `xvdb` (private), `xvdc` (volatile) and `xvdd` (modules) [source reading: qubes-core-admin
  qubes/app.py:727, qubes/storage/kernels.py:120-159, qubes/vm/qubesvm.py:2035-2041,
  templates/libvirt/xen.xml:59-61,138-144].
- The libvirt template assembles the command line from common defaults, the qube's `kernelopts`
  (at most 512 characters) and boot-mode options. qubesd reads defaults for both from the
  kernel directory (`default-kernelopts-common.txt`, replacing its built-in list, and
  `default-kernelopts-nopci.txt`); the feature `no-default-kernelopts` drops the common part
  [source reading: qubes/vm/qubesvm.py:84-96 (limit), 297-333 (`default-kernelopts-nopci.txt`;
  a template-based qube takes its template's `kernelopts` first), 2694-2718
  (`default-kernelopts-common.txt`), qubes/config.py:70-82, templates/libvirt/xen.xml:63-73].
  The built-in list contains words such as `nomodeset` and `rd_NO_PLYMOUTH` that a kernel
  without initramfs would hand to init as arguments [inference].
- qubesd strips only the newline of the common file and the template inserts no separator, so
  a common file used with the default options must end in a space; the stock package writes
  one [source reading: qubes/vm/qubesvm.py:2694-2718; qubes-linux-kernel (stable-6.18)
  kernel.spec.in:541]. The reproduction caught a missing space in the generated directory: the
  resulting `page_alloc.shuffle=1clocksource=tsc`, booted on the bench, silently left the clock
  source at `xen`. `kernel/mk-qubes-kernel-dir.sh` now adds the space [measured here, emulated].
  The design no longer depends on this: the installer sets `no-default-kernelopts=1` and copies
  the content of both files, joined by single spaces, into `kernelopts` (161 characters), so the
  template emits only `kernelopts` and the boot-mode options and qubesd does not read the common
  file for these qubes [source reading: templates/libvirt/xen.xml:64-65; `dom0/install.sh`;
  `DESIGN.md` section 2].

### 6.2 Image format: decompression happens in dom0

libxenguest takes a plain ELF with a PVH note, a gzip file, or a bzImage whose payload it
decompresses itself (gzip and LZ4 always; xz, zstd, bzip2 and LZO if built in) [source reading:
xen tools/libs/guest/xg_dom_bzimageloader.c:677-832]. Decompression is thus part of the
synchronous domain build of section 2.1.

Decompression of the kernel payload with userspace tools on a Xeon at 2.10 GHz: best of 5 for
the stock kernel, best of 3 for the qtb kernel. Values in brackets are re-timings from the
verification pass (best of 5). This is not libxenguest in a dom0, so only the magnitude and the
ranking carry over:

| Payload | xz | gzip | zstd | lz4 | plain read |
|---|---|---|---|---|---|
| stock 6.18.68: 13,498,428 B to 68,990,768 B | 1062 ms as shipped (1277 ms; other runs 1163-1403 ms) | 435 ms | 150 ms at `-19` (184 ms); 76 ms at `-3` | 60 ms (64 ms) | 16 ms (14 ms) |
| qtb kernel: `vmlinux.pvh` 16,718,568 B, LZ4 bzImage 5,235,712 B; timed on the 16,907,552 B bzImage payload | 233 ms (219 ms) | 104 ms at `-9` (100 ms) | 37 ms at `-22` (31 ms) | 14 ms at `-9` (9 ms) | not timed |

[measured here, native container]

The stock `vmlinuz` is 13,640,192 bytes and its initramfs 7,482,832 bytes compressed
(21,981,184 bytes unpacked, 43 kernel modules); the qtb kernel measured here, the first build,
had 740 enabled configuration symbols and no modules (stripped ELF 16,718,568 B) [measured
here, native container]. The kernel of today has 740 symbols as well, but not the same ones: it
gained `CONFIG_TMPFS_XATTR` and an array bounds check that stops the kernel (section 6.7) and
lost the symbols that only described the build machine's Rust compiler. Its stripped ELF has
16,722,664 B, its LZ4 bzImage 5,264,384 B; two clean builds in different surroundings gave the
same bytes (`vmlinux.pvh` SHA-256 `3e984cb2...`). The build checks the tarball's SHA-256 and
kernel.org's signature [measured here, native container; `kernel/README.md`]. The timings in
sections 6.2 to 6.6 are from the first build. The zstd cells of the two rows use different
levels and are not like for like. On the bench `xl create` was faster with the ELF than with
the LZ4 bzImage of the same kernel in every pair of runs (0.90-0.91 s against 1.05-1.47 s;
reproduction 1.80, 1.44, 1.14 s against 2.12, 2.29, 1.69 s) [measured here, emulated].
`DESIGN.md` installs the ELF as `vmlinuz`.

### 6.3 Initramfs and root image format

With a dom0-provided kernel the stock initramfs loads modules, polls for `xvda` and `xvdc` in
steps of 0.1 s, runs `sfdisk` and `mkswap` for a 1 GiB swap partition on the volatile disk,
sets up a device-mapper snapshot for a read-only root and overlay-mounts the modules disk
[source reading: qubes-linux-utils dracut/simple/init.sh:22-136]. It accepts an unpartitioned
`xvda` (lines 44-48), so a custom ext4 image can boot through it. It cannot mount erofs or
squashfs: the stock kernel has both as modules, the initramfs contains neither, and the modules
disk is mounted only after the root [source reading: qubes-linux-kernel (stable-6.18, read on
the web) config-base:10646,10848,10890, same values on main (7.3.9) at 10873,11079,11120;
unpacked initramfs of the 6.18.68 package; init.sh:107-110]. The stock kernel with an ext4
image would thus be the only fallback, and an erofs root needs the custom kernel. The design
provides no such fallback: its build produces erofs images only (`DESIGN.md`;
`guest/rootfs/README.md`).

Read of the Tor Browser tree (302,250,531 bytes in 210 files, bundled tor removed) from a
loop-mounted image on a virtio disk; only the ranking is meaningful:

| Format | Image size | Start-up file set (245.6 MB), cold / warm image, best of 3 | Whole tree, warm image, single run in the verification pass |
|---|---|---|---|
| erofs, uncompressed | 302.3 MB | 226 / 113 ms | 320 ms |
| erofs, lz4 | 222.0 MB | 262 / 199 ms | 412 ms |
| erofs, lz4hc, 64K clusters | 184.0 MB | 234 / 166 ms | not run |
| ext4 | 356.5 MB | 195 / 108 ms | 300 ms |
| squashfs, uncompressed | 301.4 MB | 540 / 254 ms | 537 ms |
| squashfs, lz4hc | 182.5 MB | 387 / 316 ms | 561 ms (lz4) |
| squashfs, zstd | 157.0 MB | 658 / 591 ms | 889 ms |

[measured here, native container]

erofs and ext4 are equal within this method; squashfs is 1.7 to 2.9 times slower than
uncompressed erofs, and zstd squashfs read from a warm image 5.2 times slower (591 against 113
ms). Unpacking the tree from a cpio archive into tmpfs took 429-476 ms (450-706 ms in the
verification pass) before decompression and holds the whole tree in RAM [measured here, native
container]. `DESIGN.md` chooses erofs as a read-only format; these measurements do not separate
it from ext4.

### 6.4 Published boot-time work on Xen PVH and microVMs

- Edera's kernel tree carries two PVH fixes, "x86/xen: take the early CPU frequency from the
  hypervisor" and "xen/xenbus: wake the boot device wait when a backend changes state", merged
  as the pull request "xen: improve boot time on PVH by 200ms" (title second-hand): a
  512 MiB PVH guest reached "Run /init as init process" at 0.330 s of kernel time before and
  0.118 s after. PIT calibration accounted for 48 ms per boot, and the xenbus device wait
  overslept by 79 ms at HZ=100 [published measurement:
  <https://github.com/edera-dev/linux/pull/7>, merged 2026-09-25;
  <https://github.com/edera-dev/linux/pull/28> for 6.18-lts]. Neither fix is upstream [source
  reading: torvalds/linux master arch/x86/xen/time.c and
  drivers/xen/xenbus/xenbus_probe_frontend.c (`wait_loop()` still sleeps `HZ/10`), fetched
  2026-12-24].
- Firecracker, a KVM monitor, specifies at most 125 ms from start to guest init with the
  serial console disabled. Its authors report that decompressing the kernel during boot adds
  about 40 ms, a distribution kernel a further 900 ms, and a serial console up to 70 ms
  [published measurement:
  <https://raw.githubusercontent.com/firecracker-microvm/firecracker/main/SPECIFICATION.md>,
  <https://files.usenix.org/s3fs-public/cdn/nsdi20-paper-agache.pdf>, 2020]. On Xen 4.8 a
  LightVM guest with a 9.5 MB image was created in 360 ms and booted in a further 180 ms
  [published measurement: LightVM, link in section 2.3].
- Zeroing freed memory at boot is costly. The stock Qubes kernel sets
  `INIT_ON_FREE_DEFAULT_ON=y` [source reading: qubes-linux-kernel config-qubes:49-50]; reports
  give about 1 s (7th-generation i7) and 0.65 s (11th-generation i7) for 4 GB, and about 3 s
  on an i7-8650U [published measurement:
  <https://github.com/QubesOS/qubes-issues/issues/8228>]. In QEMU's instruction-counting mode
  the qtb kernel's boot to init grew from 160.5-168.6 ms of virtual time to 352.6 ms with
  `init_on_free=1` at 1 GiB, and from 244.1 ms to 971.2 ms at 4 GiB (the latter a single run,
  not repeated in the reproduction); `mitigations=off` changed nothing (168.7 ms), and
  `init_on_alloc=0` gave 155.8 and 151.8 ms, about 11 ms under the baseline mean with two runs,
  at the edge of the 8 ms spread [measured here, emulated; relative costs only].

### 6.5 Memory: fixed size, no populate-on-demand

With `maxmem` 0 libvirt sets the current memory equal to the maximum and Xen builds the domain
without populate-on-demand [source reading: qubes-core-admin templates/libvirt/xen.xml:10-19;
xen tools/libs/guest/xg_dom_x86.c:1368-1369]. Stock R4.3 guests avoid populate-on-demand
differently: their kernel is marked as supporting memory hotplug, so they start with the
initial size and grow by hotplug [source reading: qubes/vm/qubesvm.py:2054-2082]. The qtb
kernel has neither hotplug nor the marker, and the installer does not set the feature
`memory-hotplug`, which qubesd consults before the marker and which can force hotplug on or off
from dom0 [source reading: qubes/vm/qubesvm.py:2054-2082; `dom0/install.sh`]. With `maxmem`
above `memory` and that feature unset its domain would be built populate-on-demand and would
have to balloon down during boot.

On the bench that ballooning dominated the boot: 267 s before init with 400 of 2000 MiB under
shadow paging; in the reproduction 21.2 s under shadow paging and 8.7 s with HAP at 400 of 800
MiB, not proportional to the gap [measured here, emulated]. Qubes PVH guests never run under
shadow paging, so the magnitudes say nothing about hardware; only the direction supports
`maxmem=0`. Building memory hotplug into the kernel instead was not examined.

### 6.6 The bench and the kernel experiments

The bench runs Xen 4.17 with a PV dom0 and a PVH guest inside QEMU without hardware
virtualisation (`test/xen-harness/README.md`). Under stock QEMU 8.2.2 the guest runs with
shadow paging; a patched QEMU 9.2.4 offers HAP but triple-faults often. From `xl create` to a
connected qrexec agent the reproduction measured 13.54-18.18 s in nine runs (median 15.63 s)
and 247.4 s in a tenth, in which the guest sat idle for 229.5 s until "random: crng init done";
the cause was not established. Emulation slows a shell loop 17-21 times and fork plus exec in
the shadow-paged guest 46-59 times, so the bench distorts the mix of costs as well as their
size [measured here, emulated; the factors 17 and 46 are in `test/xen-harness/README.md`; the
start times and the factors 21 and 59 come from a repetition whose logs are not in this
repository]. QEMU can also deliver an interrupt twice, which ends in a panic of the guest's
kernel: it happened in 6 of 8 runs of the bench's self-test with a single TCG thread, a setting
that makes it frequent, and in none of 16 with a one-line patch to QEMU [measured here,
emulated; `test/e2e/README.md`]. The kernel experiments changed paging mode part-way through
(HAP under QEMU 9.2.4 until about 21:17 UTC, shadow under QEMU 8.2.2 afterwards). The record of
each run names its mode, but the first write-up did not mention the switch and four comparisons
crossed it; the reproduction repeated the affected comparisons within one mode [measured here,
emulated].

Times in seconds on the bench; they support only the verdict in the last column:

| Comparison | Original | Reproduction | Verdict |
|---|---|---|---|
| Calibration patch, time to init: unpatched / patched | 5.75, 5.39 / 3.00, 2.19 | 4.37, 4.98 / 2.21, 2.06 | holds |
| Calibration patch, unpause to first console line | 3.73-3.92 / 0.29-0.47 | 2.88, 3.18 / 0.62, 0.43 | holds |
| qtb kernel / the bench's general-purpose kernel, time to init | 2.58 / 5.41 | 2.66, 3.07 / 8.69, 10.23 | holds |
| Same, unpause to qrexec connected | 4.50 / 7.35 | 4.71, 5.38 / 11.01, 12.63 | holds |
| KASLR under Xen direct boot | last initcall address equals `System.map` on Xen with the bzImage (plain QEMU: equal with the ELF, randomised with the bzImage) | equal on Xen with the ELF, one run | holds: inert |
| 1 vCPU / 2 vCPUs | 1.08-1.31 / 1.78-2.14 | read from logs | holds on a bench CPU without constant TSC |
| erofs root on `/dev/xvda`, no initramfs | init at 1.94, one run | booted with the full production command line | holds |
| Populate-on-demand | 267 before init at 400 of 2000 MiB | 21.2 (shadow), 8.7 (HAP) at 400 of 800 MiB | direction only |
| `quiet` / no `quiet` | 1.48-1.69 / 2.42 | same paging mode: 1.75, 1.74, 1.81 / 1.63, 2.11 | fails |
| Virtual terminal support, `chr_dev_init` | 283 ms / 37 ms | same paging mode: 69.7 ms / 22.3 ms; whole boots equal | overstated |
| Run-to-run noise | 2-13 % | maximum over minimum 1.34 | fails: about +-15 % |

[measured here, emulated; `kernel/README.md`]

The calibration result has a mechanism behind it. An unpatched 6.18.71 PVH guest takes 104,080
VM exits per boot on the bench, of which 100,004 are reads of I/O port 0x42 from
`quick_pit_calibrate` [measured here, emulated]. Xen overrides only
`x86_platform.calibrate_tsc`, not `calibrate_cpu`; KVM overrides both [source reading: linux
arch/x86/xen/time.c:569, arch/x86/kernel/kvmclock.c:323-324, arch/x86/kernel/tsc.c]. The patch
in `kernel/patches/` sets `calibrate_cpu` to the hypervisor's value; the identical line is in
Edera's tree [source reading: edera-dev/linux (6.18-lts) arch/x86/xen/time.c:570]. The loop ends
by count, not by time: every read returns 0xff, the first value it waits for, so
`pit_expect_msb()` runs its 50,000 rounds of two reads, and four reads before and after make the
100,004 [source reading: linux arch/x86/kernel/tsc.c:531-557,601-606]. Edera's commit message
puts it at 48 ms of every boot (and calls it a 50 ms timeout) for a 512 MiB PVH guest; the
machine is not described [published measurement: commit "x86/xen: take the early CPU frequency
from the hypervisor" of the pull request in section 6.4]. The stock Qubes kernel has no such
patch, so stock qubes presumably pay it too [inference]. The xenbus wait addressed by Edera's
second fix is not patched in the qtb kernel.

### 6.7 Open risks in the kernel configuration

- **ACPI without PCI.** PVH requires ACPI. With `CONFIG_PCI=n` ACPICA logs three errors per
  boot ("AE_BAD_PARAMETER, During Region initialization") but parses the static tables, brings
  up both vCPUs and powers off correctly on the Xen 4.17 bench [measured here, emulated;
  source reading: linux drivers/acpi/acpica/evhandler.c:26-31,378-405]. A variant with PCI was
  not built, and Xen 4.19 is untested.
- **Extended attributes on tmpfs.** The kernel measured in sections 6.2 to 6.6 had
  `CONFIG_TMPFS_XATTR` off. An overlay with a tmpfs upper layer then still mounts (the kernel
  logs "overlayfs: failed to set xattr on upper") and files can be created, changed and
  removed, but removing or renaming a directory that exists in the image fails with EIO, under
  plain QEMU and on the Xen bench; both work on the build machine's 6.18.44 kernel, which has
  the option [measured here, emulated; `guest/init/README.md`]. overlayfs keeps its "opaque",
  "redirect" and "metacopy" marks in `trusted.overlay.*` attributes of the upper layer, and a
  tmpfs stores extended attributes only with this option [source reading: `kernel/README.md`,
  section on overlays]. The production configuration now sets it (`kernel/storage-fs.config`).
  A test of 82 overlay operations passed completely on the rebuilt kernel, under plain QEMU (2
  CPUs, 1 GiB, erofs in a RAM disk) and on the Xen bench (shadow paging, 2 vCPUs, 400 MiB,
  erofs root on `xvda`, production command line); on the build without the option 31 checks
  failed in both places [measured here, emulated; `kernel/README.md`]. The option adds 1,344
  bytes of kernel text. Its side effect is that `user.*` attributes become available on every
  tmpfs, to the browser's user as well.
- **Built-in netfront.** `boot_wait_for_devices()` holds back init until every built-in
  frontend has connected: up to 30 s for all devices, then until second 270 for those whose
  driver is not marked `not_essential`, and netfront is not so marked [source reading: linux
  drivers/xen/xenbus/xenbus_probe_frontend.c:196-220,267-322,501-511;
  drivers/net/xen-netfront.c:2694]. With a netvm the kernel would wait for the tor qube's
  backend. A bench test with a netback in dom0 shows that this kernel boots with a vif, that
  the interface is configured at boot, and that after `xl network-detach` and `network-attach`
  `qubes.WaitForNetworkUplink` returned after 0.7 s [measured here, emulated;
  `guest/init/README.md`]; how long the kernel waits behind a real network qube is unmeasured.
  The same wait makes `rootwait` unnecessary for `xvda`.
- **Virtual terminals.** The kernel keeps `CONFIG_VT` as a conservative default. Xorg with
  only the Qubes dummy driver does not open a console, because the driver sets
  `HW_SKIP_CONSOLE` [source reading: xorg-server hw/xfree86/common/xf86Init.c:421-436;
  qubes-gui-agent-linux xf86-video-dummy/src/dummy_driver.c:1457-1469]. A kernel without
  `CONFIG_VT` was built and boots on the bench as fast as the one with it (section 6.6), but
  Xorg and the GUI agent have run only on the kernel with `CONFIG_VT`; whether Xorg starts on a
  kernel without it was not tried.
- **PV console.** Console writes block the guest only when the 2048-byte output ring is full
  [source reading: linux drivers/tty/hvc/hvc_xen.c:96-106,118-146]; `quiet` stays the default
  although its effect did not reproduce.
- **Firefox sandbox.** The browser needs seccomp filters with thread synchronisation,
  unprivileged user namespaces, `/proc/self/ns/*` and `memfd` [source reading: tor-browser
  security/sandbox/linux/SandboxInfo.cpp:63,97-100,139-146]. A probe program passed 77 of 78
  checks under Xen on the bench; the failing one, `getrandom` with `GRND_NONBLOCK`, reflects
  the bench CPU's lack of RDRAND [measured here, emulated]. The browser itself has since run on
  this kernel under Xen 4.17, with no sandbox setting changed: it painted its start
  page and loaded pages from a SOCKS stub in every end-to-end run [measured here, emulated;
  `test/e2e/README.md`].
- **Differences from the Qubes kernel configuration**: no PCI, no modules, no PV support, HZ
  250, no 32-bit emulation, io_uring, `bpf()` system call (classic BPF for seccomp filters and
  its JIT stay built in), IPv6, cgroups, transparent huge pages or swap. *Weaker*: no AppArmor,
  SELinux, Landlock or lockdown (lockdown must stay off, section 5.2), `INIT_ON_FREE` off, no
  KFENCE, no support for user shadow stacks. *Stronger*: nothing can be loaded into the kernel,
  the kernel can start one program only (`/sbin/poweroff`), and `UBSAN_BOUNDS` with
  `UBSAN_TRAP` ends the qube at an array index out of bounds, where the Qubes kernel logs a
  line and goes on [source reading: `kernel/README.md`; qubes-linux-kernel config-base,
  config-qubes]. The check costs 0.7 ms of boot in instruction-counting mode (170.1 against
  169.4 ms), and a bad index did stop a test kernel [measured here, emulated;
  `kernel/README.md`]; its cost while the browser runs was not measured.

## 7. Tor Browser 16.0.4

Tor Browser 16.0.4 starts as `./firefox.real` with `TOR_PROVIDER=none` and a SOCKS socket; on a
read-only installation it needs either `--profile DIR` or a writable `TorBrowser/Data` (section
7.4). The bundle's launch scripts, its tor, a control port, a session bus, a window manager and
a `passwd` entry are unnecessary. With a seeded profile a warm start reached a mapped window in
about 1.1 s and used about 1.4 CPU-seconds in the probe on the test host, and the finished image
reached it in 0.98 s (section 7.7). These are native container figures, not Qubes figures.

### 7.1 The bundle

Tor Browser 16.0.4 is Firefox ESR 153.9.0, build ID 20261207140000. The tarball is 150,176,148
bytes; its SHA-256 matches the published sums file, and the image build verifies the tarball's
detached signature with gpgv against the Tor Browser Developers key (primary
EF6E286DDA85EA2A4BA7DE684E2C6E8793298290); the signature of the sums file itself was not
checked. Extracted it is 375,509,071 bytes in 221 files. The bundled tor directory (73,258,540
bytes) is never opened when tor runs elsewhere; without it, the documentation and the top-level
`.desktop` file 301,047,901 bytes (287.1 MiB) remain, of which `libxul.so` is 173,787,184 bytes
and the bundled fonts 52,990,941 bytes. The binaries need glibc (at most GLIBC_2.18, and
GLIBCXX_3.4.26 for `libxul.so`; the wrapper's `abicheck` helper references GLIBCXX_3.4.28 and is
not needed when `firefox.real` is started directly), which rules out a musl userland for the
official build [measured here, native container].

### 7.2 Running without a local tor

`TOR_PROVIDER=none` is mandatory. Without it the browser selects its C-tor provider even when
`TOR_SKIP_LAUNCH=1` is set; that provider waits for a control-port connection and applies the
SOCKS settings only afterwards. `TOR_PROVIDER=none` selects a provider that only applies the
SOCKS settings and also disables launching tor, so `TOR_SKIP_LAUNCH` adds nothing. The
endpoint comes from `TOR_SOCKS_IPC_PATH` (unix socket) or `TOR_SOCKS_HOST` and
`TOR_SOCKS_PORT` [source reading: tor-browser
toolkit/components/tor-launcher/TorProviderBuilder.sys.mjs:408-419,
TorProvider.sys.mjs:190-249, TorProviderNone.sys.mjs:12-18,
TorLauncherUtil.sys.mjs:422-427,493-528,535-553].

Observed with `TOR_SKIP_LAUNCH=1` alone and no control port: the configured SOCKS endpoint is
never used (0 connections at the stub). The browser keeps the default 127.0.0.1:9150; with
nothing listening there every load ends in "proxy server is refusing connections", and with a
listener there browsing works. After 10-12 s (12.2 s in the reproduction) a warning bar says
"Tor Browser can't communicate with your external Tor application". The browser never goes
direct, on the strength of the default proxy preferences of a fresh profile, but it does not use
the tor it was pointed at [measured here, native container; reproduced].

Lost in this mode, by source reading and not exercised: the `NEWNYM` signal on New Identity
(state clearing and the rotation of isolation nonces still happen), the circuit display, the
prompt and key store for onion-service client authentication, and the connection settings.
Whonix keeps a filtered control port for these; the Qubes split-browser project runs Tor
Browser with `TOR_PROVIDER=none` in production [source reading: qubes-app-split-browser
vm/qubes-split-browser-disp/etc/split-browser-disp/21-tor-browser.bash].

### 7.3 Stream isolation

Isolation is carried in-band. The probe's stub saw the browser offer only SOCKS5
username/password authentication [measured here, native container]. The username is
`<first-party domain>:<container id>` and the password combines a random nonce per first-party
domain with one per container. Both nonces are cleared on New Identity, before and
independently of the `NEWNYM` call [source reading: tor-browser
toolkit/components/tor-launcher/TorDomainIsolator.sys.mjs:35,41,255-269,278-289,368-379,396-429,
452-456]. Any byte-transparent transport preserves this as long as tor's `IsolateSOCKSAuth`
(its default) is in force. The flags the browser expects of its own tor's SOCKS port are
`ExtendedErrors IPv6Traffic PreferIPv6 KeepAliveIsolateSOCKSAuth` [source reading: tor-browser
browser/app/profile/000-tor-browser.js:130]. On a unix-socket listener tor disables
`IsolateClientAddr`, so the credentials are the only thing that separates clients there [source
reading: tor (release-0.4.8) doc/man/tor.1.txt:1498-1525].

### 7.4 What the process needs

- `firefox.real` alone is sufficient when the bundle's own data directory is writable. The
  `firefox` wrapper only runs an ABI check and `exec`; `start-tor-browser` (389 lines of shell
  as shipped) adds nothing that is needed. On a read-only installation the browser needs either
  `--profile DIR` or a writable `TorBrowser/Data`: with neither, an "already running" dialog
  appears 5.7 s after exec, because the profile lock cannot be created.
- The browser runs without session bus, window manager, machine-id and `passwd` entry. With
  `DBUS_SESSION_BUS_ADDRESS=disabled:` it has 10 processes and 191 threads on its start page.
- `/proc` must be mounted, sysfs need not be. Entering the root with plain `chroot()` removes
  the user-namespace layer of the sandbox; `pivot_root` does not.
- `libasound.so.2`, `libdbus-1.so.3` and `libatk-bridge-2.0.so.0` are link-time dependencies
  that are never used.
- A clean exit needs `WM_DELETE_WINDOW` and takes 0.16-0.5 s; `SIGTERM` leaves the profile
  marked as an incomplete start.

[measured here, native container; reproduced; `docs/tb-probe/README.md`]

Whoever starts the browser must survive its restarts. A change of the security level or of the
language, and the restart entries of `about:support` and `about:profiles`, end in the same
function: the browser starts a new copy of itself and exits with status 0 (`LaunchChild()`)
[source reading: tor-browser toolkit/xre/nsAppRunner.cpp:2672-2740]. A launcher that takes this
exit for the end of the session powers the qube off, and since every session starts from the
seed, no level but Standard could ever be used; an earlier build did that. `qtb-session` adopts
the new process: in 18 of 18 restarts to the level Safest the window came back, 1.0 s after the
last click and drawn 1.2-1.3 s after it (at most 1.54 s) [measured here, native container;
`test/native/README.md`].

For the read-only installation `DESIGN.md` makes the data directory writable instead of naming
another profile: a tmpfs overlay over `TorBrowser/Data`, no arguments, the current directory
set to `Browser/`, and `GSETTINGS_BACKEND=memory` in the environment as in upstream's start
script. qtb does not pass `--profile`: one start with and one without the argument wrote the
same files and took 1.26 s and 1.22 s to the window [measured here, native container;
`guest/rootfs/README.md`].

Two path rules follow from the profile code. A relative `--profile` is resolved against the
current directory. A profile inside the bundle's data directory keeps its caches under
`Caches/<same relative path>`, whereas a profile anywhere else, such as a writable copy on
tmpfs, has its cache directory equal to the profile directory, so a seeded start-up cache must
then lie at `<profile>/startupCache` [source reading: tor-browser
toolkit/profile/nsToolkitProfileService.cpp:1449-1476,1716-1748,2971-3027,
toolkit/xre/nsXREDirProvider.cpp:1280-1330].

### 7.5 Runtime closure and what a page can observe

A trace of a first and a later start on Ubuntu 24.04 found 283 files with 357,512,300 bytes
outside the bundle, from 166 packages. Shared libraries are 355.4 MB of that, with libLLVM at
143.5 MB and Mesa's gallium library at 43.6 MB. A root holding exactly the traced closure (283
files, 357.5 MB) reports the same 35 probed values as the full system; in the reproduction the
screenshots were pixel-identical as well. Three roots were built from it:

| Root | Size | Content | Page-visible difference from the full system |
|---|---|---|---|
| R0 | 405.9 MB | traced closure plus files that are only looked up | reference for the two rows below |
| RminA | 354.8 MB | R0 minus everything without page-visible effect | none |
| RminB | 36.7 MB | RminA minus Mesa/LLVM, system FFmpeg and what only they need | no WebGL; no H.264 |

[measured here, native container; reproduced]

For the image that was built (Debian 13 closure) the question was put again, against the right
reference: a stock Tor Browser, unpacked from the tarball and started by its own script on an
ordinary desktop (Xvfb with GLX, a window manager, a sound server). A longer page reports 587
values, among them fonts and text metrics, canvas, WebGL, codecs, every global interface with
its members, and what sound and video do after a real click. The default image, started as a
whole guest by its own init, differs in the two values that are the time, and in nothing else,
also with a screen of 1366x768. The lean image differs in 97 of 588 more: no WebGL, no H.264,
no AAC, and in MP4 no FLAC, MP3 or Opus [measured here, native container;
`guest/rootfs/README.md`, `test/native/README.md`].

The comparison before that, with 167 values and a browser from the project's own package pool as
the reference, had missed two differences, and an earlier version of this report repeated its
result:

- **Sound.** Without a sound server the promise of `AudioContext.resume()` never settles and
  media with a sound track does not play; a page can see that after any click, and pages that
  wait for it stand still. The image now carries PulseAudio with a null sink, which the
  browser's own library starts when a page opens an audio device, and nothing before that: the
  first sound comes 0.12 s after the click, start of the server included, a second one after
  0.05-0.06 s, and the server holds 3 MiB [measured here, native container;
  `test/native/README.md`]. Without the option `norewinds=1` the sink takes samples in blocks
  of 2 s and `resume()` settled after 1.4-2.0 s [measured here, native container;
  `guest/rootfs/README.md`].
- **Web Serial.** Any active enterprise policy makes the browser switch off `navigator.serial`.
  The policy file that stops the updates (section 7.8) therefore also has to say "ask", the
  browser's own default [source reading: tor-browser
  toolkit/components/enterprisepolicies/EnterprisePoliciesParent.sys.mjs,
  browser/components/enterprisepolicies/Policies.sys.mjs; measured here, native container: with
  the old two-line file and without the sound server 6 values differ].

Not page-visible: system fonts and fontconfig configuration, GSettings, icon
themes, GTK modules, locale files, `ld.so.cache`, sysfs, machine-id and `passwd` [measured
here, native container]. Not visible to a page, but to the user: the traced runs had left out 32
names of pointer shapes, the icons and descriptions of file types and GTK's loader for SVG
images. The image now ships such sets whole (section 9) [measured here, native container;
`guest/rootfs/README.md`]. Fingerprinting resistance is locked on and the font list is
restricted by preference [source reading: tor-browser
browser/app/profile/001-base-profile.js:536,1059]. Not checked: `privacy.spoof_english` and the
sandbox-level preferences. `DESIGN.md` keeps Mesa and FFmpeg in the default image so that
WebGL and H.264 behave as in a stock Tor Browser, and offers the small variant as an option.

### 7.6 Seed profile and start-up cache

- The cache directory must be writable. With a read-only one the browser cannot create its
  `.startup-incomplete` marker, treats the start as following a crash and ignores the cache
  [source reading: tor-browser toolkit/xre/nsAppRunner.cpp:5023-5038,5747-5788].
- A seed is invalidated when the installation path differs from the one recorded in
  `compatibility.ini`: 1.326 s and 1.472 CPU-s to first paint against 0.936 s and 1.106 CPU-s,
  and 24 MiB more memory. Modification times of the installation do not matter. Those inside
  the profile do: without them the extension cache is rebuilt and memory rises by 12-15 MiB,
  though first paint is unchanged [measured here, native container; reproduced].
- An empty profile costs 0.5-0.9 s and 0.8-1.0 CPU-seconds to first paint more than an
  initialised one (0.99 CPU-s in the original batch, 0.79 in the reproduction, 0.86 on the
  built image) and 64-67 MiB of proportional set size. A first run leaves a 31.7 MB profile,
  17.3 MB of it start-up cache [measured here, native container].
- Identifiers created per profile (28 were found), and so shared by every instance of one seed
  unless scrubbed: the extension UUIDs of NoScript and the default theme (in `prefs.js`,
  `webext.sc.lz4`, `addonStartup.json.lz4` and a storage directory name, with `storage.sqlite`),
  `nimbus.profileId`, `toolkit.profiles.storeID` and the Profile Groups database named after it,
  add-on sync GUIDs in `extensions.json`, and the GUIDs in `places.sqlite`, `favicons.sqlite`
  and `bookmarkbackups/`. Telemetry identifiers are fixed dummies, and no key or certificate
  database exists after a first run [measured here, native container;
  `guest/rootfs/README.md`]. After the image's scrub none of the seeding runs' identifiers
  remained, two starts each ended with 28 identifiers that differed from each other and from the
  seed, and the scrub cost no measurable start time (window after 0.93 s against 0.96 s with the
  unscrubbed seed) [measured here, native container]. Whether an identifier outside these 28
  kinds exists was not established; they were found by comparing profiles of independent runs.

A seed built from a different browser build was not tested.

### 7.7 Start-up cost

Test host: 4 vCPUs of a 2.1 GHz Xeon, Xvfb at 1920x1080x24, no window manager, other load
present. The same configuration measured in batches an hour or more apart differed by about
20 % in time to first paint (1.111 s to 0.894 s) and by 27 % in CPU time (1.35 to 0.99 CPU-s),
so only rows of one interleaved batch are comparable. Median (range). Memory is the sum of the
proportional set sizes of the browser's processes, converted from kB to MiB.

| Case | Original | Reproduction |
|---|---|---|
| Warm, initialised profile: window mapped | 1.073 s (1.025-1.230) | 1.055 s (0.907-1.152) |
| Same: first chrome paint | 1.111 s (1.071-1.273) | 1.103 s (0.941-1.212) |
| Same: CPU time to first paint | 1.353 s | 1.391 s |
| Same: proportional set size after 15 s | 386.2 MiB (395,512 kB) | 389.6 MiB |
| Warm, empty profile: first chrome paint | 1.983 s (1.598-3.248), 2.345 CPU-s | 1.636 s (1.530-2.047), 2.177 CPU-s |
| Bundle and closure evicted from the page cache: first chrome paint | 1.584 s (1.486-1.690), 1.356 CPU-s | 1.796 s (1.737-1.917), 1.703 CPU-s |
| Whole page cache dropped: first chrome paint | 2.047 s (1.499-4.615) | not re-run |

[measured here, native container]

The reproduction confirmed the warm figures and the CPU and memory cost of an empty profile;
the cold figure did not reproduce within the original range. In a root built from the closure,
where nothing is shared with other processes, memory after 15 s is 413-417 MiB, the better
estimate for a VM; the small root without Mesa needs 346-349 MiB, and Xvfb adds 47 MiB. Total
CPU after 15 s is 2.9 s with an initialised profile and 4.7 s with an empty one. Differences
between the wrapper, `firefox.real` directly and the two D-Bus settings were inside the noise
(medians 0.894-0.958 s). `start-tor-browser` measured 1.121 s (0.997-1.821) in the same batch,
but on a writable copy, under higher load and with a first run among its five starts, so it is
not comparable [measured here, native container]. Start-up figures recorded earlier in the
source review were single local runs that the verification pass did not re-run (verdict:
unverifiable); they are superseded by the probe figures above and are not used. No published
start-up benchmark of Tor Browser 16 was found.

**The built image.** The figures above are from the probe: the unmodified tarball in an Ubuntu
24.04 container. The finished image maps its window 0.98 s [0.94-1.04] after the browser's exec
when it is in the page cache and 1.30 s [1.15-1.41] when it is not (7 runs each) [measured
here, native container; `guest/rootfs/README.md`]. With its real init, X server and agent the
window is mapped 0.94 to 1.35 s after the start of PID 1 (medians of eight variants: default or
lean image, warm or cold, with or without the warmer; 9 runs each) [measured here, native
container; `test/native/README.md`].

The table is from the first complete build of the image, because the comparisons in it were not
all repeated. It compares the root that is shipped, the pruned Debian 13 closure with the
seeded and scrubbed profile, with its alternatives: started without arguments, natively in the
build container (kernel 6.18, 4 cores, no Xen), Xvfb at 1920x1080x24, a SOCKS stub in place of
tor, 5 interleaved runs per configuration on an otherwise idle machine, median
[minimum-maximum] [measured here, native container; `guest/rootfs/README.md`]:

| Case, first complete image build | exec to window mapped | first paint | CPU to first paint |
|---|---|---|---|
| Pruned root, scrubbed seed | 0.93 s [0.86-1.02] | 0.96 s | 1.30 s |
| Pruned root, unscrubbed seed | 0.96 s [0.89-0.99] | 1.00 s | 1.34 s |
| Pruned root, empty profile | 1.48 s [1.40-1.61] | 1.52 s | 2.20 s |
| Default erofs image on a loop device, warm | 0.98 s [0.92-1.04] | not recorded here | 1.20 s |
| Same, image evicted from the page cache and mounted afresh | 1.30 s [1.24-1.43] | not recorded here | 1.24 s |
| Default against lean image, alternating batch, warm | 1.20 s [1.19-1.35] against 1.15 s [1.08-1.36] | | 1.42 against 1.35 s |
| Same batch, cold | 1.61 s [1.54-1.76] against 1.44 s [1.37-1.56] | | 1.53 against 1.37 s |

The lean image is the build variant without Mesa's software renderer and the system FFmpeg
(section 7.5). The seed takes 0.5 to 0.7 s (about 40 %) off the time to the window and about 40
% off the CPU time to first paint in each of four sessions. Machine speed drifted by up to 30 %
between sessions, so only rows of one batch compare; the alternating batch ran in a slower half
hour than the batch of the two rows above it. With an X server without GLX, as the guest has
it, the finished default and lean images need the same time to the window within the spread:
0.99 against 0.97 s warm, 1.24 against 1.26 s cold (5 runs each) [measured here, native
container; `guest/rootfs/README.md`].

Memory at idle, as the sum of proportional set sizes over the browser's control group, 5 runs:
383 MiB [378-384] for the default image on the start page (217 MiB anonymous, 152 MiB
file-backed, 15 MiB shared memory) and 525 MiB [523-613] with a test page loaded; 375
MiB [373-378] and 438 MiB [427-441] for the lean image. Against an X server that offers GLX the
default browser holds 43 MiB more, because its main process then maps Mesa and LLVM for itself;
that is why the server's GLX module is not shipped (section 9.2). The X server, the Qubes agents
and the tmpfs are not included in these figures; with them the whole guest userland held 448 MiB
(446-449) from the default and 433 MiB (430-434) from the lean image when it was ready [measured
here, native container; `guest/rootfs/README.md`, `test/native/README.md`].

Tor Browser means to keep one spare content process instead of three on a machine with 4096 MiB
or less, but computes that limit as `4096 * 1024 * 1024` in 32 bits, which is 0, so a guest of
2000 MiB gets three [source reading: tor-browser dom/ipc/PreallocatedProcessManager.cpp,
`RereadPrefs()`; measured here, native container: the preference at 4095 gives one, at 4096
three]. One instead of three would save about 13 MiB, at idle and with five tabs [measured here,
native container; `test/native/README.md`]. qtb keeps upstream's value.

As uncompressed erofs the finished images have 720,408,576 bytes (687 MiB, default) and
433,725,440 bytes (414 MiB, lean); the first complete build had 704,892,928 and 401,907,712.
The sound server and the full sets of pointers, icons and file types came since, the X server's
GLX module went. The image's hash changes with every build, because every build makes a new
profile seed; the kernel, the base, the agents, init and qtb-socks come out byte-identical from
the same sources, packages and compiler [measured here, native container;
`guest/rootfs/README.md` and the components' READMEs].

Compression was measured and is off by default. `lz4hc` makes the default image 41 % smaller
(421,855,232 bytes) and `zstd` 43 %. On this machine's disk and from the page cache the window
comes 0.12-0.16 s later with `lz4hc` and 0.35-0.50 s later with `zstd`; with reads throttled to
150 MB/s `lz4hc` wins, 2.04 s [1.95-2.26] against 3.08 s [2.95-3.26], and at 500 MB/s it does
not. `zstd` was never faster than `lz4hc` [measured here, native container, 5 runs per cell on
an earlier build; `guest/rootfs/README.md`]. A compressed image was never booted in a virtual
machine.

The start times and memory figures of this section are native; the image itself has since been
booted on the bench, in both variants [measured here, emulated; `test/e2e/README.md`].

### 7.8 Network activity at start, and cold I/O

The onion-alias updater fetches a ruleset timestamp from securedrop.org at start if the
profile's last check is older than 24 hours or a channel has no ruleset; otherwise it arms a
timer for the remainder of the 24 hours since the last check. With `TOR_PROVIDER=none` it does
not wait for a bootstrap signal [source reading: tor-browser
browser/components/onionservices/OnionAliasStore.sys.mjs:22-24,283-285,
292-301,403-431,495-516]. In the probe runs, where no fetch could succeed, the request was
issued on every start [measured here, native container]. For a pool this means that a virgin
profile, or a seed older than a day, makes every member emit one Tor stream at preload time,
unrelated to any user action, and that a member paused across the deadline issues the request
on unpause. The preference `browser.urlbar.onionRewrites.enabled` switches the updater off
together with the SecureDrop aliases; rebuilding the seed daily avoids the request without that
behaviour change [inference]. `DESIGN.md` holds all traffic back until the qube is in use (its
section 6). That is what happens: on the bench the browser made exactly ten connection attempts
for securedrop.org:443 right after its start; in a pool hit the closed gate refused them, and
it did not try again before it was restarted for another security level [measured here,
emulated; `test/e2e/README.md`]; by its source the next attempt is 24 hours later. The image's
seed therefore carries SecureDrop's signed rule set (45 names, dated 2026-09-10, `lastCheck`
0), so that a pool member knows the names of the day the image was built, not newer ones
[measured here, native container; `guest/rootfs/README.md`].

Two update checks fire about 30 s after start: NoScript's to dist.torproject.org and the
browser's own to aus1.torproject.org. With a new profile on a writable installation both were
seen at 29.9 s; with a seed whose update timers are overdue, as in an image older than a day,
the NoScript check was seen at 30.7 s; on a read-only installation the browser's own check is
not sent only because the updater cannot create its lock file [measured here, native container:
75 s per run, a SOCKS stub that logs each target and refuses; `guest/rootfs/README.md`]. The
probe runs of 15-25 s were too short to see either with an initialised profile. `DESIGN.md`
disables both by enterprise policy (`DisableAppUpdate` true, `ExtensionUpdate` false in
`Browser/distribution/policies.json`, the one file added to the bundle); with the policy the
only request was securedrop.org:443 at start, with a new profile and with the overdue seed
[measured here, native container]. The file has a third setting, `DefaultSerialGuardSetting` 3,
which only undoes a side effect of having a policy at all (section 7.5). NoScript therefore
stays at the bundled version until the image is rebuilt.

Firefox issues one `readahead()` call for all of `libxul.so`, but Linux caps such a request at
max(io_pages, ra_pages) of the backing device: up to 4 MiB on a device with large requests such
as the test host's virtio disk, and 128 KiB on xen-blkfront with its default of 32 indirect
segments. On a cold cache the 174 MB library is therefore read by demand faulting during
start-up [source reading: tor-browser xpcom/glue/FileUtils.cpp:342-344,448-462; linux
mm/readahead.c:339-365,701-731, block/blk-settings.c:85,403, block/blk.h:23,
drivers/block/xen-blkfront.c:138,971,2299-2305]. A sequential read of the start-up file set,
started by PID 1 before the browser, can front-load that I/O [inference]. The image's prefetch
list names 111 files with 574 MiB (lean image: 76 files, 293 MiB). A background read of it,
started alongside the browser, was measured on earlier builds with nearly the same list: it
changed the median time to window of a cold start by -0.27 to +0.05 s in five sessions with the
default image, which is the size of the run-to-run spread, and by -0.10 to -0.27 s in three
with the lean one. The browser's own CPU time to first paint was 0.02-0.20 s lower in every
pair. Reading the list alone took 0.41-0.67 s with the image evicted and 0.09-0.17 s cached (8
runs in two sessions). On that host's virtual disk (1.6-1.9 GiB/s in a sequential read of the
image file) a cold start costs only 0.2-0.6 s more than a warm one, so there is little to win
[measured here, native container; `guest/rootfs/README.md`]. With PID 1's own warmer, which
starts before the X server, the window of a cold start came 170 ms earlier for the lean image
(8 of 9 rounds; 154 ms in the series before) and at the same time for the default image (29 ms
earlier, but later in 4 of 9 rounds; 79 ms later in the series before). The X server was ready
35 to 149 ms later with it in every round [measured here, native container, 9 rounds per
variant; `test/native/README.md`]. It is unmeasured through a Xen block frontend and on slower
storage. A first start and a later start together (strace, 25 s each, start page only) open
177-179 of the bundle's 221 files, whose sizes add up to 299.5-299.6 MB; that is file size, not
data read. On the built image a cold start reads 464 MiB in all (269 MiB for the lean image),
system libraries included; Mesa with its private libraries accounts for 127 MiB of that and
libavcodec with its libraries for 72 MiB [measured here, native container]. How long the cold
read takes through a Xen block frontend from a fresh snapshot is unknown.

## 8. Reaching tor in another qube, and the clock

Three transports are possible and all use the same browser mode (`TOR_PROVIDER=none`), so the
choice does not touch the browser. A netvm gives ordinary TCP, with the attach cost prepaid by
preloading, but needs an IP stack and hot-plug handling in the guest. One qrexec call per SOCKS
connection needs no helper program in the tor qube but costs 16.9-22.6 ms per sequential call
in the CI's echo test (section 2.4), is capped at 128 simultaneous connections per tor qube and
should stall whenever qubesd is busy (section 8.3). One long-lived qrexec call that carries all
connections avoids the per-connection cost and the stall, occupies one of the tor qube's 128
ports per session instead of one per connection, has its own limit of 240 streams per browser
qube, and needs a helper on both sides. No measurement ranks the three on start time. For the
relay alone, without Xen or real qrexec, the added latency per new SOCKS connection was +0.15
ms (tcp), +1.37 ms (per-connection mode: fork and exec of a stand-in client only, no policy
evaluation and no vchan) and +0.47 ms (multiplexed) over 0.48 ms direct, median of 400
connections; another run on the same machine, in which the direct path took 0.67 ms, gave
+0.38, +1.85 and +0.76 ms, so only the order is stable. The multiplexed path carried 446-509
MiB/s of download against 1511-2266 MiB/s for the other two; its helper in the tor qube is a
Python program [measured here, native container: 4 shared cores at a load average of about 5,
loopback and unix sockets; `guest/socks/README.md`]. `DESIGN.md` makes the multiplexed call the
default and keeps the other two as modes.

### 8.1 Comparison

| | netvm = tor qube | qrexec call per connection | one multiplexed qrexec call |
|---|---|---|---|
| Work at qube start | vif attach; the tor qube is started first if it is down | none | policy evaluation and set-up of the one call, before the pause; the tor qube is started if it is down |
| Work at use, pool hit | none, unless the netvm changed while paused (8.2) | none | none, unless the session broke while paused (re-established; first retry after 200 ms, back-off to 5 s) |
| Per new SOCKS connection | none | policy evaluation and call set-up, 16.9-22.6 ms sequential | one OPEN frame and a connect by the helper; no policy evaluation |
| Simultaneous connections | no limit found | 128 into the tor qube, shared by all launchers; the qtb client caps itself at 100 concurrent calls | 240 streams per browser qube (client cap; the server accepts 256 and resets further OPENs); two sessions per source qube |
| While qubesd is blocked | unaffected after set-up | every new connection waits (inference, 8.3) | unaffected after set-up |
| Guest needs | netfront, address and route, hot-plug handling, a root-callable `qubes.WaitForNetworkUplink` | a local SOCKS forwarder | a local SOCKS multiplexer |
| Tor qube needs | a SOCKS listener on the vif side (stock sys-whonix has one) | a tor listener (torrc line, AppArmor rule) and a socket service entry with its rpc-config | the same listener and a helper program |
| dom0 needs | the `netvm` property | policy lines | policy lines |
| What prevents clearnet access | the tor qube's firewall | absence of a vif, plus policy | absence of a vif, plus policy |
| Separation between launchers at tor | source address and SOCKS credentials | SOCKS credentials only | SOCKS credentials only |

[source reading and published measurement, as cited in 8.2 to 8.4; the limits and the set-up
order of the two qrexec modes are the design's own, `DESIGN.md` sections 6 and 7]

### 8.2 The netvm path

- `start()` starts the netvm first if it is not running, and the vif exists only if the qube
  has a netvm [source reading: qubes-core-admin qubes/vm/qubesvm.py:1468,
  templates/libvirt/xen.xml:171-173].
- The domain build waits only until the backend in the netvm reaches `InitWait` (timeout
  10 s). The hotplug script runs in the netvm, started by `xl devd`, concurrently with the
  guest's boot [source reading: xen tools/libs/light/libxl_device.c:979-1013,1216-1243,
  libxl_internal.h:94-96; linux v6.12 drivers/net/xen-netback/xenbus.c:286-299,659-680].
- Guest configuration is five `ip` operations driven by `/qubes-ip` and `/qubes-gateway`:
  address, permanent neighbour entry for the gateway, link up, host route to the gateway and
  default route [source reading: qubes-core-agent-linux (main)
  network/setup-ip:17-78,207-242]. For SOCKS to the gateway only, the default route and the
  resolver can be left out [inference].
- The netvm's script adds the new address to the anti-spoofing set before it brings the vif up
  and into group 2, the only group the anti-spoofing chain applies to. Frames the guest sends
  before that stay in the ring, because netback serves the ring only once the vif is up [source
  reading: qubes-core-agent-linux (main) network/vif-route-qubes:198-234,
  network/qubes-antispoof.nft:11-20; linux drivers/net/xen-netback/interface.c:304-340,606-614].
  The route back to the guest is added a few commands after link-up (vif-route-qubes:236-253),
  so the reply to a very early SYN could be delayed or misrouted [inference; not observed]. No
  duration of the script is published.
- With preloading all of this happens before the pause. The exception is a tor qube that was
  shut down or replaced while a member sat paused: dom0 records a deferred netvm, skips paused
  qubes when the netvm returns, and at use time hot-attaches a new vif to the just-unpaused
  guest and calls `qubes.WaitForNetworkUplink` as root with a 10 s timeout and no error
  handling [source reading: qubes-core-admin
  qubes/vm/mix/net.py:313-327,336-357,359-399,459-487,606-623, qubes/vm/dispvm.py:897-923]. A
  guest without udev must handle that hot-plug itself. How a failure reaches the caller of
  `CreateDisposable` was not traced.
- A kernel with netfront built in waits for the backend before starting init (section 6.7).
- Stock sys-whonix accepts a non-Whonix client on port 9150 and offers it no clearnet path.
  Its firewall matches on the interface pattern `vif*`, redirects the SOCKS ports for
  10.137.0.0/16, 10.138.0.0/16 and 10.152.152.10, sends every other TCP SYN to tor's TransPort
  and UDP port 53 to its DnsPort, and has a forward policy of drop [source reading:
  whonix-firewall usr/bin/whonix-gateway-firewall:94-96,195-208,264,
  usr/libexec/whonix-firewall/firewall-common:73-105,494-593]. Not tested against a running
  sys-whonix.

### 8.3 qrexec per connection

- `qubes.ConnectTCP` is a symlink to `/dev/tcp/127.0.0.1` that qrexec resolves itself. A
  service can equally be a symlink to a unix socket, and with `skip-service-descriptor=true`
  the socket's peer sees raw bytes, so tor's unix-socket SOCKS listener can be the service
  [source reading: qubes-core-agent-linux qubes-rpc/Makefile:100; qubes-core-qrexec
  libqrexec/exec.c:351-447,474-503,720-929]. The agent in the tor qube still forks a `logger`
  child per call (section 5.3).
- Cost: 16.9-22.6 ms per sequential call (section 2.4). Nothing is published for concurrent
  calls.
- Limit: a target qube holds at most 128 simultaneous qrexec data connections from peers with
  a higher domain id (256 slots, split by parity), shared by every launcher that uses the tor
  qube [source reading: qubes-core-qrexec libqrexec/qrexec.h:34,
  daemon/qrexec-daemon.c:96,479-515].
- Every call needs a policy decision, and the policy daemon obtains system information from
  qubesd's single event loop; the cache added during R4.3 development lives inside qubesd
  [source reading: qubes-core-qrexec qrexec/tools/qrexec_policy_daemon.py:246,
  qrexec/utils.py:164; qubes-core-admin qubes/api/internal.py:36-60,185]. New connections
  therefore stall while qubesd is blocked by any qube start, pool refills included
  [inference].
- Demand: Tor Browser allows 256 persistent connections to its proxy [source reading:
  tor-browser browser/app/profile/000-tor-browser.js:8]. A web page opens 13 TCP connections
  at the median and 32-38 at the 90th percentile [published measurement:
  <https://almanac.httparchive.org/en/2022/http>, not specific to Tor Browser].

### 8.4 Policy and the tor qube

Policy for these disposables should match on a tag set on the disposable template: disposables
copy their template's tags, `@type:DispVM` would match every disposable on the system, and
`@dispvm:NAME` in the source column does not match a running disposable. The `anon-vm` tag is
removed by the Whonix extension from qubes that lack the `whonix-ws` feature. The default policy
denies `qubes.ConnectTCP` for everyone and the first matching line wins, so an allow rule must
sit in a file that sorts earlier [source reading: qubes-core-admin qubes/vm/dispvm.py:405,
qubes-rpc-policy/90-default.policy:22; qubes-core-qrexec (main)
qrexec/policy/parser.py:554-600,639-684; qubes-core-admin-addon-whonix
qubeswhonix/__init__.py].

The default policy still lets a tagged disposable call other services: `qubes.GetDate` to dom0
is allowed (it is denied only for qubes tagged `anon-vm`), `qubes.Filecopy` asks,
`qubes.OpenInVM`, `qubes.OpenURL` and `qubes.StartApp` to `@dispvm` are allowed, and
`qubes.FeaturesRequest` and `qubes.NotifyUpdates` to dom0 are allowed [source reading:
qubes-core-admin qubes-rpc-policy/90-default.policy:25,31,34-35,45,48,52,59]. A compromised
browser qube could thus start further disposables, learn dom0's time and raise file-copy
prompts [inference]. The qtb policy therefore ends with `* * @tag:qtb @anyvm deny notify=no`
and the same line for `@adminvm`, and its two allow lines match only the empty argument (`+`)
[source reading: `dom0/30-qtb.policy.in`; `DESIGN.md` section 7]. The policy was evaluated with
the qrexec parser library (26 example calls to the two services; 25 calls of a browser qube
with and without the file on top of a stock R4.3 policy; 760 further calls of a browser qube,
all refused silently; 2204 calls of other qubes, all decided as before) and
`qubes-policy-lint`, not by a running policy daemon [measured here, native container;
`dom0/README.md`]. The catch-all lines presuppose that the guest calls no service of its own
besides the two that are allowed [inference]. One line before them is there for a call that the
guest does not make: when the user presses Ctrl+Shift+V in another qube, dom0's GUI daemon asks
for `qubes.ClipboardPaste` in the name of the qube the text comes from, so without
`qubes.ClipboardPaste * @tag:qtb @anyvm ask`, the stock rule, nothing could be copied out of
the browser [source reading: qubes-gui-daemon common/90-default-gui-daemon.policy:9-10;
`dom0/30-qtb.policy.in`; measured here, native container: the parser's decision for each
direction, `dom0/README.md`]. Copying in both directions worked on the bench with a stub in
place of the policy [measured here, emulated; `test/e2e/README.md`].

The listeners that stock sys-whonix offers locally do not carry the flags Tor Browser expects
(section 7.3). `unix:/run/tor/socks` has `IPv6Traffic WorldWritable` only; `127.0.0.1:9150`
lacks `ExtendedErrors`; only the workstation-facing 9150 listener has all four [source
reading: anon-gw-anonymizer-config
usr/share/tor/tor-service-defaults-torrc.anondist.base:53,110-111,451-452]. A qrexec transport
should add its own `SocksPort` line, as `DESIGN.md` does.

Adding the listener is not free of risk. tor exits when it cannot create a listener while it
rereads its configuration ("Restart failed (config error?). Exiting."). At its start it exits,
too, if it runs as its own user; started as root, as the units of Debian and Whonix do, it logs
a warning, runs without the socket, and exits at the next reload. `tor --verify-config` does
not detect an unusable socket path [measured here, native container: tor 0.4.9.11, no Qubes, no
Whonix; `torvm/README.md`]. Whonix reloads tor right after every start [source reading: a
drop-in of anon-gw-anonymizer-config]. On a gateway that takes the whole qube off the network.
Debian's and Whonix's AppArmor profile for tor names every socket tor may create in `/run/tor`,
so a rule for the new socket (`/{,var/}run/tor/qtb-socks.sock w,`) has to be loaded before the
torrc line is enabled [source reading: `/etc/apparmor.d/system_tor:15-20` of the tor package
installed in the build container (Ubuntu 24.04) and anon-gw-anonymizer-config
etc/apparmor.d/local/system_tor.anondist:27-28; the profile on a real Whonix-Gateway was not
read, and enforcement was not run because AppArmor was not active in the test kernel]. Outside
Whonix the line has to be `+SocksPort`: a plain `SocksPort` in `torrc` replaces those of the
package's defaults file, and Debian's `127.0.0.1:9050` and `/run/tor/socks` would be gone
[measured here, native container; `torvm/README.md`]. sys-whonix is an AppVM in which only
`/rw` persists, so the rule, the listener and the service files are re-applied at every boot
from a hook in `/rw/config/rc.local-early.d`, which needs qubes-core-agent 4.3.8 or later
[source reading: `torvm/README.md`; the hook was not run in a real sys-whonix]. The
socket-backed service needs `exit-on-service-eof=true` besides `skip-service-descriptor=true`,
and on the guest side the per-connection client must be `qrexec-client-vm --use-stdin-socket`:
without that option the end of the remote stream is answered by closing standard output, which
does nothing when standard input and output are one socket, so tor's end of stream would never
reach the browser [source reading: qubes-core-qrexec libqrexec/process_io.c:51-71,186-204,
agent/qrexec-client-vm.c:215-229]. On the bench this option, `qtb-muxd` and the socket-backed
`qtb.Socks` with its service configuration worked with the real qrexec 4.3.15 over a real
vchan, with qtb-socks under its seccomp filter; dom0 played the tor qube there, with a SOCKS
stub and a policy that allows every call [measured here, emulated; `test/e2e/README.md`]. The
installer ran natively against a real tor 0.4.9.11 with a stand-in for systemd: the listener
opened, and where it could not, tor was left running as before [measured here, native
container, 10 checks; `torvm/README.md`]. The installer, the boot hook, the AppArmor rule and
tor itself behind the listener have not run under Xen, Qubes or Whonix.

Nothing in Qubes enforces that a launcher's netvm remains a tor qube, and a tor qube built on
the stock Qubes agent forwards and masquerades by default [source reading:
qubes-core-agent-linux (main) network/qubes-ipv4.nft:3-28]. The netvm-change warning added for
Whonix qubes covers Qubes Manager only
([qubes-issues #8551](https://github.com/QubesOS/qubes-issues/issues/8551)). With the netvm
path the guarantee of no clearnet access is the Whonix firewall's; with a qrexec transport it
is the absence of a vif.

### 8.5 The clock

A PVH guest boots with dom0's UTC time from Xen without any guest action [source reading:
qubes-core-admin (main) templates/libvirt/xen.xml:95-109]. Stock guests then synchronise
through a timer that calls `qubes.GetDate` 10 s after boot and every 6 hours [source reading:
qubes-core-agent-linux (main) vm-systemd/qubes-sync-time.timer, qubes-rpc/qvm-sync-clock].
Whonix leaves that timer enabled but makes its service a no-op with a condition drop-in,
replaces `qubes.SetDateTime` by a version that only records the timestamp it receives, shifts
the clock at boot by a random amount between -180 s and +180 s (random sign, 0-180 s, plus
random nanoseconds) and then runs sdwdate [source reading: qubes-whonix
usr/lib/systemd/system/qubes-sync-time.service.d/40_qubes-whonix.conf,
etc/qubes-rpc/qubes.SetDateTime.anondist, usr/bin/qvm-sync-clock.anondist:37;
bootclockrandomization usr/bin/bootclockrandomization:36-74,114-118]. Its rule is that a
workstation must not learn dom0's exact time; it does accept a randomised dom0 time [source
reading: Whonix documentation, <https://www.whonix.org/wiki/Dev/TimeSync>,
<https://www.whonix.org/wiki/Time_Attacks>]. sdwdate does not fit a fast start, and its hooks
run on suspend and resume, which pausing a preload does not trigger [inference]. `DESIGN.md`
takes the Xen wall clock and applies one random shift, but of at most one second in either
direction. Whonix can afford 180 s because sdwdate corrects the clock afterwards; here nothing
would, and a page can read the clock to about 0.1 s, so an offset of minutes would itself mark
a session across sites and circuits [inference; `DESIGN.md` section 8].

Across a pause, both `CLOCK_REALTIME` and `CLOCK_MONOTONIC` step forward by the pause length
when the qube is unpaused, and no resynchronisation is needed. The chain: Qubes configures PVH
domains with native TSC; libvirt sets only the TSC mode; libxl's default timer mode is
`no_delay_for_missed_ticks`, and Xen freezes guest time only in `delay_for_missed_ticks` mode;
Linux accepts and accumulates very large clocksource deltas without overflow, and the
clocksource watchdog skips over-long intervals [source reading: qubes-core-admin
templates/libvirt/xen.xml:106-107; libvirt src/libxl/libxl_conf.c:405-416; xen
tools/libs/light/libxl_create.c:461-465, xen/arch/x86/hvm/vpt.c:207-221; linux
kernel/time/timekeeping.c:374-400,2326-2366, kernel/time/clocksource.c:504,999]. On the bench a
guest paused for 181.25 s showed `CLOCK_REALTIME`, `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` each
181.551 s further on between two samples taken 250 ms apart (one run), and +11.69 to +11.93 s
for pauses of 11.29-11.40 s (five runs); the window was shown and input worked after the long
pause as after the short ones [measured here, emulated: Xen 4.17 PVH guest under QEMU 8.2.2
without hardware virtualisation, `tsc_mode=native`, `clocksource=tsc`; `test/e2e/README.md`].
The same holds for the finished image: after a pause of 180 s Tor Browser's window was shown
and a page loaded over the multiplexed session set up before the pause (one run). The window's
content took 3.8 s from the unpause there, within the 3.2-6.2 s of all hits. In many bench runs
the guest's kernel gave up `clocksource=tsc` for `xen` ("skew is too large", 0.5-5.3 ms in half
a second): in 11 of the 14 completed runs with QEMU 8.2.2 and in all 6 with the patched 9.2.4;
nothing else changed in those runs [measured here, emulated on a busy host;
`test/e2e/README.md`]. Whether that happens on hardware is open. The pause length is bounded by
host suspend, which removes all preloads. Pauses longer than 181 s, Xen 4.19 and real hardware
are untested. To observe there: all expired browser timers firing at once, a change of the
clock source, and possible RCU-stall or soft-lockup messages after the jump.

## 9. Userland

The image is assembled on the build host from a package pool that debootstrap and apt install
into a throw-away Debian trixie root (maintainer scripts run there, not in the image), reduced
to the files that four traced browser runs open (one of them a session of five minutes with
downloads, dialogs and printing), plus whole sets of which a trace shows only what was needed
that day (pointers, icons, file types), the sound server, the Qubes agents built from source
and the Tor Browser bundle. The image itself has no package manager [source reading:
`guest/rootfs/README.md`]. The system part needed to start Xorg, the agents and a GTK3 program
is 113 ELF files and 41.9 MiB. The default image is much larger: 720,408,576 B (687 MiB) as
uncompressed erofs, and 433,725,440 B (414 MiB) for the lean variant without Mesa's software
renderer and the system FFmpeg [measured here, native container; `guest/rootfs/README.md`]. The
default keeps Mesa with LLVM and FFmpeg, which the browser loads at run time, for fingerprint
parity (section 7.5).

### 9.1 Sizes

| Set | Files | Size | Method |
|---|---|---|---|
| All system ELF files, with the GTK3 stack and busybox | 113 | 43,943,800 B (41.9 MiB) | link-time closure |
| Tor Browser ELF files | 19 | 193,177,400 B (184.2 MiB) | link-time closure |
| Package-manager closure of the same leaf packages | 215 packages | 414.8 MiB installed | dependency walk without Recommends by an approximate resolver, not apt; 209 packages and 412.2 MiB when re-run on a comparable set |
| Files a running browser opens outside its bundle | 283 | 357,512,300 B | trace on Ubuntu 24.04 (section 7.5) |

[measured here, native container; Debian trixie 13.8 and the R4.3 trixie packages
libvchan-xen1 4.2.8, qubesdb-vm 4.3.4, qubes-core-qrexec 4.3.15, qubes-core-agent 4.3.48,
qubes-gui-agent 4.3.21 from
<https://deb.qubes-os.org/r4.3/vm/dists/trixie/main/binary-amd64/Packages>]

These rows were measured on the packaged agents. The image does not use those packages: its
agents are built from source (qrexec, qubesdb and vchan from the release4.3 heads, the GUI agent
from main; section 5.1).

The link-time closure follows `DT_NEEDED` entries only. It misses libraries loaded with
`dlopen` and all data files, which is why the last row is so much larger: it contains libLLVM
(143.5 MB) and Mesa's gallium library (43.6 MB). It also misses `libgcc_s.so.1`, which the
agents need at run time (section 5).

### 9.2 Xorg in a minimal root

- The server needs the `dummyqbs` video driver, the `qubes` input driver and their common
  library. `fb` and `ramdac` are compiled into Xorg 21.1 and are not files; failures to load
  entries of the `Module` section are not fatal [source reading: xorg-server
  hw/xfree86/loader/loadmod.c:622-638, hw/xfree86/common/xf86Init.c:362-366].
- Every Xorg start compiles the keymap by running `xkbcomp` through `/bin/sh`, so `xkbcomp`, a
  shell and the XKB data must be present [source reading: xorg-server xkb/ddxLoad.c:60-200
  (`Popen` at 164), os/utils.c:1425-1487]. qtb ships `/usr/bin/xkbcomp` as a wrapper that
  answers the server's default request from a keymap compiled at build time and otherwise runs
  the real compiler. Per call the wrapper takes 0.9-1.7 ms against 9.2-14.1 ms for the real
  compiler [measured here, native container: mean of 100 calls, six series, load average 3-5]
  and 48-74 ms against 393-425 ms (511 ms in one of eight runs) on the bench [measured here,
  emulated].
- The stock `dummyqbs_drv.so` is linked with immediate binding and has undefined `glamor_*`
  and `gbm_bo_*` symbols with no library dependency that provides them [measured here, native
  container]. A build of the driver with immediate binding fails to load with an undefined
  glamor symbol when `libglamoregl` is absent; qtb builds the driver without immediate binding
  and ships no `libglamoregl` [measured here, native container; the stock 4.3.21 binary itself
  was not run]. The closure of `libglamoregl.so` is 8 files and 4,972,584 B (4.7 MiB) and
  contains neither Mesa drivers nor LLVM; the driver's own closure is 7 files and 2.2 MiB
  [measured here, native container; recomputed].
- `-displayfd` gives a readiness signal for the server without polling [source reading:
  xorg-server os/connection.c:171-211], but the design does not use it: clients may start only
  after the GUI agent has written `started` (section 4.6; `DESIGN.md` section 4). The X socket
  is no readiness signal either: on the bench it existed 1.0-1.7 s before the server answered
  (8 boots) [measured here, emulated]. No virtual terminal is needed (section 6.7).
- The server's GLX module is not needed and not shipped: WebGL renders in the browser's own
  processes with Mesa. The parity test of section 7.5 compares a stock browser on a server with
  GLX with the image on a server without, and finds no difference; the browser holds 43 MiB less
  at idle [measured here, native container; `guest/rootfs/README.md`].

Start time of Xorg in the image's root, from the first line of `qubes-run-xorg` to an answered
client: natively a median of 12.4 and 12.6 ms (10.1-24.2 ms) with the prebuilt keymap and 21.8
and 22.8 ms (19.0-36.7 ms) with the real `xkbcomp` (two series of 25 starts at 1920x1080, files
cached, no Xen, stand-ins for the grant library and the GUI agent, load average 3-5) [measured
here, native container]. On the bench, from Xorg's exec to an answered client: 1.80-2.42 s
(median 2.18 s, 5 boots) with the prebuilt keymap and 2.53-2.84 s (3 boots) with the real
`xkbcomp` [measured here, emulated]. It is unmeasured on Xen hardware.

### 9.3 PID 1, generated files, and how the image becomes qubes

PID 1 has to mount `/proc`, `/sys`, `/dev` and tmpfs, set the modes of the Xen devices, create
`/run/qubes`, start `qrexec-agent` first and then `qubesdb-daemon`, apply the clock shift,
start the session (GUI agent, Xorg, browser), reap children and power off when the browser
exits, which a restart from inside the browser is not (section 7.4). Each duty corresponds to a
stock script [inference from source reading: qubes-core-agent-linux
vm-systemd/qubes-sysinit.sh, vm-systemd/qubes-core.conf, vm-systemd/qubes-random-seed.sh;
qubes-gui-agent-linux appvm-scripts/usr/lib/qubes/qubes-gui-agent-pre.sh; qubes-linux-utils
udev/udev-qubes-misc.rules]. With the module-less kernel there is nothing to load. qtb's init
also gives every directory below `/run` that a less privileged process can fill a small tmpfs
of its own (1 or 4 MiB, 256 inodes), sets seven hardening sysctls and `PR_SET_NO_NEW_PRIVS`
[source reading: `guest/init/src/qtb-init.c`]. Natively it took 0.05 to 0.24 s from its first
line to the browser's `execve`, 0.94 to 1.35 s to the mapped window and 3.0 to 3.4 s to
"ready", 2.0 s of which is the readiness rule waiting (medians of eight variants, 9 runs each)
[measured here, native container; `test/native/README.md`]. On the bench it ran the finished
images through pool hits, cold starts, both network modes and three ways to end [measured here,
emulated; `test/e2e/README.md`]. Its own share is small: from its first log line to the
`execve` of the session it took a median of 2.3 ms (2.0-8.0, n=20) when everything it starts
returns at once [measured here, native container: PID and mount namespace, chroot on overlayfs;
`guest/init/README.md`]. A session's end is as short: from the request to close the window to
the guest's last process it took 0.14 to 0.17 s (medians of five cases, 45 sessions, at most
0.21 s) [measured here, native container; `test/native/README.md`].

Generated at build time: the seed profile and start-up cache at their final path, with every
inode of the image set to one fixed timestamp that the seeding runs also see (section 7.6), the
fontconfig cache for the bundled fonts, the default keymap, `passwd` and `group`, `ld.so.cache`
and the list of files to read ahead. The Xorg configuration is not among them: `qubes-run-xorg`
writes it at start to `/run/qtb/xorg.conf`, because the screen size comes from qubesdb [source
reading: `guest/rootfs/README.md`, `DESIGN.md` section 3]. Measured natively, not in a guest:
the seed takes 0.5-0.7 s (about 40 %) off the time to the window (1.48 s with an empty profile,
0.93 s with the scrubbed seed in one session); the prebuilt keymap about 10 ms per Xorg start;
the read-ahead list brought the window of a cold start 0.17 s forward with the lean image and
made no clear difference with the default one [measured here, native container; sections 7.7,
7.8 and 9.2].

The two directories of the read-only image that the browser writes to, `TorBrowser/Data` and
`/home/user`, are overlays with a tmpfs upper layer. They need extended attributes on tmpfs
(`CONFIG_TMPFS_XATTR=y`): without them, removing or renaming a directory that exists in the
image fails with EIO [measured here, emulated; section 6.7]. At start the browser renames its
12 MiB script cache, and overlayfs then copies the file up to tmpfs in full; with the mount
option `metacopy=on` the tmpfs use of the `Data` upper layer at idle fell from 29.4 to 16.7 MiB
with no difference in start time beyond noise [measured here, native container: 3 runs each on
an earlier build of the image, host kernel 6.18 with extended attributes on tmpfs;
`guest/rootfs/README.md`]. `qtb-init` asks for `redirect_dir=on,metacopy=on` when the upper
layer accepts `trusted.*` attributes and falls back to a plain overlay otherwise [source
reading: `guest/init/src/qtb-init.c`]; on the bench kernel both overlays are mounted that way
[measured here, emulated; `guest/init/README.md`]. All tmpfs of the guest together hold 18.3 MiB
(lean: 16.7 MiB) at "ready" [measured here, native container; `test/native/README.md`].

Only a TemplateVM or StandaloneVM owns a root volume that can be imported, and a disposable's
root and private volumes are snapshots taken at start and discarded at stop. The fitting chain
is TemplateVM (the image), AppVM with `template_for_dispvms` (tag, features, pool settings),
disposables [source reading: qubes-core-admin-client
qubesadmin/tools/qvm_create.py:83-88,136-145,182-190, qubesadmin/tools/qvm_volume.py:142-166;
qubes-core-admin qubes/vm/dispvm.py:63-72,287-316,327-332]. An update is a rebuild of the image
from current packages and a new browser tarball. qubesd checks preloads for outdated volumes
only when the template or the disposable template shuts down or a property changes [source
reading: qubes-core-admin qubes/vm/templatevm.py:111-123, qubes/vm/mix/dvmtemplate.py:162-179].
Importing a new root volume into a template that never runs triggers none of these [inference],
so the installer empties the pool, waits until its members are gone, imports the image and sets
the pool size last (section 4.9). An import that is interrupted by a signal leaves an import
volume behind, because the service that copies the data then never reports its end; on LVM and
ZFS pools every later import of that volume is refused until somebody sends the missing
`ImportEnd` [source reading: qubes-core-admin qubes/storage/lvm.py:694-703,
qubes/storage/zfs.py:2633-2641; `dom0/NOTES.md` section 1; the behaviour of the service at
SIGINT, SIGHUP and SIGKILL also measured here, native container, with a stand-in for qubesd].
The installer does that when it is interrupted, and says how to do it by hand. Browser and
extension self-updates are disabled by policy (section 7.8).

## 10. What this adds up to

No total can be given. For this design the launcher and the guest's part have been timed only in
a container, and the way from the unpause to the window's content only under emulation; dom0's
part (`qvm-start-daemon`, `qubes-guid`, the window manager) has been timed nowhere, and the
published numbers come from other guests and other machines. The tables state, per step, what is
known. The entries must not be summed, for that reason and because several steps overlap.

### 10.1 Pool hit: click to visible window

| Step | Where | What is known |
|---|---|---|
| 1. Launcher starts and connects to qubesd | dom0 | Unknown in dom0. A Python `qvm-run` needed 218 ms to reach "Starting qube" on a T530 [published measurement]. The qtb launcher is a Python script started with `-IS` that writes to qubesd's socket itself, without the qubesadmin package: about 10 ms from process start to the request on the socket and 13.7 ms to its exit against a daemon stand-in [measured here, native container, not dom0; section 4.8]. |
| 2. `admin.vm.CreateDisposable` picks a member, marks it used, unpauses it | qubesd | 0.026-0.128 s (median 0.045 s) in the first iteration of the 25 preload tests of job 209525 on hw7 with stock guests, the only iteration certain to meet a filled, idle pool; over all 300 iterations the stage ran 0.023-16.7 s and exceeded 0.2 s in 87. A developer log splits it into fetch 0.046 s, use 0.033 s, unpause 0.041 s [published measurement]. Should not depend on guest content [inference]. |
| 3. `qvm-start-daemon` reacts: `xrandr -q`, 14-26 feature lookups, spawn | dom0 | Unknown. Not part of the bench run. |
| 4. `qubes-guid` starts: `setxkbmap` through `system()`, vchan connect, version handshake | dom0 | Unknown on hardware. |
| 5. Agent replays buffered events; daemon creates, maps and paints the window | guest, dom0 | Works on the bench: with test clients, in 5 of 5 boots and after one 181 s pause the R4.3 daemon showed, pixel-exact, a window that the 4.4.2 agent had mapped before any daemon existed, provided the client was started after the agent wrote `started` and the first grant mapping in dom0's X server did not fail [measured here, emulated: Xen 4.17 under QEMU without hardware virtualisation, Xvfb as dom0's display, no qubesd, no window manager; section 4.6]. The emulated durations are given there and are no estimate for hardware. Duration on hardware unknown. Repeated with Tor Browser from the finished images in 18 pool hits: unpause to the window's content in dom0 3.2-6.2 s, against 90.9 and 88.6 s from `xl create` in two cold starts [measured here, emulated; `test/e2e/README.md`]. The guest's share, natively: 2.9 ms (1.4-5.8, n=9) from the daemon's connection to the announcement of the window's content [measured here, native container, stand-in daemon on a socket; `test/native/README.md`]. |
| 6. Guest resumes: clocks step, expired timers fire | guest | Unknown on hardware. No boot, Xorg start or browser start remains. The traffic gate opens later, when the agent reports the GUI daemon's connection (after step 4). Natively: "activated" 0.6 ms (0.4-0.9, n=9) after the daemon connects; content announced 3.8 ms (2.2-6.7, n=9) after the end of a 10 s freezer pause, which a paused vCPU and its clock jump may exceed; an address typed then was a page on the screen 0.34 s after Return, with a stub that answers at once in place of tor [measured here, native container; `test/native/README.md`]. |
| 7. `qubes.SetMonitorLayout` | dom0 to guest | 0.027-0.056 s for a comparable call to a running stock qube [published measurement]. Not needed for the window to appear [inference]. |
| 8. First connection to tor | guest to tor qube | Multiplexed call: nothing on a hit, the session is set up at boot before the pause (`DESIGN.md` section 6); cost per stream unmeasured on Qubes. Per-connection mode: 16.9-22.6 ms each for sequential calls to a socket service on worker hw1, a different machine from hw7 [published measurement]. On the bench the session set up before the pause carried the first page after it, without a reconnect, in every hit in mode `mux` [measured here, emulated; `test/e2e/README.md`]. |
| 9. Pool refill after the delay | qubesd | Competes for qubesd with steps 3, 7 and 8 if it starts too early (section 4.4). Unmeasured for this design. |

The nearest published end-to-end figures are for stock guests and measure the return of
`qubes.WaitForSession` after the disposable was obtained, not a visible window: 1.45-2.91 s on
R4.3.2 (17 first iterations of jobs 209525 and 206382) and 0.077-0.309 s on R4.4 (first
iterations of job 208129). They bound qtb's time from one side only:

- *From above, up to the daemon's connection.* On R4.3.2 the service cannot return before the X
  session has started, and the agent starts Xorg only after `qubes-guid` has connected [source
  reading: qubes-core-agent-linux qubes-rpc/qubes.WaitForSession; qubes-gui-agent-linux
  (release4.3) gui-agent/vmside.c:2729-2754]. On hw7, obtaining the disposable plus that call
  (about 1.5-3.0 s) therefore contains steps 2 to 4 completely, plus an Xorg and session start
  that a qtb guest does not have after the click. A qtb hit on such a machine should reach the
  daemon's connection in less than that [inference]. How much less is unknown, and what follows
  the connection (creating, mapping, painting, the window manager) is not in the figure.
- *Not from below.* On R4.4 Xorg and the session run before the pause and the call returns
  whether or not a GUI daemon has connected; 0.077-0.309 s contain nothing of steps 3 to 5 and
  are no estimate for a visible window. That qtb reproduces the R4.4 ordering on R4.3 does not
  carry the R4.4 figure over to it.

**The strongest statement the evidence allows:** on a pool hit nothing waits for a boot, an X
server start or a browser start, and the guest's own share is a few milliseconds natively; the
click-to-window time should therefore be almost entirely dom0's: the launcher, qubesd,
`qvm-start-daemon`, `qubes-guid` and the window manager. Everything up to the daemon's
connection is expected to take less than the 1.5-3.0 s of a stock R4.3.2 preload, and a visible
window below one second is plausible [inference]; neither is shown by any measurement.

**What would refute it:** a median "click -> window content" of `qtb-bench hit -n 10` on a
machine of the hw7 class (i3-1315U, R4.3.2) inside or above that range; a blank window
(`xcb_shm_attach_fd failed` in the daemon's log); the 4.4 agent failing against the real R4.3
dom0; or members that are paused before their window is painted.

### 10.2 Pool miss, and every refill

| Step | Where | What is known |
|---|---|---|
| 1. Launcher, as above | dom0 | Unknown. |
| 2. `admin.vm.CreateDisposable` creates the qube | qubesd | Per-test means of 0.440-0.477 s on hw7 [published measurement]. The application-menu handler runs in this interval (share not isolated) and would run for qtb as well [inference]. |
| 3. `admin.vm.Start`: storage, qmemman, domain build | qubesd, libxl | Per-test means of 1.465-1.750 s on hw7 with the stock XZ kernel, initramfs and four disks [published measurement]. qtb removes kernel decompression, the initramfs and the modules disk. Decompressing the stock payload with userspace `xz` took 1.06-1.4 s on the build host [measured here, native container; another CPU and not libxenguest's decompressor, so it cannot be subtracted from the hw7 figure]; what remains on such hardware is unknown. 0.251 s to the qubesdb start in the T530 sample, a different configuration [published measurement]. |
| 4. Start of the per-domain qubesdb daemon and its entries, between domain build and unpause | qubesd | Per-test means of 0.048-0.075 s on hw7 [published measurement, derived]. The unpause call follows and is not isolated in the journal. |
| 5. Kernel boot to PID 1 | guest | Unknown on Xen 4.19. Edera reports 0.118 s of kernel time for a patched PVH guest [published measurement]; in stock guests the first block device connects 0.84-0.95 s after the "Activating qube" line that precedes the unpause (means of six tests; single starts 0.65-1.21 s) [published measurement, derived]. |
| 6. PID 1 to connected qrexec agent, when `start()` returns and the GUI daemon is spawned | guest, dom0 | Unknown. 0.041 s for both agent handshakes in the Mirage firewall; 4.5-7.0 s from the "Activating qube" line in stock guests [published measurement]. |
| 7. qubesdb, Xorg, GUI agent | guest | Unknown on Xen hardware. Xorg start: 12-13 ms natively [measured here, native container] and about 2.2 s on the bench [measured here, emulated] (section 9.2). From the start of PID 1 to the browser's `execve`, all of this included: 0.05-0.24 s natively with stand-ins for qubesdb and vchan [measured here, native container; `test/native/README.md`]. |
| 8. Browser start to painted window, page cache cold | guest | Probe: median 1.58 s to first paint with evicted cache on a virtio disk, 1.80 s in the reproduction. Finished default image through a loop device, cold: window after 1.30 s (1.15-1.41 s) [measured here, native container; section 7.7]; through a Xen block device from a fresh snapshot unknown. With the real init and its warmer, from its start to the mapped window: 1.35 s (1.24-1.49) for the default and 1.16 s (0.99-1.42) for the lean image, evicted from the page cache [measured here, native container, 9 runs each; `test/native/README.md`]. The whole cold start works on the bench, two runs [measured here, emulated]. |
| 9. GUI daemon connects and the window appears | dom0, guest | As steps 3 to 5 of the hit path; overlaps steps 7 and 8. |

For a refill the same steps run in the background and end with `qubes.WaitForRunningSystem`
returning and the pause; their total is the time during which the pool is one member short. For
a miss on hw7 the dom0 share alone (steps 2 to 4) was about 2.0-2.3 s with a stock guest. How
far the kernel format and the smaller disk set reduce it is among the first things a real
machine has to show.

## 11. What only a real Qubes machine can settle

Nothing here has run on Qubes hardware. Where a point below quotes a bench result, that result
is emulated (Xen 4.17 under QEMU without hardware virtualisation); it narrows the question and
does not settle it. The open points are ordered roughly by how much of the design depends on
them.

1. **The 4.4 GUI agent against the real R4.3.2 daemon.** On the bench the release4.3 daemon
   (4.3.21) negotiated protocol 1.8 with the 4.4.2 agent, showed the window with content on
   first connect, passed key and pointer events and reconnected, also after a pause of 181 s
   [measured here, emulated; section 4.6]. Since then the same pair showed Tor Browser from the
   finished images in 20 runs, with typed input, a layout call, a changed keyboard layout, and
   in the runs with a window manager (openbox) menus, a second window and the clipboard
   [measured here, emulated; `test/e2e/README.md`]. Open on a real dom0: the same with qubesd
   and `qvm-start-daemon`, dom0's own Xorg, its window manager and a compositor, file choosers
   and other dialogs, and a `qubes.SetMonitorLayout` call that changes the screen. The design
   does not work without this.
2. **The blank first window.** The first grant mapping of an X server process in dom0 can fail
   with `EINTR`; nothing retries it and the window stays blank. On the bench that happened in 8
   of 65 first connections with the X server's default scheduler and in none of 38 with
   `-dumbSched` [measured here, emulated; section 4.6]. Open: whether and how often dom0's real
   Xorg hits it on hardware, where the system call is far shorter relative to the scheduler's
   timer. The mechanism lies in dom0 and does not depend on the guest, and only an X server's
   first mapping is exposed, so a dom0 that has already shown a window of any other qube
   should not be affected [inference]. A test on hardware has to check the daemon's log for a
   failed shared-memory attach, because a "window mapped" check does not see a blank window.
3. **Whether dom0 accepts and boots the kernel directory and the root volume.** Output of
   `kernel/mk-qubes-kernel-dir.sh` in a real `/var/lib/qubes/vm-kernels/` (`vmlinuz` only, no
   `modules.img`, no initramfs), uncompressed ELF as `vmlinuz`, boot under Xen 4.19 with
   `CONFIG_PCI=n`, a raw erofs image on the template's root volume appearing as `xvda` without
   initramfs, on LVM-thin and on file-reflink pools, `maxmem=0` giving a domain without
   populate-on-demand, and the time from unpause to PID 1. There is no fallback to the stock
   kernel: its initramfs cannot mount an erofs root (section 6.3) and the build produces no
   ext4 image.
4. **The image as a whole on hardware.** The finished image with the real init, session and Tor
   Browser boots on the bench under Xen 4.17 and passed every check of 20 end-to-end runs,
   rendering in software (two more ended in the panic caused by QEMU, section 6.6); the browser
   was started only after the agent had written `started`, and its window was shown every time
   [measured here, emulated; `test/e2e/README.md`]. Open: the same under Xen 4.19 on a real
   machine; and the rule that decides when a preload counts as ready. Natively it fired about 2
   s after the window was mapped, on a painted window [measured here, native container;
   `test/native/README.md`]; on the bench it never fired and the 20 s limit decided, so a real
   machine has to show which of the two happens there (`session ready quiesced=1` or `0` in the
   console log), and that four intervals are enough on a faster CPU, which was only modelled
   (section 5.4).
5. **The agents against a real dom0.** The image's agents are linked against Debian's Xen 4.20
   libraries and passed all checks on the bench under Xen 4.17, including calls as the default
   user and `qubes.WaitForRunningSystem` as the preload gate [measured here, emulated; sections
   5.1 and 5.4]. Open: the same under Xen 4.19 against the packaged R4.3.2 daemons, and real
   policy evaluation. The policy file was checked with the parser library and
   `qubes-policy-lint` only; it was never loaded by the policy daemon (file permissions,
   reload, denial notification), and whether anything relies on a call that its catch-all deny
   lines now refuse is untested (section 8.4).
6. **The dom0 side as a whole.** `install.sh`, `uninstall.sh`, `qtb-launch`, `qtb-bench` and the
   menu entry have never run against real `qvm-*` tools, qubesd, libvirt, `qubes-guid` or a
   window manager; they were tested against stand-ins in a container. Open in particular:
   whether `prohibit-start` and `skip-update` keep the user and Qubes Update from booting the
   template; the pool's life cycle (fill after installation, asynchronous emptying with
   `preload-dispvm-max=0`, qubesd restart, host suspend; section 4.9); the launcher on qubesd's
   real socket (permissions for the dom0 user, error strings, a preload that is still
   starting); that `admin.vm.Start` returns silently for a qube that is already running
   (section 4.8); whether the menu entry appears; and the commands in `docs/install.md` and
   `docs/measure-on-qubes.md`, which were written from documentation and sources and not
   executed.
7. **Click to visible window on a pool hit**, split into the steps of section 10.1: launcher
   start, `CreateDisposable` return, `qvm-start-daemon` handler, daemon start, first map,
   first paint. `dom0/qtb-bench` is written for this measurement; its window detection has not
   met a real GUI daemon, window manager or compositor.
8. **Memory per paused browser** with fixed memory: the smallest `memory` that starts the
   browser and loads a first heavy page, and hence the affordable pool size. Natively, with an
   estimated 100 MiB for the rest of the guest, six tabs ran without visible cost from 700 MiB
   on, failed in two of three runs at 600 and always at 500; at "ready" the whole userland and
   its tmpfs held 448 MiB [measured here, native container; `guest/rootfs/README.md`,
   `test/native/README.md`]. Open: the kernel's own share, a real guest of that size, and what
   happens when the tmpfs fills.
9. **Behaviour after a long pause**: timer burst, CPU spike before the window responds, the
   onion-alias check firing on unpause, stale connection state, RCU-stall or soft-lockup
   messages after the time step. On the bench the three clocks stepped by the length of the
   pause, and the window worked, with a test client after 181 s and with Tor Browser and its
   multiplexed session after 180 s [measured here, emulated; section 8.5]. Longer pauses, Xen
   4.19, a pause across the browser's 24 h timers, memory ballooning around the pause and the
   recovery of a multiplexed session that broke during it are open.
10. **Refill interference** as a function of `preload-dispvm-delay` for a prelaunched browser,
    including how long the synchronous domain build blocks qubesd.
11. **Xorg in the image**: start time on Xen hardware (12-13 ms in the container, about 2.2 s
    emulated; section 9.2), and whether software rendering of Tor Browser starts cleanly there.
    The glamor question is settled for qtb's own build of the video driver, not for the stock
    binary.
12. **Transport**: set-up and steady-state cost of the multiplexed call over a real vchan;
    per-connection qrexec latency under page-load concurrency (10-30 simultaneous connections),
    with and without another qube starting; whether ordinary browsing reaches the
    128-connection limit, which all qubes that call the tor qube share. (`qrexec-client-vm
    --use-stdin-socket` with the real qrexec and under the forwarder's seccomp filter works on
    the bench [measured here, emulated; `test/e2e/README.md`].) For the netvm mode: duration of
    the vif hotplug script, the fate of an early SYN, the wait in `boot_wait_for_devices`, and
    the deferred-netvm path after a tor-qube restart.
13. **The tor qube side on a real Whonix-Gateway**: the installer; the boot hook in
    `/rw/config/rc.local-early.d` running before tor; the AppArmor rule under enforcement,
    given that tor exits when it cannot create the listener at a reload (section 8.4); the
    service configuration for a socket reached through a symbolic link; the step that repeats
    the two changes before every start of tor, under a running systemd; tor's behaviour with a
    network behind this path; and that filling the pool starts the tor qube, because the idle
    multiplexed call is made at boot.
14. **The dom0 share of a miss** on the target machine: thin-pool snapshot or reflink clone,
    qmemman, domain build, block hot-plug per disk, the share of the application-menu handler
    in `CreateDisposable` and of XZ decompression in the stock domain build. Also whether the
    openQA debug console inflates the 4.5-7.0 s guest phase, and the slow-boot tail reported
    in [qubes-issues #10420](https://github.com/QubesOS/qubes-issues/issues/10420).
15. **Cold read** of the browser's start-up file set through a Xen block frontend from a fresh
    snapshot, with and without the read-ahead pass. In the container the pass helped the lean
    image and not the default one (section 7.8).
16. **The calibration loop on hardware**: whether stock qubes log "tsc: Fast TSC calibration
    failed", and what the patch saves there (Edera: 48 ms).
17. **Launcher overhead**: start-up of the Python launcher in dom0 (10 ms to the request and 14
    ms to the exit in the development container, section 4.8) against `qvm-run`, and whether
    setting the `gui-*` features on the disposable template shortens the daemon start.
18. **Window size**: placement and size on monitors smaller or larger than the guest's initial
    screen, and whether the inner size after maximising matches a normally started Tor Browser
    on the same monitor.
19. **Keyboard layout** of a browser that was preloaded under another layout. The guest
    re-reads the layout when the GUI daemon connects (`DESIGN.md` section 6). On the bench a
    change from `us` to `de` during the pause arrived, checked with a typed address [measured
    here, emulated, one run with the finished image; `test/e2e/README.md`]. Other layouts, and
    a real dom0, are open; a change while the browser is in use is not followed.
20. **A 229.5 s stall in one of ten bench runs**, which ended when the kernel printed "random:
    crng init done". No guest binary in that run imports `getrandom`, six further runs did not
    reproduce it, and the only hypothesis is a lost wake-up of a halted vCPU under emulation;
    the cause was not established [measured here, emulated]. Separately, the bench CPU has no
    RDRAND and a non-blocking `getrandom` fails there when init starts; this is not expected on
    hardware with RDRAND and is unverified.

Loose ends that need no Qubes hardware but were not closed: what a caller sees when `logger` is
missing in the guest; differences between the release4.3 heads and the packages of the R4.3.2
ISO (on the updated CI system of job 209525 the versions equal the heads except
qubes-gui-daemon 4.3.20 against 4.3.21 and qubes-gui-agent 4.3.21 against 4.3.22; the code
differences were not diffed beyond the files named under Conventions); which 4.3.x release
first shipped `preload-dispvm-delay`; `privacy.spoof_english` and sandbox-level preferences;
the GPG signatures of the Tor Browser sums file and of the Qubes package index; the provenance
of the Alpine packaging in section 5.6; how much memory a guest with a compressed image needs;
at what speed of the storage compression begins to pay (between 150 and 500 MB/s); what the
kernel's bounds check costs while the browser runs; whether the Mesa shader cache in the seed
is used on a CPU other than the build machine's; whether the seed holds an identifier outside
the 28 kinds that were found by comparing independent runs; restart of the qrexec agent after
it dies, as far as dom0's daemon accepting the reconnect is concerned; and the bench's
main-branch dom0 daemons against the 4.3.21 GUI daemon, which were not run in the final state.

## 12. Sources

Links to individual issues, pull requests, mailing-list messages and papers are given where
they are used. The recurring sources are:

| Source | What it is |
|---|---|
| [openQA 209525](https://openqa.qubes-os.org/tests/209525/file/system_tests-perf_test_results.txt), [journal](https://openqa.qubes-os.org/tests/209525/file/system_tests-journalctl.log) | 2026-12-17, R4.3.2 with pending updates, Xen 4.19.6, worker hw7, guest kernel 6.18.68; job result "failed" |
| [openQA 206382](https://openqa.qubes-os.org/tests/206382/file/system_tests-perf_test_results.txt) | 2026-11-26, R4.3.2 with pending updates (qubes-core-dom0 4.3.53), Xen 4.19.6, hw7, guest kernel 6.18.64; passed |
| [openQA 208129](https://openqa.qubes-os.org/tests/208129/file/system_tests-perf_test_results.txt) | 2026-12-08, R4.4.1 devel with pending updates, Xen 4.22.0, hw7 |
| [openQA 209875](https://openqa.qubes-os.org/tests/209875/file/system_tests-perf_test_results.txt) | 2026-12-19, R4.4.1 with 17 unmerged pull-request commits, Xen 4.22.0, hw7 |
| [openQA 209521](https://openqa.qubes-os.org/tests/209521/file/system_tests-perf_test_results.txt), 208451, 207530 | qrexec performance, R4.3 with pending updates, worker hw1 |
| qubes-core-admin tests-data/dispvm_perf/nv56-mem32.json | R4.3-rc2, 2025-09-22, Core Ultra 7 155H, 32 GB; predates the delay setting |
| <https://github.com/3hhh/qubes-performance> (39472e5b) | ThinkPad T530 samples for R4.3.0 |
| `test/xen-harness/README.md` | the bench |
| `test/e2e/README.md` | on the bench: the GUI experiment (release4.3 dom0 daemons and GUI daemon against the 4.4.2 agent, test clients) and the end-to-end test of the finished images with Tor Browser |
| `test/native/README.md` | the finished images started natively, without Xen: start times, readiness rule, guest's share of a hit, memory, sound, restart, end |
| `docs/evidence/README.md` | five screenshots of end-to-end runs and what they do not show |
| `guest/init/README.md`, `guest/agents/README.md`, `guest/rootfs/README.md`, `guest/socks/README.md`, `torvm/README.md`, `dom0/README.md` | build-phase tests and measurements of the components |
| `DESIGN.md` | the design the build phase ended with |
| `docs/upstream-notes.md` | defects and surprises found in other projects on the way |
| `docs/install.md`, `docs/measure-on-qubes.md` | installation, and the measurements that need a real Qubes machine; neither was executed on one |
| `kernel/README.md`, `kernel/experiments/` | kernel experiments and their reproduction |
| `docs/tb-probe/README.md`, `docs/tb-probe/closure-*.txt`, `docs/tb-probe/results/` | Tor Browser probe, closure lists, raw results |

Source trees read, beyond the versions listed under Conventions:

| Repository | Version |
|---|---|
| qubes-core-qubesdb | release4.3 head (ec6e8299, 4.3.4; identical to main) |
| qubes-mgmt-salt-dom0-virtual-machines | main (e0836d54, 4.4.0) as local clone; of release4.3 (823040c3) only `qvm/disposable-preload.sls` was read, on the web, and it is byte-identical |
| qubes-linux-utils | release4.3 (252cbdb3, 4.3.20) for all three files cited; `qmemman/meminfo-writer.c:68-69` matches release4.3 only, the udev rule and `dracut/simple/init.sh` are identical on main (fc239137, 4.4.1) |
| qubes-gui-common | main and release4.3, as marked |
| qubes-desktop-linux-common | v4.3.1 |
| qubes-vmm-xen | 4.19.6 (release4.3) and 4.22.0 (main) |
| qubes-linux-kernel | main (7.3.9) as local clone; `config-base`, `config-qubes` and `kernel.spec.in` of the stable-6.18 branch read on the web |
| qubes-core-vchan-xen | release4.3 a1337c28 and main 866285ad, both 4.2.8 |
| qubes-vmm-xen-stubdom-linux, qubes-core-admin-addon-whonix | main, v4.4.0 (33cfacfd, cc2b3689) |
| qubes-doc, qubes-mirage-firewall | main of 2026-12-21 (e1c83cca) and of 2026-12-16 (6188bf46) |
| qubes-app-split-browser | main, v0.17.5 (3bf9c085) |
| qubes-whonix, whonix-firewall, anon-gw-anonymizer-config, bootclockrandomization | master: 25.9-1 (f4176a73), 19.6-1 (919cbd69), 22.1-1 (d498a4a6), 8.4-1 (57c213df) |
| linux, other versions | file copies without a recorded commit: `drivers/net/xen-netback/xenbus.c` (taken as v6.12) and edera-dev `arch/x86/xen/time.c` (6.18-lts and mainline); torvalds master read on the web only |
| tor | `doc/man/tor.1.txt`, file copy taken from release-0.4.8, commit not recorded; tor 0.4.9.11 as a binary in the listener tests |
| firecracker | main, two documentation files, read on the web only |
| libvirt | `src/libxl/libxl_conf.c`, file copy, version not recorded |
| nss | nss-dev/nss, commit 06c1c66 |
