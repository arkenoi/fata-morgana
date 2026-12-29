#!/usr/bin/env python3
"""
guid_stub.py - the other end of the GUI agent's vchan, for test/native.

  guid_stub.py SOCKET WIDTH HEIGHT

Waits for a line on stdin (the moment the harness wants a GUI daemon to
appear), connects to the socket the stand-in vchan library listens on, does
the handshake of the release4.3 GUI daemon (protocol 1.8) and then reads what
the agent sends. It shows nothing. It acknowledges what a daemon must
acknowledge (window dumps, destroyed windows) and prints one JSON line per
message that says something about a window:

  {"t": <CLOCK_MONOTONIC>, "msg": "MAP", "window": 6291459, ...}

Each further line on stdin is "close WINDOW" (a decimal id): the daemon's
request when the user closes a window. It is sent and recorded as "close-sent"
with the time just before it.

Standard library only. TEST ONLY.
"""
import json
import socket
import struct
import sys
import threading
import time

PROTOCOL = 1 << 16 | 8          # release4.3 gui-common, qubes-gui-protocol.h
HDR = struct.Struct("<III")     # type, window, length
NAMES = {130: "CREATE", 131: "DESTROY", 132: "MAP", 133: "UNMAP", 134: "CONFIGURE",
         136: "SHMIMAGE", 141: "WMNAME", 143: "DOCK", 144: "WINDOW_HINTS",
         145: "WINDOW_FLAGS", 146: "WMCLASS", 147: "WINDOW_DUMP", 148: "CURSOR"}
WINDOW_DUMP, WINDOW_DUMP_ACK, DESTROY, CLOSE = 147, 149, 131, 137
MAX_BODY = 4 << 20              # above any message of the protocol but clipboard images


turn = threading.Lock()         # acknowledgements and requests come from two threads


def say(**kw):
    with turn:
        print(json.dumps({"t": round(time.monotonic(), 6), **kw}), flush=True)


def send(conn, *header):
    with turn:
        conn.sendall(HDR.pack(*header))


def serve_requests(requests, conn):
    """The lines after the first one, until stdin or the connection is closed."""
    for line in requests:
        word, _, window = line.decode("ascii", "replace").strip().partition(" ")
        if word != "close" or not window.isdecimal():
            say(msg="error", what="request", word=word)
            continue
        t = time.monotonic()
        try:
            send(conn, CLOSE, int(window), 0)
        except OSError:
            return              # the main thread sees the same end
        say(msg="close-sent", window=int(window), t=round(t, 6))


def read_exactly(conn, n):
    buf = b""
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError
        buf += chunk
    return buf


def details(msg, body):
    """The fields of a message that the tests look at."""
    if msg == "CREATE":
        x, y, w, h, _parent, override = struct.unpack_from("<iiIIII", body)
        return {"x": x, "y": y, "w": w, "h": h, "override_redirect": override}
    if msg == "CONFIGURE":
        x, y, w, h, override = struct.unpack_from("<iiIII", body)
        return {"x": x, "y": y, "w": w, "h": h, "override_redirect": override}
    if msg == "SHMIMAGE":
        x, y, w, h = struct.unpack_from("<iiII", body)
        return {"x": x, "y": y, "w": w, "h": h}
    if msg == "WINDOW_DUMP":
        kind, w, h, bpp = struct.unpack_from("<IIII", body)
        return {"kind": kind, "w": w, "h": h, "bpp": bpp, "refs": (len(body) - 16) // 4}
    if msg == "MAP":
        _transient, override = struct.unpack_from("<II", body)
        return {"override_redirect": override}
    if msg == "WMNAME":
        return {"name": body.split(b"\0")[0].decode("utf-8", "replace")}
    return {}


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    path, width, height = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    # Unbuffered, not sys.stdin: a thread that waits in a buffered reader stops
    # the interpreter from ending.
    requests = open(0, "rb", buffering=0, closefd=False)
    if not requests.readline():
        return 0                # the run ended without a daemon
    say(msg="connecting")
    conn = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    conn.connect(path)
    (version,) = struct.unpack("<I", read_exactly(conn, 4))
    conn.sendall(struct.pack("<I", min(version, PROTOCOL)) +
                 struct.pack("<IIII", width, height, 24, width * height * 4 // 1024))
    say(msg="handshake", agent_version="%d.%d" % (version >> 16, version & 0xffff))
    threading.Thread(target=serve_requests, args=(requests, conn), daemon=True).start()
    try:
        while True:
            kind, window, length = HDR.unpack(read_exactly(conn, HDR.size))
            if length > MAX_BODY:
                say(msg="error", what="length", type=kind, length=length)
                return 1
            body = read_exactly(conn, length)
            if kind in (WINDOW_DUMP, DESTROY):
                ack = WINDOW_DUMP_ACK if kind == WINDOW_DUMP else DESTROY
                send(conn, ack, window, 0)
            name = NAMES.get(kind, "type-%d" % kind)
            say(msg=name, window=window, **details(name, body))
    except EOFError:
        say(msg="end")
    return 0


if __name__ == "__main__":
    sys.exit(main())
