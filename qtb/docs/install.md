# Installing qtb on Qubes OS R4.3

qtb adds one menu entry to dom0: "Tor Browser (disposable)". Behind it are
a template that holds the root image, a disposable template with a pool of
preloaded, paused browsers, a custom guest kernel, and a qrexec policy that
lets those browsers reach the SOCKS port of your Tor qube and nothing else.

**The browser does not update itself, and Qubes does not update it.** Tor
Browser and the NoScript add-on are part of the image; their own updates are
switched off, because every session starts from that same image. After every
Tor Browser release you have to build a new image and install it (section 8).
An old image is a browser with published security holes. `install.sh` shows
the version and date of the browser it installs, and `qtb-launch` shows a
reminder at each launch once the browser is more than 30 days old. It cannot
know whether a new version is out: watch
<https://blog.torproject.org/category/releases/>. If you will not rebuild
about once a month, do not use qtb.

**Nothing described here has been run on a real Qubes system yet.** The
scripts were written from the R4.3 sources and tested against stand-ins
(`dom0/README.md`, `dom0/NOTES.md`, `torvm/README.md`). Do the steps in this
order, read the output of `--dry-run` before the first real run, go through
section 7 after it, and expect to report problems.

Every command carries a mark that says what stands behind it:

| mark | meaning |
|---|---|
| `[mock]` | run here, against the test stand-ins of dom0: programs that imitate the `qvm-*` tools, a fake qubesd, Xvfb as the X server |
| `[native]` | run here as written, in the development container (Ubuntu 24.04; no Qubes, no Xen, no systemd as init, AppArmor not active) |
| `[never run]` | not executed anywhere; written from the sources and the manual pages |

## 1. What you need

* Qubes OS R4.3 (preloaded disposables do not exist before 4.3).
* A qube that runs Tor, `sys-whonix` by default.
* Memory: the full `--memory` value (default 2000 MiB) for every preloaded
  browser, for as long as it waits.
* Disk space:

  | where | how much |
  |---|---|
  | build qube, private storage | about 15 GB |
  | dom0's own file system | 740 MB for the bundle, 17 MB for the kernel |
  | the storage pool of your qubes | 720 MB for the image, and again for each update, because Qubes keeps the previous version of the volume |

  (Sizes of the default image. The lean one, `QTB_LEAN=1`, is 434 MB.)
  `install.sh` checks the storage pool before it imports; nothing checks the
  other two. In dom0: `df -h ~`.
* **A build qube that you use for nothing else.** What it produces runs in
  dom0 and in every browser qube.

## 2. Build the bundle (in the build qube)

The `README.md` at the top of the repository describes the build. What it
needs, with `B` for the build directory `/home/user/qtb-build`; `fetch.sh`,
below, downloads the last five rows:

| what | where |
|---|---|
| Debian or Ubuntu with root rights; a kernel that can mount erofs; network access | it has only been run on Ubuntu 24.04 |
| the build tools | `--check` below names the missing packages |
| the Linux source archive and its signature, `linux-VERSION.tar.xz` and `linux-VERSION.tar.sign`, from kernel.org | `B/dl` |
| the Tor Browser archive and its signature, `tor-browser-linux-x86_64-VERSION.tar.xz` and `.asc` | `B/dl` |
| the Tor Browser signing key, as `pubring.kbx` | `B/dl/gnupg` |
| git clones of `qubes-core-vchan-xen`, `qubes-core-qubesdb` and `qubes-core-qrexec` | `B/refs/guest-r43` |
| git clones of `qubes-gui-agent-linux` and `qubes-gui-common` | `B/refs` |

Each clone must have the commit checked out that `guest/agents/sources.txt`
names. `--check` lists every file and clone that is missing, with the exact
name or the commit, and the build verifies the signatures of all of them
before it uses them. How you get them there is therefore up to you.

A new qube has 2 GB of private storage. Enlarge it first, in dom0
(`[never run]`):

    qvm-volume resize build-qube:private 25GiB

Packages that you install in an AppVM are gone after its shutdown; a
StandaloneVM keeps them.

In the build qube, in the directory of the repository, download the sources,
as `user` and not as root (`[native]`, with other paths):

    export QTB_BUILD=/home/user/qtb-build
    ./fetch.sh

It takes the versions, hashes, key fingerprints and commits from the files
that the build obeys, checks everything it downloads, and prints it with its
SHA-256 (about 310 MB). If it ends with "NOT complete", the lines above say
what failed; run it again, and it goes on where it stopped. It needs `curl`,
`git`, `gpg`, `gpgv` and `xz`, and names the packages that are missing. A
proxy is taken from `https_proxy`.

"WARNING: Tor Browser ... is not at https://dist.torproject.org" means that
the version named in this repository has been replaced by a newer one and its
files have moved to `archive.torproject.org`. `fetch.sh` gets them from there,
and the build works, but the result is an outdated browser. Set the current
version first (section 8, Update).

Then ask what else is missing, and build (`[native]`, as root and with other
paths):

    sudo QTB_BUILD=/home/user/qtb-build ./build.sh --check
    sudo QTB_BUILD=/home/user/qtb-build ./build.sh

The build itself also uses the network, for Debian packages and for
SecureDrop's list of onion names. Behind a proxy, name it for the build too,
because `sudo` drops the variable:

    sudo QTB_BUILD=/home/user/qtb-build https_proxy=$https_proxy ./build.sh

If a step fails, `./build.sh --from STEP` goes on from there.

**Always give `QTB_BUILD`.** Without it everything goes below the home
directory of root (`/root/.cache/qtb-build`), because `sudo` sets `HOME`.
There an AppVM loses it at shutdown, and the commands of section 3, which run
as `user`, cannot read it. The kernel is built next to the directory you
name, in `/home/user/kernel`.

The last step writes the bundle, eleven files and the list of their
checksums, to `/home/user/qtb-build/dist`. It prints the commands of the next
section, filled in for this build. Leave that terminal open. To see them
again, write the bundle again:

    sudo QTB_BUILD=/home/user/qtb-build dom0/mkdist.sh

## 3. Copy the bundle into dom0 and verify it

If dom0 has a `~/qtb-dist` from an earlier installation, move it out of the
way first. It is the way back if the new one does not work:

    rm -rf ~/qtb-dist.old; mv ~/qtb-dist ~/qtb-dist.old

You cannot paste into dom0, so these lines have to be typed. Use the ones
that the build printed; they look like this (`[mock]`):

    B=build-qube S='/home/user/qtb-build/dist'
    mkdir ~/qtb-dist && cd ~/qtb-dist
    qvm-run --pass-io --no-gui $B "cat '$S/SHA256SUMS'" > SHA256SUMS
    sha256sum SHA256SUMS

**Compare the result with the value in the terminal of the build qube.** Go
on only if they are equal. That list then says which files to fetch:

    while read -r sum f; do
        [[ $f = /* || $f = *..* ]] && break
        mkdir -p "$(dirname "$f")"
        qvm-run --pass-io --no-gui $B "cat '$S/$f'" > "$f" < /dev/null || break
    done < SHA256SUMS
    sha256sum --check SHA256SUMS

Every line of the last command must end in `OK`. The files are plain files,
so dom0 has no archive from another qube to unpack. The line with `break`
stops at a name that would lead out of the directory. `install.sh` repeats
the check and refuses a file that is missing from the list. The bundle has no
documents: where a message names `docs/install.md` or `DESIGN.md`, read them
in the build qube.

**What this protects against, and what not.** The check proves that dom0 has
what the build qube produced. It does not prove that the build qube was
honest. From this bundle, four programs run in dom0 with your rights:
`install.sh`, `uninstall.sh`, `qtb-launch` and `qtb-bench` (about 2700 lines
in `dom0/`; the first two also use `sudo`). dom0 also parses the kernel file
each time it starts a browser qube. Reading the four programs in the
repository, before you build, is reasonable.

## 4. Prepare the Tor qube

For the network modes `mux` (default) and `qrexec` the Tor qube needs a
SOCKS listener of its own and two qrexec services that lead to it
(DESIGN.md section 7). The `torvm/` directory of the repository installs
them. Mode `tcp` needs nothing here; if you want that mode, read "Mode tcp"
in section 5 first, then skip this section.

### What the installer changes in the Tor qube

It adds files of its own, and it changes two files that belong to other
packages, because tor offers no other way:

* one rule in the local additions of tor's AppArmor profile
  (`/etc/apparmor.d/local/system_tor`, on Whonix the file that link leads
  to), so that tor may create `/run/tor/qtb-socks.sock`;
* the listener: a file in `/etc/torrc.d/` on Whonix, elsewhere a file in
  `/etc/tor/` and a marked `%include` block at the end of `/etc/tor/torrc`.
  The listeners tor has already stay as they are.

tor exits when it is told to open a listener it may not create. The order
of the steps and a check before every start of tor are there so that tor
finds both changes or neither; `torvm/README.md` has the details, what was
tested how, and what the Tor qube can know about your browsers.

### Try it in a throwaway clone first

Nothing in `torvm/` has run under systemd, under an AppArmor that enforces,
or in Whonix. A Tor qube that does not come up takes every qube behind it
off the network. So the first run belongs in a copy. In dom0
(`[never run]`):

    qvm-clone sys-whonix qtb-tor-test
    qvm-prefs qtb-tor-test netvm ''          # it must never reach the network
    qvm-prefs qtb-tor-test autostart False   # sys-whonix starts at boot; not its copy
    qvm-start qtb-tor-test

The copy has the original's tor state (its guards, its keys); without a
network qube it cannot use them next to the original. tor opens its
listeners without a network, which is all that is tested here.

In the build qube, in the directory of the repository (`[never run]`):

    qvm-copy torvm            # choose qtb-tor-test in the dom0 dialog

Then run the installer **from dom0, as root of the Tor qube**. In Whonix 18
`sudo` in a terminal of the qube is refused ("permission denied: sudo"): the
system leaves it to a separate account. dom0 needs no `sudo` to run something
as root in a qube. In dom0 (`[never run]`; the script itself, with
`--root DIR` instead of the live system, is `[native]`):

    T=qtb-tor-test
    I=/home/user/QubesIncoming/build-qube/torvm
    qvm-run -u root --pass-io $T "sh $I/install.sh"
    qvm-run -u root --pass-io $T "sh $I/install.sh --check"

`build-qube` in the second line is the name of your build qube. Write the
path out; for root, `~` is another directory. If you prefer a root terminal
in the qube: `qvm-run -u root $T qubes-run-terminal` opens the one the qube
has.

Then the part that matters, a restart of the whole qube and a second look
(`[never run]`):

    qvm-shutdown --wait $T && qvm-start $T
    qvm-run -u root --pass-io $T "sh $I/install.sh --check"
    qvm-run -u root --pass-io $T 'ls -l /run/tor/qtb-socks.sock'
    qvm-run -u root --pass-io $T 'systemctl is-active tor@default'
    qvm-run -u root --pass-io $T 'journalctl -b -u qtb-tor-setup-boot -u qtb-tor-setup'
    qvm-run -u root --pass-io $T 'journalctl -b | grep -E "qtb|apparmor=.DENIED"'

Expected: `--check` finds nothing wrong; a socket `srw-rw-rw-` owned by
tor's user; `active`; journal lines of the unit that ran before tor (named
`qtb-tor-setup-boot` in an AppVM, `qtb-tor-setup` in a template) ending in
"listener enabled"; and no AppArmor denial that names `qtb-socks.sock`. If
tor is not active, the journal lines of `tor@default` and of that unit are
the finding. Then this, and a restart, must bring tor back:

    qvm-run -u root --pass-io $T "sh $I/uninstall.sh"

Whether it does is worth reporting too. `docs/measure-on-qubes.md`,
section 8, lists what to write down during the trial. Remove the copy
afterwards (`[never run]`):

    qvm-shutdown --wait qtb-tor-test; qvm-remove qtb-tor-test

### The real Tor qube

When the copy behaved, repeat `qvm-copy`, `install.sh` and
`install.sh --check` for the qube that will serve the browsers:

* **sys-whonix (an AppVM): run it in sys-whonix itself** (`T=sys-whonix`).
  The script asks qubesdb what kind of qube it is in and uses mode `appvm`:
  files under `/usr/local`, which persists, and a hook in
  `/rw/config/rc.local-early.d/` that makes the two changes at every boot
  and once more right before tor starts. The template is not changed.
* **A template (Debian, Fedora, whonix-gateway) or a StandaloneVM: run it
  there.** Mode `system`: files under `/usr/lib/qtb` and `/etc`, and the
  unit `qtb-tor-setup.service`, which tor's own units start before each
  start of tor. Every qube based on that template then has the listener and
  the services; which qube may call them is decided in dom0 alone.

`--mode system` or `--mode appvm` overrides the detection. `uninstall.sh`
removes the files of both modes. Where `sudo` works, `sudo ./install.sh` in
a terminal of the qube does the same.

## 5. Install

Look first, then do it. In dom0, as your normal user (`[mock]`):

    cd ~/qtb-dist
    bash dom0/install.sh --dry-run .
    bash dom0/install.sh .

It asks for `sudo` only to write the kernel directory, the policy file and
three files below `/usr/local`. Read the end of the output: it names the
browser version, and it lists lines in your own policy files that would
decide for the browser qubes before qtb's file does.

| option | default | meaning |
|---|---|---|
| `--torvm NAME` | `sys-whonix` | the Tor qube |
| `--net mux\|qrexec\|tcp` | `mux` | transport to tor (DESIGN.md section 7); for `tcp` see below |
| `--socks-port N` | `9150` | with `--net tcp` only: the SOCKS port of the Tor qube |
| `--no-autostart` | off | never start the Tor qube for a browser; see below |
| `--memory MIB` | `2000` | fixed memory of each browser qube; less than 700 is refused, less than 800 gives a warning (measured limits, DESIGN.md section 2) |
| `--preload N` | `1` | browsers kept ready; `0` turns preloading off |
| `--screen WxH` | primary monitor from `xrandr` | size the browser window is created for |
| `--label LABEL` | `purple` | colour of the window frames |
| `--ready-timeout SECONDS` | the image's own, `45` | how long a browser qube waits for its window before it reports ready anyway (1 to 86400); see Troubleshooting, point 3 |
| `--debug` | off | verbose guest, see Troubleshooting |
| `--dry-run` | | print the commands, change nothing |

Options are not remembered between runs. An option left out means its
default, so give the full set each time. Running it again with the same
options changes nothing and says so. With different options it changes
exactly those settings; it empties the pool of preloaded browsers first and
refills it afterwards, because a browser that is already waiting would keep
the old settings.

What it creates:

* qubes `qtb-template` (TemplateVM; root volume = the image) and `qtb-dvm`
  (disposable template, tag `qtb`), both marked with feature `qtb-managed`;
* `/var/lib/qubes/vm-kernels/qtb-<version>/`;
* `/etc/qubes/policy.d/30-qtb.policy`;
* `/usr/local/bin/qtb-launch`, `/usr/local/bin/qtb-bench`,
  `/usr/local/share/applications/qtb-tor-browser.desktop`.

Do not make `qtb-dvm` the default disposable template of your system: other
qubes would then open their links and files in a Tor Browser qube, which
cannot do that. `install.sh` warns about it, and refuses when dom0 also has
a global preload pool, whose size would replace the one you give here.

Only one `install.sh` or `uninstall.sh` works at a time; a second one stops
at once. A `--dry-run` neither waits nor blocks.

### The template cannot be started

`qtb-template` only holds the root image. Booted, that image would start a
browser inside the template. The installer therefore sets two features on
it (source reading of release4.3; `[mock]`):

* `prohibit-start`, with the reason as its value. qubesd then refuses every
  start of the template. `qtb-dvm` and the disposables are not affected.
* `skip-update=1`: Qubes Update and `qubes-vm-update` leave the template
  out, also when `--targets` names it. With `--force-update` they would try
  to start it, and the first feature refuses that.

This is why Qubes Update never brings you a new Tor Browser. `install.sh`
does: it imports the new image into the halted template.

### What the policy allows

`/etc/qubes/policy.d/30-qtb.policy` has nine lines (DESIGN.md section 7).
For a qube with tag `qtb`, that is `qtb-dvm` and every browser:

| call from a browser qube | with the system's policy alone | with qtb's file |
|---|---|---|
| `qtb.SocksMux`, `qtb.Socks` without argument, no target named | no rule: refused | allowed, sent to the Tor qube |
| the same with an argument (`qtb.Socks+9150`) or to a named qube | no rule: refused | refused, with a notification |
| text you copied in the browser and paste in another qube (`qubes.ClipboardPaste`) | allowed by your Ctrl+Shift+V | the same |
| `qubes.OpenURL`, `qubes.VMShell`, `qubes.StartApp`, `qubes.VMExec` to a new disposable (`@dispvm`) | allowed: a disposable's default disposable template is its own, so a browser could start more browsers | refused, silently |
| `qubes.GetDate` | allowed, answered by dom0 | refused, silently |
| `qubes.FeaturesRequest`, `qubes.Notifications`, `qubes.SyncAppMenus` to dom0 | allowed | refused, silently |
| `qubes.Filecopy`, `qubes.OpenURL`, `qubes.StartApp` to a named qube | a question in dom0 | refused, silently |
| `qubes.VMShell`, `qubes.ConnectTCP` to a named qube | refused, with a notification | refused, silently |
| a service nobody has a rule for | refused | refused, silently |

The table is what the policy parser of qubes-core-qrexec 4.3.15 decides with
the policy files of qubes-core-admin 4.3.55 and qubes-gui-daemon 4.3.21 next
to qtb's (`dom0/tests/test_policy.py`, `[native]`); no qrexec daemon was
asked. Calls of other qubes, calls into a browser qube, and what dom0 itself
starts in one are not changed by the file. "Silently" means no notification
in dom0: the stock image calls nothing but the two services, so a refusal of
anything else would be the browser qube misbehaving, and it could raise such
notifications at will. A question about `qubes.ClipboardPaste` in a dom0
dialog is one of those: pasting with Ctrl+Shift+V never asks. Deny it.

**The first matching line wins, and the files are read in the order of their
names.** A broad rule of yours (`@anyvm`, `*`, `@type:DispVM`) in a file that
sorts before `30-qtb.policy` therefore applies to the browsers too. The last
lines of `install.sh` show such rules; check that you mean them. The same
mechanism is the way to allow a browser qube something on purpose: put a
line into a file like `/etc/qubes/policy.d/20-local-qtb.policy`. The
installer never touches such a file. A clipboard rule that you make in
Qubes Global Config does not apply to text copied in a browser qube, because
that file sorts later.

### Who starts the Tor qube

In the default mode a browser qube opens its one qrexec call to the Tor qube
while it boots, long before anyone clicks. An `allow` rule starts its target
if it is not running. Two ways to live with that, both with a price:

* **Default.** Filling the pool starts the Tor qube, and with it the qubes
  it gets its network from: when dom0 boots, before you log in; after each
  launch; and also seconds after you shut the Tor qube down while a browser
  is open or being preloaded. The Tor qube is in effect always running.
* **`--no-autostart`.** A call is allowed only while the Tor qube is
  running, and refused without a notification otherwise. Nothing of qtb
  starts the Tor qube any more. A browser launched while it is down shows
  its proxy-error page; start the Tor qube yourself, and the browser finds
  it within 5 s.

If nothing at all may start before you log in, use `--preload 0` (every
launch is then a slow one). Booting dom0 once with the kernel option
`qubes.skip_autostart` skips the preloading for that boot.

In mode `qrexec` the first call happens at the browser's first connection,
so the default starts the Tor qube at a click, not at pool filling.

### Mode tcp

With `--net tcp` the Tor qube becomes the network qube of every browser
qube, and Qubes starts it with every browser, preloaded ones included;
`--no-autostart` changes nothing there. **This mode is only as tight as the
Tor qube's own firewall.** A qube with the stock Qubes network setup forwards
what its clients send. Whonix-Gateway does not; a Tor qube you made yourself
might, and an attacker who takes over a browser qube could then reach the
network without tor. In the modes `mux` and `qrexec` a browser qube has no
network interface at all.

## 6. First launch

The first preloaded browser starts as soon as the installer finishes and
needs a few seconds. Check (`[mock]`):

    qtb-bench status

When it prints `ready for a hit: yes`, start the browser from the
application menu ("Tor Browser (disposable)"), or run `qtb-launch`
(`[mock]`). If the entry does not show up in your menu, add a launcher for
`/usr/local/bin/qtb-launch` to the panel, or bind it to a key
(Settings, Keyboard, Application Shortcuts).

If it keeps printing `no`, see Troubleshooting, point 2: qubesd does not
refill an empty pool by itself.

Closing the browser window ends the qube, and **everything in it is gone**.
A new one is preloaded a few seconds after each launch. A click while none is
ready still works: a notification says so, and the browser appears after a
full start of a new qube. After the host was suspended the pool starts again
from empty, so the first click after a resume may be a slow one.

The browser takes over the keyboard layout that dom0 has at the moment of
the launch. A switch while a browser is open is not followed.

### What works and what does not

| | |
|---|---|
| Qubes clipboard | works both ways: Ctrl+C, then Ctrl+Shift+C in the one qube; Ctrl+Shift+V, then Ctrl+V in the other |
| Downloads | can be saved, but neither opened nor copied to another qube, and **they vanish with the qube**. Clicking a finished download or its folder does nothing, without a message. They live in memory: with the default 2000 MiB a file can have about 290 MiB until you have answered the save dialog, and all saved files together about 680 MiB |
| Uploads | only of files saved in the same session: there is no way to copy a file into a browser qube |
| Security level | can be changed; the browser restarts in the same qube, with its tabs closed. It lasts until the qube ends; the next browser starts at Standard again |
| Settings, bookmarks, passwords, extra add-ons | last until the qube ends |
| New Identity, New Tor circuit for this site | work, in the same qube: the browser gives tor new random SOCKS credentials, and tor uses other circuits for them. It has no control port, so it cannot ask tor for more than that, and it cannot show which relays a page goes through |
| Sound | none. Pages find a sound device that plays into nothing, so videos run, silently |
| Printing | only to a PDF file, which is a download like any other |
| Camera, microphone | none |

This list describes the image as built from this repository. Clipboard,
downloads, New Identity, silent playback and the restart after a change of
the security level were tried on the emulated bench or natively, never on a
real Qubes system. The print dialog was opened, but no file was saved from
it. "New Tor circuit" was only read in the browser's source.

## 7. What to check on the first real run

Five minutes, in this order. Every command here is `[never run]` unless
marked; `dispNNNN` is the name `qtb-launch --time` prints.

1. **The settings arrived.**

       qvm-features qtb-template prohibit-start
       qvm-features qtb-template skip-update
       qvm-features qtb-dvm qtb-image-date
       qvm-tags qtb-dvm
       ls /etc/qubes/policy.d
       cat /etc/qubes/policy.d/30-qtb.policy
       qvm-start qtb-template        # must fail, with the rationale

2. **The pool fills.** `qtb-bench status` (`[mock]`) reaches `ready for a
   hit: yes`. If the Tor qube was halted, it is running now (unless you
   installed with `--no-autostart`).

3. **A launch, and whether it was a pool hit.**

       qtb-launch --time             # [mock]

   prints one line per step; `pool result=hit` means a waiting browser was
   handed out, `miss` that a new qube had to be created and booted. Without
   `--time` the same can be read afterwards:

   * `journalctl -u qubesd -e` has "Using preloaded" for a hit;
   * the launcher shows a notification ("No preloaded browser was ready.
     Starting a new disposable, this takes a few seconds.") when qubesd
     has not answered after 0.7 s, which a miss always exceeds and a hit
     should not;
   * in the guest's console log (next point) a hit shows `session ready`
     long before `init activated` (the browser was ready, then waited
     paused), a miss shows them in one go, seconds apart at most.

4. **The console log has the whole sequence.** Keep this file; it is the
   first thing anyone will ask for.

       grep 'qtb [0-9]' /var/log/xen/console/guest-dispNNNN.log

   Expected, in this order: `init start`, `init qrexec-agent-started`,
   `init qubesdb-synced`, `init gui-agent-started`, `session x-ready`,
   `session browser-exec`, `session window-mapped`, `session ready`, and
   after the launch `init activated`. From the network side: `socks
   mux-start` and `socks mux-up` while the qube is preloaded (mode `mux`),
   and `socks gate-open refused_before=N` at the launch: N connection
   attempts of the browser were turned away before a human asked for it,
   which is the gate doing its work. After the window is closed: `init
   poweroff reason=session-exit`. Lines with `warn`, `fatal` or
   `spawn-failed`, and a `mux-down` that keeps coming back, are findings.

   Look at `session ready` more closely:

       grep 'session ready' /var/log/xen/console/guest-dispNNNN.log

   `quiesced=1` means that the browser had become quiet before the qube was
   paused, as intended. `quiesced=0` means that a limit of 20 s ended the
   wait instead. The browser works then too, but every preload takes 20 s
   longer than it should. Report the line with your CPU model; on the
   emulated bench it was always 0, natively 1, and nobody knows yet what a
   real qube does.

5. **The window has content, and the GUI daemon mapped it.**

       grep -c 'xcb_shm_attach_fd failed' /var/log/qubes/guid.dispNNNN.log

   This must print `0`. The message means that dom0's X server failed to
   map the guest's window memory; the window is then on screen, with its
   frame and title, and stays blank (white) until it is resized or mapped
   again. The mechanism was found on the emulated bench: the first such
   mapping of an X server process can be interrupted by the server's own
   timer signal (`test/e2e/README.md`, "The first window of an X server").
   On a real dom0 that makes the first window any qube shows after login
   the exposed one. How often real hardware fails there was never measured,
   which is what this line is for. A blank window with a count of 0 is a
   different problem: look at the whole file.

6. **The browser reaches tor.** `https://check.torproject.org/` loads. If
   not: Troubleshooting, point 7.

7. **The clipboard works both ways** (section 6). "Pasting from dispNNNN to
   ... is denied by policies" means that a policy file which sorts before
   `30-qtb.policy` forbids it.

8. **Closing works.** Close the window: `qvm-ls --class DispVM` no longer
   lists the qube after a few seconds, and a new one is preloaded.

`docs/measure-on-qubes.md` continues from here with numbers.

## 8. Update, way back, removal

### Update

Do this after every Tor Browser release:

1. Set the version of the new Tor Browser and its date (`QTB_TB_VERSION` and
   `QTB_EPOCH` in `guest/rootfs/lib/common.sh`), run `./fetch.sh`, which gets the archive,
   its signature and the current signing key, and build again (section 2). The
   build stops when a part of the browser that qtb relies on has changed; then
   qtb needs an update first. The checks that belong to a new version are in
   `guest/rootfs/README.md`, "Moving to a new Tor Browser release".

   The Debian packages (Xorg, Mesa, FFmpeg, GTK) are renewed by every build.
   **The kernel and the Qubes agents are not:** they stay at the versions
   pinned in this repository. For a new kernel change the archive's name and
   its SHA-256 in `kernel/build.sh`; for the agents see
   `guest/agents/README.md`, "Building other commits". Watch kernel.org and the
   Qubes security bulletins for both.
2. Move the bundle you have to `~/qtb-dist.old` and copy the new one
   (section 3).
3. Close all Tor Browser windows and run `install.sh` with the options you
   used before (`[mock]`):

       cd ~/qtb-dist && bash dom0/install.sh YOUR OPTIONS .

The image and the kernel are replaced only when no Tor Browser disposable is
open; otherwise the installer stops before changing anything and names the
open ones. A kernel directory of an earlier version is removed, unless another
qube uses it. The age that the reminder goes by is the build date of the browser
in the image, not the day you packed or installed it.

A new version of `torvm/` is installed in the Tor qube as in section 4.

### The way back

If the new image does not work, close all Tor Browser windows and install
the previous bundle again, with your options (`[mock]`):

    cd ~/qtb-dist.old && bash dom0/install.sh YOUR OPTIONS .

Do not use `qvm-volume revert` on `qtb-template`: it would bring back the old
image without its kernel, and `install.sh` would still take it for the new
one. When the new image has proved itself, delete `~/qtb-dist.old`; it is
only 740 MB of files.

### Removal

In dom0 (`[mock]`):

    bash ~/qtb-dist/dom0/uninstall.sh --dry-run
    bash ~/qtb-dist/dom0/uninstall.sh

It removes the two qubes, the kernel directories it installed, the policy
file, the two programs and the menu entry. It refuses, before it changes
anything,

* while a browser is open, or `qtb-dvm` or `qtb-template` itself is running
  (`--force` kills all of these);
* when `qtb-dvm` is the default disposable template (`default_dispvm`) or the
  `management_dispvm` of the system or of another qube, or when another qube
  or the system's `default_kernel` uses the `qtb-` kernel; it says which
  command changes that;
* when another qube is based on `qtb-template`, such as a copy you made of
  `qtb-dvm`; remove that qube first;
* when qubesd does not answer.

Objects that have a qtb name but were not created by the installer are
reported and left alone.

What it leaves behind:

* `~/qtb-dist` and `~/qtb-dist.old`: delete them yourself;
* logs named after the disposables, `/var/log/xen/console/guest-disp*.log`
  and `/var/log/qubes/guid.disp*.log`, and the lines in dom0's journal;
* everything in the Tor qube. Remove that with `torvm/uninstall.sh` there,
  the way you installed it:

      qvm-run -u root --pass-io sys-whonix \
          'sh /home/user/QubesIncoming/build-qube/torvm/uninstall.sh'

### Halted disposables

A disposable of `qtb-dvm` that `qvm-ls` shows as `Halted` has no window to
close: it is left over from a launch that was interrupted before the qube
was started. It blocks an update and a removal; remove it with
`qvm-remove dispNNNN` (`uninstall.sh --force` does that itself).

### After an interrupted run

An `install.sh` that ends early (Ctrl-C, a closed terminal, a failing
command) puts the pool size back, tells qubesd to discard a half-written
image, and can simply be run again. Interrupted while the image is imported,
it needs up to about 15 s to end, says so, and ignores further Ctrl-C until
then. The next run imports the image again in any case, whichever bundle it
is given. The lock is released when the process ends, however it ends.

What it cannot do is clean up after a death it does not see (`kill -9`, a
dom0 crash, power loss). Three states can then be left; all were produced
and repaired in the tests (`[mock]`), none on a real system:

* **The pool stays at 0.** Every click is a slow one, and

      qvm-features qtb-dvm preload-dispvm-max

  prints `0` although you installed with a pool. Run `install.sh` again with
  your options; it sets the pool size as its last step.

* **An unfinished import.** `install.sh` stops with "Import operation in
  progress". On an LVM pool, which is what the Qubes installer sets up unless
  you choose otherwise, and on ZFS, the half-written volume stays, also over
  a reboot, and blocks every further import. Make sure that no other
  `install.sh` or `qvm-volume import` is running. Then tell qubesd that the
  import has failed:

      printf 'fail\ninterrupted' | qubesd-query -c /var/run/qubesd.internal.sock \
          dom0 internal.vm.volume.ImportEnd qtb-template root

  The answer must contain "Data import failed: interrupted"; that is the
  success of this command. The previous image is not touched. Run
  `install.sh` again. If the command does not help, remove the two qubes and
  install again; that deletes the leftover too:

      qvm-remove --force qtb-dvm qtb-template

* **A qube without the marker.** Creating a qube and marking it are two
  requests. If the run died between them, the next one refuses with "a
  qube named qtb-template exists and was not created by qtb (it has no
  feature qtb-managed ...)", and `uninstall.sh` leaves that qube alone for
  the same reason. If you know the qube is the leftover (you have no other
  `qtb-template` or `qtb-dvm`, and `qvm-ls` shows it with the label you
  installed with), either remove it:

      qvm-remove --force qtb-template

  or adopt it:

      qvm-features qtb-template qtb-managed 1

  and run `install.sh` again; it completes every setting. The same two
  commands apply to `qtb-dvm`.

## 9. Troubleshooting

Where to look, in the order that usually pays off. The commands are
`[never run]` except `qtb-launch` and `qtb-bench` (`[mock]`).

1. **What the launcher did.** `qtb-launch --time` prints each step with a
   timestamp, and whether the pool had a browser ready (`pool result=hit`)
   or not (`miss`). Its exit status: 0 started; 1 qubesd reported an error
   (its message is shown as qubesd sent it); 2 usage; 3 qubesd not
   reachable (not in dom0, qubesd down, or user not in group `qubes`);
   4 no answer, or an answer that is not the name of a disposable.
2. **The pool.** `qtb-bench status`, or by hand:

       qvm-features qtb-dvm preload-dispvm-max
       qvm-features qtb-dvm preload-dispvm      # names of waiting browsers
       qvm-ls --class DispVM

   qubesd fills the pool when dom0 boots, after each launch and when the
   size changes. If that failed once, for example because memory was short,
   it does not try again before the next launch. Make it try
   (`install.sh` does the same when it finds the pool empty):

       qvm-features qtb-dvm preload-dispvm-max 0
       qvm-features qtb-dvm preload-dispvm-max 1

   If the pool stays empty: not enough free memory (Qubes keeps
   `qvm-features dom0 preload-dispvm-threshold` MiB free), or the browser
   never reported ready, see 4. A size of 0 that you did not choose: "After
   an interrupted run" above.
3. **qubesd.** `journalctl -u qubesd -e` shows "Preloading completed",
   "Using preloaded" and start failures such as "Cannot connect to qrexec
   agent" (the guest did not come up within `qrexec_timeout`, 60 s).
   On a machine so slow that the browser's window needs more than 45 s, a
   preloaded browser is paused before its window exists. `--ready-timeout`
   raises that limit in the guest; qubesd's own limit applies as well, so a
   value above 60 only helps together with a larger `qrexec_timeout` on
   `qtb-dvm` (`qvm-prefs qtb-dvm qrexec_timeout 120`), which the installer
   does not set.
4. **The guest console.** Every qube's console is stored in dom0:

       less /var/log/xen/console/guest-dispNNNN.log

   The guest writes one line per start-up step,
   `qtb <seconds> <component> <event>`; section 7, point 4 lists them. The
   last line present tells you how far it got. No `qtb` line at all means
   the kernel did not reach the init program: read the kernel messages
   above. The file survives the disposable.
5. **More detail.** Reinstall with `--debug` added to your options:

       bash dom0/install.sh --debug .

   The guest then writes more log lines to the same console. The pool is
   refilled with debug guests; launch, read the console log, and run the
   installer again without `--debug` to switch it off.
6. **The window.** `/var/log/qubes/guid.dispNNNN.log` is the log of the
   GUI daemon for that qube. A browser that runs (console log shows
   `session ready` and `init activated`) without a window on screen, or
   with a blank one, points here; section 7, point 5.
7. **No network in the browser.** A refused call to the Tor qube shows a
   dom0 notification, except with `--no-autostart` while the Tor qube is
   down. Check that `/etc/qubes/policy.d/30-qtb.policy` names your Tor qube,
   that the disposable has the tag (`qvm-tags dispNNNN`, expect `qtb`), and
   that the services exist in the Tor qube (`install.sh --check` there, as
   in section 4). In the default mode `mux` a browser qube opens its one
   call while it is being preloaded and keeps it open, idle, until it is
   launched: a refused call is reported when the pool is filled, not at the
   click. In the guest's console log the lines `socks mux-down why=...` and
   `socks mux-retry` tell the same story from the other side.

   The program on the other side, qtb-muxd in the Tor qube, writes nothing
   about sessions that work. Look for lines about one that did not:

       qvm-run -u root --pass-io sys-whonix 'journalctl -b | grep qtb-muxd'

   "cannot connect to tor at ..." means that tor's listener is missing
   (`install.sh --check`); "refused: ... already has 2 sessions" and "no
   greeting within 10 s" are qtb-muxd turning a caller away. To make it log
   the start and end of every session until the Tor qube is restarted:

       qvm-run -u root sys-whonix 'touch /run/qtb-muxd.verbose'

8. **The Tor qube does not start tor after a package upgrade.** Before
   each start of tor, `qtb-tor-setup enable` runs and restores what an
   upgrade may have taken away. `journalctl -b -u qtb-tor-setup` (mode
   `system`) or `journalctl -b -u qtb-tor-setup-boot` (mode `appvm`) says
   what it did; run it as in point 7. To take qtb out of the Tor qube, run
   `torvm/uninstall.sh` there (section 8, Removal): it removes the unit or
   the boot hook together with the two changes, after which tor must start
   as it did before qtb. `qtb-tor-setup disable` alone is not enough: the
   step that runs before tor would enable the listener again at the next
   start (mode `system`) or the next boot (mode `appvm`).
9. **A notification says the browser is old.** It is. Section 8, Update.
