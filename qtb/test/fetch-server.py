#!/usr/bin/env python3
"""
fetch-server.py DIR - the web server of fetch-check.sh.

Serves the files below DIR/www on 127.0.0.1, with byte ranges, and writes the
port to DIR/port.  Each request is a line in DIR/requests: method, path and, if
there was one, the range.  Files in DIR change how it behaves:

  no-ranges   ranges are ignored: the whole file comes
  cut         a number: the next answer of more bytes than that breaks off
              after them, once (the file is removed)

As a proxy (CONNECT) it refuses everything, which is enough to see who asked.
Standard library only.
"""
import http.server
import os
import re
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def note(self, *words):
        with open(os.path.join(self.server.top, "requests"), "a", encoding="ascii") as log:
            print(self.command, self.path, *words, file=log)

    def do_CONNECT(self):
        self.note()
        self.send_error(403)

    def do_GET(self):
        top = self.server.top
        wanted = re.fullmatch(r"bytes=(\d+)-", self.headers.get("Range", ""))
        self.note(*([wanted.group(0)] if wanted else []))
        www = os.path.join(top, "www")
        path = os.path.normpath(os.path.join(www, self.path.split("?")[0].lstrip("/")))
        if not path.startswith(www + os.sep) or not os.path.isfile(path):
            self.send_error(404)
            return
        with open(path, "rb") as f:
            data = f.read()
        size = len(data)
        if wanted and not os.path.exists(os.path.join(top, "no-ranges")):
            start = int(wanted.group(1))
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Range", "bytes */%d" % size)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", "bytes %d-%d/%d" % (start, size - 1, size))
            data = data[start:]
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(self.shortened(data))

    def shortened(self, data):
        cut = os.path.join(self.server.top, "cut")
        if os.path.exists(cut):
            with open(cut, encoding="ascii") as f:
                limit = int(f.read())
            if len(data) > limit:
                os.unlink(cut)
                self.close_connection = True
                return data[:limit]
        return data


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    top = os.path.abspath(sys.argv[1])
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.top = top
    port = os.path.join(top, "port")
    with open(port + ".new", "w", encoding="ascii") as f:
        print(server.server_address[1], file=f)
    os.rename(port + ".new", port)
    server.serve_forever()


if __name__ == "__main__":
    main()
