# dom0 component

Everything of qtb that runs in dom0 of Qubes OS R4.3: installer, launcher,
measurement tool, qrexec policy, menu entry. No compiled code.

**Status: written from the release4.3 sources and tested against mocks.
None of it has run on a real Qubes system.** `NOTES.md` lists, for every
fact and every command the scripts rely on, the source file and line where
it was verified, or says that it is an assumption.

| file | what it is |
|---|---|
| `NOTES.md` | what the Qubes sources say about templates, kernels, features, preloaded disposables, the Admin API, policy, menus, the GUI daemon launcher and console logs |
| `install.sh` | creates or updates `qtb-template`, `qtb-dvm`, kernel directory, policy, launcher, menu entry; idempotent; `--dry-run`; one run at a time (lock) |
| `uninstall.sh` | removes exactly what `install.sh` created; takes the same lock; finds what would stop it before it changes anything |
| `qtb-launch` | the click: `admin.vm.CreateDisposable` then `admin.vm.Start` on qubesd's socket; afterwards a reminder when the browser in the image is old |
| `qtb-bench` | measurement on a real machine: modes `status`, `hit`, `cold`, `refill` |
| `30-qtb.policy.in` | policy template: the nine lines of DESIGN section 7; `@TORVM@` and `@ALLOW_OPTIONS@` replaced by the installer |
| `qtb-tor-browser.desktop` | menu entry |
| `mkdist.sh` | assembles the bundle that `install.sh` takes and prints the commands that copy it into dom0 (run in the build qube) |
| `tests/` | fake qubesd, PATH shims for the `qvm-*` tools, fake GUI daemon, unit tests, runner |

User documentation: `../docs/install.md`, `../docs/measure-on-qubes.md`.

## Build and test

There is nothing to build. To make a bundle from the other components'
outputs:

    QTB_BUILD=... dom0/mkdist.sh [--image FILE] [--kernel-dir DIR] [--out DIR]

`../build.sh dist` does this after checking the image; `../build.sh` without
arguments builds everything the bundle needs first.

To run all checks (about six minutes in the last run here, of which
`test_install.py` took 323 s, on a machine that others used too):

    QTB_BUILD=... QTB_REFS=... dom0/tests/run-tests.sh [-v]

Needs bash, python3 (3.13 was used), shellcheck; optionally Xvfb,
python3-xlib and xdotool (window tests, skipped without the first two),
desktop-file-validate, and the qubes-core-qrexec sources under
`$QTB_REFS/guest-r43/` (policy tests, skipped without) and the
qubes-core-admin and qubes-gui-daemon sources next to them (the policy
files a system ships, copied into the test's policy directory, and the
script behind `admin.vm.volume.Import`, which makes the copy in the tests of
an interrupted import; the tests that need them are skipped without).
`fetch.sh` does not get those two: clone them from github.com/QubesOS; the
tags v4.3.55 and v4.3.21 were used here. One test packs the real `$QTB_BUILD/out/qtb-root.img` when it exists. Work files
go to `$QTB_BUILD/dom0/`; the sources are copied there before use.

What the runner covers:

* shellcheck and `bash -n` on the four shell scripts;
* all Python files compiled and both tools' `--help` run under `-W error`;
* `test_launch.py` (41 tests): wire format, pool hit, pool miss, qubesd
  exceptions, refused request (empty answer), malformed answers, slow
  daemon, silent daemon (timeout), missing socket, a listen queue that is
  full, usage errors; then a socket that answers what qubesd never would
  (names that are not qube names, names of existing qubes that are not
  disposables, such as `sys-net` or `dom0`: no Start request is sent for
  any of them; broken first bytes; error answers whose message contains
  `%` sequences, which must come out unchanged, invalid UTF-8, escape
  sequences, line breaks, markup or 300 kB of text, on the terminal and in
  the notification; an answer in single bytes, one without end, one that
  trickles past the
  timeout), and the "slow" notice when its moment passes between the two
  requests. The reminder about an old browser: asked for only after both
  launch requests have been answered (the order of the requests at the
  socket, and a qubesd that takes its time with the date while the launch is
  complete), shown from the 31st day on, not on the 30th, not without a
  date, not with a date that makes no sense, never changing the exit status,
  given up after 5 s, and naming a section of `docs/install.md` that exists;
* `test_policy.py` (18): the rendered policy loaded by the real
  `qrexec.policy.parser.FilePolicy`. Alone: the nine rules compared with
  DESIGN section 7 field by field, the real linter, 26 example calls to
  the two qtb services (targets by name, by uuid, `@dispvm:...`,
  `@adminvm`; near-miss service names; with an argument), a target that
  does not exist, ordering against later and earlier files. `autostart`:
  what the parser accepts, and the decision for a Tor qube that is
  running, halted, paused or in transition, with and without
  `autostart=no`. Together with the policy files of a stock R4.3 in the
  same directory (see "Policy" below): 25 calls of a browser qube decided
  without and with our file, printed side by side with `-v`; every service
  the shipped files name, to every kind of target, with and without an
  argument, from a disposable and from `qtb-dvm` (760 calls: all refused
  silently); the same services called by six untagged qubes, the Tor qube
  and `qtb-template` among them (2204 calls: every decision identical
  with and without our file); and the calls into a browser qube, which
  our file does not decide. The clipboard, one case per direction, asked
  the way the GUI daemon asks (the function behind `policy.EvalSimple` of
  the real policy daemon, with a stand-in for `pyinotify`): out of a
  browser, into a browser, between two browsers, and with a stricter rule
  of the user's in an earlier and in a later file;
* `test_bench.py` (13): `qtb-bench` end to end with Xvfb as the X server
  and a small X client playing the GUI daemon: window detection through
  `_QUBES_VMNAME`, content sampling, guest log lines, refill timing, cold
  mode emptying and restoring the pool (also on Ctrl-C) and waiting for
  the discarded preload to be gone, an X event that names no window
  (MappingNotify), xdotool fallback; `status` naming the browser's version
  and date, and the two commands that fill an empty pool; escape sequences
  in the guest's console log or in an error text not reaching the terminal;
* `test_install.py` (94): fresh install (every setting of DESIGN section 2
  asserted, the two template features included and set before the image
  is imported), second run (no changing command issued, state and files
  identical), changed option (pool emptied, one setting changed, pool
  refilled), `--socks-port` and `--ready-timeout` set, changed and removed
  again, `--memory` at its two limits, `--no-autostart` and back, the
  template features added to an installation that predates them, the lock (a second `install.sh` or `uninstall.sh` refused while
  one is at work, dry runs not blocked and not locking, a run killed with
  SIGKILL leaving no lock behind and the next run refilling the pool, a
  missing `/run/qubes`), the states an interrupted run leaves and the two
  documented ways out of an unmarked template, the section of
  `docs/install.md` that the refusal names existing under that title,
  image update, refused update while a browser runs, kernel
  update, discarded preloads that outlive the queue (waited for; reported
  when they stay), a failing `qvm-ls`, failure in the middle and SIGINT or
  SIGTERM while the pool is empty (pool size restored), `--dry-run` in
  three situations, refusals (corrupt file, file missing from SHA256SUMS,
  missing Tor qube, foreign qube or file with a qtb name, bad arguments),
  `mkdist.sh` replacing only a bundle of its own, uninstall (exact
  removal, refusal, `--force`, `--dry-run`, twice, foreign objects, a
  browser that ends before it is killed, a disposable that was created and
  never started, `qtb-dvm` or `qtb-template` itself running, `qtb-dvm` as
  the default disposable template or the management disposable template of
  the system or of another qube, another qube based on `qtb-template`,
  another qube or the system using the kernel, a qubesd that does not answer
  or goes away half-way). Further:
  - *version and date of the browser*: read from the image and not from the
    clock, two different ones or none stop `mkdist.sh`, a damaged
    `qtb-image.info` stops `install.sh`, the two features are set, also on
    an installation without them and without emptying its pool, and every
    run ends with the warning that nothing updates the browser;
  - *an import that ends early*: the data is copied by the real
    `admin.vm.volume.Import` script of qubes-core-admin, qubesd's two halves
    of an import and the leftover of an LVM pool are modelled. Ctrl-C, a
    closed terminal, a killed `qvm-volume`, a service that is still at work
    (left alone), an import that had been completed when the signal was
    handled (with the answers of LVM and of the other pool drivers; going
    back to the old bundle works), a dry run that is interrupted (ends
    nobody's import), `kill -9` followed by a second run that says what to
    do, and the command in `docs/install.md` being the one the script prints;
  - *checks before anything changes*: too little space in the pool, a pool
    that does not tell its size, an empty pool that is filled again,
    `qtb-dvm` running or being the default disposable template, the notice
    for `--net tcp`;
  - *policy files that sort earlier*: which rules are listed and which not;
  - *the commands that `mkdist.sh` prints*, run as printed: they copy the
    bundle, and with a manipulated list they write nothing outside the
    directory.

Last complete run (2026-12-25, native, in the development container, while
other jobs used its 4 cores): 166 tests (41 + 18 + 13 + 94), all passed,
nothing skipped; shellcheck 0.9.0 and `desktop-file-validate` clean.

Each change was also checked the other way round, by running the tests
against a copy of this directory without it. Each was caught:

* one change taken out of ten copies: `install.sh` without the lock (3 tests
  fail), `uninstall.sh` without it (1), no `prohibit-start` (4), no
  `skip-update` (2), `--socks-port` not applied (2), `--no-autostart` not
  applied (2), the policy without its last two lines (6), the policy
  allowing any argument (3), the launcher accepting any qube name (3), the
  launcher without the checks of the answers (4);
* the exit handler of `install.sh`: not ignoring further signals (1),
  not waiting for the import service (1), not restoring standard error (2);
* the policy without the clipboard line (4 of 18), the launcher without the
  reminder (6 of its 8 tests), `qtb-bench` without the hint (1);
* `install.sh`, `uninstall.sh` and `mkdist.sh` as they were before the image
  date, the import handling and the checks in advance were added: 23 of the
  39 tests that those classes had then fail;
* `mkdist.sh` without the check of the names in the printed loop (1);
* the scripts as they were before the last review: all 11 tests that it added
  or extended fail (2 of the launcher, 2 of `qtb-bench`, 7 of `install.sh` and
  `uninstall.sh`); `install.sh` without removing the image's hash before the
  import: 1;
* `uninstall.sh` without the check of `management_dispvm` (1 of its 17 tests),
  without the check of the kernels (2), without the one of `default_kernel`
  (1), counting `qtb-dvm`'s own settings (2), its own qubes (12) or kernels
  without the marker (1).

The mocks implement the tools' behaviour as read from the sources
(`tests/mock_qubes.py`, `tests/fake_qubesd.py`); a test that passes proves
the scripts' logic against that model, not against Qubes.

## Design decisions

**Launcher.** `qtb-launch` always sends CreateDisposable and then Start.
On release4.3 `admin.vm.Start` returns success without doing anything when
the qube is not halted (`NOTES.md` section 5), so after a pool hit the
second call is a cheap no-op, and after a miss it boots the new qube. The
window after a hit does not depend on the second call: qubesd unpauses the
preload and marks it used inside CreateDisposable, and that event makes
dom0's GUI daemon launcher attach. The launcher tolerates
`QubesVMNotHaltedError` from Start anyway, as the official client does.
With `--time` it asks `admin.vm.CurrentState` between the two calls to
report `pool result=hit|miss`; without `--time` it does not ask, because
the answer would change nothing.

After 0.7 s without an answer it shows a desktop notification ("starting a
new disposable"), and one on failure; both are best effort (`notify-send`).

*The reminder.* Nothing updates the browser in the image, so the launcher
says when it is more than 30 days old: Tor Browser is released about every
four weeks. The date is the feature `qtb-image-date` on `qtb-dvm`. It is
asked for with a third request (`admin.vm.feature.Get`) after qubesd has
answered both requests of the launch, so it cannot delay the browser; the
launcher only ends later (next section). It gets 5 s; whatever goes wrong
with it is ignored. `--no-notify` switches it off with the other
notifications. The clock compared with is dom0's.

`--timeout` bounds each request including the connect, and an answer of
more than 1 MiB is refused. A failing state query of `--time` is reported
as `pool result=unknown` and does not stop the launch.

What comes back from the socket is treated as data. The name answered by
CreateDisposable must be `disp` followed by 1 to 8 digits (qubesd builds
it as `"disp" + str(dispid)` with a dispid below 10000), or nothing is
started and the launcher exits with status 4: the second request is
addressed to that name, and a launcher that started whatever name it was
given would start any qube of the system. The check costs one comparison
of a short string. An error answer carries the exception's message
already formatted (`qubes/api/__init__.py:461`); it is never used as a
format string. It can quote what a qube has supplied, so characters that a
terminal would act on are replaced and at most 1000 characters are shown.
In the notification `&`, `<`, `>` and backslashes are escaped as well: the
notification daemon reads the body as markup, and `notify-send` decodes
backslash sequences in it. (Tried with `notify-send` 0.8.3 and a stand-in for
the daemon on a private bus, native: before, `\033` in an error text became
an escape character and `\377` crashed `notify-send`. Without any daemon it
ends within 20 ms with a line on stderr.)

**Interpreter flags** (`#!/usr/bin/python3 -IS`), chosen by measurement
(next section): `-S` skips the `site` module, which the script does not
need (no third-party imports) and which costs about 4.5 ms; `-I` keeps
environment variables and the current directory out of the import path,
which matters for a program started from a desktop session. The script
uses the C module `_socket` directly, since `socket.py` alone costs about
10 ms to import, parses its few options by hand (argparse: 4.5 ms), and
reads the environment through `posix` (importing `os` under `-S`: 2 ms).
`-B` made no measurable difference and `/usr/local/bin` is not writable
by the user anyway; not used.

**Installer.** Every setting is read and written only when it differs.
Properties are made explicit even when the default has the right value
(a `netvm` default can change under you). `netvm` and `audiovm` are set on
`qtb-dvm` as well as on the template, because unlike memory or kernel they
are not inherited from a template. `kernelopts` is the content of both
`default-kernelopts-*.txt` files of the kernel directory, joined, because
with `no-default-kernelopts=1` Qubes passes `kernelopts` and nothing else.
Preloaded browsers do not pick up changed features, so the pool is emptied
before any such change and enabled again as the very last step; if the
installer fails or is interrupted (SIGINT, SIGTERM, SIGHUP) in between, it
puts the previous pool size back. "Emptied" means that the disposables
that were queued no longer exist, not only that qubesd's list is empty
(`NOTES.md` section 4). An image or kernel update is refused, before
anything is changed, while a browser of `qtb-dvm` is open, and also when
the qubes cannot be listed. What the installer creates is marked (feature
`qtb-managed`, file `.qtb-managed`, a marker line), and unmarked objects
with our names are never touched, by either script. `--torvm` may not be
dom0 or one of the two qtb qubes.

*One run at a time.* Both scripts hold an exclusive `flock` on
`/run/qubes/qtb-install.lock` from before their first look at the system
until they exit; a second run stops at once and says so. The kernel drops
the lock with the process, so a killed run leaves the file but no lock,
and the file is in a directory that is emptied at boot. `--dry-run` takes
no lock and creates no file: it changes nothing, and it is what one runs
to see what a waiting installer would do. The file is only ever opened
for reading (which is enough for `flock`), so a file left by another
user of group `qubes`, or by root, serves as well.

*The template is never started and never updated.* `qtb-template` exists
to hold the image; its root volume is erofs and there is no package
manager in it. The installer sets two features on it (`NOTES.md` section
3 has the source lines): `prohibit-start`, whose value is the rationale
qubesd shows when it refuses the start, and `skip-update=1`, which keeps
the template out of the updater's lists. Neither is inherited:
disposables take their features from `qtb-dvm`, and a start prohibition
on a template explicitly does not extend to qubes based on it. The image
import does not start the template (qubesd refuses an import into a
*running* qube), so the features are set first, and `uninstall.sh` removes
a halted template without starting it.

*Interrupted runs.* On SIGINT, SIGTERM, SIGHUP and on any failure the exit
handler ends an import that was running and restores the pool size; further
signals are ignored while it works. Ending the import is needed because
qubesd is told the end of an import by a service script, and a script that
is killed tells it nothing: on LVM and ZFS every later import is then
refused, also after a reboot (`NOTES.md` section 1 has the sources and what
each pool driver does). The handler waits until that service is gone and
then reports the import as failed, which removes the half-written volume and
nothing else. If the service does not end within 10 s, or qubesd answers
something unexpected, it changes nothing and prints the command. A dry run
begins no import and never ends one.

A signal that reaches the script alone is handled only when `qvm-volume` has
ended, and by then the new image may be in place. The handler cannot tell
(`NOTES.md` section 1), so it says only that nothing half-written is left.
`qtb-image-sha256` is therefore removed right before an import begins and
written when it has succeeded: while the feature is there, the volume holds
that image, and while it is not, the next run imports, whichever bundle it is
given.

After SIGKILL or a power loss three states are possible, and each is covered
by a test and by `docs/install.md`, "After an interrupted run": the pool
left at 0 (the next run with the same options sets it back; `qvm-features
qtb-dvm preload-dispvm-max N` does the same by hand); an unfinished import,
which the next run recognises by qubesd's message and answers with the way
out, but does not end by itself, because it cannot tell it from an import
that somebody else is running; and a qube that was
created but not yet marked. The last one the scripts refuse to touch, by
design: they cannot tell it from a qube of the user's with the same name.
The message names the document section; the user either removes the qube or
marks it (`qvm-features qtb-template qtb-managed 1`), and the next run
completes it.

*Checks before the first change.* `install.sh` stops, or in a dry run says
that it would stop, when a browser or `qtb-dvm` itself runs and the image or
the kernel is to be replaced, when the storage pool has less room than the
image and 1 GiB, and when `qtb-dvm` is the system's default disposable
template while dom0 has a pool size of its own (Qubes would then ignore the
one on `qtb-dvm`, and the installer would wait in vain for the pool to
empty). `uninstall.sh` looks for what would make `qvm-remove` refuse before
it empties the pool: a browser that is open, `qtb-dvm` or `qtb-template`
running, `qtb-dvm` named as default disposable template or as
`management_dispvm` by the system or a qube, another qube based on
`qtb-template`. It also looks for what nothing in Qubes would refuse: a qube,
or the system's `default_kernel`, with one of the kernels it is about to
delete; such a qube would not start any more. (`install.sh` keeps the kernel
directory of an earlier version in the same case, and says so.) And it stops when qubesd does
not answer. `qvm-check` fails then as it does for a qube that does not exist,
and the script would take the kernel and the policy away from under qubes
that are still there.

*What the last lines say.* That nothing updates this browser and what to do
about it; with `--net tcp`, that the mode is as tight as the Tor qube's
firewall; and each rule in a policy file sorting before `30-qtb.policy` whose
source can be a browser qube, with file and line. The last is a reading aid
and no evaluation: whether such a rule is a problem is for the user to say.

*An empty pool.* qubesd fills the pool when something happens, never on its
own (`NOTES.md` section 4). When a pool of the right size is empty,
`install.sh` sets the size to 0 and back, which counts as something
happening.

*Two image features.* `qtb-image-browser` and `qtb-image-date` are on
`qtb-dvm`, where `qtb-launch` and `qtb-bench` read them. `qtb-image-sha256`
is on `qtb-template`, because it records what that qube's root volume holds;
it disappears with the volume. The first two are for people and change
nothing in a browser qube, so they are written without emptying the pool.

*Optional settings.* `--socks-port N` (with `--net tcp`
only) sets `vm-config.qtb-socks-port`; without it the feature is removed
and the guest's default 9150 applies. `--no-autostart` puts `autostart=no`
on the two allow lines of the policy (next paragraph).

*Limits checked by the installer.* `--memory` below 700 is refused and
below 800 gives a warning; both numbers are the browser measurements of
DESIGN section 2. `--ready-timeout N` (1 to 86400, the range the guest
accepts) sets `vm-config.qtb-ready-timeout`, without it the feature is
removed and the guest's 45 s apply. The installer does not touch
`qrexec_timeout`: qubesd gives up on a preload after that (60 s by
default), so a longer wait in the guest needs a larger value there too.

**Policy.** Exactly the nine lines of DESIGN section 7: the two allow
lines (argument `+`, that is: none), a deny for every other caller,
argument or target of the two qtb services, the same again for target
`@adminvm` (dom0 is not covered by `@anyvm`), one line that keeps the
clipboard usable, and two lines that refuse *every* call of a qube tagged
`qtb`, silently. First match wins, so the allow lines stay in force. What
the last two lines change was determined
with the real parser and the policy files a stock R4.3 ships
(`85-admin-backup-restore`, `90-default`, `91-admin-default-deny` of
qubes-core-admin 4.3.55, `90-default-gui-daemon` of qubes-gui-daemon 4.3.21,
`90-admin-policy-default` and `include/*` of qubes-core-qrexec 4.3.15; not
present: the compatibility file for the old
policy format and the Admin API file that is generated at build time).
For a browser qube `disp4242`, from `tests/test_policy.py -v`:

| call | without `30-qtb.policy` | with it |
|---|---|---|
| `qtb.SocksMux`, `qtb.Socks`, no argument, target `@default` | no rule: refused | allowed, target the Tor qube |
| the same with an argument (`+9150`) | no rule: refused | refused, notification |
| `qubes.OpenURL`, `qubes.VMShell`, `qubes.StartApp+firefox`, `qubes.VMExec+id` to `@dispvm` | allowed, target a new disposable of `qtb-dvm` | refused, silent |
| `qubes.OpenURL` to `@dispvm:default-dvm`; `qubes.OpenURL`, `qubes.StartApp`, `qubes.Filecopy` to `work` | ask | refused, silent |
| `qubes.GetDate` to `@default` | allowed, target dom0 | refused, silent |
| `qubes.FeaturesRequest`, `qubes.SyncAppMenus`, `qubes.Notifications` to dom0 | allowed | refused, silent |
| `qubes.VMShell`, `qubes.ConnectTCP+22` to `work` | refused, notification | refused, silent |
| `admin.vm.List` to dom0, a service without any rule | no rule: refused | refused, silent |
| the GUI daemon's question whether text from the browser may be pasted elsewhere (`qubes.ClipboardPaste`) | ask, which counts as yes | the same |

The first line of the third row is the reason for the blanket deny: a
disposable's default disposable template is its own template
(`core/qubes/vm/dispvm.py:285`), and the shipped `@anyvm @dispvm allow`
lines let any qube start a disposable of its default, so a compromised
browser could have started further browsers, each with a shell service
call into it. Untagged qubes are decided exactly as before; calls *into*
a browser qube (dom0's `qubes.WaitForSession`, the user's file copies to
it) are not matched by our lines either. The rules for a browser qube
only hold while `30-qtb.policy` sorts before any file with a wider allow:
a user file `20-*.policy` with `* * @anyvm @anyvm allow` wins, which is
Qubes' ordering and tested as such; `install.sh` lists such rules.

The clipboard line exists because of the two lines after it. Pasting out of a
browser is not a call of the browser qube, but dom0's GUI daemon asks the
policy about `qubes.ClipboardPaste` with that qube as the source, and the
blanket deny would answer no (`NOTES.md` section 6). `ask` is the action
Qubes ships; for this question it means yes, since the key press was the
consent. Because our file comes first, a stricter clipboard rule made in
Qubes Global Config does not apply to text out of a browser; one in a file
that sorts before `30-` does.

`autostart`. The parser accepts `autostart=yes|no` on allow lines (default
yes; `qrexec/policy/parser.py`, class `AllowResolution`). With the default,
qubesd starts a halted Tor qube when the first browser calls, which with
the idle mux call of DESIGN section 6 means: when the pool fills, also
when dom0 boots, before anyone logs in. With `--no-autostart` the call is refused instead
unless the Tor qube is running (a halted, paused or starting one counts
as not running), without a notification (the rule's default for
`notify`), and the browser shows its proxy error until the user starts
the Tor qube; qtb-socks retries every 5 s at most, so the browser comes
to life within seconds of that. Both consequences are in
`docs/install.md`.

**Bundle layout**: `SHA256SUMS`, `qtb-root.img`, `qtb-image.info`,
`vm-kernels/qtb-<version>/{vmlinuz,default-kernelopts-common.txt,
default-kernelopts-nopci.txt}`, `dom0/*`; eleven files and the list of their
checksums. The kernel's name in Qubes is the directory name.

`qtb-image.info` has two lines, `browser VERSION` and `date YYYY-MM-DD`.
`mkdist.sh` reads both out of the image: the version from the browser's
`tbb_version.json`, the date from the `BuildID` in its `application.ini`.
The day of packing plays no part, so repacking an old image does not make it
look new. It finds them by searching the image for the two texts, which works
because `mkfs.erofs` stores such small files uncompressed; when it does not
find exactly one of each, it stops instead of guessing. The search takes
0.35 s for a 704 MB image in the page cache (native).

The commands it prints for dom0 fetch the checksum list first, let the user
compare its SHA-256 by eye, and take the names of all other files from the
list, so that nothing about the bundle has to be typed twice. The build qube
wrote that list, so the loop ends at a name with `..` or a leading `/`. A
dom0 user types these lines: there is no pasting into dom0. When the build directory is below
`/root`, the commands read it with `--user root`; when `QTB_BUILD` is not
set and there is no bundle under this user's home, the error names `sudo`'s
`HOME` as the likely cause.

**Bench.** Windows are found through the `_QUBES_VMNAME` property the GUI
daemon sets, with python-xlib (a dependency of python3-qubesadmin, so
present in a stock dom0); fallback xdotool (dependency of
qubes-desktop-linux-common) without content times; fallback none. Guest
milestone lines are stamped with dom0's clock when they arrive in the
console log, because the guest's clock jumps by the length of the pause.

## What was measured, and under which conditions

Only the launcher's own cost could be measured. Conditions: this
development container (Ubuntu 24.04, not Qubes, not dom0), 4 virtual cores
of an Intel Xeon at 2.1 GHz shared with other builds running at the time
(load average 1 to 2), CPython 3.13.18 at `/usr/bin/python3`, native
execution (no emulation), `nice -n 5`. Absolute values will differ in dom0;
the ordering of the variants should not.

Interpreter start alone, 300 runs each, median milliseconds
(spawn to exit, measured from a Python parent with `perf_counter`):

| command | ms |
|---|---|
| `python3 -c pass` | 14.2 |
| `python3 -I -c pass` | 14.2 |
| `python3 -IS -c pass` | 9.7 |
| `python3 -IS -c 'import _socket, time'` | 9.9 |
| `python3 -IS -c 'import _socket, time, sys, os'` | 12.1 |
| `python3 -IS -c 'import socket'` | 19.7 |
| `python3 -IS -c 'import socket, argparse'` | 24.2 |
| `/bin/true` | 1.5 |

The launcher against the fake qubesd (`tests/measure_launch_overhead.py 300
OLDFILE`, 300 runs each, interleaved, load average about 2.4), milliseconds
from the start of the process as median / minimum / 90th percentile. The
first two columns are the arrival of the complete request at the daemon:

| started as | CreateDisposable | Start | exit |
|---|---|---|---|
| as installed (`#!python3 -IS`) | 9.8 / 7.7 / 11.7 | 10.5 / 8.2 / 12.5 | 12.9 / 10.0 / 15.0 |
| as installed, and the date is asked for | 10.0 / 8.0 / 12.6 | 10.7 / 8.5 / 13.4 | 13.7 / 10.8 / 16.6 |
| the version without the reminder | 9.9 / 7.7 / 12.6 | 10.6 / 8.2 / 13.6 | 12.9 / 10.1 / 16.0 |
| `python3 -I` | 13.7 / 10.5 / 16.8 | 14.4 / 11.2 / 17.7 | 17.5 / 13.7 / 20.9 |
| `python3`, no flags | 13.7 / 10.9 / 16.3 | 14.4 / 11.3 / 17.1 | 17.4 / 13.8 / 20.9 |
| as installed, with `--time` | 10.0 / 7.8 / 12.0 | 11.2 / 8.8 / 13.5 | 13.6 / 10.9 / 16.0 |
| reference `python3 -IS -c pass` | | | 8.8 / 6.8 / 10.7 |

("As installed" without the date uses `--no-notify`, which skips that
request.) The launcher needs about 1 ms more than an empty interpreter to
have its first request on the socket; the rest is CPython's start-up. The
reminder leaves both launch requests where they were, within the spread, and
makes the process end 0.8 ms later. The fake daemon answers at once: the
last column is the launcher's total own cost, not a launch time. Single
medians move by some milliseconds with the load of the machine; earlier
series had 10.0 to 14.6 ms for the first value. The order of the variants
and the saving of `-S` did not change.

Durations that appear in the bench tests (window after 0.25 s and so on)
are delays configured in the fakes, not measurements of anything.

## Known limits

* Not run on Qubes. See the status column of the table in `NOTES.md`
  section 10 and the assumptions marked there: the dom0 user's group and sudo rights, console
  logging being on, the menu showing entries from `/usr/local/share`, the
  journal being readable.
* The mocks are simpler than Qubes in places and cannot show races with
  the real, asynchronous qubesd. One such race is known from the source and
  modelled (`MOCK_CLEANUP_LAG`, `cleanup_delay`): qubesd empties the
  `preload-dispvm` list at once and removes the discarded disposables in
  the background (`NOTES.md` section 4), so the scripts wait for those
  qubes to disappear, not only for the list. How long that takes on a real
  system, and whether other such orderings exist, was never observed live.
* The way an unfinished import is ended (`ImportEnd` with `fail`) was read
  in the sources and tested against the model and, for the service's side,
  against its real script with a stand-in for `qubesd-query`. No real qubesd
  and no real LVM or ZFS pool was involved. LVM's metadata space is not
  checked before an import.
* The reminder goes by the age of the browser, not by whether there is a
  newer one: it can come although there is no release yet, and it does not
  come in the first 30 days when an urgent release is out.
* `install.sh` does not remember options: each run applies the options
  given, defaults included. A run without `--socks-port` or
  `--no-autostart` therefore removes what an earlier run set with them.
* The blanket deny for tag `qtb`, `prohibit-start`, `skip-update` and
  `autostart=no` were verified in the sources and with the real policy
  parser; the qrexec policy daemon, qubesd and the updater of a real
  system never saw them. The policy files that a real dom0 has beyond the
  ones named above (the generated Admin API file, files of other
  packages, the user's own) were not part of the comparison.
* The lock is advisory and only between the two scripts; a `qvm-*`
  command typed while the installer runs is not held back.
* A qube that was created but not marked when a run was killed needs the
  user (see "Interrupted runs" above); the scripts do not guess.
* Screen size is the primary output's current mode from `xrandr`; with
  several monitors of different size the browser window is created for
  the primary one.
* `qtb-bench`: the content check reads pixels from the window, which needs
  the window on screen; without a compositor, an overlapping window's
  pixels count as content. "Stable" is missing when something in the
  sampled rows keeps changing. Window detection was exercised under Xvfb
  without a window manager, never under xfwm4 or with the real GUI daemon.
  Wayland sessions were not considered.
* Feature lookups by dom0's GUI daemon launcher (up to 24 Admin API calls
  per window, `NOTES.md` section 8) are not shortened by presetting
  `gui-*` features, since that would override the user's global choices;
  `docs/measure-on-qubes.md` describes the experiment.
* No option exists in Qubes to skip the menu update at disposable creation
  (`NOTES.md` section 7); it is paid at refill time, or at the click on a
  pool miss.
