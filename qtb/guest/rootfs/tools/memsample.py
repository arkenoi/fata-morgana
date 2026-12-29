#!/usr/bin/env python3
"""
memsample.py - one memory sample of a running browser, as a JSON line.

  memsample.py LABEL >> samples.jsonl
  memsample.py --mark LABEL >> samples.jsonl

Run from a "tbrun.py --after" script: the browser's process cgroup is taken
from QTB_CG, its memory cgroup (if the run has one) from QTB_MEMCG.  The
module is also imported by tbrun.py, which takes its own sample when the
browser sits idle.  With --mark only the label and the time are written (a
cheap way to note when something was done).  "t_mono" is CLOCK_MONOTONIC,
the clock the SOCKS stubs stamp their log lines with.

What a sample holds:

  nprocs, pss_kb, pss_anon_kb, pss_file_kb, pss_shmem_kb, rss_kb
      sums over /proc/PID/smaps_rollup of every process in the cgroup
  memcg (only with a memory cgroup, version 1 controller)
      usage_kb, max_usage_kb   charged now and at the peak: anonymous
                               memory, tmpfs and shared memory, and the page
                               cache the browser's own reads filled
      limit_kb                 the limit, absent if there is none
      failcnt                  how often an allocation hit the limit and had
                               to wait for reclaim
      oom_kill                 processes the kernel killed for the limit
      rss_kb, cache_kb, shmem_kb, mapped_file_kb, inactive_file_kb,
      active_file_kb, pgmajfault, workingset_refault_file
                               from memory.stat (hierarchical totals); the
                               last two rise when file pages that were
                               dropped have to be read again

Standard library only.
"""
import json
import os
import sys
import time

PSS_KEYS = ("Pss", "Pss_Anon", "Pss_File", "Pss_Shmem", "Rss")
STAT_BYTES = ("rss", "cache", "shmem", "mapped_file", "inactive_file", "active_file")
STAT_COUNTS = ("pgmajfault", "workingset_refault_file")
# memory.limit_in_bytes of a cgroup without a limit: the largest page-aligned value
NO_LIMIT = 0x7FFFFFFFFFFFF000


def cg_procs(cg):
    try:
        with open(cg + "/cgroup.procs") as f:
            return [int(x) for x in f.read().split()]
    except OSError:
        return []


def smaps_rollup(pid):
    """The "kB" fields of /proc/PID/smaps_rollup, or None if the process is gone."""
    out = {}
    try:
        with open("/proc/%d/smaps_rollup" % pid) as f:
            for line in f:
                parts = line.split()
                if len(parts) == 3 and parts[2] == "kB":
                    out[parts[0].rstrip(":")] = int(parts[1])
    except OSError:
        return None
    return out


def proc_kind(pid):
    """'firefox.real' for the parent, 'content:<type>' for children, else argv[0]."""
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            argv = [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return "?"
    if not argv:
        return "?"
    if "-contentproc" in argv:
        return "content:" + argv[-1]
    # children of the fork server rewrite argv to "<name> <id> <type>"
    words = argv[0].split()
    if len(argv) == 1 and len(words) >= 3 and words[-2].isdigit():
        return "content:%s(forked)" % words[-1]
    return os.path.basename(argv[0])


def browser_procs(cg):
    """
    The processes of the cgroup without the sound server, which a page's
    first sound starts and which waits 20 s for another client when the
    browser has ended.  The guest does not wait for it either.
    """
    return [p for p in cg_procs(cg) if proc_kind(p) != "pulseaudio"]


def pss(cg):
    """(per-process list, totals in kB) of the processes in the cgroup."""
    plist = []
    total = dict.fromkeys(PSS_KEYS, 0)
    for p in cg_procs(cg):
        sm = smaps_rollup(p)
        if not sm:
            continue
        plist.append({"pid": p, "kind": proc_kind(p), **{k: sm.get(k, 0) for k in PSS_KEYS}})
        for k in PSS_KEYS:
            total[k] += sm.get(k, 0)
    return plist, total


def read_int(path):
    with open(path) as f:
        return int(f.read().split()[0])


def memcg_stats(memcg):
    """The fields described above, from a version 1 memory cgroup."""
    out = {"usage_kb": read_int(memcg + "/memory.usage_in_bytes") // 1024,
           "max_usage_kb": read_int(memcg + "/memory.max_usage_in_bytes") // 1024,
           "failcnt": read_int(memcg + "/memory.failcnt")}
    limit = read_int(memcg + "/memory.limit_in_bytes")
    if limit < NO_LIMIT:
        out["limit_kb"] = limit // 1024
    with open(memcg + "/memory.oom_control") as f:
        for line in f:
            k, _, v = line.partition(" ")
            if k == "oom_kill":
                out["oom_kill"] = int(v)
    with open(memcg + "/memory.stat") as f:
        for line in f:
            k, _, v = line.partition(" ")
            if k.startswith("total_"):
                k = k[len("total_"):]
                if k in STAT_BYTES:
                    out[k + "_kb"] = int(v) // 1024
                elif k in STAT_COUNTS:
                    out[k] = int(v)
    return out


def sample(cg, memcg):
    """One sample as a dictionary (without the per-process list)."""
    plist, total = pss(cg)
    out = {"nprocs": len(plist), "pss_kb": total["Pss"], "pss_anon_kb": total["Pss_Anon"],
           "pss_file_kb": total["Pss_File"], "pss_shmem_kb": total["Pss_Shmem"], "rss_kb": total["Rss"]}
    if memcg:
        out["memcg"] = memcg_stats(memcg)
    return out


def main():
    args = sys.argv[1:]
    mark = args[:1] == ["--mark"]
    if mark:
        args = args[1:]
    if len(args) != 1:
        sys.exit(__doc__)
    rec = {"label": args[0], "t_mono": round(time.monotonic(), 3)}
    if mark:
        rec["mark"] = True
    else:
        cg = os.environ.get("QTB_CG")
        if not cg:
            sys.exit("memsample.py: QTB_CG is not set (run from a tbrun.py --after script)")
        rec.update(sample(cg, os.environ.get("QTB_MEMCG")))
    print(json.dumps(rec, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
