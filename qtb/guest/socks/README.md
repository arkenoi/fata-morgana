# guest/socks: qtb-socks (stage 40-socks)

qtb-socks is the only way out of a qtb browser qube. Tor Browser connects
to a unix socket (`TOR_SOCKS_IPC_PATH`); qtb-socks carries each connection,
byte for byte, to tor's SOCKS listener in the tor qube. It never looks into
the SOCKS conversation, so the per-site username/password with which Tor
Browser asks tor for separate circuits arrives unchanged.

It is one static binary (musl, about 166 kB), single-threaded, started by
qtb-init as user qtbnet. The tor-qube side is in `torvm/`.

The tests of this directory use a stand-in for `qrexec-client-vm`. The real
one, under Xen and in the real image, is covered by `test/e2e/qtb-e2e.sh`;
what that showed and what is still open is under "Not tested".

## Command line

    qtb-socks -m <mux|qrexec|tcp> [-H <host> -P <port>] [-l <listen path>]
              [-g <gate path>] [-q <qrexec-client-vm path>] [-v]

| Option | Default | |
|---|---|---|
| `-m` | required | how tor is reached, see below |
| `-H`, `-P` | none, 9150 | mode tcp only: numeric address and port (no name lookup, ever). Accepted and ignored in the other modes. |
| `-l` | `/run/qtb/socks/socks.sock` | listening socket, created with mode 0666; a stale socket of that name is replaced |
| `-g` | `/run/qtb/activated` | the activation gate |
| `-q` | `/usr/bin/qrexec-client-vm` | |
| `-v` | off | one log line per connection as well |

Modes:

* **mux** runs one `qrexec-client-vm --use-stdin-socket @default
  qtb.SocksMux` for the life of the program and multiplexes all connections
  over it (protocol: DESIGN.md section 7). The call is started at program
  start, before the gate opens, so that the first connection of the browser
  does not pay for it.
* **qrexec** runs one `qrexec-client-vm --use-stdin-socket @default
  qtb.Socks` per connection, with the client's socket as its stdin and
  stdout, and then has nothing more to do with the connection.
* **tcp** connects each client to `-H`/`-P` and relays.

## Behaviour

**Gate.** Until the gate file exists, every client is accepted and closed
at once: no byte is read from it or written to it, and nothing is opened
towards tor because of it. The directory of the gate file is watched with
inotify; the program does not poll (an idle gated process was not scheduled
once in 1.5 s in the tests). Once seen, the gate stays open.

**Relaying.** Edge-triggered epoll; readiness is remembered per descriptor
and all I/O is non-blocking. End of input on one side becomes
`shutdown(SHUT_WR)` on the other after everything before it was delivered,
in both directions independently. A connection ends when both directions
have ended, or at once when either side fails or resets; an abortive close
of the client reaches a TCP upstream as a reset.

**Memory.** tcp: at most 64 KiB per direction per connection. mux: per
stream at most one window (262144 bytes) waits for a slow client; one fixed
1 MiB queue towards the mux channel; client sockets are not read while that
queue holds 256 KiB and clients are not accepted while it holds 512 KiB.
qrexec: nothing, the bytes do not pass through the program.

**Limits.** 256 connections in mode tcp, 240 streams in mode mux, 100 calls
in mode qrexec (the qrexec daemon of the tor qube has 128 vchan ports for
calls from qubes started after it, for all of them together; see
`allocate_vchan_port` in qubes-core-qrexec). At the limit new clients wait
in the listen backlog. No more than 64 clients are accepted per turn of the
loop.

**Loss of the mux session** (the child exits, the channel closes, or the
server breaks the protocol): every stream is closed at once, the child is
sent SIGTERM and reaped, and a new session is started after 200 ms,
doubling up to 5 s; a session that lasted 5 s resets the delay. During the
first three failed attempts clients wait in the backlog and are served by
the new session; after that they are closed at once (a browser shows "proxy
refused" instead of hanging) until a session is up again.

**Hostile server.** The mux server is checked like the client is checked on
the other side: bad magic, unknown or client-only frame types, nonzero
flags, wrong lengths, ids that this side never opened, DATA beyond the
window, DATA after EOF, a second EOF, credit for more than was sent: the
session is dropped and replaced. Frames for a stream that is already closed
here are ignored.

**Privileges.** `PR_SET_NO_NEW_PRIVS` first. SIGPIPE ignored; SIGCHLD,
SIGTERM, SIGINT through a signalfd; children are reaped. Descriptors 0 to 2
are opened on /dev/null if the caller left them closed, so that a client
socket can never be mistaken for stdio.

**seccomp.** A filter is installed after start-up (after the listener
exists and name resolution is done). It is a *deny list*, not a sandbox,
because in modes mux and qrexec it is inherited by qrexec-client-vm, which
is dynamically linked, talks to the Xen devices and cannot be audited call
by call from here: an allow list tight enough to matter would risk the only
way to tor. Denied with EPERM: namespaces (`unshare`, `setns`, `clone` with
namespace flags), mounts, `ptrace` and the cross-process memory calls,
`bpf`, `perf_event_open`, `userfaultfd`, io_uring, keyrings, modules,
kexec, clock and host name changes, and more of that kind (the list is in
`src/seccomp.c`). `clone3` and x32 calls get ENOSYS. `socket()` works only
for AF_UNIX, in mode tcp also AF_INET and AF_INET6; everything else
(netlink, packet, ...) gets EAFNOSUPPORT. In mode tcp, which starts no
program, `execve` is denied as well. On another architecture than x86-64,
or if the kernel refuses the filter, the program logs `sandbox seccomp=off`
and runs without it.

**Log.** stderr, one line per event:
`qtb <CLOCK_MONOTONIC seconds, 6 decimals> socks <event> key=value ...`.
Without `-v`: `start`, `sandbox`, `gate-open refused_before=N`,
`mux-start`, `mux-up`, `mux-down why=...`, `mux-retry`, `mux-child-exit`,
`mux-start-failed`, `spawn-failed`, `accept-paused`, `upstream-failed
what=socket`, `warn`, `stats`, `exit`, `fatal`. After five failed mux
sessions in a row the per-session lines stop (one line says `quiet=1`)
until a session comes up. The same holds for `spawn-failed` (the qrexec
client could not be started: the file is missing, or there is no memory
or no free process): the fifth line in a row carries `quiet=1` and is the
last until a start works, because mode mux retries for as long as the
guest runs and mode qrexec tries once per connection of the browser, and
the console log is kept in dom0. With `-v` every failure is logged. With
`-v` also `conn-gated`, `conn-open`,
`conn-close id= why= up= down=`, `conn-refused`, and `upstream-failed` for
each connection tor's side did not accept. No line ever contains payload,
a destination or a credential: the program does not parse any.

## Protocol details fixed by the implementation

DESIGN.md section 7 leaves these open or, in one case, cannot be followed
literally. Both ends (`src/mux.c`, `torvm/qtb-muxd`) implement them:

1. **Stream ids strictly increase** within a session, starting at 1. That
   is how "never reused" is enforced with constant memory: the server keeps
   the highest id it has seen.
2. **A frame for a stream that existed and is finished is ignored, DATA
   included.** DESIGN tolerates only RESET, WINDOW and EOF racing a close.
   But DATA that is under way when the other side sends RESET is just as
   legitimate (client aborts an upload; tor closes while the browser still
   sends), and ending the whole session for it would let one aborted
   connection kill all others. With rule 1 the distinction is cheap: an id
   up to the highest one opened was valid once, an id above it never was,
   and only the latter ends the session.
3. Also ending the session: OPEN with id 0 or with a payload, OPEN sent by
   the server, EOF or RESET with a payload, WINDOW whose length is not 4,
   nonzero flags, DATA after the sender's own EOF, a second EOF, WINDOW
   credit above what is outstanding. Zero-length DATA and zero credit are
   accepted and do nothing.
4. **Credit** is returned in steps of a quarter window (65536 bytes) as
   bytes are handed to the local socket, and no longer after the peer's
   EOF. What counts against the window on the receiving side is what is
   still buffered plus what was delivered and not yet credited.
5. **The client always reads the channel**; it stops reading its clients
   instead when its queue is full. The server may therefore stop reading
   the channel when the client does not take its answers, without the two
   ever waiting for each other.
6. The client opens at most 240 streams although the server allows 256: a
   stream is finished for the client a moment before it is for the server.

`qrexec-client-vm` is run with `--use-stdin-socket` (DESIGN names only the
target and service). Without it, qrexec-client-vm (4.3.15, libqrexec
`process_io.c`) answers the remote side's end of stream by closing its
stdout, which does nothing while its stdin is the same socket, and the
browser never sees that tor has finished sending.

## Building

    ./build.sh          # the real binary and the stage
    ./build.sh test     # test binaries
    ./build.sh all

`QTB_BUILD` (default `~/.cache/qtb-build`) is the build directory. Output:

    $QTB_BUILD/stage/40-socks/usr/lib/qtb/qtb-socks    root:root 0755
    $QTB_BUILD/stage/40-socks.perms                    empty: nothing in the
                                                       stage deviates from
                                                       root:root, own mode
    $QTB_BUILD/net/qtb-socks.asan    gcc, glibc, ASan + UBSan, test timing
    $QTB_BUILD/net/qtb-socks.fast    like the real one, test timing
    $QTB_BUILD/net/test/             fake-qrexec-client-vm, seccomp-probe

The stage is made next to the old one and swapped in as a whole by
`../swap-stage.sh`, under `$QTB_BUILD/stage.lock` (`../rootfs/README.md`,
"Stage lock"); `test/stage-swap-check.sh socks` (top of the repository) tests
this.

Needs `musl-tools`, `gcc`, `linux-libc-dev`; nothing is downloaded. The
real binary is built with `musl-gcc -static-pie -O2 -Wall -Wextra -Werror
-Wshadow -Wconversion -Wstrict-prototypes -Wmissing-prototypes -Wformat=2
-D_FORTIFY_SOURCE=2 -fstack-protector-strong -fstack-clash-protection
-fcf-protection=full`, linked `-z relro -z now -z noexecstack`, and
stripped. Two builds of the same tree gave the same SHA-256. "Test timing"
means a reconnect delay of 2 to 20 ms instead of 200 ms to 5 s, so that a
test can go through thousands of sessions; nothing else differs.

Sources: `src/main.c` (options, listener, gate, signals, loop), `mux.c`,
`tcp.c`, `child.c` (starting qrexec-client-vm; mode qrexec), `seccomp.c`.

## Tests

    QTB_BUILD=<build directory> tests/run-tests.sh [quick|full] [--browser] [--bench]

`quick` (two minutes here) builds everything and runs every test once
with 30 s of fuzzing; `full` uses four times the data and 6 minutes of
fuzzing. `--browser` needs root, Xvfb and the browser tree of the tb-probe
track in `/opt/tbprobe`. Logs and JSON results go to `$QTB_BUILD/net/test/`.
The tests need Python 3 (standard library), gcc with libasan/libubsan, and
shellcheck; mode mux tests use `torvm/qtb-muxd` from this tree. The tests
keep their unix sockets under `$QTB_BUILD/net/test/run/`, and a socket
path is limited to 107 bytes: with a `QTB_BUILD` longer than 52
characters `test_socks.py` stops with a message that says so.

| File | What it does |
|---|---|
| `tests/fake-qrexec-client-vm.c` | Stand-in for qrexec-client-vm: takes the same arguments, relays `qtb.Socks` to a unix socket with qrexec's half-close behaviour, and for `qtb.SocksMux` executes qtb-muxd or connects to a test server. |
| `tests/qtbtest.py` | Test server standing in for tor (echo, sink with SHA-256, seeded source, stalls, resets), process handling, transfer helpers. |
| `tests/test_socks.py` | Tests a to d below, per mode. |
| `tests/fuzz_socks.py` | Test f: a hostile mux server. |
| `tests/seccomp-probe.c` | The filter of `src/seccomp.c` with a program around it that tries what it should stop. |
| `tests/test_browser.py` | Test g: real Tor Browser through the whole chain. |
| `tests/bench.py` | Test h: measurements. |

## Results

All native, in one shared 4-core container (Ubuntu 24.04 userland, kernel
6.18, Firecracker microVM, no Xen, no KVM), with the fake
qrexec-client-vm. Times and rates say what the relay costs by itself; a
real qrexec call additionally costs dom0's policy check, a vchan set-up and
the tor qube's agent, none of which is in these numbers.

The numbers below are from one `run-tests.sh full --browser` plus one
`bench.py` run (2026-12-23/24). Other jobs used the machine at the same
time; its load average was 2.3 at the start and 5.2 during bench.py, on 4
cores.

### a to d: `test_socks.py`, 29 tests, all passed

Run with the real binary and with the ASan/UBSan build (no sanitizer
report, exit status 0 every time), at `--scale 4`; mode mux additionally
with qtb-muxd under Python 3.11, 3.12 and 3.13. (26 tests at the time of
the numbers below; `early-half-close` was added in review, see b, and
`spawn-failure` in modes qrexec and mux after it, see "Third run".)

**a. Gate** (each mode). 25 clients connected before the gate file existed
and each sent a request: none received a byte, the test server saw no
connection, and the fake qrexec client was called 0 times (mode mux: once,
the session itself, which is by design). qtb-socks was not scheduled once
during 1.5 s of idling (0 context switches). After the file was created,
the next transfer of 200 kB went through; from creating the file to the
verified end of that transfer took 2.5 to 20 ms.

**b. Integrity** (each mode). SHA-256 compared for: one stream of 128 MiB
echoed (both directions at once), 128 MiB server to client, 128 MiB client
to server; then 32 streams at once (12 MiB each, a mix of the three kinds,
32 open at the server at the same time). Writes and reads in random sizes
from 1 byte to 64 KiB. Half-close: client first (the answer after its EOF
arrives) in all modes; server first (the client can still send) in tcp and
mux. In mode qrexec the second order cannot work and is not wanted: the
service is configured to end when tor closes. Early half-close (tcp,
added in review): a client that ends its side before the relay's TCP
connection to tor's side is established still gets the answer. The relay
used to pass the end on at once, and Linux turns `shutdown()` on a socket
that is still connecting into an abort of the attempt; now it waits for the
connection. The test holds the SYN back with a full listen backlog
for a second. Upstream refusal: the client
is closed without data (0.1 ms tcp, 1.6 ms qrexec, 7.9 ms mux per
connection), the mux session survives, and transfers work once the server
is back. Client abort in mid-transfer, six times: all server connections
were released, the descriptor count returned to its value before, and a
transfer afterwards was intact.

**c. Flow control.** A client asked for 64 MiB and read nothing. The server
could send 704 kB (mux), 512 kB (qrexec) or 4.2 MB (tcp: the kernel's
loopback TCP buffers) before it was stopped, and not one byte more while
four other streams echoed 8 MiB each in 0.23 to 0.30 s. qtb-socks grew by
1280 kB (mux), 96 kB (tcp), 0 (qrexec); qtb-muxd by 1412 kB. Peak resident
memory: qtb-socks 2.2 MB (mux), 0.5 MB (tcp), 0.2 MB (qrexec); qtb-muxd
22.5 MB. The stalled client then read all 64 MiB with the right digest.
The mirror case (a server that does not read a 24 MiB upload) left the
other streams equally unaffected.

**d. Session loss** (mux). The mux server was killed with SIGKILL during
four downloads: all four clients saw the end of their connection within
1.9 ms. Eight transfers started right after that completed, on the new
session, within 323 ms (200 ms of that is the first retry delay, the rest
is the start of qrexec-client-vm's stand-in and of Python). With every call
refused (tor qube down), clients were turned away at once after the third
failed attempt, and transfers worked again after the service came back.

**Spawn failure** (qrexec and mux; added after the review, not part of
the numbers above). qtb-socks is started without `-v` and with a qrexec
client that does not exist. Mode qrexec: twelve connections, each closed
without data. Mode mux: the session is retried in the background until
the line with `quiet=1` has appeared, and for four seconds more. In both
the log then has exactly five `spawn-failed` lines (`errno=2`), the fifth
ending in `quiet=1`. When the program appears, the next transfer is
intact and no line was added; in mode qrexec three more failures after
that are logged again as three lines. The version before logged every
attempt and fails this test in both modes.

### f. Hostile mux server: `fuzz_socks.py`

ASan/UBSan build: 2486 sessions. 65 of them scripted, one or more of each
kind of violation with a client under the test's control: qtb-socks ended
each, and its log named exactly the expected reason. 2417 random sessions
in 240 s while 12 clients made 44412 connections: scripted violations,
servers that vanish, stall or trickle, and 316 sessions with a real
qtb-muxd whose answers were damaged in transit. No sanitizer report, exit
status 0. Everything qtb-socks sent in those sessions (223982 frames) was
valid protocol. Afterwards, through an honest session, 4 x 4 MiB echo,
8 MiB down and 8 MiB up were intact, and qtb-socks held 7 descriptors and
one child, as at the start. How the 2485 sessions whose end qtb-socks had
logged when the test stopped ended, by what the server did:

    bad magic              307  bad-magic
    bad frame (11 kinds)   710  bad-frame
    second EOF             137  second-eof
    DATA after EOF         148  data-after-eof (1: client had already left)
    credit not owed        155  credit-exceeds-sent
    DATA flood             118  window-exceeded (10: client read fast
                                enough or left; server gave up)
    server vanished/stalled/trickled  514  closed-by-peer, read-error,
                                write-error
    damaged real server    316  bad-frame 209, closed 107
    honest, then closed     69

The same test against the build with the real compiler flags
(`qtb-socks.fast`, 1337 sessions in 120 s): peak resident memory 4.4 MB,
1.3 MB at the end.

To see that these tests can fail, three deliberately broken copies were
built once: a flipped byte in the tcp path and one in the mux path
(digest mismatch reported), and a missing `free` (LeakSanitizer report at
exit).

### seccomp: `seccomp-probe`

With the filter of modes mux/qrexec: `socket(AF_UNIX)` allowed; AF_INET,
AF_INET6, AF_NETLINK, AF_PACKET refused with EAFNOSUPPORT; `unshare`,
`clone` with a namespace flag, `ptrace`, `bpf`, `io_uring_setup`, `mount`,
`keyctl` refused with EPERM; `clone3` and an x32 call ENOSYS; fork and
execve work. With the filter of mode tcp: AF_INET allowed, execve EPERM,
the rest as before (AF_INET6 could not be tried: no IPv6 in this kernel).
A running qtb-socks shows `NoNewPrivs: 1`, `Seccomp: 2`, one filter, in all
modes, and so does its mux child.

### g. Real Tor Browser: `test_browser.py`

Tor Browser 16.0.4 (Firefox 153.9.0esr) from `/opt/tbprobe`, user tbuser,
Xvfb, `TOR_PROVIDER=none`, `TOR_SOCKS_IPC_PATH` set to a recording relay in
front of qtb-socks; qtb-socks (the real binary, mode mux, seccomp on) as
user nobody; fake qrexec client; qtb-muxd; the tb-probe SOCKS stub in
canned mode serving one page for a made-up .onion host.

* Gate closed: the browser made 3 connection attempts, qtb-socks closed
  them, the stub logged nothing.
* Gate open, browser started again against the same qtb-socks and session:
  14 SOCKS connections. The page was fetched, then the image that only its
  HTML names, and the page's script reported `document.title` and
  `location.href` back through the chain. 1.8 s from starting the browser
  to the page being parsed.
* The 14 username/password pairs logged by the stub are identical to the
  14 the browser sent (as recorded in front of qtb-socks). Two distinct
  pairs: `<the .onion host>:0` for the page and `--unknown--:0` for the
  browser's own requests, each with a 64-character password.

The real tor half of test g is `torvm/tests/test_tor.sh`; see
`torvm/README.md`.

### h. Cost: `bench.py`

400 new connections per path, interleaved; one sample is connect, SOCKS5
greeting, username/password, CONNECT, HTTP request, 0.4 kB page, EOF,
against the tb-probe stub. Throughput: one stream of 512 MiB of zeros per
direction, median of 3, against the test server in a process of its own.
Load average 4.9 to 5.2 on 4 cores during the run, so these are not quiet
numbers, and they move from run to run: an earlier, shorter run (100
connections, 128 MiB, load 1.2) gave +0.37 / +1.62 / +0.84 ms for
tcp / qrexec / mux and 2721, 1842, 1643 and 510 MiB/s download for
direct, tcp, qrexec and mux. Only the order of the paths and the rough
size of the mux figure are stable.

| Path | New connection, median (p10 to p90) | Added | Download | Upload |
|---|---|---|---|---|
| direct to the stub | 0.48 ms (0.39 to 0.67) | | 3660 MiB/s | 2135 MiB/s |
| mode tcp | 0.63 ms (0.45 to 1.04) | +0.15 ms | 2266 MiB/s | 1596 MiB/s |
| mode qrexec (fake client) | 1.85 ms (1.52 to 2.83) | +1.37 ms | 1767 MiB/s | 1844 MiB/s |
| mode mux (fake client, qtb-muxd) | 0.96 ms (0.72 to 1.59) | +0.47 ms | 509 MiB/s | 731 MiB/s |

CPU time per MiB carried (user + system, from /proc, 10 ms resolution over
1.5 GiB): qtb-muxd 0.91 ms down and 0.94 ms up, that is about 1.1 GiB per
CPU-second of Python 3.13; qtb-socks 0.46 / 0.40 ms in mode mux and
0.29 / 0.37 ms in mode tcp; in mode qrexec qtb-socks uses none, the bytes
pass through qrexec-client-vm (here: its stand-in, not measured). Peak
resident memory during these transfers: qtb-socks 1.1 MB (mux), 0.3 MB
(tcp), 0.2 MB (qrexec); qtb-muxd 21.8 MB.

In mode qrexec the added 1.4 ms is the fork and exec of the stand-in; the
real qrexec call it replaces is expected to cost far more and was not
measured. In mode mux a new connection costs no process and no qrexec
call, only an 8-byte OPEN frame on the existing channel.

### Tools used

Nothing is downloaded by the build or the tests. Installed from the Ubuntu
24.04 archive with apt (signatures verified by apt; SHA-256 of the .deb as
listed in the signed archive index): musl-tools and musl-dev 1.2.4-2
(`46c01d212d3eb3a1322693089037f0a5c92383a089d39c392db3c86c19ffb229`,
`4b451ecb6a0f8469883058cf22a807f3bd9cc16d115cc08b7efc35fe8eb44db2`),
shellcheck 0.9.0-1
(`eadf78f4dfcb1a271f47a9be5e38d124dffe9d4fea74956fab34e8c3e322a854`);
gcc 13 and Python 3.11, 3.12 and 3.13 were already on the machine. The
stage binary of the tree as measured had SHA-256
`4a53086cfee91cd867c83b1436ab4c14fcc047527012b90420a0f2377e1923a8`
(166000 bytes). With the change to `src/tcp.c` made in review it is
`918797f0a5bace0ec6565ac346e914dec5e67feb57c63b9601481ec02be60506`
(166000 bytes; the same from two build directories), and with the log
limit for `spawn-failed` in `src/child.c` it is
`d51a18130c87027f573aea8bdc35cf96b5d737009ebeabc54f782d6b0755c8d7`
(166000 bytes; again the same from two build directories). An image built
before that change contains the earlier binary.

### Second run, after review

One `run-tests.sh full --browser --bench` of the tree with the review's
changes (2026-12-24, same container, load average 1.1 at the start and 2.8
at the end, a different build directory): 0 test groups failed.
`test_socks.py` 27 of 27 with the real binary and with the ASan/UBSan
build, 10 of 10 in mode mux under each of the three Pythons. `fuzz_socks.py`
ASan/UBSan: 2569 sessions, 208647 client frames checked, no failure, 7
descriptors before and after, peak 22.3 MB; real flags: 1271 sessions, peak
4.4 MB. Browser test: 2 connections closed while the gate was closed, 14
after it, credentials identical, 2.2 s to the page. `bench.py`: added per
new connection +0.38 / +1.85 / +0.76 ms for tcp / qrexec / mux (direct
0.67 ms); download 2655, 1801, 1511 and 446 MiB/s and upload 2018, 1299,
1645 and 582 MiB/s for direct, tcp, qrexec and mux; qtb-muxd 1.31 / 1.08 ms
of CPU per MiB and 22.6 MB resident. That is the same order of the paths
as in the table above and 10 to 35 % less throughput, on a machine whose
direct path was 27 % slower in this run. qtb-muxd before and after the
review's change to how it queues DATA, measured alternately three times
each (200 connections, 256 MiB): 423 and 436 MiB/s download, 468 and
527 MiB/s upload (medians), which is no difference that this machine can
show.

### Third run, after the log limit for `spawn-failed`

`run-tests.sh quick` (2026-12-24, same container, load average 0.9 to
1.6, 185 s): 0 test groups failed. `test_socks.py` 29 of 29 with the real
binary and with the ASan/UBSan build, 11 of 11 in mode mux under each of
the three Pythons; the seccomp probe in both configurations; `fuzz_socks.py`
ASan/UBSan (30 s): 392 sessions, 35433 client frames checked, no failure,
7 descriptors before and after, peak 21.5 MB; real flags (15 s): 260
sessions, 11460 frames, peak 4.0 MB. `full`, the browser test and
`bench.py` were not repeated: the change is one counter around a log
call.

The `quick` run before this one failed in one group, and the cause was in
the tests: `client-abort`, mode mux, ASan build, "connection refused" at
its first connection, 0.01 s after the start. The helper that starts
qtb-socks took the appearance of the socket's name for "ready", but the
name appears at `bind()` and a connection is accepted only after
`listen()`, two system calls later. It now waits for the `start` line of
the log, which is written after `listen()`. With a delay of 0.4 s
injected between the two calls (strace, by hand), the old helper returned
too early in 6 of 6 starts and the new one in 0 of 6; the ASan group then
passed 4 times out of 4. qtb-socks was not changed for this: a client
that connects between those two calls of a starting qtb-socks is refused
once, as before.

## Not tested

Run elsewhere, not here: `test/e2e/qtb-e2e.sh` boots the real image under Xen
4.17 (emulated). There qtb-socks runs as uid 991 under qtb-init, with the real
`qrexec-client-vm --use-stdin-socket`, libvchan and Xen devices under the
inherited filter (seccomp mode 2, read from `/proc`), in modes mux and qrexec;
pages load in Tor Browser through it, the gate stays shut until activation
across a pause of 10 s and 180 s, and in mode mux the call survives the pause.

Still open:

* The real `qrexec-client-vm`'s exit statuses, its behaviour when the tor
  qube is paused or shut down, the 128-call limit of the daemon.
* dom0's policy engine and a tor qube's qrexec agent: on the bench dom0
  itself is the other end and a stub allows every call. No latency or
  throughput figure of the real path exists; the bench's times are emulated.
* Mode tcp over IPv6: this container's kernel has no IPv6, so neither an
  IPv6 upstream nor the filter's AF_INET6 branch was exercised.
* Other architectures than x86-64 (the filter is then off, by design).
* Tor Browser against a real tor through this path. The browser test ends
  at a SOCKS stub; the real-tor test (`torvm/tests/test_tor.sh`) ends at
  the SOCKS handshake, because tor has no network here.
* More than a few minutes of continuous operation.

## Known limits

* No keep-alive or timeout in the mux protocol. A mux server that accepts
  the session and then stops reading stalls all streams until the call
  ends; qtb-socks keeps running and its memory stays bounded, but it does
  not replace such a session by itself.
* One ordered channel: a lost qrexec call takes all streams with it, and
  all streams share its throughput.
* In mode qrexec every connection costs a qrexec call; a page with dozens
  of connections pays that dozens of times. That is why mux is the default
  in DESIGN.
* The seccomp filter is a deny list; see above for what it is not.
