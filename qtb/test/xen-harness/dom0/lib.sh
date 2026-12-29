# shellcheck shell=dash
# Bench library for dom0-side scripts (busybox sh).  Sourced by main.sh and
# available to user test scripts.
#
# Variables come from /bench/run.env (written by run.sh):
#   GUEST_NAME GUEST_TYPE GUEST_MEM GUEST_VCPUS GUEST_KERNEL GUEST_INITRD
#   GUEST_CMDLINE GUEST_DISK GUEST_DISK_MODE GUEST_UUID DEFAULT_USER
#   QUBES (1 = start qubesdb-daemon + qrexec-daemon like qubesd does)
#   QREXEC_TIMEOUT (seconds), VCHAN_PING (1 = run the raw vchan test)

export PATH=/usr/lib/xen-4.17/bin:/usr/sbin:/usr/bin:/sbin:/bin
BLOG=/var/log/bench

mark() { bt mark "$@"; }
say()  { echo "dom0: $*"; }

# Every "bt mark"/"bt follow" event is also appended to $BT_EVENT_FILE, so
# intervals can be computed afterwards (dom0 monotonic clock).
export BT_EVENT_FILE=/run/bench/marks
mark_save() { bt mark "$@"; }      # kept as a separate name for readability
mark_get()  { sed -n "s/^@@EVENT $1 mono=\([0-9.]*\).*/\1/p" "$BT_EVENT_FILE" 2>/dev/null | tail -1; }
# t_between A B -> seconds between two recorded events
t_between() { awk -v a="$(mark_get "$1")" -v b="$(mark_get "$2")" 'BEGIN { if (a == "" || b == "") print "n/a"; else printf "%.3f", b - a }'; }

guest_write_cfg() {
    local cfg=/run/bench/$GUEST_NAME.cfg
    {
        echo "name = \"$GUEST_NAME\""
        echo "type = \"$GUEST_TYPE\""
        echo "uuid = \"$GUEST_UUID\""
        echo "kernel = \"$GUEST_KERNEL\""
        [ -n "$GUEST_INITRD" ] && echo "ramdisk = \"$GUEST_INITRD\""
        echo "cmdline = \"$GUEST_CMDLINE\""
        echo "memory = $GUEST_MEM"
        echo "vcpus = $GUEST_VCPUS"
        [ -n "$GUEST_DISK" ] && echo "disk = [ 'format=raw, vdev=xvda, access=${GUEST_DISK_MODE:-ro}, target=$GUEST_DISK' ]"
        # Defaults; each can be overridden with --cfg-extra 'key = value'.
        cfg_default() { case "$GUEST_CFG_EXTRA" in *"$1 ="*|*"$1="*) ;; *) echo "$1 = $2" ;; esac; }
        cfg_default on_poweroff '"destroy"'
        cfg_default on_reboot '"destroy"'
        cfg_default on_crash '"destroy"'
        # Qubes (templates/libvirt/xen.xml) runs Linux qubes with
        # <timer name="tsc" mode="native"/>.  Without it Xen emulates RDTSC
        # here (the emulated host has no "safe" TSC): tens of thousands of
        # extra VM exits per guest boot.
        cfg_default tsc_mode '"native"'
        [ -n "$GUEST_CFG_EXTRA" ] && printf '%s\n' "$GUEST_CFG_EXTRA"
    } > "$cfg"
    cp "$cfg" $BLOG/
    echo "$cfg"
}

# Write the QubesDB entries qubesd's create_qdb_entries() writes for an AppVM
# without a netvm (values are bench placeholders), plus the caller's --qdb
# entries.  One qubesdb-write invocation: process start-up is expensive under
# emulation and qubesd also uses a single connection.
guest_write_qdb() {
    set -- \
        /name "$GUEST_NAME" \
        /type AppVM \
        /default-user "$DEFAULT_USER" \
        /qubes-vm-updateable False \
        /qubes-vm-persistence rw-only \
        /qubes-debug-mode 0 \
        /qubes-base-template bench-template \
        /qubes-random-seed "$(head -c 64 /dev/urandom | base64 | tr -d '\n')" \
        /qubes-timezone UTC \
        /qubes-block-devices '' \
        /qubes-usb-devices '' \
        /qubes-gui-domain-xid 0
    if [ -s /bench/qdb-extra ]; then
        # lines: "<path> <value...>"
        while read -r k v; do
            [ -n "$k" ] && set -- "$@" "$k" "$v"
        done < /bench/qdb-extra
    fi
    qubesdb-write -d "$GUEST_NAME" "$@"
}

# guest_start: create the domain paused, start the per-domain dom0 daemons
# in the order qubesd uses (qubesdb -> unpause -> qrexec-daemon), record
# timing marks.  Returns non-zero if the domain could not be created.
guest_start() {
    local cfg; cfg=$(guest_write_cfg)
    say "xl config:"; sed 's/^/dom0:   /' "$cfg"

    mark_save xl-create-issued
    if ! xl -v create -p "$cfg" > $BLOG/xl-create.log 2>&1; then
        say "xl create FAILED:"; tail -40 $BLOG/xl-create.log
        return 1
    fi
    mark_save xl-create-returned "(domain built, paused)"
    GUEST_DOMID=$(xl domid "$GUEST_NAME")
    say "domain $GUEST_NAME has domid $GUEST_DOMID"

    # Stream the guest console (xenconsoled's log file) to our console with
    # dom0 timestamps; produces "@@EVENT first-output:guest-<name>.log".
    bt follow G "/var/log/xen/console/guest-$GUEST_NAME.log" &
    echo $! > /run/bench/follow.pid

    if [ "$VCHAN_PING" = 1 ]; then
        vchan-ping server "$GUEST_DOMID" 4321 > $BLOG/vchan-ping-server.log 2>&1 &
    fi

    if [ "$QUBES" = 1 ]; then
        # qubesd: start_qubesdb() then create_qdb_entries(), domain still paused
        if qubesdb-daemon "$GUEST_DOMID" "$GUEST_NAME"; then
            mark_save qubesdb-daemon-started
            guest_write_qdb
        else
            say "qubesdb-daemon FAILED rc=$?"
        fi
    fi

    xl unpause "$GUEST_NAME"
    mark_save guest-unpaused

    if [ "$QUBES" = 1 ]; then
        # qubesd: start_qrexec_daemon(): "-u UUID -- XID NAME DEFAULT_USER" with
        # QREXEC_STARTUP_TIMEOUT; the foreground process exits 0 once the
        # agent's vchan handshake is done, 3 on timeout.  "-q" is dropped
        # (qubesd only drops it for debug VMs) so progress shows in the log.
        # "-p" replaces /usr/bin/qrexec-policy-exec with the allow-all stub.
        QREXEC_STARTUP_TIMEOUT="$QREXEC_TIMEOUT" qrexec-daemon \
            -p /usr/bin/qrexec-policy-stub -u "$GUEST_UUID" -- \
            "$GUEST_DOMID" "$GUEST_NAME" "$DEFAULT_USER" 2> $BLOG/qrexec-daemon-start.log
        local rc=$?
        if [ $rc = 0 ]; then
            mark_save qrexec-connected
        else
            mark_save qrexec-FAILED "rc=$rc"
            sed 's/^/dom0:   /' $BLOG/qrexec-daemon-start.log
            return 2
        fi
    fi
    return 0
}

# Wait until the guest console log contains a regex (ERE); $2 = timeout s.
guest_wait_console() {
    local i=0 max=$(( ${2:-60} * 10 ))
    while ! grep -qE "$1" "/var/log/xen/console/guest-$GUEST_NAME.log" 2>/dev/null; do
        i=$((i + 1)); [ $i -gt $max ] && return 1
        usleep 100000
    done
}

# qrun USER 'command'  -> run a command in the guest over qrexec
qrun() { local u="$1"; shift; qrexec-client -d "$GUEST_NAME" "$u:$*"; }

guest_timing_summary() {
    local c="first-output:guest-$GUEST_NAME.log"
    echo "@@TIMING (dom0 monotonic clock, seconds)"
    echo "@@TIMING xl-create-issued -> xl-create-returned   : $(t_between xl-create-issued xl-create-returned)"
    echo "@@TIMING xl-create-issued -> guest-unpaused       : $(t_between xl-create-issued guest-unpaused)"
    echo "@@TIMING guest-unpaused   -> first console output : $(t_between guest-unpaused "$c")"
    echo "@@TIMING guest-unpaused   -> qrexec-connected     : $(t_between guest-unpaused qrexec-connected)"
    echo "@@TIMING xl-create-issued -> first console output : $(t_between xl-create-issued "$c")"
    echo "@@TIMING xl-create-issued -> qrexec-connected     : $(t_between xl-create-issued qrexec-connected)"
}

# Collect everything interesting into $BLOG and, if a results disk is
# attached (first SCSI/virtio disk, see run.sh), tar it onto the raw device.
bench_collect() {
    xl list > $BLOG/xl-list.txt 2>&1
    xl info > $BLOG/xl-info.txt 2>&1
    xl dmesg > $BLOG/xl-dmesg.txt 2>&1
    xenstore-ls -f / > $BLOG/xenstore.txt 2>&1
    dmesg > $BLOG/dom0-dmesg.txt 2>&1
    cp -r /var/log/xen $BLOG/ 2>/dev/null
    cp -r /var/log/qubes $BLOG/ 2>/dev/null
    cp "$BT_EVENT_FILE" $BLOG/marks.txt 2>/dev/null
    if [ -n "$RESULTS_DEV" ] && [ -b "$RESULTS_DEV" ]; then
        tar -C /var/log -cf "$RESULTS_DEV" bench 2>/dev/null && say "logs written to $RESULTS_DEV"
        sync
    fi
}
