# How gvpool works

gvpool is the browser half of Fata Morgana; the names of its qubes, files
and services begin with `gvp`.

## Parts

| part | where | language |
|---|---|---|
| `backend/inner` | process 1 of a sandbox: starts Xvfb, the SOCKS relay and the browser; window manager; turns GUI messages into X input | Rust, static |
| `backend/daemon` (gvpoold) | backend qube, root: pool, cgroups, one bridge thread per proxy | Rust, static |
| `proxy/` | one unikernel per window, a disposable of `fata-morgana` | OCaml, MirageOS on Solo5 |
| `dom0/gvpool-manager` | the user's desktop session in dom0: starts the backend again after its end | Python, qubesadmin |

## The qube in the menu

`fata-morgana` is an ordinary disposable template for Qubes: its menu entry
comes from a desktop file in the TemplateVM, is limited to that one by the
feature `menu-items`, and runs `qvm-run --dispvm=fata-morgana --service --
qubes.StartApp+tor-browser`. That the disposable is a unikernel shows only in
its kernel. It answers the calls that Qubes itself makes to a new qube, and
`qubes.StartApp` for this one name. Properties, features and the tag
`gvp-proxy`, by which the policy knows the proxies, are copied by Qubes from
the template to each disposable.

Until `qubes.StartApp` the proxy talks to nobody but dom0. So one that was
started in advance (`preload-dispvm-max`) can be paused for days, and holds
nothing of a backend that has meanwhile been replaced.

The call `qubes.StartApp` lasts as long as the browser: `qvm-run` removes the
disposable when it returns.

## Where tor runs

By default all browsers use one tor qube, `core-tor-u`, and the policy's target
for `qtb.SocksMux` is that qube. gvpoold makes the call once for each browser,
at the handout. The unikernel takes every call for a client of its own, so two
browsers never share a circuit; they do share the tor process, its guard and
its limits. The qube runs all the time: no browser waits for tor to start, and
the guard stays the same until the next restart. The installer makes it only
if there is none, and never changes one that it has not made.

With `--own-tor` the policy's target for `qtb.SocksMux` is `@dispvm:gvp-tor`.
gvpoold makes that call once for each browser, at the handout, so qrexec
starts a tor qube for it and removes it when the call ends. Nothing in gvpoold
or in the tor unikernel is different for that. Two browsers share neither
circuits nor a tor process nor the connection to the guard.

It was chosen over a tor process in the backend, because the backend would
then need a network, and a browser that breaks out of its sandbox would find
one there.

## The picture

Xvfb keeps its screen in a file (`-fbdir`) on a tmpfs that the sandbox shares
with the backend. Each session has one of its own, just large enough for that
file, so that it cannot fill the qube's `/run`; its pages count as the
session's memory. The rows of that file stay as long as the largest screen,
whatever size RandR sets. So one buffer of the full size does for every window
size:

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

## A desktop with Wayland

Windows of qubes reach dom0 as X11's, through `qubes-guid`, also where KWin runs
with Wayland: there they go through Xwayland. Nothing in the proxy is different
for that, see `test/wayland`. What is different is the X screen. It has the real
pixels of all monitors, enlarged by the largest scale of any. gvpool-manager
takes as much of it as one proxy can hold (`screen_size`), and passes on how
large the desktop wants programs to draw: `Xft.dpi`, a resource of the X
server, which KDE and Xfce set. gvp-inner sets the same one in the sandbox
before the browser starts. So a page can learn as much about the scale as from
Tor Browser on any other computer with such a screen, and no more.

Qubes is trying out another way for windows: Wayland over virtio-gpu, without
X11 in dom0. Two ways to use it were weighed in January 2027, and neither is
worth it as long as the GUI daemon is there:

* The proxy speaks it. The unikernel would need a driver for virtio-gpu and a
  Wayland client, in place of 130 lines for the GUI protocol, and dom0 a device
  process for each window. The browser draws without a GPU, so nothing gets
  faster, and the clipboard between qubes would have to be done anew.
* The backend shows the windows, without proxies. That is the least code. But
  then one qube has all windows, and a browser that breaks out of its sandbox
  reaches dom0's graphics code and the windows of all others. Keeping it from
  both is what the proxies are for.

## Messages

Every link carries the header of the Qubes GUI protocol (type, window, length)
and its message types, plus some of gvpool's own (`backend/proto/src/lib.rs`):

    session ready    session -> bridge READY; then its cgroup is frozen
    menu entry       dom0 makes a disposable of fata-morgana, or resumes one,
                     starts qubes-guid for it and calls qubes.StartApp in it
                     proxy -> bridge   qrexec call gvp.Display
                     bridge -> proxy   HELLO version, width, height
                     proxy -> bridge   GRANTS own domain id, references
    qubes-guid there proxy -> bridge   ACTIVATE keyboard layout
                     bridge            takes a waiting session, thaws it, opens
                                       qtb.SocksMux for it, passes ACTIVATE on
                     bridge -> proxy   size, title, cursor, whole picture
                                       (or BUSY, when all sessions are in use)
    browser closed   session ends -> connection ends -> qubes.StartApp returns
                     -> dom0 removes the disposable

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

## The size of the backend

Like other qubes it starts with `memory` and can grow to `maxmem`. But Qubes'
balancing leaves it alone, because it does not report its use (a drop-in for
`qubes-meminfo-writer.service`): otherwise it would be handed all spare memory,
as any qube is, and look full. gvpool-manager sets the size instead. To shrink,
it asks qmemman over its socket in dom0. That cannot make a qube larger, so to
grow it asks qmemman only to free the difference, and lets `sudo xl mem-set` do
the rest, with the connection open: until it is closed, qmemman gives nothing to
others. qubesd starts qubes the same way. Xen enforces the size, whatever the
backend does. One that was taken over could report use after all, and get up to
`maxmem`, as any qube can.

gvpoold is told nothing. It reads `MemTotal`, which follows the balloon, and
starts a waiting session, or lifts a used one's `memory.high`, when there is
room for it beside what all the others may use. Between the handout and that,
a session that wants more is slowed down by the kernel and not killed. That is
no limit: one that insists gets up to its `memory.max`. If the qube has not got
that, its kernel ends the largest process and with it the whole session. The
sessions have the normal OOM score for this; only gvpoold and its helpers have
the service's -900.

## Compressed memory

Most of what a browser has allocated it does not look at again: a tab in the
background, a browser that waits. Linux' zswap compresses such pages, but only
where there is a swap device to which it could write them. What a browser has
seen must not get to a disk, so:

* `gvpool-swap`, a service that runs before gvpoold, makes a swap device from a
  file in `/run` that consists of a hole. It is there for its size only.
* gvpoold sets `memory.zswap.writeback` to 0 for each session. Then the kernel
  writes nothing of it to any swap device, the one that Qubes gives each qube
  included; what does not fit in memory compressed stays as it is. The
  compressed pages count towards the session's `memory.max`.
* If the kernel lacks one of these, sessions get no swap at all, gvpoold says so
  in its log, and everything works as without compression.

A session that is ready to wait is frozen and then compressed as a whole
(`memory.reclaim`), which leaves about 80 MiB of 340.

zstd takes about a quarter less room than lz4 for this, and some more CPU time
(a tenth over a whole run of ten tabs). `vm.page-cluster` is 0: otherwise each
page that is needed again brings up to seven others back with it, which then
stand uncompressed beside it. With the default of 3 up to 800 of the 1200 MiB
were such pages, and half of the browsers with ten tabs were ended.

The browser is told that the computer has 1400 MiB (`--told-mib`; gVisor puts
that into `/proc/meminfo`), a sixth more than its limit. Firefox goes by that in
how much it keeps. Told of 1000 or of 2200 it needed more in the end, with ten
tabs on four machines. Pages do not get to see the figure.

gvpoold looks each second whether a session is about to use up its memory
(`nearly_full` in `cgroup.rs`), and has the relay put a warning before the
window's title. The files of a session (`/tmp`, the home directory, the browser's
data) are tmpfs of a third of the limit each: random data cannot be compressed,
and a full disk is an error that Firefox can show, where a full cgroup ends it.

`test/memory.py` measures all this with real sites: `test/local.sh memory tabs`
(or `windows`, `files`, `limit`, `start`). It connects to them without tor.

## When the tor qube goes away

The call ends, qtb-socks in the session starts its relay again (after 0.2 s,
then less often, every 5 s at last), and that asks for another call. Each has
a socket of its own, so nothing of one is taken for a part of the next.
gvpoold ends the old call first and starts at most one a second: what asks
is the sandbox, and every call costs dom0 a decision.

Later calls have the argument `again`. With one tor qube for all, dom0's
policy allows them with
`autostart=no`, so a browser that is left open does not start a tor qube
that was shut down on purpose, for instance to give it another image. (This is
no protection: the backend could leave the argument out.) The first call of
a browser does start it. With a tor of its own, asking again gets the browser
a new one; Qubes would refuse `autostart=no` for a disposable.

The relay tells process 1 through a pipe whether something has come from the
tor qube on this call. If not for 1.5 s, process 1 puts a message before the
window's title.

## Files

The format of `qubes.Filecopy` is spoken in the sandbox
(`backend/inner/src/files.rs`). The proxy and gvpoold pass the bytes on without
looking at them: a parser there would be one more thing to attack, and would
protect nobody, because the sandbox could write the same bytes itself. The
other qube's `qfile-unpacker` has to stand such input from every qube.

    copied in   proxy -> session   IN_BEGIN name of the qube, then IN_DATA
                session -> proxy   IN_ACK bytes taken; IN_REPLY ends it
    sent out    session -> proxy   OUT_BEGIN, then OUT_DATA
                proxy -> session   OUT_ACK bytes passed on; OUT_REPLY,
                                   the last one empty

In both directions at most 128 KiB are on the way unacknowledged, in pieces of
up to 16 KiB, so a file never holds up the picture for long and neither a slow
qube nor dom0's open question makes a queue grow.

The proxy makes the call, always to `@default`; the policy says `ask`, so the
user picks the target in dom0. A session cannot name one. The proxy only calls
within 5 seconds after it has passed a mouse click on, one call for one click.
That keeps a browser that was taken over from flooding the user with
questions; it does not prevent that such a browser offers another file than
the one it names, and nothing outside the sandbox could tell.

The strip with the button is drawn by process 1, over the browser's window.

## Links

The add-on qubes-url-redirector, in a variant that knows one target ("dom0
asks"), is installed by the browser's policy file at the start of each session.
For a link it starts `gvp-open-link` in the sandbox, which is gvp-inner under
another name; that sends the address to a socket of process 1.

    session -> proxy   LINK address
    proxy -> session   LINK_REPLY why it was not opened; nothing if it was

The proxy takes only http and https addresses in printable ASCII, up to 4000
bytes, without spaces and backslashes: the other qube's service reads one line
and hands it to a browser. It then calls `qubes.OpenURL`, always to `@default`,
so dom0 asks, within 5 seconds after a click or a key, one call for each, and
not for more than 16 that are still open (a call to a disposable lasts as long
as the browser there). As with files, a browser that was taken over could put
another address into that call; the user sees it only in the other qube.

The add-on looks at the browser's requests only while its settings or its list
send some elsewhere. Without that a page finds nothing that is different.

## The control port

Without `--tor-control` the browser runs with `TOR_PROVIDER=none` and never
asks. With it, it uses a control port (`TOR_SKIP_LAUNCH`,
`TOR_CONTROL_IPC_PATH`) and applies its SOCKS settings only when that has
answered; the profile in the image has the same ones already, from the runs
that made it. A waiting browser has no way to tor, so gvp-inner listens on the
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

## Short onion names

Tor Browser knows SecureDrop's `NAME.securedrop.tor.onion` names from a signed
list. The profile keeps it in `onion-aliases.json`, with the time of the last
look for a newer one ("lastCheck"). The browser asks securedrop.org when it
starts, if that time is more than a day ago, and otherwise when the day is
over. It asks once: without an answer it keeps its list and asks again a day
later (`OnionAliasStore.sys.mjs`, read in 16.0.4). qtb's build writes "never"
into the image's file. So a browser asked while it was started to wait, when
it had no way to tor, and its list stayed as old as the bundle.

gvp-inner writes another time into the session's own copy of the file before
it starts the browser: a day ago, less gvpoold's `--start-timeout` (given to
the session as `GVP_START_LIMIT`) and 5 seconds. A session that is not ready
within that timeout is ended, so when the question is due the session either
waits frozen or has been given out. A frozen browser's clocks go on, and it
asks as soon as it is woken. The question is never on its way while the
session is frozen: the browser gives a connection 90 seconds, which would be
over on waking.

A browser that is woken asks before ACTIVATE has reached its session.
qtb-socks can turn connections away until a file appears, which was done until
ACTIVATE, and the browser gives up after ten refusals. gvp-inner now names a
file that is there from the start. A connection that comes early waits with
the call to the tor qube, which nobody answers before the handout; that, on
the other side of descriptor 4, is what keeps a waiting browser from tor.

"Tor Browser (Safer)" ends the waiting browser and starts another from the
templates, whose file says "never" again. That one asks while it starts; its
window has been given out by then.

The browser fetches the list and checks its signature itself, with SecureDrop's
key from the image. Nothing outside a sandbox reads what the site sends, and
no session gets anything from another. `build.sh` refuses an image whose file
does not begin with that time, which gvp-inner could not set.

## Users and files

Each session has a user namespace with 65536 ids of its own, so its processes
are user 1048576 + 65536 n in the backend qube and nobody that owns anything.
The image belongs to root: a session reads what everybody may read. The two
directories that the browser writes to, its home and Tor Browser's `Data`, are
tmpfs inside the sandbox; gvp-inner fills them from templates in the image
(`PRIVATE` in `backend/daemon/src/session.rs`, 33 MiB). Everything else that a
session writes to the image goes to an overlay in its own memory.

## SELinux

In a template of Fedora the installer loads `backend/selinux/gvpool.cil`. Each
part of the backend has a domain of its own there, which it gets when its
program is started, so nothing in the programs knows of it:

| domain | what runs in it | what it has beyond memory and its own pipes |
|---|---|---|
| `gvpool_start_t` | the script `gvpool-start`, until it starts gvpoold | asks Qubes' settings |
| `gvpoold_t` | gvpoold | `/run/gvpool`, cgroups, Xen's devices, but of their ioctls only the one that maps a grant; starts and ends sandboxes |
| `gvpool_relay_t` | the process that reads what one proxy and one browser say | nothing |
| `gvpool_call_t` | the call to the tor qube | qrexec |
| `gvpool_runsc_t`, `gvpool_setup_t`, `gvpool_umount_t` | gVisor's own programs while they set a sandbox up | namespaces, mounts, the image for reading |
| `gvpool_sentry_t` | the sandbox with the browser | memory that it may execute, for compiled JavaScript |

They are not in the attribute `domain`, by which Fedora's policy gives every
ordinary domain a number of things, such as loading modules by name and a few
sockets. So all that they may do stands in this one file. At its end are
`neverallow` rules with what none of them may ever get.

Fedora skips `neverallow` when it loads a module; `test/selinux.sh` looks at it.
One of Fedora's own says that every process is in `domain`. The policy breaks it
on purpose, and Fedora's does not pass its own rules either.

The sandbox's domain is entered with the last program that gVisor starts, when
the sandbox is complete, and there is no way back from it. All sessions share
it: what keeps them apart are their users, namespaces and gVisor, not SELinux.

The right to call the tor qube belongs to the file `gvpool-call`
(`backend/call`), which makes this call and no other. Besides it gvpoold can
start only itself and runsc. `gvpool-call` is installed only together with the
policy, and `gvpool-start` tells gvpoold to use it if it is there.

## When the backend goes away

gvpoold gives up its qube when the last session has ended and no proxy is
connected that still wants one. From then on it sends no HELLO; a proxy that
gets none calls again every second, for 90 seconds, and one of these calls
starts the qube anew if gvpool-manager has not.

After a crash or a `qvm-kill` of the backend its proxies may not notice. When
the user closes such a window and nothing comes from the backend for 15
seconds, the proxy ends.

## Limits per session

`memory.max` 1200 MiB, `memory.high` 400 MiB until the session is in use and
the qube has the memory (see "The size of the backend"), nothing written to swap
(see "Compressed memory"), `memory.oom.group` (the session ends as a whole), `pids.max` 4096, `cpu.weight` 100. A refill starts 3 seconds after a browser was given out, or at once when somebody waits, and must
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
  And what that qube does wrong (its first message, a message's length, a short
  exit code) fails or ends the call and not the unikernel. The same holds for a
  qube that calls here, which is one that copies a file in: an error at the
  close of its call, which it can cause with what it writes into the call's
  shared page, ends that call only.
