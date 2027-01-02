"""screens.py DISPLAY WIDTH: puts each large window of that X server beside the one
before it. KWin's pretended screens are such windows; the one that lies below
another when it appears stays black, so moving them later is not enough."""
import sys

from Xlib import X, display, error

d, width = display.Display(sys.argv[1]), int(sys.argv[2])
d.screen().root.change_attributes(event_mask=X.SubstructureRedirectMask | X.SubstructureNotifyMask)
d.sync()
print("ready", flush=True)
places = {}
try:
    while True:
        e = d.next_event()
        if e.type == X.CreateNotify and e.width >= width // 2:
            places[e.window.id] = len(places) * width       # in the order of KWin's screens
        elif e.type == X.MapRequest:
            if e.window.id in places:
                e.window.configure(x=places[e.window.id], y=0)
            e.window.map()
        elif e.type == X.ConfigureRequest:
            new = {n: getattr(e, n) for n, bit in (("x", X.CWX), ("y", X.CWY), ("width", X.CWWidth), ("height", X.CWHeight)) if e.value_mask & bit}
            if e.window.id in places:
                new.update(x=places[e.window.id], y=0)
            e.window.configure(**new)
        d.sync()
except error.ConnectionClosedError:
    pass
