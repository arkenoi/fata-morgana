#!/usr/bin/env python3
"""
memreport.py - tables for the runs of tests/memory-limit.sh.

  memreport.py steps DIR               memory after each step, median over runs
  memreport.py limits --tabs N NAME=DIR [...]   one line per configuration: did it work

DIR holds the output directories of the runs of one configuration
(DIR/<n>/ with result.json, memsamples.jsonl and socks.jsonl, as written by
"tbrun.py --after tools/open-tabs.sh").

"steps" prints, for "idle" and after each tab: processes, sum of Pss, and
from the memory cgroup what is charged in total, the anonymous memory, the
shared memory and tmpfs, and the page cache (MiB, median over the runs).

"limits" prints per configuration, over its runs:
  runs         number of runs
  tabs         how many of the tabs delivered the probe page's last report,
               "min-max of N" (the report is sent 3.5 s after the page has
               loaded; a tab that was killed or never finished does not)
  load_s       median seconds from Return to that report, over all tabs
  oom          processes killed by the kernel for the limit, in total
  alive        runs in which the browser was still running at the end
  peak_MiB     highest memory charged, median
  majfault     major page faults (file pages read again from the image
               after having been dropped), median
and a verdict: "ok" if every tab of every run reported and nothing was
killed, "FAILS" otherwise.

Standard library only.
"""
import glob
import json
import statistics
import sys


def load_run(d):
    """(result, samples by label, {tab number: seconds from Return to the last report})."""
    with open(d + "/result.json") as f:
        res = json.load(f)
    samples, go = {}, {}
    try:
        with open(d + "/memsamples.jsonl") as f:
            for line in f:
                rec = json.loads(line)
                if rec.get("mark"):
                    go[rec["label"]] = rec["t_mono"]
                else:
                    samples[rec["label"]] = rec
    except OSError:
        pass
    # the tabs load different sites, in order: the n-th site that reports is tab n
    late = {}
    try:
        with open(d + "/socks.jsonl") as f:
            for line in f:
                rec = json.loads(line)
                rep = rec.get("report")
                if isinstance(rep, dict) and rep.get("stage") == "late":
                    late.setdefault(rec.get("target"), rec["t_mono"])
    except OSError:
        pass
    times = {}
    for n, (_host, t) in enumerate(sorted(late.items(), key=lambda kv: kv[1]), 1):
        start = [g for g in go.values() if g <= t]
        if start:
            times[n] = t - max(start)
    return res, samples, times


def runs_of(d):
    return [load_run(p[:-len("/result.json")]) for p in sorted(glob.glob(glob.escape(d) + "/*/result.json"))]


def med(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def mib(kb):
    return "-" if kb is None else "%.0f" % (kb / 1024)


def cmd_steps(d):
    runs = runs_of(d)
    labels = []
    for _res, samples, _times in runs:
        for label in samples:
            if label not in labels:
                labels.append(label)
    print("%d run(s) in %s; MiB, median" % (len(runs), d))
    print("%-8s %6s %8s %9s %8s %8s %8s" % ("step", "procs", "Pss", "charged", "anon", "shmem", "cache"))
    for label in labels:
        rows = [samples[label] for _res, samples, _times in runs if label in samples]

        def cg(key):
            return med([r.get("memcg", {}).get(key) for r in rows])

        shmem, cache = cg("shmem_kb"), cg("cache_kb")
        print("%-8s %6.0f %8s %9s %8s %8s %8s" % (
            label, med([r["nprocs"] for r in rows]), mib(med([r["pss_kb"] for r in rows])),
            mib(cg("usage_kb")), mib(cg("rss_kb")), mib(shmem),
            mib(None if cache is None or shmem is None else cache - shmem)))
    return 0


def cmd_limits(configs, tabs):
    print("%-10s %4s %-10s %7s %4s %6s %9s %9s  %s" % (
        "config", "runs", "tabs", "load_s", "oom", "alive", "peak_MiB", "majfault", "verdict"))
    for conf in configs:
        name, _, d = conf.partition("=")
        runs = runs_of(d)
        reported, loads, ooms, alive, peaks, faults = [], [], 0, 0, [], []
        for res, _samples, times in runs:
            reported.append(len(times))
            loads += list(times.values())
            cg = res.get("memcg", {})
            ooms += cg.get("oom_kill", 0)
            peaks.append(cg.get("max_usage_kb"))
            faults.append(cg.get("pgmajfault"))
            if not res.get("exited_early") and res.get("nprocs"):
                alive += 1
        good = runs and min(reported) == tabs and ooms == 0 and alive == len(runs)
        load = med(loads)
        print("%-10s %4d %-10s %7s %4d %6d %9s %9s  %s" % (
            name, len(runs), "%d-%d of %d" % (min(reported, default=0), max(reported, default=0), tabs),
            "-" if load is None else "%.1f" % load, ooms, alive, mib(med(peaks)),
            "-" if med(faults) is None else "%.0f" % med(faults), "ok" if good else "FAILS"))
    return 0


def main():
    args = sys.argv[1:]
    if len(args) == 2 and args[0] == "steps":
        return cmd_steps(args[1])
    if len(args) >= 4 and args[0] == "limits" and args[1] == "--tabs" and args[2].isdigit():
        return cmd_limits(args[3:], int(args[2]))
    sys.exit(__doc__)


if __name__ == "__main__":
    sys.exit(main())
