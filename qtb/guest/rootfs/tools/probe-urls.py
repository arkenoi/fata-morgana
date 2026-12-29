#!/usr/bin/env python3
"""
probe-urls.py - addresses for loading the probe page in several tabs.

  probe-urls.py COUNT

Prints COUNT URLs, one per line.  Each is a version 3 onion address in the
format the browser expects (public key, checksum, version), so the browser
loads it over plain HTTP, and each is another site to the browser, so every
tab gets a content process of its own, as tabs of unrelated sites do.  The
"public keys" are SHA-256 hashes of fixed strings: no such services exist,
and the canned SOCKS stub of the test harness answers for all of them
without any network.  The first address is PROBE_URL of lib/common.sh.

Standard library only.
"""
import base64
import hashlib
import sys


def onion(seed):
    key = hashlib.sha256(seed.encode()).digest()
    version = b"\x03"
    checksum = hashlib.sha3_256(b".onion checksum" + key + version).digest()[:2]
    return base64.b32encode(key + checksum + version).decode().lower() + ".onion"


def main():
    if len(sys.argv) != 2 or not sys.argv[1].isdigit():
        sys.exit(__doc__)
    for i in range(int(sys.argv[1])):
        print("http://%s/" % onion("qtb probe page" if i == 0 else "qtb probe page %d" % i))
    return 0


if __name__ == "__main__":
    sys.exit(main())
