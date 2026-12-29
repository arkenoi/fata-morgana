#!/bin/bash
# run.sh -- time the guest's userland from the real image, natively, and
# write the tables (README.md: what is real, what is replaced, what is not
# measured at all).
#
#   sudo ./run.sh                 everything: build, all series, report (~1 h)
#   sudo ./run.sh --quick         one run per variant, to see that it works
#   sudo ./run.sh start rule ...  only these series (disk start rule hit memory
#                                 audio restart end)
#
# Works on private copies of $QTB_BUILD/out/qtb-root{,-lean}.img in
# $QTB_BUILD/native/img, so that a build during the runs does not matter. They
# are made again if the manifests in out/ are not those of the copies, or if
# QTB_FRESH=1.
# Results: $QTB_BUILD/native/results/{results.json,results.md,<series>/}. Those
# of other images are never mixed in: with new copies the old directory
# becomes results-<first 8 digits of the old default image's SHA-256>.
#
# The guest runs on CPUs $QTB_NATIVE_CPUS (default 2,3), the harness and the
# stand-in for the tor qube on $QTB_NATIVE_HARNESS_CPUS (default 0,1).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${QTB_BUILD:=$HOME/.cache/qtb-build}"
export QTB_BUILD PYTHONDONTWRITEBYTECODE=1
OUT="$QTB_BUILD/native"
runs=()
series=()
for a in "$@"; do
    case "$a" in
        --quick) runs=(--runs 1) ;;
        start|rule|hit|memory|audio|restart|end|disk) series+=("$a") ;;
        *) echo "usage: run.sh [--quick] [start|rule|hit|memory|audio|restart|end|disk]..." >&2; exit 2 ;;
    esac
done
[ "${#series[@]}" -gt 0 ] || series=(disk start rule hit memory audio restart end)

[ "$(id -u)" = 0 ] || { echo "run.sh: must run as root (mounts, namespaces, cgroups)" >&2; exit 1; }
for tool in gcc losetup python3 xdotool; do
    command -v "$tool" > /dev/null || { echo "run.sh: $tool not found" >&2; exit 1; }
done
grep -qw erofs /proc/filesystems || { echo "run.sh: this kernel has no erofs" >&2; exit 1; }

"$HERE/build.sh"
stale="${QTB_FRESH:-0}"
for name in qtb-root.img qtb-root-lean.img; do
    [ -f "$OUT/img/$name" ] && cmp -s "$QTB_BUILD/out/$name.manifest" "$OUT/img/$name.manifest" || stale=1
done
if [ "$stale" = 1 ]; then
    if [ -d "$OUT/results" ] && [ -f "$OUT/img/SHA256SUMS" ]; then
        old="$OUT/results-$(head -c 8 "$OUT/img/SHA256SUMS")"
        [ ! -e "$old" ] || old="$old-$(date +%Y%m%d-%H%M%S)"
        mv "$OUT/results" "$old"
        echo "run.sh: the results so far belong to other images, now in $old"
    fi
    echo "run.sh: copying the images"
    mkdir -p "$OUT/img"
    for name in qtb-root.img qtb-root-lean.img; do
        cp "$QTB_BUILD/out/$name" "$QTB_BUILD/out/$name.manifest" "$OUT/img/"
    done
fi
mkdir -p "$OUT/results"
(cd "$OUT/img" && sha256sum qtb-root.img qtb-root-lean.img) > "$OUT/img/SHA256SUMS"

# What the numbers belong to.
python3 - "$OUT" <<'EOP'
import json, os, sys, time
out = sys.argv[1]
images = dict(reversed(line.split()) for line in open(out + "/img/SHA256SUMS"))
cpu = [l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")]
with open(out + "/results/conditions.json", "w") as f:
    json.dump({"written": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "images": images,
               "kernel": os.uname().release, "cpu": cpu[0], "cpus": len(cpu),
               "guest_cpus": os.environ.get("QTB_NATIVE_CPUS", "2,3"),
               "harness_cpus": os.environ.get("QTB_NATIVE_HARNESS_CPUS", "0,1")}, f, indent=1)
EOP

status=0
for s in "${series[@]}"; do
    python3 "$HERE/measure.py" "$s" "${runs[@]}" --pictures || status=1
done
(cd "$OUT/img" && sha256sum --quiet -c SHA256SUMS) || { echo "run.sh: an image changed during the runs" >&2; status=1; }
python3 "$HERE/report.py"
exit "$status"
