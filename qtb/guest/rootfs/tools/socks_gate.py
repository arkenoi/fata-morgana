#!/usr/bin/env python3
"""
socks_gate.py - stand-in for qtb-socks and its activation gate.

Listens on a unix socket and closes every connection at once, without reading
or writing a byte: DESIGN.md section 6 specifies exactly this for the time a
preloaded browser has not been handed to a user yet.  One JSON line per
connection is appended to the log so that a test can count the attempts.

With --gate and --to it also has the other half: as soon as the file GATE
exists, connections are passed on, byte for byte, to the unix socket BACKEND
(a stub that answers), and only the closed ones are logged here.  That is a
pool member from its start to the user's hands.

Usage: socks_gate.py SOCKET LOGFILE [--gate GATE --to BACKEND]
"""
import argparse
import json
import os
import socket
import threading
import time


def pump(source, sink):
    """Copy one direction until its end, then say so to the other side."""
    try:
        while True:
            data = source.recv(65536)
            if not data:
                break
            sink.sendall(data)
    except OSError:
        pass
    try:
        sink.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def forward(conn, backend):
    with conn, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as out:
        try:
            out.connect(backend)
        except OSError:
            return
        back = threading.Thread(target=pump, args=(out, conn), daemon=True)
        back.start()
        pump(conn, out)
        back.join()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("socket")
    ap.add_argument("logfile")
    ap.add_argument("--gate", help="pass connections on once this file exists")
    ap.add_argument("--to", metavar="BACKEND", help="the unix socket to pass them on to")
    a = ap.parse_args()
    if (a.gate is None) != (a.to is None):
        ap.error("--gate and --to belong together")
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(a.socket)
    os.chmod(a.socket, 0o666)
    srv.listen(64)
    n = 0
    with open(a.logfile, "a", buffering=1) as log:
        while True:
            conn, _ = srv.accept()
            if a.gate and os.path.exists(a.gate):
                threading.Thread(target=forward, args=(conn, a.to), daemon=True).start()
                continue
            conn.close()
            n += 1
            log.write(json.dumps({"n": n, "t_mono": round(time.monotonic(), 4),
                                  "reply": "closed"}) + "\n")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
