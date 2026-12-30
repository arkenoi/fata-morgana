import json, os, socket, subprocess, sys, time
B = "/opt/tor-browser/Browser"
env = dict(PATH="/usr/bin:/bin", HOME="/home/user", USER="user", LOGNAME="user", DISPLAY=":0", TOR_PROVIDER="none",
           TOR_SOCKS_IPC_PATH="/run/qtb/socks/socks.sock", DBUS_SESSION_BUS_ADDRESS="disabled:", GSETTINGS_BACKEND="memory")
if os.environ.get("LAB_PREFS"):
    open(B + "/TorBrowser/Data/Browser/profile.default/user.js", "a").write(os.environ["LAB_PREFS"].replace(";;", ";\n") + "\n")
out = {}
t0 = time.time()
log = open("/tmp/ff.log", "wb")
ff = subprocess.Popen(["./firefox.real", "--marionette", "--remote-allow-system-access"], cwd=B, env=env, stdout=log, stderr=log)
s = None
while s is None and time.time() - t0 < 120:
    try: s = socket.create_connection(("127.0.0.1", 2828), 2)
    except OSError:
        time.sleep(0.05)
        if ff.poll() is not None: break
if s: s.settimeout(200)
n = 0
def rd():
    b = b""
    while not b.endswith(b":"):
        c = s.recv(1)
        if not c: raise EOFError
        b += c
    k = int(b[:-1]); d = b""
    while len(d) < k: d += s.recv(k - len(d))
    return json.loads(d)
def cmd(name, **a):
    global n
    n += 1
    m = json.dumps([0, n, name, a]); s.sendall(f"{len(m)}:{m}".encode())
    r = rd()
    if r[2]: raise RuntimeError(json.dumps(r[2])[:600])
    return r[3]
def step(name, f):
    try: out[name] = f()
    except Exception as e: out[name] = "FAILED " + repr(e)[:700]
def script(src, asy=False):
    r = cmd("WebDriver:ExecuteAsyncScript" if asy else "WebDriver:ExecuteScript", script=src, args=[], scriptTimeout=60000, newSandbox=True)
    return r.get("value")
def ctx(c): cmd("Marionette:SetContext", value=c)
PREFS = """security.sandbox.content.level security.sandbox.socket.process.level security.sandbox.content.headless layers.gpu-process.enabled webgl.disabled webgl.out-of-process webgl.allow-in-parent
javascript.options.main_process_disable_jit javascript.options.ion javascript.options.baselinejit javascript.options.blinterp javascript.options.wasm javascript.options.asmjs javascript.options.native_regexp
javascript.options.content_process_write_protect_code dom.xslt.enabled gfx.font_rendering.graphite.enabled gfx.font_rendering.opentype_svg.enabled mathml.disabled svg.disabled dom.serviceWorkers.enabled
memory.phc.enabled memory.phc.min_ram_mb dom.ipc.processCount fission.autostart dom.ipc.forkserver.enable media.peerconnection.enabled dom.webgpu.enabled media.av1.enabled image.avif.enabled image.jxl.enabled pdfjs.disabled browser.security_level.security_slider network.http.http3.enable""".split()
def web():
    ctx("content"); cmd("WebDriver:SetTimeouts", pageLoad=60000, script=60000)
    t = time.time(); cmd("WebDriver:Navigate", url="http://bench-one.example.com/bench?" + os.environ.get("LAB_SCALE", "1"))
    end = time.time() + 70
    while time.time() < end:
        x = cmd("WebDriver:GetTitle")["value"]
        if x and x.startswith("{"): return dict(total=round(time.time() - t, 2), parts=json.loads(x))
        time.sleep(0.1)
    return "no answer, title " + repr(x)
def procs():
    r = []
    for p in sorted(filter(str.isdigit, os.listdir("/proc")), key=int):
        try:
            c = open(f"/proc/{p}/cmdline").read().split("\0"); st = open(f"/proc/{p}/status").read()
        except OSError: continue
        e = {"pid": p, "args": (c[0].split("/")[-1] + " ... " + " ".join(c[-4:]))[:160], "name": st.split("\n")[0]}
        for k in ("Seccomp", "NoNewPrivs", "Uid", "CapEff"):
            e[k] = next((l.split(":")[1].strip() for l in st.split("\n") if l.startswith(k + ":")), None)
        for f in ("ns/user", "ns/net", "ns/ipc", "ns/pid", "root"):
            try: e[f] = os.readlink(f"/proc/{p}/{f}")
            except OSError as x: e[f] = "E" + str(x.errno)
        r.append(e)
    return r
if s is None: out["start"] = "FAILED, exit " + str(ff.poll())
else:
    rd()
    step("session", lambda: cmd("WebDriver:NewSession", capabilities={}).get("capabilities", {}).get("browserVersion"))
    out["ready_s"] = round(time.time() - t0, 2)
    time.sleep(1)
    ctx("chrome")
    step("prefs", lambda: script("const o={};for(const p of %s){const t=Services.prefs.getPrefType(p);o[p]=t==128?Services.prefs.getBoolPref(p):t==64?Services.prefs.getIntPref(p):t==32?Services.prefs.getStringPref(p):null}return o" % json.dumps(PREFS)))
    step("https", lambda: script("for(const p of ['dom.security.https_only_mode','dom.security.https_only_mode_pbm','dom.security.https_first','dom.security.https_first_pbm'])Services.prefs.setBoolPref(p,false);return 1"))
    step("sandbox", lambda: script("""const done=arguments[arguments.length-1];const {Troubleshoot}=ChromeUtils.importESModule("resource://gre/modules/Troubleshoot.sys.mjs");
      Troubleshoot.snapshot().then(s=>done({sandbox:s.sandbox,startup:s.startupCache,procs:s.processes,gfx:{comp:s.graphics.windowLayerManagerType,webgl:s.graphics.webgl1Renderer,sw:s.graphics.webgl1WSIInfo}}),e=>done("ERR "+e))""", True))
    step("web", web)
    out["procs"] = procs()
    if not os.environ.get("LAB_SHORT"):
        def tabs():
            for h in ("b.example.org", "c.example.net", "d.example.edu"):
                w = cmd("WebDriver:NewWindow", type="tab")["handle"]; cmd("WebDriver:SwitchToWindow", handle=w, focus=True); r = web()
            return r if isinstance(r, str) else r["total"]
        step("tabs", tabs)
        step("print", lambda: len(cmd("WebDriver:Print")["value"]))
        step("shot", lambda: len(cmd("WebDriver:TakeScreenshot", full=False)["value"]))
        step("click", lambda: cmd("WebDriver:PerformActions", actions=[{"type": "key", "id": "k", "actions": [{"type": "keyDown", "value": "\ue00c"}, {"type": "keyUp", "value": "\ue00c"}]}]) and 1)
        def dl():
            ctx("chrome")
            r = script("""const done=arguments[arguments.length-1];const {Downloads}=ChromeUtils.importESModule("resource://gre/modules/Downloads.sys.mjs");
              Downloads.fetch({url:"http://f.example.com/file.bin",isPrivate:true},"/tmp/dl.bin").then(()=>IOUtils.stat("/tmp/dl.bin")).then(s=>done(s.size),e=>done("ERR "+e))""", True)
            ctx("content"); return r
        step("download", dl)
        def level():
            ctx("chrome")
            return script("""const done=arguments[arguments.length-1];(async()=>{for(const u of ["resource://gre/modules/SecurityLevel.sys.mjs","resource:///modules/SecurityLevel.sys.mjs","moz-src:///toolkit/components/securitylevel/SecurityLevel.sys.mjs"]){try{const t=await (await fetch(u)).text();const i=t.indexOf("kSecuritySettings");return t.slice(i,i+3500)}catch(e){}}return "not found"})().then(done)""", True)
        step("level", level)
    time.sleep(1)
    out["alive"] = ff.poll() is None
    try: cmd("Marionette:Quit", flags=["eForceQuit"])
    except Exception: pass
    try: ff.wait(20)
    except Exception: ff.kill()
probe = """import ctypes, os
l = ctypes.CDLL(None, use_errno=True); r = []
u = os.getuid()
r.append(("unshare user+mnt", l.unshare(0x10020000), ctypes.get_errno()))
try:
    open("/proc/self/setgroups", "w").write("deny"); open("/proc/self/uid_map", "w").write("0 %d 1" % u)
except OSError as e: r.append(("map", str(e)))
os.makedirs("/tmp/q/u", exist_ok=True); os.makedirs("/tmp/q/w", exist_ok=True); os.makedirs("/tmp/q/m", exist_ok=True)
for n, a in (("tmpfs", (b"x", b"/tmp/q/m", b"tmpfs", 0, None)), ("overlay", (b"o", b"/tmp/q/m", b"overlay", 0, b"lowerdir=/usr,upperdir=/tmp/q/u,workdir=/tmp/q/w"))):
    ctypes.set_errno(0); r.append((n, l.mount(*a), ctypes.get_errno()))
for n, nr, a in (("shmget", 29, (0, 4096, 0o1600)), ("mq_open", 240, (b"m", 0o102, 0o600, None)), ("keyctl", 250, (0, -3, 0)), ("ptrace", 101, (0, 0, 0, 0)), ("socket inet", 41, (2, 1, 0)), ("socket raw netlink", 41, (16, 3, 0))):
    ctypes.set_errno(0); v = l.syscall(nr, *a); r.append((n, "ok" if v >= 0 else "no", ctypes.get_errno()))
print(r)"""
if not os.environ.get("LAB_NOPROBE"):
    out["probe"] = subprocess.run([sys.executable, "-c", probe], capture_output=True, text=True).stdout.strip()
out["fflog"] = [l for l in open("/tmp/ff.log", errors="replace").read().split("\n") if any(k in l.lower() for k in ("sandbox", "seccomp", "crash", "assert", "namespace"))][:20]
out["xlog"] = open("/tmp/x.log", errors="replace").read()[-400:]
print("LABRESULT " + json.dumps(out), flush=True)
