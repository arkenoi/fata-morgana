#!/usr/bin/env python3
"""agg.py DIR...  -  median / min / max over DIR/run*/result.json (runs that
were started one by one with --outdir instead of --repeat)."""
import glob
import json
import os
import statistics
import sys

KEYS = ["t_window_mapped", "t_first_chrome_paint", "t_first_content_paint", "t_settled",
        "cpu_at_first_chrome_paint", "cpu_total_at_idle", "nprocs_at_idle", "pss_total_kb_at_idle",
        "other_cpu_load_cores_during_startup"]
for d in sys.argv[1:]:
    # tbprobe.py --outdir X writes to X/<label>/result.json
    rs = [json.load(open(p)) for p in sorted(glob.glob(os.path.join(d, "run*", "result.json")) +
                                             glob.glob(os.path.join(d, "run*", "*", "result.json")))]
    print("%s  n=%d" % (os.path.basename(d.rstrip("/")), len(rs)))
    for k in KEYS:
        v = [r[k] for r in rs if r.get(k) is not None]
        if v:
            print("   %-38s median %-9s min %-9s max %-9s (n=%d)" % (
                k, round(statistics.median(v), 3), min(v), max(v), len(v)))
