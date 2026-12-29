#!/usr/bin/env python3
"""
socks5_logger.py - a logging SOCKS5 "tor stand-in" for probing Tor Browser.

It listens on a TCP port and/or a unix-domain socket, parses the SOCKS5
greeting, the optional RFC 1929 username/password sub-negotiation and the
request, writes one JSON line per connection to the log, and then answers
according to --mode:

  refuse   (default) reply REP=0x05 "connection refused" and close.
           Enough to observe which proxy endpoint, which auth method and which
           isolation credentials the browser uses, without any network.
  hang     accept the request, never answer (to watch browser timeouts).
  canned   reply REP=0x00 "succeeded" and then, if the first bytes sent by
           the client look like plain HTTP, serve one small fixed HTML page
           (anything else, e.g. a TLS ClientHello, is logged and closed).
           Lets an "http://<something>.onion/" load end-to-end with no tor,
           which proves the browser really renders through this socket.

No traffic ever leaves this process: it never connects anywhere.

Usage:
  socks5_logger.py --tcp 127.0.0.1:9150 --unix /run/tbprobe/socks.sock \
                   --log /path/socks.jsonl [--mode refuse|hang|canned]

Only the Python standard library is used.
"""
import argparse
import asyncio
import ipaddress
import json
import os
import stat
import sys
import time

AUTH_NAMES = {0x00: "none", 0x01: "gssapi", 0x02: "userpass", 0xFF: "no-acceptable"}
CMD_NAMES = {0x01: "CONNECT", 0x02: "BIND", 0x03: "UDP_ASSOCIATE",
             0xF0: "TOR_RESOLVE", 0xF1: "TOR_RESOLVE_PTR"}

CANNED_HEAD = (b"<!doctype html><html><head><title>tbprobe canned page</title></head>"
               b"<body style='background:#00a040'><h1>TBPROBE-CANNED-OK</h1>"
               b"<p>served by socks5_logger.py, no network involved</p>")
CANNED_TAIL = b"</body></html>"
EMBED = []   # URLs embedded as <img> in the canned page (third-party isolation test)
PAGE = []    # optional: [bytes] of a custom HTML document served for "/"


def canned_body(request_head):
    """Body for a plain-HTTP request: the page for "/", a stub for sub-resources."""
    try:
        path = request_head.split(b" ", 2)[1]
    except IndexError:
        path = b"/"
    if path != b"/":
        return b"stub"
    if PAGE:
        return PAGE[0]
    imgs = b"".join(b"<img src='%s' width=8 height=8>" % u.encode() for u in EMBED)
    return CANNED_HEAD + imgs + CANNED_TAIL


class Logger:
    def __init__(self, path):
        self.f = open(path, "a", buffering=1) if path else None
        self.n = 0

    def write(self, rec):
        self.n += 1
        rec["n"] = self.n
        line = json.dumps(rec, sort_keys=True)
        if self.f:
            self.f.write(line + "\n")
        print(line, flush=True)


async def handle(reader, writer, listener, log, mode):
    rec = {"t_wall": round(time.time(), 3), "t_mono": round(time.monotonic(), 4),
           "listener": listener}
    try:
        ver, nmethods = await reader.readexactly(2)
        rec["ver"] = ver
        if ver != 5:
            rec["error"] = "not SOCKS5 (first byte 0x%02x)" % ver
            return
        methods = list(await reader.readexactly(nmethods))
        rec["methods_offered"] = [AUTH_NAMES.get(m, "0x%02x" % m) for m in methods]
        # Prefer username/password when offered: that is what tor does when the
        # client offers it, and it is where Tor Browser puts isolation data.
        if 0x02 in methods:
            chosen = 0x02
        elif 0x00 in methods:
            chosen = 0x00
        else:
            chosen = 0xFF
        rec["method_chosen"] = AUTH_NAMES.get(chosen, hex(chosen))
        writer.write(bytes([5, chosen]))
        await writer.drain()
        if chosen == 0xFF:
            return
        if chosen == 0x02:
            aver, ulen = await reader.readexactly(2)
            user = await reader.readexactly(ulen)
            (plen,) = await reader.readexactly(1)
            pw = await reader.readexactly(plen)
            rec["auth_ver"] = aver
            rec["username"] = user.decode("utf-8", "backslashreplace")
            rec["password"] = pw.decode("utf-8", "backslashreplace")
            writer.write(b"\x01\x00")  # auth OK
            await writer.drain()
        ver, cmd, _rsv, atyp = await reader.readexactly(4)
        rec["cmd"] = CMD_NAMES.get(cmd, "0x%02x" % cmd)
        if atyp == 1:
            host = str(ipaddress.IPv4Address(await reader.readexactly(4)))
            rec["atyp"] = "ipv4"
        elif atyp == 3:
            (alen,) = await reader.readexactly(1)
            host = (await reader.readexactly(alen)).decode("utf-8", "backslashreplace")
            rec["atyp"] = "domain"   # i.e. DNS is left to the proxy (no local resolve)
        elif atyp == 4:
            host = str(ipaddress.IPv6Address(await reader.readexactly(16)))
            rec["atyp"] = "ipv6"
        else:
            rec["error"] = "bad ATYP %d" % atyp
            return
        port = int.from_bytes(await reader.readexactly(2), "big")
        rec["target"] = "%s:%d" % (host, port)
        rec["reply"] = mode
        if mode == "refuse":
            writer.write(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
        elif mode == "hang":
            log.write(dict(rec))
            await asyncio.sleep(3600)
        elif mode == "canned":
            writer.write(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
            await writer.drain()
            first = b""
            try:
                # read the whole request head (a /report?... line can be several kB)
                while b"\r\n\r\n" not in first and len(first) < 65536:
                    chunk = await asyncio.wait_for(reader.read(8192), 20)
                    if not chunk:
                        break
                    first += chunk
                    if first[:1] == b"\x16":      # TLS ClientHello: not for us
                        break
            except asyncio.TimeoutError:
                pass
            line = first.split(b"\r\n", 1)[0].decode("latin-1")
            rec["first_bytes"] = line[:120]
            if " /report?" in line:
                # the JS probe page reports its findings as GET /report?<urlencoded JSON>
                try:
                    from urllib.parse import unquote
                    rec["report"] = json.loads(unquote(line.split(" /report?", 1)[1].rsplit(" ", 1)[0]))
                except Exception as e:      # noqa
                    rec["report_error"] = repr(e)
            if first.split(b" ", 1)[0] in (b"GET", b"HEAD", b"POST"):
                body = canned_body(first)
                writer.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                             b"Content-Length: %d\r\nConnection: close\r\n\r\n" % len(body)
                             + body)
                await writer.drain()
                rec["served"] = "canned-http"
            else:
                rec["served"] = "closed (not plain HTTP)"
    except asyncio.IncompleteReadError as e:
        rec["error"] = "short read (%d bytes: %r)" % (len(e.partial), e.partial[:40])
    except ConnectionError as e:
        rec["error"] = "connection error: %s" % e
    finally:
        if mode != "hang" or "target" not in rec:
            log.write(rec)
        try:
            writer.close()
        except Exception:
            pass


async def amain(args):
    log = Logger(args.log)
    servers = []
    if args.tcp:
        host, _, port = args.tcp.rpartition(":")
        name = "tcp:" + args.tcp
        servers.append(await asyncio.start_server(
            lambda r, w, n=name: handle(r, w, n, log, args.mode), host or "127.0.0.1", int(port)))
    if args.unix:
        try:
            if stat.S_ISSOCK(os.stat(args.unix).st_mode):
                os.unlink(args.unix)
        except FileNotFoundError:
            pass
        name = "unix:" + args.unix
        servers.append(await asyncio.start_unix_server(
            lambda r, w, n=name: handle(r, w, n, log, args.mode), args.unix))
        os.chmod(args.unix, args.unix_mode)
    if not servers:
        sys.exit("give --tcp and/or --unix")
    print("socks5_logger: listening (%s) mode=%s" % (
        ", ".join(x for x in ("tcp:%s" % args.tcp if args.tcp else "",
                              "unix:%s" % args.unix if args.unix else "") if x), args.mode),
        file=sys.stderr, flush=True)
    await asyncio.gather(*(s.serve_forever() for s in servers))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tcp", help="HOST:PORT to listen on, e.g. 127.0.0.1:9150")
    ap.add_argument("--unix", help="unix socket path to listen on")
    ap.add_argument("--unix-mode", type=lambda s: int(s, 8), default=0o666,
                    help="octal mode of the unix socket (default 666)")
    ap.add_argument("--log", help="append JSON lines here (also printed to stdout)")
    ap.add_argument("--mode", choices=("refuse", "hang", "canned"), default="refuse")
    ap.add_argument("--embed", action="append", default=[], metavar="URL",
                    help="canned mode: embed this URL as an <img> in the page served for '/'")
    ap.add_argument("--page", metavar="FILE",
                    help="canned mode: serve this HTML file for '/' instead of the built-in page")
    args = ap.parse_args()
    EMBED.extend(args.embed)
    if args.page:
        PAGE.append(open(args.page, "rb").read())
    try:
        asyncio.run(amain(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
