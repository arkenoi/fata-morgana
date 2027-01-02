"""scene.py OUT CASE, started by run.sh in the session of a desktop.

Plays the backend for the proxy (a picture that is known for every size), and
the user for the desktop: pointer and keys go in at the pretended screen below
it, and photographs are taken there."""
import os
import select
import socket
import struct
import subprocess
import sys
import threading
import time

from Xlib import X, display

OUT, CASE = sys.argv[1:3]
E = os.environ
OUTER, BUILD, T = E["OUTER"], E["BUILD"], E["T"]
SCALE, WAYLAND = float(E["SCALE"]), E["DESKTOP"] == "wayland"
KEYPRESS, BUTTON, MOTION, FOCUS, CONFIGURE, SHMIMAGE, CLOSE = 124, 125, 126, 128, 134, 136, 137
CLIPBOARD_REQ, CLIPBOARD_DATA, WMNAME, WINDOW_FLAGS, CURSOR = 139, 140, 141, 145, 148
ACTIVATE, HELLO, GRANTS = 0x2002, 0x3001, 0x3002
NAMES = {v: k for k, v in globals().items() if isinstance(v, int) and k.isupper()}


def sh(c, timeout=20):
    return subprocess.run(c, shell=True, capture_output=True, text=True, timeout=timeout, check=False).stdout.strip()


def say(what, *v):
    print(f"     {what}:", *v, flush=True)


def check(what, ok, *v):
    print(f"{'ok  ' if ok else 'FAIL'} {what}", *(["--", *v] if v else []), flush=True)


class Backend(threading.Thread):
    """gvpoold and a browser: one picture, white with a grid of 50 pixels and
    a coloured square in each corner, for whatever size it is given."""
    BG, LINE, CORNER = b"\xf0\xff\xff\0", b"\x40\x40\x40\0", (b"\0\0\xff\0", b"\0\xff\0\0", b"\xff\0\0\0", b"\xff\0\xff\0")

    def __init__(self, width, height, first=(1000, 650)):
        super().__init__(daemon=True)
        self.w, self.h, self.size, self.log, self.paste = width, height, first, [], b"from the browser"
        self.s = socket.socket(socket.AF_UNIX)
        self.s.bind(f"{T}/display.sock")
        self.s.listen()
        self.c = None
        self.start()

    def words(self, ty, *w):
        self.send(ty, struct.pack(f"<{len(w)}I", *(v & 0xFFFFFFFF for v in w)))

    def send(self, ty, body=b""):
        self.c.sendall(struct.pack("<3I", ty, 1, len(body)) + body)

    def exactly(self, n):
        b = b""
        while len(b) < n:
            d = self.c.recv(n - len(b))
            if not d:
                raise EOFError
            b += d
        return b

    def paint(self):
        w, h = self.size
        k = 20
        row = b"".join(self.LINE if x % 50 == 0 else self.BG for x in range(w))
        top = self.CORNER[0] * k + row[k * 4:(w - k) * 4] + self.CORNER[1] * k
        low = self.CORNER[2] * k + row[k * 4:(w - k) * 4] + self.CORNER[3] * k
        with open(f"{E['GVP_GRANTS']}/{E['GVP_DOMID']}", "r+b") as f:
            for y in range(h):
                f.seek(y * self.w * 4)
                f.write(top if y < k else low if y >= h - k else self.LINE * w if y % 50 == 0 else row)
        self.words(SHMIMAGE, 0, 0, w, h)

    def title(self, s):
        self.send(WMNAME, s.encode().ljust(128, b"\0"))

    def run(self):
        while True:
            self.c, _ = self.s.accept()
            self.words(HELLO, 3, self.w, self.h)
            try:
                while True:
                    ty, _, n = struct.unpack("<3I", self.exactly(12))
                    body = self.exactly(n)
                    self.message(ty, body)
            except (EOFError, OSError):
                self.log.append((time.monotonic(), "GONE", b""))

    def message(self, ty, body):
        name = NAMES.get(ty, str(ty))
        v = struct.unpack(f"<{len(body) // 4}i", body) if ty in (KEYPRESS, BUTTON, MOTION, FOCUS, CONFIGURE, WINDOW_FLAGS) else body
        self.log.append((time.monotonic(), name, v))
        if ty == ACTIVATE:
            self.words(CONFIGURE, 0, 0, *self.size, 1)
            self.title("Tor Browser")
            self.paint()
        elif ty == CONFIGURE:
            new = v[2:4]
            changed, self.size = new != self.size, new
            self.words(CONFIGURE, *v[:4], 0)
            if changed:
                self.paint()
        elif ty == CLOSE:
            self.c.shutdown(socket.SHUT_RDWR)
        elif ty == CLIPBOARD_REQ:
            self.send(CLIPBOARD_DATA, self.paste)

    def since(self, t, *names):
        return [(n, v) for at, n, v in list(self.log) if at > t and n in names]


d = display.Display()
root = d.screen().root
MARK = d.intern_atom("_QUBES_VMWINDOWID")
atom = d.intern_atom


def value(w, name):
    try:
        p = w.get_full_property(atom(name), X.AnyPropertyType)
    except Exception:       # pylint: disable=broad-except
        return None
    return p.value if p else None


def window():
    """The window of the proxy, as dom0's X server has it."""
    def walk(w):
        yield w
        for c in w.query_tree().children:
            yield from walk(c)
    d.sync()
    try:
        for w in walk(root):
            if value(w, "_QUBES_VMWINDOWID") is not None and w.get_attributes().map_state == X.IsViewable:
                return w
    except Exception:       # pylint: disable=broad-except
        pass
    return None


def place(w=None):
    w = w or window()
    if not w:
        return None
    try:
        g, t = w.get_geometry(), w.translate_coords(root, 0, 0)
    except Exception:       # pylint: disable=broad-except
        return None
    return -t.x, -t.y, g.width, g.height


def states():
    w = window()
    return {d.get_atom_name(a).replace("_NET_WM_STATE_", "") for a in (value(w, "_NET_WM_STATE") if w else None) or []}


def until(test, secs=10):
    end = time.monotonic() + secs
    while time.monotonic() < end:
        r = test()
        if r:
            return r
        time.sleep(0.05)
    return test()


def quiet(secs=0.6, limit=8):
    """waits until the backend hears nothing of sizes any more; False: it never ends"""
    end = time.monotonic() + limit
    while time.monotonic() < end:
        t = time.monotonic()
        time.sleep(secs)
        if not b.since(t, "CONFIGURE"):
            return True
    return False


def xd(c):
    sh(f"DISPLAY={OUTER} xdotool {c}")


def shot(name):
    sh(f"import -display {OUTER} -window root {OUT}/{name}.png")


def outer(x, y):
    """from X's pixels to those of the pretended screen. They are the same, unless KWin enlarges X's windows itself."""
    return round((x + 0.5) * ZOOM - 0.5), round((y + 0.5) * ZOOM - 0.5)


def right_picture(name):
    """Is what the screen shows at the window's place the picture of its size, pixel by pixel?"""
    x, y, w, h = place()
    raw = subprocess.run(f"import -display {OUTER} -window root -depth 8 bgra:-", shell=True, capture_output=True, timeout=20, check=False).stdout
    bw, bh = b.size

    def at(px, py):
        ox, oy = outer(x + px, y + py)
        return raw[(oy * SCREEN[0] + ox) * 4:][:3]
    for what, (px, py), want in (("top left", (3, 3), b.CORNER[0]), ("top right", (bw - 4, 3), b.CORNER[1]), ("low left", (3, bh - 4), b.CORNER[2]),
                                 ("low right", (bw - 4, bh - 4), b.CORNER[3]), ("line", (100, 130), b.LINE), ("line across", (130, 100), b.LINE), ("between", (130, 130), b.BG)):
        if ZOOM != 1 and what.startswith("line"):
            continue            # one pixel wide, now blurred
        if px < w and py < h and x + px < geo.width and y + py < geo.height and at(px, py) != want[:3]:
            shot(f"wrong-{name}")
            return f"{what} {px},{py} is {at(px, py).hex()} and not {want[:3].hex()}"
    return ""


def consistent(what):
    """after a change of size: it has come to rest, both sides know the same size, the picture is right"""
    rest = quiet()
    p = until(lambda: place(), 5)
    want = (min(p[2], b.w), min(p[3], b.h)) if p else None
    check(what, rest and p and tuple(b.size) == want, f"window {p}, browser {tuple(b.size)}{'' if rest else ', and it never comes to rest'}")
    time.sleep(0.3)
    wrong = right_picture(what.replace(" ", "-")) if p else "no window"
    check(what + ": picture", not wrong, *([wrong] if wrong else []))


def xft_dpi():
    """the density that the desktop tells X's programs"""
    for line in bytes(value(root, "RESOURCE_MANAGER") or b"").decode("latin-1").splitlines():
        if line.startswith("Xft.dpi:"):
            return line.split()[1]
    return None


def wm(action):
    w = window()
    return sh(f"wmctrl -i -r {hex(w.id)} -b {action}") if w else None


def js(code):
    """a line for KWin"""
    with open(f"{T}/s.js", "w", encoding="ascii") as f:
        f.write(code)
    bus = "dbus-send --session --print-reply --dest=org.kde.KWin"
    n = sh(f"{bus} /Scripting org.kde.kwin.Scripting.loadScript string:{T}/s.js string:s{time.time_ns()}").split()[-1:]
    for path in (f"/Scripting/Script{n[0]}", f"/{n[0]}") if n else ():
        sh(f"{bus} {path} org.kde.kwin.Script.run")


def guid():
    with open(f"{T}/guid.conf", "w", encoding="ascii") as f:
        f.write(f"global: {{ allow_fullscreen = {'true' if CASE == 'fullscreen' else 'false'}; }}\n")
    extra = "-T -p _KDE_NET_WM_COLOR_SCHEME=s:/nonexistent" if WAYLAND else ""
    return subprocess.Popen(f"exec env VCHAN_DOMAIN=0 LD_PRELOAD={BUILD}/grants.so {BUILD}/qubes-guid -f -v -n -d {E['GVP_DOMID']} -t {E['GVP_DOMID']} -N disp1234 -c 0xcc0000 -l 1 -i {T}/icon.png -C {T}/guid.conf {extra}",
                            shell=True, stdout=open(f"{OUT}/guid.log", "a"), stderr=subprocess.STDOUT)


def proxy():
    return subprocess.Popen([f"{BUILD}/gvp-proxy"], stdout=open(f"{OUT}/proxy.log", "a"), stderr=subprocess.STDOUT)


E.update(GVP_DOMID="5", GVP_BRIDGE=E.get("BRIDGE", f"{T}/display.sock"), GVP_LAYOUT=f"{T}/layout", GVP_APP="tor-browser")
with open(f"{T}/layout", "w", encoding="ascii") as f:
    f.write("us++")
sh(f"convert -size 48x48 xc:'#cc0000' PNG32:{T}/icon.png; : > /run/qubes/qubes-clipboard.bin")
geo = root.get_geometry()
ZOOM = int(E["W"]) * int(E["SCREENS"]) / geo.width
SCREEN = int(E["W"]) * int(E["SCREENS"]), int(E["H"])
PICTURE = tuple(map(int, E["PICTURE"].split("x"))) if "PICTURE" in E else (geo.width, geo.height)
say("X screen", f"{geo.width}x{geo.height}", f"each of its pixels is {ZOOM:g} of the screen's", "|", " / ".join(x for x in sh("xrandr -q").splitlines() if " connected" in x))
say("for qvm-start-daemon", "layout", bytes(value(root, "_XKB_RULES_NAMES") or b"").split(b"\0")[:5], "| Xft.dpi", xft_dpi())
b = None if CASE == "browser" else Backend(*PICTURE)
p = proxy()
g = guid()


def browser():
    """the real one"""
    def title():
        w = window()
        return (value(w, "_NET_WM_NAME") or b"").decode() if w else ""
    check("the window opens", until(window, 60))
    until(lambda: title().endswith("Tor Browser"), 30)
    time.sleep(5)
    say("window", place(), "of", (geo.width, geo.height))
    shot("1-start")
    for url, name in (("one" + "a" * 53 + ".onion", "Page one"),):
        xd("key ctrl+l")
        xd(f"type --delay 30 http://{url}/")
        xd("key Return")
        check("a page", until(lambda name=name: title().endswith(name), 30), title())
    time.sleep(2)
    shot("2-page")
    x, y, W, H = place()
    xd("mousemove %d %d" % outer(x + round(300 * SCALE), y + round(353 * SCALE)))
    time.sleep(0.2)
    xd("click 1")
    xd("type --delay 30 large")
    xd("key ctrl+a")
    xd("key ctrl+c")
    time.sleep(1)
    xd("key ctrl+shift+c")
    got = until(lambda: sh("cat /run/qubes/qubes-clipboard.bin"), 5)
    check("clicked, typed, copied to dom0", got == "large", got)
    wm("add,maximized_vert,maximized_horz")
    time.sleep(3)
    say("maximized", place())
    shot("3-maximized")
    sh(f"wmctrl -i -c {hex(window().id)}")
    check("closed: the proxy ends", until(lambda: p.poll() is not None, 30))


def main():
    w = until(window, 20)
    check("the window opens", w)
    if not w:
        return
    time.sleep(0.5)
    say("name", repr((value(w, "_NET_WM_NAME") or b"").decode()), "| frame", list(value(w, "_NET_FRAME_EXTENTS") or []))
    consistent("first size")
    shot("1-open")
    x, y, W, H = place()
    check("all of it is on the screen", x >= 0 and y >= 0 and x + W <= geo.width and y + H <= geo.height, place())

    # the pointer, in the middle and at the edges
    for px, py in ((W // 2, H // 2), (5, 5), (W - 3, H - 3)):
        t = time.monotonic()
        xd("mousemove %d %d" % outer(x + px, y + py))
        time.sleep(0.15)
        xd("click 1")
        got = until(lambda t=t: b.since(t, "BUTTON"), 3)
        check(f"a click at {px},{py}", got and abs(got[0][1][1] - px) <= 1 and abs(got[0][1][2] - py) <= 1 and len(b.since(t, "BUTTON")) == 2, got)
    t = time.monotonic()
    xd("key a")
    got = until(lambda: len(b.since(t, "KEYPRESS")) >= 2 and b.since(t, "KEYPRESS"), 3)
    check("a key", got and [v[4] for _, v in got] == [38, 38], got)

    if CASE == "rescale":
        # the user changes the screen's scale while the window is open
        name = sh("xrandr -q | awk '/ connected/ {print $1; exit}'")
        say("outputs", sh("kscreen-doctor -o")[:600])
        for scale in ("1.5", "1"):
            say(f"scale {scale}", sh(f"kscreen-doctor output.{name}.scale.{scale} 2>&1")[-300:])
            time.sleep(3)
            now = root.get_geometry()
            say("X screen", f"{now.width}x{now.height}", "Xft.dpi", xft_dpi(), "window", place())
            check("still there, and at rest", quiet() and window() and tuple(b.size) == (min(place()[2], b.w), min(place()[3], b.h)), place(), b.size)
        return

    if CASE == "fullscreen":
        b.words(WINDOW_FLAGS, 1, 0)
        check("the browser asks for the full screen and gets it", until(lambda: "FULLSCREEN" in states(), 5), states())
        consistent("full screen")
        shot("2-fullscreen")
        b.words(WINDOW_FLAGS, 0, 1)
        check("and leaves it", until(lambda: "FULLSCREEN" not in states(), 5), states())
        consistent("after the full screen")
        check("as large as before", (place() or ())[2:] == (W, H), place())
        return

    # Qubes' clipboard keys
    t = time.monotonic()
    xd("key ctrl+shift+c")
    check("copied out of the window", until(lambda: sh("cat /run/qubes/qubes-clipboard.bin") == "from the browser", 3), sh("cat /run/qubes/qubes-clipboard.bin"))
    xd("key ctrl+shift+v")
    got = until(lambda: b.since(t, "CLIPBOARD_DATA"), 3)
    check("pasted into the window", got and got[0][1].rstrip(b"\0") == b"from the browser", got)

    # the title; what is in front of it comes from the proxy
    b.title("Another page")
    check("a new title", until(lambda: (value(window(), "_NET_WM_NAME") or b"").decode().endswith("[FM] Another page"), 3), (value(window(), "_NET_WM_NAME") or b"").decode())

    # moved and resized by the program, and as with the mouse
    sh(f"wmctrl -i -r {hex(window().id)} -e 0,120,140,-1,-1")
    consistent("moved")
    for size in ((1101, 703), (777, 555), (1280, 801)):
        sh(f"xdotool windowsize {window().id} {size[0]} {size[1]}")
        consistent("%dx%d" % size)
    x, y, W, H = place()
    f = list(value(window(), "_NET_FRAME_EXTENTS") or [0] * 4)
    xd("mousemove %d %d" % outer(x + 150, y - max(f[2] // 2, 4)))
    xd("mousedown 1")
    for i in range(1, 31):
        xd("mousemove %d %d" % outer(x + 150 + 2 * i, y - max(f[2] // 2, 4) + i))
    xd("mouseup 1")
    consistent("dragged by its title")
    n = place()
    check("it went where it was dragged", n and abs(n[0] - x - 60) <= 2 and abs(n[1] - y - 30) <= 2, (x, y), n)
    sh(f"wmctrl -i -r {hex(window().id)} -e 0,100,100,900,500")
    quiet()
    x, y, W, H = place()
    corner = x + W + max(f[1] - 1, 3), y + H + max(f[3] - 1, 3)
    button = 1
    if not WAYLAND:             # Xfce's corners are hard to hit; everywhere in the window, with Alt
        corner, button = (x + W - 100, y + H - 100), 3
        xd("keydown alt")
    t = time.monotonic()
    xd("mousemove %d %d" % outer(*corner))
    time.sleep(0.2)
    xd(f"mousedown {button}")
    for i in range(1, 41):
        xd("mousemove %d %d" % outer(corner[0] - 5 * i, corner[1] - 3 * i))
        time.sleep(0.02)
    xd(f"mouseup {button}")
    xd("keyup alt")
    consistent("resized by its corner")
    n = place()
    check("it has the size it was given", n and abs(W - n[2] - 200) <= 6 and abs(H - n[3] - 120) <= 6, f"{len(b.since(t, 'CONFIGURE'))} sizes on the way", (W, H), n)
    shot("3-resized")

    if int(E["SCREENS"]) > 1:
        edge = geo.width // int(E["SCREENS"])
        sh(f"wmctrl -i -r {hex(window().id)} -e 0,{edge - 400},150,900,600")
        consistent("across two screens")
        x, y, W, H = place()
        check("half of it on each", x < edge < x + W, place())
        for px in (50, W - 50):
            t = time.monotonic()
            xd("mousemove %d %d" % outer(x + px, y + 300))
            time.sleep(0.15)
            xd("click 1")
            got = until(lambda t=t: b.since(t, "BUTTON"), 3)
            check(f"a click at {px},300", got and abs(got[0][1][1] - px) <= 1, got)
        shot("4-across")
        sh(f"wmctrl -i -r {hex(window().id)} -e 0,{edge + 120},150,-1,-1")
        consistent("on the second screen")

    # largest, smallest and back
    before = place()
    wm("add,maximized_vert,maximized_horz")
    check("maximized", until(lambda: "MAXIMIZED_VERT" in states(), 5) or b.w < geo.width, states())
    consistent("maximized")
    shot("4-maximized")
    wm("remove,maximized_vert,maximized_horz")
    consistent("and back")
    check("as large as before", (place() or ())[2:] == before[2:], before, place())
    b.words(WINDOW_FLAGS, 1, 0)
    time.sleep(1)
    check("the full screen that dom0 has not allowed", "FULLSCREEN" not in states(), states())
    consistent("instead of the full screen")
    b.words(WINDOW_FLAGS, 0, 1)
    wm("remove,maximized_vert,maximized_horz")
    consistent("and back again")
    b.words(WINDOW_FLAGS, 4, 0)
    check("minimized by the browser", until(lambda: "HIDDEN" in {d.get_atom_name(a).replace("_NET_WM_STATE_", "") for a in value(w, "_NET_WM_STATE") or []} or not window(), 5))
    sh(f"wmctrl -i -a {hex(w.id)}")
    consistent("called back")

    # dom0's daemon is started again
    global g
    g.terminate()
    g.wait()
    check("without dom0's daemon there is no window", until(lambda: not window(), 5))
    g = guid()
    check("it comes back with a new one", until(window, 15))
    consistent("with a new daemon")

    # the browser makes itself smaller
    t = time.monotonic()
    sh(f"wmctrl -i -c {hex(window().id)}")
    check("closing reaches the browser", until(lambda: b.since(t, "CLOSE"), 5))
    check("the proxy ends with its browser", until(lambda: p.poll() is not None, 20))
    check("no window is left", until(lambda: not window(), 5))


try:
    (browser if CASE == "browser" else main)()
finally:
    shot("9-end")
    for q in (g, p):
        if q.poll() is None:
            q.kill()
if WAYLAND and sh("kwin_wayland --version").split()[-1:] >= ["6"]:
    # KWin has Plasma's fonts module set it; gvpool-manager reads it
    want = str(round(96 * SCALE)) if E["ENLARGE"] == "programs" else "96"
    check("the desktop says how large to draw", xft_dpi() in (want, None if want == "96" else want), xft_dpi())
say("guid", sh(f"grep -vE 'sending|created|cmd|^$' {OUT}/guid.log | sort | uniq -c | sort -rn | head -5"))
print("done", flush=True)
