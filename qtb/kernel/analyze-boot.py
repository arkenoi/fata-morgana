#!/usr/bin/env python3
"""analyze-boot.py -- turn a boot log (run-qemu.sh / xen console) into numbers.

    analyze-boot.py LOG [--map System.map] [--top N]

LOG is the serial log of run-qemu.sh or a guest console log of the Xen bench:
either the raw one (results/bench/xen/console/guest-*.log) or the bench's
guest-console.log, whose lines carry a "[host time +s dom0=s] " stamp.

Reads the kernel messages (the QTB-DMESG dump produced by the test init, or
plain console output with printk timestamps) and prints:

  * time-to-init as reported by the test init (QTB-INIT line),
  * a milestone timeline (first timestamp of selected well-known messages),
  * if the boot ran with "initcall_debug": every initcall's duration, ranked,
    with addresses resolved through System.map (the kernel is built without
    KALLSYMS, so the log only has raw addresses), plus per-level totals.

Durations are whatever clock the guest had. Under QEMU/TCG they are inflated
and, without -icount, also depend on host load: use them for ranking only.
"""
import argparse
import bisect
import re
import sys

TS = re.compile(r'^\[\s*(\d+\.\d+)\]\s?(.*)$')
# What the Xen bench puts in front of every guest console line.
STAMP = re.compile(r'^\[\d\d:\d\d:\d\d\.\d+ [^\]]*\] ')
CALL = re.compile(r'^calling\s+(\S+)\s+@\s+(\d+)')
RET = re.compile(r'^initcall\s+(\S+)\s+returned\s+(-?\d+)\s+after\s+(\d+)\s+usecs')

MILESTONES = [
    ('Linux version', 'kernel banner (first printk)'),
    ('Booting paravirtualized kernel', 'paravirt setup'),
    ('Kernel command line', 'cmdline parsed'),
    ('mem auto-init', 'mm core init'),
    ('SLUB:', 'slab allocator up'),
    ('rcu: Hierarchical', 'RCU init'),
    ('Console: colour dummy', 'VT dummy console'),
    ('tsc: Detected', 'TSC calibrated'),
    ('Calibrating delay', 'calibrate_delay'),
    ('Freeing SMP alternatives', 'alternatives patched'),
    ('smp: Bringing up secondary', 'SMP bring-up start'),
    ('smp: Brought up', 'SMP bring-up done'),
    ('devtmpfs: initialized', 'driver core / devtmpfs'),
    ('NET: Registered PF_NETLINK', 'netlink up (core_initcall)'),
    ('ACPI: Interpreter enabled', 'ACPI interpreter'),
    ('clocksource: Switched to clocksource', 'final clocksource'),
    ('NET: Registered PF_INET ', 'IPv4 stack'),
    ('Trying to unpack rootfs', 'initramfs unpack start'),
    ('Freeing initrd memory', 'initramfs unpacked'),
    ('random: crng init done', 'CRNG ready'),
    ('Freeing unused kernel image (initmem)', 'initcalls done, initmem freed'),
    ('Run /init', 'exec init'),
    ('Run /sbin/init', 'exec init'),
]


def load_map(path):
    syms = []
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) >= 3:
                try:
                    syms.append((int(p[0], 16), p[2]))
                except ValueError:
                    pass
    syms.sort()
    return [a for a, _ in syms], [n for _, n in syms]


def resolve(tok, addrs, names):
    """'0xffffffff81234560' or 'name+0x0/0x10' -> symbol name."""
    if not tok.startswith('0x'):
        return tok.split('+')[0]
    if not addrs:
        return tok
    a = int(tok, 16)
    i = bisect.bisect_right(addrs, a) - 1
    if i < 0:
        return tok
    off = a - addrs[i]
    return names[i] if off == 0 else '%s+0x%x' % (names[i], off)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('log')
    ap.add_argument('--map', help='System.map of the booted kernel')
    ap.add_argument('--top', type=int, default=25)
    ap.add_argument('--oneline', action='store_true',
                    help='print only: raw and adjusted time to "Run init" in ms')
    args = ap.parse_args()

    addrs, names = load_map(args.map) if args.map else ([], [])

    # With "quiet" the console shows only a few lines live; the complete log is
    # the /dev/kmsg dump the test init prints between QTB-DMESG-BEGIN/END. Use
    # the dump when there is one (otherwise the same record would be seen twice
    # and out of order), else every timestamped line.
    live, dump = [], []
    in_dump = False
    init_line = done_line = None
    with open(args.log, errors='replace') as f:
        for raw in f:
            raw = STAMP.sub('', raw.rstrip('\r\n'))
            if raw.startswith('QTB-INIT'):
                init_line = raw
            elif raw.startswith('QTB-DONE'):
                done_line = raw
            elif raw.startswith('QTB-DMESG-BEGIN'):
                in_dump = True
            elif raw.startswith('QTB-DMESG-END'):
                in_dump = False
            m = TS.match(raw)
            if m:
                (dump if in_dump else live).append((float(m.group(1)), m.group(2)))
    lines = dump if dump else live

    if init_line and not args.oneline:
        print(init_line)
    if done_line and not args.oneline:
        print(done_line)
    if not lines:
        print('no timestamped kernel messages found', file=sys.stderr)
        return 1

    if not args.oneline:
        print('\n== milestones (guest clock, seconds) ==')
        seen = set()
        for t, msg in lines:
            for needle, label in MILESTONES:
                if needle in msg and needle not in seen:
                    seen.add(needle)
                    print('  %10.6f  %-34s | %s' % (t, label, msg[:80]))

    # ---- QEMU-only calibration windows -------------------------------------------
    # These exist only on a "PC" platform (QEMU q35). A Xen PVH domU has no
    # IO-APIC/PIT and uses the Xen PV clockevent, so neither path runs there.
    def first(needle, after=0.0):
        for t, msg in lines:
            if t >= after and needle in msg:
                return t
        return None

    def nxt(t0):
        for t, _ in lines:
            if t > t0:
                return t
        return None

    windows = []
    a = first('Calibrating APIC timer')          # needs apic=verbose
    b = first('smpboot: CPU0:')
    if a is not None and b is not None and b > a:
        windows.append(('LAPIC timer calibration (QEMU only; Xen uses its PV clockevent)', a, b))
    a = first('..TIMER: vector=')
    if a is not None and nxt(a) is not None:
        windows.append(('IO-APIC timer check (QEMU only; no IO-APIC in a PVH domU)', a, nxt(a)))
    t_init = first('Run /init') or first('Run /sbin/init')
    if t_init is not None:
        art = sum(e - s_ for _, s_, e in windows)
        if args.oneline:
            print('run_init_raw_ms=%.3f qemu_only_ms=%.3f run_init_adjusted_ms=%.3f'
                  % (t_init * 1e3, art * 1e3, (t_init - art) * 1e3))
            return 0
        print('\n== time to "Run init" (guest clock) ==')
        print('  raw                                   %9.3f ms' % (t_init * 1e3))
        for label, s_, e in windows:
            print('  - %-70s %9.3f ms' % (label, (e - s_) * 1e3))
        print('  adjusted (raw minus QEMU-only windows) %8.3f ms' % ((t_init - art) * 1e3))

    # ---- initcalls ---------------------------------------------------------------
    # Duration = difference of the two printk timestamps (sched_clock, TSC based,
    # valid from the start). The "after N usecs" value printed by the kernel is
    # ktime based and is quantised to one jiffy until the clocksource switch at
    # fs_initcall level, so it is shown only as a cross-check.
    pending = {}
    calls = []
    for t, msg in lines:
        m = CALL.match(msg)
        if m:
            pending[m.group(1)] = t
            continue
        m = RET.match(msg)
        if m:
            t0 = pending.pop(m.group(1), None)
            dur = (t - t0) * 1e6 if t0 is not None else float(m.group(3))
            calls.append((dur, resolve(m.group(1), addrs, names), int(m.group(2)), int(m.group(3))))
    if not calls:
        print('\n(no initcall_debug records in this log)')
        return 0

    total = sum(c[0] for c in calls)
    print('\n== initcalls: %d recorded, sum of durations %.3f ms ==' % (len(calls), total / 1000.0))
    print('   (from printk timestamps; includes ~10 us of initcall_debug printk overhead each)')
    print('   %10s  %6s  %-40s %8s  %s' % ('usecs', 'share', 'initcall', 'returned', 'kernel-reported usecs'))
    for dur, name, rc, kus in sorted(calls, reverse=True)[:args.top]:
        print('   %10.0f  %5.1f%%  %-40s %8d  %d' % (dur, 100.0 * dur / total if total else 0, name, rc, kus))
    small = sum(1 for c in calls if c[0] < 20)
    print('   ... %d of %d initcalls took < 20 us' % (small, len(calls)))
    return 0


if __name__ == '__main__':
    sys.exit(main())
