# shellcheck shell=sh
# Common part of the stand-ins. TEST ONLY: installed in the test root as
# /usr/lib/qtb-test/lib.sh, never in an image.
#
# Behaviour is steered by /etc/qtb-test/scenario (sh assignments, all optional):
#   AGENT_DIE_AFTER=S    the first qrexec-agent exits with status 9 after S s
#   QDB_MODE=ok|hang|fail
#   QDB_READ_MODE=ok|hang|absent|fail   what qubesdb-read does (at activation)
#   QDB_LAYOUT_NOW=VALUE /keyboard-layout as qubesdb-read reports it (default:
#                        the value in qdb.txt, i.e. unchanged since boot)
#   GUI_STARTED_DELAY=S  write "started" S seconds after the X server began
#                        to accept clients (default: at once)
#   GUI_CONNECT=S        write "connected" S seconds after the ready file
#                        appeared (default: never)
#   GUI_FLAP=1           2 s after "connected", write "started" again
#   GUI_DIE_AFTER=S      kill the X server S seconds after the ready file
#   GUI_STAYS=1          the agent outlives its X server, as the real one does
#                        while it waits for a GUI daemon (default: exits)
#   SOCKS_DIE_AFTER=S    the first qtb-socks exits with status 3 after S s
#   INSPECT=0            do not run the inspector
#   AFTER_INSPECT=...    what the inspector does when it is done (see inspect)
T=/usr/lib/qtb-test
# The hardening sysctls of DESIGN.md section 3, for the stand-ins that look.
# shellcheck disable=SC2034
SYSCTLS="fs/protected_symlinks fs/protected_hardlinks fs/protected_regular fs/protected_fifos kernel/kptr_restrict kernel/dmesg_restrict net/core/bpf_jit_harden"
# shellcheck disable=SC1091
[ -r /etc/qtb-test/scenario ] && . /etc/qtb-test/scenario

# say TEXT: one "T ..." line for the test log. Root writes to the console;
# the others write to stdout, which qtb-init connected to a log file that the
# inspector copies to the console later.
say() {
    if [ "$(id -u)" = 0 ]; then echo "T $*" >> /dev/console; else echo "T $*"; fi
}

# report_id NAME [ARG...]: who am I, as started by qtb-init.
report_id() {
    name=$1; shift
    say "id $name $("$T/tprobe" id) args=[$*]"
}

# count_start FILE: number of times this stand-in was started (1, 2, ...).
count_start() {
    n=$(cat "$1" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$1"; echo "$n"
}
