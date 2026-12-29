# Tor Browser 16.0.4 as the only application: an empirical probe

What Tor Browser needs at run time, how to point it at a tor that runs
somewhere else, and what its start costs. Everything below was measured, not
looked up, unless a line says "source reading only".

Subject: `tor-browser-linux-x86_64-16.0.4.tar.xz` (Firefox ESR 153.9.0,
BuildID 20261207140000), the verified tarball in the shared `build/dl/`
directory, unmodified.

## Conditions that apply to every number in this file

* Run **natively** in the build container (Ubuntu 24.04 userland, kernel
  6.18, 4 vCPUs "Intel Xeon @ 2.10GHz", 16 GB RAM, root disk = virtio `vda`,
  ext4). **Not QEMU, not Qubes, not a Xen PVH guest.**
* Display: `Xvfb :N -screen 0 1920x1080x24 -ac -nolisten tcp -nocursor`, **no
  window manager**, no compositor, no GPU (Mesa llvmpipe).
* The browser runs as the unprivileged user `tbuser`; the install tree is
  read-only for that user; profile and `HOME` are on tmpfs.
* tor is replaced by a logging SOCKS5 stub (`tools/socks5_logger.py`) that
  never connects out. Nothing here measures tor bootstrap or network time.
* The host is **shared**: other jobs used 0.2 - 3.4 of the 4 cores while the
  measurements ran. Each row states the other load it saw
  (`other load` = cores used by everything outside the browser's cgroup between
  exec and first paint). The same configuration measured an hour apart differed
  by up to 20 % (e.g. CPU to first paint 1.35 -> 1.17 -> 0.99 s for the same
  "later" start), so **only rows from one interleaved batch are comparable to
  each other**; this is said again where it matters.
* Times are wall-clock seconds from `fork()`/`execve()` of the launcher,
  measured by an X client (`tools/xwatch.c`) that polls every 10 ms. "first
  chrome paint" = first poll at which the toolbar strip of the mapped window
  shows 8 or more distinct colours (a screenshot at that instant shows the
  painted tab bar and URL bar over a still blank content area).
* "Cold" was produced with `sync; echo 3 > /proc/sys/vm/drop_caches` (global)
  or `posix_fadvise(DONTNEED)` on the files (targeted) and verified with
  `mincore()` (libxul.so and omni.ja 0 % resident). The disk is virtual and the
  host may still cache it, so the cold numbers describe this VM's disk only.

## Short answers

1. **External tor.** `TOR_PROVIDER=none` plus `TOR_SOCKS_HOST`/`TOR_SOCKS_PORT`
   or `TOR_SOCKS_IPC_PATH` is the working configuration without a control
   port: no bundled tor is started, no connection screen, no warning bar, SOCKS
   over TCP and over a unix socket both carry traffic.
   `TOR_SKIP_LAUNCH=1` *without* a reachable control port does **not** work:
   the SOCKS variables are ignored and a warning bar appears.
   `TOR_SKIP_CONTROLPORTTEST` and `TOR_NO_DISPLAY_NETWORK_SETTINGS` do nothing
   in 16.0.4.
2. **Launch path.** `Browser/firefox.real --profile DIR` is sufficient;
   the `firefox` sh wrapper and `start-tor-browser` add nothing that is needed
   and no measurable time. It runs without a session bus, without a WM,
   without `/etc/machine-id`, without a passwd entry, on a read-only install
   (also squashfs) with the profile on tmpfs. `--profile` is mandatory on an
   install that is read-only as a whole; where `TorBrowser/Data` alone is
   writable the browser finds its profile there without it, which is how the
   qtb image does it (`guest/rootfs/README.md`, "Tor Browser").
3. **Closure.** 284 files / 357.5 MB outside the Tor Browser directory, from
   166 Ubuntu packages (38 of the files generated at installation), of which
   187 MB is Mesa+LLVM and about 100 MB the
   system FFmpeg and its dependencies. 36.7 MB (151 files) is enough to start
   and browse, but that drops WebGL and H.264, both visible to web pages.
   Without changing anything a page can see: 354.8 MB.
4. **Timing.** Warm cache, initialised profile: first window 0.8 - 1.1 s, first
   chrome paint about 35 - 50 ms later, 1.0 - 1.35 CPU-seconds, 10 processes,
   about 400 - 425 MB PSS at 15 s. A first start with an empty profile costs
   about 0.8 - 0.9 s and 0.8 - 1.0 CPU-seconds more and 65 MB more memory.
5. **Pre-seeding.** A profile taken from one earlier run makes the first start
   as fast as any later start. It must be used with the same install path;
   install mtimes, profile mtimes, profile path and read-only media do not
   matter. The profile contains per-profile random identifiers (list below),
   so a shared seed makes all its users share them.
6. **Not needed to start and to show a page** (a person at the dialogs, and
   a page that plays sound, do miss some of it: section 6).
   D-Bus daemon and session bus, machine-id, PulseAudio, ALSA
   config, GSettings schemas, GIO modules, icon themes, gdk-pixbuf loaders,
   locale data, MIME database, resolver config, zoneinfo, ld.so.cache,
   os-release, system fonts, system fontconfig config, sysfs. Needed even
   though unused: `libasound.so.2`, `libdbus-1.so.3`, `libatk-bridge-2.0.so.0`
   (link-time dependencies), and `/proc`.

## Ready-to-use launch commands

Both were run exactly in this form (`cmd-tcp`, `cmd-unix` in the logs; fresh
profile, fake `.onion` page fetched through the stub and rendered, clean exit).
The environment is complete: nothing else was set.

(a) external tor over TCP SOCKS

    env -i PATH=/usr/bin:/bin HOME=/run/tb/home USER=user LOGNAME=user DISPLAY=:0 \
        TOR_PROVIDER=none TOR_SOCKS_HOST=127.0.0.1 TOR_SOCKS_PORT=9050 \
        DBUS_SESSION_BUS_ADDRESS=disabled: \
        /opt/tor-browser/Browser/firefox.real --profile /run/tb/profile

(b) external tor over a unix-socket SOCKS

    env -i PATH=/usr/bin:/bin HOME=/run/tb/home USER=user LOGNAME=user DISPLAY=:0 \
        TOR_PROVIDER=none TOR_SOCKS_IPC_PATH=/run/tb/socks.sock \
        DBUS_SESSION_BUS_ADDRESS=disabled: \
        /opt/tor-browser/Browser/firefox.real --profile /run/tb/profile

Notes on these commands:

* `HOME` and the profile directory must exist and be writable (mode 0700 for
  the profile). `HOME` receives `.cache/fontconfig` (299 kB),
  `.cache/mesa_shader_cache` (1.3 MB) and `Downloads/`.
* `DBUS_SESSION_BUS_ADDRESS=disabled:` is optional. Without it libdbus tries
  to autolaunch `dbus-launch`/`dbus-daemon` (two extra processes if they exist,
  a warning if they do not). With it one GLib warning about `org.a11y.Bus` is
  printed. No measurable time difference either way.
* Only 127.0.0.1 was tested as `TOR_SOCKS_HOST`. A non-loopback address was
  not tested.
* The browser sends SOCKS5 username/password on every connection and expects
  tor to isolate by it. Tor Browser's own tor is started with the SocksPort
  flags `ExtendedErrors IPv6Traffic PreferIPv6 KeepAliveIsolateSOCKSAuth`
  (pref `extensions.torlauncher.socks_port_flags`); the external tor's
  SocksPort should have the same flags. Whether a particular external tor
  honours them was not tested (the stub is not tor).
* If the system libstdc++ is older than GLIBCXX_3.4.28, add
  `LD_LIBRARY_PATH=/opt/tor-browser/Browser/TorBrowser/Tor/libstdc++` (this is
  all the `firefox` wrapper does besides `exec firefox.real`). Ubuntu 24.04 has
  3.4.33, so the path was never needed here.
* With a control port (circuit display, "New Identity" via `SIGNAL NEWNYM`):
  replace `TOR_PROVIDER=none` by `TOR_SKIP_LAUNCH=1` and add
  `TOR_CONTROL_HOST`/`TOR_CONTROL_PORT` (or `TOR_CONTROL_IPC_PATH`) and, if
  needed, `TOR_CONTROL_PASSWD` or `TOR_CONTROL_COOKIE_AUTH_FILE`. See 1.

## 1. External tor

Source: `omni.ja` -> `moz-src/toolkit/components/tor-launcher/*.sys.mjs`,
`moz-src/toolkit/modules/TorConnect.sys.mjs`; then each case was run
(`tools/exp/01-external-tor.sh`, logs `e1a` ... `e1i`).

Environment variables that exist in 16.0.4 (grep over the unpacked omni.ja):
`TOR_PROVIDER` (`tor` | `none` | `mock`), `TOR_SKIP_LAUNCH`, `TOR_SOCKS_HOST`,
`TOR_SOCKS_PORT`, `TOR_SOCKS_IPC_PATH`, `TOR_TRANSPROXY`, `TOR_CONTROL_HOST`,
`TOR_CONTROL_PORT`, `TOR_CONTROL_IPC_PATH`, `TOR_CONTROL_PASSWD`,
`TOR_CONTROL_COOKIE_AUTH_FILE`, `TOR_FORCE_NET_CONFIG`, `TOR_CONFIGURE_ONLY`.
`TOR_SKIP_CONTROLPORTTEST` and `TOR_NO_DISPLAY_NETWORK_SETTINGS` occur nowhere.

| run | environment | SOCKS connections seen by the stub | control port | UI |
|---|---|---|---|---|
| e1a | none | 0 | - | bundled tor started; "Connect to Tor" screen |
| e1b | `TOR_SKIP_LAUNCH=1`, `TOR_SOCKS_HOST/PORT=127.0.0.1:19150`, no control port | **0 at 19150** (browser kept 127.0.0.1:9150) | connect refused, retried | "proxy server is refusing connections"; after 10 - 12 s a bar "Tor Browser can't communicate with your external Tor application" |
| e1c | `TOR_SKIP_LAUNCH=1`, SOCKS TCP, `TOR_CONTROL_HOST/PORT`, `TOR_CONTROL_PASSWD='"probe-secret"'` | 28, pages render | `AUTHENTICATE 70726f62652d736563726574`, `SETEVENTS CIRC STREAM`, `GETINFO circuit-status` | normal |
| e1d | `TOR_SKIP_LAUNCH=1`, `TOR_SOCKS_IPC_PATH`, `TOR_CONTROL_IPC_PATH` | works over the unix socket | `AUTHENTICATE` (no argument), then as e1c | normal |
| e1e | `TOR_PROVIDER=none`, SOCKS TCP | 27, pages render | never contacted | normal, straight to the window |
| e1f | `TOR_PROVIDER=none`, `TOR_SOCKS_IPC_PATH` | 26, pages render | never contacted | normal |
| e1g | `TOR_PROVIDER=none` only | uses the default 127.0.0.1:9150 | never contacted | normal |
| e1h | e1b plus `TOR_SKIP_CONTROLPORTTEST=1 TOR_NO_DISPLAY_NETWORK_SETTINGS=1` | 0 | as e1b | identical to e1b |
| e1i | `TOR_SKIP_LAUNCH=1`, no control port, stub on the default 9150 | browsing works | refused | warning bar as e1b |

Why e1b fails (source): `TorProvider` applies the SOCKS settings only after
its first control-port connection succeeded; `TorProviderNone` applies them
immediately and does nothing else.

What `TOR_PROVIDER=none` changes in the UI, as observed: `about:tor` shows
"Your connection to Tor is not being managed by Tor Browser"; no connection
assistant. Source reading only (not clicked through): "New Identity" calls
`provider.newnym()`, which has no control connection to use; "New circuit for
this site" only changes the SOCKS password for that site and needs no control
port; the circuit display needs control-port events.

The browser persists the endpoint into `prefs.js` (`network.proxy.socks` =
host or `file:///path/to/socket`, `network.proxy.socks_port`), so a seeded
profile carries the socket path of the run that created it; the environment
variable overrides it at every start.

SOCKS behaviour seen by the stub (identical for TCP and unix socket):

* only method 0x02 (username/password) is offered; address type is always
  "domain" (DNS is left to tor);
* username = `<first-party domain>:<userContextId>`, e.g.
  `example.com:0`; for requests without a first party `--unknown--:0`;
* password = 64 hex characters: 32 that are random per first-party domain,
  followed by 32 that are the same for all domains within one browser session;
* a third-party resource embedded in pages A and B was fetched with A's
  credentials from A and B's credentials from B;
* without any user action the browser asks for `securedrop.org:443`
  (`OnionAliasStore`) and `dist.torproject.org:443` (NoScript update check) on
  the catch-all identity, retried up to 10 times when the proxy closes the
  connection.

A stub control port is `tools/fake_controlport.py`. Ports 9150/9151 must be
avoided on a shared machine: during e1g another user's Firefox connected to
the stub on 9150 (its records are recognisable by a different password suffix).

## 2. Launch path

`tools/exp/02-launch-path.sh`; one batch, warm cache, initialised profile,
5 starts each.

| launcher | first chrome paint, median (min - max) | CPU to first paint | processes at 15 s | other load |
|---|---|---|---|---|
| `Browser/firefox` (sh wrapper: `dirname`, `abicheck`, `exec firefox.real`) | 0.894 (0.840 - 0.953) | 1.168 | 12 | 1.05 |
| `Browser/firefox.real` | 0.904 (0.858 - 0.937) | 1.170 | 12 | 1.43 |
| `firefox.real`, `DBUS_SESSION_BUS_ADDRESS=disabled:` | 0.937 (0.879 - 1.038) | 1.187 | 10 | 1.26 |
| `firefox.real`, real session bus provided | 0.958 (0.854 - 1.028) | 1.128 | 10 | 1.77 |
| `start-tor-browser --verbose`, writable copy (start 1 is a first run) | 1.121 (0.997 - 1.821) | 1.209 | 13 | 2.42 |

The differences between the first four rows are inside the noise.

* `start-tor-browser` (bash) refuses uid 0, sets `HOME` to the `Browser`
  directory, forces the profile to `TorBrowser/Data/Browser/profile.default`
  inside the install tree, rewrites `.desktop` files, and needs `file`,
  `getconf`, `expr`, `sed`, `ln`, `mkdir`, `cp`. On the read-only install it
  prints nine errors from `mkdir`, `ln`, `cp` and `sed` ("Permission denied")
  plus `Fontconfig error: No writable cache directories`, and the browser
  then shows, after about
  5.5 s, a dialog "Tor Browser is already running, but is not responding"
  (it cannot create the profile lock). `firefox.real` without `--profile` on
  the read-only install ends in the same dialog. **Use `--profile`**, or
  make `TorBrowser/Data` writable (the qtb image mounts an overlay there and
  passes no `--profile`).
* 10 processes at idle with D-Bus disabled: parent, fork server, socket
  process, 5 content ("tab") processes, RDD, utility. Without the variable and
  with `dbus-launch` installed there are two more (`dbus-launch`,
  `dbus-daemon`, 1.5 MB together). About 190 threads.
* No WM: the top-level window maps at 0,0, 1400 px wide and 985 - 1061 px
  high depending on the notification bars shown (it is resized once after
  mapping when a bar appears); the content area is 1400x900 on the 1920x1080
  screen. `WM_CLASS` = `Navigator`, `Tor Browser`.
* A clean exit needs a `WM_DELETE_WINDOW` client message (`tools/xclose.c`);
  the browser is gone 0.16 - 0.5 s later, SQLite WALs are empty and
  `.startup-incomplete` is removed. `SIGTERM` exits in 0.1 s but leaves
  `.startup-incomplete` and non-empty WALs behind. `.startup-incomplete`
  disappears by itself only between 17 s and 42 s of uptime.
* Inside a plain `chroot()` the browser prints
  `Sandbox: CanCreateUserNamespace() clone() failure: EPERM`, i.e. the content
  sandbox loses its namespace layer. With `pivot_root` into the same tree the
  message is gone. Whatever builds the root must not use `chroot()`.
* libxul also knows the marker files `system-install` and `is-packaged-app`
  (strings in `libxul.so`); not tested.

## 3. Runtime file closure

`tools/exp/03-closure.sh`: `strace -f -yy` of a first start (empty profile,
25 s) and of a later start (25 s) on the full Ubuntu container, union of both,
`about:tor` as the only page. Result files in this directory:

* `closure-files.txt` - every file outside the Tor Browser tree that was
  executed (X), mmap'ed (M), read (R), written (W) or listed (D), by resolved
  path with size and the symlink names it was requested through; then paths
  that were only stat'ed; then `/proc`, `/sys`, `/dev` entries.
* `closure-packages.txt` - owning package per file (`dpkg -S`), with bytes
  used per package.
* `closure-missing.txt` - 239 paths that were looked up and do not exist.
* `closure-sockets.txt` - unix sockets connected to.
* `closure-summary.json` (`$TBPROBE_BUILD` stands for the build directory of
  the run).

Totals: **284 regular files, 357,512,300 bytes, 166 packages**, 38 of the
files from no package (355.4 MB are shared libraries, 0.6 MB fonts). Largest: libLLVM 143.5 MB and
libgallium 43.6 MB (Mesa llvmpipe), libicu 32.9 MB, libcodec2 16.8 MB,
libavcodec 16.6 MB, libx265 16.3 MB (the last four only because the system
FFmpeg links them), libgtk-3 9.2 MB.

Executed outside the Tor Browser tree: `/bin/sh` (dash, for the wrapper),
`/usr/bin/dirname`, `/usr/bin/dbus-launch`, `/usr/bin/dbus-daemon`, and the
ELF interpreter. Inside it: `firefox`, `abicheck`, `firefox.real`, `glxtest`.

Completeness test: `tools/mkroot.py --no-probed` copies exactly the opened
files into a directory (283 files, 357.5 MB, plus symlink chains and a
two-line passwd/group). The browser, entered via `pivot_root` with `/proc`,
`/sys`, `/dev`, `/tmp` and the Tor Browser tree mounted, starts in it, renders
the probe page, and reports the same 35 web-visible values as on the full
system (`r0-strict`). The root used for all further experiments, R0, also
contains the 102 files that were only stat'ed (48.4 MB, almost all of them
system fonts that fontconfig checks against its cache): 385 files, 405.9 MB.

Inside the Tor Browser tree (375.5 MB, 221 files) the two starts touched 179
files / 299.6 MB. Never opened with `TOR_PROVIDER=none`: everything under
`Browser/TorBrowser/Tor/` (tor, pluggable transports, geoip: 73.3 MB),
`TorBrowser/Docs`, `updater`, `vulkantest`, `vaapitest`. All 146 bundled font
files are opened.

Reduced roots (`tools/minroot.py`, both start and render the probe page):

| root | system files | what a web page can tell |
|---|---|---|
| R0 = closure plus stat-only files | 405.9 MB, 385 files | reference |
| RminA = R0 minus everything in 6 that had no web-visible effect | 354.8 MB, 306 files | identical to R0 |
| RminB = RminA minus Mesa/LLVM, system FFmpeg and every library no longer reachable through DT_NEEDED | **36.7 MB, 151 files** | no WebGL, no H.264 |

Same batch, interleaved, warm, initialised profile, D-Bus disabled, 5 starts
each (`tools/exp/07-minroot-timing.sh`, other load about 1.2 cores):

| root | first chrome paint | CPU to first paint | PSS at 15 s |
|---|---|---|---|
| R0 | 1.053 (0.930 - 1.207) | 1.336 | 426.6 MB |
| RminA | 0.911 (0.824 - 0.975) | 1.147 | 423.2 MB |
| RminB | 0.896 (0.828 - 1.122) | 1.130 | 357.5 MB |

So the files removed in RminA cost about 0.14 s / 0.19 CPU-s per start, and
Mesa costs 66 MB of memory but no measurable start time when warm.

## 4. Startup timing

Standard configuration: `Browser/firefox --profile <tmpfs>`,
`TOR_PROVIDER=none`, `TOR_SOCKS_IPC_PATH=<stub>`, empty `HOME`, `about:tor`.
"fresh" = empty profile directory at every start; "later" = same profile
again after a clean exit. `tools/exp/04-timing.sh` (rows 1 - 5, one batch),
row 6 was run later under higher load.

| row | n | window mapped | first chrome paint | first content paint | CPU to first paint | processes at paint / at 15 s | PSS sum at 15 s | other load |
|---|---|---|---|---|---|---|---|---|
| warm, fresh | 7 | 1.942 (1.561 - 3.164) | 1.983 (1.598 - 3.248) | 2.460 (1.911 - 3.932) | 2.345 (2.183 - 2.621) | 8 / 12 | 464.5 MB (462.9 - 467.8) | 2.22 (1.14 - 3.14) |
| warm, later | 7 | 1.073 (1.025 - 1.230) | 1.111 (1.071 - 1.273) | 1.386 (1.354 - 1.690) | 1.353 (1.325 - 1.457) | 7 / 12 | 395.5 MB (394.2 - 399.0) | 1.60 (1.54 - 2.55) |
| cold (global drop), later | 5 | 1.990 (1.453 - 4.469) | 2.047 (1.499 - 4.615) | 2.543 (1.759 - 5.026) | 1.522 (1.424 - 2.069) | 7 / 12 | 386.7 MB | 1.40 (0.32 - 2.93) |
| cold (global drop), fresh | 5 | 2.478 (2.395 - 4.939) | 2.535 (2.452 - 5.047) | 2.983 (2.917 - 5.684) | 2.531 (2.418 - 2.649) | 8 / 12 | 455.0 MB | 1.14 (1.12 - 2.24) |
| cold (Tor Browser tree only evicted), later | 5 | 1.343 (1.317 - 1.389) | 1.402 (1.372 - 1.439) | 1.703 (1.670 - 1.780) | 1.408 (1.365 - 1.457) | 7 / 12 | 388.2 MB | 1.09 (0.93 - 1.16) |
| cold (Tor Browser tree and system closure evicted), later | 5 | 1.536 (1.431 - 1.636) | 1.584 (1.486 - 1.690) | 1.887 (1.864 - 1.987) | 1.356 (1.301 - 1.441) | 7 / 12 | 389.0 MB | 2.92 (2.89 - 2.93) |

Reading the table:

* First chrome paint follows the window map by 35 - 60 ms; the home page
  content follows 0.3 - 0.5 s after that.
* Later the same day, under lighter load, the same "warm, later" start
  measured 0.894 s (0.840 - 0.953) to first paint and 1.168 CPU-s (section 2),
  and 0.87 - 1.03 s / 1.0 - 1.1 CPU-s in section 5. Treat **0.9 - 1.1 s and
  1.0 - 1.35 CPU-seconds** as the range for a warm later start on this
  machine. A truly idle machine was not available.
* CPU time to first paint is larger than wall time: startup is parallel
  (about 1.2 cores on average).
* Total CPU at 15 s: 2.9 s (later), 4.7 s (fresh). Peak memory charged to the
  browser's memory cgroup: 239 MB warm later, 363 MB warm fresh (page cache
  included when cold: 485 - 615 MB).
* PSS in this table is on the full Ubuntu system, where libc, GTK etc. are
  shared with other users' processes. In the copied root of section 3, where
  nothing is shared, the same start is 423 - 427 MB; that is the better
  estimate for a VM that runs only the browser. Xvfb adds 48 MB.
* PSS split (warm later): anonymous 204 MB, file-backed 169 MB, shmem 23 MB;
  parent process 228 - 234 MB, two content processes 42 MB each, the rest
  5 - 16 MB each.

## 5. First-run costs and pre-seeding

`tools/exp/05-preseed.sh`, `tools/exp/08-seed-compare.sh`,
`tools/profile_diff.py`; details in `results/`.

What the first run creates (`results/first-run-profile-files.txt`,
`results/first-run-home-files.txt`): a 31.7 MB profile, of which
`startupCache/` is 17.3 MB (`scriptCache.bin` 12.6 MB,
`startupCache.8.little` 3.7 MB, `scriptCache-child.bin` 0.9 MB,
`webext.sc.lz4`, `urlCache.bin`), `places.sqlite` and `favicons.sqlite`
5.2 MB each, the NoScript XPI copied from `distribution/extensions/` 0.9 MB;
and in `HOME` the fontconfig cache for the bundled fonts (299 kB) and a Mesa
shader cache (1.3 MB index).

Is a pre-seeded first start as fast as a later start? Interleaved batch,
warm, 5 starts each, other load 2.8 - 3.0 cores; every start got a pristine
copy of its profile:

| start | first chrome paint | CPU to first paint | total CPU at 15 s | PSS at 15 s |
|---|---|---|---|---|
| fresh (empty profile, empty HOME) | 1.819 (1.481 - 1.930) | 1.820 | 3.659 | 466.6 MB |
| seed1 = profile after one 45 s run and clean exit, plus that run's HOME | 0.872 (0.849 - 1.042) | 1.018 | 2.194 | 400.6 MB |
| seed2 = seed1 after one more run | 1.028 (1.018 - 1.132) | 1.096 | 2.287 | 399.6 MB |
| later = profile after dozens of runs | 1.012 (0.961 - 1.101) | 0.994 | 2.129 | 400.0 MB |

**Yes**: one seeding run is enough; seed1, seed2 and "later" are within noise
of each other, and all are about 0.8 - 0.9 s and 0.8 CPU-s ahead of a fresh
start.

What invalidates the seed (5 starts each, each from a pristine copy of
seed1; not interleaved with the table above, other load 1.7 - 2.8):

| change | first chrome paint | CPU to first paint | effect |
|---|---|---|---|
| none: same profile path, same install path | 0.874 | 1.065 | reference; only the script caches are refreshed |
| profile at a different path, mtimes kept (`cp -a`) | 0.982 | 1.154 | `addonStartup.json.lz4` is rewritten (it stores the absolute profile path); about 0.09 CPU-s |
| same, mtimes not kept (`cp -r`) | 0.946 | 1.162 | no further effect |
| same, plus pre-seeded `HOME` (fontconfig cache) | 0.904 | 1.059 | about 0.1 CPU-s saved |
| install tree with every mtime changed, at the same path (bind mount) | 0.940 | 1.118 | **no** invalidation |
| **install tree at a different path** (same files, bind mount) | 1.237 | 1.471 | `compatibility.ini` is rewritten and the startup cache rebuilt: +0.3 - 0.4 CPU-s, +25 MB PSS |
| install on read-only squashfs at a different path | 1.403 | 1.460 | same as "different path" |
| squashfs, second to fifth start with the same profile | 1.056 (n=5, first included) | 1.076 | read-only media as such is fine |

`compatibility.ini` records `LastVersion=153.9.0_20261207140000/20261207140000`,
`LastTorBrowserVersion`, `LastOSABI`, `LastPlatformDir` and `LastAppDir` (the
absolute install path). So the seed must be made with the browser at its
final path. That a different build ID also invalidates it follows from the
`LastVersion` field but could not be tested: no second build was available,
and faking one does not work. Editing `BuildID=` in `application.ini` and
`platform.ini` of a copy bind-mounted at the install path (3 starts,
interleaved with an unedited copy, logs `p9-buildid-*`) changed nothing:
content processes were still started with `-parentBuildID 20261207140000`,
`compatibility.ini` kept its `LastVersion`, and first paint / CPU were the same
(1.02 s / 1.30 vs 0.92 s / 1.20, n=3 each, inside the spread). The build ID
is compiled into the binaries.
A seed copied while the browser was running or after `SIGTERM` contains a
stale `lock` symlink (`127.0.0.1:+<pid>`) and `.parentlock`; they are also left
behind by a clean exit and were deleted from every seed used here.

Per-profile random identifiers. Three profiles were created identically
(`freshA/B/C`) and compared key by key; these values differed in all three
(`results/profile-diff.txt`):

| file | value |
|---|---|
| `prefs.js` | `extensions.webextensions.uuids`: one UUID for NoScript and one for the default theme (the NoScript one is the host of its `moz-extension://` URLs) |
| `prefs.js` | `nimbus.profileId` (UUID) |
| `prefs.js` | `toolkit.profiles.storeID` (8 hex digits; also the name of `<storeID>.sqlite`) |
| `extensions.json` | `syncGUID` of each of the 5 add-on records; also the absolute profile path |
| `addonStartup.json.lz4` | the NoScript UUID again (`persistentListeners`); absolute profile path |
| `startupCache/webext.sc.lz4` | the NoScript UUID |
| `storage.sqlite`, directory `storage/default/moz-extension+++<UUID>^userContextId=4294967295/` | the NoScript UUID |
| `places.sqlite` | `guid` of 9 bookmark rows and 8 place rows (12 random characters each) |

Also different, but timestamps rather than identifiers: `times.json`,
several `prefs.js` values, `favicons.sqlite` expiry times,
`datareporting/glean/db/data.safe.bin` (its client ids are the fixed dummies
`beefbeef-...` / `b0bacafe-...`), `storage/permanent/chrome/.metadata-v2`,
`urlCache.bin` (6 bytes). `extensions.json` additionally lists NoScript's
locales in a different order each time. `prefs.js` also stores the SOCKS
endpoint that was in the environment. 20 of the 35 files common to all three
profiles were byte-identical.

One behavioural difference of a first run was seen but not investigated: with
an empty profile, the script of the page given on the command line did not
run (the probe page was fetched and rendered, but sent no report, 3 of 3
starts); with an initialised profile it ran in every one of more than 40
starts.

Not examined: whether any of these identifiers can be read by a web page.
A seed shared by many users gives all of them the same values; a seed made
per VM instance does not.

## 6. What is not needed

`tools/exp/06-removal.sh`: for each row a hard-linked copy of the closure root
R0 with the named files deleted, the browser started in it with an initialised
profile and `tools/probe-page.html` as its page (served through the SOCKS
stub). `tools/exp/06-summarise.py` compares with four starts in the unmodified
root: started or not, new stderr lines, pixel difference of the screenshot,
and every value the page reported (window and screen size, languages, time
zone, UA, widths of a test string in 44 font families, WebGL, codec support,
AudioContext, media queries, system colours, form control sizes,
`measureText`). Full output: `results/removal-summary.txt`,
`results/removal-results.json`; the reference values:
`results/web-visible-baseline.json`.

Breaks startup:

| removed | result |
|---|---|
| `libasound.so.2` | `XPCOMGlueLoad error ... libxul.so: libasound.so.2: cannot open shared object file` (DT_NEEDED of libxul) |
| `libdbus-1.so.3` | same error for `libmozgtk.so` |
| `libatk-bridge-2.0.so.0`, `libatspi.so.0` | same error (needed by libgtk-3) |
| `/proc` not mounted | `Couldn't find the application directory.` |

Starts, with a warning on stderr, nothing web-visible changed:

| removed | warning |
|---|---|
| `dbus-launch`, `dbus-daemon`, D-Bus config | GLib: `Failed to create DBus proxy for org.a11y.Bus: Failed to execute child process "dbus-launch"` |
| `/var/lib/dbus/machine-id`, `/etc/machine-id` | `... Cannot spawn a message bus without a machine-id` |
| all of D-Bus plus `DBUS_SESSION_BUS_ADDRESS=disabled:` | `... Unknown or unsupported transport "disabled"` |
| passwd without an entry for the user; no passwd, group, nsswitch.conf at all | only the D-Bus autolaunch warning |
| `/etc/fonts`, `/usr/share/fontconfig` | `Fontconfig error: Cannot load default config file`; 5,784 pixels differ, all in the tab title and URL bar text; the page area is pixel-identical |
| locale data, with `LANG=en_US.UTF-8` set | Gtk: `Locale not supported by C library. Using the fallback 'C' locale.` |

Starts, no warning, nothing web-visible changed: ALSA configuration; GSettings schemas; GIO modules; icon themes and pixmaps;
gdk-pixbuf loaders; `/etc/gtk-3.0/settings.ini` and the GTK immodules cache
(59,684 pixels differ, all within the browser chrome, screen rows 0 - 84 =
tab strip and toolbar; `settings.ini` names the GTK theme, which is presumably
why; page area identical);
locale data and gconv; MIME database and `/etc/mime.types`; `resolv.conf`,
`host.conf`, `nsswitch.conf`; `/etc/localtime` and zoneinfo; `ld.so.cache`;
`os-release`; `/etc/xdg`; system fonts and their fontconfig cache; sysfs not
mounted. "Nothing web-visible" is what the probe page of this directory asks
about; a person sees more: without the icon themes, the SVG loader and the
MIME database the file chooser has no or broken icons and does not name file
types (`guest/rootfs/README.md`, "What the traces did not show").

**Sound was not covered by these runs.** Without the PulseAudio client
libraries the probe page reported the same values, but there was no sound
server in the reference either, and the page starts no `AudioContext` after a
click. With a page that does, a browser without a working sound server is
told apart from an ordinary one at once: `AudioContext.resume()` does not
settle and media with a sound track does not play
(`guest/rootfs/README.md`, "Sound").

**Changes what a web page sees (fingerprint):**

| removed | change |
|---|---|
| Mesa: `libGL*`, `libEGL*`, `libgallium*`, `libLLVM*`, DRI | `canvas.getContext("webgl")` returns null (was WebGL 1.0, vendor/renderer "Mozilla") |
| system FFmpeg: `libavcodec`, `libavutil`, `libswresample` (also happens when `libdrm.so.2` is missing, because libavutil links it) | H.264 gone: `canPlayType('video/mp4; codecs="avc1.42E01E"')` "probably" -> "", `MediaSource.isTypeSupported` true -> false, `mediaCapabilities` supported true -> false. AAC, and FLAC, MP3 and Opus in MP4, gone as well, but not at the first question (below). VP8/9, AV1, Vorbis, and FLAC and Opus in Ogg and WebM unchanged |

An earlier version of this table called AAC and FLAC unchanged. The probe page
asked once, right after it had loaded, and that is the one moment at which the
answer is still wrong. Repeated in the lean image's root, which has no system
FFmpeg, with the same questions asked at once, after 5 s and after 30 s: the
first page of a session got "probably" / true for AAC at once (FLAC in MP4:
"probably" in one run, "" in the other), and "" / false for both after 5 s and
after 30 s; the same page loaded again got "" / false at once. With FFmpeg all
answers are "probably" / true at all three times. So the browser seems to
assume these decoders until it has first started the process that has them
(not looked up in its source); a browser without FFmpeg lacks both. Asked for
more types half a minute after it had loaded, the newer probe page
(`guest/rootfs/tools/probe-page.html`) found MP3 and Opus in MP4 gone, too.

Other observations relevant to fingerprinting:

* The reported window is 1400x900 (`innerWidth/Height`, `outerWidth/Height`
  and `screen.*` all equal) because the X screen is 1920x1080. A smaller
  screen gives a different size; the launcher must offer at least that much.
* System fonts are not visible to pages: every family that is not bundled
  measured exactly like the fallback, with or without system fonts installed.
* Font measurements taken in the first moments after a start were not
  reproducible between identical starts (all 44 family widths and 4 of 5
  `measureText` results differed between the four reference starts); the same
  measurements 3.5 s later were identical in every run. This is the browser's lazy fallback-font
  resolution, not the environment, and is why the comparison uses the late
  values.
* The probe does not read canvas pixels, play media or open GTK dialogs. A
  difference in glyph rasterisation of page content would show up as a pixel
  difference in the page area of the screenshot; there was none in any
  variant.
* xdg-desktop-portal is not installed in this container and was never
  contacted (no session bus). The file chooser was not exercised.
* `/dev/shm` is only stat'ed (strace); shared memory comes from
  `memfd_create`. A variant without `/dev/shm` was not run cleanly and is not
  claimed.
* `navigator.hardwareConcurrency` reported 4 on a 4-CPU machine, with and
  without sysfs, so nothing can be said about whether it is spoofed.

No browser preference was changed in any experiment.

## How to reproduce

    tools/setup.sh                 # user, unpack, bind mount, compile xwatch/xclose
    tools/exp/01-external-tor.sh   # section 1
    tools/exp/04-timing.sh         # section 4; creates the "later" profile the others use
    tools/exp/03-closure.sh        # section 3, writes closure-*.txt and builds roots/R0
    tools/exp/02-launch-path.sh    # section 2
    tools/exp/05-preseed.sh        # section 5 (PARTS="A B C" selects parts)
    tools/exp/08-seed-compare.sh   # section 5, interleaved tables
    tools/exp/06-removal.sh && python3 tools/exp/06-summarise.py   # section 6
    tools/exp/07-minroot-timing.sh # reduced roots

Everything needs root (cgroups, mount namespaces, `setuid` to the browser
user). Paths come from environment variables with defaults:
`TBPROBE_BUILD` (build and log directory), `TBPROBE_MOUNT` (`/opt/tbprobe`),
`TBPROBE_INSTALL`, `TBPROBE_LOGS`, `TBPROBE_USER` (`tbuser`),
`TBPROBE_RUNBASE` (`/dev/shm/tbprobe-run`). A single start:

    python3 tools/tbprobe.py run --label demo --socks unix \
        --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ --quit-gracefully

writes `result.json`, `xwatch.log`, `browser.out`, `socks.jsonl` and a
screenshot to `$TBPROBE_LOGS/demo/`.

This track installed no packages. The tools call `Xvfb`, `strace`,
`xwininfo`/`xprop`, ImageMagick (`import`, `compare`, `convert`), `readelf`,
`dpkg`, `mount`, `setpriv`, `gcc` with the libX11 headers, and `mksquashfs`;
all were already in the container (the single `apt-get install` recorded in
`/var/log/apt/history.log`, at 19:47 UTC and not issued by this track, lists
among others
`xvfb strace x11-utils x11-apps xdotool imagemagick libx11-dev binutils
dbus-x11 libasound2t64 squashfs-tools`). `dbus-launch` comes from `dbus-x11`;
on a system without that package the autolaunch described in 2 cannot happen.

What the setup changes on the machine: a user `tbuser`; a bind mount of the
build directory at `/opt/tbprobe` in the global mount namespace (the build
directory lay below a directory of mode 0700, so the browser user could not
reach it otherwise; undo with `umount /opt/tbprobe`); per-run cgroups `tbprobe-*` (removed after
each run). The cold rows of `04-timing.sh` drop the page cache of the whole
machine ten times.

## Files

| path | what |
|---|---|
| `closure-files.txt`, `closure-packages.txt`, `closure-missing.txt`, `closure-sockets.txt`, `closure-summary.json` | section 3 |
| `results/timing-summary.json` | median/min/max of every metric for every timed row |
| `results/removal-summary.txt`, `results/removal-results.json`, `results/web-visible-baseline.json` | section 6 |
| `results/profile-diff.txt`, `results/first-run-*.txt` | section 5 |
| `tools/tbprobe.py` | the harness: Xvfb, stubs, cgroups, cache drop, strace, pivot_root, timing, memory |
| `tools/xwatch.c`, `tools/xclose.c` | X event/paint watcher; clean-quit helper |
| `tools/socks5_logger.py`, `tools/fake_controlport.py` | logging SOCKS5 and control-port stubs |
| `tools/closure.py`, `tools/mkroot.py`, `tools/minroot.py` | strace -> file lists -> root directory -> reduced roots |
| `tools/profile_diff.py` | key-level diff of profiles (prefs, JSON, mozLz4, SQLite) |
| `tools/probe-page.html` | the page that reports web-visible values |
| `tools/agg.py`, `tools/exp/*` | aggregation and the experiment scripts |

## Known limits

* Native container under Xvfb, shared host. No Qubes GUI agent, no qrexec, no
  Xen; absolute times will differ there. No measurement on an idle machine.
* `tools/setup.sh` was syntax-checked but not run from scratch; its steps
  were done by hand in the same order.
* 5 - 7 repeats per row; rows from different batches differ by up to 20 % for
  the same configuration.
* The stubs are not tor: real circuit isolation, onion services, the control
  protocol beyond `AUTHENTICATE`/`SETEVENTS`/`GETINFO`, and bootstrap time were
  not exercised. `TOR_CONTROL_COOKIE_AUTH_FILE` and `TOR_TRANSPROXY` were not
  run.
* The closure covers start plus 25 s on `about:tor`. Playing media, WebGL
  content, downloads, printing, file dialogs and the PDF viewer may open
  further files (the removal experiment did exercise WebGL and codec queries
  on the probe page, inside the closure root).
* "A different build ID invalidates the seed" is inferred from
  `compatibility.ini`; it was not observed (section 5).
