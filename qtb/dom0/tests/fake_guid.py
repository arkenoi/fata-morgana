#!/usr/bin/python3
"""Plays a starting guest and its GUI daemon for the qtb-bench tests.

fake_qubesd.py runs this when a disposable becomes visible to the user
($QTB_FAKE_VM, $QTB_FAKE_KIND=hit|cold). It does what qtb-bench observes on a
real system:

* appends milestone lines to the guest's console log, in the format of
  xenconsoled with --timestamp=all;
* creates a window as a child of the root window, with the _QUBES_VMNAME
  property and the WM_CLASS that qubes-guid sets (gui-daemon/xside.c), maps
  it with a plain white background and paints into it only after --blank
  seconds, so that "mapped" and "content" are distinguishable.
"""

import argparse
import os
import sys
import time

from Xlib import X, Xatom, display, error

COLD_BOOT = (
    ("init", "start", 0.010),
    ("init", "qrexec-agent-started", 0.020),
    ("init", "qubesdb-synced", 0.030),
    ("init", "gui-agent-started", 0.040),
    ("session", "x-ready", 0.050),
    ("session", "browser-exec", 0.060),
    ("session", "window-mapped", 0.070),
    ("session", "ready", 0.080),
)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--console-dir", required=True)
    parser.add_argument("--blank", type=float, default=0.2, help="seconds until content")
    parser.add_argument("--lifetime", type=float, default=5.0, help="seconds until exit")
    parser.add_argument(
        "--remap-keyboard",
        action="store_true",
        help="rewrite one keycode's mapping after mapping the window: the X "
        "server then sends MappingNotify to every client, selected or not",
    )
    args = parser.parse_args()
    name = os.environ["QTB_FAKE_VM"]
    kind = os.environ["QTB_FAKE_KIND"]

    def console(component, event, guest_time):
        with open(
            os.path.join(args.console_dir, "guest-{}.log".format(name)), "a", encoding="ascii"
        ) as log:
            log.write(
                "[{}] qtb {:.6f} {} {}\n".format(
                    time.strftime("%Y-%m-%d %H:%M:%S"), guest_time, component, event
                )
            )

    if kind == "cold":
        for component, event, guest_time in COLD_BOOT:
            console(component, event, guest_time)
    # After a pause the guest clock has jumped; any large value will do.
    console("init", "activated", 4000.5 if kind == "hit" else 0.090)

    connection = display.Display()
    screen = connection.screen()
    window = screen.root.create_window(
        40, 40, 800, 600, 0, screen.root_depth,
        background_pixel=screen.white_pixel,
        event_mask=X.ExposureMask,
    )
    window.change_property(
        connection.intern_atom("_QUBES_VMNAME"), Xatom.STRING, 8, name.encode("ascii")
    )
    window.set_wm_class("{}:Navigator".format(name), "{}:Tor Browser".format(name))
    window.set_wm_name("Tor Browser")
    window.map()
    connection.sync()
    if args.remap_keyboard:
        keycode = connection.display.info.min_keycode
        connection.change_keyboard_mapping(
            keycode, connection.get_keyboard_mapping(keycode, 1)
        )
        connection.sync()
    time.sleep(args.blank)
    graphics = window.create_gc(foreground=0x3355AA)
    window.fill_rectangle(graphics, 0, 0, 800, 40)
    graphics.change(foreground=0x202020)
    window.fill_rectangle(graphics, 100, 8, 500, 24)
    window.fill_rectangle(graphics, 200, 250, 400, 100)
    connection.sync()
    time.sleep(args.lifetime)
    try:
        window.destroy()
        connection.sync()
        connection.close()
    except error.ConnectionClosedError:
        # The test's X server is gone already; nothing left to tidy up.
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
