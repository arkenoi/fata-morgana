# xen-harness: a Xen + qrexec test bench that runs inside QEMU

A way to boot a guest image the way Qubes dom0 would (xl domain, QubesDB,
qrexec-daemon) and talk to it over real qrexec, on a machine that has no Xen,
no KVM and no Qubes.

```
host (Linux, no KVM)
└─ qemu-system-x86_64 -accel tcg            software emulation of an AMD CPU with SVM
   └─ Xen 4.17 (Ubuntu /boot/xen-4.17-amd64.gz)
      ├─ dom0: PV, kernel 6.18.71 (harness.config), busybox initramfs with
      │        Ubuntu's xen-utils-4.17 (xl, xenstored, xenconsoled) and the
      │        Qubes dom0 daemons built from source (qubesdb-daemon, qrexec-daemon)
      └─ domU: PVH (or PV), any kernel + initramfs and/or disk image; for the
               self-test a busybox guest running qubesdb-daemon + qrexec-agent
```

Everything inside QEMU is emulated instruction by instruction. The bench is a
**functional** test rig. Its timings are not Qubes timings; read "What the
timings mean" before quoting any number from it.

## Quick start

```sh
cd test/xen-harness
./run.sh build        # kernel (~5 min first time), Qubes agents, two initramfs images
./run.sh selftest     # ~35 s; 18 checks; writes $HARNESS/READY on success
./run.sh dom0         # ~15 s; boots to dom0 only and prints "xl list"

# an arbitrary guest, with a dom0-side test script
./run.sh guest --kernel /path/bzImage --initrd /path/initramfs.cpio.gz \
      --disk /path/root.squashfs --mem 400 --vcpus 2 \
      --cmdline "console=hvc0 root=/dev/xvda ro xen_privcmd.unrestricted" \
      --test examples/disk-test.sh --out /some/dir
```

`run.sh` with no arguments prints the full option list. Every mode rebuilds
what is missing or stale first. Only one QEMU is started per invocation.

The host's QEMU can kill the guest's kernel: rarely in the default mode, but
a long session is worth the QEMU that `./build-qemu.sh` makes ("Guest kernel
panics" below).

Host packages used (Ubuntu 24.04): `qemu-system-x86` 8.2.2, `xen-utils-4.17`,
`xen-hypervisor-4.17-amd64`, `libxen-dev`, `busybox-static`, a C toolchain,
`python3`. Paths are set in `env.sh`; every one can be overridden from the
environment (`QTB_BUILD`, `DL`, `REFS`, `HARNESS`, `KSRC_TARBALL`, `KTREE`,
`STAGE`, `IMG`, `RUNS`, `XEN_GZ`, `XEN_BIN`, `JOBS`, `NICE`).

## Files

| File | Purpose |
|---|---|
| `run.sh` | Entry point: build, boot, collect logs, summarise. |
| `env.sh` | Paths and build parallelism (defaults: `nice -n 5 make -j3`). |
| `harness.config`, `build-kernel.sh` | One small kernel (tinyconfig + fragment, 4.9 MB bzImage, no modules) usable as PV dom0 and as PVH/PV domU. The build fails if Kconfig drops a requested symbol. |
| `build-qubes-agents.sh` | Builds libvchan-xen, QubesDB and qrexec from the reference sources into `$STAGE/{dom0,guest}`. Reusable for a real guest image. |
| `patches/qrexec-agent-nopam-setuid.patch` | Makes a no-PAM qrexec-agent honour the requested user (see below). |
| `mk-dom0-initramfs.sh`, `dom0/` | dom0 image: `init` (xenstored, xen-init-dom0, xenconsoled), `main.sh` (driver), `lib.sh` (guest start-up and helpers), `qrexec-policy-stub`, `xen-block-script`, `tests/selftest.sh`. |
| `mk-guest-initramfs.sh`, `guest/` | Self-test guest: busybox + Qubes guest binaries, `init` starts qubesdb-daemon and qrexec-agent without systemd. |
| `tools/bt.c` | Timestamp helper (`bt mark`, `bt follow`, `bt now`). |
| `tools/vchan-ping.c` | Raw vchan ping/pong over the Qubes libvchan API. |
| `qemu-run.py` | Runs QEMU, timestamps every serial line with the host clock, enforces the timeout. |
| `summarize.py` | Splits the serial log by origin and prints the timing table. |
| `examples/` | Sample `--test` scripts: `disk-test.sh`, `calibrate.sh`, `stress.sh`. |
| `build-qemu.sh`, `patches/qemu-svm-injected-intr-once.patch`, `patches/qemu-svm-cr-read-intercept.patch` | Optional QEMU 9.2.4 with two local fixes: the first against the guest kernel panics (all modes), the second for the experimental `--paging hap` mode. |

Build products live in `$HARNESS` (default: the directory `harness` next to
`$QTB_BUILD`; downloads and reference sources default to `$QTB_DL` and
`$QTB_REFS`): `linux/`, `stage/`,
`img/`, `runs/<run>/`, `logs/`, and `READY` (contains the path of `run.sh`
after a passing self-test). Nothing large is stored next to the scripts.

## How a guest is started

`dom0/lib.sh:guest_start` follows what qubesd does (`qubes/vm/qubesvm.py`:
`start_qubesdb`, `create_qdb_entries`, `start_qrexec_daemon`):

0. The `--pre` script, if there is one, is sourced: for whatever has to exist
   in dom0 before the guest can ask for it (a qrexec service the guest calls
   while it boots, a second X server). Its variables are visible to the
   `--test` script. If it returns non-zero no guest is created and the run
   fails. `events.txt` has `pre-start` and `pre-end rc=N`.
1. `xl create -p` from a generated config (`type="pvh"`, direct kernel boot,
   `tsc_mode="native"` as in Qubes' libvirt template, optional
   `disk = [ 'format=raw, vdev=xvda, access=ro, target=/dev/sdb' ]`).
2. `qubesdb-daemon <domid> <name>`, then one `qubesdb-write` with the entries
   an AppVM without netvm gets (`/name`, `/type`, `/default-user`, ...; values
   are placeholders) plus any `--qdb "/path value"`.
3. `xl unpause`.
4. `qrexec-daemon -p /usr/bin/qrexec-policy-stub -u <uuid> -- <domid> <name>
   <default-user>` with `QREXEC_STARTUP_TIMEOUT`. The foreground process
   returns 0 once the agent's vchan handshake is done; that moment is the
   "qrexec-agent connected" timestamp.
5. The `--test` script is sourced. It can use `qrun USER 'command'`
   (`qrexec-client -d <guest> USER:command`), `guest_wait_console ERE SECS`,
   `mark_save NAME` (adds a timestamped event), `$GUEST_NAME`, `$GUEST_DOMID`,
   and plain `xl`, `xenstore-*`, `qubesdb-*`, `qrexec-client`. Its exit status
   becomes the exit status of `run.sh`.

The guest kernel and initramfs travel inside dom0's initramfs (dom0 RAM grows
by 2.5x their size). A `--disk` image stays on the host: QEMU AHCI disk ->
dom0 `/dev/sdb` -> blkback -> guest `/dev/xvda`, read-only with a QEMU
snapshot unless `--disk-rw`. Use `--disk` for anything big.

### What a guest must do for qrexec to work here (and on Qubes)

* Kernel command line must contain **`xen_privcmd.unrestricted`** on kernels
  that carry the XSA-482 privcmd restriction (6.18.71 does). Without it the
  kernel logs `xen:xen_privcmd: No target domain found, blocking all
  hypercalls`, `libvchan_is_open()` fails (`xc_evtchn_status: Operation not
  permitted`), guest qubesdb-daemon dies with "vchan error while waiting for
  DB sync", and every qrexec call times out. The qrexec-daemon handshake still
  reports "connected" in that state, so a connected agent alone is not proof
  of working qrexec. Qubes passes this flag to every VM
  (`qubes/config.py`, `kernelopts_common`). `run.sh guest` warns when it is
  missing.
* `/dev/xen/{evtchn,gntdev,gntalloc,privcmd,xenbus,hypercall}` need mode 0660
  group `qubes` (what `udev-qubes-misc.rules` does) if qrexec-client-vm is to
  work for a non-root user. `guest/init` does this by hand.
* `qubesdb-daemon 0` first, then `/usr/lib/qubes/qrexec-agent`. `/run/qubes`
  must exist. `guest/init` is a complete 60-line example with no systemd.
* glibc needs `libgcc_s.so.1` at run time for `pthread_cancel` (xl aborts
  without it; the vchan libraries are pthread users too).

## Building the Qubes pieces (`build-qubes-agents.sh`)

Sources: `$REFS/qubes-core-vchan-xen` 4.2.8, `qubes-core-qubesdb` 4.3.4,
`qubes-core-qrexec` 4.4.2, copied to `$QBUILD` and built with gcc 13.3 against
Ubuntu's libxen 4.17 in about 5 s. No source changes were needed to compile.

| Component | How | Optional dependency switched off |
|---|---|---|
| libvchan-xen | `make -C vchan -f Makefile.linux` | - |
| qubesdb | `make -C daemon SYSTEMD=0`, `make -C client` | systemd (the daemon forks and signals readiness through a pipe instead of sd_notify) |
| qrexec | `make -C libqrexec`, `make -C daemon`, `make -C agent HAVE_PAM_APPL= qrexec-agent qrexec-client-vm qrexec-fork-server` | PAM. Explicit targets avoid the pandoc man pages. |

Not built: the Python policy daemon, `qrexec-policy-exec`, systemd units, PAM
config, the GUI side.

**No-PAM agent patch.** Upstream's no-PAM branch of `do_exec()` runs RPC
services as root whatever user was asked for and runs plain commands through
`/bin/su`. `patches/qrexec-agent-nopam-setuid.patch` (applied by default,
`NOPAM_SETUID=0` to skip) replaces that branch with getpwnam + initgroups +
setgid + setuid + environment + exec. It is a local patch, not upstream.
`WITH_PAM=1` builds the stock PAM variant instead.

**Policy stub.** `dom0/qrexec-policy-stub` is passed to qrexec-daemon with
`-p`. It allows every call and logs it. It is a stand-in for
`qrexec-policy-exec`; the bench proves the transport, not policy evaluation.
qrexec-daemon first tries `/run/qubes/policy.sock`, logs "connection to socket
failed", then execs the stub; that log line is expected.

The guest binaries are dynamically linked against Xen **4.17** libraries
(libxenvchan, libxenctrl, libxenstore, libxengnttab, libxenevtchn, ...). A
real Qubes R4.3 dom0 runs a newer Xen; the guest-side libraries talk to the
kernel devices and should carry over, but that was not tested here.

## What was verified

`./run.sh selftest` (PVH guest, 400 MB, 2 vCPUs), 18 checks, all passing in
every default-configuration run so far:

* raw vchan between dom0 and the guest (3 ping/pong round trips, both ends);
* QubesDB: dom0 reads an entry back, the guest reads `/name` and
  `/default-user` through its own qubesdb-daemon;
* dom0 -> guest: `qrexec-client -d bench-guest 'root:echo hello-from-guest; id'`
  prints `hello-from-guest` / `uid=0(root) gid=0(root) groups=0(root)`, exit 0;
* the same as `user` (uid 1000, groups qubes+user, `HOME=/home/user`), the
  `DEFAULT:` user keyword, exit-code propagation (42), an RPC service with
  argument and stdin (`DEFAULT:QUBESRPC test.GuestEcho+myarg dom0`), and
  1 MiB through the data vchan with matching md5;
* guest -> dom0: `qrexec-client-vm dom0 test.Echo+foo` run as `user` in the
  guest, service executed in dom0, data and exit code returned (allowed by
  the stub policy).

Also run: `run.sh dom0` (xl list shows Domain-0), `run.sh guest` with
`--disk` (squashfs mounted from `/dev/xvda` in the guest), `--qdb`,
`--no-qubes`, `--cfg-extra`, `--type pv` (18/18).

**PVH works** as the guest type; PV also works and was not needed as a
fallback. PVH needs Xen to run an HVM container, which under TCG works with
shadow paging out of the box and with HAP only with a patched QEMU (below).

## Results of a run

`--out DIR` (default `$RUNS/<timestamp>-<mode>`):

| File | Content |
|---|---|
| `serial.log` | Everything from the emulated COM1 (Xen, dom0, relayed guest console), each line stamped with host wall clock and seconds since QEMU start. |
| `guest-console.log` | The guest's hvc0 console with dom0 timestamps. |
| `dom0.log`, `xen.log` | The rest, by origin. Early guest output through Xen's debug port (`earlyprintk=xenboot`) appears in `xen.log` as `(d1) ...`. |
| `events.txt` | All `@@EVENT` lines with host and dom0 clocks. |
| `summary.txt` | Wall-clock timestamps and deltas for: xl create issued, xl create returned, guest unpaused, first guest console output, qrexec-agent connected; guest-side events; check counts; a warning if Xen reported a guest crash. |
| `conditions.txt` | QEMU version, paging mode, CPU model, memory, guest parameters, host load. Compare runs only when this matches. |
| `results/bench/` | `xl -v create` log, guest config, xenstore dump, `xl dmesg`, qrexec and qubesdb logs, xenconsoled's raw guest log. |

Exit status: the test script's status; 124 host timeout; 125 bench died
without reporting; 96 the test passed but Xen reported a guest crash.

## What was measured

All numbers: QEMU TCG on a 4-core host shared with other builds (load average
1.5-4.7), QEMU `-smp 2`, dom0 1 vCPU / 640 MB, guest = harness kernel +
self-test initramfs (3 MB), PVH, 400 MB, 2 vCPUs unless stated. Clock: dom0
CLOCK_MONOTONIC, which follows host time. **None of these is a prediction for
real hardware.**

Build (nice -n 5, `-j3`): kernel 325 s from scratch (13-28 s incremental);
Qubes agents 5 s; images a few seconds; optional QEMU 9.2.4 133-200 s.

Bench bring-up: Xen banner at +0.2-0.3 s, dom0 toolstack ready (xenstored,
xenconsoled, `xl list` answered) at +5.1-7.4 s after QEMU start.

Guest start, default configuration (shadow paging, stock QEMU 8.2.2), two
runs (`runs/t23-selftest-final-{1,2}`):

| Interval | Run 1 | Run 2 |
|---|---|---|
| xl create issued -> returned (domain built, paused) | 1.21 s | 1.18 s |
| xl create issued -> guest unpaused (QubesDB started and filled in between) | 3.04 s | 2.79 s |
| guest unpaused -> first guest output via Xen debug port | 0.04 s | 0.09 s |
| guest unpaused -> first output on the guest console (hvc0) | 7.37 s | 6.88 s |
| guest unpaused -> qrexec-agent connected | 12.64 s | 13.25 s |
| **xl create issued -> qrexec-agent connected** | **15.68 s** | **16.04 s** |
| `qrexec-client root:true` round trip (5 calls) | 416-575 ms | 483-865 ms |
| whole `run.sh selftest` | 34 s | 37 s |

Other configurations, same guest:

| Configuration | xl create -> qrexec connected | Notes |
|---|---|---|
| PV guest (`--type pv`), stock QEMU | 5.93 s (1 run) | console output 7 ms after unpause |
| PVH, `--paging hap`, patched QEMU 9.2.4 | 10.53 / 10.71 / 11.95 s (3 runs) | experimental, see below |
| PVH, shadow, before `tsc_mode=native` and the legacy-pty fix | 22.7 / 23.1 / 26.4 s (3 runs) | shows how much bench configuration alone moves the number |
| PVH 300 MB 1 vCPU + squashfs disk, shadow | 14.54 s (1 run) | `runs/t25-guestmode-final` |

Run-to-run spread of the headline interval under identical settings was 2-13%
in these small samples, with the host load varying underneath.

Emulation slow-down (`examples/calibrate.sh`; same busybox binary, guest clock
versus the host running it natively; one run each):

| Workload | host | dom0 (PV) | guest PVH shadow | guest PVH hap |
|---|---|---|---|---|
| 200,000 shell loop iterations | 0.35 s | 5.8-8.0 s (17-23x) | 5.83 s (17x) | 5.84 s (17x) |
| md5 of 64 MiB from /dev/zero | 0.18 s | 1.4 s (8x) | 1.91 s (11x) | 2.25 s (13x) |
| 200 x fork+exec `/bin/true` | 0.28 s | 4.2-5.8 s (15-21x) | 12.8 s (46x) | about 4.6 s (16x; from 300 forks in 6.5-7.4 s) |

Same kernel + initramfs on plain QEMU TCG without Xen (1 run): "Run /init" at
guest time 1.81 s. Under Xen/hap the same point is at 4.5-5.5 s, of which
2.7-3.4 s is the one loop described next.

### A finding about the guest kernel that is not an artefact

A PVH domU has no emulated PIT. Linux still runs `quick_pit_calibrate()` in
early boot because Xen only overrides `x86_platform.calibrate_tsc`, not
`calibrate_cpu` (KVM overrides both; `arch/x86/xen/time.c` line 569 versus
`arch/x86/kernel/kvmclock.c` lines 323-324 in 6.18.71). Port 0x42 reads back
0xff, so `pit_expect_msb(0xff)` runs its full 50,000 iterations of two `inb`s
and the kernel prints `tsc: Fast TSC calibration failed`.

Measured here by logging VM exits in QEMU (PVH, hap, 1 vCPU, `tsc_mode=native`,
boot up to the first line of `/init`): 104,080 exits in total, **100,006 of
them I/O exits for port 0x42**. In the bench that loop costs 2.0-3.4 s. On real
hardware an I/O exit is of the order of a microsecond or a few, so the same
100,000 exits would cost on the order of 0.1-0.3 s per VM boot. That figure is
an estimate, not a measurement; it needs checking on a real Qubes machine. No
kernel parameter skips the loop on AMD or on Intel without CPUID leaf 0x16
visible to the guest; a small guest-kernel patch would.

## What the timings mean

* Straight-line code runs 8-23x slower than native (table above). The factor
  depends on the workload, so even ratios between two phases of one boot are
  not preserved.
* Anything that makes Xen intervene costs far more than on hardware. A VM
  exit round trip measured 20-34 us here (I/O exits in the PIT loop: 2.0-2.2 s
  per 100,000 under shadow, 2.7-3.4 s under hap), roughly ten or more times
  what such an exit is expected to cost on hardware. Under shadow paging every guest page-table update traps as well:
  fork+exec is 46x native in the guest against 15-21x in PV dom0.
* Real Qubes guests use HAP (EPT/NPT) with hardware TLBs; neither bench mode
  models that cost structure.
* The bench's own defaults moved the headline number from about 23 s to
  about 16 s (emulated TSC, 256 legacy ptys in the harness kernel) without any
  change that would matter on hardware.

Usable for: does it boot, does qrexec connect, does a service call work, which
order do things happen in, how many VM exits or page-table operations does a
boot variant cause. Usable with care for: like-for-like A/B of two guest
variants (same `conditions.txt`, several runs each, differences well above
the 2-13% noise), read as "B does less emulated work than A". Not usable for:
absolute start-up times, small differences, anything dominated by disk or
memory bandwidth, or deciding between designs whose cost on hardware is
different in kind (for example PV versus PVH: PV wins by 2.6x here and that
says nothing about Qubes).

## Guest kernel panics

**QEMU can deliver an interrupt that Xen injects a second time**, and a Linux
guest does not survive that: "BUG: ENTRY_TRAMPOLINE stack guard page was hit",
then "Kernel panic - not syncing: Fatal exception in interrupt". It is a fault
of the emulation and says nothing about the guest.

Cause, by the source: `helper_vmrun()` (`target/i386/tcg/sysemu/svm_helper.c`)
delivers the injected interrupt itself but leaves its number in
`exception_index`. If the virtual CPU is asked to leave its execution loop
before its next exit, the main loop finds the number and delivers it again,
whatever the interrupt flag says: the event channel's handler is interrupted by
itself in its first instructions, before it has switched the GS base.
`patches/qemu-svm-injected-intr-once.patch` resets the number, one line.

Affected are Ubuntu's 8.2.2 and 9.2.4, which have the same code there, and, by
reading only, QEMU's master of 2026-12-25. One TCG thread for all virtual CPUs
(`TCG_THREAD=single`) makes the panic frequent; `run.sh selftest`, shadow
paging, 2026-12-25:

| QEMU | runs with this panic |
|---|---|
| Ubuntu's 8.2.2 | 6 of 8 |
| 9.2.4 without the patch | 7 of 8 |
| 9.2.4 with the patch | 0 of 16, all 18 checks passed in each |

With the default, one thread for each CPU, it is rare: the bench's own small
guest never showed it (about 20 runs, 6 of them `examples/stress.sh`), but with
the real image in `../e2e` three of seven sessions of several minutes ended this way on
8.2.2, and none of six on the patched QEMU. 8.2.2 itself was not built with the
patch.

`build-qemu.sh` applies the patch. The bench still takes the host's QEMU unless
it is told otherwise, for every mode and for `../e2e`:

```sh
./build-qemu.sh        # 2-4 min, needs network; rebuilds when a patch has changed
export QEMU_BIN="$HARNESS/qemu/bin/qemu-system-x86_64"   # HARNESS: "harness" next to $QTB_BUILD
./run.sh selftest
```

`conditions.txt` of every run names the QEMU. Results of two different ones are
no A/B comparison.

## HAP vs shadow

`--paging shadow` (default) runs Xen's HVM/PVH guests on shadow page tables,
`-cpu qemu64,+svm`. It works with Ubuntu's QEMU 8.2.2, but for the panics
described above.

`--paging hap` uses nested paging, `-cpu qemu64,+svm,+npt`. It needs
`./build-qemu.sh` (QEMU 9.2.4, release signature verified, minimal TCG-only
build) because of two more emulator bugs found on the way:

1. QEMU 8.2.2 ignores the nested page tables while the L2 guest has paging
   off, which is how every PVH/HVM guest starts. The guest executes from the
   wrong memory and prints nothing (xenctx shows the instruction pointer
   sweeping through zeroed memory). Fixed upstream by "target/i386: Walk NPT
   in guest real mode" (commit b56617bbcb47), present in 9.2.4.
2. QEMU 9.2.4 checks every `mov %crN, reg` against the CR0-read intercept
   (`decode-new.c.inc` adds the register number only `if
   (decode->e.intercept)`, and `SVM_EXIT_READ_CR0` is 0). Under Xen/HAP a
   guest's CR2 read in its page-fault handler therefore exits to Xen, which
   answers from a stale software copy, and Linux dies on its first early page
   fault. `patches/qemu-svm-cr-read-intercept.patch` fixes it. QEMU's master
   had not fixed it on 2026-12-25 (`docs/upstream-notes.md`).

With both fixes a PVH guest boots under HAP, passes the self-test (5 of 5)
and reaches qrexec roughly 30% sooner than under shadow. How reliable it is:

* single-threaded TCG (`TCG_THREAD=single`): without the third patch, the one
  against the double interrupt, guests died of the panic above as soon as user
  space started, 6 of 6 in one series; in a later one of 6 runs three panicked
  and one hung. With it 12 of 12 runs passed all 18 checks. This mode is where
  the cause was found;
* multi-threaded TCG (default), **before that patch existed**: 3 guest triple
  faults in 19 runs (one in `examples/calibrate.sh`, two in six
  `examples/stress.sh` runs). Guest RIP at the fault:
  `ktime_get_update_offsets_now+0x0` (vCPU 0, inside the timer interrupt),
  `pv_native_safe_halt+0x17` (vCPU 1, waking from idle), and one on vCPU 1
  where Xen's dump shows hypervisor context only. 22 short boots made by
  another user of the bench in the same mode showed no triple fault. The first
  two would fit the same cause; these runs were not repeated with the patch,
  so whether it ends the triple faults too is not known.

`run.sh` therefore keeps shadow as the default, prints a warning for `--paging
hap`, and `summary.txt` flags any crash Xen reports.

## Known limits

* TCG only. Timings are for comparison under identical conditions at best.
* `--paging hap` is experimental (above).
* The policy is an allow-all stub; no qrexec policy daemon, no qubesd, no
  libvirt. The guest config is an xl config written by `dom0/lib.sh`, not
  Qubes' libvirt XML; only `tsc_mode="native"` was carried over from it.
* No network backend is configured for the guest (netback is in the kernel,
  no vif in the config; add one with `--cfg-extra` and set it up from the
  test script). No GUI daemon, no audio, no memory balloon manager (qmemman).
* dom0 has 1 vCPU and lives in RAM; a guest initramfs of N MB costs about
  2.5 N MB of dom0 memory. Big images belong on `--disk`.
* One guest per run. Guest-to-guest qrexec was not tried.
* Xen is 4.17.4-pre (Ubuntu), Qubes R4.3 ships a newer Xen with its own
  patches; hypervisor behaviour and the libxl domain builder may differ.
* The emulated CPU is `qemu64` with SVM (AuthenticAMD). CPU feature probing
  in the guest sees that, not the user's hardware.
* Runs by different users of the bench at the same time share the host's
  4 cores; `conditions.txt` records the load average at start, nothing more.
