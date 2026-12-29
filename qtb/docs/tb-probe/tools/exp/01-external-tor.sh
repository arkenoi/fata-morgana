#!/bin/bash
# Experiment 1: which environment variables make Tor Browser 16.0.4 skip its
# bundled tor and use an external SOCKS endpoint.  Each case is one browser
# start under Xvfb with the logging SOCKS server (and, where stated, the fake
# control port) from this directory.  Results: $TBPROBE_LOGS/e1-*/ .
#
# The two command-line URLs are fake v3-shaped .onion hosts served by the
# SOCKS logger's "canned" mode (plain HTTP; .onion is exempt from HTTPS-only),
# the page embeds an image from a third host: this shows first-party isolation
# in the SOCKS credentials.
set -u
T="$(cd "$(dirname "$0")/.." && pwd)"
P="python3 $T/tbprobe.py run"
A="http://$(printf 'a%.0s' {1..55})d.onion/"
B="http://$(printf 'b%.0s' {1..55})d.onion/"
C="http://$(printf 'c%.0s' {1..55})d.onion/img.png"
COMMON="--idle 0 --save-profile --socks-mode canned --socks-embed $C --arg $A --arg $B"
# writable copy made by setup.sh; follows TBPROBE_MOUNT like every other script
RW="${TBPROBE_MOUNT:-/opt/tbprobe}/rw/tor-browser/Browser"

# (a) no TOR_* variables at all: the browser launches its own tor (baseline)
$P --label e1a-default --socks both --settle 6 --idle 0 --save-profile --install "$RW" --no-profile-arg --home "$RW"

# (b) TOR_SKIP_LAUNCH=1, SOCKS on a non-default port, NO control port listening
$P --label e1b-skiplaunch-noctl --socks both --settle 25 $COMMON \
   --env TOR_SKIP_LAUNCH=1 --env TOR_SOCKS_HOST=127.0.0.1 --env TOR_SOCKS_PORT=@SOCKS_PORT@

# (c) TOR_SKIP_LAUNCH=1 + control port over TCP with a password
$P --label e1c-skiplaunch-ctl-tcp --socks both --control tcp --settle 6 $COMMON \
   --env TOR_SKIP_LAUNCH=1 --env TOR_SOCKS_HOST=127.0.0.1 --env TOR_SOCKS_PORT=@SOCKS_PORT@ \
   --env TOR_CONTROL_HOST=127.0.0.1 --env TOR_CONTROL_PORT=@CONTROL_PORT@ --env 'TOR_CONTROL_PASSWD="probe-secret"'

# (d) TOR_SKIP_LAUNCH=1 + control and SOCKS both over unix sockets, no password
$P --label e1d-skiplaunch-ctl-unix --socks both --control unix --settle 6 $COMMON \
   --env TOR_SKIP_LAUNCH=1 --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@ --env TOR_CONTROL_IPC_PATH=@CONTROL_UNIX@

# (e) TOR_PROVIDER=none + TCP SOCKS
$P --label e1e-none-tcp --socks both --settle 6 $COMMON \
   --env TOR_PROVIDER=none --env TOR_SOCKS_HOST=127.0.0.1 --env TOR_SOCKS_PORT=@SOCKS_PORT@

# (f) TOR_PROVIDER=none + unix-socket SOCKS
$P --label e1f-none-unix --socks both --settle 6 $COMMON \
   --env TOR_PROVIDER=none --env TOR_SOCKS_IPC_PATH=@SOCKS_UNIX@

# (g) TOR_PROVIDER=none and nothing else: which endpoint does it use?
$P --label e1g-none-defaults --socks both --socks-port 9150 --settle 6 $COMMON \
   --env TOR_PROVIDER=none

# (h) legacy variables from old guides: TOR_SKIP_CONTROLPORTTEST / TOR_NO_DISPLAY_NETWORK_SETTINGS
$P --label e1h-legacy-vars --socks both --settle 25 $COMMON \
   --env TOR_SKIP_LAUNCH=1 --env TOR_SKIP_CONTROLPORTTEST=1 --env TOR_NO_DISPLAY_NETWORK_SETTINGS=1 \
   --env TOR_SOCKS_HOST=127.0.0.1 --env TOR_SOCKS_PORT=@SOCKS_PORT@

# (i) TOR_SKIP_LAUNCH=1 with SOCKS on the DEFAULT port 9150 and no control port
$P --label e1i-skiplaunch-noctl-9150 --socks both --socks-port 9150 --settle 25 $COMMON \
   --env TOR_SKIP_LAUNCH=1
