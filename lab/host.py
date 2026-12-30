# runs the sandbox in several configurations; results go to lab-out/
import collections, glob, json, os, re, subprocess, sys, time
ROOT, OUT, RUNSC = "/lab/root", "/lab/out", "/lab/gvisor/runsc"
IDS = 1048576
os.makedirs(OUT, exist_ok=True)
def config(d, seccomp=None, env=()):
    t = lambda dst, ty, *o: {"destination": dst, "type": ty, "source": ty, "options": list(o)}
    ids = [{"containerID": 0, "hostID": IDS, "size": 65536}]
    m = [t("/proc", "proc"), t("/dev", "tmpfs", "nosuid", "mode=755"), t("/dev/pts", "devpts", "newinstance", "ptmxmode=0666", "mode=0620"),
         t("/dev/shm", "tmpfs", "nosuid", "nodev", "mode=1777"), t("/sys", "sysfs", "ro"), t("/run", "tmpfs", "nosuid", "nodev", "mode=1777"),
         t("/tmp", "tmpfs", "nosuid", "nodev", "mode=1777"), {"destination": "/gvp/fb", "type": "bind", "source": d + "/fb", "options": ["bind", "rw"]}]
    c = {"ociVersion": "1.0.2", "hostname": "localhost", "root": {"path": ROOT, "readonly": False},
         "process": {"terminal": False, "user": {"uid": 1000, "gid": 1000}, "cwd": "/", "args": ["/bin/sh", "/lab/inside.sh"],
                     "env": ["PATH=/usr/bin:/bin", *env], "noNewPrivileges": True, "capabilities": {}},
         "mounts": m, "linux": {"namespaces": [{"type": n} for n in ("pid", "ipc", "uts", "mount", "network", "user")], "uidMappings": ids, "gidMappings": ids}}
    if seccomp:
        c["linux"]["seccomp"] = {"defaultAction": "SCMP_ACT_ERRNO", "defaultErrnoRet": 38, "architectures": ["SCMP_ARCH_X86_64"],
                                 "syscalls": [{"names": sorted(seccomp), "action": "SCMP_ACT_ALLOW"}]}
    return c
def host_side():
    r = []
    for p in filter(str.isdigit, os.listdir("/proc")):
        try: c = open(f"/proc/{p}/cmdline").read().split("\0"); st = open(f"/proc/{p}/status").read()
        except OSError: continue
        if "runsc" in c[0] or "gofer" in c[:4]:
            e = {"arg": " ".join(x for x in c if x in ("boot", "gofer", "run")) or c[0][-30:]}
            for k in ("Name", "Uid", "CapEff", "Seccomp", "Threads", "VmRSS"): e[k] = next((" ".join(l.split(":")[1].split()) for l in st.split("\n") if l.startswith(k + ":")), None)
            r.append(e)
    return r
def run(name, flags=(), seccomp=None, env=(), trace=False, timeout=400):
    d = f"/lab/run/{name}"; subprocess.run(["rm", "-rf", d]); os.makedirs(d + "/fb"); os.makedirs(d + "/log")
    os.chown(d + "/fb", IDS + 1000, IDS + 1000); os.chmod(d, 0o711)
    json.dump(config(d, seccomp, env), open(d + "/config.json", "w"))
    cmd = [RUNSC, "--root", "/lab/run/state", "--platform=systrap", "--network=none", "--ignore-cgroups", "--overlay2=root:memory", "--host-uds=none", *flags]
    cmd += ["--debug", "--debug-log", d + "/log/"]
    if trace: cmd += ["--strace"]
    t = time.time()
    p = subprocess.Popen(cmd + ["run", "-bundle", d, name], stdin=subprocess.DEVNULL, stdout=open(d + "/out", "w"), stderr=subprocess.STDOUT)
    time.sleep(5); hs = host_side()
    try: rc = p.wait(timeout)
    except subprocess.TimeoutExpired: rc = "timeout"; p.kill()
    subprocess.run([RUNSC, "--root", "/lab/run/state", "delete", "-force", name], capture_output=True)
    txt = open(d + "/out", errors="replace").read()
    res = next((json.loads(l[10:]) for l in txt.split("\n") if l.startswith("LABRESULT ")), {"none": txt[-1500:]})
    logs = "".join(open(f, errors="replace").read() for f in glob.glob(d + "/log/*boot*")) if not trace else ""
    hostfs = sorted(set(re.findall(r"HostFS\w*[:=]\s?\w+", logs)))[:4]; sec = sorted(set(re.findall(r"SECURITY: [^\n]{0,160}", logs)))[:5]
    r = dict(name=name, rc=rc, wall=round(time.time() - t, 1), host=hs, hostfs=hostfs, sec=sec, inside=res)
    json.dump(r, open(f"{OUT}/{name}.json", "w")); print(name, "rc", rc, "wall", r["wall"], flush=True)
    return d
def traced(d):
    by = collections.defaultdict(collections.Counter)
    for f in glob.glob(d + "/log/*"):
        for l in open(f, errors="replace"):
            m = re.search(r"\] \[ *\d+(?:\( *\d+\))?: *\d+(?:\( *\d+\))?\] (.*?) E (\w+)\(", l)
            if m: by[m[1]][m[2]] += 1
    return by
part = sys.argv[1]
short, light = ["LAB_SHORT=1"], ["LAB_SCALE=0.02"]
if part == "profile":
    d = run("trace", ["--directfs=false"], env=["LAB_NOPROBE=1", *light], trace=True, timeout=500)
    by = traced(d)
    json.dump({k: dict(v) for k, v in by.items()}, open(f"{OUT}/sys.json", "w"))
    skip = {"python3", "sh", "python3.13", "mkdir", "chmod", "sleep"}
    names = {n for v in by.values() for n in v if not n.startswith("sys_")}
    json.dump(sorted({n for k, v in by.items() if k not in skip for n in v}), open(f"{OUT}/needed.json", "w"))
    run("profile-long", ["--directfs=false"], seccomp=names)
    for i in range(3):
        run(f"p-nodirectfs{i}", ["--directfs=false"], env=short)
        run(f"p-profile{i}", ["--directfs=false"], seccomp=names, env=short)
if part == "directfs":
    for i in range(4):
        run(f"now{i}", env=short)
        run(f"nodirectfs{i}", ["--directfs=false"], env=short)
if part == "prefs":
    run("base-long", ["--directfs=false"])
    run("parentjit", ["--directfs=false"], env=['LAB_PREFS=user_pref("javascript.options.main_process_disable_jit", true);;'])
    run("safer", ["--directfs=false"], env=['LAB_PREFS=user_pref("browser.security_level.security_slider", 2);;', *short])
