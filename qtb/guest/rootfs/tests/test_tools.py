#!/usr/bin/env python3
"""
test_tools.py - the build tools whose mistakes no run of the browser shows.

  mkbase.expand     what an entry of config/base-paths.txt stands for
  closure.py lost   finds failed lookups and thinned-out directories
  mkprefetch.py     the list does not depend on what a run measured
  probecmp.py diff  what is a difference, and which ones a list excuses
  usecheck.py       sees each defect it is there for
  memsample.py      the end of the browser is not the end of the sound server
  PROBE_RUN         the size of the screen in the tests and in the build

Works on small trees made for the run; needs no build.
"""
import contextlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOTFS = os.path.dirname(HERE)
TOOLS = os.path.join(ROOTFS, "tools")
sys.dont_write_bytecode = True
sys.path.insert(0, TOOLS)
import memsample  # noqa: E402
import mkbase  # noqa: E402
import probecmp  # noqa: E402
import usecheck  # noqa: E402


class Tree(unittest.TestCase):
    def setUp(self):
        self.top = tempfile.mkdtemp(prefix="qtb-test-tools-")
        self.addCleanup(shutil.rmtree, self.top)

    def put(self, path, content=b"x"):
        full = self.top + path
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "wb") as f:
            f.write(content if isinstance(content, bytes) else content.encode())
        return full

    def link(self, path, target):
        os.makedirs(os.path.dirname(self.top + path), exist_ok=True)
        os.symlink(target, self.top + path)

    def tool(self, name, *args):
        return subprocess.run([sys.executable, "-B", os.path.join(TOOLS, name), *args],
                              capture_output=True, text=True, check=False)


class BrowserProcs(Tree):
    def test_sound_server_does_not_count(self):
        pids = []
        for name in ("./firefox.real", "/usr/bin/pulseaudio"):
            proc = subprocess.Popen([name, "60"], executable="/bin/sleep")
            self.addCleanup(proc.wait)
            self.addCleanup(proc.kill)
            pids.append(proc.pid)
            while memsample.proc_kind(proc.pid) == "?":     # its name is there a moment after exec
                time.sleep(0.001)
        self.put("/cgroup.procs", "%d\n%d\n" % tuple(pids))
        self.assertEqual(memsample.cg_procs(self.top), pids)
        self.assertEqual(memsample.browser_procs(self.top), pids[:1])


class Expand(Tree):
    def test_directory_is_taken_whole(self):
        self.put("/a/cursors/left_ptr")
        self.link("/a/cursors/default", "left_ptr")
        self.link("/a/cursors/gone", "nowhere")
        self.put("/a/cursors/sub/file")
        self.put("/a/other")
        self.assertEqual(sorted(mkbase.expand(self.top, "/a/cursors/")),
                         ["/a/cursors", "/a/cursors/default", "/a/cursors/gone", "/a/cursors/left_ptr",
                          "/a/cursors/sub", "/a/cursors/sub", "/a/cursors/sub/file"])

    def test_pattern(self):
        self.put("/usr/lib/pulse-17/modules/m.so")
        self.assertEqual(mkbase.expand(self.top, "/usr/lib/pulse-*/modules/m.so"), ["/usr/lib/pulse-17/modules/m.so"])

    def test_nothing_there(self):
        self.assertEqual(mkbase.expand(self.top, "/usr/lib/pulse-*/modules/m.so"), [])
        self.assertEqual(mkbase.expand(self.top, "/a/cursors/"), [])


class Lost(Tree):
    def lost(self, missing=(), listed=(), exclude=""):
        access = self.put("/access.json", json.dumps(
            {"requested": {p: {"flags": "D", "t": 0} for p in listed}, "real": {},
             "missing": dict.fromkeys(missing, 1)}))
        excludes = self.put("/exclude", exclude)
        for d in ("/pool", "/root"):
            os.makedirs(self.top + d, exist_ok=True)
        run = self.tool("closure.py", "lost", access, "--pool", self.top + "/pool", "--root", self.top + "/root",
                        "--exclude", excludes)
        return run.returncode, run.stdout.split()

    def test_failed_lookup(self):
        self.put("/pool/usr/lib/a.so")
        self.assertEqual(self.lost(["/usr/lib/a.so", "/usr/lib/b.so"]), (1, ["/usr/lib/a.so"]))
        self.assertEqual(self.lost(["/usr/lib/a.so"], exclude="/usr/lib/a.*"), (0, []))

    def test_directory_with_fewer_entries(self):
        for name in "ab":
            self.put("/pool/usr/share/d/" + name)
        self.put("/root/usr/share/d/a")
        self.assertEqual(self.lost(listed=["/usr/share/d"]), (1, ["/usr/share/d/b"]))
        self.assertEqual(self.lost(listed=["/usr/share/d"], exclude="/usr/share/d/b"), (0, []))
        self.put("/root/usr/share/d/b")
        self.assertEqual(self.lost(listed=["/usr/share/d"]), (0, []))

    def test_run_time_directories_do_not_count(self):
        self.put("/pool/dev/null")
        self.assertEqual(self.lost(listed=["/dev"]), (0, []))


class Prefetch(Tree):
    def make(self, files, order, *extra):
        access = self.put("/access.json", json.dumps(
            {"real": {p: {"flags": "R", "n": i, "t": i / 10} for i, p in enumerate(order)}}))
        resident = self.put("/resident.txt", "# header\n" + "".join("%d %d %s\n" % (r, t, p)
                                                                    for p, (r, t) in files.items()))
        run = self.tool("mkprefetch.py", access, resident, *extra)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout

    def test_choice_and_order(self):
        big = 1 << 20
        text = self.make({"/b": (big, big), "/a": (big, big), "/small": (4096, 4096), "/sparse": (big, 100 * big)},
                         ["/b", "/small", "/sparse", "/a"])
        self.assertEqual([line for line in text.splitlines() if not line.startswith("#")], ["/b", "/a"])

    def test_measuring_again_changes_nothing(self):
        big = 1 << 20
        first = self.make({"/a": (big, big), "/b": (big, big)}, ["/a", "/b"])
        old = self.put("/old.list", first)
        again = self.make({"/a": (big - 4096, big), "/b": (big, big)}, ["/b", "/a"], "--keep-order", old)
        self.assertEqual(first, again)
        self.assertFalse(any(c.isdigit() for line in first.splitlines() if line.startswith("#") for c in line))
        more = self.make({p: (big, big) for p in ("/a", "/b", "/c")}, ["/b", "/a", "/c"], "--keep-order", old)
        self.assertEqual(more.split()[-3:], ["/b", "/a", "/c"])


class ProbeCompare(Tree):
    base = {}

    def diff(self, patterns=None, **changed):
        """Exit status of "diff" between two runs that report the same but for CHANGED, and what it printed."""
        paths = []
        for name, values in (("a", self.base), ("b", changed)):
            lines = [{"note": "not a report"}] + [
                {"report": dict({"stage": stage, "t": name if stage == "clock" else 1}, **values.get(stage, {}))}
                for stage in probecmp.PAGES[0]]
            paths.append(self.put("/" + name, "".join(json.dumps(line) + "\n" for line in lines)))
        if patterns is not None:
            paths.append(self.put("/list", "# comment\n" + "\n".join(patterns) + "\n"))
        run = self.tool("probecmp.py", "diff", *paths)
        return run.returncode, run.stdout

    def test_time_only(self):
        status, text = self.diff()
        self.assertEqual(status, 0)
        self.assertIn("1 differ in the time (clock.t), 0 as listed, 0 otherwise", text)

    def test_difference(self):
        self.assertEqual(self.diff(nav={"serial": True})[0], 1)
        self.assertEqual(self.diff(nav={"serial": True}, patterns=["webgl.*"])[0], 1)
        self.assertEqual(self.diff(nav={"serial": True}, patterns=["nav.*"])[0], 0)

    def test_list_must_not_go_stale(self):
        self.assertEqual(self.diff(patterns=["nav.serial"])[0], 1)
        self.assertEqual(self.diff(patterns=["?nav.serial"])[0], 0)
        self.assertEqual(self.diff(nav={"serial": True}, patterns=["?nav.serial"])[0], 0)

    def test_modifier_key_about_itself(self):
        def pressed(key, **state):
            return {"events": {"ev": [dict({"type": "keydown", "key": key, "metaKey": False, "mods": ""}, **state)]}}

        def compare(first, second):
            self.base = first
            return self.diff(**second)[0]
        self.assertEqual(compare(pressed("Meta"), pressed("Meta", metaKey=True)), 0)
        self.assertEqual(compare(pressed("NumLock"), pressed("NumLock", mods="NumLock")), 0)
        self.assertEqual(compare(pressed("a"), pressed("a", metaKey=True)), 1)
        self.assertEqual(compare(pressed("a"), pressed("a", mods="NumLock")), 1)
        self.assertEqual(compare(pressed("Meta"), pressed("Meta", type="keyup")), 1)

    def test_missed_steps_of_a_clock(self):
        """A busy machine makes the page miss steps; another clock has other steps."""
        for key, usual, busy, others in (
                ("date.gran", "16,17", ("16,17,33", "16,17,33,34", "17,16"),
                 ("1,16,17", "33,34", "100", "", "!NS_ERROR", None)),
                ("perf.gran", "16.667", ("16.667,33.334", "33.334,16.667"),
                 ("1.000,16.667", "33.334", "16.668", "", 7))):
            self.base = {"misc": {key: usual}}
            for value in busy:
                self.assertEqual(self.diff(misc={key: value})[0], 0, (key, value))
            for value in others:
                status, text = self.diff(misc={key: value})
                self.assertEqual(status, 1, (key, value))
                self.assertIn("DIFFERENT: misc." + key, text)
        self.base = {}
        self.assertEqual(self.diff(misc={"date.gran": "16,17"})[0], 1)
        self.base = {"misc": {"other": "16,17"}}
        self.assertEqual(self.diff(misc={"other": "16,17,33"})[0], 1)

    def test_page_that_stopped_half_way(self):
        path = self.put("/a", json.dumps({"report": {"stage": "start", "t": 1}}) + "\n")
        self.assertNotEqual(self.tool("probecmp.py", "diff", path, path).returncode, 0)


class ProbeScreen(unittest.TestCase):
    """QTB_NATIVE_SCREEN is for the tests; what the build traces does not follow it."""

    def probe_options(self, script, **env):
        """PROBE_RUN as SCRIPT has it, which sources lib/common.sh in its first lines."""
        with open(os.path.join(ROOTFS, script), encoding="utf-8") as f:
            head = f.read().split("\nneed_root\n")[0]
        inherited = {k: v for k, v in os.environ.items() if k != "QTB_NATIVE_SCREEN"}
        return subprocess.run(["bash", "-c", head + '\necho "${PROBE_RUN[@]}"', os.path.join(ROOTFS, script)],
                              env=dict(inherited, **env), capture_output=True, text=True, check=True).stdout

    def test_screen(self):
        small = {"QTB_NATIVE_SCREEN": "1366x768"}
        self.assertIn("--screen 1920x1080x24 ", self.probe_options("tests/probe-parity.sh"))
        self.assertIn("--screen 1366x768x24 ", self.probe_options("tests/probe-parity.sh", **small))
        self.assertIn("--screen 1920x1080x24 ", self.probe_options("steps/30-trace.sh", **small))


def icon_cache(directory, icon):
    """An icon-theme.cache with one icon: hash table of one bucket, one directory."""
    head = struct.pack(">HHII", 1, 0, 12, 20)
    hashes = struct.pack(">II", 1, 28)                                 # at 12
    dirs = struct.pack(">II", 1, 52)                                   # at 20
    entry = struct.pack(">III", 0xffffffff, 52 + len(directory) + 1, 40)   # at 28
    images = struct.pack(">IHHI", 1, 0, 0, 0)                          # at 40
    return head + hashes + dirs + entry + images + directory.encode() + b"\0" + icon.encode() + b"\0"


class Use(Tree):
    """A root that passes, and one defect at a time."""

    def setUp(self):
        super().setUp()
        theme = usecheck.THEME
        self.put(theme + "/cursors/left_ptr", b"Xcur....")
        self.link(theme + "/cursors/arrow", "left_ptr")
        self.put(theme + "/16x16/ui/dot.png")
        self.put(theme + "/icon-theme.cache", icon_cache("16x16/ui", "dot"))
        loader = "/usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/2.10.0/"
        self.put(loader + "loaders/libpixbufloader_svg.so")
        self.put(loader + "loaders.cache", '"%sloaders/libpixbufloader_svg.so"\n' % loader)
        self.put("/usr/share/mime/mime.cache",
                 struct.pack(">HHI", 1, 2, 8) + struct.pack(">III", 1, 20, 31) + b"text/alias\0text/plain\0")
        self.put("/usr/share/mime/text/plain.xml")
        self.put("/etc/pulse/client.conf",
                 "autospawn = yes\ndaemon-binary = /usr/bin/pulseaudio\nextra-arguments = -n -F /etc/pulse/null.pa\n")
        self.put("/etc/pulse/null.pa", "load-module module-null-sink\nload-module module-native-protocol-unix\n")
        os.chmod(self.put("/usr/bin/pulseaudio"), 0o755)
        for module in ("module-null-sink", "module-native-protocol-unix"):
            self.put("/usr/lib/pulse-17/modules/%s.so" % module)
        self.put(usecheck.POLICIES, json.dumps({"policies": usecheck.WANTED_POLICIES}))
        self.names = {"arrow": True, "left_ptr": True, "boat": False}

    def failures(self, source=None):
        root = usecheck.Root(self.top)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            usecheck.check_cursors(root, self.names, source)
            usecheck.check_dialogs(root)
            usecheck.check_sound(root)
            usecheck.check_policies(root)
        found = [line for line in out.getvalue().splitlines() if line.startswith("FAIL: ")]
        self.assertEqual(root.failures, len(found))
        return found

    def fails(self, text, source=None):
        found = self.failures(source)
        self.assertEqual(len(found), 1, found)
        self.assertIn(text, found[0])

    def test_complete(self):
        self.assertEqual(self.failures(), [])

    def test_pointer_missing(self):
        self.names["wait"] = True
        self.fails("no pointer wait")

    def test_pointer_link_leads_nowhere(self):
        self.link(usecheck.CURSORS + "/help", "question_arrow")
        self.fails("help leads nowhere")

    def test_absent_is_checked(self):
        self.link(usecheck.CURSORS + "/boat", "left_ptr")
        self.fails("the list calls it absent")

    def test_agent_table(self):
        source = self.put("/vmside.c", 'static struct supported_cursor supported_cursors[] = {\n'
                          '    { "arrow", XC_arrow },\n    { "left_ptr", XC_left_ptr },\n'
                          '    // { "nwse-resize",x11::None},\n    /* { "old", 1 }, */\n    { "boat", XC_boat },\n};\n')
        self.assertEqual(self.failures(source), [])
        del self.names["boat"]
        self.fails("cursor boat is only in the agent's table", source)

    def test_icon_missing(self):
        os.unlink(self.top + usecheck.THEME + "/16x16/ui/dot.png")
        self.fails("lists 1 icons")

    def test_svg_loader_missing(self):
        os.unlink(self.top + "/usr/lib/x86_64-linux-gnu/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader_svg.so")
        self.fails("SVG loader")

    def test_file_type_missing(self):
        os.unlink(self.top + "/usr/share/mime/text/plain.xml")
        self.fails("text/plain")

    def test_sound(self):
        for path, content, text in (
                ("/etc/pulse/client.conf.d/x.conf", "autospawn = no\n", "client.conf.d/x.conf"),
                ("/etc/pulse/null.pa", "load-module module-null-sink\n", "script loads"),
                ("/etc/pulse/client.conf", "autospawn = no\ndaemon-binary = /usr/bin/pulseaudio\n"
                                           "extra-arguments = -F /etc/pulse/null.pa\n", "on demand")):
            with self.subTest(path):
                old = None
                if os.path.exists(self.top + path):
                    with open(self.top + path, "rb") as f:
                        old = f.read()
                self.put(path, content)
                self.fails(text)
                if old is None:
                    os.unlink(self.top + path)
                else:
                    self.put(path, old)

    def test_sound_server_missing(self):
        os.unlink(self.top + "/usr/bin/pulseaudio")
        self.fails("the sound server /usr/bin/pulseaudio is missing")

    def test_policy_without_web_serial(self):
        self.put(usecheck.POLICIES, json.dumps({"policies": {"DisableAppUpdate": True, "ExtensionUpdate": False}}))
        self.fails("policies.json sets")


if __name__ == "__main__":
    unittest.main()
