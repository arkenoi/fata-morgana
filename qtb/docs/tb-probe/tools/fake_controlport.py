#!/usr/bin/env python3
"""
fake_controlport.py - a minimal, logging stand-in for a tor ControlPort.

Purpose: observe what Tor Browser 16.x sends when it is told to use an
*external* tor that does expose a control port (TOR_SKIP_LAUNCH=1 together
with TOR_CONTROL_HOST/PORT or TOR_CONTROL_IPC_PATH), and let the browser's
TorProvider reach the "Running" state without a real tor.

It answers just enough of control-spec for the command set used by
toolkit/components/tor-launcher/TorControlPort.sys.mjs in 16.0.4:
AUTHENTICATE, SETEVENTS, GETINFO (circuit-status, status/bootstrap-phase,
net/listeners/socks), GETCONF, SETCONF, RESETCONF, SAVECONF, TAKEOWNERSHIP,
SIGNAL, QUIT.  Every command line is logged as a JSON line.  AUTHENTICATE is
always accepted (the argument is logged so the auth method can be seen).

Usage:
  fake_controlport.py --tcp 127.0.0.1:9151 --unix /run/tbprobe/control.sock \
                      --log /path/control.jsonl

Standard library only.  It never opens an outbound connection.
"""
import argparse
import asyncio
import json
import os
import stat
import sys
import time


class Logger:
    def __init__(self, path):
        self.f = open(path, "a", buffering=1) if path else None

    def write(self, rec):
        line = json.dumps(rec, sort_keys=True)
        if self.f:
            self.f.write(line + "\n")
        print(line, flush=True)


def reply_for(line):
    """Return the control-port reply (bytes) for one command line."""
    parts = line.split()
    cmd = parts[0].upper() if parts else ""
    arg = parts[1] if len(parts) > 1 else ""
    if cmd == "GETINFO":
        if arg == "circuit-status":
            return b"250-circuit-status=\r\n250 OK\r\n"
        if arg == "status/bootstrap-phase":
            return (b'250-status/bootstrap-phase=NOTICE BOOTSTRAP PROGRESS=100 '
                    b'TAG=done SUMMARY="Done"\r\n250 OK\r\n')
        if arg == "net/listeners/socks":
            return b'250-net/listeners/socks="127.0.0.1:9150"\r\n250 OK\r\n'
        return b'552 Unrecognized key "%s"\r\n' % arg.encode()
    if cmd == "GETCONF":
        # "250 KEY" == option is at its default / unset
        return b"250 %s\r\n" % arg.encode()
    if cmd == "PROTOCOLINFO":
        return (b'250-PROTOCOLINFO 1\r\n250-AUTH METHODS=NULL\r\n'
                b'250-VERSION Tor="0.4.9.0-fake"\r\n250 OK\r\n')
    if cmd == "QUIT":
        return b"250 closing connection\r\n"
    # AUTHENTICATE, SETEVENTS, SETCONF, RESETCONF, SAVECONF, TAKEOWNERSHIP,
    # SIGNAL, ... : plain OK
    return b"250 OK\r\n"


async def handle(reader, writer, listener, log):
    log.write({"t_wall": round(time.time(), 3), "listener": listener, "event": "connect"})
    try:
        while True:
            raw = await reader.readline()
            if not raw:
                break
            line = raw.decode("utf-8", "backslashreplace").rstrip("\r\n")
            log.write({"t_wall": round(time.time(), 3), "listener": listener, "cmd": line})
            writer.write(reply_for(line))
            await writer.drain()
            if line.upper().startswith("QUIT"):
                break
    except ConnectionError:
        pass
    finally:
        log.write({"t_wall": round(time.time(), 3), "listener": listener, "event": "close"})
        try:
            writer.close()
        except Exception:
            pass


async def amain(args):
    log = Logger(args.log)
    servers = []
    if args.tcp:
        host, _, port = args.tcp.rpartition(":")
        servers.append(await asyncio.start_server(
            lambda r, w: handle(r, w, "tcp:" + args.tcp, log), host or "127.0.0.1", int(port)))
    if args.unix:
        try:
            if stat.S_ISSOCK(os.stat(args.unix).st_mode):
                os.unlink(args.unix)
        except FileNotFoundError:
            pass
        servers.append(await asyncio.start_unix_server(
            lambda r, w: handle(r, w, "unix:" + args.unix, log), args.unix))
        os.chmod(args.unix, 0o666)
    if not servers:
        sys.exit("give --tcp and/or --unix")
    print("fake_controlport: listening", file=sys.stderr, flush=True)
    await asyncio.gather(*(s.serve_forever() for s in servers))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tcp", help="HOST:PORT, e.g. 127.0.0.1:9151")
    ap.add_argument("--unix", help="unix socket path")
    ap.add_argument("--log", help="append JSON lines here")
    args = ap.parse_args()
    try:
        asyncio.run(amain(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
