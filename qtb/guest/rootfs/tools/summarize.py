#!/usr/bin/env python3
"""
summarize.py - median and range of repeated tbrun.py runs.

  summarize.py [--metrics a,b,...] NAME=DIR [NAME=DIR ...]

Each DIR holds the output directories of the runs of one configuration
(DIR/<n>/result.json).  Prints one line per configuration: number of runs
and, per metric, "median [min-max]".  Times are seconds since the browser's
exec; CPU is the cgroup's CPU time (all browser processes) in seconds; PSS
and every metric whose name ends in "_kb" or "_bytes" are shown in MiB.  A
metric inside a nested result is named with dots ("memcg.max_usage_kb").

Standard library only.
"""
import argparse
import glob
import json
import statistics
import sys

DEFAULT = "t_window_mapped,t_first_chrome_paint,t_first_content_paint,cpu_at_first_chrome_paint," \
          "cpu_total_at_snapshot,other_load_cores"
SHORT = {"t_window_mapped": "window", "t_first_chrome_paint": "paint", "t_first_content_paint": "content",
         "cpu_at_first_chrome_paint": "cpu@paint", "cpu_total_at_snapshot": "cpu@idle",
         "other_load_cores": "otherload", "pss_kb": "PSS_MiB", "t_settled": "settled",
         "read_from_disk_bytes": "disk_MiB", "memcg.max_usage_kb": "peak_MiB", "memcg.usage_kb": "charged_MiB"}


def lookup(run, metric):
    """A result value by name; dots lead into nested dictionaries."""
    value = run
    for key in metric.split("."):
        value = value.get(key) if isinstance(value, dict) else None
    return value


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--metrics", default=DEFAULT)
    ap.add_argument("configs", nargs="+", metavar="NAME=DIR")
    a = ap.parse_args()
    metrics = a.metrics.split(",")
    print("%-22s %3s  %s" % ("configuration", "n", "  ".join("%-22s" % SHORT.get(m, m) for m in metrics)))
    for conf in a.configs:
        name, _, d = conf.partition("=")
        runs = []
        for path in sorted(glob.glob(glob.escape(d) + "/*/result.json")):
            with open(path) as f:
                runs.append(json.load(f))
        cells = []
        for m in metrics:
            vals = [lookup(r, m) for r in runs]
            vals = [v for v in vals if isinstance(v, (int, float))]
            if m.endswith("_kb"):
                vals = [v / 1024 for v in vals]
            elif m.endswith("_bytes"):
                vals = [v / 1048576 for v in vals]
            if vals:
                cells.append("%-22s" % ("%.2f [%.2f-%.2f]" % (statistics.median(vals), min(vals), max(vals))))
            else:
                cells.append("%-22s" % "-")
        print("%-22s %3d  %s" % (name, len(runs), "  ".join(cells)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
