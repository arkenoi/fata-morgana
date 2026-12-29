# torvm: the tor-qube side of qtb

What a tor qube (sys-whonix, or any Debian or Fedora qube that runs tor)
needs so that qtb browser qubes can use its tor:

* a SOCKS listener of tor on a unix socket, with the flags Tor Browser
  expects (`torrc.d/40_qtb.conf`),
* two qrexec services that lead to it: `qtb.SocksMux` (one long-lived call
  per browser qube that carries all its connections, served by `qtb-muxd`)
  and `qtb.Socks` (one call per connection, the socket itself),
* an installer that puts these in place in a way that survives reboots and
  that, when a step fails, leaves tor without the qtb listener rather than
  unable to start,
* a step that repeats the two changes to other packages' files before
  every start of tor (`systemd/qtb-tor-setup.service`, or the boot hook in
  an AppVM), so that a package which puts its own file back cannot leave
  tor with a listener it may not create. **This step was never run under
  systemd**; see "Before every start of tor" and "Not tested".

The browser-qube side is `guest/socks/` (qtb-socks). The wire protocol
between qtb-socks and qtb-muxd is DESIGN.md section 7; the points this
implementation had to pin down are listed in `guest/socks/README.md`
("Protocol details fixed by the implementation").

Nothing in this directory was run inside Qubes OS or Whonix. What was run,
and where, is under "Tests and what they showed"; what was not is under
"Not tested". Besides, `test/e2e/qtb-e2e.sh` runs `qtb-muxd`, the service
script `qtb.SocksMux` and the rpc-config of `qtb.Socks` in the dom0 of the Xen
bench, called by the real browser qube through real qrexec, in front of a
SOCKS stub.

## Files

| In this directory | Installed as (`--mode system`) | What it is |
|---|---|---|
| `qtb-muxd` | `/usr/lib/qtb/qtb-muxd` | Python 3 (standard library only). Server side of the mux protocol on stdin/stdout; one connection to tor's socket per stream. Also `qtb-muxd --probe`. |
| `qubes-rpc/qtb.SocksMux` | `/etc/qubes-rpc/qtb.SocksMux` | The qrexec service: a three-line sh script that executes qtb-muxd and passes no argument on. |
| (made by install.sh) | `/etc/qubes-rpc/qtb.Socks` | Symlink to `/run/tor/qtb-socks.sock`. qrexec connects a call straight to a socket it finds under a service name. |
| `rpc-config/qtb.Socks` | `/etc/qubes/rpc-config/qtb.Socks` | `skip-service-descriptor=true` (tor must not receive qrexec's "service source" line) and `exit-on-service-eof=true` (the same two settings as the stock `qubes.ConnectTCP`). |
| `torrc.d/40_qtb.conf` | `/usr/lib/qtb/40_qtb.conf`, activated by qtb-tor-setup | The listener: `SocksPort unix:/run/tor/qtb-socks.sock WorldWritable IPv6Traffic PreferIPv6 KeepAliveIsolateSOCKSAuth ExtendedErrors`. Outside Whonix it is written as `+SocksPort` (see "What qtb-tor-setup changes"). |
| `apparmor/qtb-tor` | `/usr/lib/qtb/apparmor-qtb-tor`, appended by qtb-tor-setup | One rule, `/{,var/}run/tor/qtb-socks.sock w,`, for the local additions of tor's AppArmor profile. |
| `qtb-tor-setup` | `/usr/lib/qtb/qtb-tor-setup` | `enable`, `disable`, `status`: edits the AppArmor additions and tor's configuration. The only part that writes outside qtb's own files. |
| `systemd/qtb-tor-setup.service` | `/etc/systemd/system/qtb-tor-setup.service` | Runs `qtb-tor-setup enable` before every start of tor. `--mode system` only. |
| (made by install.sh) | `/etc/systemd/system/tor.service.wants/qtb-tor-setup.service` and `.../tor@default.service.wants/qtb-tor-setup.service` | Symlinks to `../qtb-tor-setup.service`: what makes tor's units start the one above. `--mode system` only. |
| `install.sh`, `uninstall.sh` | not installed | See below. |

With `--mode appvm` the same files, without the unit and its links, go to
`/usr/local/lib/qtb`, `/usr/local/etc/qubes-rpc` and
`/usr/local/etc/qubes/rpc-config` (qrexec searches
`/usr/local/etc/qubes-rpc` before `/etc/qubes-rpc`), and one more file is
written: `/rw/config/rc.local-early.d/40_qtb.rc`, which runs
`qtb-tor-setup enable` early at every boot and queues a second run for
right before tor starts.

## Installing

As root in the tor qube, from this directory:

    ./install.sh            # asks qubesdb whether this is an AppVM
    ./install.sh --check    # verifies; exit status 0 if everything is right
    ./uninstall.sh

**In Whonix 18, `sudo` in a terminal of the qube is refused** ("permission
denied: sudo"): the package `user-sysmaint-split` leaves it to the account
`sysmaint` (`/usr/bin/sudo` has mode 4750, owner root, group sysmaint; read
in its sources). dom0 can start a command in a qube as root without sudo.
In dom0, with the directory copied to the qube by `qvm-copy`:

    qvm-run -u root --pass-io sys-whonix \
        'sh /home/user/QubesIncoming/build-qube/torvm/install.sh'
    qvm-run -u root --pass-io sys-whonix \
        'sh /home/user/QubesIncoming/build-qube/torvm/install.sh --check'

The path is written out because `~` is `/root` for such a command, and `sh`
is named so that the file needs no execute permission. The scripts add the
`sbin` directories to their path themselves; nothing in them calls sudo.

`--mode system` or `--mode appvm` overrides the detection. Installing again
changes nothing. Removing takes out the files of **both** modes, whichever
mode is given or detected: a qube may have been set up in the other one,
and what stayed behind would keep the listener and the two services. It
says which mode's files it found. In an AppVM, files of mode `system` come
from the template and are back after a restart; the message says so.

**Try it in a clone first.** A mistake in what runs before tor can keep
tor from starting, and none of it was ever run under systemd. On a real
system, install into a copy of the tor qube that has no network qube,
restart the copy and look at tor there, before touching the qube the
system depends on. `docs/install.md` (section 4) has the commands and
`docs/measure-on-qubes.md` (section 8) what to record.

Which mode where:

* **sys-whonix (an AppVM): `--mode appvm`, inside sys-whonix.** Only `/rw`
  persists there, and with it `/usr/local`. Two things have to change
  outside of it, so a hook in `/rw/config/rc.local-early.d/` (run by
  `qubes-early-vm-config.service`, before `sysinit.target` and therefore
  before tor) repeats them at every boot. Needs Qubes R4.3 (the hook
  directory came with qubes-core-agent 4.3.8). Nothing is changed in the
  template, and other qubes based on the same template are not affected.
* **whonix-gateway template, a Debian or Fedora template or StandaloneVM:
  `--mode system`.** Everything is in the root file system. Every qube
  based on that template then has the listener and the two services; which
  qube may call them is decided by dom0's policy alone.

The dom0 policy is not installed from here; `dom0/install.sh` does that
(DESIGN.md sections 7 and 10).

### What qtb-tor-setup changes, and why in this order

tor **exits** when it cannot create a listener while it rereads its
configuration. Measured here with tor 0.4.9.11 (`tests/test_tor.sh`): a
`SocksPort unix:` path it may not create, added before a reload, ends the
running tor with "Restart failed (config error?). Exiting.", and `tor
--verify-config` does not notice such a path. At its start tor is more
lenient, if it is started as root and changes to its own user, as by the
units of Debian and Whonix: it logs a warning, runs without that socket, and
exits at the next reload (measured by hand with the same tor; started as its
own user it exits at once). Debian reloads tor when it rotates the logs;
Whonix reloads it right after every start (`ExecStartPost=/bin/kill -HUP
${MAINPID}` in a drop-in of `anon-gw-anonymizer-config`, read in its
sources). On a gateway that would take the whole qube off the network, so:

1. **AppArmor first.** Debian's and Whonix's profile for tor
   (`/etc/apparmor.d/system_tor`) names every socket tor may create in
   `/run/tor`; a new name is denied. The rule is appended, between
   `# BEGIN qtb` and `# END qtb`, to the file that
   `/etc/apparmor.d/local/system_tor` leads to (on Whonix that is a symlink
   to `system_tor.anondist`), and the profile is loaded again with
   `apparmor_parser -r`. If any of that fails (the rule cannot be
   written, the profile does not load), nothing else is done. Systems
   without `/etc/apparmor.d/system_tor` (Fedora) skip this step.
2. **Then the snippet.** On Whonix-Gateway `/etc/tor/torrc` includes
   `/etc/torrc.d/*.conf`, so the snippet is copied to
   `/etc/torrc.d/40_qtb.conf`. Elsewhere it is copied to
   `/etc/tor/qtb-socks.torrc` and a marked block with
   `%include /etc/tor/qtb-socks.torrc` is appended to `/etc/tor/torrc`.
   There the line becomes `+SocksPort ...`. A plain `SocksPort` in torrc
   replaces those of the package's defaults file, and that is where Debian
   sets `127.0.0.1:9050` and `/run/tor/socks`: until this was found in
   review, installing qtb took both away from the qube's other programs.
   `+SocksPort` adds to everything before it. It must be the last such line,
   because a plain one after it would add to the defaults as well, and tor
   exits if that opens the same port twice; so `enable` moves the block back
   to the end when lines were added behind it. Where nothing else sets a
   `SocksPort` (tor's own `--dump-config` is asked), tor's built-in port 9050
   would go, and the file names it too. On Whonix the plain form is right:
   the defaults are replaced there anyway, by files that come after qtb's.
   Asked with the configuration files of `anon-gw-anonymizer-config`
   3:22.1-1, tor reports 83 `SocksPort` lines without qtb and the same 83
   plus qtb's with it (`+` would have given one of them twice).
   In an AppVM both places are reset at boot, which is the point: if the
   hook does not run, tor starts without the qtb listener instead of not
   starting. (The persistent `/usr/local/etc/torrc.d/` of Whonix is
   deliberately not used for that reason.)
3. **Then tor's own check**, `tor --verify-config` asked the way the
   distribution's unit asks it: with `--defaults-torrc
   /usr/share/tor/tor-service-defaults-torrc` on Debian and Whonix, with
   `/usr/share/tor/defaults-torrc` on Fedora (whichever file exists; a
   check without the defaults file would judge another configuration than
   the one tor runs with). tor refuses the snippet when the configuration
   also contains `SocksPort 0` ("You specified a nonzero SocksPort along
   with 'SocksPort 0'"). What a refusal means is decided by asking twice:

   * refused with the snippet, accepted without it: the snippet is the
     cause. It is taken out, the listener stays off, exit status 1.
   * refused with **and** without it: something else is wrong, and the
     check says nothing about the listener. The snippet stays, with a
     notice. This is not an edge case on Whonix: tor's configuration there
     includes a file that `anon-gw-anonymizer-config.service` writes at
     every boot, and tor refuses a configuration with a missing
     `%include` (measured, `tests/test_tor.sh` step 7). The boot hook runs
     before that service, so its early run gets this refusal at every
     boot; taking the listener out there would mean taking it out always.
     The second run, right before tor, has the file and gets a real
     answer.

   The check is skipped when tor is not installed or with `--root`.

Both marked blocks are written and removed with the file as it is found in
mind. A last line without a newline is completed first, so that the begin
line stands alone and is found again. A block counts as present only with
both of its marker lines, in order; `status` and `--check` report anything
less as missing. `enable` on a file with a block that was cut short (an
interrupted write, an editor) first removes the remains and then writes
one complete block. Removal takes every complete block, and from an
incomplete one, or after a stray end line, only the lines that are exactly
qtb's own: a line of the user's that follows an open block stays (the
version before lost such a line when a complete block came first; the
test has that case). On `disable` the `%include` line goes before the file
it names.

install.sh then reloads tor and waits for the socket. If tor is not running
afterwards or the socket is missing, it takes out what would enable the
listener again (the unit's links or the boot hook), then the two changes,
clears systemd's start limit (`systemctl reset-failed`; tor's automatic
restarts may have used it up) and restarts tor. It ends with an error either
way, and says whether tor runs. The version before left the links and the
hook in place, which put the listener back before that very restart, or at
the next boot (`tests/test_live.sh`).

### Before every start of tor

The two changes above are to files that belong to other packages, and
such a file can be put back: `/etc/apparmor.d/local/system_tor` leads, on
Whonix, to `system_tor.anondist`, a configuration file of
`anon-gw-anonymizer-config`. dpkg keeps a locally changed configuration
file unless told otherwise, but "install the package maintainer's
version", `--force-confnew` or a reinstall after deleting it restore the
packaged text. Then the rule is gone while the snippet is still there,
and tor exits at the first reload after its next start, which on Whonix
means at once. So the changes are made again each time tor is about to
start:

* **`--mode system`:** `qtb-tor-setup.service`, a oneshot unit that runs
  `/usr/lib/qtb/qtb-tor-setup enable`, ordered `After=apparmor.service
  anon-gw-anonymizer-config.service` and `Before=tor.service
  tor@default.service`. It is pulled in by tor's own units through
  symlinks in `tor.service.wants/` and `tor@default.service.wants/`
  (Debian, Ubuntu and Whonix run tor in `tor@default.service` with
  `tor.service` as an empty parent; Fedora runs it in `tor.service`; the
  unit files were read from the packages, see "Packages and sources
  used"). Three properties are deliberate:
  * *Wants, not Requires.* If the unit fails, tor still starts. An
    `enable` that fails has taken the snippet out before it exits (no
    rule, no listener), so what starts is tor without the qtb listener.
    A unit that is ended by its timeout leaves the files as they were at
    that moment.
  * *No `RemainAfterExit`.* The unit is inactive again once it ran, so
    the next start of tor starts it again. systemd pulls `Wants=` in for
    start and for restart jobs alike, and its automatic restart after a
    crash is a full start transaction (read in systemd v257,
    `src/core/transaction.c` and `service.c`; not observed).
  * *`TimeoutStartSec=60`.* A oneshot unit has no start timeout by
    default, and tor waits for this one.
  `install.sh` makes the links itself (what `systemctl enable` would do
  with the unit's `[Install]` section), so that `--root` installs are
  complete, and runs `systemctl daemon-reload` when systemd is running.
* **`--mode appvm`:** nothing in `/etc` outlives a shutdown of an AppVM,
  so there can be no unit file. The boot hook does two things: it runs
  `qtb-tor-setup enable` at once (early: `qubes-early-vm-config.service`
  runs before `sysinit.target`), and it queues a transient unit for this
  boot with `systemd-run --no-block --unit=qtb-tor-setup-boot` and the
  same ordering as above, which runs `enable` a second time when AppArmor
  has loaded its profiles and Whonix has written its part of tor's
  configuration. The early run is kept because it does not depend on
  `systemd-run` working at that point of the boot, which was not tried.
  A change made *after* boot (a package upgrade inside the running AppVM)
  is not repaired until the next boot; an AppVM's root file system is
  reset then anyway.

Not covered in either mode: a **reload** of tor (`systemctl reload`,
SIGHUP) after the rule was lost. Measured with tor 0.4.9.11
(`tests/test_tor.sh` step 6): on reload tor keeps a listener that is
already open and does not create the socket again, even when it no longer
could, so a reload does not need the repair. A reload that *adds* the
listener to a tor without the rule would end tor; that is the situation
`install.sh` creates and guards itself (rule first, rollback after). The
same goes for a `SocksPort` line that is written behind qtb's block in
`/etc/tor/torrc` and followed by a reload, if it names a port of the defaults
file: tor exits, systemd starts it again, and the step before that start
moves the block to the end.

What was tested of this is under "Installer" below: the files, the
unit's command in staging roots, `systemd-analyze verify`, and systemd's
own plan for starting tor with the unit installed. What was not: the unit
or the hook under a running systemd.

### How to verify that tor accepted the listener

`./install.sh --check` does all of this; by hand:

    # as root; --mode appvm has qtb-muxd in /usr/local/lib/qtb
    ls -l /run/tor/qtb-socks.sock
    #  srw-rw-rw- 1 debian-tor debian-tor 0 ... /run/tor/qtb-socks.sock
    journalctl -u tor@default | grep qtb-socks
    #  [notice] Opened Socks listener connection (ready) on /run/tor/qtb-socks.sock
    runuser -u nobody -- /usr/lib/qtb/qtb-muxd --probe
    #  ok: /run/tor/qtb-socks.sock answers SOCKS5 with username/password authentication

The probe offers "no authentication" and "username/password", expects tor
to choose username/password, sends one pair and expects it to be accepted.
It sends no request, so tor builds no circuit for it.

## qtb-muxd

    qtb-muxd [--verbose] [--socks PATH]     one mux session on stdin/stdout
    qtb-muxd --probe [--socks PATH]

The socket path comes from `--socks`, else `QTB_SOCKS_PATH`, else
`/run/tor/qtb-socks.sock`. Positional arguments are refused: in R4.3 qrexec
starts a service with the caller's service argument (the text after
`qtb.SocksMux+`) as argv[1], and a calling qube must not be able to choose
what the program connects to. qtb's policy in dom0 allows only the empty
argument; this side does not rely on that, and the service file passes
nothing on either.

Behaviour, each point covered by `tests/fuzz_muxd.py`:

* Every frame is checked completely before it has an effect. Bad magic, an
  unknown type, nonzero flags, stream id 0, a length above 16384 (judged
  from the header alone, without waiting for the payload), a wrong length
  for the type, an OPEN whose id is not above the previous one, a frame for
  an id that was never opened, DATA after EOF, a second EOF, DATA beyond
  the window, credit for more than was sent: the session ends, every tor
  connection is closed, exit status 1.
* OPEN number 257 while 256 streams are open is answered with RESET; so is
  an OPEN when tor's socket cannot be connected (tor down, backlog full).
  The session goes on.
* Memory: per stream at most one window (262144 bytes) waits for tor, and
  it waits in pieces of up to 64 KiB however small the DATA frames were
  that brought it (one Python object per frame would cost a sender of
  2-byte frames about 28 times the window). No
  tor connection is read while 256 KiB wait for the browser qube. If the
  browser qube does not read at all, answers to its own frames pile up to
  1 MiB, then its input is no longer read. A source qube gets at most two
  sessions at a time (lock files in `$XDG_RUNTIME_DIR/qtb-muxd-<uid>/`,
  or under `/tmp` when that variable is unset or names no directory, named
  after `QREXEC_REMOTE_DOMAIN`); a third exits with status 2. A session
  removes its lock file when it ends. Because of that, taking a slot
  checks after locking that the locked file is still the one under that
  name (another session may have removed it in between) and tries again
  otherwise.
* A session whose peer has not sent the complete greeting (`QTBMUX1\n`)
  within 10 s ends as a protocol violation ("no greeting within 10 s",
  status 1). Without the limit a caller that sends nothing holds a slot
  and a Python process for as long as it likes. qtb-socks sends the
  greeting as its first bytes, and the tor qube's qrexec agent starts the
  service only when the data channel to the calling qube stands (read in
  `agent/qrexec-agent-data.c`), so the clock starts with a caller that is
  running. A browser qube that is paused in the short time between the
  two loses that session and opens a new one after its back-off; that is
  the price, and it was not observed. After the greeting there is no time
  limit: the idle session of a paused browser stays.
* End of input, a write error, SIGTERM, SIGHUP, SIGINT: everything is
  closed, exit status 0.
* Every callback runs under one guard. An exception that is not a protocol
  violation ends the session with status 3 and a line naming the exception
  type and line number, never its message.
* The log (stderr, which qrexec sends to the journal) says nothing about a
  session that starts and ends as it should. It has one line when a session
  ends because of a violation or an internal error, when a caller is turned
  away, and when tor's socket cannot be reached (once per session, at the
  first connection that fails). The line names the calling qube and the
  reason. With `--verbose` every session has a line at its start and one at
  its end, with counters. Payload, addresses and SOCKS credentials are
  never interpreted and never logged.
* Standard input and output are used by number (0 and 1). A closed one of
  the three standard descriptors is replaced by `/dev/null` at start, so
  that no tor connection can end up under the number the log is written
  to. Input the event loop cannot watch (a regular file, `/dev/null`) is
  refused with status 2; a closed stderr costs only the log.

To see every session while looking for a fault, as root in the tor qube:

    touch /run/qtb-muxd.verbose        # rm it, or restart the qube, to stop
    journalctl -b | grep qtb-muxd

The service file `qtb.SocksMux` passes `--verbose` while that file exists.
It applies to sessions that start afterwards.

Exit status: 0 clean end, 1 protocol violation, 2 not started (usage,
session limit, stdin or stdout not usable), 3 internal error.

## What the tor qube can know

A browser qube has no other way out than this qube, so this qube sees what
any gateway sees. In detail:

* **From tor:** the name and port of every site a browser connects to, when,
  and how much was transferred. The SOCKS user name contains the site in the
  address bar (that is how Tor Browser asks for separate circuits). Content
  only where a site uses plain HTTP.
* **From qrexec:** the name of the calling qube (`dispNNNN`). It is new for
  every browser, and all connections of one browser come under one name, so
  this qube can tell two open browsers apart. In mode `mux` the call is made
  when a browser is *preloaded*, not when it is opened: the number of calls
  shows the size of the pool, the first stream shows the launch, and the end
  of the call shows when the browser was closed.
* **Not:** the page content of HTTPS and onion sites, keyboard, screen, files
  of the browser qube, or anything of other qubes.

What stays behind in this qube is its journal. In sys-whonix, an AppVM, the
journal is gone after a restart of the qube; in a StandaloneVM it stays.
qtb-muxd writes nothing about normal sessions (see "Behaviour"), but the
qrexec agent writes its own lines for every call to any service:
"executed: ... qtb.SocksMux+ dispNNNN (pid ...)" at the start and "pid ...
exited with ..." at the end (read in `agent/qrexec-agent-data.c`). dom0's
journal has the policy decision for the same call. qtb changes neither.

## Tests and what they showed

    QTB_BUILD=<build directory> tests/run-tests.sh [quick|full] [--tor]

`quick` runs the installer test and 20 s of fuzzing per Python found in
`/usr/bin` (3.11, 3.12, 3.13); `full` 180 s each. `--tor` needs root, the
tor and apparmor packages, the test binaries of `guest/socks/build.sh all`, and a kernel
that allows namespaces and overlay mounts. Set
`QTB_REFS` to the reference sources to include the Whonix AppArmor files
in the installer test. Logs go to `$QTB_BUILD/net/test/` (the runner
shows the last lines of each; `install.log` there has every check).

All native, in one shared 4-core container (Ubuntu 24.04, kernel 6.18, no
Xen, no Qubes, no systemd as init, AppArmor not active in the kernel).

The numbers are from one `run-tests.sh full --tor` (2026-12-24), while
other jobs used the machine (load average 3.5 to 5 on 4 cores), except
where a paragraph names a later run. The last run of all, with everything
described below, was `run-tests.sh quick --tor` (2026-12-24, same container,
load average 0.8 to 2.1 on 4 cores): 0 test groups failed; installer 64 ok;
fuzzing 20 s per Python with 1466 / 1434 / 1873 oracle cases, 538 / 499 / 636
chaos cases and 244 / 235 / 227 process cases (172 of them scripted) under
Python 3.11 / 3.12 / 3.13, `failure: null` in each; real tor 11 ok; install.sh on a running tor 10 ok. A
`full` run was not repeated after the start-time step, the greeting limit,
the removal of lock files and the quiet log were added.

### e. Hostile input: `tests/fuzz_muxd.py`

Passed under Python 3.11.18, 3.12.3 and 3.13.18, 180 s each. Per run
(numbers for 3.11 / 3.12 / 3.13):

* **Oracle cases, 14093 / 14917 / 18313.** The session object runs inside
  the test's event loop against unix sockets that stand in for tor. A
  separate model of the protocol in the test decides for every generated
  frame sequence whether it is legal; input is fed in random pieces. A
  legal sequence must end cleanly ("end of input") with the same open
  streams, the same counters and the same number of bytes passed on to the
  tor sockets as the model, and with nothing but valid frames in the
  output; an illegal one (8023 / 8478 / 10450 of them) must end the
  session with exactly the reason the model names. (That the bytes arrive
  intact and on the right connection is what `guest/socks/tests/` checks
  with SHA-256.) Reasons hit in the 3.13 run: DATA after EOF
  2042, credit not owed 2375, bad magic 553, frame too long 731, unknown
  type 701, id never opened 699, id 0 699, id not increasing 694, nonzero
  flags 676, wrong length 675, second EOF 605.
* **Chaos cases, 5086 / 5336 / 6592.** Random frames with tor connections
  that refuse, reset, stall and close at random and a reader that pauses.
  No expected outcome; checked are the invariants: no exception other than
  a reported violation, valid output, queue limits kept, everything
  closed at the end.
* **Window.** A sender that ignores the window, into a tor socket that
  reads nothing, is cut off after 475136 bytes: the window of 262144 plus
  what the kernel's socket buffer had taken.
* **Process cases, 826 / 799 / 712,** against `qtb-muxd` as a program with
  a real unix socket server in place of tor: 27 violations, each sent whole
  and byte by byte (exit status 1, one "protocol violation" line, nothing
  else on stderr); input cut at each of 70 positions (exit 0); tor down
  with 2000 OPENs (2000 RESETs, exit 0); 400 OPENs against the limit of
  256; SIGTERM, SIGHUP, SIGINT; positional arguments refused; third session
  of one source refused; random sessions. No traceback in any stderr, no
  exit status 3, no case ran into its timeout.
* **Memory under attack.** An OPEN flood whose answers are never read:
  qtb-muxd took 1543872 bytes of input, then stopped reading, having grown
  by 7.5 MB. A DATA flood into a tor connection that does not read: ended
  as a window violation after 541 to 573 kB. Twelve sessions fed one byte
  at a time for 3.1 s: at most 0.07 CPU-seconds and 23.7 MB resident each.

Five deliberately broken copies of qtb-muxd (a removed check each) were
each caught by this test; a sixth removed a check that another one
covers and, correctly, changed nothing observable.

Added in review, and part of the process cases since (161 scripted cases
instead of 156):

* **Tiny frames.** Three streams, each filled to its window with 2-byte
  DATA frames while tor's side reads nothing: qtb-muxd may grow by at most
  4 MB for the 768 kB it holds. It grew by 1.0 to 1.1 MB. The version
  before the review kept one object per frame and grew by 21.8 MB in this
  test, and by 58 MB for eight streams in a separate measurement, which
  comes to about 1.9 GB for the 256 streams of one session.
* **Standard descriptors.** stdin from `/dev/null`, stdin closed, stdin
  and stdout closed: exit status 2 with one line, no traceback (before:
  exit status 3, or an uncaught exception). stderr closed: the session is
  served and ends with status 0 (before: it ended at the first log line).

A second run of `run-tests.sh full --tor` with these changes (2026-12-24,
same container, load average about 2): 0 test groups failed; 12121 / 11700
/ 16192 oracle cases, 4386 / 4226 / 5914 chaos cases, 635 / 648 / 616
process cases under Python 3.11 / 3.12 / 3.13, `failure: null` in each;
OPEN flood 1543872 bytes and 7.5 MB as before; the twelve slow sessions at
most 0.10 CPU-seconds and 23.8 MB.

Added with the greeting limit and the removal of lock files (168 scripted
process cases instead of 161; numbers from `run-tests.sh quick`, 20 s per
Python, 2026-12-24, same container):

* **Greeting limit, in the test's event loop** with the limit set to
  0.25 s (5 cases): a peer that sends nothing, one that sends part of the
  magic, and one that sends part, waits and sends another part are each
  ended with "no greeting within ..."; a peer that greets in time is still
  there after four times the limit; the timer is gone when a session ends
  for another reason.
* **Greeting limit, as a program** with the real limit: a silent caller
  is ended after 10.1 s (10.2 s under one of the three Pythons) with
  status 1 and the one line; its slot is free again.
* **Lock files:** they exist while their sessions run and the directory
  is empty when the sessions have ended, however they ended. Taking a
  slot whose file is removed between open and lock (forced in the test's
  process by a stand-in for `flock`) retries and ends up holding the file
  that is under the name (2 cases). Four rounds of eight sessions of one
  source started at the same moment: exactly two get in each time.

Four deliberately broken copies (no timer; timer not cancelled; lock file
not removed; no check after locking) were each caught by these cases.

Added with the quiet log (172 scripted process cases instead of 168), all
without `--verbose`: a session that ends as it should, and one ended by
SIGTERM, leave nothing on stderr; a protocol violation leaves one line with
the caller's name and the reason and without counters; a tor that cannot be
reached leaves one line, written at the first connection that fails and not
repeated for the next ones. The other scripted cases run with `--verbose`,
because the counters in its lines are what they check. Three deliberately
broken copies (a line for every session; none for a tor out of reach; none
for an abnormal end) were each caught.

Throughput, CPU time per MiB and resident memory of qtb-muxd in normal
operation are in `guest/socks/README.md` (test h): about 0.9 ms of CPU per
MiB, 22 MB resident.

### Installer: `tests/test_install.sh`, 64 checks, 0 failed, 0 skipped

Three staging roots built from the reference sources (`--root`, so no
systemctl, no profile loading): Debian layout with `--mode system`,
Whonix-Gateway layout (displaced torrc and AppArmor additions as in
`anon-gw-anonymizer-config`) with `--mode appvm`, Fedora layout (no
AppArmor) with `--mode system`. For each: `--check` fails before the
install and passes after it; a second install changes nothing (file list,
modes, link targets and checksums compared); the files are where the table
above says; where the layout has AppArmor, `--check` notices a removed
rule and a reinstall puts it back; two uninstalls in a row leave every
file and link as before the first install, and `--check` fails again.
Three more cases were added in review, each of which the scripts failed
before the changes described under "What qtb-tor-setup changes": a torrc
whose last line has no newline (one block after two installs, `--check`
passes, uninstall leaves the two original lines); a block whose
`# END qtb` line was deleted, followed by a line of the user's (uninstall
keeps that line); and an AppArmor rule that cannot be added (`enable`
fails and tor's configuration is not touched).
Ubuntu's `system_tor` profile plus the rule (and plus Whonix's own
additions) compiles with `apparmor_parser -Q -K`.
All scripts pass shellcheck 0.9.0.

Added with the start-time step (same container; systemd 255.4 is
installed there but is not the init process):

* **Marked blocks** (5 checks): a torrc block and an AppArmor block that
  were cut short are completed, not doubled; `--check` reports a block
  that has only its begin line; an end line before a begin line is
  replaced by one complete block; a complete block followed by an open
  one and by a line of the user's: both go, the line stays.
* **tor's verdict** (9 checks), with a stand-in for tor (`QTB_TOR_VERIFY`
  names the program to ask; it records how it was asked and refuses as
  told): asked once and like the unit asks when tor accepts; the defaults
  file of Debian and the one of Fedora are part of the question; refused
  only with the listener: taken out, install fails; refused either way:
  the listener stays, with the notice; a later run with a clear refusal
  takes it out; the same two on the Whonix layout; port 9050 is named in
  the snippet, once, only when qtb's is the only `SocksPort` tor reports.
* **The unit** (10 checks). Its `ExecStart` is the installed
  `qtb-tor-setup`. Its command, run by hand in a staging root (the
  installed script with the root given through `QTB_ROOT`), restores a
  removed AppArmor rule, changes nothing on a second run (files compared
  by checksum), restores a removed snippet, and, when the rule's source
  file is gone, takes the listener out and fails. `systemd-analyze verify`
  on the unit in a root that also holds the distribution's units: exit
  status 0 and no output (the tool prints warnings for a wrong `Type=` or
  an unknown key but exits 0 for them, so the output is checked too).
  systemd itself, in test mode (`systemd --test --system
  --unit=tor@default.service`, and again for `tor.service`, as an
  unprivileged user with the unit path pointed at the staging root and
  Ubuntu's tor units), prints the jobs it would run: `qtb-tor-setup.service
  -> start` is among them, and the unit dump shows it wanted by and
  ordered before the tor unit, after `apparmor.service`, with
  `RemainAfterExit: no`. After uninstall the plan no longer contains it.
  **This shows that systemd reads the files as intended; it starts
  nothing.**
* **The boot hook** (4 checks): valid shell and clean under shellcheck;
  `--check` notices the hook of an earlier version; run with a stand-in
  for `systemd-run`, it makes the two changes and then calls it with
  exactly the expected arguments, and passes on the status of the early
  run; the real `systemd-run` accepts every option used (it gets as far
  as failing to reach systemd).
* **Both modes** (2 checks): installed in both, one uninstall removes
  both and names them; installed as appvm and uninstalled as system,
  nothing is left.

Added with the commands for Whonix 18 and the quiet log:

* **Started the way dom0 starts it** (3 checks): `sh` with the full path of
  `install.sh` and of `uninstall.sh`, as root, with a `PATH` that has no
  `sbin` directory; and as a user who is not root, where the script refuses
  and names the `qvm-run -u root` command.
* **`qtb.SocksMux`** (1 check): it asks qtb-muxd for the line per session
  only while the marker file exists.

The scripts use awk for the blocks; the whole test was run once each with
mawk 1.3.4 (the default here), gawk 5.2.1 and busybox awk 1.36.1 as
`awk`: 59 ok each time (before the four checks above were added). Against
the scripts as they were before the start-time step, the test fails at 14
checks (the layout twice, all five block cases, seven of the eight verdict
cases) and then stops for lack of the unit file. Against those before the
commands for Whonix 18 and the quiet log, three of the four new checks fail
(`uninstall.sh` already ran with `sh`).

### Real tor: `tests/test_tor.sh`, 0 failed

tor 0.4.9.11 (Ubuntu package) as user debian-tor, temporary DataDirectory,
a bridge at 127.0.0.1:9 as its only way out (so that it contacts nobody),
with `torrc.d/40_qtb.conf` included unchanged:

* `tor --verify-config` accepts it.
* `/run/tor/qtb-socks.sock` is created `srw-rw-rw- debian-tor:debian-tor`,
  and tor logs "Opened Socks listener connection (ready) on
  /run/tor/qtb-socks.sock".
* Over the control socket, `GETCONF SocksPort` returns
  `unix:/run/tor/qtb-socks.sock WorldWritable IPv6Traffic PreferIPv6
  KeepAliveIsolateSOCKSAuth ExtendedErrors`, and `GETINFO
  net/listeners/socks` lists the socket.
* `qtb-muxd --probe` as user nobody: tor chooses username/password
  authentication and accepts a pair.
* The same probe through qtb-socks (mode mux), the fake qrexec client and
  qtb-muxd.
* The three hazards described under "What qtb-tor-setup changes": the
  `SocksPort 0` conflict, `--verify-config` not noticing an unusable
  socket path, tor exiting with status 1 on reload.
* Step 6, added with the start-time step: with the listener open, the
  directory `/run/tor` is made unwritable for tor's user (the nearest
  thing to a lost AppArmor rule that this machine can do) and tor is
  sent SIGHUP. tor stays up, the socket is the same inode as before, and
  the probe still gets its answer: tor does not create an open listener
  again on reload.
* Step 7: a configuration with an `%include` of a file that does not
  exist is refused by `--verify-config`, with the qtb snippet and without
  it, and accepted once the file exists: the Whonix situation of the
  early boot.

11 checks in all, 0 failed, in the last `run-tests.sh quick --tor`.

### install.sh on a running tor: `tests/test_live.sh`, 10 checks, 0 failed

The scripts and tor (0.4.9.11, started as root with the configuration of
Ubuntu's package) are real. systemd is not: a stand-in for `systemctl`, in the
test, does what the unit files and systemd's sources say about starts,
`Wants=`, automatic restarts and the start limit. Everything runs in
namespaces of its own without a network, in a chroot on an overlay of the
machine's files. What must not work is made to fail by a directory in the
place of the socket.

* tor may open the listener: it does on reload, `--check` passes, also after a
  restart; the two listeners of the package stay; a `SocksPort 9050` line
  added behind the block does not keep tor from restarting; `uninstall.sh`
  leaves tor running and torrc as it was.
* No `SocksPort` in the defaults file: tor's built-in port 9050 stays.
* tor may not open the listener, in either mode (for `appvm` the stand-in
  reloads tor after every start, as Whonix does): `install.sh` fails, tor runs
  with its configuration as before, and still does after its next start; for
  `appvm` the boot hook, if there is one, is run before that start.

The scripts as they were before this test fail 6 of the 10. Five copies with
one of the fixes taken out (links and hook left in place; no `reset-failed`;
block not moved to the end; plain `SocksPort`; port 9050 not named) fail 3,
1, 2, 1 and 1.

The test with a real Tor Browser is in `guest/socks/tests/test_browser.py`.

### Packages and sources used

From the Ubuntu 24.04 archive with apt (signatures verified by apt;
SHA-256 of the .deb as listed in the signed archive index):

    tor                0.4.9.11-0ubuntu0.24.04.1
        35818718981ab85e549c536278696f9821f84c62f9e3718dc5af174dfc37b428
    libevent-2.1-7t64  2.1.12-stable-9ubuntu2.3
        8f358cc7ed3386eafe4a6be830d4b1552e35951466791c41e182d14850d9ff77
    apparmor           4.0.1really4.0.1-0ubuntu0.24.04.9
        59af23f557d666039708ec176aa056d2fd85125dabd452accf6d86f5c608fb74
    shellcheck         0.9.0-1
        eadf78f4dfcb1a271f47a9be5e38d124dffe9d4fea74956fab34e8c3e322a854

The tor package was only installed, never started as a service; the test
starts its own tor with its own configuration and removes it afterwards.
systemd 255.4-1ubuntu8.19 (`systemd-analyze`, `systemd --test`,
`systemd-run`) was already on the machine.

Read only, to find the unit names and what systemd does with `Wants=`;
downloaded over HTTPS into `$QTB_BUILD/net/refs-extra/`, unpacked with
`dpkg-deb -x`, nothing executed:

    tor_0.4.9.11-0+deb12u1_amd64.deb   (Debian 12)
        2a656ff841e489015745f09dd65029f033d4a8b94f1ac0271aa90f489997ffdd
        Hash as in the archive's Packages index, whose own hash is in the
        Release file, whose signature gpgv checked against Debian's
        archive keys ("Good signature", both bookworm keys).
    tor_0.4.9.15-0+deb13u1_amd64.deb   (Debian 13)
        a576144c110d2c0ce8998f7b0c9b540319b767ecd04643bf6fce5e8bc58fcfde
        Hash as in the Packages index of trixie; the signature of that
        Release file could NOT be checked here (the keyring package on
        this machine has no Debian 13 key).
    tor.service of Fedora's tor package (rawhide, from its package source)
        7e63b4c346ca0878954803b82620deb007324fbff3562804a769c6c52008c507
        No signature checked.
    systemd v257, src/core/: transaction.c, job.c, service.c, exec-invoke.c
        8aaecfff371c1abc065201cc11fc0841f962028cb969c7ec4667122a06742350
        8552f03c07f0b51af2eb095e14888d850e5628fe430b39312f9723016441ee0f
        555213408be19da3e3999104829c03c44765a45b5d01295e0fc86ba8dd7121f3
        24bd1149900942609a7b7e48b67a20a9a590e6dd9ee474ad5d025a5b447c2a99
        No signature checked.

`tor.service` and `tor@default.service` are byte-identical in the two
Debian packages and in Ubuntu's (SHA-256 `69ea4174...298c` and
`eab5f944...d160`). The Whonix units were read in `$QTB_REFS`
(anon-gw-anonymizer-config 3:22.1-1).

## Not tested

* **`qtb-tor-setup.service` and the boot hook under a running systemd.**
  No machine here has systemd as its init process. Never observed: the
  unit being started by a start, a restart or an automatic restart of
  tor; tor waiting for it; what tor's unit does when it fails or runs
  into its timeout; `systemctl daemon-reload` from the installer;
  `systemd-run` called from `qubes-early-vm-config.service`, that is
  before `sysinit.target` and before D-Bus, and its transient unit being
  ordered before a tor job that is already queued; the unit on Fedora
  (the plan was computed with Ubuntu's tor units only). On a real system:
  a clone of the tor qube first (`docs/install.md`, section 4).
* Whonix's boot order as assumed: `anon-gw-anonymizer-config.service`
  writing the included file before tor and after the early hook. Read in
  its unit file and script, not seen.
* Anything inside Qubes OS: a tor qube's qrexec agent starting
  `qtb.SocksMux` and connecting `qtb.Socks` (on the bench dom0's
  qrexec-daemon does both, with the same library), the search
  order of `/usr/local/etc/qubes-rpc`, the boot hook in
  `rc.local-early.d`, its ordering before tor. That the agent starts a
  service only after the caller's data channel stands, which the greeting
  limit relies on, was read in its source.
* Anything inside Whonix-Gateway: its real `/etc/apparmor.d` layout (the
  test uses the files of the `anon-gw-anonymizer-config` repository on top
  of Ubuntu's tor profile), its tor unit drop-ins, and what a Whonix
  package upgrade does to `system_tor.anondist` (see "Before every start
  of tor").
* The boot hook's early run at the same time as `apparmor.service`: both
  are ordered after `local-fs.target` and before `sysinit.target`, not
  against each other, and both load tor's profile. The hook loads it after
  changing the file, so the usual outcome is the profile with the rule
  whichever comes first; a load by `apparmor.service` that read the file
  before the change and reaches the kernel after the hook's load would
  leave tor without the rule. The second run, queued for after
  `apparmor.service`, loads the profile once more and is meant to settle
  exactly this; whether it does depends on the untested `systemd-run`
  step above.
* The commands for Whonix 18 under "Installing" (`qvm-run -u root` from
  dom0, `sudo` refused to the account `user`): read in the sources of Whonix
  and Qubes. What runs here is only that the scripts work when they are
  started with `sh`, as root, with a path without the `sbin` directories.
* AppArmor enforcement. The profile with the rule compiles
  (`apparmor_parser -Q`), but no kernel here enforces it, so "tor may
  create the socket with this rule and may not without it" is shown only
  by reading the profile.
* The live half of install.sh (`systemctl reload`, the wait for the socket,
  the rollback) under systemd: `tests/test_live.sh` runs it with a real tor
  and a stand-in for `systemctl`.
* Fedora: tor runs as `toranon`, `/run/tor` may not be world-searchable
  (then `WorldWritable` on the socket is not enough and `install.sh
  --check` fails at the probe as user nobody), and SELinux confines tor.
  None of it was run.
* tor with a network: bootstrap, real circuits, stream isolation by the
  SOCKS credentials, onion services, ExtendedErrors answers.

## Known limits

* The start-time step repairs before a **start** of tor only. A lost
  AppArmor rule is harmless to a running tor and to a reload (see "Before
  every start of tor"), and in an AppVM a change made after boot is not
  repaired before the next boot.
* If the step fails (the rule's source file is gone, the profile does not
  load), tor starts without the qtb listener and the browsers have no
  network until `install.sh` is run again; `install.sh --check` and the
  journal of `qtb-tor-setup` (or `qtb-tor-setup-boot`) say why. That is
  the intended order of evils, but it is silent towards the user of the
  browser.
* The unit adds up to 60 s (its timeout) to a start of tor if
  `qtb-tor-setup` hangs. Normally its cost is one `tor --verify-config`,
  and outside Whonix one `tor --dump-config`, which took 0.01 to 0.02 s each
  here (native, Ubuntu's packaged torrc), plus
  one `apparmor_parser -r` where AppArmor is active, which was not
  measured.
* `qtb-tor-setup disable` by hand does not last: the step before tor
  enables the listener again at the next start of tor (mode `system`) or
  the next boot (mode `appvm`). Taking qtb out is `uninstall.sh`, which
  removes the unit and its links, or the hook, first.
* A session that is killed (SIGKILL, out of memory) leaves its empty lock
  file behind; the next session of that source reuses and then removes
  it. The directory does not survive a reboot.
* A caller that greets and then sends nothing holds its slot and process
  for as long as qrexec keeps the call; the greeting limit only removes
  the caller that never spoke. The per-source limit keeps this to two.
* One Python process per browser qube, about 22 MB resident (measured),
  and interpreter start-up is part of the first connection of a session.
* qtb-muxd runs as the qrexec default user of the tor qube and relies on
  the socket being world-writable. Any local process in the tor qube can
  use the listener; that is the same exposure as Debian's stock
  `/run/tor/socks`.
* The protocol has no keep-alive. A browser qube that stops reading holds
  its session and its (at most 256) tor connections open until qrexec ends
  the call; the per-source limit keeps that to two sessions per qube, or to
  the number in the file `sessions` beside `qtb-muxd`.
