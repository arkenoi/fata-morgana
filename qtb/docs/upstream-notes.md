# Notes for other projects

While qtb was built, defects and surprises turned up in the programs it uses. This file lists
them so that the owner of this repository can report them, or not. **Nothing in it has been
reported to anybody.** No issue, mail or pull request was written.

How the entries were checked, on 2026-12-25:

- *Seen* means that it happened in an experiment of this project; the entry says where. *Read*
  means that it follows from the source and was not tried. Evidence tags are those of
  `docs/research.md`: **source reading**, **measured here, native container**, **measured here,
  emulated**, **inference**.
- Nothing was seen on a real Qubes system. What an entry says about stock users is an
  [inference] unless it says otherwise.
- Every line number was looked up again in the version named. "Still there" means that the
  newest public source was read: for Qubes the main branches of 2026-12-20 to 2026-12-23
  (`vmside.c`, `xside.c` and `dvmtemplate.py` were fetched again and are unchanged), for Linux,
  QEMU, Firefox and Tor Browser single files of the main branch, fetched on 2026-12-25.
- A fix without a patch of ours is a proposal. It was not tried.
- Whether somebody has reported a thing before was hardly checked. The tracker of Qubes was
  searched for `XGetAtomName`, `xcb_shm_attach_fd`, `handle_wmname`, animated pointers, the
  message of entry 11, the filling of the preload pool and KASLR in PVH. By their titles only
  the two issues named in entry 11 fit; #9554 (open, "Set the window title in the GUI daemon")
  may touch the function of entry 9. The issues themselves could not be opened from here, and
  no other tracker was searched. Search before you report.

## Overview

| Nr. | Project | In short | How known | Who notices |
|---|---|---|---|---|
| [1](#1-gui-agent-an-x-client-can-fill-the-agents-memory-and-log) | Qubes GUI agent | an X client can fill the agent's memory and log | seen; patch here | every Linux qube, only itself |
| [2](#2-gui-agent-the-picture-of-a-large-pointer-is-never-freed) | Qubes GUI agent | the picture of a large pointer is never freed | read; one half seen | the same |
| [3](#3-gui-agent-a-list-of-12-entries-can-get-a-13th) | Qubes GUI agent | a list of 12 entries can get a 13th. **Security contact first** | read | the same |
| [4](#4-gui-agent-a-changed-_xembed_info-does-nothing) | Qubes GUI agent | a changed `_XEMBED_INFO` does nothing | read | some tray icons |
| [5](#5-gui-agent-44-a-window-that-is-too-early-never-appears) | Qubes GUI agent 4.4 | a window that is too early never appears | seen | R4.4 with a very fast session |
| [6](#6-gui-agent-44-a-dead-x-server-goes-unnoticed-before-the-first-connection) | Qubes GUI agent 4.4 | a dead X server goes unnoticed before the first connection | seen | R4.4, preloaded disposables |
| [7](#7-x-input-driver-the-whole-x-server-sleeps-for-a-second) | Qubes X input driver | the whole X server sleeps for a second | seen with a stand-in | some starts, 1 s |
| [8](#8-gui-agent-pointers-that-dom0-shows-as-an-arrow) | Qubes GUI agent | several pointers become an arrow in dom0 | seen | every Linux qube |
| [9](#9-gui-daemon-a-crash-without-xlibs-locale-files) | Qubes GUI daemon | a crash without Xlib's locale files | seen | nobody on a complete dom0 |
| [10](#10-shmoverride-and-linux-the-first-window-of-an-x-server-can-stay-blank) | Qubes shmoverride, Linux gntdev | the first window of an X server can stay blank | seen | dom0, at most once per login |
| [11](#11-core-admin-an-interrupted-import-locks-the-volume) | Qubes core-admin | an interrupted import locks the volume | half seen, half read | `qvm-volume import` on LVM or ZFS |
| [12](#12-core-admin-zfs-removes-the-old-volume-before-the-new-one-has-its-name) | Qubes core-admin | ZFS removes the old volume before the new one has its name | read | ZFS pools |
| [13](#13-core-admin-an-empty-preload-pool-waits-for-the-next-click) | Qubes core-admin | an empty preload pool waits for the next click | read | users of preloaded disposables |
| [14](#14-core-admin-two-kernel-options-can-grow-together) | Qubes core-admin | two kernel options can grow together | seen | makers of kernel packages |
| [15](#15-qrexec-agent-built-without-pam-it-ignores-the-user) | Qubes qrexec | built without PAM, the agent ignores the user | seen | packagers; perhaps an Alpine port |
| [16](#16-linux-xen-pvh-guests-measure-the-cpu-speed-on-a-timer-that-is-not-there) | Linux, Xen | PVH guests measure the CPU speed on a timer that is not there | seen; patch here | every PVH qube, about 50 ms |
| [17](#17-linux-acpi-without-pci) | Linux, ACPI | three errors and no DSDT without PCI | seen | makers of small kernels |
| [18](#18-linux-and-xen-no-kaslr-when-dom0-loads-the-kernel) | Linux, Xen | no KASLR when dom0 loads the kernel | seen | every PVH qube with a dom0 kernel |
| [19](#19-qemu-an-injected-interrupt-can-arrive-twice) | QEMU, TCG | an interrupt injected by a nested hypervisor can arrive twice | seen; patch here | nested virtualisation without KVM |
| [20](#20-qemu-reads-of-cr2-to-cr8-are-checked-as-reads-of-cr0) | QEMU, TCG | reads of CR2 to CR8 are checked as reads of CR0 | seen; patch here | the same |
| [21](#21-tor-browser-the-limit-for-small-machines-is-zero) | Tor Browser, Firefox ESR | the limit for machines with little memory is 0 | seen | machines with 4 GiB or less |
| [22](#22-tor-browser-a-policy-file-can-be-seen-by-web-pages) | Tor Browser, Firefox | a policy file can be seen by web pages | seen | whoever ships a `policies.json` |
| [23](#23-tor-browser-a-failed-update-of-the-onion-names-waits-a-day) | Tor Browser | a failed update of the onion names waits a day | seen | sessions that start offline |
| [24](#24-tor-the-check-of-the-configuration-accepts-a-listener-that-cannot-be-opened) | tor | `--verify-config` accepts a listener that cannot be opened | seen | whoever adds a `SocksPort` |
| [25](#25-small-things) | several | small things | mixed | |

**Security.** Two entries should go to a private contact before a public tracker:

- Entry 3, to the security contact of Qubes (<https://www.qubes-os.org/security/>). It is a
  write behind the end of an array in a process that runs as root. As far as was read it stays
  inside the qube.
- Entry 15, but only its part about the port for Alpine Linux, to the maintainer of that port:
  services may run there with more rights than dom0 asked for. The packages of Qubes itself are
  not affected.

Entries 1 and 2 let a program without privileges use up the memory of its own qube, which it can
do anyway. They concern the same file as entry 3, so they can go into the same mail. The other
entries are ordinary bugs or surprises.

## Qubes OS

Versions: GUI agent `qubes-gui-agent-linux` main 4.4.2 (da90c4ff) and release4.3 4.3.22
(c96eb681); GUI daemon `qubes-gui-daemon` release4.3 4.3.21 (89e98a40) and main 4.4.0
(04fa479d); `qubes-core-admin` release4.3 4.3.55 (d092db8) and main 4.4.1 (8e45f31);
`qubes-core-qrexec` release4.3 4.3.15 (205db68a) and main 4.4.2 (e0e9458). Line numbers are of
the first version named in an entry.

### 1. GUI agent: an X client can fill the agent's memory and log

**Where.** `gui-agent/vmside.c`, main: 1571-1572 and 1801-1803 (messages), 740 and 784-786
(window titles), 1628-1642 and 1679-1693 (`_XEMBED_INFO`), and the query for the size of a
selection. Release4.3 has the same code (1338, 1557, 721, 765, 1384, 1435).

**What happens.** The agent runs as root and names X atoms in its messages. `XGetAtomName()`
returns a copy that has to be freed, and no message frees it. An atom is up to 64 KiB of text
that any X client may choose. Two of these messages are printed at the default log level, for
events that every client can send: "Not supported selection_req target" and "toggle window ...
not supported". Results of `XGetWindowProperty()` and `XGetWMName()` are not freed when the
property is empty or of another type.

**Seen** on the bench with a real `qubes-guid` connected, one run each: 300 events of one of the
two kinds, with a name of 60,000 bytes, added 18.0 MB to the log and 17.6 MB to the agent's
memory; 10,000 events of the other kinds added 0.3 MB each. With the patch both stayed as they
were [measured here, emulated; `guest/agents/README.md`, "GUI agent, floods from an X client";
test `guest/agents/tests/guid-test.sh`].

**Fix.** `guest/agents/patches/gui-agent-client-strings.patch` (against main, written so that it
can be sent): frees the names and the forgotten results, prints the two messages only with `-v`.

**Stock users.** A program can make the root process of its own qube grow and fill the file
system its log is on. No other qube and nothing in dom0 is touched.

### 2. GUI agent: the picture of a large pointer is never freed

**Where.** `gui-agent/vmside.c`, main 502-509, release4.3 483-490, `find_cursor_by_image()`.

**What happens.** For a pointer shape without a name the agent asks the X server for its picture
with `XFixesGetCursorImage()`. If the picture is wider or higher than 512 pixels the function
returns, as a precaution, but without `XFree(live_img)`. The picture has 8 bytes per pixel, and
the path is taken every time such a pointer is shown over a window.

**Read**, for the agent. The X part was tried: Xvfb accepts a pointer of 600x600 pixels, and 50
queries of it without `XFree()` made the asking program 142 MB larger, 4 MB with it [measured
here, native container, one run each]. This was found after qtb's images were finished; **the
patch of entry 1 does not contain it**, so qtb's own agent has the leak, too.

**Fix.** One line, `XFree(live_img);`, before that `return CURSOR_DEFAULT;`.

**Stock users.** As in entry 1, and faster: a few hundred changes of the pointer are enough for
the memory of a small qube.

Next to it, harmless: line 567 prints "Precomputing hashed cursors ..." without an end of line,
at the default level, and again for every nameless pointer as long as the table stays empty,
which it does when no pointer theme is installed.

### 3. GUI agent: a list of 12 entries can get a 13th

**This one looks security-relevant. Send it to the security contact first, not to a public
tracker.**

**Where.** `gui-agent/vmside.c`, main 2679-2729, release4.3 2408-2458, `handle_window_flags()`.

**What happens.** The function reads up to 10 atoms of a window's `_NET_WM_STATE`, copies those
that it keeps into `Atom new_state_list[12]` and then adds up to three more, one for each flag
that dom0 wants set. 10 and 3 is 13.

**Read, not tried.** The ten atoms are the client's. The three flags come from dom0's GUI
daemon, which would have to report all three (full screen, demands attention, minimised) as new
in one message; nothing was found that forbids it, and whether a window manager ever does it is
not known. The value written behind the array is one number that the client does not choose.

**Fix.** An array of 13 entries, or a check of `j` before each of the three additions.

**Stock users.** Probably nothing. If it happens, a crash of the agent is the likely end, and
with it the windows of that qube are gone. Whether more can be made of it was not studied. dom0
and other qubes are not involved.

### 4. GUI agent: a changed `_XEMBED_INFO` does nothing

**Where.** `gui-agent/vmside.c`, main 1622-1642, release4.3 1378-1398, in
`process_xevent_property()`.

**What happens.** Three slips in one branch. `if (wd->is_docked) return;` leaves for the docked
windows, while its comment says "on non-docked windows". `if (ret && ...)` waits for an error,
because success is 0. And `((int*)data)[1]` reads the upper half of the first number, because
Xlib returns `long`; the branch for new tray icons (main 1690) has it right.

**Read.** Not tried.

**Fix.** `!wd->is_docked`, `ret == Success`, `((unsigned long*)data)[1]`. All three together:
with only the second one mended, the branch would start to map and unmap ordinary windows.

**Stock users.** A tray icon that hides or shows itself by changing this property, as the XEMBED
protocol intends, does not do so.

### 5. GUI agent 4.4: a window that is too early never appears

**Where.** `gui-agent/vmside.c`, main 3033-3119. Release4.3 has the same gap (2757-2775) by
reading; there the X server starts only after dom0 has connected.

**What happens.** Since 4.4 the agent starts Xorg, asks to be told about new windows (3052-3054)
and then waits for dom0. It does not ask which windows exist already. A window that was created
between the start of the X server and that moment is unknown to it for good. Nothing is logged.

**Seen** on the bench: of two clients started as soon as the X server's socket existed, the one
that maps its window at once never appeared in dom0, the slower one did [measured here,
emulated, one boot; `test/e2e/README.md`, "Start the clients after the agent"].

**Fix.** After `XSelectInput()`, list the children of the root window with `XQueryTree()` and
treat them like new ones, with the server grabbed, so that none is counted twice. qtb goes
round it: it starts clients only when `/run/qubes/gui-agent.status` reads `started`.

**Stock users.** Unlikely: a stock session runs several programs before the first window. It
matters to minimal guests and kiosk-like setups on R4.4.

### 6. GUI agent 4.4: a dead X server goes unnoticed before the first connection

**Where.** `gui-agent/vmside.c`, main 3114-3116 (the wait), 2872-2885 (the signal handler), 3132
(the only check).

**What happens.** If Xorg ends while the agent waits for the GUI daemon, the signal handler
notes it, but the note is read only after a daemon has connected. Until then the agent looks
healthy.

**Seen** on the bench: Xorg killed while a daemon was connected ended the agent; killed while
the agent waited, the agent was still there 20 s later [measured here, emulated;
`guest/agents/README.md`].

**Fix.** Not just a check in that loop: `libvchan_wait()` itself goes on waiting after a signal
(`qubes-core-vchan-xen` main 866285ad, `vchan/io.c:342-359`). Either poll
`libvchan_fd_for_select()` in the agent and look at `x_pid` after `EINTR`, or let the signal
handler end the agent as long as no daemon is connected.

**Stock users.** On R4.4 a preloaded disposable whose X server crashed while it waited is handed
out as if it were fine, and no window ever comes.

### 7. X input driver: the whole X server sleeps for a second

**Where.** `xf86-input-mfndev/src/qubes.c:516-529`, the same file on both branches.

**What happens.** If the agent does not listen on its socket yet when the X server switches the
input device on, the driver calls `sleep(1)` and tries again. This is the server's only thread:
nobody is served meanwhile. The agent creates the socket after it has started Xorg
(`gui-agent/vmside.c`, main 1990-2028 after 3033), so the order is a race.

**Seen** with a stand-in for the agent that opened its socket 300 ms late: the driver connected
after 1000 ms or more. With the real agent (main) it was never seen, in 23 boots of the bench
with a start script that does not wait for the socket. That proves little for a fast machine:
the emulated X server needs seconds to get to its input devices, the agent at most 170 ms to its
socket. qtb leaves nothing to it: its `qubes-run-xorg` starts Xorg only when the agent listens
[measured here, native container and emulated; `guest/agents/README.md`, "The input driver's
one-second sleep"].

**Fix.** Create the listening socket before Xorg is started; or wait in steps of 10 ms.

**Stock users.** Now and then a start that takes a second longer, if at all.

### 8. GUI agent: pointers that dom0 shows as an arrow

**Where.** `gui-agent/vmside.c`, main 303-334 (end of the table `supported_cursors`), 421-448.

**What happens.** dom0 is told the shape of the pointer by a number that the agent looks up by
name. `help`, `not-allowed`, `grab`, `copy`, `alias`, `move`, `zoom-in`, `zoom-out` and the
diagonal double arrows are not in the table, so dom0 shows its arrow. `wait` and `progress` are
in it, but with a theme that animates them the agent sends a message for every picture of the
animation, and each says "default".

**Seen** with Tor Browser, Adwaita's pointers and a stand-in for the GUI daemon: the 18 shapes
of CSS that are in the table and not animated came out right, the others as "default" [measured
here, native container; `guest/rootfs/README.md`].

**Fix.** More lines in the table, for example `help` to `XC_question_arrow`, `not-allowed` to
`XC_circle`, `grab` to `XC_hand2`. For the animated ones the pictures of the whole animation
would have to be in the table of `precompute_hashed_cursors()`; why the name is missing in those
events was not looked at.

**Stock users.** No "forbidden" sign and no hourglass from a qube.

### 9. GUI daemon: a crash without Xlib's locale files

**Where.** `gui-daemon/xside.c`, release4.3 3217-3262, `handle_wmname()`; main 3471 is the same.

**What happens.** The result of `Xutf8TextListToTextProperty()` is not checked. If it fails,
`text_prop` is uninitialised, is given to `XSetWMName()` and `XSetWMIconName()`, and its pointer
to `XFree()`.

**Seen**: without `/usr/share/X11/locale` the daemon ended with SIGSEGV at the first window
title [measured here, emulated; run `failed-no-xlocale`, `test/e2e/README.md`].

**Fix.** Start with `XTextProperty text_prop = { 0 };`, and set the two old properties only if
the call returned 0 or more. The UTF-8 properties next to them do not need it.

**Stock users.** None: dom0 has these files. The failure depends on dom0's installation, and no
way was found for a qube to cause it. A dom0 or GUI qube built from fewer packages would see it.

### 10. shmoverride and Linux: the first window of an X server can stay blank

**Where.** Linux 6.18.71 `drivers/xen/gntdev.c:1119`, `mm/mmu_notifier.c:643`,
`mm/vma.c:2286-2339`; `qubes-gui-daemon` `shmoverride/shmoverride.c:115-123`, the same on both
branches. In Linux master (7.4) the three places are still like that.

**What happens.** dom0's X server maps a window of a qube with `mmap()` of a grant device. In a
PV dom0 the first such mapping of a process registers an MMU notifier. For that the kernel
takes all locks of the address space, and gives up with `EINTR` if a signal is pending. The X
server sends itself such a signal from a timer while it is busy (its "smart scheduler"). Nobody
tries again: the daemon logs `xcb_shm_attach_fd failed ... BadAccess`, and the window stays
blank until it is resized or mapped again.

**Seen** on the bench: 8 of 65 first connections to a fresh Xvfb had a failed mapping, each with
`EINTR`; none of 38 when the timer was off (`-dumbSched`); none of 38 connections and 36 windows
after a first mapping had succeeded [measured here, emulated; `test/e2e/README.md`, "The first
window of an X server"].

**Fix.** The small one: in `mmap_grant_refs()` call `real_mmap()` again while it fails with
`EINTR`. The daemon could also ask for a new dump after a failed attach. In the kernel `mmap()`
returning `EINTR` is the surprise; `gntdev_mmap()` could map it to a restart of the call.

**Stock users.** At most the first window of a qube after dom0's X server has started, and only
if the signal falls into one system call. The emulator makes that far more likely; how often
real hardware does it was not measured. The Linux half is for the Xen maintainers of Linux, the
other for Qubes.

### 11. core-admin: an interrupted import locks the volume

**Where.** `qubes-rpc/admin.vm.volume.Import` 40, 48-52, 72, 100-104;
`qubes/api/internal.py:189-275`; `qubes/storage/lvm.py:651,694-703,728,812-813`,
`qubes/storage/zfs.py:2387,2633-2641`. The script is the same on main, the check also.

**What happens.** An import has a begin and an end, two calls of the script to qubesd. If the
script is ended by a signal in between, for example by Ctrl-C on `qvm-volume import`, the end is
never sent. On LVM and ZFS the half-filled import volume then blocks the real one: a new import,
a revert and a start of the qube all stop with "Import operation in progress on ...". The pools
of type file and file-reflink overwrite the leftover.

**Seen** for the script, run with a stand-in for `qubesd-query`: after SIGINT, SIGTERM, SIGHUP
and SIGKILL no `ImportEnd` was sent [measured here, native container; `dom0/NOTES.md` section
1, `dom0/tests/test_install.py`]. What the pools do then was **read**.

**Way out**, from the source, not tried on a real system:

    printf 'fail\nabandoned' | qubesd-query -c /var/run/qubesd.internal.sock \
        dom0 internal.vm.volume.ImportEnd VMNAME root

It answers with an error, "Data import failed: abandoned", and that is success. First make sure
that no import is running.

**Fix.** A trap for INT, TERM and HUP in the script that sends `fail`. SIGKILL and a crash of
dom0 need more: qubesd could remember which import is running and remove a leftover that belongs
to none.

**Stock users.** Whoever interrupts an import on LVM, which is a common pool type. A template in
that state cannot be started either.

Related and already known: a *failed* commit left the same volume behind on LVM. The sources
named above contain `_discard_import()` for it; the tracker lists #11289 as closed.

### 12. core-admin: ZFS removes the old volume before the new one has its name

**Where.** `qubes/storage/zfs.py:2668-2683`, `import_data_end()`; main 2662-2676.

**What happens.** At the end of an import the old volume is removed, then the import volume
gets its name. If the second step fails, or dom0 stops between the two, the qube has no volume
of that name. The data is still there under the name of the import volume.

**Read**, not tried.

**Fix.** Rename the old one, rename the new one, remove the old one.

**Stock users.** ZFS pools only, and only in a window of a few moments.

### 13. core-admin: an empty preload pool waits for the next click

**Where.** `qubes/vm/mix/dvmtemplate.py:247-269`, 482-577, 723-730; main the same but for line
numbers.

**What happens.** The pool of preloaded disposables is filled in answer to events: the size is
set, a member is used, a template changes, the machine boots or wakes up, a disposable is asked
for. If such a fill fails, or finds too little memory, nothing tries again when there is memory.
Setting `preload-dispvm-max` to the value it already has does nothing either (line 260).

**Read**, not tried.

**Fix.** Perhaps none: a timer costs something, too. A repeated attempt after some minutes, or a
line in the documentation: "set it to 0 and then to N".

**Stock users.** The next click after a failed fill takes as long as without preloading. It also
starts the next fill.

### 14. core-admin: two kernel options can grow together

**Where.** `qubes/vm/qubesvm.py:2694-2718`, `templates/libvirt/xen.xml:63-73`; main the same.

**What happens.** qubesd takes the text of `default-kernelopts-common.txt` without its newline,
and the template puts the qube's own options directly behind it. Without a space at the end of
the file the last option and the first one become one word.

**Seen** with a kernel directory of our own: `page_alloc.shuffle=1clocksource=tsc`, and the
guest silently kept another clock source [measured here, emulated; `docs/research.md` section
6.1].

**Fix.** A space between the two in the template. An additional one does no harm.

**Stock users.** None: the stock package writes a space at the end of the file [source reading;
`docs/research.md` section 6.1]. It is a trap for makers of kernels.

### 15. qrexec agent: built without PAM, it ignores the user

**Where.** `agent/Makefile:6,12` and `agent/qrexec-agent.c:351-361`; main the same.

**What happens.** The Makefile looks whether the PAM headers are on the build machine and, if
they are not, builds without PAM and does not say so. In that build a service runs as the user
of the agent, which is root, whatever user dom0 asked for. A plain command needs `/bin/su`.

**Seen** on the bench with such a build; with our patch calls for `user` run as uid 1000
[measured here, emulated; `guest/agents/README.md`, `test/xen-harness/README.md`].

**Fix.** `guest/agents/patches/qrexec-agent-nopam-setuid.patch` looks the user up and changes
to it. It also starts services without a login shell, which upstream may not want; the older
form in `test/xen-harness/patches/` keeps the shell. A build that stops, or at least says
"building without PAM", would already help.

**Stock users.** None: the packages for Debian, Fedora and Arch Linux require PAM to build.
**The port for Alpine Linux may be affected.** Its recipe (`qubes-vm-qrexec` 4.4.2, `APKBUILD`)
does not list `linux-pam-dev` among the packages it needs, while the ports of the core agent
and the GUI agent beside it do. Unless another package brings the headers along, every service
in such a qube runs as root [source reading of the recipe; the package itself was neither built
nor looked at]. There the fix is one more word in `makedepends`. Tell its maintainer directly
first.

## Linux

### 16. Linux, Xen: PVH guests measure the CPU speed on a timer that is not there

**Where.** `arch/x86/xen/time.c:569` (6.18.71). Still there in 6.18.y and in master (7.4).

**What happens.** Xen tells Linux the speed of the TSC, and `xen_init_time_common()` uses it
for `x86_platform.calibrate_tsc`, but not for `calibrate_cpu`. So the kernel tries to measure
it on the old PIT timer. A PVH guest has none; every read of its port leaves the guest and
returns 0xff, which keeps the loop going to its end. The result is then thrown away.

**Seen** on the bench: 100,004 of the 104,080 exits of a boot are these reads, and the kernel
logs "tsc: Fast TSC calibration failed" [measured here, emulated; `kernel/README.md`]. The
authors of Edera's kernel give 48 ms per boot [published measurement; `docs/research.md`
section 6.4].

**Fix.** One line, `x86_platform.calibrate_cpu = xen_tsc_khz;`, in
`kernel/patches/0001-x86-xen-take-cpu_khz-from-the-hypervisor.patch`. KVM does the same.
**Edera has the same change in its public tree** and may want to send it themselves; ask them
first (<https://github.com/edera-dev/linux/pull/7>). That tree also has a fix for the wait in
`xenbus_probe_frontend.c`, which looks every 100 ms whether the devices are there.

**Stock users.** Every start of a PVH qube, by about 50 ms. The Qubes kernel could carry the
line.

### 17. Linux: ACPI without PCI

**Where.** `drivers/acpi/acpica/evhandler.c:26-31,378-405` (6.18.71).

**What happens.** A PVH guest needs ACPI but no PCI. Without `CONFIG_PCI` ACPICA cannot install
its handler for PCI, logs three errors ("AE_BAD_PARAMETER, During Region initialization") and
does not load the DSDT.

**Seen** at every boot of our kernel. Processors and power-off work [measured here, emulated;
`kernel/README.md`].

**Fix.** Not looked for. **Stock users.** None; stock kernels have PCI.

### 18. Linux and Xen: no KASLR when dom0 loads the kernel

**What happens.** The random address of the kernel is chosen by the code that unpacks a
bzImage. When dom0 loads a kernel directly, `libxenguest` unpacks it, and that code never runs.
The options are on and do nothing.

**Seen** on the bench: the address of the last initcall is the one in `System.map`, with the
bzImage and with the ELF; the same bzImage under plain QEMU has a random one [measured here,
emulated; `kernel/README.md`].

**Fix.** None that is small. This is how the start works and surely known to the Xen developers;
it was not looked up. It is a missing protection, not a hole.

**Stock users.** Every PVH qube that uses a kernel of dom0. A boot through `pvgrub2` runs the
code.

## QEMU

QEMU does not treat emulation without KVM as a security border, so both are ordinary bugs. Both
were met with Xen inside QEMU, on a machine without virtualisation.

### 19. QEMU: an injected interrupt can arrive twice

**Where.** `target/i386/tcg/sysemu/svm_helper.c`, `helper_vmrun()`, 8.2.2 and 9.2.4; still
there in master (11.2.50), now `target/i386/tcg/system/svm_helper.c:427-435`.

**What happens.** For an external interrupt that a hypervisor injects with VMRUN, the function
stores the number in `cs->exception_index` and delivers the interrupt itself, but leaves the
number there. If the virtual CPU is asked to leave its loop at the wrong moment, the interrupt
is delivered once more, without a look at the interrupt flag.

**Seen**: a Linux guest under Xen takes the interrupt again in the first instructions of its
own handler and dies with "BUG: ENTRY_TRAMPOLINE stack guard page was hit". The self-test of
the bench with one TCG thread panicked in 6 of 8 runs with 8.2.2 and in 7 of 8 with 9.2.4, in 0
of 16 with the patch. With several threads it is rarer: 3 of 7 long sessions [measured here,
emulated; `test/e2e/README.md`, "Known limits"].

**Fix.** `test/xen-harness/patches/qemu-svm-injected-intr-once.patch`:
`cs->exception_index = -1;` after the delivery.

**Stock users.** Whoever runs a hypervisor inside QEMU without KVM, for example in tests.

### 20. QEMU: reads of CR2 to CR8 are checked as reads of CR0

**Where.** `target/i386/tcg/decode-new.c.inc:2034` (9.2.4); still there in master, 2568. The
branch for the debug registers has the same line (2049, master 2583), where it does no harm.

**What happens.** The number of the control register is added to the number of the intercept
only `if (decode->e.intercept)`. For reads of CR0 that number is 0, so for every other register
the addition is skipped, and the read is checked and reported as one of CR0.

**Seen**: with nested paging Xen answers a guest's read of CR2 from an old copy, and Linux dies
at its first page fault [measured here, emulated; `test/xen-harness/README.md`, "HAP vs
shadow"].

**Fix.** `test/xen-harness/patches/qemu-svm-cr-read-intercept.patch`: ask `has_intercept`, a
flag that the decoder has already, in both places.

**Stock users.** As in entry 19.

## Tor Browser and Firefox

Version: Tor Browser 16.0.4, Firefox ESR 153.9.0. "Upstream" below is the main branch of Firefox
(164.0a1).

### 21. Tor Browser: the limit for small machines is zero

**Where.** `dom/ipc/PreallocatedProcessManager.cpp:174-178`, `RereadPrefs()`;
`modules/libpref/init/StaticPrefList.yaml:3679-3682`.

**What happens.** On a machine with 4096 MiB or less the browser means to keep one spare process
instead of three. `lowmem_mb` is a `uint32_t` with the value 4096; multiplied by 1024 twice it
is 2^32, which is 0 in 32 bits. No machine is that small.

**Seen** with a reported memory of 2000 MiB: with the preference at 4095 one process, at 4096
three [measured here, native container, one run each; `test/native/README.md`].

**Fix.** `uint64_t(...) * 1024 * 1024`. In upstream the test is gone altogether, so only the ESR
and Tor Browser's own branches have it; the newest branch of Tor Browser (160.0a1) still does.

**Stock users.** Two processes more than intended on small machines. Here that was about 13 MiB.

### 22. Tor Browser: a policy file can be seen by web pages

**Where.** `toolkit/components/enterprisepolicies/EnterprisePoliciesParent.sys.mjs:149-152`;
upstream the same, 271-274.

**What happens.** As soon as any enterprise policy is active, Firefox switches Web Serial off by
default. That is intended for companies. In Tor Browser it means that a page can tell a browser
with a `policies.json` from all others: `navigator.serial` and two interfaces are missing.

**Seen** by comparing 587 values that a page can read [measured here, native container;
`guest/rootfs/README.md`, "What a page can observe"].

**Fix.** In a package: add `"DefaultSerialGuardSetting": 3`, the value for "ask", which restores
what the browser does without a file. In Tor Browser: set `dom.webserial.enabled` the same for
everyone, with or without policies.

**Stock users.** None with the plain download. Those of a distribution that ships a policy
file, for example to switch updates off, form a visible group; whether one does was not looked
up. This is about anonymity, not a hole; Tor Browser's own tracker is the place.

### 23. Tor Browser: a failed update of the onion names waits a day

**Where.** `browser/components/onionservices/OnionAliasStore.sys.mjs:464-493`; the newest branch
has the same file.

**What happens.** The browser fetches SecureDrop's list of names at start if its copy is older
than a day. The time of the check is noted before the attempt, and the next attempt is a day
later whether the first one worked or not.

**Seen** on the bench: ten refused connections to securedrop.org in the first moments, then none
until the browser was restarted [measured here, emulated; `test/e2e/README.md`].

**Fix.** After a failure try again after some minutes.

**Stock users.** Few: a browser that starts its own tor waits until tor is connected (295-298),
and every new start asks again. One that uses the tor of the system, as on Whonix, asks at
once.

## tor

### 24. tor: the check of the configuration accepts a listener that cannot be opened

**Where.** tor 0.4.9.11, as a binary. "Restart failed (config error?). Exiting." is still in
`src/app/main/main.c` of the main branch (265).

**What happens.** `tor --verify-config` does not try to open the listeners. A `SocksPort unix:`
path that tor may not create passes the check. The next reload then ends the running tor.
Started as root, tor only warns at its start and works without that socket, until the first
reload ends it.

**Seen** with a real tor [measured here, native container; `torvm/README.md`, "What
qtb-tor-setup changes"].

**Fix.** A sentence in the manual. Better: a reload that keeps the old listeners when a new one
fails.

**Stock users.** Whoever adds such a line on a gateway: Debian reloads tor when it rotates the
logs, and Whonix reloads it right after every start [source reading; `torvm/README.md`].

## 25. Small things

Surprises more than defects. Probably none is worth a report by itself.

- **Firefox**, `widget/gtk/nsGtkKeyUtils.cpp:1814-1838`: which modifiers an event of a modifier
  key reports depends on whether the next X event has arrived yet. About one recorded run in
  ten differed in such a value, also between two stock browsers [measured here, native
  container; `guest/rootfs/README.md`]. A comment in the source knows it. Upstream is the same.
- **Firefox**, `toolkit/modules/ServiceRequest.sys.mjs:91`: `getProxySource()` calls
  `.filter()` on what `getActivePolicies()` returns, which is an object and no array, so with
  an active policy it ends with a TypeError. It is called only to log which proxy failed, and
  Tor Browser does not get there [source reading; `guest/rootfs/README.md`]. Upstream is the
  same.
- **Firefox**, `toolkit/xre/nsAppRunner.cpp:2672`: at a restart, for example after a change of
  the security level, the browser starts a copy of itself and ends with status 0. A supervisor
  that waits for the first process takes that for the end of the session [measured here, native
  container; `test/native/README.md`].
- **PulseAudio** 17.0, `module-null-sink`: without `norewinds=1` it takes sound in blocks of 2
  s (`BLOCK_USEC`), and `AudioContext.resume()` in a browser settles after 1.4 to 2.0 s instead
  of 0.02 to 0.1 s [measured here, native container; `guest/rootfs/README.md`]. The master
  branch has the same default.
- **tor**: a plain `SocksPort` in `torrc` replaces the ones of the package's defaults file; to
  add one, write `+SocksPort`. The manual says so; it is easy to miss [measured here, native
  container; `torvm/README.md`].
- **glibc**: `pthread_cancel()` loads `libgcc_s.so.1` when it is first called and ends the
  program if the file is missing. No tool that follows `DT_NEEDED` finds that. In a small image
  it breaks every program that uses libxenstore [measured here, emulated;
  `guest/agents/README.md`].
- **qrexec**, `libqrexec/open_logger.c:25-32`: every service call starts the program `logger`;
  without one the child ends with status 126 and says nothing [source reading].
- **qrexec-client-vm** needs `--use-stdin-socket` when its standard input and output are the
  same socket. Without it the end of the remote stream is not passed on [source reading;
  `docs/research.md` section 8.4].
- **Qubes X video driver** `dummyqbs`, stock package: linked for immediate binding, with
  undefined symbols of glamor and gbm. A driver built that way does not load unless
  `libglamoregl` is there [measured here, native container, with our own build; the stock file
  was only looked at; `docs/research.md` section 9.2].
- **xkbcomp** 7.7+9 (Debian) writes 136 bytes of padding that it never set, so the same keymap
  gives different files. It stands in the way of reproducible builds [measured here, native
  container; `guest/agents/README.md`].
- **Xorg** 21.1.16 tries to reach the system bus every 10 s for ever if there is none, and logs
  a line each time. No option for it was found [measured here, native container;
  `guest/agents/README.md`].

## Met, but known to its project

- `qubes.WaitForSession` helpers that pile up in dom0 for preloaded disposables (qubes-issues
  #10443); see `docs/research.md` section 4.9.
- QEMU 8.2.2 ignores nested page tables while a guest has paging off. Mended upstream in commit
  b56617bbcb47, which 9.2.4 contains (`test/xen-harness/README.md`).
- The wait for Xen devices at boot, which looks only every 100 ms: mended in Edera's kernel
  tree, not in Linux (entry 16).

## Fetched to check upstream

Single files, read as text, on 2026-12-25 over HTTPS from the public servers of the projects. A
line without a project belongs to the one above it.

| File | SHA-256 |
|---|---|
| torvalds/linux master, `Makefile` (7.4 development) | `0ea0d78e10ecce287c3698565110c1ae34d59cb8d0243d00215cfd05129ebd51` |
| `drivers/xen/gntdev.c` | `dd90710ccd894445627ed8dc6854af19bf62faa8957825b635effd133c1f4183` |
| `mm/mmu_notifier.c` | `871018332d4b85032a2869efc6c9971507c953f64017b4480f84632b8fc71de0` |
| `mm/vma.c` | `381fbffd615f76cc4022031e22157a9c58147bc76e8b96d8a5e6aac332d2db44` |
| `arch/x86/xen/time.c` | `84aa799255968238dfde02a8caede43b0000c90807994bf3793da8c02a53d65c` |
| linux-6.18.y, `arch/x86/xen/time.c` | `e0be607e338da2eb77c6529878ae0f7d84df20af560aee02e4f801fa61b264a9` |
| QEMU master, `VERSION` (11.2.50) | `1d9e01d33cac863d967f93ed689ec378e9077105e40f2a2f4ecab31fc90367ad` |
| `target/i386/tcg/system/svm_helper.c` | `dc3af9dda13c41091a23aaa55cdb11d3f7b3a447b53270688d4ba6584f5c358a` |
| `target/i386/tcg/decode-new.c.inc` | `64ae8b277c2d94d62981756d6513bea3342115dadee62c06301b9b10f6266e88` |
| Firefox main, `browser/config/version.txt` (164.0a1) | `72b4f7b92c174d22732757d2406257521a679da53510b103d14e0965179976c1` |
| `dom/ipc/PreallocatedProcessManager.cpp` | `5246c6b58a6340ca4aa94d2413934ecbaae82c6fa1b76b285f82d9891c37f48e` |
| `modules/libpref/init/StaticPrefList.yaml` | `67148e09b55e2ee7c044db40c527df1b95d184dabb53dd92f724193f30cf7d5d` |
| `EnterprisePoliciesParent.sys.mjs` | `49264bf6de02935660174c8835b36a9453f82bd38853dc84a73425124221cced` |
| `Policies.sys.mjs` | `571593dec738d74b92ece17dceb852af69794814c1cb41fa50a28b4732a3d2e3` |
| `toolkit/modules/ServiceRequest.sys.mjs` | `b6a4dff76d5581ca27229ac6923cf07b5d0fd938f2bb20ddd4b7d38b1e379fdb` |
| `widget/gtk/nsGtkKeyUtils.cpp` | `02162f3a79464c339d0efb8d3ae1140a2b38f37e1805bc47bd19cb7a06ed4e00` |
| Tor Browser, newest branch, `browser/config/version.txt` (160.0a1) | `1f56220a57c581669eae475ff5f8ddd69822ddedb27fd5ff27450b7f6e6b25a3` |
| `dom/ipc/PreallocatedProcessManager.cpp` | `aa53b89bb6b55b3d006fd19810c8cada5f2815b13edff3c7d272bc478d2d5407` |
| `OnionAliasStore.sys.mjs` | `b4329b4d9b36283e434d23f0844cf14109a357326a1e4a8bb0ad41093f96901e` |
| `toolkit/modules/ServiceRequest.sys.mjs` | `b6a4dff76d5581ca27229ac6923cf07b5d0fd938f2bb20ddd4b7d38b1e379fdb` |
| tor main, `src/app/main/main.c` | `f57f6dbf29c9f39b4eddffa9a8d30c79a4ea9ca92ba58b119432efbe9905f808` |
| PulseAudio master, `src/modules/module-null-sink.c` | `60f9acbd5926419b0237b4e274513c5312c8f34b3f3ba62bb32853501749d918` |
| qubes-gui-agent-linux main, `gui-agent/vmside.c` | `0eddcb44b4945d19c374e6d831c22869f207d27cd315726f6e4889860b1fbbec` |
| qubes-gui-daemon main, `gui-daemon/xside.c` | `ed4bf9ddf6c5790dd6419a1b06cc9ee958047c2cfe427a0c2f46caef753e088c` |
| qubes-core-admin main, `qubes/vm/mix/dvmtemplate.py` | `ac7195bab9026d5f11b9fe75b9a8d088334d49d2b11d5ff871587b91c6d1c314` |

Not checked against the newest source: `qubes-core-qrexec` (the server refused the request; the
local copy of main is of 2026-12-23), the other files of the Qubes repositories (local copies of
the dates above), Xorg, xkbcomp, glibc and ACPICA.
