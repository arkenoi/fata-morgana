#!/usr/bin/python3 -I
"""A SOCKS5 server on a unix socket that connects straight to the internet, for
memory.py: real sites, without tor. NOT for anything that is to be private.

For an .onion host it answers itself: /file/N is a download of N MiB.
usage: direct.py SOCKET
"""
import asyncio
import os
import socket
import sys


async def pipe(r, w):
    try:
        while d := await r.read(65536):
            w.write(d)
            await w.drain()
    except (ConnectionError, asyncio.CancelledError):
        pass
    finally:
        w.close()


async def answer(r, w):
    head = await r.readuntil(b"\r\n\r\n")
    path = head.split()[1].decode()
    if path.startswith("/file/"):
        mib = int(path[6:])
        w.write(b"HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"file%d.bin\"\r\n"
                b"Content-Length: %d\r\nConnection: close\r\n\r\n" % (mib, mib << 20))
        for _ in range(mib):
            w.write(os.urandom(1 << 20))
            await w.drain()
    else:
        body = b"<!doctype html><title>Files</title>files"
        w.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
    await w.drain()


async def client(r, w):
    try:
        _, n = await r.readexactly(2)
        if 2 in await r.readexactly(n):
            w.write(b"\5\2")
            _, n = await r.readexactly(2)
            await r.readexactly(n)
            await r.readexactly((await r.readexactly(1))[0])
            w.write(b"\1\0")
        else:
            w.write(b"\5\0")
        _, _, _, kind = await r.readexactly(4)
        host = await r.readexactly({1: 4, 4: 16}.get(kind) or (await r.readexactly(1))[0])
        port = int.from_bytes(await r.readexactly(2), "big")
        if kind == 3 and host.endswith(b".onion"):
            w.write(b"\5\0\0\1\0\0\0\0\0\0")
            await answer(r, w)
            return
        name = socket.inet_ntop(socket.AF_INET, host) if kind == 1 else host.decode()
        try:
            r2, w2 = await asyncio.wait_for(asyncio.open_connection(name, port, family=socket.AF_INET), 20)
        except (OSError, TimeoutError):
            w.write(b"\5\4\0\1\0\0\0\0\0\0")
            return
        w.write(b"\5\0\0\1\0\0\0\0\0\0")
        await asyncio.gather(pipe(r, w2), pipe(r2, w))
    except (asyncio.IncompleteReadError, ConnectionError):
        pass
    finally:
        w.close()


async def main():
    if os.path.exists(sys.argv[1]):
        os.unlink(sys.argv[1])
    await (await asyncio.start_unix_server(client, sys.argv[1])).serve_forever()

asyncio.run(main())
