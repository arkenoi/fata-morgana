#!/usr/bin/env python3
"""Stand-in for dom0's qrexec policy daemon, as qubes-guid asks it.

    policy-stub.py SOCKET LOG

When Ctrl+Shift+V is pressed in a qube's window, guid connects to
/etc/qubes-rpc/policy.EvalSimple and sends the service with its argument, a
NUL, the name of the qube the text comes from, a NUL and the name of its own
qube (gui-daemon/xside.c, evaluate_clipboard_policy). This program writes each
question to LOG, one per line with the NULs as "|", and answers "allow" to
every one: it evaluates nothing. What qtb's policy says about
qubes.ClipboardPaste is tested in dom0/tests with the real parser.
Standard library only.
"""
import os
import socket
import sys


def main(path, log):
    try:
        os.unlink(path)
    except FileNotFoundError:
        pass
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server, open(log, "a", encoding="ascii") as out:
        server.bind(path)
        server.listen(4)
        while True:
            peer, _ = server.accept()
            with peer:
                question = b""
                while chunk := peer.recv(1024):     # guid shuts its side down after the question
                    question += chunk
                print(question.replace(b"\0", b"|").decode("ascii", "backslashreplace"), file=out, flush=True)
                peer.sendall(b"result=allow\n")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
