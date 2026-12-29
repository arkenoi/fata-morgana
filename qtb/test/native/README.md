# test/native: the guest's userland, timed natively from the real image

One start of the finished root image, from its `/sbin/init` to a painted browser and on to a loaded page,
on the kernel of the build machine: no Xen, no emulation. It is the closest number to a real guest that a
machine without KVM and Xen can give, and it is **not** a boot time: see
[What is not in these numbers](#what-is-not-in-these-numbers).

    sudo ./run.sh                 # build, all series, tables; about an hour
    sudo ./run.sh --quick         # one run per variant
    sudo ./run.sh hit memory      # only these series (disk start rule hit memory audio restart end)
    sudo ./tests.sh               # tests, of the images too (49 checks, half a minute)

`tests.sh` is the suite `native` of `test/run-all.sh`; the series are not part of that. See [Tests](#tests).

`QTB_BUILD` and `QTB_REFS` as everywhere (DESIGN.md section 11). `run.sh` works on copies of
the images, `$QTB_BUILD/native/img`, and makes them again when `$QTB_BUILD/out` has other images (or with
`QTB_FRESH=1`); the results of the old ones then move to `results-<hash>`. The SHA-256 of the copies is recorded and
checked again after the runs. Results: `$QTB_BUILD/native/results/results.json`, `results.md`, one JSON file
per run, and the logs and first pictures of each variant under `<series>/logs/`.

Needs root, a kernel with erofs, overlayfs and seccomp user notification, cgroup version 2 mounted (at
`QTB_CGROUP2`, default `/sys/fs/cgroup/unified`; no controller needed), `gcc`, `libx11-dev`, `xdotool`,
Python 3 (standard library only).

## How a run works

`nsrun` creates PID, mount, network, IPC and UTS namespaces, mounts the image (erofs, read-only, from a
loop device), enters it with `pivot_root()` and executes the image's `/sbin/init`. From there on everything
is the image's own: the real `qtb-init` as PID 1 with its tmpfs and overlay mounts, the real Xorg with the
Qubes dummy driver under `qubes-run-xorg`, the real `qubes-gui`, `qtb-session`, `qtb-socks` and Tor
Browser with its content sandbox. The guest runs on CPUs 2 and 3; the harness, and what stands for other
qubes (the SOCKS stub, `torvm/qtb-muxd`), on 0 and 1. Times are the guest's own milestone lines.

Files of the image that are covered by a bind mount, all of them:

| path in the image | replaced by | because |
|---|---|---|
| `/usr/lib/qubes/qrexec-agent` | `standin.c`: waits for ever | needs vchan and dom0 |
| `/usr/bin/qubesdb-daemon` | `standin.c`: returns at once | needs vchan and dom0 |
| `/usr/bin/qubesdb-cmd` (`-multiread`, `-read`, `-rm`) | `standin.c`: a text file | needs the daemon |
| `/usr/bin/qrexec-client-vm` | `guest/socks/tests/fake-qrexec-client-vm.c`: a unix socket to `torvm/qtb-muxd` before the canned SOCKS stub | needs vchan |
| `/usr/lib/x86_64-linux-gnu/libvchan-xen.so.1` | `fake-vchan.c`: a unix socket | event channels, grants |
| `/usr/lib/x86_64-linux-gnu/libxengnttab.so.1.2` | `guest/agents/tests/fake-gnttab.c`: anonymous shared memory | grants |
| `/etc/qtb/prefetch.list` | an empty file, only in the "no-warmer" variants | |
| `.../Browser/defaults/pref/channel-prefs.js` | the same line plus one preference, only in "as if CPU x1.5/x2" and "1 in advance" | |

The GUI agent is therefore the real one, talking over a socket instead of a vchan; the other end is
`guid_stub.py`, which speaks the 4.3 daemon's protocol 1.8, shows nothing, and asks for a window to be closed as
the daemon does when its user closes it. Further differences to a guest:

* `/dev` is a small tmpfs (the nodes in `/dev/xen` are plain files), `/dev/console` a FIFO.
* `sysinfo()` is answered with 2000 MiB and no swap (`nsrun --ram-mib`), and
  `/sys/devices/system/cpu/{online,possible,present}` say 0-1. Nothing is limited to 2000 MiB;
  `/proc/meminfo` still shows the machine's memory.
* The seven hardening sysctls `qtb-init` sets "do not exist": they are not namespaced, and it would set this
  machine's. `nsrun` puts the filter of `guest/init/tests/nosysctl.h` on the guest, which answers the `open()`
  with ENOENT; `qtb-init` mentions that only in debug mode. `guest.py` compares this machine's values before and
  after every run, puts back what has changed and fails the run.
* CAP_SYS_TIME is taken away, or `qtb-init` would shift this machine's clock (it logs
  `clock-offset-skipped`). On this machine the hard limit of open files is 20000, so it also logs
  `nofile-limit-failed`; `nsrun` sets the soft limit to the 1024 `qtb-init` wants.
* The random seed from the fake qubesdb is real randomness: it is credited to this machine's kernel.

"Cold" means that the image file was evicted from the page cache (`posix_fadvise`) and mounted afresh;
"warm" that it was read completely before. Both go through the loop device, so a warm run still copies.

The screen is 1920x1080. `QTB_NATIVE_SCREEN=1366x768` gives the guest another one, for a look at it by hand or
for `guest/rootfs/tests/probe-parity.sh`; the series `audio` and `restart` click at places that belong to
1920x1080.

## Results

Recorded 2026-12-25, 00:00 to 01:01 UTC, on Intel(R) Xeon(R) Processor @ 2.10GHz, kernel 6.18.44-fc-v5705, 4 CPUs,
no KVM, no Xen; guest on CPUs 2,3, harness on 0,1. Two calls of `run.sh`: disk, start, rule, hit and memory in
the first, with fresh copies of the images; audio, restart and end, which are new, in the second, on the same copies.
Images (SHA-256), the same before and after:

    39dfe0f84c77d5bbc907a7c6f8bff74fa34400461c9c5c55c13aeb58d6ef3f8b  qtb-root.img
    47cc0aebcf8c9cd152695c825501d311a385489877dac8cd2cbf63d257d4e990  qtb-root-lean.img

Every number is "median (smallest-largest)". The tables are `results.md` as `report.py` writes it. Variants of one
table took turns and can be compared; **times of different tables, or of another day, cannot**: the machine is
shared and its speed drifts. The same start (default image, warm, with the warmer) had medians from 0.90 to 1.06 s
to its window in the seven series of this hour, and 0.86 s twenty minutes later.

### Init start to ready

Seconds since "init start"; image / page cache / warmer.

| variant | n | qrexec-agent-started | gui-agent-started | x-ready | browser-exec | window-mapped | ready | CPU s to ready | read, MiB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| default/cold/no-warmer | 9 | 0.001 (0.000-0.001) | 0.005 (0.004-0.008) | 0.083 (0.070-0.093) | 0.084 (0.070-0.095) | 1.352 (1.236-1.518) | 3.359 (3.242-3.524) | 2.34 (2.06-2.57) | 516 (515-521) |
| default/cold/warmer | 9 | 0.001 (0.001-0.004) | 0.006 (0.005-0.011) | 0.235 (0.221-0.262) | 0.237 (0.225-0.267) | 1.354 (1.243-1.488) | 3.371 (3.248-4.415) | 2.23 (2.07-2.33) | 611 (576-612) |
| default/warm/no-warmer | 9 | 0.001 (0.001-0.001) | 0.005 (0.004-0.006) | 0.051 (0.042-0.056) | 0.052 (0.042-0.057) | 1.089 (0.989-1.163) | 3.096 (2.994-3.168) | 2.27 (2.05-2.39) | - |
| default/warm/warmer | 9 | 0.001 (0.000-0.001) | 0.004 (0.003-0.006) | 0.087 (0.072-0.150) | 0.089 (0.073-0.151) | 1.062 (0.955-1.216) | 3.068 (2.960-3.475) | 2.19 (2.02-2.40) | - |
| lean/cold/no-warmer | 9 | 0.001 (0.001-0.001) | 0.005 (0.004-0.008) | 0.081 (0.079-0.100) | 0.082 (0.079-0.101) | 1.318 (1.209-1.567) | 3.379 (3.219-4.309) | 2.17 (1.99-2.57) | 290 (288-292) |
| lean/cold/warmer | 9 | 0.001 (0.000-0.001) | 0.006 (0.004-0.009) | 0.209 (0.180-0.274) | 0.209 (0.183-0.277) | 1.156 (0.990-1.416) | 3.187 (2.997-4.062) | 2.04 (1.85-2.46) | 326 (325-327) |
| lean/warm/no-warmer | 9 | 0.001 (0.001-0.002) | 0.005 (0.004-0.005) | 0.049 (0.042-0.057) | 0.050 (0.043-0.057) | 1.055 (0.964-1.110) | 3.064 (2.969-4.043) | 2.13 (2.04-2.32) | - |
| lean/warm/warmer | 9 | 0.001 (0.000-0.001) | 0.005 (0.004-0.007) | 0.093 (0.065-0.144) | 0.094 (0.066-0.145) | 0.942 (0.822-1.149) | 3.008 (2.827-4.064) | 2.11 (1.86-2.26) | - |

72 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:01:05Z to 2026-12-25T00:09:33Z; load average (1 min) before a run 0.35-2.59, median 1.72; an emulated bench of somebody else ran on CPUs 0,1 in 71 of them; other work on the guest's CPUs up to "ready": median 3.3 %, at most 38.3 %.

The same runs compared within each round: by how many milliseconds a milestone comes later, and in how many rounds it does.

| change | in | x-ready | window-mapped |
|---|---:|---:|---:|
| cold instead of warm | default/*/no-warmer | 34 (17-43), 9/9 later | 281 (133-443), 9/9 later |
| cold instead of warm | default/*/warmer | 145 (75-168), 9/9 later | 290 (128-401), 9/9 later |
| cold instead of warm | lean/*/no-warmer | 32 (23-58), 9/9 later | 286 (151-457), 9/9 later |
| cold instead of warm | lean/*/warmer | 123 (83-148), 9/9 later | 160 (7-414), 9/9 later |
| lean instead of default | */cold/no-warmer | -0 (-14-16), 3/9 later | -77 (-192-125), 2/9 later |
| lean instead of default | */cold/warmer | -31 (-56-54), 1/9 later | -190 (-332-62), 1/9 later |
| lean instead of default | */warm/no-warmer | -2 (-14-5), 4/9 later | -27 (-127-81), 2/9 later |
| lean instead of default | */warm/warmer | -8 (-69-27), 3/9 later | -18 (-303-62), 2/9 later |
| warmer instead of none | default/cold/* | 149 (128-180), 9/9 later | -29 (-198-143), 4/9 later |
| warmer instead of none | default/warm/* | 35 (23-101), 9/9 later | -33 (-175-186), 3/9 later |
| warmer instead of none | lean/cold/* | 125 (96-195), 9/9 later | -170 (-514-206), 1/9 later |
| warmer instead of none | lean/warm/* | 40 (11-95), 9/9 later | -39 (-248-61), 2/9 later |

### The window at "ready"

Painted: toolbars and page drawn, and at most 0.1 % of the pixels different from a picture taken 3 s after "ready".

| variant | painted | largest difference | ms after window-mapped | 20 s cap hit | CPU s in the 3 s after |
|---|---:|---:|---:|---:|---:|
| default/cold/no-warmer | 9 of 9 | 0.0 | 2006 (2006-2011) | 0 | 0.015 (0.011-0.019) |
| default/cold/warmer | 9 of 9 | 0.0 | 2007 (2005-3010) | 0 | 0.018 (0.011-0.026) |
| default/warm/no-warmer | 9 of 9 | 0.0 | 2005 (2004-2008) | 0 | 0.020 (0.014-0.022) |
| default/warm/warmer | 9 of 9 | 0.0 | 2005 (2005-2258) | 0 | 0.017 (0.014-0.023) |
| lean/cold/no-warmer | 9 of 9 | 0.0 | 2008 (2005-3008) | 0 | 0.019 (0.014-0.024) |
| lean/cold/warmer | 9 of 9 | 0.0 | 2006 (2005-3008) | 0 | 0.016 (0.011-0.023) |
| lean/warm/no-warmer | 9 of 9 | 0.0 | 2006 (2005-3009) | 0 | 0.017 (0.014-0.022) |
| lean/warm/warmer | 9 of 9 | 0.0 | 2005 (2005-3009) | 0 | 0.018 (0.011-0.025) |

### What the quiescence rule sees

Seconds since "window-mapped". The last work of the start is the launch of the content processes the browser keeps in advance, on a timer; the gap is the quiet time before it, which the rule has to outlast.

| variant | n | last change of the picture | quiet gap | last launch begins | ends | rule fired | fired before that end | CPU s of the browser after firing |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| cold | 9 | 0.24 (0.20-0.31) | 0.31 (0.20-0.39) | 0.88 (0.83-0.95) | 0.98 (0.93-1.03) | 2.01 (2.00-2.26) | 0 of 9 | 0.06 (0.04-0.08) |
| warm | 9 | 0.25 (0.22-0.34) | 0.36 (0.26-0.41) | 0.93 (0.85-0.95) | 1.03 (0.93-1.05) | 2.01 (2.00-2.26) | 0 of 9 | 0.06 (0.04-0.12) |
| warm, as if CPU x1.5 | 9 | 0.22 (0.18-0.32) | 0.60 (0.36-0.66) | 1.15 (1.08-1.23) | 1.28 (1.15-1.35) | 2.26 (2.25-3.26) | 0 of 9 | 0.13 (0.05-0.15) |
| warm, as if CPU x2 | 9 | 0.24 (0.20-0.26) | 0.59 (0.45-0.74) | 1.23 (1.15-1.25) | 1.30 (1.25-1.38) | 2.51 (2.26-3.51) | 0 of 9 | 0.13 (0.04-0.17) |

36 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:09:40Z to 2026-12-25T00:16:55Z; load average (1 min) before a run 1.69-3.12, median 1.98; an emulated bench of somebody else ran on CPUs 0,1 in 36 of them; other work on the guest's CPUs up to "ready": median 4.5 %, at most 9.4 %.

The same samples under other rules (interval, share of one CPU, intervals in a row): seconds after "window-mapped", and how many runs would have been called ready before the last launch was over. For the rule in use this replay gives the interval at which qtb-session really fired in 32 of 36 runs.

| rule | cold | warm | warm, as if CPU x1.5 | warm, as if CPU x2 |
|---|---:|---:|---:|---:|
| 100 ms, 5 %, 2 | 0.80 (0.80-1.20), 8/9 early | 0.80 (0.70-1.10), 8/9 early | 0.90 (0.70-1.10), 9/9 early | 0.80 (0.70-1.20), 9/9 early |
| 100 ms, 5 %, 5 | 1.60 (1.50-1.80), 0/9 early | 1.60 (1.50-2.00), 0/9 early | 1.80 (1.00-1.80), 3/9 early | 1.80 (1.10-1.90), 3/9 early |
| 250 ms, 5 %, 1 | 1.25 (1.25-1.50), 0/9 early | 1.25 (0.75-1.25), 4/9 early | 1.00 (0.75-1.00), 9/9 early | 1.00 (0.75-1.00), 9/9 early |
| 250 ms, 5 %, 2 | 1.50 (1.50-1.75), 0/9 early | 1.50 (1.50-1.75), 0/9 early | 1.75 (1.00-2.00), 1/9 early | 1.25 (1.00-2.00), 5/9 early |
| 250 ms, 5 %, 3 | 1.75 (1.75-2.00), 0/9 early | 1.75 (1.75-2.00), 0/9 early | 2.00 (2.00-2.25), 0/9 early | 2.25 (1.25-2.25), 2/9 early |
| 250 ms, 5 %, 4 (in use) | 2.00 (2.00-2.25), 0/9 early | 2.00 (2.00-2.25), 0/9 early | 2.25 (2.25-3.25), 0/9 early | 2.50 (2.25-3.50), 0/9 early |
| 250 ms, 5 %, 6 | 2.50 (2.50-3.75), 0/9 early | 2.50 (2.50-2.75), 0/9 early | 2.75 (2.75-3.75), 0/9 early | 3.00 (2.75-4.00), 0/9 early |
| 250 ms, 10 %, 2 | 1.50 (1.50-1.50), 0/9 early | 1.50 (1.50-1.75), 0/9 early | 1.75 (1.00-2.00), 2/9 early | 1.25 (1.00-2.00), 5/9 early |
| 250 ms, 20 %, 2 | 1.50 (1.50-1.50), 0/9 early | 1.50 (1.50-1.50), 0/9 early | 1.75 (1.00-1.75), 4/9 early | 1.00 (1.00-1.75), 6/9 early |
| 250 ms, 20 %, 4 | 2.00 (2.00-2.00), 0/9 early | 2.00 (2.00-2.00), 0/9 early | 2.25 (2.25-2.50), 0/9 early | 2.25 (1.50-2.50), 0/9 early |
| 500 ms, 5 %, 1 | 1.50 (1.50-1.50), 0/9 early | 1.50 (1.50-2.00), 0/9 early | 2.00 (1.00-2.00), 2/9 early | 2.00 (1.00-2.00), 3/9 early |
| 500 ms, 5 %, 2 | 2.00 (2.00-2.00), 0/9 early | 2.00 (2.00-2.50), 0/9 early | 2.50 (2.50-2.50), 0/9 early | 2.50 (2.50-2.50), 0/9 early |

### From ready to a loaded page, without Xen

Milliseconds.

| step | pause: freezer (n=9) | pause: none (n=9) | pause: sigstop (n=9) |
|---|---:|---:|---:|
| resume to connect() of the stand-in daemon (harness) | 0.9 (0.6-1.6) | 0.3 (0.2-2.1) | 0.8 (0.6-1.8) |
| connect to handshake done | 0.3 (0.3-0.8) | 0.4 (0.3-0.5) | 0.4 (0.3-2.1) |
| connect to "init activated" | 0.6 (0.4-0.9) | 0.7 (0.6-0.8) | 0.7 (0.5-2.2) |
| connect to gate-open in qtb-socks | 6.1 (0.8-17.4) | 14.4 (0.8-21.6) | 2.8 (1.1-20.8) |
| connect to the browser window's content announced to the daemon | 2.9 (1.4-5.8) | 1.4 (1.2-1.9) | 3.5 (2.1-6.0) |
| resume to the same | 3.8 (2.2-6.7) | 1.7 (1.5-3.3) | 4.6 (3.0-6.7) |
| typing the address (70 characters, fixed delays) | 377.9 (365.6-412.1) | 375.8 (365.4-396.5) | 383.0 (366.8-399.2) |
| of the next lines: xdotool's own time to press Return | 23.5 (19.4-28.1) | 20.6 (17.4-28.2) | 20.9 (18.8-23.1) |
| Return to the first connection at the SOCKS stub | 100.9 (82.7-122.5) | 96.1 (80.3-111.6) | 104.0 (85.1-119.4) |
| Return to the page's colour on the screen | 336.9 (301.4-402.5) | 322.2 (264.7-367.9) | 341.1 (258.6-396.3) |
| Return to the page's load event at the stub | 383.3 (316.9-418.0) | 370.8 (291.1-394.9) | 377.7 (298.5-436.5) |
| Return to its second animation frame | 385.2 (317.9-418.6) | 370.8 (291.1-395.0) | 378.4 (298.6-436.5) |
| CPU seconds from resume to one second after the page | 1.32 (1.03-1.44) | 1.21 (0.99-1.27) | 1.31 (1.15-1.41) |
| connections refused before activation | 10.0 (10.0-10.0) | 10.0 (10.0-10.0) | 10.0 (10.0-10.0) |

27 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:17:07Z to 2026-12-25T00:22:32Z; load average (1 min) before a run 1.77-2.70, median 2.38; an emulated bench of somebody else ran on CPUs 0,1 in 27 of them; other work on the guest's CPUs up to "ready": median 5.1 %, at most 8.9 %.

### Memory

MiB. PSS over every process of the namespace, and what the guest's tmpfs mounts hold. Kernel memory and page cache that nobody maps are not included.

| variant | state | n | processes | PSS | of it anonymous | file | shared memory | tmpfs | PSS + tmpfs |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| default, 1 in advance | ready | 5 | 15 (15-15) | 415 (413-419) | 213 (210-217) | 194 (194-195) | 8 (8-8) | 18.3 (18.3-18.3) | 433 (431-437) |
| default, 1 in advance | 1 tab | 5 | 17 (17-17) | 607 (600-608) | 290 (284-291) | 309 (309-309) | 8 (8-8) | 19.3 (18.4-19.3) | 626 (620-627) |
| default, 1 in advance | 5 tabs | 5 | 21 (21-21) | 694 (692-716) | 377 (375-399) | 309 (309-309) | 8 (8-8) | 19.3 (18.4-19.3) | 714 (711-735) |
| default | ready | 5 | 17 (17-17) | 429 (427-431) | 227 (225-228) | 195 (195-195) | 8 (8-8) | 18.3 (18.3-18.3) | 448 (446-449) |
| default | 1 tab | 5 | 19 (19-19) | 620 (616-622) | 303 (300-306) | 309 (309-309) | 8 (8-8) | 19.3 (18.4-19.3) | 639 (635-641) |
| default | 5 tabs | 5 | 23 (23-23) | 726 (705-728) | 409 (388-411) | 309 (309-309) | 8 (8-8) | 19.3 (18.4-19.3) | 745 (724-747) |
| lean | ready | 5 | 17 (17-17) | 416 (413-417) | 225 (222-226) | 184 (184-184) | 8 (8-8) | 16.7 (16.7-16.7) | 433 (430-434) |
| lean | 1 tab | 5 | 19 (19-19) | 480 (477-486) | 276 (273-282) | 196 (196-196) | 8 (8-8) | 17.7 (17.7-17.7) | 498 (495-504) |
| lean | 5 tabs | 5 | 23 (23-23) | 555 (554-574) | 350 (350-369) | 196 (196-196) | 8 (8-8) | 17.7 (17.7-17.7) | 572 (572-591) |

15 runs (5 per variant, interleaved), 0 failed; 2026-12-25T00:22:48Z to 2026-12-25T00:33:54Z; load average (1 min) before a run 1.25-2.17, median 1.81; an emulated bench of somebody else ran on CPUs 0,1 in 14 of them; other work on the guest's CPUs up to "ready": median 3.6 %, at most 35.7 %.

### The first sound of a session

Milliseconds, unless the line says otherwise.

The first click starts the sound server.

| step | default, cold (n=9) | default, warm (n=9) | lean, cold (n=9) | lean, warm (n=9) |
|---|---:|---:|---:|---:|
| click to the page's request for having the click | 50.1 (43.2-61.8) | 46.6 (40.0-59.2) | 50.6 (41.4-61.3) | 47.6 (36.0-60.9) |
| click to the request for resume() having settled | 118.9 (112.3-130.6) | 116.6 (98.0-124.8) | 120.7 (107.6-127.8) | 118.1 (105.4-130.2) |
| click to the request for the context's clock moving | 118.9 (113.0-130.7) | 117.1 (98.0-126.2) | 120.7 (107.6-127.8) | 118.1 (105.4-130.3) |
| resume() as the page's own clock has it (steps of 16.7 ms) | 83.0 (67.0-100.0) | 83.0 (67.0-83.0) | 83.0 (67.0-100.0) | 83.0 (67.0-100.0) |
| seconds of sound per second | 1.00 (0.99-1.01) | 0.99 (0.99-1.00) | 0.99 (0.99-1.01) | 0.99 (0.99-1.01) |
| the sound server's PSS, MiB | 2.9 (2.8-2.9) | 2.9 (2.8-2.9) | 3.0 (2.9-3.0) | 2.9 (2.9-3.0) |
| PSS + tmpfs of the whole guest during the sound, compared with before the click, MiB | 4.5 (4.3-5.8) | 5.0 (4.3-5.9) | 5.4 (4.4-5.9) | 5.2 (4.3-6.0) |
| CPU seconds, click to 3 s of sound and the end of the context | 0.42 (0.41-0.45) | 0.43 (0.38-0.47) | 0.44 (0.39-0.47) | 0.42 (0.39-0.45) |
| of the first three lines: xdotool's own time to release the button, at most | 4.7 (4.1-8.5) | 5.6 (3.8-10.1) | 4.5 (3.6-11.0) | 5.6 (3.4-10.1) |

The second click, 5 to 6 s later, finds it running.

| step | default, cold (n=9) | default, warm (n=9) | lean, cold (n=9) | lean, warm (n=9) |
|---|---:|---:|---:|---:|
| click to the page's request for having the click | 15.5 (12.8-33.3) | 13.2 (12.1-18.2) | 15.6 (13.1-18.9) | 14.6 (11.9-16.5) |
| click to the request for resume() having settled | 51.5 (45.5-100.7) | 63.4 (35.7-65.8) | 50.9 (38.1-69.5) | 57.8 (30.5-66.7) |
| click to the request for the context's clock moving | 52.0 (46.0-100.7) | 63.5 (44.9-65.8) | 56.6 (38.1-70.7) | 58.1 (41.8-66.8) |
| resume() as the page's own clock has it (steps of 16.7 ms) | 33.0 (17.0-50.0) | 50.0 (33.0-67.0) | 33.0 (33.0-50.0) | 33.0 (17.0-50.0) |
| seconds of sound per second | 1.00 (0.99-1.00) | 0.99 (0.99-1.01) | 1.00 (0.99-1.00) | 0.99 (0.99-1.00) |

Sound servers in the guest before the first click: 0; during a sound: 1.

36 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:38:23Z to 2026-12-25T00:47:38Z; load average (1 min) before a run 1.05-7.42, median 2.38; an emulated bench of somebody else ran on CPUs 0,1 in 31 of them; other work on the guest's CPUs up to "ready": median 4.6 %, at most 8.8 %.

### A restart of the browser after a change of the security level

Milliseconds since the click on "Restart Tor Browser".

| step | default (n=9) | lean (n=9) |
|---|---:|---:|
| the old window is gone | 31.4 (22.4-44.4) | 30.8 (27.1-49.3) |
| "session browser-restarted" | 218.8 (173.3-264.7) | 216.3 (191.3-248.4) |
| the new window is mapped | 977.7 (848.1-1057.2) | 1037.2 (866.9-1194.6) |
| its content announced to the GUI daemon's stand-in | 988.9 (857.8-1062.1) | 1045.9 (876.4-1204.2) |
| its toolbars and its page are drawn | 1212.6 (1078.1-1314.5) | 1280.8 (1070.8-1539.8) |
| the last change of the picture in the 5 s after that | 1212.6 (1078.1-1314.5) | 1280.8 (1070.8-1539.8) |
| CPU seconds until it is drawn | 1.74 (1.46-1.93) | 1.70 (1.47-1.95) |
| of every line: xdotool's own time to release the button, at most | 5.4 (3.2-7.7) | 4.7 (3.8-6.8) |

In 17 of 18 runs the picture taken at "drawn" was the final one: at most 0.1 % of its pixels differed 5 s later. In 18 the profile then said "Safest" and the new browser loaded a page.

18 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:47:54Z to 2026-12-25T00:54:07Z; load average (1 min) before a run 1.84-3.45, median 2.46; an emulated bench of somebody else ran on CPUs 0,1 in 17 of them; other work on the guest's CPUs up to "ready": median 4.9 %, at most 7.0 %.

### The end of a session

Milliseconds since the GUI daemon's stand-in sent the request to close the browser's window.

| step | default, 1 page (n=9) | default, 5 tabs (n=9) | default, about:tor (n=9) | default, during a sound (n=9) | lean, about:tor (n=9) |
|---|---:|---:|---:|---:|---:|
| the GUI daemon's stand-in is told that the window is gone | 24.1 (14.6-29.8) | 41.5 (30.6-45.0) | 23.7 (17.7-33.8) | 29.4 (21.1-34.9) | 25.7 (20.3-32.9) |
| "session browser-exit" | 119.9 (100.5-164.8) | 149.3 (128.6-182.5) | 119.4 (103.0-160.4) | 133.4 (114.7-163.5) | 123.7 (100.0-148.1) |
| "init poweroff" | 120.1 (100.6-165.0) | 149.4 (129.0-182.7) | 119.5 (103.2-160.6) | 133.7 (114.8-163.7) | 124.0 (100.2-148.4) |
| no process of the guest is left | 137.3 (118.0-191.5) | 172.9 (154.8-208.7) | 142.3 (120.3-178.7) | 156.8 (137.6-182.8) | 142.5 (113.6-164.7) |

Reasons given with "init poweroff": session-exit. Processes in the guest at the request: default, 1 page 18 (18-18), default, 5 tabs 22 (22-22), default, about:tor 17 (17-17), default, during a sound 19 (19-19), lean, about:tor 17 (17-17).

45 runs (9 per variant, interleaved), 0 failed; 2026-12-25T00:54:29Z to 2026-12-25T01:01:14Z; load average (1 min) before a run 2.21-3.48, median 2.69; an emulated bench of somebody else ran on CPUs 0,1 in 45 of them; other work on the guest's CPUs up to "ready": median 5.0 %, at most 9.0 %.

### Disk

Sequential read of the evicted image file, MiB/s: default 1761 (1311-1918), n=5; lean 1879 (1447-1923), n=5.

## What the numbers say

* **Start.** From `init start` to a mapped window 0.94 s (lean, warm, warmer) to 1.35 s (default, cold), to
  "ready" 3.0 to 3.4 s, for 2.0 to 2.3 CPU seconds. Everything before the browser is executed takes 0.05 to 0.24 s,
  most of it Xorg's start.
* **Not slower than before.** The tables that stood here until now, of images from before the sound server, had
  the windows 0.10 to 0.22 s earlier. That was the machine: an image of that kind (sha256 6a963bb1...) and the
  present one in turns, 15 starts each, warm, had their windows after 0.866 (0.785-0.982) and 0.863 (0.798-0.993) s,
  the older one later in 7 of 15 rounds. (By hand, not part of `run.sh`.)
* **"Ready" is a painted browser** in all 72 runs: not one pixel differed from the picture taken 3 s later.
  "window-mapped" is not: the window has a single colour then, and the picture is complete about 0.25 s later
  (at most 0.34 s in the 36 "rule" runs).
* **2 s of every start are the rule waiting.** All 231 starts of these series with the browser's own timing were
  called ready by the rule, none by the 20 s cap. Of the 226 with the browser's own number of processes in advance
  "ready" came 2.0 s after "window-mapped" in 192, 2.25 s in 20, 2.5 s in one and 3.0 s in 13. It is
  time of the preparation of a preloaded qube, not time a user waits for.
* **The late ones are rounding.** The kernel gives a process's CPU time in ticks of 10 ms. 5 % of one CPU over
  250 ms are 12.5 ms, so two processes that each complete a tick in the same interval make it a busy one, however
  little they did: in the six starts of the "start" series that took 3.0 s, the whole guest had used 1.4 to 5.2 ms in the
  interval that was called busy, the last of the four, and the count began again. The cost is up to 1 s of
  preparation in one start of seven. Replayed on the samples, four intervals at 10 % would have been as late as needed
  in all 36 "rule" runs, and in the 36 of the series before, with fewer late ones; nothing was changed.
* **Four intervals hold.** The browser is silent for 0.20 to 0.41 s after it has painted, then a timer starts
  three content processes in advance. A faster CPU finishes the work before the silence sooner while the timer
  stays the same: with the silence made up to 0.74 s long "ready" came after those processes in all 18
  runs. The two intervals used before would have been too early in 6 of these 18 (in the series before this one in
  15 of 18), and in none with the browser's own timing. That is a model of a faster CPU, not a measurement on one.
  The browser's delay is 1 s and begins before the work ends, so the silence should stay below the 1 s that four
  intervals last.
* **The warmer is a gain for the lean image read cold** and no clear one otherwise. It makes X ready 35 to 149 ms
  later in every round. The window came 170 ms earlier with it for the lean image read cold (8 of 9 rounds; 154 ms in
  the series before), and for the default image read cold it made no difference (29 ms earlier, but later in 4 of 9
  rounds; 79 ms later in the series before). This disk reads 1.8 GiB/s; a slower one, or dom0's block backend,
  may well turn that around.
* **The lean image** has its window earlier in 7 or 8 of 9 rounds of every comparison, by 0.02 s (warm) to 0.19 s (cold,
  with the warmer).
* **Hit path.** After the pause the guest's part is a few milliseconds: "activated" 0.7 ms after the daemon
  connects, the window's content announced 1.4 to 3.5 ms after, 6.7 ms after the resume at most. A pause of 10 s, by
  SIGSTOP or by the cgroup freezer, makes no difference that these runs can show. `qtb-socks` sees the gate open after
  1 to 22 ms, most often after 1 or after 15; it is one of several processes that wake up then on two CPUs, and no address is
  typed that fast. From Return to the page on the screen 0.34 s, of which 0.02 s are xdotool and 0.1 s pass before the
  browser opens a connection; the stub answers at once, where Tor would take seconds.
* **Memory.** The sum of PSS and tmpfs is 448 MiB (default) and 433 MiB (lean) at ready, 745 and 572 MiB with
  five tabs: within 3 MiB of the images before the sound server. The page of this series creates an `AudioContext`,
  so the server (3 MiB) is one of the processes as soon as there is a tab. Most of the difference between the images
  is the default image's software OpenGL, which the page's WebGL test loads: 84 MiB of `libLLVM` and 19 MiB of
  `libgallium`, none of it in the lean image (one extra run per image, earlier images, `/proc/PID/smaps` with five
  tabs). A page without WebGL was not measured here.
* **Three processes in advance, also with 2000 MiB.** The browser means to keep only one below 4096 MiB
  (`dom.ipc.processPrelaunch.lowmem_mb`), but computes the limit as `4096 * 1024 * 1024` in 32 bits, which
  is 0 (`RereadPrefs()` in `dom/ipc/PreallocatedProcessManager.cpp`, 153.9.0). Checked with one run each on an
  earlier image with the same browser, not part of `run.sh`: with 2000 MiB reported and the preference at 4095 it
  starts one, at 4096 three. Setting `dom.ipc.processPrelaunch.fission.number` to 1 saves **about 13 MiB, at ready and with
  five tabs** (kernel memory of two processes on top). The medians with five tabs are 32 MiB apart, here and
  in the series before, but that is an accident of medians: with five tabs the sum of every variant falls into two
  groups about 20 MiB apart, whatever the number of processes, and the two medians came from different
  groups. Within a group the difference is 12 to 16 MiB, in both series. Why there are two groups was not looked
  into, nor what the setting does to the time of a page's first load.
* **The first sound** comes 0.12 s after the click that asks for it, the start of the sound server included, on both
  images, whether they were read cold or warm (nine sessions each); a second one, with the server running, after 0.05 to
  0.06 s. As the page can measure it, `resume()` settles after 67 to 100 ms the first time and 17 to 67 ms the second.
  The clock of the sound runs at 0.99 to 1.01 of the page's. No server runs before that click, one during a sound; it holds
  3 MiB, the whole guest 4.3 to 6.0 MiB more than before.
* **A restart from inside the browser** ("Safest", "Save and restart", "Restart Tor Browser") has the new window mapped
  1.0 s after the last click and drawn 1.2 s (default) and 1.3 s (lean) after it, at most 1.54 s in 18 restarts. There is no
  window for about 1 s between. `qtb-session` has found the new browser after 0.22 s. In all 18 the profile then said
  "Safest" and the new browser loaded a page. In one of them the page changed once more, 25 ms after it had counted as
  drawn. The GUI daemon has nothing to do here but to draw; a real one would add its share.
* **The end.** From the request to close the window, the window is gone after 0.02 to 0.04 s, and the guest's last process
  after 0.14 s on the start page or one page, 0.16 s during a sound and 0.17 s with five tabs, at most 0.21 s in 45 sessions.
  Nearly all of it is the browser's own end; from there `qtb-init` needs 0.02 s. With five tabs the browser asked
  nothing. What Xen and dom0 do after that is not in it.

## Compared with a stock browser

`guest/rootfs/tests/probe-parity.sh` belongs to the root image, but uses this rig for its last step. Run on 2026-12-25
with the images above, beside an emulated bench (load average 2.2 to 2.8):

| image, screen | values | that differ |
|---|---:|---|
| default, 1920x1080 | 587 | the two times (`clock.t`, `start.t`), nothing else, in all three comparisons: stock and pruned root, pruned root and image, pruned root and whole guest |
| default, 1366x768 | 587 | the same two. (The page saw another size: 1200x600 instead of 1400x900 in 14 values, and four elements were narrower.) |
| lean, 1920x1080 | 588 | stock and pruned root: the two times and the 97 on the list of wanted differences. Pruned root and image: the two times (519 values). Pruned root and whole guest: the two times **and `misc.date.gran`**, "16,17" and "16,17,33": the test failed |

The control of the default image, without the sound server and with a policy file that leaves Web Serial off, differed in the six
values it should.

`misc.date.gran` is the list of steps in which `Date.now()` advances in 0.7 s, which the browser rounds to 1/60 s; 33 is
a step missed because the page's process did not run. It is the machine's load and not the image: five more runs of the lean
image as a whole guest showed no difference but the times, and the stock browser itself, on two CPUs beside three busy loops,
missed a step in two of two runs, once in `misc.date.gran` ("16,17,33,34") and once in `misc.perf.gran`
("16.667,33.334").

Since then the comparison looks only at the smallest step of the two clocks (`guest/rootfs/tools/probecmp.py`): it finds no
difference but the times in the recorded reports of the lean run that failed and of the two stock browsers beside the busy
loops. And `probe-parity.sh` takes the size of all its screens from `QTB_NATIVE_SCREEN`, as `guest.py` does; the second size
of the table was still run with a copy that did. Run again after both changes, on the same day and images, default at
1366x768 and lean at 1920x1080 passed with the counts of the table and nothing in `misc.date.gran`.

## What is not in these numbers

* The kernel's boot, the qube's creation and start, Xen's device set-up (block and console front ends,
  xenstore, grants), the vCPUs' share of a loaded host. The PVH boot is timed elsewhere, emulated.
* qrexec and vchan: starting the agent's service, the round trip of a qrexec call to the tor qube, the
  4096-byte rings of the GUI channel (the stand-in's socket buffers are larger, so the agent never waits).
* qubesdb: its daemon's synchronisation with dom0 (the stand-in takes 0 to 1 ms).
* dom0: unpausing, assigning the qube, starting the GUI daemon, mapping the window's memory, showing it.
  "resume" is SIGCONT here; nothing runs in dom0, and no clock jumps as it does in a paused guest.
* A GUI daemon's reaction (its focus and configure messages), the pointer and keyboard drivers: xdotool
  speaks to the X server directly.
* What a user hears: nothing. The sound server's sink is a null sink, here as in the qube.
* After the guest's last process: what Xen and dom0 need to take a domain down and to clean up after a disposable.
* Tor: every connection is answered by a local stub with a small page.
* Memory: the kernel's own (page tables, slab, the overlay's and the image's page cache that nobody maps).
  Nothing here is under pressure: the guest is told 2000 MiB but not held to it. Shared memory for the
  window's grants is anonymous shared memory here and shows up in Xorg's PSS.
* Another CPU: this one is a virtual Xeon at 2.1 GHz with two of its four CPUs for the guest. While most of
  these runs were made an emulated bench of somebody else used the other two CPUs, where the SOCKS stub and
  the harness run; the tables say how much ran on the guest's own.

Nothing here has run on Qubes OS.

## Tests

`tests.sh` compiles the programs into a directory of its own and runs three things, 49 checks in all with two
images:

* **`tests.py`** (one check, 33 unit tests; all of `tests.sh --unit`, no root): is a window painted, which one is the
  new window after a restart and when is it drawn, when does the rule fire, the conversation of the stand-in GUI
  daemon with its request to close a window, the guard of this machine's sysctls. Two of them read
  another component's source: the rule in use is the one in `qtb-session.c`, and the seven sysctls are those in
  `qtb-init.c`.
* **`nsrun`** (19 checks): what the process it starts finds. For the sysctls the probe opens one with
  `qtb-init`'s flags, which must fail, and with others, which must work: it is there, and hidden from `qtb-init`
  alone. It writes nothing.
* **`tests-start.py`** (14 checks per image): the finished images of `$QTB_BUILD/out`, or those named on the
  command line, each started twice, with everything of the table above that is not a stand-in.
  "Handed out": ready by the rule and not by the 20 s cap, at the moment at which the rule fires on the samples
  taken from outside; the window is painted; a GUI daemon connects; the first of SecureDrop's onion alias names
  in the profile seed is typed into the address bar and has to arrive at the SOCKS stub, through the real
  `qtb-socks` and `torvm/qtb-muxd`, as the onion address behind it; an X client (`guest/agents/tests/xflood.c`)
  makes the agent name a 60000-byte atom 300 times in each of two ways, and neither the agent's log nor its memory
  may grow; then Xorg is killed and the guest has to power itself off and to give a reason. "Preloaded": Xorg is
  killed before a daemon has ever connected. No warning but the two that this rig causes, and this machine's
  sysctls unmoved, in all of them.

2026-12-25, image `39dfe0f8...` and lean `47cc0aeb...`, the images of the tables above: 49 of 49, beside an emulated
bench. Before the unit tests for closing, restarting and the size of the screen were added, the same images had passed 49
of 49 in two complete runs of `test/run-all.sh`. The new unit tests fail with the programs as they were, or with the
line they are about taken out: a stand-in daemon that does not know "close", one that reads its requests through a buffer
(Python then aborts at its end), a size of the screen that is fixed, a restart in which any window's end counts as the old
window's.

That the tests of the images can fail was seen on 2026-12-24 with images from before the rule of four intervals
(`126b61e3...`, lean `7dde6b77...`), 8 checks: for both the rule ("1.50 s after the window, by the samples 2.0"), the
alias (no rules in the seed) and both floods (17.6 MB more resident memory each; the log's 4 MiB file system full).

A new browser version can move the buttons that the series `restart` clicks: `run.sh --quick restart` shows it, by a run
that fails, and `restart/logs/*/question.png` shows where they are.

## Files

| file | |
|---|---|
| `run.sh`, `build.sh` | the one command; compiling the programs below |
| `measure.py` | the series: start, rule, hit, memory, audio, restart, end, disk |
| `guest.py` | one start of the guest and what can be done with it |
| `report.py`, `rule.py`, `picture.py` | tables; the quiescence rule on recorded samples; is a window painted |
| `nsrun.c` | namespaces, mounts, `pivot_root`, the answer to `sysinfo()` |
| `standin.c`, `clientvm.c`, `fake-vchan.c`, `guid_stub.py` | what stands for Xen's side |
| `xshot.c`, `page.html`, `audio.html` | pictures and colours of the window; the page the hit series loads; the page with a sound |
| `tests.sh`, `tests.py`, `tests-probe.c`, `tests-start.py` | see Tests |

Also used: `guest/agents/tests/{fake-gnttab.c,xflood.c}`, `guest/socks/tests/fake-qrexec-client-vm.c`,
`guest/init/tests/nosysctl.h`,
`docs/tb-probe/tools/{socks5_logger.py,xwatch.c,probe-page.html}`, `guest/rootfs/tools/{tbrun.py,memsample.py,probe-urls.py}`.

The series `memory` loads the older probe page of `docs/tb-probe/tools`, on purpose, and not the one that `probe-parity.sh`
compares browsers with (`guest/rootfs/tools/probe-page.html`). That one takes about 40 s, stops in the middle until it gets
keys and a click, and then plays sound and video: loading it five times would mean another way to load a page and to tell
that it is done, and another thing measured, a browser that decodes media beside a sound server. The older page is
quiet 3.5 s after it was loaded, and `memory.sh` and `memory-limit.sh` of `guest/rootfs/tests` load the same one, so the
figures can be compared with theirs and with all earlier series.
