# guest/rootfs: root file system of the qtb guest

This component builds the two stages it owns (DESIGN.md section 11) and
assembles the image from all stages:

| Output | Content |
|---|---|
| `$QTB_BUILD/stage/10-base` | pruned Debian trixie root: the files Tor Browser, the X server and the Qubes agents use, users and groups, busybox as `/bin/sh` |
| `$QTB_BUILD/stage/50-tb` | Tor Browser 16.0.4 at `/opt/tor-browser`, the profile seed, `/home/user`, `/etc/qtb/browser.cmd`, `browser.env`, `prefetch.list` |
| `$QTB_BUILD/out/qtb-root.img` | erofs image of all stages, with `.manifest` and `.files` next to it |
| `$QTB_BUILD/out/qtb-root-lean.img` | the `QTB_LEAN=1` variant: no Mesa llvmpipe, no system FFmpeg |

Everything below was measured on the build machine: an Ubuntu 24.04 container,
kernel 6.18, 4 cores, 15 GB of RAM, no swap, no KVM, shared with other builds.
"Native" means: the real browser on that kernel, displayed on a host Xvfb, no
virtualisation. Nothing here was run on Qubes, and under Xen in QEMU only what
"Known limits" names.

## Building

    sudo ./build.sh                # everything, default variant
    sudo QTB_LEAN=1 ./build.sh trace base seed stage image prefetch
    sudo ./mkimage.sh              # only merge the stages and write the image
    sudo QTB_LEAN=1 ./mkimage.sh   # the same for the lean image
    sudo ./build.sh clean

`build.sh` runs these steps; each can be named on the command line:

| Step | Script | What it does |
|---|---|---|
| `pool` | `steps/10-pool.sh` | debootstrap + apt: signature-verified Debian trixie tree with every package the image may draw from |
| `tb` | `steps/20-tb-install.sh` | verifies and unpacks the Tor Browser tarball, removes `TorBrowser/Tor`, adds the policy file |
| `trace` | `steps/30-trace.sh` | four traced runs of the browser inside the pool, one of them a session of some minutes with every dialog |
| `base` | `steps/40-base.sh` | stage `10-base` from the traces, path and package lists and fixed files |
| `seed` | `steps/50-seed.sh` | fetches and verifies SecureDrop's onion alias rules; profile seed: two clean runs in the pruned root, then the scrub |
| `stage` | `steps/60-stage-tb.sh` | stage `50-tb` |
| `image` | `mkimage.sh` | merges all stages, checks them, writes the image |
| `prefetch` | `steps/70-prefetch.sh` | traced cold start from the image, `prefetch.list`, stage and image once more |

Needs root (debootstrap, mount namespaces, ownership) and, on the build
machine: `debootstrap`, `debian-archive-keyring`, `gpgv`, `python3`, `strace`,
`Xvfb`, `xdotool`, `openbox` (a window manager gives the dialogs of the traced
session their focus), `xwd`, ImageMagick `convert`, `curl`, `openssl`, `gcc`
with the Xlib headers (the X watcher of `docs/tb-probe/tools` is compiled on
first use), `flock`, a cgroup2 mount (`/sys/fs/cgroup/unified` unless
`QTB_CGROUP2` names another), and a kernel with erofs, overlayfs and loop
devices. Network access is needed by the `pool` step (Debian mirrors) and,
unless `QTB_ONION_ALIASES` says otherwise, by the `seed` step (three files,
3.5 KB together, from `securedrop.org`). The Tor Browser tarball, its
signature and the signing key are expected in `$QTB_DL`; `../../fetch.sh` puts
them there. Two of the measurements
(`tests/bench-compress.sh`, `tests/memory-limit.sh`) also need the version 1
`blkio` and `memory` cgroup controllers (`/sys/fs/cgroup/blkio` and
`/sys/fs/cgroup/memory`, or `QTB_CGROUP_BLKIO` and `QTB_CGROUP_MEMORY`), and
the stock browser of `tests/probe-parity.sh` needs `pulseaudio`, GTK 3
(`libgtk-3-0t64` on Ubuntu 24.04) and an Xvfb that offers GLX; the build needs
none of them.

Environment: `QTB_BUILD`, `QTB_DL`, `QTB_REFS` (DESIGN.md section 11);
`QTB_LEAN=1`; for the `seed` step and the checks of what it made:

| `QTB_ONION_ALIASES` | Meaning |
|---|---|
| unset or `1` | fetch the current onion alias rules; if that is impossible the step fails, before the seeding runs, and names the other two values |
| `cached` | use the rule set the last build left in `$QTB_DL/onion-aliases`, without network; its signature is verified again |
| `0` | no rules: the seed is left as the seeding runs made it, with a warning; `*.securedrop.tor.onion` names then do not work in a preloaded browser |

For `mkimage.sh` and the two image steps of `build.sh`:

| Variable | Meaning |
|---|---|
| `QTB_EROFS_COMPRESS` | compression of the image: unset or `none` (default), or an argument of `mkfs.erofs -z`, e.g. `lz4hc` or `zstd` (the two the guest kernel can read; "Compression" below) |
| `QTB_IMAGE_SIZES=1` | also write the manifest lines `size-with none/lz4hc/zstd` (three more `mkfs.erofs` runs) |
| `QTB_STAGE_LOCK_TIMEOUT` | seconds to wait for the stage lock, default 300 ("Stage lock" below) |

`build.sh` prints the wall time of each step and keeps it in
`$QTB_BUILD/rootfs/logs/steps-<variant>.txt`. Those of a build that started in an
empty `$QTB_BUILD` (2026-12-24, nothing else running):

| Step | Seconds | |
|---|---|---|
| `pool` | 94 | debootstrap and apt download the packages (326) |
| `tb` | 11 | signature check and unpacking |
| `trace` | 409 | four traced runs, the session alone about 5 minutes; 405 for lean |
| `base` | 1 | |
| `seed` | 95 | two runs of 45 s |
| `stage` | 0 | |
| `image` | 7 | |
| `prefetch` | 17 | one traced cold start |
| `image-with-prefetch` | 7 | stage `50-tb` again with the list, image again |

That was the whole project from its downloads and clones, by the `build.sh` at
the top of the repository, with nothing given but `QTB_BUILD` and in the
environment that `sudo` leaves: the default image, then the lean one. Both base
stages have the same content hash as the main build tree's, from another
download of the pool and other traced runs, and so have the stages of the
other components; the prefetch lists name the same files. The images differ
in stage `50-tb` only: every build makes its own profile seed (caches, times
and identifiers, and once the mode of `/home/user/.cache`). `build.sh clean`
afterwards removed this component's tree, stages and images and left the other
components' stages alone.

### Layout

    build.sh  mkimage.sh
    lib/common.sh            paths, versions, helpers shared by all scripts
    config/                  package lists, base-paths.txt and exclusions, fixed /etc files, policy,
                             browser.cmd/.env, the GUI agent's pointer names, masks of the variants and controls
    steps/                   the build steps
    tools/tbrun.py           starts the browser the way the guest does and records the start
    tools/closure.py         strace log -> files requested, read, missing; pruning check
    tools/elfdeps.py         DT_NEEDED resolution inside a tree
    tools/mkbase.py          builds stage 10-base
    tools/scrub.py           per-profile identifiers: list, find, remove
    tools/onion_aliases.py   fetches, verifies and writes the seed's onion alias rules
    tools/ovlmerge.py        applies an overlay upper directory to a plain tree
    tools/imgtree.py         merge of the stages, checks, timestamps, listing
    tools/mkprefetch.py      prefetch.list from a traced cold start
    tools/readlist.py        what qtb-init's warmer does, timed
    tools/memsample.py       memory of the browser's processes and of its memory cgroup
    tools/memreport.py       tables for tests/memory-limit.sh
    tools/probe-urls.py, open-tabs.sh    several tabs, each a site of its own
    tools/imgpkgs.py         which Debian packages the image's files come from
    tools/probe-page.html, probe-input.sh    the probe page and the user it needs
    tools/probecmp.py        reads and compares reports of the probe page
    tests/guest-probe.py     the probe page in the whole guest, for tests/probe-parity.sh
    tools/stockrun.sh        the reference: the tarball's browser on an ordinary desktop
    tools/ui-page.html, ui-exercise.sh    a session: downloads, dialogs, printing, menus, about: pages
    tools/audio-page.html, audio-use.sh   sound after a click, and the processes behind it
    tools/usecheck.py        pointers, icons, file types, sound server and policy in a finished root
    tools/summarize.py       median and range over runs
    tools/socks_gate.py, open-url.sh    helpers of the runs
    tools/socks_live.py      lets a test's browser reach one real host (tests/alias-live.sh)
    tests/                   see "Tests"
    manifests/               package and tarball manifests of the build described here

## Package pool

`steps/10-pool.sh` makes a Debian trixie (13.8) root with `debootstrap
--variant=minbase` and installs `config/pool-packages.txt` plus, when it
exists, `$QTB_BUILD/stage/20-agents.pkgs` with apt, without Recommends.
debootstrap verified the Release file with the Debian archive keyring ("Valid
Release signature (key id 4CB50190207B4758A3F73A796ED0E7B82643E131)"); apt
verifies the three suites it uses (trixie, trixie-updates, trixie-security).
The script then compares the SHA-256 of every downloaded `.deb` with the
signed package index and fails on a mismatch. One package that others only
recommend is asked for by name, because users miss it: `librsvg2-common`
("What the traces did not show").

* 326 packages; `manifests/pool-manifest.txt` has name, version, architecture
  and SHA-256 of each `.deb`.
* The pool is only a source of files. 195 of its packages have at least one
  file in the default image (1383 files, 362.9 MiB), 143 in the lean image
  (1327 files, 90.8 MiB); the descriptions of the file types, made in the pool
  when it was installed, come on top (2.4 MiB):
  `manifests/image-packages-default.txt` and `-lean.txt`.
* If `20-agents.pkgs` appears or changes after the pool was built,
  `steps/40-base.sh` updates the pool first. Without it the build works and
  says that only the X server packages of `config/base-packages.txt` are
  included.

The largest contributions to the default image:

| Package | Version | MiB |
|---|---|---|
| libllvm19 (llvmpipe's compiler) | 1:19.1.7-3+b1 | 123.7 |
| mesa-libgallium | 25.0.7-2+deb13u1 | 40.6 |
| libz3-4 (needed by libLLVM) | 4.13.3-1 | 26.5 |
| libavcodec61 | 7:7.1.6-0+deb13u1 | 16.1 |
| libx265-215, libcodec2-1.2, libsvtav1enc2, libaom3 and 45 more libraries only libavcodec needs | | 78 |
| adwaita-icon-theme (pointers and icons) | 48.1-1 | 12.6 |
| libgtk-3-0t64 | 3.24.49-3 | 9.2 |
| xserver-xorg-core (without its GLX module) | 2:21.1.16-1.3+deb13u4 | 3.4 |
| libc6 | 2.41-12+deb13u6 | 3.2 |
| busybox-static | 1:1.37.0-6+b9 | 1.9 |

## Tor Browser

* `tor-browser-linux-x86_64-16.0.4.tar.xz`, SHA-256
  `8c2a2a21b697264e5e6fdd9d0646429db14672d2c0d0b4dae3b5c93dca121855`,
  signature checked with gpgv against the Tor Browser Developers key
  (primary `EF6E286DDA85EA2A4BA7DE684E2C6E8793298290`); Firefox 153.9.0,
  build id 20261207140000 (`manifests/tb-manifest.txt`).
* Installed at `/opt/tor-browser`, so the launcher path is
  `/opt/tor-browser/Browser/firefox.real`. `Browser/TorBrowser/Tor` is
  removed. No upstream file is changed; one file is added,
  `Browser/distribution/policies.json` (below).
* `/etc/qtb/browser.cmd` is `/opt/tor-browser/Browser` and `./firefox.real`,
  nothing else. **No `--profile` argument**: with the install read-only and
  only `TorBrowser/Data` writable, the browser selects the portable profile
  `TorBrowser/Data/Browser/profile.default` by itself. One start with and one
  without `--profile` wrote the same files, neither touched the `profiles.ini`
  the tarball ships or created an `installs.ini`, and the argument bought no
  time (window after 1.22 s without, 1.26 s with). Without it the browser runs
  exactly as upstream's launcher would start it.
* `/etc/qtb/browser.env` has one line, `GSETTINGS_BACKEND=memory`. Upstream's
  `start-tor-browser` script exports it (`docs/tb-probe`), and `qtb-session`
  executes `firefox.real` without that script, so the image supplies it.
* The tarball's `Browser/.config/gtk-3.0/settings.ini` (no "recent files"
  list) is copied to `/home/user/.config/gtk-3.0/`: upstream's script sets
  `HOME` to the `Browser` directory so that GTK finds it; here `HOME` is
  `/home/user`.

### Updates are disabled, and how that was proven

Updates are disabled by policy (DESIGN.md section 5): `DisableAppUpdate`
for the browser, and `ExtensionUpdate` false for the bundled NoScript. The
image is read-only and every session starts from the same seed, so an
update would be fetched again in every session, into the tmpfs profile.
Updating means rebuilding the image; **an image must not be kept past the
next Tor Browser release**, because nothing in a session will say that it
is out of date. The policy is the one file this component adds to the
browser tree, `Browser/distribution/policies.json` (`config/policies.json`):

    {"policies": {"DisableAppUpdate": true, "ExtensionUpdate": false, "DefaultSerialGuardSetting": 3}}

The third line has nothing to do with updates; it undoes a side effect
("What else an active policy changes" below).

* The update service of 16.0 considers itself disabled in three cases
  (`UpdateServiceStub.sys.mjs` in the shipped `omni.ja`): the policy forbids
  `appUpdate`, a testing pref that is honoured only under automation, or a
  packaged-app build. So the policy is the supported switch.
* `ExtensionUpdate: false` locks `extensions.update.enabled` to false
  (`Policies.sys.mjs`).
* The policy engine reads the file in the application's `distribution`
  directory although Tor Browser is built without system-wide policies.

`tests/update-check.sh` (native, pruned root, SOCKS stub that logs every
request's target and refuses it, `app.update.log` on, 75 s per run; the
browser's update timers first fire 30 s after start):

| Run | Targets the stub saw | Update service |
|---|---|---|
| new profile, image layout (read-only install), policy | `securedrop.org:443` at 0 s | "Current UpdateService status: disabled" |
| control: new profile, writable install owned by the user, no policy | `securedrop.org:443`, then `dist.torproject.org:443` and `aus1.torproject.org:443` at 29.9 s | active |
| the image's profile seed with every update timer made overdue (an image older than a day), policy | `securedrop.org:443` at 0 s | "... disabled" |
| control: the same without the policy | `securedrop.org:443`, `dist.torproject.org:443` at 30.7 s | (read-only tree) |

`aus1.torproject.org` is the browser's update server, `dist.torproject.org`
the `update_url` of NoScript. With the policy neither is asked for, with a
new profile or with the seed; without it each is. Two details behind the
controls: on the read-only tree *without* the policy the browser's update
check is not sent either, but only because the updater fails to create its
lock file, so that control uses a writable copy; and a seed that is younger
than a day would not check for add-on updates anyway, so the seed's timers
are made overdue.

Run by hand before `ExtensionUpdate` was added: 780 s with a new profile
and `DisableAppUpdate` alone showed `securedrop.org` and NoScript's check
at 29.3 s, nothing else, 2 connections in total.

The request that remains, `securedrop.org:443` at start, is the browser
fetching SecureDrop's onion alias rules ("Onion aliases" below). It is
data, it is upstream behaviour, and it keeps the names current; it was left
alone.

### What else an active policy changes

A browser with any policy file differs from one without in more than the
policies in the file. Found by reading `EnterprisePoliciesParent.sys.mjs`,
`Policies.sys.mjs` and every use of `Services.policies` and `isEnterprise`
in the two `omni.ja`, and the policy names in `libxul.so`; then by comparing
two running browsers preference by preference (5,506 of them, native, 42 s
after the start):

| Effect | Who sees it | |
|---|---|---|
| **Web Serial is switched off** (`dom.webserial.enabled` false on the default branch) unless the file has a serial policy | **every page**: no `navigator.serial`, no `Serial` and `SerialPort` | undone by `DefaultSerialGuardSetting: 3`, "ask", which is what the browser does without a file |
| `extensions.update.enabled` false and locked, the update service "disabled" | the user in the settings | the purpose |
| `browser.policies.applied` true, policy status "active" | `about:policies`, `about:support`, `about:config` | |
| "Your browser is being managed by your organization" in the settings, "Updates disabled by your organization" in the About dialog | the user | true enough: whoever built the image |
| Mozilla's promotions in the interface are not shown; one attribute for the targeting of such messages is set | nobody | Tor Browser has them off anyway |
| the heuristics of DNS over HTTPS answer "policy_without_doh" | nobody | off in Tor Browser; its names go through the SOCKS port |
| `ServiceRequest.getProxySource` fails with a TypeError on this object | an unawaited log call on the path that would bypass a failing proxy | Tor Browser does not take that path |

`isEnterprise` is true with and without the file, because Tor Browser is an
ESR build. In `libxul.so` the policy status decides one more thing, the
process isolation of sites with a just-in-time exception, and only for sites
such a policy names.

With the third line the preferences of the two browsers differ in
`extensions.update.enabled` and `browser.policies.applied` and in nothing
else, and `tests/probe-parity.sh` finds no difference a page can see. The
same test with the old two-line file reports `navigator` and the list of
global interfaces as different, which is its control.

**The alternative, no policy file at all**, was tried: `extensions.update.enabled`
set to false in the profile, and nothing for the browser's own update, which
cannot take its lock on the read-only tree. To a page it is the same
browser. Compared with stock it differs in one preference instead of two,
but the update service stays on: it runs its check, builds the request to
`aus1.torproject.org` and stops only at the lock file, and the About dialog
then claims that "Tor Browser is being updated by another instance". The
guard against the request would be an accident of the file system. The
policy is the switch upstream has for this, so it stays.

## Stage 10-base

The pruned root is found by running the browser, not by reading dependency
lists. `tools/tbrun.py` assembles a root in a mount namespace, enters it
with `pivot_root` (a `chroot` would cost the content sandbox its user
namespaces), drops to uid 1000 and starts the browser with exactly the
environment of DESIGN.md section 5. The display is a host Xvfb
(1920x1080x24) reached through a bind-mounted `/tmp/.X11-unix` and started
with `-extension GLX`, that is without GLX, like the guest's X server
(below; `--server-glx` gives the harness a server with it); the network
namespace is empty; tor is replaced by a stub on
`/run/qtb/socks/socks.sock` that closes every connection, as `qtb-socks`
does before activation.

Four runs are traced with strace inside the pool: first start, second start, a
start that loads the probe page (`tools/probe-page.html`: WebGL, canvas,
fonts, codecs, sound and video after a click), and a session of about five
minutes (`tools/ui-exercise.sh`): downloads of six file types, opening and
saving through the file chooser, colour, date and message dialogs, spelling,
notifications, the PDF viewer, printing to a file and GTK's own print dialog,
all pointer shapes of CSS, menus, side windows, developer tools and 22
`about:` addresses (19 pages, one of them the settings, in four places).
`tools/mkbase.py` then builds the stage from:

| Source | Entries (default / lean) |
|---|---|
| every pool path a traced run opened, executed, mapped or looked up successfully, with the symlinks on the way | 1218 / 1105 |
| the files and directories of `config/base-paths.txt`, sets of which a session needs one or the other member ("What the traces did not show" below) | 1701 not already present: 776 pointers and icons, about 910 descriptions of file types, 15 others |
| whole packages nothing in a browser trace can decide about: `xserver-xorg-core`, `xserver-common`, `xkb-data`, `x11-xkb-utils`, `fontconfig-config` (minus docs and `config/base-exclude.txt`) | 359 |
| the exact paths in `$QTB_BUILD/stage/20-agents.files` (fallback: the packages of `20-agents.pkgs`, whole) | 36 / 42 not already present |
| static busybox and 17 applet links, `/bin/sh` among them (`config/busybox-applets.txt`) | 18 |
| skeleton directories, merged-`/usr` links, `/var/run -> /run` | 28 |
| fixed `/etc/passwd`, `group`, `nsswitch.conf`, `hosts`, `pulse/` | 7 |
| libraries needed by an ELF file above and not yet present | 0 / 2 |

(Counted without parent directories; `<variant>/10-base.files` in the build
tree says for every path why it is there.) Result: 3431 entries, 365.6 MiB
(default); 3326 entries, 93.5 MiB (lean).

Users are those of DESIGN.md section 3 (`root`, `qtbx` 990, `qtbnet` 991,
`user` 1000, group `qubes` 98; `qtbnet` is a member of `qubes` and `qtbx`,
nobody else is in a supplementary group); there is no `shadow`, no `su`, no
PAM. `/etc/ld.so.cache` is generated by `mkimage.sh` for the merged tree.
Every entry belongs to root and none is setuid or setgid; `mkbase.py`,
`40-base.sh`, `mkimage.sh` and `tests/image-check.sh` each check that.

Two things about the trace needed care:

* Calls of sandboxed content processes are trapped by seccomp and answered
  by a broker; strace then prints the system call number as the "result"
  (`openat(...) = 257`). Such lines are not evidence that a file exists, so
  only opens with a resolved path and stats that returned 0 count.
* `tests/closure-check.sh` runs the browser again in the pruned root, the
  session included, and asks for every failed lookup whether the pool would
  have answered it, and for every directory the browser listed whether the
  pool's has more in it: default 0 lost of 471 failed lookups in a start, 584
  with the probe page and 783 in the session, lean 0 of 473, 581 and 777. A
  stage built half-way once showed what the check is for: 15 icon directories
  were "lost" because GTK's icon cache was older than the directories.

### What the traces did not show

Until the last review the traced runs were three starts and a few dialogs
that were opened and closed again. The images had what those
runs touched, and nothing else. A review found the defect by its pointers:
of the pointer shapes only those one run had shown were there. The question
was then put to the browser: the session above, in the old pruned root,
under strace. Of 1,097 lookups that failed, 41 would have succeeded in the
pool:

| Missing | What a user saw |
|---|---|
| 32 names of pointer shapes in `/usr/share/icons/Adwaita/cursors` | the arrow where a hand, a text bar or a resize arrow belongs, in the guest and in dom0, which is told by the GUI agent what the guest shows |
| 5 file type icons (`16x16/mimetypes`) | file chooser without icons |
| `/usr/share/mime/application/octet-stream.xml` (and every other description) | "application/octet-stream type" in the column "Type" |
| `libpulse.so.0` | no sound: next section |

and two defects that were in the pool as well, so that no comparison with it
could show them; the screenshots did: Debian's GTK only *recommends* the
loader for SVG images (`librsvg2-common`), and the pool is installed without
recommended packages. The "new folder" button and the mark on the chosen
colour were "broken image" pictures, folders had an icon of another style.

A trace shows what was needed that day. Where the browser picks one file of a
set, by what a page or a download does, the others go missing without a word.
`config/base-paths.txt` therefore names such sets whole: the cursor directory
(62 names, most of them links, 12.0 MB, of which the animated `wait` and
`progress` are 9.4), Adwaita's icons, the descriptions of the file types,
`mime.types`, the SVG loader, GTK's print modules and the sound server. The
session runs in `tests/closure-check.sh`, and `tools/usecheck.py`, run on the
finished image by `tests/image-check.sh`, checks

* that every pointer in the GUI agent's table (`supported_cursors` in its
  `vmside.c`, 102 names) that Adwaita has is in the image and leads to a
  cursor file. Adwaita has 45 of them; the other 57 are X's old names
  (`gumby`, `sailboat`, ...), and `dnd-copy`, `dnd-link` and `dnd-none`.
  `config/cursor-names.txt` is the list, and with `$QTB_REFS` the check
  compares it with the agent's source;
* that every icon named in GTK's icon cache, every type `mime.cache` can
  answer with, and the SVG loader are there.

What dom0 is told was looked at in the whole guest: `tests/session-check.sh`
starts the image's own init, X server, GUI agent and browser in the rig of
`test/native` and moves the mouse over every pointer shape of CSS. For all 18
shapes that the agent's table has, the GUI daemon's stand-in now gets the
right one; with the image before this change it got 2, text and column resize.
The other shapes of CSS are not in the agent's table (`help`, `not-allowed`,
`grab`, `copy`, `alias`, `move`, `zoom-in` and `zoom-out`, the two diagonal
double arrows and some more), or are animated, `wait` and `progress`: there
the agent sends dom0 a message for every picture of the animation, and all of
them say "default". For those dom0 shows its arrow. That is the upstream
agent's behaviour, and nothing in the image can change it.

Looked for and found not to matter: iconv modules, locale data, GIO modules
and Compose tables (glibc's and GTK's built-in ones serve; the pool has the
same). Not in the image and not in the pool, so missing for a user, too:

* input methods for Chinese, Japanese, Korean and others: no `ibus` or
  `fcitx`, no GTK module for them. Text in these scripts is shown, but can
  only be pasted. (GTK has Compose sequences of its own; none was typed in
  a test);
* `libcanberra` (event sounds), a list of programs to open a file with
  (`/usr/share/applications`), a preview of a print job outside the browser;
* printers: GTK's module for them is there, a print service is not. "Save to
  PDF" writes its file; GTK's own dialog opens and offers "Print to File".

### Sound

Without a sound server a page can tell the browser from an ordinary one
after any click: the promise of `AudioContext.resume()` never settles, and
media with a sound track does not play; pages that wait for either stand
still. The image therefore has a sound server that plays into nothing
(DESIGN.md section 5): PulseAudio 17.0 with two modules, `module-null-sink` and
`module-native-protocol-unix`. A null sink consumes samples by a timer at
the speed of a sound card.

* **Nothing starts it before a page opens an audio device.** The browser is
  a client of `libpulse`, whose `client.conf` (`config/base-files/etc/pulse/`)
  says `autospawn = yes`: the library itself executes the server when it
  finds none. No unit, no process and no line of `qtb-init` belongs to it. A
  preloaded browser on about:tor has none. (Creating an `AudioContext` is
  enough to start it; that needs no click, only the sound does.)
* It runs as uid 1000 like the browser that started it: no D-Bus, no udev, no
  real-time scheduling or raised priority, no hardware modules, no loading of
  modules after its start, no shared memory with the clients, no log. It
  listens on a socket in a directory under `/tmp` that is open to uid 1000 only,
  and writes that directory's name and a cookie into
  `/home/user/.config/pulse`, which is on the overlay.
* It ends by itself 20 s after its last client. When the session ends it
  goes with the guest: `qtb-session` adopts it when it detaches and takes no
  notice of it, and `qtb-init` powers off when the browser has ended.
  `tests/session-check.sh` closes the browser in the middle of a sound: the
  guest was gone after 0.17 s, as without sound.
* `norewinds=1` for the null sink: without it the sink takes samples in
  blocks of 2 s, and `resume()` settled after 1.4 to 2.0 s instead of
  0.02 to 0.1.

`tests/audio-check.sh`, native, pruned roots of both variants, 4 runs:

| | |
|---|---|
| servers after 12 s on about:tor, and after a page without sound | 0, 0 |
| first click on a page that opens an `AudioContext`: `resume()` settles after | 67 to 100 ms (server start included) |
| second click, server running | 17 to 67 ms |
| click after the server was killed | 83 ms, a new server |
| click in a second browser started after the first had ended | 17 to 33 ms |
| clock of the context against the page's, over 10 s | 0.995 to 1.002 |
| the server: Pss, threads, CPU in 10 s without sound | 3.1 to 3.2 MiB, 2, 0 to 0.02 s |
| control: the server's program hidden | `resume()` unsettled after 15 s, clock at 0 |

What it costs: 4.2 MiB in the default image, 8.5 in the lean one (where
`libsndfile`'s codecs are not there for FFmpeg already), and, at every start
of the browser, the loading of `libpulse.so.0` (1.6 to 3.0 ms, warm), which a
stock browser does as well. There is no question of a microphone: Tor Browser
has no `navigator.mediaDevices`, here and in stock.

Not provided: anything audible. A sound that should be heard needs an audio
qube and Qubes' PulseAudio module in place of the null sink.

### The X server's GLX module is not shipped

`/usr/lib/xorg/modules/extensions/libglx.so` (0.3 MiB, package
`xserver-xorg-core`) is excluded in `config/base-exclude.txt`, in both
variants; guest/agents' `qubes-run-xorg` disables the `glx` module when the
file is absent. In the server the module would load Mesa and LLVM a second
time, for an extension nothing in the guest needs: the browser renders WebGL
inside its own processes, through EGL and llvmpipe.

What else left with it was found by asking the browser, not the package
lists. `libglx.so` needs one library, `libGL.so.1`, and the browser opens
that itself, so it stays. But the browser's start-up graphics probe
(`glxtest`) asks the X server for GLX, and when the server has it, loads
three more files, which the earlier base (traced against a server with GLX)
therefore contained. The traced runs now use a server without GLX, and
these are no longer read by anything:

| No longer in stage `10-base` | Bytes | default | lean |
|---|---|---|---|
| `usr/lib/xorg/modules/extensions/libglx.so` | 302,312 | removed | removed |
| `usr/lib/x86_64-linux-gnu/libGLX_mesa.so.0.0.0` (+ link) | 446,776 | removed | was not there |
| `usr/lib/x86_64-linux-gnu/libxcb-glx.so.0.0.0` (+ link) | 116,808 | removed | was not there |
| `usr/lib/x86_64-linux-gnu/libXxf86vm.so.1.0.0` (+ link) | 22,720 | removed | was not there |

These seven paths (one in lean) are the whole difference between the file
lists of the images before and after; the default image is 1,036,288 bytes
smaller, the lean one 303,104.

That nothing web-visible changed and nothing the browser needs was lost:

* `tests/probe-parity.sh` compares a stock browser on a server *with* GLX
  with the pruned root and the image on a server without: no difference but
  the time, WebGL parameters included ("What a page can observe" below).
* `tests/closure-check.sh` (numbers above): in the pruned root, on the
  GLX-less server, no failed lookup of a start, of the probe page or of the
  session would have been answered by the pool.
* A direct comparison before the base was rebuilt: the old pruned root
  (three client libraries present) started once on a server with and once
  on one without GLX reported the same 167 values (the shorter probe page of
  `docs/tb-probe`, which that comparison used); the only files opened
  with GLX and not without were the three above.
* `closure-check.sh` fails if the stage ships the module, `image-check.sh`
  if the image does.

That the X server of the image runs without the module is guest/agents'
test; `tests/session-check.sh` starts it, too.

## Profile seed

`steps/50-seed.sh` starts the browser twice in the pruned root at the final
path (1920x1080, gate stub), lets it sit 45 s (its deferred start-up work
runs after 30 s) and closes it cleanly; both exits are checked. What the two
runs wrote through the overlays over `TorBrowser/Data` and `/home/user` is
the full seed: 42 MB of `Data` (28 MB of it start-up caches) and, in
`/home/user/.cache`, the fontconfig cache and Mesa's shader cache (2.2 MB;
0.4 MB in the lean variant).

Every inode of the stages and the image carries one timestamp
(`QTB_EPOCH`, the tarball's own date), and the seeding runs see the same:
fontconfig's and GTK's caches are validated against directory times.

### What is scrubbed

A seed would give every session of every user of an image the same
per-profile random identifiers; DESIGN.md section 5 names them (WebExtension
UUIDs and the caches keyed by them, `nimbus.profileId`,
`toolkit.profiles.storeID`, the Profile Groups database, sync GUIDs, the
GUIDs in places, favicons and bookmark backups). `tools/scrub.py ids` found
28 random identifiers in the profile after the seeding runs. `scrub.py
scrub` removes what carries them, so that each boot generates its own:

| Step | Removed from the seed | Identifier |
|---|---|---|
| `prefs` | three lines of `prefs.js` | `extensions.webextensions.uuids` (NoScript's and the theme's UUID), `nimbus.profileId`, `toolkit.profiles.storeID` |
| `groups` | `Browser/Profile Groups/` | database named after the store id |
| `extstorage` | `storage/default/moz-extension+++<UUID>.../`, `storage.sqlite` | NoScript's storage, filed under its UUID |
| `webextcache` | `startupCache/webext.sc.lz4` | parsed manifests with `moz-extension://<UUID>/` URLs |
| `addonstartup` | the `startupData` members in `addonStartup.json.lz4` | listener URLs with the UUID; the add-on list itself stays |
| `extjson` | `extensions.json` | one random `syncGUID` per add-on |
| `places` | `places.sqlite`, `favicons.sqlite`, `bookmarkbackups/` | random GUIDs of the default bookmarks and their pages |

What stays is what makes the start fast and holds nothing random: the script
cache (`scriptCache*.bin`, 26 MB), `startupCache.8.little`, the add-on list,
the remaining databases, and `/home/user/.cache`. The scrubbed `Data` is
31 MB.

### What is shipped in `/home/user`

Everything belongs to uid 1000 (`50-tb.perms`); in the guest the directory
is the lower layer of a tmpfs overlay, like `Data`.

| Path | Size | From | Why |
|---|---|---|---|
| `.cache/fontconfig/` (5 cache files, `CACHEDIR.TAG`) | 0.3 MiB | the seeding runs | the font directories need not be scanned at start; valid because image and seeding runs have the same directory times |
| `.cache/mesa_shader_cache_db/` (50 parts, index, marker) and the empty `.cache/mesa_shader_cache/` | 1.9 MiB | the seeding runs, default variant only | llvmpipe's compiled shaders for the browser's own start; keyed by the build machine's CPU ("Known limits") |
| `.config/gtk-3.0/settings.ini` | 103 bytes | copied from the tarball's `Browser/.config/gtk-3.0/` | GTK's "recent files" list stays off, as under upstream's launcher |
| `Downloads/` | empty | the seeding runs (the browser creates it) | kept as the runs left it |

Nothing else: 109 files, 2.2 MiB (default); 7 files, 0.4 MiB (lean). No
identifier of the seeding runs occurs in it (searched as described below).

Checked by `steps/50-seed.sh` and `tests/seed-check.sh`:

* none of the seeding runs' identifiers occurs anywhere in the scrubbed
  `Data` (raw file contents as UTF-8 and UTF-16, mozLz4 files decompressed,
  and file names); `/home/user` was searched by hand as well: 0 hits;
* two starts from the scrubbed seed end with 28 identifiers each, all
  different from each other and from the seeding runs', e.g. NoScript's UUID
  `8627c106-...` and `a60c587b-...`;
* a third start loads the probe page; its scripts run and it reports all
  its 18 stages;
* `onion-aliases.json`, the one file that is put into the seed and not left
  over from the runs, is still the stage's own after both starts.

### Onion aliases

Tor Browser opens `<name>.securedrop.tor.onion` by asking tor for the long
onion name of that newsroom's SecureDrop. The rules for that are not part of
the browser. It fetches them from `securedrop.org`, verifies them with a key
of its own and keeps them in the profile, in `onion-aliases.json`; it asks
at start if the last check is more than 24 hours old, and then every 24
hours (`OnionAliasStore.sys.mjs` in `Browser/omni.ja`). A preloaded browser
does this behind the activation gate, where the request fails, and would not
know a single name for the next 24 hours. The seed therefore brings the
file (DESIGN.md section 5).

`tools/onion_aliases.py` makes it, at the beginning of `steps/50-seed.sh`:

* Address, key and scope of the rules are read from the module in the
  unpacked browser, not kept here. The tool is a port of that module's
  update code; it stops if the module is not the one it was written after
  (SHA-256 in the tool) or the key's definition has another form. **A new
  Tor Browser release that touches the module stops the build** until
  somebody has compared the two.
* It fetches `latest-rulesets-timestamp`, `rulesets-signature.<ts>.sha256`
  and `default.rulesets.<ts>.gz`, checks the signature (RSA-PSS, 4096 bits,
  SHA-256, salt of 32 bytes) and that the signed time stamp is the announced
  one, applies the browser's conditions to every rule (one replacement per
  rule, a target of 56 characters and `.onion`, a name inside
  `*.securedrop.tor.onion`), and writes the JSON as the browser does. The
  downloads stay in `$QTB_DL/onion-aliases` with a `SHA256SUMS`.
* It downloads with `curl`. `securedrop.org` answered Python's own HTTP
  client with status 403, and `curl`, as it is, with the files. The
  connection is a direct one, not through tor: the site sees that the build
  machine's address fetched its public rule set.

The rule set in this build is the one of 2026-09-10 with 45 names
(`manifests/onion-aliases.txt`); the image's manifest has the line
`onion-aliases 1789068733 45`.

**The same file as the browser's.** `tests/alias-live.sh` lets the real
browser, with a new profile, update from the real server and compares what
it wrote: 5498 bytes, identical to the tool's file except for the number
after `lastCheck`, which is the time of the check. (The connection went
through a relay that reaches `securedrop.org` only, on a build machine whose
HTTPS proxy ends TLS connections; the test then has to give the browser that
proxy's CA, `QTB_TEST_CA`.) So the file says nothing about the build or the
session: every session starts with the same one, and any Tor Browser that
has updated since 2026-09-10 has the same rules.

**`lastCheck` is 0**, "never". What follows from that:

* *Cold start with a network*: the browser asks for newer rules at once,
  like a new profile and like a stock browser that was off for a day. When
  the update succeeds the session has the current rules.
* *Pool hit*: the check at start meets the closed gate and fails. The
  browser keeps the rules it has and tries again 24 hours after its start.
  The names work from the first moment, **with the rules of the image, not
  the newest ones**; a newsroom that got a new address after the image was
  built is not reachable under its short name in that session. The remedy is
  a new image or a cold start.
* A failed update is not saved, so the file stays the seed's for the whole
  session, byte for byte (`tests/seed-check.sh`).

A web page should not be able to ask which names a browser knows: Tor
Browser blocks cross-site requests to `*.tor.onion` for that reason (read in
its `TorRequestWatch.sys.mjs`, not tested here).

`tests/alias-check.sh`, native, pruned root, the first name of the rule set
typed into the address bar; what the SOCKS stub was asked for:

| Run | At start | For `http://abcau.securedrop.tor.onion/` |
|---|---|---|
| seed, gate closed at start, then opened (a pool hit) | 10 connections, all closed by the gate | `dqa4zahticco...h7mqd.onion:80` |
| seed, every request refused (no network) | `securedrop.org:443` | `dqa4zahticco...h7mqd.onion:80` |
| control: the seed without the file, gate closed, then opened | the same as above | `abcau.securedrop.tor.onion:80`, a name tor cannot resolve |

### What the seed is worth and what the scrub costs

`tests/bench-seed.sh`: native, pruned root as an overlay of the stage
directories (page cache warm), gate stub, 5 runs per configuration,
interleaved, 10 s per run. Median [min-max]; "window" = exec to MapNotify of
the browser window, "paint" = first frame of the browser UI, "content" =
start page painted, all seen from the X server; CPU = CPU seconds of all
browser processes (cgroup). "Other load" is what else ran on the 4 cores.

Session 4 (build of 2026-12-24 03:30 UTC, X server of the harness
without GLX; other load 0.4 to 1.0 cores):

| Profile | window s | paint s | content s | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| empty (as upstream ships it) | 1.53 [1.42-1.71] | 1.57 [1.46-1.74] | 1.99 [1.82-2.08] | 2.25 [1.97-2.40] | 4.34 [3.94-4.71] |
| full seed | 0.89 [0.86-0.93] | 0.93 [0.89-0.97] | 1.14 [1.11-1.18] | 1.22 [1.14-1.29] | 2.43 [2.23-2.50] |
| scrubbed seed (in the image) | 0.89 [0.82-0.98] | 0.92 [0.86-1.02] | 1.13 [1.07-1.24] | 1.28 [1.10-1.29] | 2.54 [2.33-2.67] |

Sessions 1 to 3 were measured on earlier builds, with an X server that
offered GLX.

Session 3 (previous build, machine otherwise idle):

| Profile | window s | paint s | content s | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| empty (as upstream ships it) | 1.48 [1.40-1.61] | 1.52 [1.44-1.65] | 1.87 [1.78-1.99] | 2.20 [2.09-2.38] | 4.25 [4.14-4.53] |
| full seed | 0.96 [0.89-0.99] | 1.00 [0.93-1.02] | 1.21 [1.14-1.24] | 1.34 [1.24-1.35] | 2.56 [2.51-2.68] |
| scrubbed seed (in the image) | 0.93 [0.86-1.02] | 0.96 [0.90-1.06] | 1.16 [1.10-1.34] | 1.30 [1.23-1.43] | 2.69 [2.59-2.95] |

Session 2 (previous build of the same seed, 80 minutes earlier, other load
1.9-2.1 cores):

| Profile | window s | paint s | content s | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| empty | 1.36 [1.30-1.45] | 1.39 [1.34-1.49] | 1.73 [1.71-1.88] | 1.76 [1.66-1.82] | 3.44 [3.31-3.48] |
| full seed | 0.83 [0.74-0.95] | 0.86 [0.76-0.97] | 1.09 [0.94-1.24] | 1.01 [0.98-1.07] | 1.98 [1.93-2.10] |
| scrubbed seed | 0.82 [0.76-0.89] | 0.85 [0.79-0.93] | 1.05 [0.99-1.19] | 1.05 [0.94-1.10] | 2.13 [1.87-2.20] |

Session 1 (first build, two hours earlier, other load 1.4-2.2 cores):

| Profile | window s | paint s | content s | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| empty | 1.78 [1.61-1.93] | 1.82 [1.64-2.00] | 2.39 [2.03-2.52] | 2.23 [2.19-2.30] | 4.29 [4.12-4.34] |
| full seed | 1.01 [1.00-1.11] | 1.05 [1.03-1.16] | 1.36 [1.35-1.43] | 1.19 [1.18-1.42] | 2.44 [2.34-2.79] |
| scrubbed seed | 1.12 [1.08-1.14] | 1.16 [1.11-1.18] | 1.44 [1.37-1.47] | 1.34 [1.21-1.46] | 2.67 [2.48-2.87] |

The speed of the machine differs by up to 30 % between the sessions, CPU
seconds included and not in step with the load from other builds, so only
differences within a session mean something. In all four the seed takes
0.5 to 0.7 s (about 40 %) off the time to the window and about 40 % off the
CPU time to the first paint. The scrub costs between nothing measurable and
0.11 s to the window, between nothing and 0.15 CPU-seconds up to the first
paint, and 0.11 to 0.23 CPU-seconds in the first 10 s (the browser rebuilds
NoScript's storage, the bookmarks database and the add-on database after it
has painted). In session 1 each scrub step was also left out in turn
(5 runs each): no single step stood out from the noise, so all seven are
kept.

## Image

`mkimage.sh` (`QTB_LEAN=1 mkimage.sh` for the lean image):

1. takes the stage lock, shared, and computes a content hash of every stage
   (below);
2. merges `$QTB_BUILD/stage/NN-*/` in name order (a later stage replaces an
   earlier stage's file and that is reported; a stage's real directory
   merges into an earlier stage's symlinked one, e.g. `sbin/` into
   `usr/sbin`), sets every owner to root and then applies the `.perms`
   files;
3. computes the hashes again, releases the lock, and fails if the list of
   stages or any hash is not what it was before the merge;
4. checks every `DT_NEEDED` of every ELF file inside the tree, copies
   missing libraries from the pool and lists them, fails if the pool has
   none (currently: 263 ELF files in the default image, 209 in the lean
   one, 0 added, 0 unresolved);
5. regenerates `/etc/ld.so.cache`;
6. fails on setuid/setgid entries, device nodes, FIFOs and sockets, and on
   an `onion-aliases.json` that the browser in the tree would not have
   written; warns if there is none;
7. writes the image with the pool's `mkfs.erofs` 1.8.6, fixed timestamp
   (`-T`) and UUID (`-U`), uncompressed unless `QTB_EROFS_COMPRESS` says
   otherwise;
8. writes `<image>.manifest` and `<image>.files` (type, mode, owner, size,
   SHA-256 of every entry);
9. only then gives image, manifest and list their names (`rename`): a run
   that fails at any point leaves the previous image and its manifest as
   they were.

Two runs for the same variant do not overlap (a lock file in the variant's
working directory; the second waits); the default and the lean image can be
built at the same time.

Stages 20, 30 and 40 belong to other components. If one is missing the
image is still built, with a warning block that says it will not boot (and
a `stage-missing` line in the manifest); it is still good for the browser
tests here.

### Stage lock

The five stages are directories that the builds of four components write
and `mkimage.sh` reads. So that an image is never made of a half-written
stage:

* The lock is the file `$QTB_BUILD/stage.lock`, taken with `flock(2)`:
  **shared** by a reader for as long as it reads `$QTB_BUILD/stage/`,
  **exclusive** by a writer for as long as a stage is not complete. From a
  shell, to read: `flock -s "$QTB_BUILD/stage.lock" <command>`.
* `mkimage.sh` holds it shared from before the first stage is looked at
  until the merge is done, and waits `QTB_STAGE_LOCK_TIMEOUT` seconds
  (default 300) for a writer to finish before it gives up.
* All writers (`guest/agents/build.sh`, `guest/init/build.sh`,
  `guest/socks/build.sh`, and here `steps/40-base.sh` and
  `steps/60-stage-tb.sh` through `install_stage` in `lib/common.sh`) make
  the new stage next to the old one, as `stage/.NAME.new` with its lists
  `stage/.NAME.new.*`, and end with `guest/swap-stage.sh NAME`. That script
  holds the lock exclusively for a few renames; when it cannot get it
  within `QTB_STAGE_LOCK_TIMEOUT` seconds it fails and the old stage stays.
  `build.sh clean` takes the lock as well.
* A lock only helps against those who take it. `mkimage.sh` therefore also
  compares each stage's content hash from before the merge with the one
  after it ("copy, then verify") and refuses to write an image if a stage
  changed or appeared in between: "a stage changed while it was being read
  (a build that does not take .../stage.lock?): run mkimage.sh again".

`test/stage-swap-check.sh` (repository root) checks the swap script and the
other three components' builds against a held lock;
`tests/mkimage-check.sh` checks `mkimage.sh` and `install_stage`.

### Manifest: which inputs an image was made of

    image qtb-root.img
    sha256 39dfe0f8...                    of the image file
    bytes 720408576
    variant default
    compression none
    mkfs mkfs.erofs (erofs-utils) 1.8.6
    mkfs-options -T 1796652000 -U 12050eeb-41dd-5bfa-9e52-e3c40ce80cf2
    entries 3938
    tree-bytes 719678620
    files-sha256 ...                      of <image>.files
    stage 10-base 3431 entries 383380115 bytes sha256 f9b0f7bc...
    stage 20-agents 43 entries 772174 bytes sha256 525896e0...
    stage 30-init 22 entries 288928 bytes sha256 eae5b2b0...
    stage 40-socks 4 entries 166000 bytes sha256 e983608c...
    stage 50-tb 462 entries 335277184 bytes sha256 e6b45fc9...
    onion-aliases 1789068733 45           date of the rule set, number of names

(a build of 2026-12-24 17:42 UTC; hashes shortened here). The lines did their
job on the day they were written: the images built at 02:19 and 03:34 UTC had
different hashes for stages 20, 30 and 40, because the three other components
reinstalled their stages in between, and the same ones for 10-base and 50-tb.
A stage's hash is the SHA-256 over one line per entry, sorted by path: type,
mode, size, SHA-256 of the content (or the link target) and path, followed by
the stage's `.perms` file (`tools/imgtree.py digest DIR`). Owners and times
are not in it, because `mkimage.sh` replaces both. `tests/image-check.sh`
computes the hashes of the stages as they are now and says for each whether it
is still the one the image was made of (`QTB_CHECK_FRESH=1` turns "CHANGED
since the image was built" into a failure). Further lines appear when they
apply: `stage-missing NAME`, `added-from-pool PATH`, `size-with ALGORITHM
BYTES`.

### Same stages, same image

The same stages give the same image, bit for bit, whatever the directory,
file system, order of creation, host name, time zone, locale, umask and time
of day. (A second machine with another kernel was not available to try.)
`mkfs.erofs` gets one time stamp, a fixed UUID and the tree in
path order; owners and modes come from the stages and the `.perms` files,
not from the build machine's umask; tool and `ldconfig` are the pool's.

* `tests/mkimage-check.sh` builds its small tree a second time in another
  directory on another file system (tmpfs), from a copy whose files were
  created in reverse order and have other times, under another host name,
  time zone, locale and umask: image, `.files` and `.manifest` are
  identical. The check fails without the fixed UUID, without the time
  stamps, and when directories get their mode from the umask (each tried
  once).
* The same was done once by hand with the real stages of the default image:
  both runs gave the same image as `mkimage.sh` had made before. With `lz4hc`
  and `zstd` one image each was built with one and with four CPUs for
  `mkfs.erofs`: identical, too.
* `QTB_CHECK_REBUILD=1 tests/image-check.sh` compares two builds of the real
  image in place.

**The stages themselves** are not all reproducible, so building everything
again gives another image; the `stage` lines of the manifest say which stage
differs. What is in the way:

* *Stage `50-tb`: the profile seed.* It is what a browser left behind.
  Of the 354 files of the stage, 244 were the same in two builds made hours
  apart, one is `onion-aliases.json`, which the first build did not have, and
  these 109 differed:

  | Files | How | |---|---| | `scriptCache-current.bin`,
  `scriptCache-child.bin`, `startupCache.8.little` | the browser's script
  caches; two of the three also in size, by less than 0.3 %. What decides
  their content was not looked at | | `prefs.js`, `times.json`,
  `storage/permanent/chrome/.metadata-v2` | times of the run | |
  `addonStartup.json.lz4` | the same add-ons in another order | |
  `storage/permanent/chrome/idb/3870112724rsegmnoittet-es.sqlite`,
  `datareporting/glean/db/data.safe.bin` | the browser's own databases: 485
  bytes, and another size | | `mesa_shader_cache_db/part*/` (100 files) | an
  8-byte number of its own in the head of each part |

  Making these the same would mean rewriting the browser's caches after the
  runs, or leaving them out, and they are what the seed is for.
* *Stage `10-base`*: reproducible from the same pool; the pool is whatever
  the Debian mirrors serve on the day ("Known limits").
* *Stages 20, 30 and 40* belong to other components; this component does not
  test whether their builds are reproducible.

Of the default image (720,408,576 bytes, 687 MiB), 365.6 MiB are stage
`10-base`, 319.7 MiB stage `50-tb` (`libxul.so` alone is 165.7 MiB) and 1.2
MiB the three stages of the other components. The lean image has 433,725,440
bytes (414 MiB). The default grew by 16 MiB, the lean image by 31, when
pointers, icons, file types and the sound server were completed; the lean one
more because it had none of librsvg, libopus and libxml2 before.

### Compression

`QTB_EROFS_COMPRESS=lz4hc` or `=zstd` builds a compressed image; the guest
kernel reads both (`CONFIG_EROFS_FS_ZIP`, `CONFIG_EROFS_FS_ZIP_ZSTD`). The
default stays uncompressed. The numbers behind that:

Sizes (`mkfs.erofs` 1.8.6 with its defaults for each algorithm: default
level, 4 KiB clusters; other levels and cluster sizes were not tried):

| | uncompressed (default) | `lz4hc` | `zstd` |
|---|---|---|---|
| `qtb-root.img`, bytes | 720,408,576 (687 MiB) | 421,855,232 (402 MiB, 59 %) | 408,367,104 (389 MiB, 57 %) |
| `qtb-root-lean.img`, bytes | 433,725,440 (414 MiB) | 281,976,832 (269 MiB, 65 %) | 275,636,224 (263 MiB, 64 %) |

(Images `39dfe0f8...` and `47cc0aeb...`, `QTB_IMAGE_SIZES=1`. The
measurements below were made on an earlier build of the default image,
2026-12-24 02:19 UTC, 671 MiB: the pointers, icons, file types and the sound
server added since are not in it. Of these a start reads chiefly the
libraries of the sound client, 2.3 MiB, "Prefetch list" below.)

`tests/bench-compress.sh` (default image of 02:19 UTC, run at 02:28 UTC): the
uncompressed image's tree written again with each algorithm, so the three
images differ in nothing else (the uncompressed copy is checked to be the
image itself, bit for bit). Native starts, 10 s each, no prefetch, 5 runs
per cell, the three images taking turns within each round; other builds
used 1.2 to 1.5 of the 4 cores meanwhile. "Warm": image file in the page
cache. "Cold": image file evicted, fresh mount. "Cold, R MB/s": the same
with reads from the image's loop device throttled to R MB/s (cgroup v1
`blkio.throttle.read_bps_device`), which imitates a slower disk's transfer
rate and nothing else about it (no seek times). Median [min-max].

Time from exec to the browser window, seconds:

| | uncompressed | `lz4hc` | `zstd` |
|---|---|---|---|
| warm | 1.15 [0.96-1.27] | 1.27 [1.18-1.37] | 1.65 [1.53-2.37] |
| cold, this machine's disk | 1.38 [1.21-1.98] | 1.54 [1.29-1.70] | 1.87 [1.52-2.00] |
| cold, 500 MB/s | 1.42 [1.28-1.71] | 1.56 [1.24-1.77] | 1.77 [1.68-2.16] |
| cold, 150 MB/s | 3.08 [2.95-3.26] | 2.04 [1.95-2.26] | 2.12 [1.92-2.27] |

(The first paint follows the window by 0.03 to 0.07 s in every cell.)

CPU time of the browser's processes up to the first paint, seconds:

| | uncompressed | `lz4hc` | `zstd` |
|---|---|---|---|
| warm | 1.29 [1.18-1.47] | 1.39 [1.30-1.44] | 1.43 [1.23-1.55] |
| cold, this machine's disk | 1.36 [1.18-1.66] | 1.41 [1.21-1.59] | 1.37 [1.20-1.42] |
| cold, 500 MB/s | 1.27 [1.15-1.55] | 1.31 [1.18-1.64] | 1.27 [1.23-1.54] |
| cold, 150 MB/s | 1.30 [1.17-1.55] | 1.37 [1.18-1.66] | 1.43 [1.23-1.54] |

The CPU time in the whole 10 s was 2.5 to 2.7 s in every cell, with ranges
that overlap. This is the browser's cgroup only: decompression that the
kernel does in its worker threads is not in it. The time to the window
shows that part.

Read from the image file by one cold start (read-ahead included), MiB:
511 uncompressed, 300 `lz4hc`, 289 `zstd` (range within a cell: 3 MiB).

The warmer's read alone (`tools/readlist.py`: the 106 files of the prefetch
list, 572 MiB, one thread, fresh mount, 3 runs each):

| | uncompressed | `lz4hc` | `zstd` |
|---|---|---|---|
| image evicted | 0.41-0.49 s | 0.57-0.60 s | 1.22-1.32 s |
| image in the page cache | 0.16-0.17 s | 0.41-0.48 s | 1.12-1.18 s |

The second line is the decompression speed of one core of this machine:
about 1.3 GiB/s of output for LZ4, 0.5 GiB/s for Zstandard.

**The read speed of this machine's disk**: the 671 MiB of the image file,
read sequentially right after eviction, took 0.36 to 0.42 s, 1.6 to
1.9 GiB/s (3 runs; a virtual disk, `/dev/vda`).

What follows:

* On a disk as fast as this one, and with the image already in the page
  cache, uncompressed is fastest: `lz4hc` costs 0.12 to 0.16 s to the
  window, `zstd` 0.35 to 0.50 s. At 500 MB/s that is still so.
* At 150 MB/s the order turns over: the uncompressed image needs 3.1 s,
  `lz4hc` 2.0 s. The 211 MiB less to read are worth more there than the
  decompression costs. Where between 150 and 500 MB/s the two meet was not
  measured.
* `zstd` is 3 % smaller than `lz4hc` and never faster.

**Recommendation.** Keep the image uncompressed where the storage under the
qube's root volume reads at 500 MB/s or more (any SSD): it is the fastest
there, by a small margin. Build with `QTB_EROFS_COMPRESS=lz4hc` when that
storage reads at about 150 MB/s or less (a hard disk), where it took a
third off the time of a cold start, or when the 285 MiB less of image
file matter more than 0.15 s. There is no case for `zstd` in these numbers.

Conditions and limits of that: measured natively with 4 cores; the guest
has 2 vCPUs, where the warmer's decompression (0.4 s of a core for `lz4hc`
instead of 0.16) competes harder with the browser. Not measured: a real
slow disk, Xen, what the page cache of dom0 does for the second qube that
starts from the same image, and the memory a compressed image costs at run
time (the kernel keeps some compressed data cached next to the
decompressed pages).

## Prefetch list

`/etc/qtb/prefetch.list` is made from a start of the image itself, mounted
through a loop device with the image file's page cache dropped first
(`posix_fadvise(DONTNEED)` on that one file; the machine-wide `drop_caches`
is never used). When the browser sits idle, the pages of each file that are
in the page cache are what the start read; strace gives the order of first
access. `tools/mkprefetch.py` lists the files of which a start reads at
least 128 KiB and at least a quarter, in that order. Format: one absolute
path per line, `#` comment lines, well below the 64 KiB buffer of
`qtb-init` (5.4 KiB); every listed file is readable by uid 1000
(DESIGN.md section 11 has the format).

No two runs measure the same numbers or open the files in quite the same
order. So the list has no numbers (they are in
`<variant>/prefetch-run/prefetch-detail.txt` of the build tree), and when a
new measurement chooses the same files as the list that is there, that list
stays as it is. The `prefetch` step, done twice in a row for each variant,
gave the same list and the same image both times (default `39dfe0f8...`,
lean `47cc0aeb...`). A file close to one of the two thresholds could still
come or go; then the image is another one, rightly.

| | Files | Listed (read by the warmer) | Needed by the traced start | Start's reads outside the list |
|---|---|---|---|---|
| default | 111 | 574 MiB | 464 MiB | 4.4 MiB |
| lean | 76 | 293 MiB | 269 MiB | 2.7 MiB |

(The five files new in the default list are `libpulse` and the libraries it
needs, 2.3 MiB, which the browser opens at every start.)

Largest entries (default): `libxul.so` 155 of 166 MiB read,
`libLLVM.so.19.1` 86 of 124, `libgallium` 28 of 41, the two `omni.ja` 37 of
50, the script cache 12. By origin: Mesa and the libraries only it needs
account for about 127 MiB of a cold start's reads, `libavcodec` and the 49
libraries only it needs for 72 MiB. That is the whole difference between
default and lean, and the browser loads both at every start, whether or not
a page uses WebGL or media, and whether or not the X server has GLX (it
reaches Mesa through EGL).

`tests/bench-image.sh`: native start from the real image (erofs through a
loop device, tmpfs overlays as in the guest, gate stub), 5 runs per
configuration, interleaved, 10 s each. "Cold": image file evicted and fresh
mount before every run. "+prefetch": a background process starts reading the
list at the moment the browser is executed (in the guest the warmer starts
earlier, before the X server). Median [min-max] in seconds.

Default image, session 5 (build of 2026-12-24 03:20 UTC; the X server
of the harness without GLX, as in every run from here on; other load 0.5 to
1.0 cores):

| | window | paint | content | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| warm | 0.92 [0.84-1.05] | 0.95 [0.87-1.08] | 1.16 [1.03-1.30] | 1.14 [1.08-1.28] | 2.37 [2.19-2.73] |
| warm + prefetch | 0.89 [0.86-0.98] | 0.92 [0.89-1.02] | 1.11 [1.07-1.19] | 1.08 [1.04-1.15] | 2.17 [2.09-2.34] |
| cold | 1.17 [1.13-1.31] | 1.21 [1.16-1.35] | 1.38 [1.33-1.54] | 1.17 [1.12-1.29] | 2.42 [2.27-2.72] |
| cold + prefetch | 1.15 [1.10-1.32] | 1.17 [1.13-1.35] | 1.34 [1.28-1.56] | 1.07 [1.04-1.12] | 2.17 [2.08-2.29] |

The sessions below were measured before that, on the previous build (the
image still had the three client GLX libraries) and with an X server that
offered GLX.

Default image, session 4 (previous build, machine otherwise idle):

| | window | paint | content | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| warm | 0.98 [0.92-1.04] | 1.02 [0.95-1.08] | 1.20 [1.13-1.27] | 1.20 [1.14-1.27] | 2.45 [2.31-2.66] |
| warm + prefetch | 0.91 [0.86-0.94] | 0.95 [0.89-0.98] | 1.14 [1.08-1.16] | 1.14 [1.09-1.19] | 2.33 [2.26-2.43] |
| cold | 1.30 [1.24-1.43] | 1.34 [1.28-1.47] | 1.54 [1.46-1.67] | 1.24 [1.20-1.33] | 2.60 [2.45-2.80] |
| cold + prefetch | 1.27 [1.18-1.31] | 1.30 [1.21-1.35] | 1.48 [1.38-1.54] | 1.17 [1.12-1.25] | 2.43 [2.25-2.45] |

Lean image, session 5 (same time, right after the default's; other
load 0.2 cores):

| | window | paint | content | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| warm | 0.94 [0.82-1.08] | 0.97 [0.84-1.12] | 1.19 [1.01-1.34] | 1.13 [0.99-1.29] | 2.44 [2.08-2.73] |
| warm + prefetch | 0.82 [0.76-0.95] | 0.85 [0.78-0.99] | 1.03 [0.95-1.22] | 1.04 [0.94-1.19] | 2.19 [2.01-2.48] |
| cold | 1.10 [1.04-1.47] | 1.13 [1.07-1.51] | 1.30 [1.22-1.72] | 1.06 [1.02-1.41] | 2.21 [2.12-3.01] |
| cold + prefetch | 1.00 [0.94-1.23] | 1.03 [0.97-1.27] | 1.20 [1.14-1.50] | 1.04 [0.94-1.26] | 2.20 [1.96-2.67] |

Lean image, previous build, right after session 4 (machine otherwise idle):

| | window | paint | content | CPU to paint | CPU in 10 s |
|---|---|---|---|---|---|
| warm | 1.10 [1.02-1.17] | 1.14 [1.05-1.21] | 1.34 [1.25-1.45] | 1.30 [1.19-1.38] | 2.74 [2.59-2.98] |
| warm + prefetch | 0.96 [0.93-1.21] | 1.00 [0.96-1.25] | 1.20 [1.18-1.47] | 1.18 [1.15-1.50] | 2.45 [2.39-2.96] |
| cold | 1.42 [1.22-1.51] | 1.46 [1.25-1.55] | 1.66 [1.45-1.80] | 1.33 [1.18-1.41] | 2.74 [2.51-2.98] |
| cold + prefetch | 1.15 [1.09-1.32] | 1.19 [1.13-1.36] | 1.42 [1.31-1.62] | 1.25 [1.15-1.39] | 2.61 [2.46-2.82] |

Earlier sessions, on earlier builds of the same images (same procedure;
other builds were running on the machine). Window / paint / CPU to paint:

| | default, session 1 | default, session 2 | default, session 3 | lean, earlier |
|---|---|---|---|---|
| other load, cores | 0.4-0.8 | 1.6-2.0 | 1.2-2.2 | 2.6-2.8 |
| warm | 1.10 / 1.14 / 1.34 | 1.00 / 1.03 / 1.15 | 1.19 / 1.23 / 1.43 | 0.94 / 0.98 / 1.05 |
| warm + prefetch | 1.07 / 1.10 / 1.26 | 0.97 / 1.00 / 1.06 | 1.14 / 1.18 / 1.30 | 0.92 / 0.95 / 0.95 |
| cold | 1.66 / 1.73 / 1.51 | 1.33 / 1.37 / 1.18 | 1.69 / 1.74 / 1.49 | 1.21 / 1.23 / 1.02 |
| cold + prefetch | 1.39 / 1.43 / 1.31 | 1.30 / 1.33 / 1.10 | 1.74 / 1.78 / 1.31 | 1.05 / 1.08 / 0.94 |

The read of the list alone (`tools/readlist.py`, fresh mount): default
572 MiB in 0.41 to 0.67 s with the image evicted and 0.09 to 0.17 s with it
cached (8 runs in two sessions); lean 287 MiB in 0.27 to 0.36 s and 0.05 to
0.07 s (4 runs, previous build). The disk of this machine delivers 1.6 to
1.9 GiB/s in a sequential read of the image file ("Compression" above).

What this says and what it does not:

* A cold start costs 0.2 to 0.6 s more than a warm one on this machine's
  disk. What the background read takes back of that is not established:
  the median time to the window of a cold start changed by -0.27, -0.03,
  +0.05, -0.03 and -0.02 s in the five default sessions and by -0.16, -0.27
  and -0.10 s in the three lean ones, which is the size of the run-to-run
  spread. Warm starts were 0.02 to 0.14 s faster with it in all eight
  sessions. The one consistent effect is on the browser's own CPU time up to
  the first paint, 0.02 to 0.20 s lower in every pair, because its page
  faults find their pages; the warmer spends that time instead, on another
  core.
* The disk here is a fast virtual one (see above), so there is
  little to win. The gain depends on the storage below the qube and on how
  many vCPUs it has; neither was varied. The robust numbers are the amounts
  of I/O in the table above.
* In the guest the warmer starts at step 4 of the boot sequence, well
  before the browser, so it has a head start that these runs do not give
  it.

## Memory

`tests/memory.sh`: native start from the image, sum of Pss
(`smaps_rollup`) over all processes of the browser's cgroup, 5 runs, median
[min-max] in MiB. "about:tor": 15 s after exec, on the start page. "Probe
page": the probe page is typed into the address bar at 12 s and the sum is
taken 13 s later (the page creates a WebGL context, canvases and an audio
context; it is the heaviest page among the local test pages, and a light
one by the standards of the web).

| | about:tor | probe page loaded | Processes |
|---|---|---|---|
| default | 383.0 [378.2-384.3] | 524.8 [522.9-612.8] | 10 / 12 |
| lean | 374.5 [372.8-378.4] | 438.3 [426.7-440.9] | 10 / 12 |

(Default image `39dfe0f8...`, lean `47cc0aeb...`; other load 0.1 to 0.7
cores. The page is the one of `docs/tb-probe`, so that the figures can be
compared with earlier ones: on the images without sound they were 376.7 and
507.8, lean 374.1 and 434.2. One of the five runs with the page was 88 MiB
above the others; why was not looked into. The twelfth process is the sound
server, 2.9 MiB, which this page starts because it creates an
`AudioContext`.)

Of the default's 383 MiB at idle, 217 MiB are anonymous memory, 152 MiB
file-backed (mapped parts of `libxul.so` and the other libraries; in a
guest this is page cache) and 15 MiB shared memory.

**What the missing GLX costs and saves.** With the previous image, on an X
server that offered GLX, the same test gave 431.0 MiB at idle and 521.8 with
the probe page: the browser's main process then maps Mesa and LLVM for
itself, and without GLX on the server only the short-lived `glxtest` helper
does. `tests/bench-glx.sh` isolates that (the same browser and seed in the
package pool, X server with and without GLX in turns, warm, 15 s, 5 runs
each; other load about 2 cores):

| X server | window s | CPU to paint | Pss MiB | anonymous | file-backed |
|---|---|---|---|---|---|
| with GLX | 0.93 [0.88-1.13] | 1.22 [1.19-1.24] | 436.8 [436.6-448.5] | 215.9 | 206.6 |
| without | 0.89 [0.81-1.04] | 1.21 [1.12-1.25] | 394.2 [385.1-398.1] | 215.2 | 164.2 |

43 MiB less at idle, all of it file-backed; no difference in start time
beyond the spread. With a page that uses WebGL the content process loads
Mesa either way, which is why the probe-page figure fell less.

Not in these sums, but RAM in the guest all the same:

* the upper directories of the two overlays on tmpfs. In a running
  session: 21.3 MiB for `Data` and 1.3 MiB for `/home/user` when the
  overlay tmpfs is 350 MiB or smaller (guests of 1000 MiB and less),
  29.4 MiB and 1.3 MiB when it is 700 MiB (the default guest); which files
  make the difference was not looked at (the browser sizes some of its
  files by the free space it finds). 12 MiB of either is one file: the
  browser renames `scriptCache.bin` at start, and overlayfs copies a
  renamed lower file up in full. Those are the figures without `metacopy`,
  as these runs mount the overlays. The guest mounts them with
  `metacopy=on` (DESIGN.md section 5): with it the `Data` overlay held
  16.7 MiB instead of 29.4 (3 starts, clean quits, no difference in start
  time beyond the noise), and in the native run of the whole guest all its
  tmpfs mounts together hold 18.3 MiB when the browser is ready, 16.7 in the
  lean variant (`test/native/README.md`);
* everything the user downloads ("Downloads" below);
* the page cache of whatever the warmer read and the start did not need
  (about 110 MiB default, 24 MiB lean);
* the X server and the Qubes agents (not part of this component).

### Memory sizing

The installer's default is `memory=2000` with `maxmem=0`: a fixed 2000 MiB,
no swap. `qtb-init` sizes the tmpfs mounts from the guest's RAM: the overlay
uppers (`/run/qtb/ovl`) 35 %, `/dev/shm` 25 %, `/tmp` 15 %. These are caps,
not reservations; what is in them is RAM that cannot be given back.

**What a session uses** (`tests/memory-limit.sh`, unlimited configuration:
cold start from the default image, 12 s on about:tor, then six tabs 8 s
apart, each loading the probe page from another site, so each has a content
process of its own; 3 runs, median, MiB):

| After | Processes | Pss | anonymous | tmpfs and shared memory | mapped files |
|---|---|---|---|---|---|
| start (about:tor) | 10 | 383 | 216 | 33 | 167 |
| 1 tab with the probe page | 12 | 517 | 281 | 33 | 236 |
| 2 tabs | 13 | 543 | 307 | 33 | |
| 3 tabs | 14 | 566 | 330 | 33 | |
| 4 tabs | 15 | 591 | 354 | 33 | |
| 5 tabs | 16 | 615 | 377 | 33 | |
| 6 tabs | 17 | 642 | 404 | 33 | 238 |

The first page costs 134 MiB (its content process maps Mesa, LLVM and
FFmpeg, and the sound server is the twelfth process), each further tab of it
23 to 27 MiB, nearly all anonymous. The anonymous and tmpfs columns cannot be
reclaimed (no swap); the mapped files can be dropped and read again from the
image, which is what a guest that is too small does all the time. Including
every page of the image it read (528 MiB of page cache), the six-tab session
had 995 MiB charged.

**Where it fails**: the same session in "guests" of decreasing size. The
tmpfs mounts get the sizes `qtb-init` would give them, and the browser's
processes, the tmpfs pages they fill and the page cache they use are held to
the guest's size minus 100 MiB by a memory cgroup (version 1, no swap).
3 runs per size; "ok" = all six tabs loaded and sent their last report in
every run.

| Guest MiB | Browser limit | Tabs loaded | Page load s | Pages read again from the image | Major faults | Quit s | |
|---|---|---|---|---|---|---|---|
| unlimited | - | 6 of 6 | 3.7 | 0 | 666 | 0.2 | ok |
| 2000 | 1900 | 6 of 6 | 3.7 | 0 | 660 | 0.2 | ok, limit never reached (peak 1020 MiB) |
| 1000 | 900 | 6 of 6 | 3.7 | 297 (1.2 MiB) | 663 | 0.2 | ok, only unused page cache dropped |
| 800 | 700 | 6 of 6 | 3.7 | 49,524 (193 MiB) | 915 | 0.2 | ok |
| 700 | 600 | 6 of 6 | 3.7 | 70,088 (274 MiB) | 1,021 | 0.2 | ok |
| 600 | 500 | 5, 5 and 6 of 6 | 4.3 | 8,234,049 (31 GiB) | 47,007 | 5.4 | thrashing; **fails** in 2 of 3 runs |
| 500 | 400 | 1 or 2 of 6 | 6.4 | 27,462,636 (105 GiB) | 142,785 | none in 30 s | **fails** |

(Image `39dfe0f8...`, other load 0.1 to 0.2 cores. "Page load" is the time
from Return to the probe page's last report, which the page sends 3.5 s after
it has loaded; medians.) Nothing was killed by the kernel in any run. The
failure is the other one: at 500 MiB the second or third tab never finished
loading, content processes for later tabs were never started, and the browser
did not react to a close request within 30 s, while the kernel read the image
at full speed. At 600 MiB one tab did not finish in two of three runs, and
that on a disk that delivers 1.6 to 1.9 GiB/s. (On the image before the last
changes all six did, with 9 GiB read again; so 600 is at the edge.) The
results from 700 up are those of that image, too.

The 100 MiB for everything that is not the browser are an estimate, not a
measurement of this component: guest/agents' bench guest under Xen
(MemTotal 377 MiB) had 46.5 MiB in use with the X server (25 MiB resident),
`qubes-gui` and `qrexec-agent` running and no browser; to that come the
memory the kernel keeps out of MemTotal (its image and the page structures,
1.6 % of the RAM), and the browser window's pixmaps in the X server
(7.9 MiB per full-screen buffer).

**What follows**, for the default image:

| | Browser | + 100 MiB guest | |
|---|---|---|---|
| idle on about:tor (a preloaded disposable) | 383 MiB | about 480 MiB | Pss |
| one busy page | 517 MiB | about 620 MiB | Pss |
| six tabs of it | 642 MiB | about 740 MiB | Pss; of it 437 MiB that cannot be dropped |
| smallest guest in which six tabs ran as with unlimited memory | | 1000 MiB | 297 pages re-read |
| smallest guest in which they ran without visible cost | | 700 to 800 MiB | page loads as fast, 0.2 to 0.3 GiB re-read |
| thrashing, sometimes failing | | 600 MiB | |
| failing | | 500 MiB | |

* **Recommended default: 2000 MiB**, as the installer has it. The six-tab
  session never came near it (1020 MiB charged with every page it ever read
  still cached), so about 1 GiB is left for what these tests do not
  contain: pages heavier than the probe page, and downloads, which are RAM
  here. At 2000 MiB the overlay may hold 700 MiB, `/dev/shm` 500 and `/tmp`
  300; a session that filled all three next to a full set of tabs would run
  out of memory, and without swap that ends in a killed process. That case
  was not run.
* **700 MiB is the smallest value** at which the six-tab session ran without
  visible cost; **800 MiB is the recommended minimum**, one step of margin
  because the 100 MiB of overhead are an estimate. At 600 MiB it thrashes and
  tabs may not load, at 500 MiB it stops responding. The installer refuses
  less than 700 and warns below 800 (DESIGN.md section 2). At 800 MiB what is
  downloaded is capped at 280 MiB (35 %), or about 115 while the dialog is
  open ("Downloads" below), and takes that memory away from the browser.
* Since `maxmem=0`, every preloaded disposable holds its whole memory while
  it waits paused, although the browser in it has touched about 480 MiB
  plus the page cache the warmer filled (574 MiB listed). Where host memory
  is short, 1000 MiB per qube is the smallest value that ran the test
  session untroubled.

Limits of this: the probe page is the heaviest *local* test page and light
compared to real sites; one scenario, one screen size, the default variant
only (lean uses 9 MiB less at idle and 87 less with the probe page, see
"Memory"); a memory cgroup on the build machine's kernel is not a Xen guest
(its reclaim is the same code, the kernel's own memory use is not inside the
limit, and the guest has 2 vCPUs where these runs had 4 cores).

### Downloads

A download is held in RAM, and two of the limits above apply to it one after
the other:

1. While the browser asks what to do with the file, it already loads it,
   into a directory of its own in `/tmp` (`/tmp/mozilla_user0`). `/tmp` may
   hold 15 % of the guest's RAM: 293 MiB in a guest of 2000 MiB, about 115
   in one of 800.
2. Once the user has chosen a place, the file moves to
   `/home/user/Downloads` (or another place in `/home/user`), on the tmpfs
   of the overlays, which also holds the profile: 35 %, just under 700 MiB
   in a guest of 2000 MiB, 280 in one of 800.

So a file larger than the first limit arrives only if the dialog is answered
before `/tmp` is full, and none larger than the second arrives at all. A
download that hits a limit fails, and what had arrived can stay behind under
the file's name, cut short. The limits are of the tmpfs, not promises: the
memory must be free, too. (Found in the last review with the image on the Xen
bench, not by a test of this component.)

## Default and lean

`QTB_LEAN=1` hides Mesa's software renderer (with LLVM) and the system
FFmpeg (`config/masks/lean.txt`) from the traced runs and keeps them out
of the stage. Its stages stay under `$QTB_BUILD/rootfs/lean/`; only the
default variant is installed in `$QTB_BUILD/stage`.

| | default | lean |
|---|---|---|
| image | 687 MiB | 414 MiB |
| stage 10-base | 365.6 MiB | 93.5 MiB |
| read by a cold start | 464 MiB | 269 MiB |
| warm start: window / CPU to paint | 0.99 [0.87-1.12] s / 1.26 | 0.97 [0.82-1.02] s / 1.15 |
| cold start: window / CPU to paint | 1.24 [1.21-1.39] s / 1.25 | 1.26 [1.15-1.35] s / 1.20 |
| Pss at idle / with the probe page | 383 / 525 MiB | 375 / 438 MiB |

The start times in this table are from `tests/bench-variants.sh`, which
alternates the two images (5 runs each, no prefetch, images `39dfe0f8...` and
`47cc0aeb...`, other load 0.2 cores). The times to the window are the same
within the spread, warm and cold; lean spends 0.11 (warm) and 0.05 (cold)
fewer CPU-seconds up to the first paint, within the spread, too. With an X
server that offered GLX, lean was once 0.05 s faster to the window when warm
and 0.17 s when cold, and 59 MiB lighter at idle (431 against 372 MiB): the
default's main process then mapped Mesa for itself ("Memory").

**What the completed base and sound cost at the start**: nothing that these
runs show. The same script with the default image before the change
(`4a141570...`) and after it (`39dfe0f8...`), 7 runs each, in turns, other
load 0.2 cores, median [min-max] in seconds:

| | window, before | window, after | CPU to paint, before | after |
|---|---|---|---|---|
| warm | 1.00 [0.91-1.04] | 0.98 [0.94-1.04] | 1.24 [1.14-1.29] | 1.26 [1.18-1.31] |
| cold | 1.23 [1.20-3.05] | 1.30 [1.15-1.41] | 1.24 [1.20-1.39] | 1.23 [1.14-1.36] |

### What a page can observe

`tests/probe-parity.sh` compares this browser with a **stock Tor Browser**:
the tarball, unpacked, started by its own `start-tor-browser` with a new
profile, without a policy file, on an ordinary desktop: Xvfb with GLX, a
window manager, a PulseAudio server (`tools/stockrun.sh`; user 1000, a network
namespace of its own, the same SOCKS stub). The page
(`tools/probe-page.html`), written in the last review, reports 587 values,
among them fonts and text metrics, canvas, WebGL, codecs and media, media
queries, form controls, `Intl`, the properties of `navigator` and `window`,
every global interface with its members, and, after a real click, sound, an
audible audio element and a video in two formats, each played to its end. Two
of the values are the time (`start.t`, `clock.t`; `TIME_KEYS` in
`tools/probecmp.py`).

| Compared with stock | Values that differ, but for the time |
|---|---|
| default: pruned root, image | none |
| the image as a whole guest: started by its own init in the rig of `test/native`, with the profile seed, the environment `qtb-session` gives the browser, its own X server and the GUI agent | none (lean: none but those of the lean image, below) |
| control: the same with the two-line policy file and without the sound server, which is what the images before the review were | 6: `navigator.serial` and with it the list of `window`'s properties; whether `resume()` settles and the state of the context after it; whether the audio element plays, and at what rate |
| lean: pruned root, image | 97 of 588, all of the kinds listed in `tests/lean-differences.txt`; between pruned root and image none |

* **Default: a page sees a stock browser**, as far as these 587 values
  go.
* **One answer is left out**: which modifiers are on, in the events of a
  modifier key itself (`metaKey` when Meta is pressed, say). The browser takes
  it from the X event that follows the key's, if that has arrived yet
  (`widget/gtk/nsGtkKeyUtils.cpp`). About one recorded run in ten, of stock
  browsers and of this one, differs from the others in one of these, and the
  comparison then failed for no reason.
* **Of two answers only a part is compared**: `misc.date.gran` and
  `misc.perf.gran`, the steps in which `Date.now()` and `performance.now()` are
  seen to advance (16 and 17 ms; 16.667 ms). On a busy machine the page misses a
  step and lists 33 ms as well; the stock browser itself did so beside three
  busy loops (`test/native/README.md`). The comparison looks at the smallest step.
  What is lost with that: a clock that skips steps by itself would not be seen.
* **Another screen**: `QTB_NATIVE_SCREEN=1366x768 tests/probe-parity.sh` runs
  every browser of the comparison, the stock one too, on a screen of that size.
  The traced runs of the build ignore the variable.
* **Compared once by hand** (stock against the whole guest, native): the
  headers of the page's requests, byte for byte the same but for the path;
  the time between two animation frames; `outputLatency` and the steps of
  `currentTime` while sound plays; `navigator` and the global names in a
  worker; the largest `ArrayBuffer` and `WebAssembly.Memory`. No difference.
  How deep a script can recurse varied by a few per cent within each browser.
* **Lean: a page that asks can tell.** There is no WebGL, no H.264, no AAC,
  and in MP4 no FLAC, MP3 or Opus; `tests/lean-differences.txt` lists the
  values, and the test fails for any other. It is not the default for that
  reason. One detail misled earlier versions of this file and of
  `docs/tb-probe/README.md`: a lean browser *may say* that it plays AAC, and
  FLAC in MP4, when the first page of a session asks right away, and takes it
  back within 5 s; then, and on every page after that, the answer is no
  (`canPlayType`, `isTypeSupported` and `mediaCapabilities`, asked at once,
  after 5 s and after 30 s; the default variant says yes each time).

The older claims in this place rested on 167 values and on a browser from
our own pool as the reference, with our policy file and without sound: that
comparison could not see either defect.

## Tests

All need root and a built tree; `QTB_LEAN=1` selects the lean variant.

| Test | Checks | Last result |
|---|---|---|
| `tests/update-check.sh` | no browser or add-on update request with the policy, with a new profile and with the seed and overdue timers; the controls without the policy do ask | PASS (default and lean) |
| `tests/closure-check.sh` | stages have no forbidden entries and no X server GLX module, libraries resolve, no lookup lost and no listed directory thinned out by pruning, in a start, the probe page and a session with all dialogs | PASS (default and lean, about 7 minutes each) |
| `tests/seed-check.sh` | scrubbed seed has none of the seeding identifiers; two starts get different ones and leave `onion-aliases.json` alone; probe page works; then `tests/alias-check.sh` | PASS (default and lean) |
| `tests/alias-check.sh` | the unit tests below; the stage's `onion-aliases.json` is right for the browser; the browser uses it after activation and after a failed update, and does not know the name without it ("Onion aliases") | PASS (default and lean), 7 checks |
| `tests/test_onion_aliases.py` | `tools/onion_aliases.py` with a rule set and keys of its own: the exact file; wrong signature, key, salt length, time stamp, module, key definition, malformed rules, no network | 19 tests pass |
| `tests/alias-live.sh` | **needs network**, not part of `test/run-all.sh`: the real browser's own update writes the same file as the tool | PASS (default) |
| `tests/probe-parity.sh` | a page sees no difference between a stock browser on an ordinary desktop and the pruned root, the image and the whole guest; lean: exactly the listed ones; the controls (old policy file, no sound server) differ | PASS: default 587 values, only the 2 times differ; lean 97 listed ones, no other; the control 6 (last run: both variants, with the whole guest; the default also on a screen of 1366x768) |
| `tests/audio-check.sh` | no sound server before a page opens an audio device; then one, as uid 1000, with a device that keeps time; after a kill, a browser restart and its own end; without it the page notices | PASS (default and lean), 13 checks each |
| `tests/session-check.sh` | the finished image as a whole guest, in the rig of `test/native`: the GUI agent reports 18 pointer shapes rightly; no sound server at "ready", one under `qtb-session` after a click; closing the browser during a sound ends the guest | PASS (default and lean), 24 checks; 18 of them fail on the image before this change |
| `tests/test_tools.py` | on small trees and processes: `config/base-paths.txt` entries, `closure.py lost`, `mkprefetch.py` (measuring again changes nothing), `probecmp.py diff`, each defect `usecheck.py` is there for, that the sound server is not counted when a browser ends, and that the build's traced runs keep their screen; run by `closure-check.sh` | 27 tests pass |
| `tests/image-check.sh` | image mounts; SHA-256 as in the manifest; no setuid/setgid/device/FIFO/socket; no X server GLX module; one timestamp; users and groups; `/bin/sh` runs; ownership; content equals `.files`; prefetch list readable and without numbers; pointers, icons, file types, SVG loader, sound server and policy file complete (`tools/usecheck.py`); `onion-aliases.json` present, owned by uid 1000 and right for the image's browser; a content hash per stage in the manifest, compared with the stages as they are; with `QTB_CHECK_REBUILD=1` two builds identical | PASS (default and lean) |
| `tests/mkimage-check.sh` | on a small test tree: stage hashes in the manifest and what changes them; the same image from a copy of the stages in another place; missing and wrong onion alias rules; `mkimage.sh` waits for an exclusive holder of the stage lock and gives up after the timeout; `install_stage` waits for a reader and swaps whole stages; a second `mkimage.sh` for the same variant waits; a stage rewritten by a writer without the lock is detected; a failed run keeps the previous image; `QTB_EROFS_COMPRESS` (lz4hc image mounts and has the same content; unknown algorithm fails; `none`) | PASS, 35 checks |
| `tests/bench-glx.sh [RUNS]` | measurement: the browser on an X server with and without GLX (in the pool) | see "Memory" |
| `tests/bench-seed.sh [RUNS]` | measurement: empty, full and scrubbed seed | see above |
| `tests/bench-image.sh [RUNS]` | measurement: warm and cold starts from the image, with and without prefetch | see above |
| `tests/bench-variants.sh [RUNS]` | measurement: default and lean image, alternating | see above |
| `tests/memory.sh [RUNS]` | measurement: Pss at idle | see above |
| `tests/bench-compress.sh [RUNS]` | measurement: uncompressed, lz4hc and zstd image, warm, cold and on a throttled disk | see "Compression" |
| `tests/memory-limit.sh [RUNS]` | measurement: several tabs in guests of decreasing size (memory cgroup) | see "Memory sizing" |

That the newer checks can fail was tried once each, on a modified copy of
the sources: without the comparison of the stage hashes after the merge,
without the shared lock, without the per-variant lock and with the old image
removed before the new one is written, `mkimage-check.sh` reports the
matching check as FAIL (all but one or two pass); `closure-check.sh` stops with
"stage 10-base ships .../libglx.so" on a copy of the stage that has the
module.

The shell scripts (33) pass `shellcheck -x`, the Python files (22) `flake8
--max-line-length 120`; they use the standard library only.

## Known limits

* No test and no measurement of this directory runs in a Xen guest. Start
  times are those of a 4-core container with other work running on it; they
  say what differs between configurations, not what a qube will show.
* No test here boots the image in a virtual machine. `tests/session-check.sh`
  starts its init, X server, agents and browser in namespaces, without Xen;
  `test/e2e/qtb-e2e.sh` boots it on the Xen bench and loads pages; its results
  with the images described here (`39dfe0f8...`, lean `47cc0aeb...`) are in
  `test/e2e/README.md`. The X server packages are included whole, on the word of the
  package lists, not of a trace.
* The closure is what four traced scenarios touched, plus the sets in
  `config/base-paths.txt`. A code path none of them reached (an
  accessibility module, a locale other than en-US) may look for a file that
  is not there. Such lookups fail the same way as on a minimal Debian without
  that package. What is known to be missing is in "What the traces did not
  show".
* The probe page is the measure of "web-visible". It covers 587 values;
  a difference it does not ask about would not be seen. One thing an earlier
  test showed by accident: a page that loads in a just-created content
  process can see a transient inner size (533x47 once, in the pool run)
  before the real one; that is upstream behaviour, and the tests reload the
  page before comparing.
* Timing is not compared: how long the first `resume()` takes, for example,
  differs between a server that runs already and one that has to be started.
* With a profile whose extension storage is new (every boot), a page named
  on the command line can load while NoScript is still starting and then
  has its scripts blocked. `browser.cmd` passes no URL, so the guest is not
  affected, but anything that later opens a URL at start should know.
* NoScript is the version the Tor Browser tarball bundles until the image is
  rebuilt; a stock Tor Browser updates it by itself in between. That is the
  price of "updating means rebuilding the image", and it is one line in
  `config/policies.json` to give it back.
* The tests of sound are native, in the pruned root and in the whole guest
  of `test/native`. On the Xen bench it was tried once by hand
  (`tools/audio-page.html`, the image of sha256 39dfe0f8...): no server before
  the click, none after the page had loaded, one as uid 1000 after it, and the
  domain ended when the window was closed during the sound. There `resume()`
  took 4.9 s and the clock of the sound ran at 0.77 of real time, which says
  how slow the emulated machine is and nothing about a real one.
* The session of `tools/ui-exercise.sh` clicks through dialogs and checks that
  each opened; whether what they show is right was judged once, by eye, from
  the screenshots. No test does that.
* The 28 identifiers are those found by comparing profiles of independent
  runs (`docs/tb-probe` section 5 and again here) and enumerating what is
  random in them. A random value of a kind that comparison did not show
  would not be scrubbed. The telemetry ids in `datareporting/` are the
  fixed placeholder values of a browser with telemetry off, not random.
* The seed carries the time it was made: `times.json` (`firstUse`) and the
  "last run" times of the browser's timers in `prefs.js`. They are the same
  for every user of an image.
* The Mesa shader cache in the seed is keyed by the build machine's CPU
  features. On another CPU it is not used (about 2 MB of dead weight);
  nothing depends on it.
* Debian's `libavcodec61` links 78 MiB of codec libraries, encoders
  included, that are in the image only for its sake; most of them are read
  at every start of the default variant. A decoder-only FFmpeg build would
  remove them.
* The pool is whatever the Debian mirrors served on the build day; the
  manifest records it, but a later build gets later package versions.
  Only the image step is reproducible bit for bit, given the same stages
  ("Same stages, same image").
* In a pool hit the onion alias rules are as old as the image, for up to 24
  hours after the browser's start ("Onion aliases").
* The onion alias rules were compared with those of one real update, of one
  rule set. That the tool treats odd rules as the browser does was tried
  once by hand, with the browser's module running in Node.js on the rules of
  the unit tests: same file.
* `steps/50-seed.sh` reads `rootfs/tb-root` through a symlink without
  changing the tree behind it (tried by hand; no test in the suite).
* The stage lock is advisory. Against a writer that does not take it (none
  of ours), `mkimage.sh` only detects a stage that changed while it was
  read, and has to be run again.
* Compressed images were built, mounted and benchmarked natively, never
  booted; the default image is uncompressed.
* The memory figures are those of this machine's kernel with a memory
  cgroup standing in for a small guest. What kernel, X server and Qubes
  agents take in a real guest is an estimate from another component's
  numbers ("Memory sizing"); no guest of 2000 MiB or less was run with the
  browser by this component.

## Moving to a new Tor Browser release

An image must not be kept past the next release: nothing in a session says
that it is out of date. In this order:

1. **Version, hash, time stamp.** In `lib/common.sh` set `QTB_TB_VERSION`, run
   `../../fetch.sh` (it puts the new `tor-browser-linux-x86_64-<version>.tar.xz`,
   its `.asc` and the current public key in `$QTB_DL`), then set `QTB_EPOCH` to
   the time stamp of the files in the tarball (`tar -tvJf`). There is no pinned hash
   to edit: `steps/20-tb-install.sh` accepts a tarball signed by a subkey of
   the primary key `TB_KEY_FPR` and nothing else. Compare the SHA-256
   that it prints with the one torproject.org publishes. A new
   subkey comes with the public key that `fetch.sh` gets; a new *primary* key is a decision for a person, not an edit.
2. **Onion aliases.** The `seed` step stops if `OnionAliasStore.sys.mjs` has
   changed: compare the old and the new module, adapt `tools/onion_aliases.py`
   if the update code or the key's definition is another, then enter the
   module's new SHA-256 there.
3. **Policies.** `./build.sh tb`, then look in the new `omni.ja` for every use of
   `Services.policies` and in `Policies.sys.mjs` for what is done when any
   policy is active ("What else an active policy changes").
4. **Trace again, both variants**: `sudo ./build.sh trace base seed stage
   image prefetch`, then the same with `QTB_LEAN=1`. Look at the screenshots
   of the session (`$QTB_BUILD/rootfs/trace/default/ui/*.png`):
   `tools/ui-exercise.sh` finds the buttons by access keys and, for "Print
   using the system dialog", by position, and a dialog that did not open is
   not traced.
5. **Tests**: `tests/closure-check.sh`, `seed-check.sh`, `update-check.sh`,
   `probe-parity.sh`, `audio-check.sh`, `session-check.sh`, `image-check.sh`,
   for both variants.
   `probe-parity.sh` compares with the stock browser of the *new* tarball.
   `seed-check.sh` counts the random identifiers; compare two fresh profiles
   for new kinds of them (`docs/tb-probe/README.md` section 5).
6. **Debian and the kernel**: every run of the `pool` step upgrades the Debian
   packages, and a full build runs it. The kernel stays at the version pinned
   in `kernel/build.sh`; an update means a new archive name and a new SHA-256
   there, the signing key stays.
7. **Records**: `manifests/` and the figures in this file. `docs/install.md`
   tells the user how a new image gets into dom0.

## Deviations from DESIGN.md

DESIGN.md has since taken up what earlier versions of this list said (among
others the policy file, `browser.env`, the scrub, the prefetch list format,
where the lean stages live, `20-agents.files`, the stage lock, compression
and the merged `/usr`). What remains:

* **The manifest also records the compression** (line `compression`).
* **More than the module left with GLX.** Section 5 says the X server's GLX
  module is not shipped; three client-side libraries that the browser loads
  only when a server offers GLX are no longer in the base either, because
  the traced runs now use a server without it.
* **`mkimage.sh` does more than merge and check**: it sets every owner to
  root before applying `.perms` (stage directories need not be created by
  root-owned tools), generates `/etc/ld.so.cache`, gives every inode one
  timestamp, and writes `<image>.manifest` and `<image>.files`. `.perms`
  lines are split from the right, so a path may contain spaces (none does
  at present; before the scrub the profile has a `Profile Groups`
  directory).

* **More than the pointers.** Section 5 asks for the whole cursor theme; the
  image also completes the icons, the descriptions of the file types, the
  loader for SVG images and GTK's print modules, which had the same defect.

## Proposals for other components

* **A decoder-only FFmpeg** and a way to keep the browser from loading Mesa
  at every start would remove about 200 MiB of start-up reads from the
  default variant, and need not change what a page can observe. In the traced
  start to about:tor the browser's `glxtest` helper loads Mesa
  (`libEGL_mesa`, `libgallium`, `libLLVM`) half a second after exec, and a
  sandboxed child loads `libavcodec` a little later, although no page asked
  for WebGL or media. Neither change was tried.
