# Measuring qtb on a real Qubes R4.3 machine

The project was developed without Qubes hardware. This is the protocol for
the questions that could not be answered there. Each numbered section is
one open question: it starts with the question and where it comes from
(DESIGN.md section 12, or the "Not tested" list of a component), then says
what to run in dom0, what to write down, and how to read it.

| section | open question | from |
|---|---|---|
| 1 | click to window on a pool hit, and where the time goes | DESIGN 12 |
| 2 | a pool miss: cold start and its parts | DESIGN 12, `dom0/`, `kernel/` |
| 3 | the 4.4 GUI agent against the real R4.3 GUI daemon | DESIGN 12, `test/e2e/` |
| 4 | the kernel on Xen 4.19 | DESIGN 12, `kernel/` |
| 5 | RAM per paused browser | DESIGN 12, `guest/init/` |
| 6 | behaviour after a long pause | DESIGN 12, `test/e2e/` |
| 7 | pool refill and its interference with the user | DESIGN 12 |
| 8 | the Tor qube side, in a clone of sys-whonix first | `torvm/` |
| 9 | the network path with the real qrexec | `guest/socks/`, `torvm/` |
| 10 | dom0: installer, policy, template protection | `dom0/` |
| 11 | mode `tcp` (only if you use it) | `kernel/`, `guest/init/` |

Start with `docs/install.md`, section 7 ("What to check on the first real
run"); the measurements only make sense once that list is clean.

**Marks.** As in `docs/install.md`: `[mock]` means the command was run
here against stand-ins for dom0 (a fake qubesd, programs imitating the
`qvm-*` tools, Xvfb), `[native]` that it was run as written in the
development container, `[never run]` that it was never executed anywhere.
No command in this document was ever executed on a Qubes system; each
section repeats under its heading what stands behind its commands. Expect
commands that need a correction, and report those too.

The tool is `qtb-bench` (installed to `/usr/local/bin` by `install.sh`). It
runs in a dom0 terminal of the graphical session, as the normal user. Each
measurement writes a directory with `summary.txt` (median, minimum, maximum
per metric) and `results.json` (everything recorded: launcher steps, window
events, guest milestone lines with dom0 arrival times, qubesd journal lines,
the GUI daemon's log). Send both files; the JSON is what makes a result
re-analysable.

All times are on dom0's `CLOCK_MONOTONIC`, counted from the "click": the
moment `qtb-bench` starts the `qtb-launch` process. A real click adds the
desktop's own delay for spawning a menu entry, which is not measured.

## 0. Record the conditions once

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

Put this next to the results; numbers without it cannot be compared.

    cat /etc/qubes-release
    rpm -q qubes-core-dom0 qubes-core-admin-client qubes-gui-daemon \
           qubes-core-qrexec-dom0 xen-hypervisor python3
    xl info | grep -E 'xen_version|total_memory|free_memory|nr_cpus|cpu_mhz'
    lscpu | grep -E 'Model name|^CPU\(s\)'
    qvm-ls --raw-data --fields NAME,STATE | grep -c Running
    qvm-prefs qtb-template memory; qvm-features qtb-dvm preload-dispvm-max
    qvm-features qtb-dvm vm-config.qtb-net; qvm-features qtb-dvm vm-config.qtb-screen
    qvm-features dom0 preload-dispvm-delay; qvm-features dom0 preload-dispvm-threshold
    cat /etc/qubes/policy.d/30-qtb.policy
    sha256sum ~/qtb-dist/SHA256SUMS

Also note: laptop on mains or battery, storage type, compositor on or off
(Window Manager Tweaks, Compositor), whether other qubes were busy, and
the options `install.sh` was run with. Measure with the machine otherwise
idle, and with the browser's network mode you intend to use.

## 1. Click to window on a pool hit

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12):** how long from the click to a browser
window with content when a preloaded browser is waiting, and which step
takes how much of it. The bench can show the sequence, not the time.

    qtb-bench status          # [mock]  expect "ready for a hit: yes"
    qtb-bench hit -n 10       # [mock]

Each run waits until a preloaded browser is paused, idles 3 s, launches,
waits for the window, waits for the pool to be ready again and kills the
launched qube.

Record from `summary.txt`; the rows are the split, in the order things
happen:

| metric | meaning |
|---|---|
| `click -> first request sent` | start-up of `qtb-launch` (12 to 15 ms in the development container under load; never measured in dom0) |
| `qubesd: CreateDisposable` | qubesd unpausing the preload and marking it used |
| `click -> window created` | dom0's GUI daemon launcher has started `qubes-guid`, and the daemon has created the browser's window |
| `click -> window mapped` | the window manager showed it |
| `click -> window content` | first moment the window is not one flat colour: **the number the project is about** |
| `click -> window stable` | last change of the sampled pixels before a second without change (absent when something keeps blinking) |
| `click -> guest init activated (arrival in dom0)` | the guest saw the GUI daemon connect and opened its network gate |
| `click -> pool ready again` | next browser preloaded and paused (section 7) |

Then look at how the preloaded browsers became ready, over all launches made
so far:

    grep -h 'session ready' /var/log/xen/console/guest-disp*.log

Each line should say `quiesced=1`: the browser had become quiet, and only then
was the qube paused. `quiesced=0` means that the 20 s limit ended the wait
while the browser was still working. Such a browser finishes its start-up
after the click, and every refill of the pool takes 20 s longer than it
should. The rule fired natively and never on the emulated bench, so real
hardware decides. Record the number of lines with 0 and with 1, their
`ms_since_map=`, the CPU model and what else the machine was doing.

Check the line `pool result per run`: every run must say `hit`. A run that
says `miss` belongs to section 2; if misses keep appearing, the pool is
not refilling in time (section 7) or not at all (`docs/install.md`,
Troubleshooting 2).

Where the time goes, if it is more than expected: between the reply to
CreateDisposable and "window created" lies dom0's GUI daemon launcher
(`qvm-start-daemon`). The sources show that it runs `xrandr -q` and up to
24 `admin.vm.feature.Get` calls before it spawns `qubes-guid`
(`dom0/NOTES.md`, section 8). `results.json` holds the qubesd journal lines
of the interval (`journal`, with monotonic timestamps) and the GUI daemon's
log (`guid_log`). Two optional A/B experiments, each followed by another
`qtb-bench hit -n 10`:

* Fewer feature lookups. For every `gui-default-<name>` feature that
  `qvm-features dom0` lists, set the same value as `gui-<name>` on qtb-dvm
  (`qvm-features qtb-dvm gui-<name> <value>`). Undo with
  `qvm-features --unset qtb-dvm gui-<name>`.
* No monitor layout call after the daemon starts:
  `qvm-features qtb-dvm no-monitor-layout 1` (undo with `--unset`). The
  guest already gets the screen size from the installer.

After each change empty and refill the pool, because waiting browsers keep
copies of the old features:

    qvm-features qtb-dvm preload-dispvm-max 0
    qvm-features qtb-dvm preload-dispvm-max 1

## 2. A pool miss: cold start and its parts

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12; `dom0/` and `kernel/` "Known limits"):** what
a click costs when no preloaded browser is ready, and how the minimal
guest compares with a stock disposable. Every boot time the project has is
emulated.

    qtb-bench cold -n 5       # [mock]

The tool sets `preload-dispvm-max` to 0 for the duration and restores it,
also when interrupted. Each launch creates and boots a new qube.

Record from `summary.txt`, in this order, as the split of a cold start:

1. `qubesd: CreateDisposable`: creating the qube, including Qubes' menu
   update for it (about 0.44 s in published logs; no setting avoids it);
2. `qubesd: Start`: from the start request until qubesd considers the qube
   started (volumes, domain build, kernel, qrexec connection);
3. `click -> guest init start` ... `guest session ready` ...
   `guest init activated`: arrival of each guest milestone in dom0;
4. `click -> window mapped`, `click -> window content`.

For the guest's own view of its boot, take from `results.json` the
`guest_t` values of the same lines: the guest clock starts with the kernel,
so `guest_t` of `init start` is the kernel's boot time and differences
between milestones are guest-internal durations. (Console lines reach the
log in batches; arrival times in dom0 can be later than the event by some
milliseconds, `guest_t` differences are not affected.)

Compare with a stock disposable for scale (use your default disposable
template; `default-dvm` on a standard installation):

    time qvm-run --dispvm=default-dvm --service qubes.WaitForSession </dev/null

## 3. GUI agent 4.4 against the R4.3 GUI daemon

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12; `test/e2e/` "Known limits"):** the guest runs
the GUI agent of the main branch (4.4.x), dom0 the R4.3 daemon. The bench
showed Tor Browser's window through that pair, across a pause; it had no
real dom0 and no Qubes desktop.

First the blank-window check, over all launches made so far (sections 1
and 2 leave the logs behind):

    grep -c 'xcb_shm_attach_fd failed' /var/log/qubes/guid.disp*.log | grep -v ':0$'

No output is the expected result. Every file this prints had a window
whose memory dom0's X server could not map; such a window is on screen
with frame and title and stays blank until it is resized. On the bench
this happened at 8 of 65 first connections to a freshly started X server
process, and at none of 38 once an X server had mapped one window
successfully (`test/e2e/README.md`, "The first window of an X server").
Exposed on a real dom0 is therefore the first window that any qube shows
after login. To test that case on purpose, once: log out and in, and
launch the browser before any other qube has shown a window. Record the
number of launches and the number of affected logs either way, and for
an affected one whether it was the first window of the session.

Then start one browser (`qtb-launch`, `[mock]`) and go through the list;
note pass or fail for each, and keep `/var/log/qubes/guid.dispNNNN.log`.

    grep -iE 'version|protocol|invalid|error|unsupported' /var/log/qubes/guid.dispNNNN.log

* The daemon's log shows no protocol version complaint and the daemon keeps
  running (`pgrep -af 'qubes-guid.*dispNNNN'`).
* Window appears with the coloured frame and title; its size matches the
  screen (`xwininfo`, then a click on the window, or the size in
  `results.json`), and is not larger than the monitor. Do not search for
  the window by its title: whether that begins with `[dispNNNN]` depends on
  the desktop (under KDE the GUI daemon adds it, under Xfce it does not).
  The property `_QUBES_VMNAME` names the qube on every desktop: run
  `xprop _QUBES_VMNAME WM_NAME` and click on the window.
* Keyboard: typing in the address bar; a character that differs between
  your layout and US (the layout must have reached the guest).
* Keyboard layout across the pause: with a browser waiting in the pool,
  switch dom0's layout, then launch. The browser must type in the new
  layout, and the console log has `init keyboard-layout changed=1`.
* Mouse: click, wheel, drag-select; cursor shape changes over links.
* Clipboard both ways: Ctrl+C and Ctrl+Shift+C in the one qube,
  Ctrl+Shift+V and Ctrl+V in the other. Neither direction may show "denied by
  policies". Out of the browser the line `qubes.ClipboardPaste` in
  `30-qtb.policy` decides, into it the policy of the system.
* Menus, tooltips and the address bar drop-down appear at the right place
  and disappear again (these are override-redirect windows).
* Maximise, restore, move to a second monitor, full screen (F11) and back.
* A second browser window and a download dialog open normally.
* After a pool hit the window never shows a stale or empty frame for longer
  than section 1 reports.
* Close the window: the qube disappears from `qvm-ls` within a few seconds.

## 4. Kernel boot on Xen 4.19

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12; `kernel/` "Known limits"):** the guest kernel
was only booted under Xen 4.17 inside an emulator. It is built without PCI
support and without an initramfs; on real R4.3 that combination is
unverified, and so is the kernel directory as qubesd reads it.

    qtb-bench cold -n 1 --keep          # [mock]
    less /var/log/xen/console/guest-dispNNNN.log
    sudo xl dmesg | tail -n 30

Record: the complete console log of that first boot; the `guest_t` of
`init start`; any hypervisor message that names the domain.

What to look for:

* No output at all: the kernel did not start. Note what
  `journalctl -u qubesd -e` and `/var/log/libvirt/libxl/libxl-driver.log`
  say about the start.
* Output that stops before the first `qtb` line: kernel panic or hang.
  The usual suspects are the root device (`/dev/xvda`, erofs) and missing
  drivers. The log's last lines are the finding.
* ACPI error lines early in the log are expected with this kernel
  configuration; the kernel component lists them
  (`kernel/cmdline.txt`, in the comments). Anything beyond that list is
  worth reporting.
* The clock source: the command line asks for `clocksource=tsc`. A line
  saying the TSC is unstable, or a switch to another clock source, should
  be reported with the CPU model.
* `init warn what=tmpfs-without-xattr` must not appear: it means the
  kernel in the bundle lacks an option the browser's writable directories
  need (`guest/init/README.md`).

The kernel is quiet by default. For a verbose boot change the options for
one experiment, launch, and let the installer put the configured value back:

    qvm-prefs qtb-template kernelopts "$(qvm-prefs qtb-template kernelopts | sed 's/ quiet / /') loglevel=7"
    qvm-features qtb-dvm preload-dispvm-max 0; qtb-launch --time
    bash ~/qtb-dist/dom0/install.sh ~/qtb-dist    # with the options you installed with

Also try once: suspend and resume the host with a browser open and one
preloaded, then launch. Note whether the open browser survived and how long
the first launch took.

## 5. Memory per paused browser

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12; `guest/init/` "Known limits"):** what one
waiting browser costs the host, how low `--memory` can go, and whether the
guest's fixed tmpfs shares hold under a real browser.

A waiting browser keeps its whole fixed allocation (`maxmem=0`).

    xl info | grep free_memory          # A: pool as installed
    qvm-features qtb-dvm preload-dispvm-max 0
    qvm-ls --class DispVM               # repeat until the preload is gone
    xl info | grep free_memory          # B: pool empty
    qvm-features qtb-dvm preload-dispvm-max 1
    qtb-bench status                    # [mock]  wait for "ready for a hit: yes"
    xl info | grep free_memory          # C
    xl list | grep -E 'Name|disp'

The second command returns before the preloaded disposable is gone: qubesd
takes it off its list at once and removes it in the background
(`dom0/NOTES.md`, section 4). Take B only when `qvm-ls` no longer shows it.

Record B - C: the cost of one paused browser in MiB, to compare with
`--memory`. Then find how low `--memory` can go: reinstall with
`--memory 1500`, `1200`, `1000`, `800` (the installer refuses less than
700); for each, `qtb-bench hit -n 3`, open
five ordinary sites in tabs and play a video for a minute. Record the
lowest value at which nothing crashed, the launch times, and whether the
console log shows the kernel's out-of-memory killer
(`grep -i 'out of memory' /var/log/xen/console/guest-dispNNNN.log`).

One more at the size you settle on: downloads. They live in memory, and two
limits apply. Until the save dialog is answered the data goes to `/tmp`, 15 %
of the qube's memory (about 290 MiB at the default 2000). After that it goes
to the place all of the browser's files share, 35 % (about 680 MiB). Download

* 200 MB, and answer the dialog at once: must work;
* a file larger than 15 % of `--memory`, and leave the dialog open until the
  download stops: expected to fail with "There is not enough room on the
  disk";
* a file larger than 35 %, and answer the dialog at once: expected to fail.

Record for each what happened, and whether the browser can still be used
afterwards.

If the pool stays empty at some size, read
`/var/run/qubes/qmemman-avail-mem` and the threshold from section 0: Qubes
preloads only while that much memory stays free.

## 6. After a long pause

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12; `test/e2e/` "Known limits"):** a preloaded
browser may wait for hours; the bench paused a guest for seconds to
minutes of emulated time.

The guest's clock stops while paused and is stepped forward at unpause,
and timers inside the browser all fire at once. The browser has no TCP
connection that could have timed out meanwhile; in the default mode `mux`
it does hold one idle qrexec call to the Tor qube, opened before the pause
(DESIGN.md section 6), which the first page load after the pause uses.

For pauses of 5 minutes, 1 hour and one night (do not suspend the host:
that discards the pool, which is a separate case in section 4):

    qtb-bench status                    # [mock]  note the name and the time
    # ... wait ...
    qtb-bench hit -n 1 --keep           # [mock]

Record per pause length: the summary; from `results.json` the `guest_t` of
`init activated` minus the last `guest_t` in `boot_history` (how far the
guest clock moved: it should be close to the real pause); whether the
first page (`https://check.torproject.org/`) loads and how long it takes
by stopwatch; `quiesced=` of the `session ready` line (section 1: a browser
that was paused with 0 has work left to do after the pause); and the tail of
the console log:

    grep -iE 'rcu|stall|clocksource|watchdog|hung' /var/log/xen/console/guest-dispNNNN.log
    grep -E 'socks (mux-|gate-open)' /var/log/xen/console/guest-dispNNNN.log

In the second output, a `mux-down` right after the launch followed by
`mux-start` and `mux-up` means the idle call did not survive the pause and
was replaced, which costs the first page load a moment and is worth
knowing; no such lines means it survived. In the browser check that the
time is right (a site with a valid certificate loads; `about:tor` shows no
clock warning).

Also once: restart the Tor qube while a browser waits in the pool, then
launch. The browser side must come back by itself (`mux-down`, then
`mux-up` within seconds of the launch).

## 7. Pool refill and interference

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (DESIGN 12):** refilling means booting a browser in the
background a few seconds after each launch (`preload-dispvm-delay` on
dom0, default 3 s), exactly while the user loads the first page.

    qtb-bench refill -n 5     # [mock]

Record `click -> pool ready again`: the time during which a second click
would not get a preloaded browser. If it is about 20 s longer than a cold
start (section 2), look at `quiesced=` in the console logs (section 1).

Then the two interference questions:

* A second click during the refill. Launch twice, one second apart:

      qtb-launch --time; sleep 1; qtb-launch --time     # [mock]

  Record for the second launch `pool result` and the time from `start` to
  `started`. From the sources: a request that finds a preload still
  starting waits for it (up to 72 s) instead of starting a second qube.
* The first page load during the refill. With a stopwatch, or the browser's
  network panel: load the same page immediately after a hit, and again in
  a browser launched while the pool is kept empty
  (`qvm-features qtb-dvm preload-dispvm-max 0` before the launch; set it
  back afterwards). The difference is what the refill costs the user.

If the refill hurts, repeat with a longer delay and with two preloaded
browsers:

    qvm-features dom0 preload-dispvm-delay 10
    bash ~/qtb-dist/dom0/install.sh --preload 2 ~/qtb-dist

## 8. The Tor qube side, in a clone first

*Commands in this section: all `[never run]`. `install.sh`,
`uninstall.sh` and `qtb-tor-setup` were run on staging directories only
(`[native]`, with `--root`), `qtb-muxd --probe` against a tor without
network (`[native]`).*

**Open question (`torvm/` "Not tested"):** nothing in `torvm/` has run in
a Qubes qube, in Whonix, under systemd or under an AppArmor that enforces.
In particular the step that runs before every start of tor (a unit in a
template, a boot hook that queues a unit in sys-whonix) was only read by
systemd's tools here, never started. A mistake there can keep tor from
starting, so the first run is in a clone that has no network qube.

Set the clone up and install as `docs/install.md`, section 4 says. The
commands below are for a root shell in the clone. In Whonix 18 `sudo` is
refused there, so open one from dom0:

    qvm-run -u root qtb-tor-test qubes-run-terminal

and go to the directory with the full path (`~` is root's home there):

    cd /home/user/QubesIncoming/build-qube/torvm

Note whether that worked and whether `sudo` was refused; both are known from
reading only. Then record:

1. **The files and the first verdict.**

       ./install.sh --check
       tor --version | head -n 1; systemctl --version | head -n 1
       aa-status 2>/dev/null | grep -E 'profiles are loaded|system_tor'
       ls -l /usr/share/tor/ /etc/torrc.d/ /etc/apparmor.d/local/

   The complete output of `install.sh` itself matters as well: on Whonix
   it is expected to pass tor's check, since tor runs and its generated
   configuration exists.

2. **A reboot of the clone,** the case the whole mechanism is for
   (`qvm-shutdown --wait qtb-tor-test; qvm-start qtb-tor-test` in dom0):

       systemctl is-active tor@default
       ls -l /run/tor/qtb-socks.sock
       /usr/local/lib/qtb/qtb-tor-setup status          # /usr/lib/qtb in a template
       journalctl -b -o short-monotonic -u apparmor -u qubes-early-vm-config \
           -u anon-gw-anonymizer-config -u qtb-tor-setup-boot -u qtb-tor-setup \
           -u tor@default
       journalctl -b | grep -E 'apparmor="DENIED".*tor'
       runuser -u nobody -- /usr/local/lib/qtb/qtb-muxd --probe

   What the journal should show for sys-whonix, in this order: the boot
   hook's run inside `qubes-early-vm-config` (on Whonix expected to carry
   the notice "tor refuses its configuration with and without the qtb
   listener ..., so the listener could not be checked; it stays enabled
   and is checked again before tor starts", because a file that tor's
   configuration includes is written later in the boot), AppArmor loading
   its profiles, Whonix's `anon-gw-anonymizer-config`, then
   `qtb-tor-setup-boot` ending in "listener enabled" without that notice,
   then tor with "Opened Socks listener connection (ready) on
   /run/tor/qtb-socks.sock". Any other order, a unit that failed, a
   missing unit, or the line "qtb: could not queue the check before tor
   starts" is a finding.

3. **The repair,** which is what the unit is for. Take qtb's rule out as a
   package upgrade would, and restart tor:

       f=$(readlink -f /etc/apparmor.d/local/system_tor)
       sed -i '/^# BEGIN qtb$/,/^# END qtb$/d' "$f"
       apparmor_parser -r /etc/apparmor.d/system_tor
       systemctl restart tor@default
       systemctl is-active tor@default; grep -c 'qtb-socks' "$f"; ls -l /run/tor/qtb-socks.sock

   In a template or StandaloneVM (mode `system`) the expected result is
   `active`, `1` and the socket: the unit ran before tor and put the rule
   back. In sys-whonix (mode `appvm`) nothing repairs a change made after
   boot, and what is expected is the opposite: tor starts without the
   socket, Whonix's unit reloads it at once, and it exits, up to five times;
   record what `journalctl -u tor@default -e` says, then run
   `/usr/local/lib/qtb/qtb-tor-setup enable`,
   `systemctl reset-failed tor@default` and `systemctl restart tor@default`,
   and confirm that tor is back.

4. **A reload without the rule** (repeat the first three commands of
   point 3, then `systemctl reload tor@default`). Measured here with tor
   0.4.9.11 outside systemd: a reload keeps a listener that is already
   open even when tor could not create it again. Record whether tor stays
   active on your system.

5. **A crash** (mode `system`): `systemctl kill -s KILL tor@default`, wait
   a few seconds, `systemctl is-active tor@default`, and
   `journalctl -u qtb-tor-setup -e`: the unit must have run again before
   systemd's automatic restart of tor.

6. **Removal:** `./uninstall.sh`, restart the clone, then
   `systemctl is-active tor@default`, `./install.sh --check` (must fail),
   `grep -r qtb /etc/tor /etc/torrc.d /etc/apparmor.d/local /etc/systemd/system`
   (must find nothing).

For a template, do the same in a clone of the template and in one AppVM
based on that clone (`qvm-clone <gateway template> qtb-gw-test`,
`qvm-create --template qtb-gw-test --label red qtb-gw-test-vm`,
`qvm-prefs qtb-gw-test-vm netvm ''`). On Fedora also record
`ls -ldZ /run/tor /run/tor/qtb-socks.sock` and
`ausearch -m avc -ts recent | grep tor`: tor runs as `toranon` there and
SELinux confines it, and none of that was looked at.

## 9. The network path with the real qrexec

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (`guest/socks/` and `torvm/` "Not tested"):** every byte
between browser and tor went through a stand-in for `qrexec-client-vm`
here. Unknown: latency and throughput of the real path, the real client
under the guest's seccomp filter, and what happens when the Tor qube goes
away.

With one browser open (stopwatch, or the browser's network panel, F12):

* Time to load `https://check.torproject.org/` for the first time after a
  launch, and a second page after it.
* A download of about 100 MB: throughput, and during it
  `xentop -b -i 2 | grep -E 'NAME|disp|sys-whonix'` for the CPU share of
  the browser qube and the Tor qube. For comparison the same download in
  Tor Browser of a Whonix workstation behind the same gateway.
* A page with many connections (a news front page) while that download
  runs: it must not wait for the download (the streams share one qrexec
  call but each has its own window).
* In the Tor qube during this: `ps -o rss,etimes,args -C python3 | grep
  qtb-muxd` (resident memory of the session's process; 22 MB here) and
  `journalctl -b | grep qtb-muxd` (nothing, as long as every session ends
  normally). Then as root `touch /run/qtb-muxd.verbose` and launch another
  browser: now a line when its session starts, and one with counters when
  the browser is closed. Remove the file again.
* The Tor qube going away: `qvm-pause sys-whonix` for 30 s, `qvm-unpause`;
  then `qvm-shutdown --wait sys-whonix` with the browser open. Record what
  the browser shows, the `socks mux-...` lines of the console log, and
  whether the Tor qube was started again by the browser's retries (it is
  expected to be, within seconds, unless you installed with
  `--no-autostart`: section 10).
* The console log's `socks sandbox` line (`seccomp=on` expected) and any
  `spawn-failed` or `mux-child-exit` line with a status other than 0.

In mode `qrexec` instead: the same page loads, and whether a page with
many connections runs into refused connections (each one is a qrexec
call; dom0 serves a limited number at a time).

## 10. dom0: installer, policy, template protection

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (`dom0/` "Known limits"):** `install.sh`, `uninstall.sh`
and the policy were tested against imitations of the `qvm-*` tools and
against the policy parser alone. Everything that follows is a first.

* **The installer.** Keep the complete output of the first `install.sh`
  run and of a second one right after it (which must report that nothing
  changed), with `time` in front of each. A command that fails names
  itself; `dom0/NOTES.md` section 10 has the list of commands and where
  each was read.
* **The template cannot be started** (source reading only):

      qvm-start qtb-template; echo "status $?"
      qubes-vm-update --dry-run 2>&1 | grep -i qtb
      qubes-vm-update --targets qtb-template 2>&1 | tail -n 5

  Expected: a refusal that quotes the rationale; no mention of
  `qtb-template` in the second; "Skipped qtb-template" in the third. Also
  look at the Qubes Update window: `qtb-template` should not be offered.
  And the reverse: `qtb-launch` still works, and an `install.sh` run with
  a new bundle still replaces the image.
* **The policy, asked from a browser qube.** Needs a shell in the guest,
  which only a debug installation has (`install.sh --debug ...`; put it
  back afterwards). With a browser open:

      D=dispNNNN
      qvm-run --pass-io --no-gui --user root $D 'qrexec-client-vm dom0 qubes.GetDate; echo "status $?"'
      qvm-run --pass-io --no-gui --user root $D 'qrexec-client-vm @dispvm qubes.VMShell </dev/null; echo "status $?"'
      qvm-run --pass-io --no-gui --user root $D 'qrexec-client-vm @default qtb.Socks+9150 </dev/null; echo "status $?"'
      qvm-ls --class DispVM

  Expected: "Request refused" and status 126 three times; no dom0
  notification for the first two, one for the third; no additional
  disposable in the list. (`qvm-run` into the qube works at all only
  because the guest's debug mode offers a shell to dom0.)

  `--user root` matters. The browser user cannot make qrexec calls at all,
  because the agent's socket is in a directory that is closed to it. That is
  a second barrier, in the guest, and it needs its own check:

      qvm-run --pass-io --no-gui --user user $D 'id -u; ls -ld /run/qubes; ls /run/qubes'
      qvm-run --pass-io --no-gui --user user $D 'qrexec-client-vm dom0 qubes.GetDate; echo "status $?"'

  Expected: `1000`; a directory `drwxr-x---` of `root` and group `qubes`,
  whose content is refused; then "connect: Permission denied" and status 1.
  "Request refused" or status 126 here would mean that the call reached dom0:
  the policy did its work, but the barrier in the guest is gone.
* **The reminder about an old browser.** Make the installed one look old and
  launch:

      qvm-features qtb-dvm qtb-image-date 2020-01-01
      qtb-launch --time             # [mock]
      bash ~/qtb-dist/dom0/install.sh ~/qtb-dist    # with your options; puts the date back

  Expected: the browser starts as always, and a notification says that it is
  old and what to do. Record whether it is visible long enough to be read.
* **Who starts the Tor qube.** With the default installation and the pool
  filled: `qvm-shutdown --wait sys-whonix`, then
  `watch -n 1 'qvm-ls --raw-data --fields NAME,STATE sys-whonix'`. Expected
  with an open browser: running again within seconds. After reinstalling
  with `--no-autostart`: it stays halted, however many browsers are
  launched; no notification appears; the browser shows its proxy error;
  and within about 5 s after `qvm-start sys-whonix` plus tor's own
  start-up the browser loads pages.
* **Two installers.** In two terminals, start `install.sh` with the same
  arguments one right after the other: the second must stop at once with
  "another install.sh or uninstall.sh is running". A `--dry-run` must
  still work at the same time.
* **An interrupted run.** Optional, and only if you are prepared to
  follow "After an interrupted run" in `docs/install.md`: `kill -9` an
  `install.sh` that was started with a changed `--memory` while it prints
  "Preload pool", and report whether the way out described there is enough.
  The case that matters most is a killed import, on the pool driver you have
  (`qvm-pool` names it): start an update with a new bundle, press Ctrl-C while
  the image is imported, and run `install.sh` again. Expected: "no
  half-written image is left", and the second run works. Then kill it with
  its helpers, from a second terminal while the image is imported:

      kill -9 -- -$(pgrep -of dom0/install.sh)

  Now the second run is expected to stop with "Import operation in progress"
  on LVM and ZFS; follow the document. Record the answer of the
  `qubesd-query` command word for word, and `sudo lvs | grep qtb` (LVM)
  before and after it.
* **Removal.** `bash dom0/uninstall.sh`, then `qvm-ls | grep qtb`,
  `ls /etc/qubes/policy.d/30-qtb.policy /var/lib/qubes/vm-kernels | grep qtb`:
  nothing may be left.

## 11. Mode `tcp` (only if you use it)

*Commands in this section: `[never run]`. The project's own programs
among them (`qtb-bench`, `qtb-launch`, `install.sh`, `uninstall.sh`) were
run against the stand-ins only (`[mock]`).*

**Open question (`kernel/`, `guest/init/` "Known limits"):** the network
front end of the guest kernel was never exercised behind a real network
qube, and with a network interface the browser qube has an IP stack that
the default mode does without.

Install with `--net tcp` (and `--socks-port` if your Tor qube's SOCKS
port for Tor Browser is not 9150), then repeat sections 1, 2 and 6 and
compare. In addition:

    grep -E 'net-uplink|init (warn|error)|socks' /var/log/xen/console/guest-dispNNNN.log

Expected is one line `rpc net-uplink result=ok ms=...` per browser: the
guest configured its interface when dom0 asked for it. `result=timeout`
or `result=error` is the finding, with the `what=` it names. Record also
how much later than in mode `mux` the pool is ready (the interface is
attached at start), and whether the first page load after a long pause
works: here the path is a TCP connection through the Tor qube's firewall
rules, not a qrexec call.

## When the tool cannot see windows

`summary.txt` names the method in its first line. `python-xlib` is the
full one. `xdotool polling` (python3-xlib missing) gives "window mapped"
with roughly 25 ms resolution and no content times. `none` gives launcher,
qubesd and guest times only. Under a Wayland session in dom0 none of the
window methods has been considered; say so in the report.

## What to send back

The conditions of section 0; every `summary.txt` and `results.json`; the
console log of one launch per section
(`/var/log/xen/console/guest-dispNNNN.log`) and the GUI daemon's log next
to it (`/var/log/qubes/guid.dispNNNN.log`); the journal excerpts of
section 8; and for every command in this document that did not work as
written, the command and its error message. The last item is as useful as
the numbers.
