#!/usr/bin/env python3
"""
guest-probe.py IMAGE OUTDIR PAGE URL - the probe page in the whole guest.

Called by probe-parity.sh.  Starts the image's own /sbin/init with the rig of
test/native (namespaces of this machine, no Xen; its README.md says what is
replaced), waits until the browser is ready, connects the stand-in GUI daemon
and lets tools/probe-input.sh load URL, at which the canned SOCKS stub serves
PAGE.  Unlike the runs of tbrun.py this has what only the guest adds: the
profile seed, the environment that qtb-session gives the browser, the X server
with its configuration and the GUI agent.

OUTDIR receives socks.jsonl, the page's reports.  Root, standard library only.
"""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.normpath(os.path.join(HERE, "..", "..", "..", "test", "native")))
import guest    # noqa: E402  (test/native)


def main():
    if len(sys.argv) != 5:
        sys.exit(__doc__)
    image, out, page, url = sys.argv[1:]
    guest.pin_harness()
    g = guest.Guest(image, out, page=page)
    try:
        g.start()
        g.to_ready()
        g.start_guid()
        g.connect_guid()
        g.wait("init", "activated", 20)
        env = dict(os.environ, DISPLAY=g.display(), QTB_WIN=str(g.window), QTB_OUT=out)
        subprocess.run([os.path.join(HERE, "..", "tools", "probe-input.sh"), url], env=env, check=True)
    except (guest.RunFailed, subprocess.SubprocessError) as e:
        sys.exit("guest-probe.py: %s (logs in %s)" % (e, out))
    finally:
        g.stop()


if __name__ == "__main__":
    main()
