# qtb launcher kernel

A minimal Linux 6.18.71 for one job: a Qubes R4.3 Xen **PVH** qube that runs
Xorg + the Qubes GUI agent + qrexec + Tor Browser, and reaches `init` as fast as
possible. No modules, no initramfs, no PCI, 740 config symbols (the Qubes
kernel config sets about 10 000).

Everything here was built and run in a container **without KVM and without
Xen on the host**. All boots are emulated:

* **QEMU/TCG** – the kernel directly on QEMU's q35 machine (PVH ELF entry).
* **Xen bench** – `../test/xen-harness`: QEMU/TCG → real Xen 4.17 → PV dom0 →
  this kernel as a real PVH domU, with the real Qubes qubesdb/qrexec daemons.

So every time below is an emulated time. They are good for comparing two
variants in the same setup and for counting what the kernel does; none of them
is a prediction for hardware. Nothing was run on a real Qubes machine.

Two things to know before reading any Xen figure here:

* **The bench has two paging modes**, and a figure means something only next
  to another one from the same mode. *Shadow* paging (stock QEMU 8.2.2) is the
  bench's default. *HAP* (nested paging, emulated as AMD NPT by a patched QEMU
  9.2.4) is experimental and triple-faults at times. A Qubes PVH qube always
  runs with nested paging on a real CPU; neither mode behaves like that. The
  first round of measurements here went from HAP to shadow part-way, and some
  of its comparisons had one side in each mode. Every Xen figure below now
  names its mode (taken from the `conditions.txt` the bench writes for each
  run). Where a comparison had crossed the switch it is given as repeated
  within one mode by the project's verification pass (`../docs/research.md`,
  section 6.6; "repeated" below), or it has been dropped.
* **Which build.** Three builds occur below. Most timing experiments were
  made on the *first* one (740 symbols, `vmlinux.pvh` of 16 718 568 bytes).
  The *second* added `CONFIG_TMPFS_XATTR` (741 symbols). The *current* one
  adds the array bounds check `CONFIG_UBSAN_BOUNDS` with `CONFIG_UBSAN_TRAP`
  (746 symbols; see "Hardening") and nothing else. Six of those only described
  the Rust compiler of the build machine and are gone since (740 now, the same
  machine code; see "Same sources, same bytes"). All functional checks in
  "Status" were repeated on the current build; where a timing is from the
  second or the current build, the text says so.

## Status

| What | Result |
|---|---|
| Config from `allnoconfig` + fragments, every requested value verified in the final `.config` | done, 740 symbols, 0 modules |
| Build `bzImage` + `vmlinux` | done; from scratch between 198 and 301 s at `nice -n 5 make -j3`, depending on what else the machine was doing (308 s with `-j2`); 12 s when only the version string changes |
| Kernel sources: pinned SHA-256 and kernel.org's signature, both checked by `build.sh` before it unpacks anything | done; see "Where the sources come from" |
| Same sources, same bytes | two clean builds in different directories, under different host names, time zones, locales and umasks, the second with another `rustc` and a `pahole` on the `PATH`: all images and the Qubes kernel directory identical; see "Same sources, same bytes" |
| Boot under QEMU/TCG to a static test init | works |
| Firefox sandbox prerequisites (seccomp-bpf + TSYNC, user/pid/net/ipc namespaces, unprivileged userns, memfd, …) | 59 probes pass under QEMU |
| Writable overlays as the launcher mounts them: tmpfs upper layer over a directory of an erofs image; unlink, rename, rmdir + mkdir, rename of directories; mount options `redirect_dir=on`, `metacopy=on` | 82 checks pass under QEMU and on the Xen bench (shadow); see "Overlays" |
| Boot as Xen 4.17 PVH domU, 2 vCPUs | works (shadow mode; the first build also in HAP mode) |
| `/dev/xen/{evtchn,gntdev,gntalloc,privcmd,xenbus,hypercall}`, xenfs | present **and exercised** (hypercall, evtchn bind, grant alloc+mmap, xenstore read) |
| blkfront | disk connects; erofs root mounted from `/dev/xvda` with no initramfs |
| netfront | driver registers; **not tested by the tests in this directory** (no netback in their dom0). `../guest/init/tests/run-xen.sh tcp` boots this kernel with a vif against a netback on the bench. |
| Qubes vchan + qubesdb + qrexec (both directions) on this kernel | the bench's 18-check selftest passes |
| Clean shutdown (`xl shutdown`, as `qvm-shutdown` does) | works, through `/sbin/poweroff` |
| Xorg and the Qubes GUI agent | not by the tests in this directory; `../guest/agents` and `../test/e2e` run them on the bench with `out/vmlinux.pvh` as the guest kernel (see their READMEs for what ran, and when) |
| Tor Browser itself | not by the tests here; `test/e2e/qtb-e2e.sh` runs the whole image on this kernel under Xen 4.17 (emulated) |
| Real hardware, real Qubes dom0, Xen 4.19 | **not tested** |

Last run of the checks, all on the current binaries (`out/vmlinux.pvh` sha256
`3e984cb2…`, `out-qemu/vmlinux` `efbf1e37…`; the bench in shadow mode):

| Check | Command | Result |
|---|---|---|
| Probes, plain QEMU | `./run-qemu.sh -q -- qtb.probe qtb.ovl` | 59 ok / 0 fail; overlay 82 ok / 0 fail |
| Probes, Xen | `./xen-test/run-xen.sh probe` | 77 ok / 1 fail (`getrandom(GRND_NONBLOCK)`: the bench CPU has no RDRAND, see "Known limits"); `xl shutdown` → domain gone after 1.0 s (one run; 1.1 to 1.7 s in five runs of earlier binaries) |
| Overlay probe, Xen, production command line | `./xen-test/run-xen.sh ovl` | 82 ok / 0 fail |
| Qubes selftest, Xen | `./xen-test/run-xen.sh qubes` | 18 of 18, `@@SELFTEST PASS` |
| Delivered files, path handling, `build.sh` leaves installed files alone | `./check-out.sh --build` | 62 ok / 0 fail (54 without `--build`) |
| Two clean builds compared with each other and with the installed kernel | `./repro-check.sh` | 15 ok / 0 fail (8 on the two builds, 7 on the installed kernel) |
| A clean build compared with the installed kernel | `./repro-check.sh --installed` | 8 ok / 0 fail (on the binary before this one, `7ba9e756…`; not repeated, the full run includes it) |

## Files

| File | Purpose |
|---|---|
| `00-base.config` … `debug-off.config` | config fragments, one per concern, every option with its reason |
| `qemu-test.config` | test only: adds a 16550 UART so QEMU has a console, and one RAM disk so the overlay probe can mount an erofs image |
| `keys/kernel-stable-release.asc` | the key kernel.org's stable releases are signed with, and where this copy is from |
| `patches/0001-…cpu_khz….patch` | the one source patch (see "The PIT loop") |
| `build.sh` | fetch-less build: tarball → hash and signature → patch → merge → verify → `bzImage`, `vmlinux`, stripped `vmlinux.pvh`; then the Qubes kernel directory |
| `cmdline.txt` | recommended command line, one reason per parameter |
| `qubes-kernel-dir/`, `mk-qubes-kernel-dir.sh` | `default-kernelopts-*.txt` and the script that assembles the directory dom0 gets as `/var/lib/qubes/vm-kernels/qtb-<kver>/` |
| `check-out.sh` | checks what the build delivers (configs, images, kernel directories) without booting anything |
| `repro-check.sh` | builds the production kernel twice from scratch, under different conditions, and compares the results with each other and with the installed kernel |
| `test-init/` | static PID 1: prints time-to-init, runs the probes (`qtb.probe`, `qtb.ovl`), dumps dmesg; `mk-ovl-seed.sh` makes the overlay probe's erofs lower layer |
| `run-qemu.sh`, `analyze-boot.py`, `experiments.sh` | QEMU boot, boot-log/initcall analysis, cost matrix |
| `xen-test/` | runs the kernel on the Xen bench (`run-xen.sh probe`, `initcall`, `root`, `qubes`, `ovl`); `ab-boot.sh` compares the boot time of two kernels in interleaved runs |
| `experiments/*.config` | override fragments for experiments (not production): without VT, with PCI, without tmpfs xattrs, without the array bounds check |

## Build and test

```
export QTB_BUILD=<the project's build directory>     # BUILD_DIR = $(dirname $QTB_BUILD)/kernel
./build.sh prod                 # -> $BUILD_DIR/out/{bzImage,vmlinux,vmlinux.pvh,System.map,config}
                                #    and the Qubes kernel directory (below)
./build.sh qemu                 # -> $BUILD_DIR/out-qemu/ (same + UART + RAM disk)
make -C test-init               # static init, ovl-lower.erofs, test-initramfs.cpio
./check-out.sh                  # are the delivered files complete and consistent? (no boot)
./repro-check.sh                # two clean builds: same bytes? (two full builds; --installed: one)
./run-qemu.sh -- qtb.probe qtb.ovl   # boot under QEMU/TCG, run the probes
./run-qemu.sh -I -- qtb.dmesg initcall_debug log_buf_len=4M      # deterministic (-icount)
./analyze-boot.py $BUILD_DIR/logs/qemu-last.log --map $BUILD_DIR/out-qemu/System.map
./experiments.sh                # cost matrix (16 boots, about 7 minutes)
./xen-test/run-xen.sh probe     # real Xen PVH domU: probes, then xl shutdown
./xen-test/run-xen.sh ovl       # overlay probe, erofs root, production command line
./xen-test/run-xen.sh qubes     # Qubes vchan/qubesdb/qrexec selftest on this kernel
./xen-test/ab-boot.sh old=K1 new=K2 5    # boot time of two kernels, 5 interleaved pairs
./mk-qubes-kernel-dir.sh        # vmlinuz + default-kernelopts-*.txt for dom0
```

Paths. Every script needs `QTB_BUILD` (the project's build directory,
`DESIGN.md` section 11) or `BUILD_DIR` in the environment, and stops with a
message without. `BUILD_DIR` defaults to `$(dirname "$QTB_BUILD")/kernel`,
which is where the other components look for the kernel; the bench is
expected next to it (`harness/`). The tarball is
`$QTB_DL/linux-6.18.71.tar.xz` (without `QTB_DL`: `dl/` next to `BUILD_DIR`;
or `KSRC_TARBALL`), with kernel.org's signature
`linux-6.18.71.tar.sign` next to it (or `KSRC_SIGN`). The build downloads
nothing; `../fetch.sh` gets both files.

**Where the sources come from.** Before unpacking, `build.sh` makes two
independent checks and stops if either fails:

* the tarball's SHA-256 is the pinned one (`d11c8114…6536`, the entry for
  this file in kernel.org's `sha256sums.asc`);
* `gpgv` finds a good signature over the uncompressed tarball by the key
  `647F 2865 4894 E3BD 4571 99BE 38DB BDC8 6092 693E` (Greg Kroah-Hartman,
  who signs the stable releases), with the copy of that key in `keys/` and no
  other key ring. The file says where the copy is from: the same fingerprint
  was found in the Qubes kernel repository (`kernel.org-2-key.asc`), in
  kernel.org's own key repository and on keys.openpgp.org. `gpgv` has no
  trust database; the fingerprint in `build.sh` is the anchor.

`check-out.sh` hands `build.sh` a tarball without a signature, with the
signature of another file and with a good signature by another key; each is
refused. A new kernel version means a new pinned hash; the key stays.

Only one QEMU may run at a time on a shared machine. None of the scripts here
takes the project's bench lock itself: run every command that boots something
as `flock <lock file> ./run-qemu.sh …`. `ab-boot.sh` and `experiments.sh`,
which boot many times, take `BENCH_LOCK=<lock file>` instead and lock each
boot separately.

**Where the results go, and who reads them.** `../guest/*/tests` and
`../test/e2e` boot `$BUILD_DIR/out/vmlinux.pvh` and
`$BUILD_DIR/out-qemu/vmlinux`. `build.sh` therefore writes nothing there
before the build has succeeded and then renames each file into place.
`OUT_DIR=<dir> ./build.sh prod` collects a build somewhere else, so that it
can be tested first (`KERNEL=<dir>/vmlinux.pvh ./xen-test/run-xen.sh …`,
`./run-qemu.sh -k <dir>/vmlinux …`); a second `./build.sh prod` then installs
the same files, because nothing needs rebuilding.

**The Qubes kernel directory** (`vmlinuz` = `vmlinux.pvh`,
`default-kernelopts-common.txt` ending in a space, `default-kernelopts-nopci.txt`)
is written by `mk-qubes-kernel-dir.sh`, which `build.sh prod` runs at its
end, to `$BUILD_DIR/out/qubes-vm-kernel/qtb-<kver>/` and, when `QTB_BUILD` is
set, also to `$QTB_BUILD/out/qubes-vm-kernel/qtb-<kver>/`, where
`../dom0/mkdist.sh` takes it from (`DESIGN.md` section 11). It must contain
nothing else: see "Memory" for what the file `memory-hotplug-supported` would do.

## Same sources, same bytes

The same tarball, fragments, patch, compiler and binutils give the same
`vmlinux.pvh`, `bzImage`, `vmlinux`, `System.map` and Qubes kernel directory,
bit for bit, wherever and whenever they are built. SHA-256 with the versions
used here (gcc 13.3.0-6ubuntu2~24.04.2, binutils 2.42):

    3e984cb24708f5ca9a5f5ee508a5868b38bed1720525f6ecec3ee00bab6518dc  vmlinux.pvh (= vmlinuz)
    82c94b5037c57c3329e349d468ada2b513b9e2f104654bec6fc4729da9cf78fa  bzImage
    efbf1e37e5fd2e11d90d96b9c042fa700088bb06903bf3643fb064b5b73a0470  vmlinux of the QEMU variant

What kbuild takes from its surroundings, and what `build.sh` sets instead
(always: a `KBUILD_*` variable in the caller's environment is overridden):

| | |
|---|---|
| date in the version string (`/proc/version`, `uname -v`) and time stamps of the three entries of the built-in initramfs | the time of the kernel release, 2026-12-23 09:42:46 UTC. It is the time every file in kernel.org's tarball has, read from the unpacked top-level `Makefile`; a new tarball brings its own |
| build counter (`#N`) | 1 |
| user and host name | `qtb@qtb` |
| build directory | nothing to do: the kernel maps the source path away in `__FILE__`, and there is no debug information |
| what else is installed: Kconfig writes the version of a Rust compiler (and the `CONFIG_RUSTC_HAS_*` symbols that follow from it) and of pahole into the configuration, which is part of the image (`/proc/config.gz`) | names that lead nowhere for `RUSTC`, `BINDGEN` and `PAHOLE`: this kernel is built without them, and the configuration says version 0 |
| build ID | follows from the content |

`repro-check.sh` proves it: two builds from the tarball, in directories of
different name and depth, under different host names, time zones, locales and
umasks, with `-j3` and `-j2`, the second with stray `KBUILD_*` variables and
with stand-ins for `rustc`, `bindgen` and `pahole` on its `PATH`; the
installed kernel, an incremental build in the long-used object directory, is
compared with them. (Contents are compared; the files' modes follow the
umask.) In its first run the installed kernel was still the one from before
this change, and the comparison with it failed as it should. The QEMU
variant goes through the same `build.sh` but was not built twice from
scratch. `check-out.sh` looks at the finished images in a second:
version string and initramfs must carry the tarball's date and nothing else;
the three checks fail on the old kernel.

The compiler is part of the input: another version of gcc or binutils gives
another image (and shows in the version string). The build machine's
packages are not pinned here.

The Rust compiler was found last: this kernel had `7ba9e756...` as its hash
for some hours, until a build in the environment of `sudo`, whose `PATH` did
not lead to the `rustc` of this machine, gave another one. The two
configurations differed in the eight `CONFIG_RUSTC_*` lines and in nothing
else. The machine code is the same, instruction for instruction: the shorter
configuration moved the read-only data behind it, and 13 238 addresses in the
code follow (by 64 bytes, one by 72). `check-out.sh` wants version 0 of both
tools in the configuration.

**Against the binary before the builds became reproducible** (the second
build, both sides). Configuration and sizes are the
same. The text of the version string has another length, which moved 40
read-only symbols by 32 bytes; in the code 57 bytes differ, all of them in
32-bit addresses that grew by 32 (compared on the QEMU variant, which was
kept with its symbols).

## Sizes

| Image | Bytes | |
|---|---|---|
| `vmlinux` (ELF, with symbols) | 18 768 720 | |
| `vmlinux.pvh` (ELF, stripped) | 16 722 664 | **what to give Xen** |
| `bzImage` (LZ4 payload) | 5 264 384 | |

`.text` 7.54 MB, `.rodata` 0.72 MB, `.data` 0.78 MB, `.bss` 2.15 MB. The kernel
reports `7362K kernel code, 763K rwdata, 724K rodata, 1392K init` (production
image on the bench). The array bounds check added 37 376 bytes of `.text`,
which fit into the padding after it: `vmlinux.pvh` kept its size. `CONFIG_TMPFS_XATTR` added 1 344 bytes of `.text`,
4 096 bytes to `vmlinux.pvh` and 4 784 to `vmlinux`; the `bzImage` kept its
size.

## The five findings that matter most

### 1. The PIT loop: 100 000 wasted VM exits in every Linux PVH boot (patched)

Unpatched 6.18.71 as a PVH domU logs `tsc: Fast TSC calibration failed`. Why:
Xen overrides `x86_platform.calibrate_tsc` but not `calibrate_cpu`, so
`native_calibrate_cpu_early()` runs. CPUID leaf 0x16 is not visible (Xen
exposes basic leaves up to 0xd only) and there is no frequency MSR, so it falls
into `quick_pit_calibrate()`. A PVH domU has no PIT; Xen answers every read of
port 0x42 with 0xff, which is exactly what the first `pit_expect_msb(0xff)`
waits for, so that loop runs all 50 000 iterations, two trapped `inb` each. The
result is discarded (`cpu_khz` is then set to `tsc_khz`).

`patches/0001` sets `calibrate_cpu = xen_tsc_khz`, as kvmclock, VMware and
Hyper-V do. One line, same final state.

Measured on the Xen bench, same kernel with and without the patch, interleaved
runs, guest clock at the first instruction of init:

| | HAP, run 1 | HAP, run 2 | shadow (repeated), run 1 | run 2 |
|---|---|---|---|---|
| unpatched | 5.75 s | 5.39 s | 4.37 s | 4.98 s |
| patched | 3.00 s | 2.19 s | 2.21 s | 2.06 s |

`tsc: Detected …` moved from 3.4–3.6 s to 0.001 s; "guest unpaused → first
console output" from 3.7–3.9 s to 0.3–0.5 s (HAP; repeated in shadow mode:
2.88 and 3.18 s against 0.62 and 0.43 s). None of this says what the loop
costs on hardware. The same one-line change is in Edera's kernel tree
(`arch/x86/xen/time.c` of its 6.18-lts branch), and its authors report 48 ms
per boot for the calibration on their machine (`../docs/research.md`,
section 6.4): that published figure is the one to expect, not the bench's
seconds. The Qubes kernel repository (`config-*`, patches) contains nothing
that addresses this, so a stock Qubes PVH qube presumably pays it too
(inferred from the source, not observed).

### 2. Memory: set `maxmem` to 0

What qubesd does with a qube whose `maxmem` is above its `memory` depends on
the kernel directory (qubes-core-admin 4.3.55: `qubes/vm/qubesvm.py`,
`use_memory_hotplug`, and `templates/libvirt/xen.xml`):

* **Memory hotplug**, if the feature `memory-hotplug` is set on the qube or
  its template, or, for a PVH or PV qube with a dom0-provided kernel, if the
  kernel directory contains the file `memory-hotplug-supported`. The domain
  is created with `memory` as its size and `maxmem` as the limit it may be
  grown to later. The stock Qubes kernel packages ship that file
  (`kernel.spec.in` of qubes-linux-kernel), so **this is what stock R4.3
  does**. The guest kernel needs `CONFIG_XEN_BALLOON_MEMORY_HOTPLUG`.
* **Populate-on-demand** otherwise: the domain is created with `maxmem` as
  its size and `memory` as its target, and the guest has to balloon down to
  the target while it boots.
* Neither with `maxmem=0`: the domain has `memory`, fixed.

This kernel has no memory hotplug and its directory has no marker file, so a
qube with `maxmem` above `memory` would get populate-on-demand: the kernel
stops in `balloon_wait_finish()` before init and gives the difference back to
Xen page by page. (And the marker must never be added, nor the feature set:
qubesd would then start the qube small and this kernel could not grow.)

What the ballooning costs was seen only on the bench:

| `memory` / `maxmem` | paging mode | ballooning before init | |
|---|---|---|---|
| 400 / 2000 MiB | shadow | 267 s (init at 270.7 s); 293 s with `xen_scrub_pages=0` | first round, one run each |
| 400 / 800 MiB | shadow | 21.2 s (init at 24.65 s) | repeated, one run |
| 400 / 800 MiB | HAP | 8.7 s (init at 10.86 s) | repeated, one run |
| 400 / 2000 MiB | HAP | no result: the bench triple-faulted in both attempts | repeated |

With fixed memory the same kernel reaches init after about 2 s in either
mode. **Only the direction of this is a finding**: populate-on-demand delays
init, fixed memory does not. The size of the delay on hardware is unknown.
Three of the four rows are from shadow paging, which a Qubes PVH qube never
runs under; the bench inflates page-table work far more than anything else;
and the cost was not even proportional to `maxmem − memory` (shadow: 21 s for
400 MiB, 267 s for 1600 MiB).

So: `qvm-prefs <qube> maxmem 0` (fixed memory, no populate-on-demand, no
initial ballooning), which is what `DESIGN.md` prescribes. The balloon driver
stays built in only as a safety net: without it a populate-on-demand guest
would see `maxmem` and be killed by Xen when it touches more than `memory`.
The other way out, building memory hotplug into the kernel and shipping the
marker file, would keep dynamic memory; it was not examined.

Fixed memory has a price of its own, a small one: in QEMU's
instruction-counting mode the kernel executes about 20 ms worth of guest
instructions more per additional GiB (156 ms at 512 MiB, 186 ms at 2 GiB,
244 ms at 4 GiB). On the Xen bench 2000 MiB against 400 MiB was within the
noise once both were run in one mode (shadow, repeated: 1.88 s against
1.74–1.81 s). Give the qube what the browser needs, not more.

### 3. `xen_privcmd.unrestricted` is mandatory

`drivers/xen/privcmd.c` in 6.18.71 answers hypercalls from an unprivileged
domU with `EPERM` unless the kernel was booted with `xen_privcmd.unrestricted`.
Qubes' libvchan needs `xc_evtchn_status()`. With the parameter the test init's
`xen_version` hypercall returns "Xen 4.17" and the qrexec selftest passes. The
parameter is ignored under kernel lockdown, so the lockdown LSM is not built.

### 4. KASLR does nothing under Xen direct kernel boot

`CONFIG_RANDOMIZE_BASE`/`RANDOMIZE_MEMORY` are on, but the randomisation is
done by the bzImage decompressor, and Xen never runs it: libxenguest unpacks a
bzImage itself and enters the ELF at the PVH entry point. Checked with
`initcall_debug` (the kernel has no kallsyms, so addresses print raw):

| Boot | address of the last initcall | |
|---|---|---|
| QEMU, PVH ELF | `0xffffffff81cd91c0` | = `System.map` |
| QEMU, bzImage, two boots | `0xffffffffac0d91c0`, `0xffffffffbaad91c0` | randomised |
| Xen bench, bzImage via `xl` | `0xffffffff81cd31c0` | = `System.map` |

This is not specific to this kernel: any kernel that dom0 hands to Xen directly
(the normal Qubes setup) is in the same position. Only a boot through a
bootloader that runs the decompressor (pvgrub2) gets KASLR. The options stay on
so that such a boot is randomised.

### 5. Things the kernel waits for that are not the kernel

* `boot_wait_for_devices()` (late initcall) blocks until **every** Xen frontend
  that has a built-in driver is connected: up to 30 s for every device, then
  until second 270 for block and network.
  For disks that is wanted (it is why `rootwait` is unnecessary). For the
  network it means: with netfront built in, the kernel does not start init
  until the netvm's backend has connected the vif, and that depends on the
  netvm's hotplug script. A stock Qubes VM loads netfront as a module later
  and never waits here. **Not measured**: the tests here have no netback, and
  the one bench test that has (`../guest/init/tests/run-xen.sh tcp`) shows
  that the kernel boots with a vif, not what the wait costs behind a real
  netvm. If it turns out to cost time on a real system: start the qube
  without a netvm and attach it after boot, which is a hot-plug and does not
  block. In the design's default network modes the qube has no netvm at all.
* `qvm-shutdown` writes `control/shutdown` to xenstore; the kernel answers by
  running `/sbin/poweroff` and does nothing else if that fails. The image
  **must** ship an executable `/sbin/poweroff`. It is the only program this
  kernel can ever start by itself (`CONFIG_STATIC_USERMODEHELPER_PATH`).

## Overlays: a tmpfs upper layer needs `CONFIG_TMPFS_XATTR`

The launcher makes two directories of the read-only image writable by
mounting an overlay over each, with the upper layer on a tmpfs (`DESIGN.md`
section 5). overlayfs records what happened to a directory of the lower layer
in `trusted.overlay.*` extended attributes of the upper layer: "opaque" for a
directory that was removed and created again, "redirect" for one that was
renamed, "metacopy" for a file of which only the metadata was copied up.
A tmpfs stores extended attributes only with `CONFIG_TMPFS_XATTR`. The first
build of this kernel did not have it. overlayfs then still mounts, logs
`overlayfs: failed to set xattr on upper` once, and:

* `rmdir` of an image directory after its content was removed fails with
  `EIO`, and so does `mkdir` over a name that was removed (so `rm -r` of a
  directory that came with the image fails, and so does replacing one);
* `redirect_dir=on` and `metacopy=on` are accepted by `mount(2)` and then
  dropped, each with one line in the kernel log
  (`falling back to redirect_dir=nofollow`, `falling back to metacopy=off`).

`CONFIG_TMPFS_XATTR=y` (in `storage-fs.config`) is the whole fix. The two
mount options need nothing else: `CONFIG_OVERLAY_FS_REDIRECT_DIR` and
`CONFIG_OVERLAY_FS_METACOPY` only change the defaults for mounts that do not
say, and stay off. The option adds 1 344 bytes of kernel text, and it also
gives every tmpfs `user.*` attributes, so the browser's user can now set
them on its own files in `/tmp`, `/dev/shm` and the overlays.

`qtb.ovl` on the test init's command line checks this (82 checks). It mounts
an erofs image (made by `test-init/mk-ovl-seed.sh`; under plain QEMU copied
into a RAM disk, on Xen the root file system on `xvda` itself), then mounts
an overlay with a fresh tmpfs upper layer over a directory of it, four times:

| Mount options asked for | In effect (`/proc/self/mountinfo`) | `rename(2)` of an image directory |
|---|---|---|
| none | `uuid=on` | `EXDEV`, as documented for overlayfs without redirect; copying and removing instead works |
| `redirect_dir=on` | `redirect_dir=on,uuid=on` | works; the upper directory carries `trusted.overlay.redirect` |
| `metacopy=on` | `redirect_dir=on,uuid=on,metacopy=on` (overlayfs turns redirect on with it) | works |
| `redirect_dir=on,metacopy=on` | the same | works |

In each of the four: unlink and rename of an image file, `rmdir` + `mkdir` of
an empty image directory, `rmdir` + `mkdir` of one that was emptied first (the
new directory must be empty), `chmod` of a 64 KiB image file (with metacopy:
the upper file has the attribute and 0 blocks; without: 128 blocks), a
one-byte write to it, a new file. At the end: overlayfs logged no line about
extended attributes.

| Kernel | Where | Result |
|---|---|---|
| current, QEMU variant | plain QEMU/TCG, 2 CPUs, 1 GiB, erofs in a RAM disk | 82 ok / 0 fail |
| current, production | Xen bench (shadow), 2 vCPUs, 400 MiB, erofs root on `xvda`, production command line | 82 ok / 0 fail |
| the same QEMU variant built without the option (`experiments/no-tmpfs-xattr.config`) | plain QEMU/TCG | 58 ok / **31 fail** |
| previous production build (no `TMPFS_XATTR`) | Xen bench (shadow) | 58 ok / **31 fail** |

The 31 failures are the same in both places: no `trusted.*` attributes on
tmpfs (`EOPNOTSUPP`); in each of the four mounts `mkdir` of the directory
just removed and `rmdir` of the emptied directory fail with `EIO`, and what
follows from them; `redirect_dir=on` and `metacopy=on` are not in effect; and
four overlayfs lines about extended attributes are in the kernel log.

`../guest/init` asks for `redirect_dir=on,metacopy=on` when the tmpfs takes
the attributes (see its sources for the state of that; it is not tested
here). What these options mean for security: overlayfs follows redirect and
metacopy marks found in the upper layer. Here the upper layer is a tmpfs
created at this boot, and `trusted.*` attributes can be written only with
`CAP_SYS_ADMIN` in the initial user namespace, which the browser's user does
not have.

## What a PVH domU really needs

| | Needed? | Why |
|---|---|---|
| ACPI | yes | Kconfig: `XEN_PVH` depends on it. Runtime: the MADT is the only CPU enumeration; `acpi=off` would leave one CPU. |
| PCI | **no** | Only `XEN_PVHVM_GUEST` (the HVM platform-PCI device) and `XEN_DOM0` need it. Booted without it on Xen 4.17. |
| x2APIC | no (kept on) | Not a dependency. With it the APIC is reached by MSR instead of MMIO. |
| IO-APIC, PIT, RTC, i8042, VGA | no | Not present in a PVH domU (`ACPI: No IOAPIC entries present`). Timer = Xen vcpuop timer, clock = pvclock/TSC, interrupts = event channels through the HVM callback vector. |
| MTRR / PAT | no (off) | No device memory to map. Reasoned from Xen's EPT handling; boots fine on the bench in both of its modes (shadow paging, and nested paging emulated as AMD NPT), neither of which is EPT. |

### ACPI without PCI

Without `CONFIG_PCI`, ACPICA cannot install its default PCI_Config region
handler and gives up before it reads the DSDT. Every boot logs

```
ACPI Error: AE_BAD_PARAMETER, During Region initialization (20250807/tbxfload-52)
ACPI: Unable to load the System Description Tables
ACPI Error: Could not remove SCI handler (20250807/evmisc-251)
```

The static tables are parsed before that, so CPUs and LAPICs are fine. What is
lost is the AML interpreter: no `_S5`, no ACPI power button, no ACPI vCPU
hotplug. None of it is needed:

* Power-off: the kernel prints `reboot: Power off not available: System halted
  instead` and halts; Xen turns "all vCPUs halted with interrupts off" into
  `SHUTDOWN_poweroff` (`xen/arch/x86/hvm/hvm.c`). On the bench xl reports
  `Domain 1 has shut down, reason code 0` and destroys the domain, 0.9–1.7 s
  after `xl shutdown`.
* Shutdown requests come through xenstore, not the power button.

This relies on an error path, which is not elegant. `experiments/pci.config`
builds the same kernel with PCI for comparison; that variant was not built or
measured. `acpi_init` itself took 44 ms of a 2.08 s boot on the bench (HAP)
and 47 ms of a 2.30 s boot in shadow mode (repeated).

## Configuration, by concern

| Concern | Choice | Fragment |
|---|---|---|
| CPU | 64-bit, SMP, `NR_CPUS=16`, Intel+AMD only, `PREEMPT_VOLUNTARY`, `NO_HZ_IDLE`, hrtimers, `HZ=250` | `00-base` |
| Xen guest | PVH only (no PV), PV spinlocks, x2APIC | `xen-pvh` |
| Console | `hvc_xen` (primary console only) | `xen-pvh` |
| Xen userspace API | evtchn, gntdev, gntalloc, privcmd, xenbus device, xenfs + `/proc/xen` compat, `/sys/hypervisor` | `xen-pvh` |
| Balloon | built in, scrub-on-free default on, no memory hotplug | `xen-pvh` |
| Storage | blkfront; no partition parsers, no IO scheduler, no swap, no SCSI/ATA/MD | `storage-fs` |
| File systems | erofs (+LZ4, zstd), squashfs (+LZ4, zstd), ext4, overlayfs, tmpfs with extended attributes (for overlay upper layers, see "Overlays"), devtmpfs (auto-mount), proc, sysfs, devpts | `storage-fs` |
| initramfs | supported but no decompressors (a cpio must be uncompressed); production has none | `storage-fs` |
| Network | netfront, IPv4, unix sockets; no IPv6, no packet sockets, no netfilter | `net` |
| TTY | pty, devpts, VT with dummy console (kept as a precaution, see "Virtual terminals"), no keyboard/mouse drivers | `tty-input` |
| Firefox | seccomp filter, user/pid/net/ipc namespaces, SysV IPC, memfd, BPF JIT; no AIO, io_uring, cgroups, userfaultfd, bpf() | `firefox-sandbox` |
| Hardening | see next section | `hardening` |
| Off | debugfs, tracing, kallsyms, kprobes, MCE, cpufreq/idle, PM, PCI, USB, DRM, sound, THP, NUMA, EFI, DMI | `debug-off` |

What Firefox's sandbox actually probes (`security/sandbox/linux` in the Tor
Browser tree): `PR_SET_SECCOMP` with a filter and `SECCOMP_FILTER_FLAG_TSYNC`;
the existence of `/proc/self/ns/{user,pid,net,ipc}`; an unprivileged
`clone(CLONE_NEWUSER)` followed by writing `uid_map`/`gid_map`/`setgroups`;
`unshare(CLONE_NEWPID)`; a `CLONE_FS` helper that chroots. It does not use
Landlock, mount namespaces, AIO or io_uring, and takes shared memory from
`memfd_create` (with `shm_open` as fallback). `IPC_NS` forces `SYSVIPC`.

Against the Qubes config (`config-base` + `config-qubes` of
qubes-linux-kernel): the Xen options agree except where stated. Deliberate
differences: no PCI, no modules (Qubes builds the Xen frontends and device
nodes as modules), no `XEN_PV`, `HZ` 250 instead of 1000, no IPv6, cgroups,
THP or swap.

**Weaker than the Qubes kernel**, plainly:

| Qubes has | here | What that means |
|---|---|---|
| Mandatory access control: AppArmor and SELinux (built in; the template's kernel options turn one on), Landlock, the lockdown LSM | none of them; Yama is the only LSM | Nothing above file permissions, user ids and the browser's own seccomp and namespace sandbox confines a process. A program that asks for Landlock gets no sandbox from it (Tor Browser does not ask). |
| `INIT_ON_FREE_DEFAULT_ON` | off; `init_on_free=1` on the command line turns it on | A freed page keeps its content until it is allocated again (then it is zeroed, `INIT_ON_ALLOC`), so secrets stay in memory for longer. Left off for the start time, see "Hardening". |
| KFENCE, sampling every 100 ms | not built | Qubes' kernel notices a small share of heap overflows and uses after free and logs them; this one does not. |
| `X86_USER_SHADOW_STACK` | not built | Hardware shadow stacks for programs that ask for them, on a CPU and under a Xen that offer them. Whether the Xen of R4.3 offers them to a guest was not looked up; nothing in the image asks. |
| `UBSAN_SHIFT` without trap | not built | A log line for an undefined shift. |
| The latent entropy plugin | not built | A little extra seed at boot. RDRAND and the time base seed the generator here. |

**Stronger:**

| Here | Qubes |
|---|---|
| `UBSAN_BOUNDS` with `UBSAN_TRAP`: a bad array index ends the qube | the same check without the trap: a log line, and the access goes ahead |
| no loadable modules at all | modules, signed by the build but not required to be |
| no `bpf()`, io_uring, userfaultfd, netfilter, kprobes, ftrace, debugfs, kallsyms, `/dev/mem`, `modify_ldt`, `iopl`, IA32 emulation | all built in or available as modules |
| `STATIC_USERMODEHELPER`: the kernel can start one program, `/sbin/poweroff` | any |
| `RANDOM_KMALLOC_CACHES` | not in the config |

Everything else in "Hardening" that is on here is on there too.

## Virtual terminals: kept as a precaution

`CONFIG_VT` is on, with the dummy console: no framebuffer, no VGA text
console, no kernel messages on it. It is **not known to be needed**. Xorg's
xfree86 server opens `/dev/tty0` and a `/dev/ttyN` only when a video driver
wants the console (and then fails with `xf86OpenConsole: Cannot open virtual
console` if there is none). The Qubes dummy video driver says it does not:
its driver function answers `GET_REQUIRED_HW_INTERFACES` with
`HW_SKIP_CONSOLE` (qubes-gui-agent-linux,
`xf86-video-dummy/src/dummy_driver.c`), and xorg-server opens the console
only `if (!(flags & HW_SKIP_CONSOLE) && …)` (`hw/xfree86/common/xf86Init.c`).
So the X server of this design should start without any VT.

That is read from the sources, not tried: `experiments/no-vt.config` builds
the kernel without VT (37 KB smaller) and that kernel boots, but Xorg was
never run on it; all GUI tests of the other components ran on the kernel
with VT. Until one of them has run without, VT stays: it is the
configuration under which Xorg is known to start on the bench.

What it costs, on the bench (first build):

| | with VT | without VT | |
|---|---|---|---|
| `chr_dev_init`, `initcall_debug` boot | 69.7 ms | 22.3 ms | shadow, repeated, one run each. VT adds 63 tty devices and the vcs devices, each a devtmpfs round trip to another thread. |
| init starts at, plain boots, interleaved | 1.66, 1.82, 1.79 s | 2.04, 1.71, 1.77 s | shadow, first round |

So the initcall is shorter without VT, by about 50 ms of emulated time, and
whole boots show no difference beyond the bench's noise. (An earlier version
of this file gave 283 ms against 37 ms for the initcall. The 283 ms were
from a HAP run and the 37 ms from a shadow run; that pair says nothing.)

## Hardening: what stays on, and what it costs at boot

Boot cost = change of "time until the kernel execs init" under QEMU `-icount`
(1 guest instruction = 1 ns), 2 CPUs, 1 GiB, QEMU-only timer calibration
subtracted. The same kernel does not give the same value every time: the
baseline was 168.5 and 164.6 ms in the first round, 168.6, 160.5 and
164.7 ms when repeated, and in eleven runs on three kernels for "the second
build against the first" every value was either 164.6–165.2 or
168.6–169.5 ms (two groups, about one 4 ms timer tick apart). So a single
run of a variant against a single baseline run shows nothing below about 8 ms.

| Option | State | Boot cost | Notes |
|---|---|---|---|
| KASLR (`RANDOMIZE_BASE`, `RANDOMIZE_MEMORY`) | on | none | inert under Xen direct boot, see above |
| Stack protector (strong), `VMAP_STACK`, kstack offset randomisation | on | not separable | runtime cost only |
| Strict kernel RWX | on | not separable | not optional on x86-64 |
| CPU mitigations (all `MITIGATION_*`) | on | **`mitigations=off` changes nothing (168.5 ms)** | the cost is build-time: 25 118 return sites and 3 199 retpoline sites are rewritten at every boot regardless. That window (FPU init → "Freeing SMP alternatives memory") is 52 ms of the 166 ms, the largest single block. A kernel built without the mitigations was not built or measured. |
| Hardened usercopy | on | none (169.2 ms with it off) | runtime cost on copy_to/from_user |
| `INIT_ON_ALLOC_DEFAULT_ON` | on | about 10 ms (155.8 ms with `init_on_alloc=0`; repeated: 155.8 and 151.8 ms) | |
| `INIT_ON_FREE_DEFAULT_ON` | **off** (Qubes: on) | +186 ms at 1 GiB, +727 ms at 4 GiB when on | zeroes all RAM during boot. Xen hands memory over already scrubbed; pages given back through the balloon are scrubbed separately. Enable with `init_on_free=1` if freed-memory hygiene inside the VM matters more than start time. |
| `RANDOM_KMALLOC_CACHES`, `SLAB_BUCKETS`, no slab merging | on | part of `slab_late_init`, 11.7 ms | 16 copies of every kmalloc cache, each registered in sysfs. Not built without them, so the share is not known. |
| Freelist randomisation/hardening, `LIST_HARDENED`, `FORTIFY_SOURCE`, zero-init stack | on | not separable | |
| `page_alloc.shuffle=1` | on (command line) | none (164.8 ms with `page_alloc.shuffle=0`) | |
| Array bounds check (`UBSAN_BOUNDS`) that stops the kernel (`UBSAN_TRAP`) | on | 0.7 ms (170.1 against 169.4 ms; see "The current build against the second") | An out-of-bounds index into an array of known size ends the qube (`ud2`, then panic on oops) instead of going on. Of the other UBSAN checks none is built: they report bugs, they do not stop attacks. Tried once, plain QEMU, with a throw-away build of the QEMU variant that reads an array of four at an index from the command line: index 2 is read, index 1000 gives `Oops: invalid opcode` and `Kernel panic - not syncing: Fatal exception`, and nothing is read. |
| IBT (`X86_KERNEL_IBT`) | on | none | Xen does not offer CET to guests, so it is inactive |
| No modules, static usermode helper, no kexec/coredump/devmem/kallsyms/debugfs, no IA32/x32/vsyscall/modify_ldt/iopl, Yama, dmesg_restrict, panic on oops | on | negative (less to initialise) | |

Runtime costs of these options were not measured.

The table is from the first round (first build), but for the row on
`UBSAN_BOUNDS`. `experiments.sh` was run
again on the second build, one run per row; in brackets the first-round
value: baseline 170.3 and 169.2 ms (168.5, 164.6); `init_on_free=1` 349.2
(352.6); `init_on_alloc=0` 156.3 (155.8); `mitigations=off` 169.3 (168.5);
`hardened_usercopy=off` 170.0 (169.2); `page_alloc.shuffle=0` 169.4 (164.8);
512 MiB 160.7 (156.0); 2 GiB 186.6 (186.1); 4 GiB 244.9 (244.1); 4 GiB with
`init_on_free=1` 968.3 (971.2); 1 CPU 132.1 (135.4); 4 CPUs 218.4 (217.8).
No row of the table reads differently with these. (Another run on the
second build, stopped after 9 of its 16 rows because the bench was busy,
gave baseline 165.2 and 169.4 ms, `mitigations=off` 165.2, `init_on_alloc=0`
156.3, 512 MiB 156.7: the lower of the two groups again.)

## Compression

Xen's domain builder (libxenguest 4.17–4.19) loads, on x86: a plain ELF with
the PVH note; the same gzip-compressed as a whole; or a bzImage whose payload
is gzip, LZ4 (always built in), xz/LZMA, zstd, bzip2 or LZO (the last four only
if Xen was built against the libraries; Qubes' Xen 4.19 builds with xz, zstd
and bzip2, Ubuntu's 4.17 has neither bzip2 nor LZO). In every case the
decompression happens in dom0, before the domain exists.

| Format | Size | Decompression (host tool, best of 3, this container) |
|---|---|---|
| `vmlinux.pvh` uncompressed | 16.72 MB | none |
| bzImage LZ4 | 5.24 MB | 14 ms |
| bzImage zstd -22 (estimated from payload) | ~3.57 MB | 37 ms |
| bzImage gzip -9 (estimated) | ~4.06 MB | 104 ms |
| bzImage xz (estimated) | ~3.06 MB | 233 ms |
| `vmlinux.pvh.gz` | 3.93 MB | 90 ms |

**Decision: ship the uncompressed stripped ELF** as `vmlinuz`. Nothing is
gained in the guest by compressing (Xen direct boot never runs the guest-side
decompressor), and dom0 saves the decompression. The price is 11 MB more to
read; after the first start that comes from dom0's page cache. On the bench,
`xl create` (issued → domain built, paused) took 0.90 s and 0.91 s with the
ELF and 1.05 s and 1.47 s with the LZ4 bzImage (HAP, interleaved); repeated in
shadow mode: 1.80, 1.44 and 1.14 s against 2.12, 2.29 and 1.69 s. If the
image must be small, LZ4 is the only compressed format worth using here.
`build.sh` produces both. (The table was made with the first build, whose
`vmlinux.pvh` is 4 096 bytes smaller.)

## Where the boot time goes

### QEMU, deterministic (`-icount`), 2 CPUs, 1 GiB

Time to `Run /init`: 612 ms raw, of which 444 ms are QEMU-only (LAPIC timer
calibration 432 ms, IO-APIC timer check 12 ms; a PVH domU has neither). The
rest, **about 166 ms = 166 million guest instructions**, splits into: early
setup 20 ms, memory init 13 ms, alternatives/retpoline patching 52 ms, second
CPU 24 ms, initcalls and everything after them 52 ms, smaller gaps 8 ms. In
the `initcall_debug` run the largest initcalls are `acpi_init` 16 ms,
`slab_late_init` 11.7 ms, `genhd_device_init` 6 ms, `chr_dev_init` 4.5 ms,
`param_sysfs_builtin_init` 3.2 ms, `inet_init` 3.2 ms; the first and third are
waits quantised to the 4 ms tick, an artefact of this mode (they are small on
Xen, below).

Scaling: 135 ms with 1 CPU, 218 ms with 4 (about 26–31 ms per extra CPU);
156 ms at 512 MiB, 186 ms at 2 GiB, 244 ms at 4 GiB (221 ms with
`swiotlb=noforce`, which also saves a 64 MiB buffer).

The first wall-clock boot of the first config (TCG, loaded host, not
deterministic) reached init at 1.36 s; that number contains the QEMU-only
calibration and is not comparable with the others.

### Xen bench, patched kernel, 2 vCPUs, 400 MiB, with `initcall_debug`

Second build, shadow mode, one run (`./xen-test/run-xen.sh initcall`):
`Run /init` at 2.13 s. The first initcall starts at 0.44 s; bringing up the
second vCPU takes 0.20 s (inflated on this bench because its CPU has no
constant TSC and Linux then calibrates the delay loop per CPU). 274
initcalls, 0.96 s together:

| initcall | ms | what it is |
|---|---|---|
| `boot_wait_for_devices` | 214 | waiting for dom0's blkback to connect the disk |
| `xenbus_probe_initcall` | 78 | xenstore round trips |
| `chr_dev_init` | 66 | `/dev/null` etc. plus the VT layer (see "Virtual terminals") |
| `acpi_init` | 52 | the failing path described above |
| `sched_clock_init_late` | 48 | not looked into |
| `slab_late_init` | 42 | sysfs entries for all slab caches |
| `xlblk_init` | 38 | blkfront |
| `setup_vcpu_hotplug_event` | 35 | one xenstore watch |
| `xen_pvh_gnttab_setup` | 31 | not looked into |
| `erofs_module_init` | 30 | not looked into |
| `xen_hvc_init` | 26 | the console |
| `inet_init` | 24 | IPv4 |
| `param_sysfs_builtin_init` | 24 | `/sys/module/*/parameters` |

One run is one run. The same boot of the first build gave, in HAP mode
(first round): `Run /init` at 2.08 s, `chr_dev_init` 283 ms,
`boot_wait_for_devices` 214 ms, `xenbus_probe_initcall` 132 ms; and in shadow
mode (repeated): 2.30 s, 70 ms, 208 ms, 248 ms. Only the wait for the disk is
the same in all three. The others go through xenstore or another thread and
so, presumably, depend on what dom0's single vCPU happens to be doing.

Other bench results, all with the first build. Single runs unless more
values are given; the run-to-run spread on this bench is ±15 % and more, so a
single value says little:

| Variant | mode | init starts at (guest clock) |
|---|---|---|
| with `quiet` | shadow, repeated, interleaved with the next row | 1.75, 1.74, 1.81 s |
| without `quiet` | shadow, repeated | 1.63, 2.11 s |
| `root=/dev/xvda` erofs, no initramfs | HAP | 1.94 s |
| 2 vCPUs | HAP, interleaved with the next row | 2.05, 1.78 s; 2.14 s with `noreplace-smp` |
| `maxcpus=1` | HAP | 1.31, 1.19 s; 1.17, 1.08 s with `noreplace-smp`. But onlining CPU 1 afterwards took 2.1–4.8 s |
| bench's own general-purpose kernel (856 `=y`, unpatched), Qubes userland | HAP | `guest-init` mark at 5.41 s, qrexec connected 7.35 s after unpause |
| this kernel, same userland | HAP | `guest-init` mark at 2.58 s, qrexec connected 4.50 s after unpause |
| the same pair | shadow, repeated, two runs each | `guest-init` 8.69, 10.23 s against 2.66, 3.07 s; qrexec 11.01, 12.63 s against 4.71, 5.38 s |

`quiet` makes no measurable difference on the bench. (An earlier version of
this file gave 1.48–1.69 s with it and 2.42 s without; the first three were
HAP runs, the last a shadow run.) It stays on the command line because it
costs nothing and keeps dom0's console log short; see `cmdline.txt`.

### The current build against the second: the array bounds check

`CONFIG_UBSAN_BOUNDS` with `CONFIG_UBSAN_TRAP` is the only difference
(compared: the two `.config` files). It adds a compare and a branch at each
array access whose index the compiler cannot prove, and one two-byte `ud2`
each to jump to: 7 830 of them in the image instead of 5 579, 37 376 bytes of
`.text` in all.

**QEMU `-icount`, guest instructions until init** (2 CPUs, 1 GiB, QEMU-only
calibration subtracted, interleaved; the QEMU variant of each build): second
build 169.32 and 169.46 ms, current build 170.11 and 170.04 ms. That is 0.7 ms,
or 0.4 % more instructions, and with a spread of 0.1 ms between runs a real
difference, but not one that matters.

**Xen bench, time to init** (`ab-boot.sh`, shadow mode, five interleaved
pairs; the host was busy, load average 3.7 to 8.2, and the values spread
accordingly):

| | second build | current build |
|---|---|---|
| guest clock at the first instruction of init | 3.15, 1.57, 4.15, 5.25, 4.04 s | 2.72, 2.44, 3.45, 3.63, 3.68 s |
| median | 4.04 s | 3.45 s |

The current build was the faster one in 4 of the 5 pairs, which can only be
noise. No cost shows here, and a small one could not; the instruction count
above is the evidence. What the check costs while the browser runs was not
measured.

### `CONFIG_TMPFS_XATTR`: the second build against the first

The two production builds differ in `CONFIG_TMPFS_XATTR` only.

**Xen bench, time to init.** `./xen-test/ab-boot.sh`: the two kernels booted
alternately through `run-xen.sh ovl` (shadow mode, 2 vCPUs, 400 MiB,
uncompressed erofs root on `xvda`, no initramfs, the production command
line). Two series of five pairs, the second with the order within a pair
reversed. The host was busy with other work the whole time (load average
3.6–4.7 on 4 cores during the first series, 2.2–3.8 during the second).

| | first build | second build |
|---|---|---|
| guest clock at the first instruction of init, series 1 | 2.29, 3.23, 2.53, 2.54, 2.79 s | 2.50, 2.83, 3.26, 2.50, 3.06 s |
| the same, series 2 | 2.75, 2.06, 2.39, 1.91, 2.16 s | 2.22, 2.01, 2.35, 2.20, 2.25 s |
| median of the ten | 2.46 s | 2.42 s |
| dom0's clock from unpause to init's first line, median of the ten | 2.98 s | 2.95 s |

The second build was the faster one in 5 of the 10 pairs. (One more pair,
later, with the host at a load of 1.9: 1.92 s against 1.93 s.) **No difference
can be seen**; what can be said is only that there is none of the size of the
spread (each kernel's ten values span about 1.3 s). One series alone would
have misled: its medians were 2.54 against 2.83 s in the first, 2.16 against
2.22 s in the second.

**QEMU `-icount`, guest instructions until init** (2 CPUs, 1 GiB, QEMU-only
calibration subtracted, three runs each, interleaved; the QEMU variant of
each build, all with the same initramfs):

| QEMU-variant kernel | runs, ms |
|---|---|
| first build (no RAM disk, no `TMPFS_XATTR`) | 168.94, 164.87, 168.99 |
| sources of the second build without `TMPFS_XATTR` (`experiments/no-tmpfs-xattr.config`; has the RAM disk) | 165.24, 169.46, 169.40 |
| second build | 169.25, 169.21, 169.34 |

Every value falls into one of two groups 4 ms apart, whatever the kernel.
Within a group the three kernels are within 0.6 ms of each other, and the
kernel with the option is not the slowest. So the option costs nothing that
this method can show, and neither does the test-only RAM disk. (The
initramfs grew from 72 to 170 KB with the overlay probe's image; the first
kernel with the old one: 164.57 and 168.62 ms.)

## Known limits

* No hardware numbers. Every statement about real time is an inference.
* Not run under Qubes: `mk-qubes-kernel-dir.sh` follows what `qubesd` reads
  (`vmlinuz`, optional `initramfs`/`modules.img`, `default-kernelopts-*.txt`)
  but was never tried in a dom0.
* The tests in this directory start neither Xorg, the GUI agent nor a
  browser. That Xorg should not need a VT is read from its sources and the
  Qubes driver's, not tried; the Firefox list comes from reading its sandbox
  sources and probing the same syscalls.
* netfront is not exercised by the tests here; the wait behind a real netvm
  described above was not measured anywhere.
* The overlay probe covers what overlayfs does with a tmpfs upper layer over
  erofs. It does not run a browser, and it says nothing about memory use of
  the upper layers.
* Dynamic memory (maxmem above memory) was only looked at for its boot cost
  on the bench; with memory hotplug it was not examined at all.
* Of the timing experiments only the `-icount` matrix (`experiments.sh`), one
  `initcall_debug` boot on the bench and the comparison in "the second build
  against the first" were repeated on the second build; on the current one
  only the comparison in "the current build against the second".
* The bench CPU (`qemu64`) has no RDRAND: there `getrandom(GRND_NONBLOCK)`
  fails at init time (the one failing probe, 77 of 78 pass). With `-cpu max`
  under QEMU the CRNG is ready at 0.025 s. Real Qubes hardware has RDRAND.
* `HZ=250` versus 1000, THP off, `PREEMPT_VOLUNTARY`: chosen by reasoning, not
  by measuring the browser.
* The patch is local; it has not been sent upstream or reviewed by anyone.
