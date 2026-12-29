#!/bin/bash
# Xen test bench: QEMU (TCG) -> Xen 4.17 -> PV dom0 -> PVH (or PV) guest,
# with the real Qubes qubesdb + qrexec daemons on both sides.
#
#   run.sh build
#       (Re)build whatever is missing: kernel, Qubes agents, initramfs images.
#       With WITH_QEMU=1 also the patched QEMU for the experimental
#       "--paging hap" mode (build-qemu.sh; needs network).  The other modes
#       rebuild everything except QEMU on demand.
#
#   run.sh selftest [common options]
#       Boot the bench's own guest and run dom0/tests/selftest.sh (raw vchan,
#       qubesdb, qrexec in both directions).  On success writes
#       $HARNESS/READY containing the path of this script.
#
#   run.sh dom0 [common options]
#       Boot to dom0 only, print "xl list"/"xl info", power off.
#
#   run.sh guest --kernel K [--initrd I] [--disk IMG] [--disk-rw]
#                [--cmdline "..."] [--mem MB] [--vcpus N] [--type pvh|pv]
#                [--name NAME] [--user USER] [--no-qubes] [--vchan-ping]
#                [--pre dom0-script.sh] [--test dom0-script.sh]
#                [--file HOSTPATH:DOM0PATH]...
#                [--qdb "/path value"]... [--cfg-extra 'xl cfg line']...
#                [common options]
#       Boot an arbitrary guest.  K may be a bzImage or an ELF vmlinux with
#       the Xen PVH note.  --test is a busybox-sh script sourced in dom0 after
#       the guest was started (and, unless --no-qubes, after qrexec-agent
#       connected); dom0/lib.sh functions (qrun, guest_wait_console, mark_save,
#       ...) are available; its exit status becomes run.sh's exit status
#       (124 = host timeout, 125 = bench died without reporting, 96 = Xen
#       reported a guest crash although the test passed).
#       Without --test the bench waits --linger seconds and powers off.
#       --pre is a script sourced before the guest is created, for what has
#       to exist in dom0 when the guest starts (an X server, services the
#       guest calls at once).  Variables it sets are seen by the --test
#       script; if it fails (its last command, or "return N"), no guest is
#       started and the run fails.
#
# Common options:
#       --out DIR             result directory (default $RUNS/<timestamp>-<mode>)
#       --timeout S           host-side limit for the whole QEMU run (default 900)
#       --qrexec-timeout S    QREXEC_STARTUP_TIMEOUT for qrexec-daemon (default 300)
#       --linger S            keep the guest running S seconds after the test (default 0)
#       --smp N               QEMU CPUs (default $QEMU_SMP or 2)
#       --paging shadow|hap   guest paging mode (default shadow; hap is
#                             experimental and needs ./build-qemu.sh)
#       --quiet               do not echo the serial log to stdout
#       --dom0-layer FILE     append FILE (a newc cpio archive, optionally
#                             gzip-compressed) to dom0's initramfs, after the
#                             base image and before the per-run files, so it
#                             can add to dom0 or replace files of the base
#                             image.  May be repeated; later layers win.  dom0
#                             gets more memory for every layer (see DOM0_MEM).
#                             Not available in selftest mode.  test/e2e builds
#                             layers with a GUI stack and with release4.3
#                             Qubes daemons.
#
# Results in DIR:
#       serial.log            everything from the emulated COM1, host-timestamped
#       guest-console.log     the guest's console (hvc0), dom0-timestamped
#       dom0.log / xen.log    the rest, split by origin
#       events.txt            @@EVENT lines: host wall clock + dom0 clock
#       summary.txt           the timings asked for (xl create issued, first
#                             guest console output, qrexec-agent connected)
#       results/bench/...     xl -v log, xenstore dump, qrexec/qubesdb logs,
#                             xenconsoled's raw guest log (from the results disk)
#
# Environment: see env.sh; plus QEMU_BIN, PAGING, QEMU_CPU, QEMU_SMP, TCG_THREAD, DOM0_MEM
# (MiB), DOM0_VCPUS, XEN_EXTRA (extra Xen command line), DOM0_EXTRA (extra dom0
# kernel command line), QEMU_EXTRA (extra QEMU arguments).
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$HERE_XH/lib-image.sh"

# Guest paging mode (README "HAP vs shadow"):
#   shadow  -cpu qemu64,+svm        default; stock QEMU (but README, "Guest kernel panics"),
#                                   but page-table-heavy guest work is slowed several-fold
#   hap     -cpu qemu64,+svm,+npt   EXPERIMENTAL; needs the QEMU from build-qemu.sh;
#                                   closer to real Qubes, but guests crashed intermittently
: "${PAGING:=shadow}"
[ "$PAGING" = auto ] && PAGING=shadow
HARNESS_QEMU="$HARNESS/qemu/bin/qemu-system-x86_64"
: "${QEMU_SMP:=2}"
: "${TCG_THREAD:=multi}"      # multi = one host thread per emulated CPU; single = round-robin
: "${DOM0_VCPUS:=1}"
: "${XEN_EXTRA:=}"
: "${DOM0_EXTRA:=}"

KIMG="$KTREE/arch/x86/boot/bzImage"
XEN="$HARNESS/xen"

do_build() {
    mkdir -p "$IMG" "$RUNS" "$HARNESS/logs"
    [ -f "$XEN" ] || zcat "$XEN_GZ" > "$XEN"            # QEMU's multiboot loader wants the ELF
    "$HERE_XH/build-kernel.sh"
    if [ ! -f "$STAGE/MANIFEST" ] || [ "$HERE_XH/build-qubes-agents.sh" -nt "$STAGE/MANIFEST" ] ||
       [ "$HERE_XH/patches/qrexec-agent-nopam-setuid.patch" -nt "$STAGE/MANIFEST" ]; then
        "$HERE_XH/build-qubes-agents.sh"
    fi
    local newest
    newest=$(find "$HERE_XH/dom0" "$HERE_XH/tools" "$HERE_XH/lib-image.sh" "$HERE_XH/mk-dom0-initramfs.sh" "$STAGE/MANIFEST" -type f -newer "$IMG/dom0-base.cpio.gz" 2>/dev/null | head -1 || true)
    if [ ! -f "$IMG/dom0-base.cpio.gz" ] || [ -n "$newest" ]; then "$HERE_XH/mk-dom0-initramfs.sh"; fi
    newest=$(find "$HERE_XH/guest" "$HERE_XH/tools" "$HERE_XH/lib-image.sh" "$HERE_XH/mk-guest-initramfs.sh" "$STAGE/MANIFEST" -type f -newer "$IMG/guest-bench.cpio.gz" 2>/dev/null | head -1 || true)
    if [ ! -f "$IMG/guest-bench.cpio.gz" ] || [ -n "$newest" ]; then "$HERE_XH/mk-guest-initramfs.sh"; fi
}

MODE="${1:-}"; [ $# -gt 0 ] && shift
case "$MODE" in
    build)
        do_build
        [ "${WITH_QEMU:-0}" != 1 ] || "$HERE_XH/build-qemu.sh"
        exit 0 ;;
    selftest|dom0|guest) ;;
    *) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac

# ---- option parsing ---------------------------------------------------------------
G_KERNEL="" G_INITRD="" G_DISK="" G_DISK_MODE=ro G_CMDLINE="" G_MEM=400 G_VCPUS=2
G_TYPE=pvh G_NAME=bench-guest G_USER=user QUBES=1 VCHAN_PING=0 TEST="" PRE=""
OUT="" TIMEOUT=900 QREXEC_TIMEOUT=300 LINGER=0 QUIET=""
FILES=() QDB=() CFG_EXTRA=() LAYERS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --kernel) G_KERNEL="$2"; shift 2 ;;
        --initrd) G_INITRD="$2"; shift 2 ;;
        --disk) G_DISK="$2"; shift 2 ;;
        --disk-rw) G_DISK_MODE=rw; shift ;;
        --cmdline) G_CMDLINE="$2"; shift 2 ;;
        --mem) G_MEM="$2"; shift 2 ;;
        --vcpus) G_VCPUS="$2"; shift 2 ;;
        --type) G_TYPE="$2"; shift 2 ;;
        --name) G_NAME="$2"; shift 2 ;;
        --user) G_USER="$2"; shift 2 ;;
        --no-qubes) QUBES=0; shift ;;
        --vchan-ping) VCHAN_PING=1; shift ;;
        --test) TEST="$2"; shift 2 ;;
        --pre) PRE="$2"; shift 2 ;;
        --file) FILES+=("$2"); shift 2 ;;
        --qdb) QDB+=("$2"); shift 2 ;;
        --cfg-extra) CFG_EXTRA+=("$2"); shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --timeout) TIMEOUT="$2"; shift 2 ;;
        --qrexec-timeout) QREXEC_TIMEOUT="$2"; shift 2 ;;
        --linger) LINGER="$2"; shift 2 ;;
        --smp) QEMU_SMP="$2"; shift 2 ;;
        --paging) PAGING="$2"; shift 2 ;;
        --quiet) QUIET=--quiet; shift ;;
        --dom0-layer) LAYERS+=("$2"); shift 2 ;;
        *) die "unknown option $1" ;;
    esac
done

do_build

case "$PAGING" in
    shadow) : "${QEMU_BIN:=$(command -v qemu-system-x86_64)}"
            : "${QEMU_CPU:=qemu64,+svm}" ;;
    hap)    # needs two TCG fixes; only the build-qemu.sh binary is known to have both
            if [ -z "${QEMU_BIN:-}" ]; then
                [ -x "$HARNESS_QEMU" ] || die "--paging hap needs the patched QEMU: run ./build-qemu.sh first"
                QEMU_BIN="$HARNESS_QEMU"
            fi
            log "WARNING: --paging hap is experimental: guests crashed intermittently under it (README, 'HAP vs shadow')"
            : "${QEMU_CPU:=qemu64,+svm,+npt}" ;;
    *) die "--paging must be shadow or hap" ;;
esac

NO_GUEST=0
case "$MODE" in
    selftest)
        G_KERNEL="${G_KERNEL:-$KIMG}"
        G_INITRD="${G_INITRD:-$IMG/guest-bench.cpio.gz}"
        # xen_privcmd.unrestricted: see README ("privcmd restriction"); Qubes
        # passes it to every VM via kernelopts_common.
        G_CMDLINE="${G_CMDLINE:-console=hvc0 earlyprintk=xenboot rdinit=/init xen_privcmd.unrestricted bench.vchanping}"
        VCHAN_PING=1
        TEST="${TEST:-$HERE_XH/dom0/tests/selftest.sh}"
        # The self-test certifies the base image; a layer could replace any part of it.
        [ "${#LAYERS[@]}" = 0 ] || die "--dom0-layer cannot be combined with selftest"
        ;;
    dom0) NO_GUEST=1; QUBES=0 ;;
    guest)
        [ -n "$G_KERNEL" ] || die "guest mode needs --kernel"
        G_CMDLINE="${G_CMDLINE:-console=hvc0 xen_privcmd.unrestricted}"
        if [ "$QUBES" = 1 ]; then
            case " $G_CMDLINE " in
                *" xen_privcmd.unrestricted "*|*" xen_privcmd.unrestricted=1 "*) ;;
                *) log "WARNING: guest cmdline lacks xen_privcmd.unrestricted; on kernels with the XSA-482 privcmd restriction (e.g. 6.18.71) Qubes vchan/qrexec will not work" ;;
            esac
        fi
        ;;
esac
for f in "$G_KERNEL" "$G_INITRD" "$G_DISK" "$TEST" "$PRE" "${LAYERS[@]:+${LAYERS[@]}}"; do
    [ -z "$f" ] || [ -f "$f" ] || die "no such file: $f"
done

OUT="${OUT:-$RUNS/$(date +%Y%m%d-%H%M%S)-$MODE}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

# ---- per-run overlay (second cpio appended to the dom0 initramfs) --------------------
OV="$OUT/overlay"
rm -rf "$OV"; mkdir -p "$OV/bench"
ovl_bytes=0
if [ "$NO_GUEST" = 0 ]; then
    cp -L "$G_KERNEL" "$OV/bench/guest-kernel"
    [ -z "$G_INITRD" ] || cp -L "$G_INITRD" "$OV/bench/guest-initrd"
fi
[ -z "$TEST" ] || install -m 0755 "$TEST" "$OV/bench/test.sh"
[ -z "$PRE" ] || install -m 0755 "$PRE" "$OV/bench/pre.sh"
for spec in "${FILES[@]:+${FILES[@]}}"; do
    src="${spec%%:*}"; dst="${spec#*:}"
    [ -f "$src" ] || die "--file: no such file $src"
    mkdir -p "$OV$(dirname "$dst")"; cp -L "$src" "$OV$dst"
done
: > "$OV/bench/qdb-extra"
for q in "${QDB[@]:+${QDB[@]}}"; do printf '%s\n' "$q" >> "$OV/bench/qdb-extra"; done
cfg_extra=""
for c in "${CFG_EXTRA[@]:+${CFG_EXTRA[@]}}"; do cfg_extra+="$c"$'\n'; done

GUEST_UUID="$(cat /proc/sys/kernel/random/uuid)"
# QEMU disk order: 1st = results (dom0 writes a tar onto it), 2nd = guest disk.
{
    printf 'NO_GUEST=%q\n' "$NO_GUEST"
    printf 'GUEST_NAME=%q\n' "$G_NAME"
    printf 'GUEST_TYPE=%q\n' "$G_TYPE"
    printf 'GUEST_UUID=%q\n' "$GUEST_UUID"
    printf 'GUEST_MEM=%q\n' "$G_MEM"
    printf 'GUEST_VCPUS=%q\n' "$G_VCPUS"
    printf 'GUEST_KERNEL=/bench/guest-kernel\n'
    printf 'GUEST_INITRD=%q\n' "$( [ -n "$G_INITRD" ] && echo /bench/guest-initrd )"
    printf 'GUEST_CMDLINE=%q\n' "$G_CMDLINE"
    printf 'GUEST_DISK=%q\n' "$( [ -n "$G_DISK" ] && echo /dev/sdb )"
    printf 'GUEST_DISK_MODE=%q\n' "$G_DISK_MODE"
    printf 'GUEST_CFG_EXTRA=%q\n' "$cfg_extra"
    printf 'DEFAULT_USER=%q\n' "$G_USER"
    printf 'QUBES=%q\n' "$QUBES"
    printf 'VCHAN_PING=%q\n' "$VCHAN_PING"
    printf 'QREXEC_TIMEOUT=%q\n' "$QREXEC_TIMEOUT"
    printf 'LINGER=%q\n' "$LINGER"
    printf 'RESULTS_DEV=/dev/sda\n'
} > "$OV/bench/run.env"
pack_cpio "$OV" "$OUT/overlay.cpio" none
# The kernel accepts concatenated initramfs archives, but an uncompressed
# cpio must start on a 4-byte boundary of the whole image: pad with NULs
# (the unpacker skips them in front of compressed archives too).  Order:
# base image, --dom0-layer archives, per-run files; later archives replace
# files of earlier ones.
cp "$IMG/dom0-base.cpio.gz" "$OUT/dom0-initramfs.img"
layer_bytes=0
for seg in "${LAYERS[@]:+${LAYERS[@]}}" "$OUT/overlay.cpio"; do
    img_bytes=$(stat -c %s "$OUT/dom0-initramfs.img")
    head -c $(( (4 - img_bytes % 4) % 4 )) /dev/zero >> "$OUT/dom0-initramfs.img"
    cat "$seg" >> "$OUT/dom0-initramfs.img"
    [ "$seg" = "$OUT/overlay.cpio" ] && continue
    # What a layer costs dom0: the packed copy while unpacking plus the files.
    seg_bytes=$(stat -c %s "$seg")
    if gzip -t "$seg" 2>/dev/null; then
        layer_bytes=$(( layer_bytes + seg_bytes + $(gzip -dc "$seg" | wc -c) ))
    else
        layer_bytes=$(( layer_bytes + 2 * seg_bytes ))
    fi
done
ovl_bytes=$(stat -c %s "$OUT/overlay.cpio")
rm -rf "$OV" "$OUT/overlay.cpio"

# ---- memory sizing --------------------------------------------------------------------
# dom0 holds its unpacked initramfs in RAM (plus the packed copy while unpacking).
# With layers it also runs what they bring (an X server, a GUI daemon, ...):
# a flat 192 MiB on top of their size.
layer_mem=0
[ "${#LAYERS[@]}" = 0 ] || layer_mem=$(( 192 + layer_bytes / 1048576 ))
: "${DOM0_MEM:=$(( 640 + ovl_bytes * 5 / 2 / 1048576 + layer_mem ))}"
if [ "$NO_GUEST" = 1 ]; then QEMU_MEM=$(( DOM0_MEM + 256 )); else QEMU_MEM=$(( DOM0_MEM + G_MEM + 320 )); fi

truncate -s 64M "$OUT/results.img"
# shellcheck disable=SC2054  # the commas belong to the options
QEMU=("$QEMU_BIN" -machine q35 -accel "tcg,thread=$TCG_THREAD" -cpu "$QEMU_CPU" -smp "$QEMU_SMP" -m "${QEMU_MEM}M"
      -display none -no-reboot -serial stdio -monitor none
      -kernel "$XEN"
      -append "console=com1 com1=115200,8n1 loglvl=all guest_loglvl=all noreboot dom0_mem=${DOM0_MEM}M,max:${DOM0_MEM}M dom0_max_vcpus=$DOM0_VCPUS $XEN_EXTRA"
      -initrd "$KIMG console=hvc0 earlyprintk=xen rdinit=/init $DOM0_EXTRA,$OUT/dom0-initramfs.img"
      -drive "file=$OUT/results.img,format=raw,if=none,id=res" -device ide-hd,drive=res,bus=ide.0)
if [ -n "$G_DISK" ]; then
    snap=on; [ "$G_DISK_MODE" = rw ] && snap=off
    # shellcheck disable=SC2054
    QEMU+=(-drive "file=$G_DISK,format=raw,if=none,id=gd,snapshot=$snap" -device ide-hd,drive=gd,bus=ide.1)
fi
# QEMU_EXTRA: extra QEMU arguments (word-split), e.g. "-d int -D /tmp/q.log"
# shellcheck disable=SC2206
[ -z "${QEMU_EXTRA:-}" ] || QEMU+=($QEMU_EXTRA)
printf '%q ' "${QEMU[@]}" > "$OUT/qemu-cmdline.txt"; echo >> "$OUT/qemu-cmdline.txt"

log "mode=$MODE out=$OUT"
log "qemu: $("$QEMU_BIN" --version | head -1 | sed 's/ (.*//') paging=$PAGING -cpu $QEMU_CPU -smp $QEMU_SMP -m ${QEMU_MEM}M (dom0 ${DOM0_MEM}M, guest ${G_MEM}M)"
{
    echo "qemu_bin=$QEMU_BIN"
    echo "qemu_version=$("$QEMU_BIN" --version | head -1)"
    echo "paging=$PAGING qemu_cpu=$QEMU_CPU qemu_smp=$QEMU_SMP tcg_thread=$TCG_THREAD qemu_mem=${QEMU_MEM}M dom0_mem=${DOM0_MEM}M dom0_vcpus=$DOM0_VCPUS"
    echo "guest: name=$G_NAME type=$G_TYPE mem=${G_MEM}M vcpus=$G_VCPUS qubes=$QUBES"
    echo "guest_kernel=$G_KERNEL"
    echo "guest_initrd=$G_INITRD"
    echo "guest_disk=$G_DISK ($G_DISK_MODE)"
    echo "guest_cmdline=$G_CMDLINE"
    echo "dom0_layers=${LAYERS[*]:+${LAYERS[*]}}"
    echo "host: $(nproc) cpus, loadavg $(cut -d' ' -f1-3 /proc/loadavg)"
} > "$OUT/conditions.txt"
set +e
$NICE python3 "$HERE_XH/qemu-run.py" --log "$OUT/serial.log" --timeout "$TIMEOUT" $QUIET -- "${QEMU[@]}"
rc=$?
set -e
rm -f "$OUT/dom0-initramfs.img"

# ---- post-processing ---------------------------------------------------------------------
mkdir -p "$OUT/results"
tar -xf "$OUT/results.img" -C "$OUT/results" 2>/dev/null || log "note: no log tarball on the results disk"
rm -f "$OUT/results.img"
python3 "$HERE_XH/summarize.py" "$OUT" "$G_NAME" > "$OUT/summary.txt" || true
cat "$OUT/summary.txt"
# A crashed guest is a failure even if the test script did not notice
# (exit status 96; ALLOW_GUEST_CRASH=1 turns this off).
if [ "$rc" = 0 ] && [ "${ALLOW_GUEST_CRASH:-0}" != 1 ] && grep -q '^!! GUEST CRASH' "$OUT/summary.txt"; then
    rc=96
fi
log "exit status $rc; logs in $OUT"

if [ "$MODE" = selftest ] && [ "$rc" = 0 ] && grep -q '@@SELFTEST PASS' "$OUT/serial.log"; then
    echo "$HERE_XH/run.sh" > "$HARNESS/READY"
    log "self-test passed: wrote $HARNESS/READY"
fi
exit "$rc"
