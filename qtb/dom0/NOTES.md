# dom0 notes: what the Qubes R4.3 sources say

Everything the dom0 component relies on, with the place in the sources where
it was read. No Qubes system was available: each statement is either
**verified in source** (file:line given) or marked **ASSUMPTION**.

Sources (release4.3 branches, under `$QTB_REFS/guest-r43/` unless noted):

| short name | repository | version file |
|---|---|---|
| core | qubes-core-admin | 4.3.55 |
| client | qubes-core-admin-client | 4.3.36 |
| qrexec | qubes-core-qrexec | 4.3.15 |
| guid | qubes-gui-daemon | 4.3.21 |
| menus | `$QTB_REFS/verify-docs-extra/qubes-desktop-linux-common` | 4.3.1 |
| updater | qubes-core-admin-linux, commit 261db2ec539d01749966ecec7ef3466cb7eaad79 (cloned to `$QTB_BUILD/dom0/refs-extra/`, read only) | 4.3.26 |
| manager | qubes-desktop-linux-manager, commit abed786495fbef3cb4471bd33cb496847d35233f (same place) | 4.3.26 |

Line numbers refer to those checkouts. The checkouts of core and qrexec
that the policy tests load are at commits
d092db8bd99f77b08eefa6e63e39b3313c26db34 and
205db68abd6d89dff1bc03bce8ce0c88749b7248.

## 1. Creating the template and putting a raw image on its root volume

* `qvm-create --class TemplateVM --label L NAME` creates a template with an
  empty root volume: client `qubesadmin/tools/qvm_create.py:42` (`--class`),
  `:69` (`--template`), `:73` (`--label`, mandatory). `--root-copy-from FILE`
  would import during creation (`qvm_create.py:190-201`, uses
  `import_data_with_size`); install.sh does not use it, so that first
  installation and update share one import path.
* `qvm-volume import VM:VOLUME PATH [--size N] [--no-resize]`: client
  `qubesadmin/tools/qvm_volume.py:142-166` and `:335-344`. Without options
  the size sent is the file's `st_size` and the call is
  `admin.vm.volume.ImportWithSize`. The volume is therefore **resized to
  exactly the image size** (down as well as up: a new volume is created, see
  below), and the guest sees `/dev/xvda` of that size.
* Server side: `core/qubes-rpc/admin.vm.volume.Import` (also installed as
  `...ImportWithSize`) asks qubesd for a path (`internal.vm.volume.ImportBegin`,
  `core/qubes/api/internal.py:189-274`: the qube must be halted, else
  `QubesVMNotHaltedError`), then runs `sudo dd ... conv=sparse,notrunc,nocreat,
  fdatasync` into it (script line 72) and reports the byte count
  (`ImportEnd`); a short or long stream fails the import and the old volume
  stays. The client runs that script under `sudo` when it is not root
  itself (client `qubesadmin/app.py:859-860`, the payload-stream branch of
  `qubesd_call`), and the script calls `sudo dd` again; so `qvm-volume
  import` works for the normal dom0 user as long as that user has
  passwordless sudo.
* LVM pool: `core/qubes/storage/lvm.py:644-662` creates a fresh import volume
  of the requested size, `:665-681` commits it in place of the old one.
  A disposable's root is a snapshot of the template's current volume
  (`core/qubes/vm/dispvm.py:287-316`: root and private `snap_on_start`,
  volatile 12 GiB, kernel volume read-only); `lvm.py:709-718` marks a snapshot
  outdated when its origin changed.
* Template root volume properties: `core/qubes/vm/templatevm.py:73-106`
  (`snap_on_start=False, save_on_stop=True, rw=True`, default size 10 GiB from
  `core/qubes/config.py:82`). AppVM root: `core/qubes/vm/appvm.py:55-81`
  (`snap_on_start=True`).
* **What Qubes does with a root volume it does not understand: nothing.**
  dom0 never opens the content: the volume is handed to the guest as `xvda`
  (libvirt template `core/templates/libvirt/xen.xml`), and nothing in
  `qubes/storage/` parses partition tables or file systems. An erofs image
  without partition table is as good as any other byte stream. The device is
  attached read-write for the template itself and as a writable snapshot for
  disposables; erofs never writes, so the snapshot stays empty.
  ASSUMPTION: no other dom0 component (for example a udev rule) trips over a
  superblock on the thin volume; none was found in core, but dom0's udev
  rules were not all read.
* **An import has two halves, and nothing joins them after a crash.**
  `core/qubes-rpc/admin.vm.volume.Import` (lines 48-52, 72, 100-104) asks
  qubesd to begin (`internal.vm.volume.ImportBegin`, which makes the import
  volume and refuses unless the qube is halted, `core/qubes/api/internal.py:
  189-239`), writes the data into it with `dd`, and reports `ok` or
  `fail\n<message>` with `internal.vm.volume.ImportEnd` (`internal.py:
  241-275`). When the script is killed by a signal, `ImportEnd` is never
  sent: seen by running that script with a stand-in for `qubesd-query` and
  sending it SIGINT, SIGTERM, SIGHUP and SIGKILL (all but SIGTERM are in
  `tests/test_install.py`). What is left, by driver:

  | driver | leftover | next import | `ImportEnd` with `fail` |
  |---|---|---|---|
  | LVM thin (`storage/lvm.py`) | `<vid>-import` | refused, "Import operation in progress on ..." (`:694-703`) | removes `<vid>-import` only; without one, error "No import operation in progress on ..." (`:665-685`) |
  | ZFS (`storage/zfs.py`) | the importing volume | refused with the same words (`:2633-2641`) | removes the importing volume if it exists (`:2668-2688`) |
  | file-reflink (`storage/reflink.py`) | `<vid>-import.img` | overwrites it (`:379-385`) | removes that file (`:388-392`) |
  | file (`storage/file.py`) | `<vid>-import.img` | overwrites it (`:449-457`) | removes that file (`:459-466`); without one, an error |

  In no case does `fail` touch the current volume. The caller then gets
  "Data import failed: <message>" as an *error* (`internal.py:265-275`):
  that is what success looks like here. Removing the qube removes the
  leftover as well.

  The answer does not say whether there was anything to remove. ZFS and
  file-reflink take a `fail` without an import as done
  (`_remove_volume_import_if_exists`; `remove_file` in `core/qubes/utils.py:
  287-295` ignores a missing file), so "Data import failed" also comes when
  the import had been completed before. Only LVM and `file` report an error
  then.
* **Why install.sh waits before it sends `fail`.** Ctrl-C in a terminal
  also reaches the service's processes, a signal to install.sh alone does
  not. If the service is still copying and reports `ok` after the import
  volume is gone, LVM answers with an error and nothing is lost, but ZFS
  removes the old volume *before* it renames the new one
  (`zfs.py:2668-2683`). So the exit handler first waits until no process
  has `admin.vm.volume.Import` in its command line (at most 10 s), and when
  one stays it only prints the way out. For the same reason a *new* run of
  install.sh that meets "Import operation in progress" does not end that
  import: it cannot know whose it is.
* `qubesd-query -c SOCKET SRC METHOD DEST ARG` with the payload on standard
  input: `core/qubes/tools/qubesd_query.py:16-70`. The socket
  `/var/run/qubesd.internal.sock` is made like the public one, for group
  `qubes` (`core/qubes/api/__init__.py:513, 534`), so no sudo is needed.
* Free space of a pool: `qvm-pool info POOL` prints `size` and `usage` in
  bytes among the pool's configuration (client `qvm_pool.py:50-57`, server
  `core/qubes/api/admin.py:699-712`; a driver that knows neither leaves the
  line out). install.sh needs the image's size and 1 GiB more; when it cannot
  read the numbers it says so and goes on. The pool is the one of the
  template's root volume, or `default_pool_root` before there is a template.
  An LVM thin pool can also run out of metadata, which these numbers do not
  show.

## 2. Kernel directory contract (`/var/lib/qubes/vm-kernels/<name>/`)

* The directory is `2770 root:qubes` (`core/rpm_spec/core-dom0.spec.in:597`);
  install.sh writes into it with sudo anyway.
* Required: `vmlinuz` only (`core/qubes/storage/kernels.py:148-150`, checked
  when a qube using the kernel starts; path built in
  `core/qubes/vm/qubesvm.py:2015-2032`). `initramfs` is optional
  (`qubesvm.py:2035-2041`); `modules.img` is optional and without it no
  kernel block device (`xvdd`) is attached (`kernels.py:152-159`).
* The `kernel` property refuses a name with `/` (`qubesvm.py:69-81`) and,
  **at the time it is set**, a name whose directory or `vmlinuz` does not
  exist: handler `property-pre-set:kernel` (`qubesvm.py:1276-1279`) calls
  `validate_kernel` (`core/qubes/app.py:711-735`, "Kernel ... not
  installed"). install.sh therefore has to install the kernel directory
  before it sets the property, and does. The default of the property is the
  template's value (`qubesvm.py:828-839`).
* `default-kernelopts-nopci.txt` (or `-pci.txt` with PCI devices) is the
  **default of the `kernelopts` property** for a qube that has no template:
  `qubesvm.py:297-333`; built-in fallback `swiotlb=2048` (`config.py:74`).
  A template-based qube defaults to its template's `kernelopts`.
  `kernelopts` is limited to 512 characters (`qubesvm.py:84-98`).
* `default-kernelopts-common.txt` replaces the built-in common options
  (`root=/dev/mapper/dmroot ro nomodeset console=hvc0 rd_NO_PLYMOUTH
  rd.plymouth.enable=0 plymouth.enable=0 xen_privcmd.unrestricted`,
  `config.py:76-80`) in `kernelopts_common`, `qubesvm.py:2695-2731`, which
  also prepends `systemd.machine_id=<uuid>` when feature `os` is `Linux`.
* The command line is assembled in `core/templates/libvirt/xen.xml:63-73`:
  - with feature `no-default-kernelopts` (looked up with `check_with_template`,
    line 64): `kernelopts` + boot-mode options, **nothing else**;
  - otherwise `kernelopts_common` + `kernelopts` (+ apparmor/selinux switches
    from features) + boot-mode options.
  Nothing is appended regardless of the feature except the boot-mode options
  (`bootmode_kernelopts`, empty unless a `boot-mode.*` feature is set).
* Consequence used by install.sh: DESIGN section 2 asks for
  `no-default-kernelopts=1`, so neither file of the kernel directory reaches
  the guest by itself. install.sh sets `kernelopts` to the content of
  `default-kernelopts-common.txt` followed by `default-kernelopts-nopci.txt`
  (whitespace collapsed). The files stay in the kernel directory as the
  single source of the options, and so that the kernel also boots correctly
  if someone removes the feature.

## 3. Properties and features of DESIGN section 2

Inheritance mechanisms:

* Property defaults that follow the template: `_default_with_template`,
  `qubesvm.py:261-274`, used by `memory` (`:779-796`), `vcpus` (`:818-822`),
  `kernel` (`:828-839`), `default_user`, `qrexec_timeout`; `virt_mode`
  (`:252-258`), `kernelopts` (`:297-333`) and `maxmem` (`:277-294`) have
  their own functions that also consult the template. **Not** inherited:
  `netvm` (default is the global `default_netvm`, `core/qubes/vm/mix/net.py:
  151-155`), `audiovm` and `guivm` (global defaults, `qubesvm.py:744-758`).
* A disposable is created by cloning the properties of its disposable
  template (`dispvm.py:393`, `clone_properties`, `core/qubes/__init__.py:
  793-818`), copying the template's **own** features except those starting
  with `preload-dispvm` (`dispvm.py:398-404`) and copying its tags
  (`dispvm.py:405`).
* `features.check_with_template` walks the chain disposable -> qtb-dvm ->
  qtb-template (`core/qubes/features.py:193-198`); `check_with_adminvm`
  consults dom0 (`:205-210`).

| setting | on | read at | reaches a disposable by |
|---|---|---|---|
| `virt_mode=pvh` | qtb-template | `xen.xml` | property default chain, then cloning |
| `kernel=qtb-<ver>` | qtb-template | `qubesvm.py:2015` | same |
| `kernelopts=...` | qtb-template | `xen.xml:65` | same |
| `memory=M`, `vcpus=2` | qtb-template | `xen.xml` | same |
| `maxmem=0` | qtb-template | `xen.xml:10-19` (fixed memory), `dispvm.py:610` (no balloon before pause) | same |
| `netvm`, `audiovm` | qtb-template **and** qtb-dvm | net/audio set-up | cloning from qtb-dvm; must be explicit there |
| `template_for_dispvms=True` | qtb-dvm | `admin.py:1322-1355`, `dispvm.py:761` | - |
| feature `no-default-kernelopts` | qtb-template | `xen.xml:64` | `check_with_template` |
| feature `qrexec` | qtb-template | `qubesvm.py:1742, 1796, 2005, 2185, 2571`; `dvmtemplate.py:232` | `check_with_template` |
| feature `gui` | qtb-template | client `qvm_start_daemon.py:612, 845, 887, 911` (`check_with_template`, default True) | `check_with_template` |
| feature `supported-rpc.qubes.WaitForRunningSystem` | qtb-template | `dvmtemplate.py:819-830` (`supports_preload`) | `check_with_template` |
| features `supported-rpc.qubes.WaitForSession`, `...SetMonitorLayout` | qtb-template | **nowhere in release4.3** core or client (WaitForSession is consulted on the main branch only) | set because DESIGN lists them; harmless |
| feature `preload-dispvm-max` | qtb-dvm | `dvmtemplate.py:628-644` | not copied (`dispvm.py:402`) |
| features `vm-config.*` | qtb-dvm | `core/qubes/ext/vm_config.py:34-43` | copied as own features |
| tag `qtb` | qtb-dvm | policy `@tag:qtb` | `dispvm.py:405` |
| feature `prohibit-start=<rationale>` | qtb-template | `qubesvm.py:1418-1426`, in `start()` | not at all: own feature of the template (see below) |
| feature `skip-update=1` | qtb-template | updater `vmupdate/vmupdate.py:283-288, 310-316`; manager `qui/updater/intro_page.py:108, 130`, `qui/utils.py:102, 114` | not at all |

The two features that protect the template:

* `prohibit-start`. `QubesVM.start()` reads the qube's **own** feature
  (`self.features.get`, not `check_with_template`) after the check that
  returns early for a qube that is not halted (`qubesvm.py:1413-1414`), and
  raises `QubesException("Qube start is prohibited. Rationale: <value>")`
  for any non-empty value (`:1418-1426`). The value is free text shown to
  the user; a feature value may contain printable ASCII only
  (`core/qubes/api/admin.py:1184`), which the installer's rationale
  respects and a test asserts. The manual says the same and adds that the
  feature on a TemplateVM "does not forbid start of AppVMs based on it"
  (client `doc/manpages/qvm-features.rst:439-451`). Disposables are not
  affected for a second reason: they copy the features of `qtb-dvm`
  (`dispvm.py:398-404`), and the feature is set on `qtb-template` only.
  The installer's own work on the template does not need a start: the
  image import requires the qube to be *halted*
  (`core/qubes/api/internal.py:218-219`), `qvm-prefs` and `qvm-features`
  work on any state, and `qvm-remove` removes a halted qube. So
  `uninstall.sh` needs no special case; its `qvm-kill` is only issued for
  a template that runs, which the feature now prevents.
* `skip-update`. `qubes-vm-update` drops every qube whose `skip-update`
  feature is true, unless `--targets` names it (`vmupdate.py:283-288`;
  `bool()` of the string, so any non-empty value counts: the installer
  writes `1` as the manual does), and its selection by update state skips
  a qube with `skip-update` or `prohibit-start` and says so (`:310-316`).
  The graphical updater leaves such qubes out of its list
  (`intro_page.py:108, 130`) and the update notifier ignores them
  (`qui/utils.py:102, 114`; it listens for the feature changing,
  `qui/tray/updates.py:195-198`). `--targets qtb-template` gets past the
  first of these checks but not past the selection by update state; only
  with `--force-update` as well does the updater try to start the template,
  and is stopped by `prohibit-start`.

Both were read, not run: no qubesd and no updater were available.

Two details that decide where things must be set:

* `core/qubes/ext/vm_config.py:38` iterates over `vm.features.items()`, the
  qube's **own** features, when the qubesdb of a starting qube is filled
  (`domain-qdb-create`), and writes `/vm-config/<rest>` for each feature named
  `vm-config.<rest>` (name rules `:53-68`: at most 52 characters, starts with
  a letter). A `vm-config.*` feature on qtb-template would not reach a
  disposable; on qtb-dvm it is copied into each disposable at creation and
  from there into qubesdb.
* `core/qubes/ext/gui.py:156-172` writes `/qubes-gui-enabled` from the own
  `gui` feature (default True), plus `/keyboard-layout` and
  `/qubes-gui-domain-xid`.

install.sh makes every property an explicit value (flag `-` in `qvm-prefs`
output) even where the default already matches: defaults follow global
settings, and a `netvm` that silently follows a changed `default_netvm`
would give the browser a direct network connection.

## 4. Preloaded disposables

* Features: `preload-dispvm-max` on the disposable template (the size of its
  pool); on dom0 the same name is a global size that applies only to the
  qube that is the system-wide `default_dispvm` (`dvmtemplate.py:613-660`),
  so it is of no use for qtb-dvm. If a user makes qtb-dvm that
  `default_dispvm`, a size set on dom0 replaces the one on qtb-dvm, and
  emptying the pool through qtb-dvm would have no effect; install.sh refuses
  that combination by name, and warns about `default_dispvm` alone. `preload-dispvm-delay` (seconds, float,
  default 3) and `preload-dispvm-threshold` (MiB) are read **from dom0 only**
  (`dvmtemplate.py:579-600`). `preload-dispvm` on the disposable template is
  the queue: space-separated names, maintained by qubesd; it and
  `preload-dispvm-completed`, `preload-dispvm-in-progress` cannot be written
  through the Admin API (`core/qubes/ext/admin.py:27-32`).
* Setting `preload-dispvm-max` is refused unless feature `qrexec` and
  `supported-rpc.qubes.WaitForRunningSystem` are found via the template chain
  and the value is all digits (`dvmtemplate.py:219-245`); it starts
  preloading at once (`:247-269`); deleting it or lowering it removes the
  excess (`:205-217`, `:790`).
* Fill logic `dvmtemplate.py:482-560`: wanted = max - queue length, limited
  by memory: available memory from `/var/run/qubes/qmemman-avail-mem` minus
  the threshold, divided by the template's `memory`. **Threshold** therefore
  means "keep this many MiB free"; with too little memory the pool silently
  stays smaller. **Delay** is the pause between a preload being used and the
  refill starting (`use_preload`, `dispvm.py:897-931`; skipped when the delay
  is negative and other preloads remain); gaps found otherwise are refilled
  after `max(5, delay)` seconds (`dvmtemplate.py:562-577`).
* **An empty pool stays empty.** All fills are answers to an event: the
  feature being set, a disposable being requested, a changed template, boot,
  resume.
  When such a fill fails or finds too little memory, nothing tries again
  until the next event. Setting `preload-dispvm-max` to the value it already
  has is no event either (`features.py` fires with the old value, and the
  handler compares: `dvmtemplate.py:247-269`). Hence "0, then N":
  install.sh does it when the list is empty, `qtb-bench status` prints it.
* The gate (`dispvm.py:530-595`): after the disposable has started, qubesd
  calls **`qubes.WaitForRunningSystem`** in it (line 548, the only service on
  release4.3), through `run_service_for_stdio` as the qube's **default user**
  (`qubesvm.py:1880-1881`; `default_user` is "user" unless changed), with a
  timeout of `qrexec_timeout` (default 60 s, `core/qubes/app.py:945`). When
  the call returns, the disposable is paused, `preload-dispvm-completed` is
  set and "Preloading completed" is logged (`:586-595`). With `maxmem=0` the
  memory balancing step before the pause is skipped (`:597-657`, test at 610).
* A request for a disposable (`from_appvm`, `dispvm.py:761-794`): with a
  queue entry, `get_preload` (`:856-885`) waits up to
  `int(qrexec_timeout * 1.2)` s for it to complete, unpauses it and calls
  `use_preload`; when that times out a normal disposable is created instead.
  `use_preload` (`:897-931`) removes feature `internal`, resets
  `preload_requested` (which fires `property-reset:is_preload`), applies a
  deferred netvm, saves and schedules the refill. Any unpause of a preload
  marks it as used (`:671-683`).
* What makes a preload outdated: changed volumes or properties of the
  template chain (`dispvm.py:449-481`, ignoring the list at `:34-61`);
  property changes trigger a refresh after 30 s (`dvmtemplate.py:171-179`).
  **Feature changes do not.** install.sh therefore empties the pool itself
  (`preload-dispvm-max` 0, wait, set N) around every change that a running
  preload would not pick up.
* Emptying is not finished when the queue is empty. `remove_preload_excess`
  (`dvmtemplate.py:790-817`) rewrites the `preload-dispvm` feature inside
  the `feature.Set` call and only schedules the removal of each qube
  (`asyncio.ensure_future(dispvm.cleanup())`, line 817; `cleanup` at
  `dispvm.py:969-987` kills the qube and deletes it afterwards). For a
  moment the queue is empty while the disposables still exist, are still
  listed by `qvm-ls` and still hold a snapshot of the template's root
  volume. install.sh, uninstall.sh and `qtb-bench cold` therefore remember
  the names that were queued and wait until none of them exists any more.
  This order is read from the source; how long the removal takes on a real
  system was not measured.
* A disposable that is still starting is on the queue already:
  `mark_preload` (`dispvm.py:845-852`) appends it when it is created, with
  `preload-dispvm-in-progress` set on it.
* At boot, not at login: `qubes-preload-dispvm.service` is
  `WantedBy=multi-user.target` with
  `ConditionKernelCommandLine=!qubes.skip_autostart`. It runs
  `/usr/lib/qubes/preload-dispvm` (`core/linux/aux-tools/preload-dispvm`,
  `core/linux/systemd/qubes-preload-dispvm.service`), which sends
  `admin.vm.CreateDisposable+preload` for every disposable template that has
  a `preload-dispvm-max` of its own. The pool of qtb-dvm is therefore filled
  after each boot without any service of ours.
* Seeing the pool: `qvm-features qtb-dvm preload-dispvm` (queue),
  `qvm-ls --class DispVM` (preloads are `Paused` and carry feature
  `internal`), `journalctl -u qubesd` ("Preloading completed", "Using
  preloaded"). `qtb-bench status` shows the same through the Admin API.
* Host suspend: `internal.SuspendPre` removes all preloads
  (`core/qubes/api/internal.py:280-283`), `internal.SuspendPost` starts new
  ones (`:435-442`). After resume the first click can be a pool miss.
* qubesd restart (`dvmtemplate.py:65-122`): preloads that are missing or were
  still starting are removed from the queue; completed, paused ones are kept.

## 5. Admin API

* Socket `/var/run/qubesd.sock` (`core/qubes/api/admin.py:112`), created
  with umask 007 and group `qubes` (`core/qubes/api/__init__.py:513, 534`):
  `0660 root:qubes`. The dom0 desktop user is in group `qubes`
  (ASSUMPTION from the installer's behaviour; not in these sources).
* Request (`core/qubes/api/__init__.py:266-338`): the bytes
  `<method>+<arg> <source> <dest type> <dest>` NUL `<payload>`, at most
  65536, acted upon at end of stream, so the client must shut down its write
  side. `dest type` is `name` (or `keyword` with `adminvm`). The official
  client sends exactly this: client `qubesadmin/app.py:866-883`, header at
  line 874, with an empty argument still written as `method+`.
* Answer: `0` NUL data on success (`__init__.py:428-434`); `2` NUL type NUL
  traceback NUL message NUL for a `QubesException` (`:461-470`; traceback only
  when qubesd runs with `--debug`). For `PermissionDenied`, `ProtocolError`
  and unexpected exceptions the connection is aborted with **no bytes**
  (`:354-423`); the client reports that as "Got empty response from qubesd"
  (client `qubesadmin/base.py:100-132`).
* `admin.vm.CreateDisposable` (`admin.py:1322-1355`): destination is the
  disposable template (or dom0, meaning the caller's `default_dispvm`);
  argument empty or `preload`; payload empty or `uuid`. With `preload` it
  only asks for the pool to be filled and returns nothing. Otherwise
  `DispVM.from_appvm`: **hit** = the preload is unpaused and marked used
  before the call returns; **miss** = a new disposable is created on disk
  (`gen_disposable`, `dispvm.py:818-842`) and returned **halted**. Tags
  `created-by-<source>` and `disp-created-by-<source>` are added. Returns
  the name (or `uuid:<uuid>` for payload `uuid`).
* `admin.vm.Start` (`admin.py:965-979`) awaits `vm.start()`, and
  `QubesVM.start` begins with `if self.get_power_state() != "Halted":
  return self` (`qubesvm.py:1413-1414`). **Start on a running or paused qube
  succeeds silently**; it does not unpause and does not raise. DESIGN
  section 10 says the same. The client library
  nevertheless tolerates `QubesVMNotHaltedError` after Start
  (client `app.py:917-921`), and so does qtb-launch. A failed start of a
  disposable kills and removes it (`dispvm.py:989-1010`).
* `admin.vm.Kill` (`admin.py:1027-1033`); `admin.vm.Pause/Unpause/Shutdown`
  (`:981-1009`); `admin.vm.List` (`:128-145`): one line per qube,
  `name class=C state=S uuid=U`; `admin.vm.CurrentState` (`:2132-2145`):
  `mem=.. mem_static_max=.. cputime=.. power_state=..`;
  `admin.vm.feature.Get` (`:1086-1097`, `QubesFeatureNotFoundError` when
  unset), `admin.vm.feature.Set` (`:1176-1192`), `admin.vm.property.Get`
  (`:169-215`: `default=<bool> type=<t> <value>`).
* Reference timings from the project's research notes (openQA logs, not
  measured here): CreateDisposable about 0.03-0.05 s on a hit and 0.47 s on
  a miss.

## 6. Tags and qrexec policy

* Tags are copied from the disposable template to each disposable
  (`dispvm.py:405`), so `@tag:qtb` in a policy matches all disposables of
  qtb-dvm, preloaded or not, and qtb-dvm itself.
* Policy files: names must consist of `[0-9a-z_.-]` and end in `.policy`
  (qrexec `qrexec/policy/parser.py:64-98`); `/run/qubes/policy.d` and
  `/etc/qubes/policy.d` are merged and read sorted by file name, and the
  first matching line wins (`:2077-2093`). `30-qtb.policy` is therefore read
  before the shipped `35-compat.policy` and `90-default.policy`; a user file
  that sorts before `30-` can override it. The directory is `0775 root:qubes`
  (qrexec `rpm_spec/qubes-qrexec-dom0.spec.in:102`); the policy daemon picks
  up changes through inotify (`qrexec/policy/utils.py:27-126`).
* Line format `service argument source target action [parameters]`
  (`parser.py:1482-1505`); service and argument are a name or `*`, an
  argument is written `+arg` (`:136-203`). Tokens: `@anyvm` matches every
  source or target except dom0, including `@default` (`:508-519`);
  `@adminvm` is dom0 (`:482-505`); `@tag:NAME` (`:567-579`); `@default` is
  a call without explicit target (`:532-541`; an empty or unknown target in
  a request becomes `@default`, `:964-1013`).
* `allow` takes `target=`, `user=`, `notify=`, `autostart=`
  (`:1141-1231`), and an allow line whose target column is `@default` **must**
  carry `target=` (`:1444-1455`). `default_target=` belongs to `ask`.
* `autostart=` takes `yes` or `no` on `allow` and `ask`, default yes; a
  `deny` line refuses the option (tested). With `autostart=no` the
  resolution asks `allow_no_autostart` (`:1097-1108`): true for dom0, false
  for `@dispvm...`, otherwise true only when the target's `power_state` is
  exactly `"Running"`. If false, the call ends in `AccessDenied("target
  ... is denied because it would require autostart")` (`:1215-1221`) with
  the rule's own `notify` value, which for `allow` defaults to no: a silent
  refusal. Paused, halted and starting ("Transient") targets are all
  refused; `tests/test_policy.py` evaluates the four states. `install.sh
  --no-autostart` writes ` autostart=no` after `target=` on the two allow
  lines.
* The file written by install.sh is the nine lines of DESIGN section 7:
  the two allow lines with argument `+`, the denies for the two services
  towards `@anyvm` and, separately, towards `@adminvm` (which `@anyvm`
  does not include), `qubes.ClipboardPaste * @tag:qtb @anyvm ask`, and
  `* * @tag:qtb @anyvm deny notify=no` with its `@adminvm` twin. `tests/test_policy.py` evaluates it with this parser,
  alone and next to the files a system ships.
* What the last two lines take away is decided by the shipped files, read
  from core `qubes-rpc-policy/90-default.policy` and evaluated by the test:
  `qubes.OpenURL`, `qubes.OpenInVM`, `qubes.VMShell`, `qubes.VMExec`,
  `qubes.StartApp` and others carry `* @anyvm @dispvm allow` lines, where
  the bare `@dispvm` stands for the caller's `default_dispvm`
  (`parser.py`, class `DispVM`), and a disposable's `default_dispvm`
  defaults to its own template (`core/qubes/vm/dispvm.py:285`). Without
  the blanket deny a browser qube could therefore have started further
  disposables of `qtb-dvm`. `qubes.GetDate` (`@anyvm @default allow
  target=dom0`), `qubes.FeaturesRequest`, `qubes.SyncAppMenus` and
  `qubes.Notifications` towards dom0 were allowed as well; the guest uses
  none of them. The complete before/after table is in `README.md`.
* **The clipboard.** On Ctrl+Shift+V in qube B, the GUI daemon of B asks
  the policy daemon about `qubes.ClipboardPaste` with the qube the text
  came from as the source and B as the target (guid
  `gui-daemon/xside.c:1426-1530, 1637`, socket of `policy.EvalSimple`,
  `xside.h:51`). No qube calls anything. The daemon counts `ask` as allowed
  for this question (qrexec `qrexec_policy_daemon.py:265`,
  `qrexec_policy_exec.py:54-58`). Qubes ships
  `qubes.ClipboardPaste * @anyvm @anyvm ask` (guid
  `common/90-default-gui-daemon.policy:9-10`). A deny for all services of a
  browser qube therefore also forbids pasting text *out* of it ("Pasting
  from disp1 to work is denied by policies"), which is why our file repeats
  the shipped rule first. Text *into* a browser qube has another qube as its
  source and is not decided by our file. Rules made in Qubes Global Config go
  to `50-config-clipboard.policy` (manager
  `qubes_config/global_config/global_config.py:131`), which sorts after ours.
  A browser qube that *calls* the service itself gets a question in dom0,
  as any qube does; no qube offers the service, so a yes would lead nowhere.
* The comparison used `85-admin-backup-restore.policy`,
  `90-default.policy` and `91-admin-default-deny.policy` of core,
  `90-default-gui-daemon.policy` of guid and
  `90-admin-policy-default.policy` with `include/*` of qrexec. Not
  present: `35-compat.policy` of qrexec (one directive, `!compat-4.0`,
  which reads policy files of the old format from `/etc/qubes-rpc/policy`;
  whether a real R4.3 dom0 still has such files was not checked, and a
  rule from there would sort after `30-qtb.policy`), and
  `90-admin-default.policy`, which core generates at build time
  (`Makefile:213-215`, `qubes-rpc-policy/generate-admin-policy`): one
  `!include-service admin.<method> * include/admin-{local,global}-{ro,rwx}`
  line per Admin API method, and those four include files are shipped
  without any rule (comments only, and `-ro` including `-rwx`). It could
  not be generated here because the generator imports qubesd's modules.
* `qubes-policy-lint FILE` exists (`qrexec/tools/qubes_policy_lint.py`,
  packaged in qubes-core-qrexec, `rpm_spec/qubes-qrexec.spec.in:136`);
  install.sh runs it on the generated file when it is installed.

## 7. Menu generation at disposable creation (the 0.44 s)

* menus `qubesappmenusext/__init__.py:112-114`: the handler for
  `domain-create-on-disk` awaits `update_appmenus(vm)` for every new qube.
  `:59-77`: it returns early only when the qube has no `guivm` or the GUI
  qube is not running; otherwise it runs `qubes.UpdateAppMenusFor+<name>` in
  the GUI qube, which in dom0 is `runuser ... qvm-appmenus --update --force
  --quiet <name>` (menus `qubesappmenus/qubes.UpdateAppMenusFor`).
* `qvm-appmenus` skips menu files for qubes with feature `internal` and for
  disposables with `auto_cleanup` (`qubesappmenus/__init__.py:305-308,
  516-519`), but the process start, `appmenus_init` and
  `xdg-desktop-menu forceupdate` (`:693-715`) are paid regardless.
* **No feature or preference avoids it** short of `guivm` being unset, which
  would also remove the window. It is paid when a disposable is *created*:
  for a preloaded one that is at refill time, not at the click. A pool miss
  pays it inside `admin.vm.CreateDisposable`.

## 8. What qvm-start-daemon does per start

* Client `qubesadmin/tools/qvm_start_daemon.py:988-1008` (registered at
  `:1086-1088`): on `property-reset:is_preload`, i.e. when a preload is
  handed out, the GUI daemon for it is started. This is the event that makes
  the window appear after `admin.vm.CreateDisposable` on a hit.
* Per start: `get_monitor_layout()` runs `xrandr -q` (`:475-524`); the GUI
  daemon options are collected (`:198-247`) for the 12 names in
  `GUI_DAEMON_OPTIONS` (`:111-132`): for each, feature `gui-<name>` of the
  qube and, when unset, `gui-default-<name>` of the GUI qube. Features are
  not cached by the client (`qubesadmin/features.py:52-77`), so this is up
  to 24 `admin.vm.feature.Get` calls. Then `qubes-guid -N name -c color -i
  icon -l label -q [-Q] -C /var/run/qubes/guid-conf.<xid> -d <xid>` is
  spawned (`:717-755`) and `qubes.SetMonitorLayout` is sent to the guest
  (skipped with feature `no-monitor-layout`, `:565`; a failure is only a
  warning).
* Presetting `gui-<name>` features on qtb-dvm (they are copied to each
  disposable) would save up to 12 of the 24 calls, at the price of
  overriding the user's `gui-default-*` choices with fixed values.
  **Not done**; measure first (docs/measure-on-qubes.md, section 2).
* Windows: `qubes-guid` creates each guest window as a child of the root
  window with the configured background colour (white by default) and sets
  `_QUBES_VMNAME`, `_QUBES_LABEL`, `_QUBES_LABEL_COLOR`, `_QUBES_VMWINDOWID`
  (guid `gui-daemon/xside.c:358-441`) and `WM_CLASS` `<qube>:<class>`
  (`:3262-3289`); its log is `/var/log/qubes/guid.<qube>.log` (`:5030`).
  qtb-bench finds windows through `_QUBES_VMNAME`.

## 9. Guest console logs

* `/var/log/xen/console/guest-<name>.log`, written by xenconsoled
  (`xen/tools/console/daemon/io.c:461`; timestamp prefix
  `[%Y-%m-%d %H:%M:%S] ` with one-second resolution, `:274`). qubesd itself
  points at this file in its start-failure message (`qubesvm.py:2205`).
* On by default: the Qubes Xen package carries
  `1004-systemd-enable-xenconsoled-logging-by-default.patch`
  (`XENCONSOLED_ARGS="--replace-escape --timestamp=all"`,
  `XENCONSOLED_TRACE=all`). ASSUMPTION for R4.3: the patch was read in the
  main-branch packaging of qubes-vmm-xen, not in the release4.3 branch.
* Readable by the dom0 user: `core/linux/aux-tools/fix-dir-perms.sh` makes
  `/var/log/xen` group `qubes` and group-readable. ASSUMPTION: that script
  runs on a stock R4.3 boot (it is called from `startup-misc.sh`).
* A disposable's log file stays after the disposable is gone, and a later
  disposable with the same name appends to it.

## 10. Commands used by the scripts and where they were verified

| command | used by | status |
|---|---|---|
| `qvm-check --quiet [--running] VM` (status 0/1) | install, uninstall | verified: client `qvm_check.py:94-150` |
| `qvm-create --class C [--template T] --label L NAME` | install | verified: client `qvm_create.py:42, 69, 73` |
| `qvm-prefs VM` listing `name  D\|-  value` | install | verified: client `qvm_prefs.py:96-116` |
| `qvm-prefs VM PROP VALUE`; `''` clears a qube reference | install | verified: `qvm_prefs.py:127-137`; server-side meaning of the empty value for `netvm`/`audiovm`: `core/qubes/vm/__init__.py:671-703` (`allow_none`) |
| `qvm-features VM FEATURE` (prints value, status 1 when unset) | install, uninstall | verified: client `qvm_features.py:82-89` |
| `qvm-features VM FEATURE VALUE`, `qvm-features --unset VM FEATURE` | install, uninstall | verified: `qvm_features.py:46` (`--unset`), `:70-95` |
| `qvm-tags VM list TAG` (status 1 when absent), `qvm-tags VM add TAG` | install | verified: client `qvm_tags.py:32-46, 49-53, 76-86` |
| `qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE,X` with X = `DEFAULT_DISPVM`, `MANAGEMENT_DISPVM` or `KERNEL`, or fewer of them (`\|`-separated) | install, uninstall | verified: client `qvm_ls.py:644, 652, 525`; any property name is accepted as a column (`:135-160, 784`) |
| `qvm-volume import VM:root FILE` | install | verified: section 1 |
| `qubesd-query -c /var/run/qubesd.internal.sock dom0 internal.vm.volume.ImportEnd VM root` | install (exit handler), docs | verified in source: section 1; never sent to a real qubesd |
| `pgrep -f 'admin[.]vm[.]volume[.]Import'` | install (exit handler) | procps; that the running service has this name in its command line follows from how the service is a script of that name (section 1), ASSUMPTION for a call that dom0 makes to itself |
| `qvm-pool info POOL` (lines `size`, `usage`) | install | verified in source: section 1 |
| `qubes-prefs PROPERTY` | install, uninstall | verified: client `qubes_prefs.py`, `qvm_prefs.py:47-60` |
| `qvm-prefs --default VM PROPERTY` | printed by uninstall | verified: client `qvm_prefs.py:65-68` |
| `qvm-kill VM`, `qvm-remove --force VM` (no prompt) | uninstall | verified: client `qvm_remove.py:31-34, 55-66`; `qvm_kill.py` |
| `sudo install -D -m MODE [-g qubes] SRC DST`, `sudo rm` | install, uninstall | coreutils; passwordless sudo for the dom0 user is an ASSUMPTION (Qubes default) |
| `xrandr --current` | install | verified as a dom0 dependency: client `rpm_spec/qubes-core-admin-client.spec.in:27`; output parsing tested only against a canned sample |
| `qubes-policy-lint FILE` | install (when present) | verified: section 6 |
| `flock --nonblock FD` on `/run/qubes/qtb-install.lock` | install, uninstall | util-linux (part of every dom0); the directory is `2770 root:qubes`, created at boot: core `linux/system-config/tmpfiles-qubes.conf:1`, `rpm_spec/core-dom0.spec.in:625`. That the dom0 user is in group `qubes` is the same ASSUMPTION the policy directory needs |
| features `prohibit-start`, `skip-update` on the template | install | verified in source: section 3 |
| raw Admin API calls | qtb-launch, qtb-bench | verified: section 5 |
| `python3-xlib` in dom0 | qtb-bench | verified: `Requires` of python3-qubesadmin, client spec `:42-47` |
| `xdotool` in dom0 | qtb-bench fallback | verified: menus `rpm_spec/desktop-linux-common.spec.in:22-23` |
| `journalctl -u qubesd -o short-monotonic --since=@EPOCH` | qtb-bench | systemd; ASSUMPTION that the dom0 user may read the system journal (the tool falls back to `sudo -n journalctl`) |
| `/usr/local/share/applications/*.desktop` shown in the menu | install | ASSUMPTION: XDG default data directories; not checked against the Qubes application menu |
| `notify-send` | qtb-launch (optional) | ASSUMPTION: present in dom0 (libnotify); failure is ignored. That it decodes backslash sequences in the body was seen with version 0.8.3 of Ubuntu 24.04 |

None of these was run against a real Qubes system.
