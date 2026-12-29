#!/usr/bin/env python3
"""Copy stdin to stdout, each line prefixed with the host's wall clock time
(seconds since the epoch, 3 decimals). Used to date guest console lines."""
import sys
import time


def main():
    out = sys.stdout.buffer
    for line in sys.stdin.buffer:
        out.write(b"%.3f " % time.time() + line)
        out.flush()


if __name__ == "__main__":
    main()
