#!/usr/bin/env python3
"""
socks_live.py - a SOCKS5 server that lets the browser reach one real host.

For tests/alias-live.sh, which needs a real update of the onion alias rules:
connections to HOST:PORT are made, every other target is refused.  The
connection does not go through tor.  If the build machine reaches the network
through an HTTP proxy (HTTPS_PROXY), it is made with CONNECT through that.
What the browser sends is passed on byte for byte, TLS included.  One JSON
line per request is appended to the log.

Usage: socks_live.py SOCKET LOGFILE HOST:PORT
"""
import base64
import json
import os
import socket
import sys
import threading
import time
import urllib.parse

from socks_gate import pump

TIMEOUT = 30


def read_exactly(conn, n):
    data = b""
    while len(data) < n:
        more = conn.recv(n - len(data))
        if not more:
            raise OSError("the client closed the connection")
        data += more
    return data


def read_request(conn):
    """The SOCKS5 handshake as Tor Browser does it; returns "host:port"."""
    version, count = read_exactly(conn, 2)
    methods = read_exactly(conn, count)
    if version != 5:
        raise OSError("not SOCKS5")
    if 2 in methods:            # user name and password: tor's stream isolation, no secret
        conn.sendall(b"\5\2")
        _, length = read_exactly(conn, 2)
        read_exactly(conn, length)
        read_exactly(conn, read_exactly(conn, 1)[0])
        conn.sendall(b"\1\0")
    else:
        conn.sendall(b"\5\0")
    version, command, _, kind = read_exactly(conn, 4)
    if version != 5 or command != 1 or kind != 3:
        raise OSError("not a CONNECT to a host name")
    host = read_exactly(conn, read_exactly(conn, 1)[0]).decode("ascii")
    return "%s:%d" % (host, int.from_bytes(read_exactly(conn, 2), "big"))


def connect(target):
    host, port = target.rsplit(":", 1)
    proxy = os.environ.get("HTTPS_PROXY") or os.environ.get("https_proxy")
    if not proxy:
        return socket.create_connection((host, int(port)), TIMEOUT)
    url = urllib.parse.urlsplit(proxy)
    out = socket.create_connection((url.hostname, url.port or 80), TIMEOUT)
    head = "CONNECT %s HTTP/1.1\r\nHost: %s\r\n" % (target, target)
    if url.username:
        user = "%s:%s" % (urllib.parse.unquote(url.username), urllib.parse.unquote(url.password or ""))
        head += "Proxy-Authorization: Basic %s\r\n" % base64.b64encode(user.encode()).decode()
    out.sendall((head + "\r\n").encode())
    answer = b""
    while not answer.endswith(b"\r\n\r\n") and len(answer) < 16384:
        answer += read_exactly(out, 1)
    if answer.split(b" ", 2)[1:2] != [b"200"]:
        out.close()
        raise OSError("the proxy answered %r" % answer.split(b"\r\n", 1)[0])
    return out


def serve(conn, allowed, log):
    record = {"t_mono": round(time.monotonic(), 4), "target": None, "reply": "refused"}
    with conn:
        try:
            record["target"] = target = read_request(conn)
            if target != allowed:
                conn.sendall(b"\5\2\0\1\0\0\0\0\0\0")
                return
            with connect(target) as out:
                record["reply"] = "connected"
                conn.sendall(b"\5\0\0\1\0\0\0\0\0\0")
                conn.settimeout(None)
                out.settimeout(None)
                back = threading.Thread(target=pump, args=(out, conn), daemon=True)
                back.start()
                pump(conn, out)
                back.join()
        except (OSError, ValueError) as e:
            record["error"] = str(e)
        finally:
            log.write(json.dumps(record) + "\n")


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    path, logpath, allowed = sys.argv[1:]
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    os.chmod(path, 0o666)
    srv.listen(64)
    with open(logpath, "a", buffering=1) as log:
        while True:
            conn, _ = srv.accept()
            conn.settimeout(TIMEOUT)
            threading.Thread(target=serve, args=(conn, allowed, log), daemon=True).start()


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
