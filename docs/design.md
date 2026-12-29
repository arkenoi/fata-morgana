# How gvpool works

gvpool is the browser half of Fata Morgana; the names of its qubes, files
and services begin with `gvp`.

## Parts

| part | where | language |
|---|---|---|
| `backend/inner` | process 1 of a sandbox: starts Xvfb, the SOCKS relay and the browser; window manager; turns GUI messages into X input | Rust, static |
| `backend/daemon` (gvpoold) | backend qube, root: pool, cgroups, one bridge thread per proxy | Rust, static |
| `proxy/` | one unikernel per window | OCaml, MirageOS on Solo5 |
| `dom0/gvpool-manager` | the user's desktop session in dom0: keeps the qubes running, starts qubes-guid | Python, qubesadmin |

## The picture

Xvfb keeps its screen in a file (`-fbdir`) on a tmpfs directory that the
sandbox shares with the backend. The rows of that file stay as long as the
largest screen, whatever size RandR sets. So one buffer of the full size does
for every window size:

* The proxy allocates it and grants each page twice: to dom0 for reading, to
  the backend for writing.
* The session reports what was painted (X damage), the bridge copies those
  rectangles from the file into the granted pages with `pread`, then sends
  SHMIMAGE. While the proxy has not taken earlier messages, rectangles are
  collected and merged: a slow screen gets fewer pictures, not older ones.
* The bridge never maps the session's file. A session that cuts it short
  causes an error for itself, not a SIGBUS in gvpoold.

1920x1080 needs 2025 pages, 4050 grants. mirage-xen's table holds 2048, hence
`patches/0001`.

## Messages

Every link carries the header of the Qubes GUI protocol (type, window, length)
and its message types, plus four of gvpool's own (`backend/proto/src/lib.rs`):

    proxy boots      proxy -> bridge   qrexec call gvp.Display
                     bridge -> proxy   HELLO version, width, height
                     proxy -> bridge   GRANTS own domain id, references
    session ready    session -> bridge READY; then its cgroup is frozen
    window wanted    dom0 starts qubes-guid for the proxy, which connects
                     proxy -> bridge   ACTIVATE keyboard layout
                     bridge            takes a waiting session, thaws it, opens
                                       qtb.SocksMux for it, passes ACTIVATE on
                     bridge -> proxy   size, title, cursor, whole picture
    browser closed   session ends -> connection ends -> proxy exits

Every receiver has a list of the types it takes from that sender, each with an
exact or a maximum length; anything else ends the connection. What the proxy
passes to dom0 it writes itself from checked values. The one exception is
clipboard text: it goes through as it is, once for each time the user copies
from this window with Qubes' own key combination, up to 256000 bytes.

The session's descriptors are 3 (the bridge) and 4 (tor). On 4 the session
asks for its way to tor with four bytes, and nobody reads them before the
handout. Then gvpoold starts a `qtb.SocksMux` call and sends the four bytes
back with a socket, the call's other end (`backend/daemon/src/tor.rs`).

dom0's daemon can go away and come back (`qvm-start-daemon`, a new login): the
proxy accepts it again and sends ACTIVATE again, and the session goes on.

## When the tor qube goes away

The call ends, qtb-socks in the session starts its relay again (after 0.2 s,
then less often, every 5 s at last), and that asks for another call. Each has
a socket of its own, so nothing of one is taken for a part of the next.
gvpoold ends the old call first and starts at most one a second: what asks
is the sandbox, and every call costs dom0 a decision.

Later calls have the argument `again`. dom0's policy allows them with
`autostart=no`, so a browser that is left open does not start a tor qube
that was shut down on purpose, for instance to give it another image. (This is
no protection: the backend could leave the argument out.) The first call of
a browser does start it.

The relay tells process 1 through a pipe whether something has come from the
tor qube on this call. If not for 1.5 s, process 1 puts a message before the
window's title.

## The control port

Without `--tor-control` the browser runs with `TOR_PROVIDER=none` and never
asks. With it, it uses a control port (`TOR_SKIP_LAUNCH`,
`TOR_CONTROL_IPC_PATH`) and applies its SOCKS settings only when that has
answered. A waiting browser has no way to tor, so gvp-inner listens on the
control socket but accepts nothing before ACTIVATE: the browser paints its
window, is counted as ready, and its first request waits in the queue.

After ACTIVATE each control connection becomes one more stream of the same
`qtb.SocksMux` call. The tor unikernel tells them from SOCKS ones by the
first byte: a letter, not 5. What it shows is this call's: other browsers'
circuits and the guard stay hidden (see its README).

When the call ends, so does the control connection, and Tor Browser shows a
bar with a button for a new one. gvp-inner holds that new connection until
the tor qube answers, so the bar goes by itself if the button was pressed
during the wait.

## Users and files

Each session has a user namespace with 65536 ids of its own, so its processes
are user 1048576 + 65536 n in the backend qube and nobody that owns anything.
The image belongs to root: a session reads what everybody may read. The two
directories that the browser writes to, its home and Tor Browser's `Data`, are
tmpfs inside the sandbox; gvp-inner fills them from templates in the image
(`PRIVATE` in `backend/daemon/src/session.rs`, 33 MiB). Everything else that a
session writes to the image goes to an overlay in its own memory.

## When the backend goes away

A proxy ends when its connection to the backend does. After a crash or a
`qvm-kill` of the backend it may not notice; so gvpool-manager gives out no
proxy from before the backend's end, and kills those that are left before it
starts the backend again.

## Limits per session

`memory.max` 1500 MiB, no swap, `memory.oom.group` (the session ends as a
whole), `pids.max` 4096, `cpu.weight` 100. A refill starts at the moment a browser is given out and must
not slow that browser down, so its weight is 10, until somebody waits for it or
a third of the start timeout has passed.

A session counts as ready when the browser has painted and the cgroup has used
almost no CPU time for several intervals.

## Patches

* `0001-mirage-xen-larger-grant-table`: 64 pages of grant table instead of 4.
* `0002-mirage-qubes-peer-and-versions`: mirage-qubes 2.1.0 ends the unikernel
  when the qube that answers a call speaks another version of qrexec than 4. An
  agent from Qubes 4.2 speaks 3, which is the same on data connections, and a
  newer one would go on with 4. The patch also exposes the peer's domain id.
