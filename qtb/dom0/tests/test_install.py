#!/usr/bin/python3
"""install.sh and uninstall.sh against the PATH shims of mock_qubes.py.

No Qubes system is involved: what is checked is the logic of the scripts
(which commands they issue in which state, idempotency, refusal cases), not
the behaviour of the real qvm-* tools. Each test gets its own model state,
call log and file-system root (QTB_DESTDIR).
"""

import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from helpers import take_signals_as_a_terminal_would  # pylint: disable=wrong-import-position

HERE = os.path.dirname(os.path.abspath(__file__))
DOM0 = os.path.dirname(HERE)
KERNEL_SOURCES = os.path.join(os.path.dirname(DOM0), "kernel", "qubes-kernel-dir")
QREXEC_SRC = os.environ.get("QTB_QREXEC_SRC", "")
ADMIN_SRC = os.environ.get("QTB_ADMIN_SRC", "")
SHIMS = (
    "qvm-check qvm-create qvm-features qvm-kill qvm-ls qvm-pool qvm-prefs "
    "qvm-remove qvm-run qvm-tags qvm-volume qubes-prefs qubesd-query sudo xrandr"
).split()
FALLBACK_COMMON = "root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet \n"
FALLBACK_NOPCI = "clocksource=tsc swiotlb=noforce\n"
KERNEL = "qtb-6.18.71"  # of the bundles that make_dist makes
LOCK = "run/qubes/qtb-install.lock"
setUpModule = take_signals_as_a_terminal_would
# DESIGN.md section 7 for the Tor qube of these tests.
POLICY_RULES = """\
qtb.SocksMux + @tag:qtb @default allow target=sys-whonix
qtb.Socks    + @tag:qtb @default allow target=sys-whonix
qtb.SocksMux * @anyvm @anyvm deny
qtb.Socks    * @anyvm @anyvm deny
qtb.SocksMux * @anyvm @adminvm deny
qtb.Socks    * @anyvm @adminvm deny
qubes.ClipboardPaste * @tag:qtb @anyvm ask
*            * @tag:qtb @anyvm deny notify=no
*            * @tag:qtb @adminvm deny notify=no
"""


class InstallTestCase(unittest.TestCase):
    """Common fixture: a sandbox, a model with a Tor qube, one bundle."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="qtb-install-test-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.root = os.path.join(self.tmp, "root")
        # dom0 has this directory from boot; the scripts keep their lock there.
        os.makedirs(os.path.join(self.root, "run", "qubes"))
        self.state_path = os.path.join(self.tmp, "state.json")
        self.log_path = os.path.join(self.tmp, "calls.log")
        bindir = os.path.join(self.tmp, "bin")
        os.makedirs(bindir)
        names = list(SHIMS)
        if QREXEC_SRC:
            names.append("qubes-policy-lint")
        for name in names:
            os.symlink(os.path.join(HERE, "mock_qubes.py"), os.path.join(bindir, name))
        self.env = dict(
            os.environ,
            PATH=bindir + os.pathsep + os.environ["PATH"],
            MOCK_STATE=self.state_path,
            MOCK_LOG=self.log_path,
            MOCK_QREXEC_SRC=QREXEC_SRC,
            QTB_DESTDIR=self.root,
            QTB_POOL_WAIT="5",
        )
        self.write_state(
            {
                "vms": {
                    "dom0": self.vm("AdminVM", state="Running"),
                    "sys-whonix": self.vm(
                        "AppVM", state="Running", prefs={"provides_network": "True"}
                    ),
                    "work": self.vm("AppVM"),
                }
            }
        )
        self.dist = self.make_dist("dist", b"first image")

    @staticmethod
    def vm(klass, state="Halted", prefs=None, features=None, template=None):
        vm = {
            "class": klass,
            "state": state,
            "prefs": dict({"label": "red"}, **(prefs or {})),
            "features": dict(features or {}),
            "tags": [],
        }
        if template:
            vm["template"] = template
        return vm

    def write_state(self, state):
        with open(self.state_path, "w", encoding="utf-8") as state_file:
            json.dump(state, state_file)

    def state(self):
        with open(self.state_path, encoding="utf-8") as state_file:
            return json.load(state_file)["vms"]

    @staticmethod
    def image_content(seed, browser="16.0.4", build_id=None):
        """A stand-in for the root image: noise, and the text of the two
        files mkdist.sh looks for, one of them twice as in the real image.
        The browser is of today unless a test says otherwise."""
        build_id = build_id or time.strftime("%Y%m%d140000", time.gmtime())
        size = 64 * 4096
        noise = (seed * (size // len(seed) + 1))[:size]
        ini = b"[App]\nBuildID=" + build_id.encode() + b"\nID={ec8030f7}\n"
        version = '{"version":"%s","architecture":"linux-x86_64","channel":"release"}\n'
        text = b"\0" + ini + b"\0\0" + (version % browser).encode() + b"\0" + ini + b"\0"
        return noise[:4096] + text + noise[4096 + len(text):]

    def make_dist(self, name, image_seed, kernel=KERNEL, **image_options):
        """Build a bundle with mkdist.sh from a small stand-in image."""
        work = os.path.join(self.tmp, name + "-src")
        kernel_dir = os.path.join(work, kernel)
        os.makedirs(kernel_dir)
        image = os.path.join(work, "qtb-root.img")
        with open(image, "wb") as image_file:
            image_file.write(self.image_content(image_seed, **image_options))
        with open(os.path.join(kernel_dir, "vmlinuz"), "wb") as vmlinuz:
            vmlinuz.write(b"\x7fELF stand-in for " + kernel.encode())
        for filename, fallback in (
            ("default-kernelopts-common.txt", FALLBACK_COMMON),
            ("default-kernelopts-nopci.txt", FALLBACK_NOPCI),
        ):
            source = os.path.join(KERNEL_SOURCES, filename)
            target = os.path.join(kernel_dir, filename)
            if os.path.exists(source):
                shutil.copy(source, target)
            else:
                with open(target, "w", encoding="ascii") as out:
                    out.write(fallback)
        dist = os.path.join(self.tmp, name)
        subprocess.run(
            [
                os.path.join(DOM0, "mkdist.sh"),
                "--image", image,
                "--kernel-dir", kernel_dir,
                "--out", dist,
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        return dist

    def run_script(self, script, *args, env=None):
        open(self.log_path, "w", encoding="utf-8").close()
        return subprocess.run(
            [os.path.join(DOM0, script)] + list(args),
            env=dict(self.env, **(env or {})),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )

    def install(self, *args, dist=None, env=None):
        return self.run_script("install.sh", *args, dist or self.dist, env=env)

    def calls(self):
        with open(self.log_path, encoding="utf-8") as log:
            return [json.loads(line) for line in log]

    def changing_calls(self):
        """Calls that modify the model or the file system."""
        result = []
        for call in self.calls():
            tool, args = call[0], call[1:]
            if tool in ("qvm-create", "qvm-kill", "qvm-remove", "qubesd-query", "sudo"):
                result.append(call)
            elif tool == "qvm-volume" and args[0] == "import":
                result.append(call)
            elif tool == "qvm-tags" and "add" in args:
                result.append(call)
            elif tool == "qvm-features" and (len(args) == 3 or "--unset" in args):
                result.append(call)
            elif tool == "qvm-prefs" and len(args) == 3:
                result.append(call)
        return result

    def path(self, relative):
        return os.path.join(self.root, relative)

    def tree(self):
        """Every file below the sandbox root with a hash of its content,
        except the lock file: that is in /run and not part of what is
        installed."""
        found = {}
        for directory, _, files in os.walk(self.root):
            for filename in files:
                full = os.path.join(directory, filename)
                if os.path.relpath(full, self.root) == LOCK:
                    continue
                with open(full, "rb") as handle:
                    found[os.path.relpath(full, self.root)] = hashlib.sha256(
                        handle.read()
                    ).hexdigest()
        return found

    def policy_rules(self):
        """The installed policy file without comments and empty lines."""
        with open(self.path("etc/qubes/policy.d/30-qtb.policy"), encoding="ascii") as policy:
            return "".join(
                line for line in policy if line.strip() and not line.startswith("#")
            )

    def assert_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class FreshInstall(InstallTestCase):
    def test_fresh_install_applies_every_setting(self):
        result = self.install()
        self.assert_ok(result)
        vms = self.state()
        template, dvm = vms["qtb-template"], vms["qtb-dvm"]

        self.assertEqual(template["class"], "TemplateVM")
        with open(os.path.join(self.dist, "vm-kernels/qtb-6.18.71/default-kernelopts-common.txt"), encoding="ascii") as common:
            first_option = common.read().split()[0]
        self.assertTrue(template["prefs"]["kernelopts"].startswith(first_option))
        self.assertTrue(template["prefs"]["kernelopts"].endswith("swiotlb=noforce"))
        self.assertNotIn("  ", template["prefs"]["kernelopts"])
        expected_prefs = {
            "label": "purple",
            "virt_mode": "pvh",
            "kernel": "qtb-6.18.71",
            "memory": "2000",
            "maxmem": "0",
            "vcpus": "2",
            "netvm": "None",
            "audiovm": "None",
        }
        for prop, value in expected_prefs.items():
            self.assertEqual(template["prefs"][prop], value, prop)
        for feature in (
            "no-default-kernelopts",
            "qrexec",
            "gui",
            "supported-rpc.qubes.WaitForRunningSystem",
            "supported-rpc.qubes.WaitForSession",
            "supported-rpc.qubes.SetMonitorLayout",
            "qtb-managed",
        ):
            self.assertEqual(template["features"][feature], "1", feature)
        with open(os.path.join(self.dist, "qtb-root.img"), "rb") as image:
            image_hash = hashlib.sha256(image.read()).hexdigest()
        self.assertEqual(template["volumes"]["root"]["sha256"], image_hash)
        self.assertEqual(template["volumes"]["root"]["size"], 64 * 4096)
        self.assertEqual(template["features"]["qtb-image-sha256"], image_hash)
        # Nobody starts the template, and Qubes Update leaves it alone.
        self.assertRegex(template["features"]["prohibit-start"], r"^[\x21-\x7e][\x20-\x7e]+$")
        self.assertEqual(template["features"]["skip-update"], "1")
        # On the disposable template they would be copied into every
        # disposable, which could then never start.
        self.assertNotIn("prohibit-start", dvm["features"])
        self.assertNotIn("skip-update", dvm["features"])
        self.assertNotIn("vm-config.qtb-socks-port", dvm["features"])
        self.assertNotIn("vm-config.qtb-ready-timeout", dvm["features"])

        self.assertEqual(dvm["class"], "AppVM")
        self.assertEqual(dvm["template"], "qtb-template")
        self.assertEqual(
            dvm["prefs"],
            {
                "label": "purple",
                "template_for_dispvms": "True",
                "netvm": "None",
                "audiovm": "None",
            },
        )
        self.assertEqual(dvm["tags"], ["qtb"])
        self.assertEqual(dvm["features"]["vm-config.qtb-net"], "mux")
        # The primary output of the canned xrandr text, not the largest one.
        self.assertEqual(dvm["features"]["vm-config.qtb-screen"], "1920x1200")
        self.assertNotIn("vm-config.qtb-debug", dvm["features"])
        self.assertEqual(dvm["features"]["preload-dispvm-max"], "1")
        self.assertEqual(len(dvm["features"]["preload-dispvm"].split()), 1)

        files = self.tree()
        self.assertEqual(
            sorted(files),
            [
                "etc/qubes/policy.d/30-qtb.policy",
                "usr/local/bin/qtb-bench",
                "usr/local/bin/qtb-launch",
                "usr/local/share/applications/qtb-tor-browser.desktop",
                "var/lib/qubes/vm-kernels/qtb-6.18.71/.qtb-managed",
                "var/lib/qubes/vm-kernels/qtb-6.18.71/default-kernelopts-common.txt",
                "var/lib/qubes/vm-kernels/qtb-6.18.71/default-kernelopts-nopci.txt",
                "var/lib/qubes/vm-kernels/qtb-6.18.71/vmlinuz",
            ],
        )
        self.assertEqual(self.policy_rules(), POLICY_RULES)
        with open(self.path("etc/qubes/policy.d/30-qtb.policy"), encoding="ascii") as policy:
            self.assertNotIn("@", re.sub(r"@(tag:qtb|default|anyvm|adminvm|dispvm)", "", policy.read()))
        self.assertTrue(os.access(self.path("usr/local/bin/qtb-launch"), os.X_OK))
        if QREXEC_SRC:
            # The generated policy went through the real linter first.
            self.assertIn("qubes-policy-lint", [call[0] for call in self.calls()])

    def test_preload_is_enabled_last(self):
        self.assert_ok(self.install())
        changes = self.changing_calls()
        self.assertEqual(
            changes[-1], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "1"]
        )
        # The kernel directory must exist before the kernel property is set.
        order = [json.dumps(call) for call in changes]
        vmlinuz = next(i for i, c in enumerate(order) if "vmlinuz" in c)
        kernel = next(i for i, c in enumerate(changes) if c[:3] == ["qvm-prefs", "qtb-template", "kernel"])
        self.assertLess(vmlinuz, kernel)
        # And its marker before its files: a run interrupted in between must
        # leave a directory that the next run and uninstall.sh still accept.
        marker = next(i for i, c in enumerate(order) if ".qtb-managed" in c)
        self.assertLess(marker, vmlinuz)
        # The template is unstartable before it holds an image.
        prohibit = next(i for i, c in enumerate(changes) if c[:3] == ["qvm-features", "qtb-template", "prohibit-start"])
        image = next(i for i, c in enumerate(changes) if c[:2] == ["qvm-volume", "import"])
        self.assertLess(prohibit, image)

    def test_options(self):
        result = self.install(
            "--torvm", "sys-whonix", "--net", "tcp", "--memory", "3000",
            "--preload", "2", "--screen", "2560x1440", "--label", "black", "--debug",
            "--socks-port", "9050", "--ready-timeout", "600",
        )
        self.assert_ok(result)
        self.assertEqual(result.stderr, "")
        self.assertIn("network:  tcp (port 9050)", result.stdout)
        vms = self.state()
        self.assertEqual(vms["qtb-template"]["prefs"]["memory"], "3000")
        self.assertEqual(vms["qtb-template"]["prefs"]["label"], "black")
        self.assertEqual(vms["qtb-dvm"]["prefs"]["netvm"], "sys-whonix")
        features = vms["qtb-dvm"]["features"]
        self.assertEqual(features["vm-config.qtb-net"], "tcp")
        self.assertEqual(features["vm-config.qtb-screen"], "2560x1440")
        self.assertEqual(features["vm-config.qtb-debug"], "1")
        self.assertEqual(features["vm-config.qtb-socks-port"], "9050")
        self.assertEqual(features["vm-config.qtb-ready-timeout"], "600")
        self.assertEqual(len(features["preload-dispvm"].split()), 2)
        self.assertNotIn(["xrandr", "--current"], self.calls())

    def test_memory_and_ready_timeout_at_their_limits(self):
        # 700 and 799 MiB are accepted with a warning, 800 without one.
        for memory, warned in (("700", True), ("799", True), ("800", False)):
            result = self.install("--memory", memory)
            self.assert_ok(result)
            self.assertEqual(self.state()["qtb-template"]["prefs"]["memory"], memory)
            if warned:
                self.assertIn("warning: --memory {} is little".format(memory), result.stderr)
            else:
                self.assertEqual(result.stderr, "")
        for seconds in ("1", "86400"):
            self.assert_ok(self.install("--ready-timeout", seconds))
            features = self.state()["qtb-dvm"]["features"]
            self.assertEqual(features["vm-config.qtb-ready-timeout"], seconds)

    def test_no_autostart_marks_the_two_allow_lines(self):
        result = self.install("--no-autostart")
        self.assert_ok(result)
        self.assertIn("never started by qtb", result.stdout)
        expected = POLICY_RULES.replace(
            "allow target=sys-whonix\n", "allow target=sys-whonix autostart=no\n"
        )
        self.assertEqual(expected.count("autostart=no"), 2)
        self.assertEqual(self.policy_rules(), expected)

    def test_screen_fallback_without_xrandr(self):
        result = self.install(env={"MOCK_XRANDR": "fail"})
        self.assert_ok(result)
        self.assertIn("using 1920x1080", result.stdout)
        self.assertEqual(
            self.state()["qtb-dvm"]["features"]["vm-config.qtb-screen"], "1920x1080"
        )


class SecondRun(InstallTestCase):
    def test_second_run_changes_nothing(self):
        self.assert_ok(self.install())
        state_before, tree_before = self.state(), self.tree()
        result = self.install()
        self.assert_ok(result)
        self.assertIn("Nothing to change", result.stdout)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), state_before)
        self.assertEqual(self.tree(), tree_before)

    def test_changed_option_refreshes_the_pool(self):
        self.assert_ok(self.install())
        old_preload = self.state()["qtb-dvm"]["features"]["preload-dispvm"]
        result = self.install("--screen", "1280x800", env={"MOCK_POOL_LAG": "2"})
        self.assert_ok(result)
        changes = self.changing_calls()
        self.assertEqual(
            changes,
            [
                ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"],
                ["qvm-features", "qtb-dvm", "vm-config.qtb-screen", "1280x800"],
                ["qvm-features", "qtb-dvm", "preload-dispvm-max", "1"],
            ],
        )
        features = self.state()["qtb-dvm"]["features"]
        self.assertNotEqual(features["preload-dispvm"], old_preload)
        self.assertNotIn(old_preload, self.state())

    def test_debug_is_removed_again(self):
        self.assert_ok(self.install("--debug"))
        self.assert_ok(self.install())
        self.assertNotIn("vm-config.qtb-debug", self.state()["qtb-dvm"]["features"])
        self.assertIn(
            ["qvm-features", "--unset", "qtb-dvm", "vm-config.qtb-debug"],
            self.changing_calls(),
        )

    def test_socks_port_is_removed_again(self):
        self.assert_ok(self.install("--net", "tcp", "--socks-port", "9050"))
        self.assert_ok(self.install("--net", "tcp"))
        self.assertNotIn("vm-config.qtb-socks-port", self.state()["qtb-dvm"]["features"])
        changes = self.changing_calls()
        self.assertIn(
            ["qvm-features", "--unset", "qtb-dvm", "vm-config.qtb-socks-port"], changes
        )
        # Preloaded browsers were started with the old port.
        self.assertEqual(changes[0], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"])

    def test_ready_timeout_is_removed_again(self):
        self.assert_ok(self.install("--ready-timeout", "120"))
        self.assert_ok(self.install("--ready-timeout", "120"))
        self.assertEqual(self.changing_calls(), [])
        self.assert_ok(self.install())
        self.assertNotIn("vm-config.qtb-ready-timeout", self.state()["qtb-dvm"]["features"])
        changes = self.changing_calls()
        self.assertIn(
            ["qvm-features", "--unset", "qtb-dvm", "vm-config.qtb-ready-timeout"], changes
        )
        # Preloaded browsers were started with the old limit.
        self.assertEqual(changes[0], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"])

    def test_autostart_follows_the_option_of_the_last_run(self):
        self.assert_ok(self.install("--no-autostart"))
        self.assert_ok(self.install("--no-autostart"))
        self.assertEqual(self.changing_calls(), [])
        result = self.install()
        self.assert_ok(result)
        self.assertIn("started when the pool fills", result.stdout)
        self.assertEqual(self.policy_rules(), POLICY_RULES)
        changes = self.changing_calls()
        # The policy file is the only thing written, between emptying and
        # refilling the pool: a preloaded browser keeps the call it made
        # under the old rule.
        self.assertEqual(changes[0], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"])
        self.assertEqual(changes[-1], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "1"])
        self.assertEqual([c[:2] for c in changes[1:-1]], [["sudo", "install"]])

    def test_template_protection_is_added_to_an_installation_without_it(self):
        # An installation made before the two features existed.
        self.assert_ok(self.install("--preload", "2"))
        state = {"vms": self.state()}
        del state["vms"]["qtb-template"]["features"]["prohibit-start"]
        del state["vms"]["qtb-template"]["features"]["skip-update"]
        self.write_state(state)
        preloaded = state["vms"]["qtb-dvm"]["features"]["preload-dispvm"]
        self.assert_ok(self.install("--preload", "2"))
        changes = self.changing_calls()
        self.assertEqual([c[:3] for c in changes], [
            ["qvm-features", "qtb-template", "prohibit-start"],
            ["qvm-features", "qtb-template", "skip-update"],
        ])
        # They concern the template alone: the preloaded browsers stay.
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm"], preloaded)

    def test_default_with_the_right_value_is_made_explicit(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        # vcpus=2 and virt_mode=pvh are also the defaults of the model.
        del state["vms"]["qtb-template"]["prefs"]["vcpus"]
        self.write_state(state)
        self.assert_ok(self.install())
        self.assertIn(["qvm-prefs", "qtb-template", "vcpus", "2"], self.changing_calls())


class Update(InstallTestCase):
    def test_new_image_is_imported_when_idle(self):
        self.assert_ok(self.install())
        new = self.make_dist("dist2", b"second image")
        result = self.install(dist=new)
        self.assert_ok(result)
        root = self.state()["qtb-template"]["volumes"]["root"]
        self.assertEqual(root["imports"], 2)
        with open(os.path.join(new, "qtb-root.img"), "rb") as image:
            self.assertEqual(root["sha256"], hashlib.sha256(image.read()).hexdigest())
        changes = self.changing_calls()
        self.assertEqual(changes[0], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"])
        self.assertEqual(changes[-1], ["qvm-features", "qtb-dvm", "preload-dispvm-max", "1"])
        self.assertEqual(len(self.state()["qtb-dvm"]["features"]["preload-dispvm"].split()), 1)
        # Same kernel: its directory is not written again.
        self.assertFalse([c for c in changes if c[0] == "sudo"])

    def test_new_image_is_refused_while_a_browser_runs(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["disp777"] = self.vm("DispVM", state="Running", template="qtb-dvm")
        self.write_state(state)
        before = self.state()
        result = self.install(dist=self.make_dist("dist2", b"second image"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("disp777", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)

    def test_settings_change_is_allowed_while_a_browser_runs(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["disp777"] = self.vm("DispVM", state="Running", template="qtb-dvm")
        self.write_state(state)
        self.assert_ok(self.install("--memory", "2500"))
        self.assertEqual(self.state()["qtb-template"]["prefs"]["memory"], "2500")
        self.assertIn("disp777", self.state())

    def test_new_kernel_replaces_the_old_directory(self):
        self.assert_ok(self.install())
        new = self.make_dist("dist2", b"first image", kernel="qtb-6.18.72")
        self.assert_ok(self.install(dist=new))
        self.assertEqual(self.state()["qtb-template"]["prefs"]["kernel"], "qtb-6.18.72")
        kernels = os.listdir(self.path("var/lib/qubes/vm-kernels"))
        self.assertEqual(kernels, ["qtb-6.18.72"])
        # Same image: not imported again.
        self.assertEqual(self.state()["qtb-template"]["volumes"]["root"]["imports"], 1)

    def update_kernel_with(self, change):
        """Install, let *change* edit the system, install a newer kernel."""
        self.assert_ok(self.install())
        data = {"vms": self.state()}
        change(data)
        self.write_state(data)
        new = self.make_dist("dist2", b"first image", kernel="qtb-6.18.72")
        result = self.install(dist=new)
        self.assert_ok(result)
        self.assertEqual(self.state()["qtb-template"]["prefs"]["kernel"], "qtb-6.18.72")
        self.assertIn("qtb-6.18.72", os.listdir(self.path("var/lib/qubes/vm-kernels")))
        return result.stdout

    def test_an_old_kernel_that_another_qube_uses_stays(self):
        output = self.update_kernel_with(
            lambda data: data["vms"]["work"]["prefs"].update(kernel=KERNEL))
        self.assertIn("Keeping the previous kernel " + KERNEL + ", still in use: work\n", output)
        self.assertIn(KERNEL, os.listdir(self.path("var/lib/qubes/vm-kernels")))

    def test_an_old_kernel_that_is_the_default_stays(self):
        output = self.update_kernel_with(
            lambda data: data.update(globals={"default_kernel": KERNEL}))
        self.assertIn(KERNEL + ", still in use: the system's default_kernel\n", output)
        self.assertIn(KERNEL, os.listdir(self.path("var/lib/qubes/vm-kernels")))

    def test_running_template_is_refused_before_any_change(self):
        self.assert_ok(self.install("--preload", "2"))
        new = self.make_dist("dist2", b"second image")
        state = {"vms": self.state()}
        state["vms"]["qtb-template"]["state"] = "Running"
        self.write_state(state)
        result = self.install("--preload", "2", "--screen", "1280x800", dist=new)
        self.assertEqual(result.returncode, 1)
        self.assertIn("is running", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(len(self.state()["qtb-dvm"]["features"]["preload-dispvm"].split()), 2)

    def test_image_update_waits_for_discarded_preloads_to_be_removed(self):
        # qubesd empties the preload list first and removes the qubes in the
        # background; the installer must not take them for open browsers.
        self.assert_ok(self.install("--preload", "2"))
        new = self.make_dist("dist2", b"second image")
        result = self.install("--preload", "2", dist=new, env={"MOCK_CLEANUP_LAG": "3"})
        self.assert_ok(result)
        self.assertEqual(self.state()["qtb-template"]["volumes"]["root"]["imports"], 2)
        self.assertEqual(len(self.state()["qtb-dvm"]["features"]["preload-dispvm"].split()), 2)
        self.assertEqual(
            [n for n, vm in self.state().items() if "cleanup_after" in vm], []
        )

    def test_discarded_preloads_that_stay_fail_the_run_and_restore_the_pool(self):
        self.assert_ok(self.install())
        old_preload = self.state()["qtb-dvm"]["features"]["preload-dispvm"]
        result = self.install(
            "--screen", "1280x800", env={"MOCK_CLEANUP_LAG": "1000", "QTB_POOL_WAIT": "2"}
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("still there after 2 s ({})".format(old_preload), result.stderr)
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "1")
        self.assertEqual(
            self.state()["qtb-dvm"]["features"]["vm-config.qtb-screen"], "1920x1200"
        )

    def test_kernel_update_is_refused_when_qubes_cannot_be_listed(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["disp777"] = self.vm("DispVM", state="Running", template="qtb-dvm")
        self.write_state(state)
        before = self.state()
        new = self.make_dist("dist2", b"first image", kernel="qtb-6.18.72")
        result = self.install(dist=new, env={"MOCK_FAIL": "qvm-ls --raw-data"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot list the qubes", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)

    def interrupt_while_the_pool_is_empty(self, send):
        """Start a run that empties the pool, interrupt it with *send* while
        it waits, and return its exit status."""
        self.assert_ok(self.install("--preload", "2"))
        open(self.log_path, "w", encoding="utf-8").close()
        process = subprocess.Popen(  # pylint: disable=consider-using-with
            [os.path.join(DOM0, "install.sh"), "--preload", "2", "--screen", "1280x800", self.dist],
            env=dict(self.env, MOCK_POOL_LAG="1000", QTB_POOL_WAIT="60"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        self.addCleanup(process.wait)
        zeroed = ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"]
        deadline = time.monotonic() + 20
        while zeroed not in self.calls() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertIn(zeroed, self.calls())
        time.sleep(0.3)
        send(process)
        return process.wait(timeout=20)

    def test_ctrl_c_after_emptying_the_pool_restores_its_size(self):
        # A terminal sends SIGINT to the whole foreground process group.
        status = self.interrupt_while_the_pool_is_empty(
            lambda process: os.killpg(process.pid, signal.SIGINT)
        )
        self.assertNotEqual(status, 0)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["preload-dispvm-max"], "2")
        self.assertEqual(features["vm-config.qtb-screen"], "1920x1200")

    def test_sigterm_after_emptying_the_pool_restores_its_size(self):
        status = self.interrupt_while_the_pool_is_empty(
            lambda process: process.send_signal(signal.SIGTERM)
        )
        self.assertNotEqual(status, 0)
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "2")

    def test_failure_after_emptying_the_pool_restores_its_size(self):
        self.assert_ok(self.install("--preload", "2"))
        new = self.make_dist("dist2", b"second image")
        result = self.install("--preload", "2", dist=new, env={"MOCK_FAIL": "qvm-volume import"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("setting preload-dispvm-max of qtb-dvm back to 2", result.stderr)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["preload-dispvm-max"], "2")
        self.assertEqual(len(features["preload-dispvm"].split()), 2)
        # The new image is not recorded, so the next run retries.
        self.assertEqual(self.state()["qtb-template"]["volumes"]["root"]["imports"], 1)
        self.assert_ok(self.install("--preload", "2", dist=new))
        self.assertEqual(self.state()["qtb-template"]["volumes"]["root"]["imports"], 2)


class DryRun(InstallTestCase):
    def test_dry_run_on_a_fresh_system_changes_nothing(self):
        before = self.state()
        result = self.install("--dry-run")
        self.assert_ok(result)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)
        self.assertEqual(self.tree(), {})
        for expected in (
            "would run: qvm-create --class TemplateVM --label purple qtb-template",
            "would run: qvm-volume import qtb-template:root",
            "would run: qvm-prefs qtb-template maxmem 0",
            "would run: qvm-features qtb-dvm preload-dispvm-max 1",
            "nothing was changed",
        ):
            self.assertIn(expected, result.stdout)

    def test_dry_run_of_an_update_changes_nothing(self):
        self.assert_ok(self.install())
        before, tree = self.state(), self.tree()
        result = self.install("--dry-run", "--net", "qrexec", dist=self.make_dist("dist2", b"second"))
        self.assert_ok(result)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)
        self.assertEqual(self.tree(), tree)
        self.assertIn("would run: qvm-features qtb-dvm vm-config.qtb-net qrexec", result.stdout)
        self.assertIn("would run: qvm-volume import", result.stdout)

    def test_dry_run_when_installed_reports_nothing_to_change(self):
        self.assert_ok(self.install())
        result = self.install("--dry-run")
        self.assert_ok(result)
        self.assertIn("Nothing to change", result.stdout)


class Refusals(InstallTestCase):
    def test_corrupt_image(self):
        with open(os.path.join(self.dist, "qtb-root.img"), "r+b") as image:
            image.write(b"X")
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("checksum verification failed", result.stderr)
        self.assertEqual(self.changing_calls(), [])

    def test_file_missing_from_checksum_list(self):
        sums = os.path.join(self.dist, "SHA256SUMS")
        with open(sums, encoding="ascii") as handle:
            lines = [line for line in handle if "qtb-launch" not in line]
        with open(sums, "w", encoding="ascii") as handle:
            handle.writelines(lines)
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("dom0/qtb-launch is not listed in SHA256SUMS", result.stderr)

    def test_missing_tor_qube(self):
        result = self.install("--torvm", "sys-tor")
        self.assertEqual(result.returncode, 1)
        self.assertIn("'sys-tor' does not exist", result.stderr)
        self.assertEqual(self.changing_calls(), [])

    def test_tcp_needs_a_network_providing_tor_qube(self):
        result = self.install("--net", "tcp", "--torvm", "work")
        self.assertEqual(result.returncode, 1)
        self.assertIn("provides_network", result.stderr)

    def test_foreign_qube_with_our_name_is_not_touched(self):
        state = {"vms": self.state()}
        state["vms"]["qtb-template"] = self.vm("TemplateVM")
        self.write_state(state)
        before = self.state()
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("was not created by qtb", result.stderr)
        self.assertEqual(self.state(), before)

    def test_foreign_file_is_not_replaced(self):
        target = self.path("usr/local/bin/qtb-launch")
        os.makedirs(os.path.dirname(target))
        with open(target, "w", encoding="ascii") as handle:
            handle.write("#!/bin/sh\necho mine\n")
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("was not installed by qtb", result.stderr)
        with open(target, encoding="ascii") as handle:
            self.assertIn("echo mine", handle.read())

    def test_bad_arguments(self):
        for args in (
            ["--net", "direct"],
            ["--memory", "lots"],
            ["--memory", "100"],
            ["--memory", "699"],
            ["--memory", "0800"],
            ["--ready-timeout", "0"],
            ["--ready-timeout", "86401"],
            ["--ready-timeout", "045"],
            ["--ready-timeout", "45s"],
            ["--ready-timeout", "-1"],
            ["--screen", "big"],
            ["--torvm", "sys whonix"],
            ["--torvm", "x target=dom0"],
            ["--torvm", "dom0"],
            ["--torvm", "qtb-dvm"],
            ["--torvm", "qtb-template"],
            ["--preload", "-1"],
            ["--socks-port", "9050"],
            ["--net", "qrexec", "--socks-port", "9050"],
            ["--net", "tcp", "--socks-port", "0"],
            ["--net", "tcp", "--socks-port", "65536"],
            ["--net", "tcp", "--socks-port", "9050x"],
            ["--net", "tcp", "--socks-port", "0x50"],
            ["--frobnicate"],
        ):
            result = self.install(*args)
            self.assertEqual(result.returncode, 1, args)
            self.assertEqual(self.calls(), [], args)


class Locking(InstallTestCase):
    """Two runs of install.sh or uninstall.sh never work at the same time."""

    def start_blocked_install(self):
        """An install.sh that has emptied the pool and waits for it."""
        self.assert_ok(self.install("--preload", "2"))
        open(self.log_path, "w", encoding="utf-8").close()
        process = subprocess.Popen(  # pylint: disable=consider-using-with
            [os.path.join(DOM0, "install.sh"), "--preload", "2", "--screen", "1280x800", self.dist],
            env=dict(self.env, MOCK_POOL_LAG="1000", QTB_POOL_WAIT="60"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )

        def stop():
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()

        self.addCleanup(stop)
        zeroed = ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"]
        deadline = time.monotonic() + 20
        while zeroed not in self.calls() and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertIn(zeroed, self.calls())
        return process

    def test_second_run_is_refused_while_one_is_at_work(self):
        process = self.start_blocked_install()
        before = self.state()
        for script, args in (
            ("install.sh", ["--preload", "2", self.dist]),
            ("install.sh", ["--preload", "0", "--memory", "3000", self.dist]),
            ("uninstall.sh", []),
            ("uninstall.sh", ["--force"]),
        ):
            result = self.run_script(script, *args)
            self.assertEqual(result.returncode, 1, (script, args))
            self.assertIn("is running (lock ", result.stderr)
            self.assertEqual(self.changing_calls(), [], (script, args))
        self.assertIsNone(process.poll())
        self.assertEqual(self.state(), before)
        self.assertTrue(os.path.exists(self.path(LOCK)))

    def test_dry_runs_are_not_blocked(self):
        self.start_blocked_install()
        result = self.install("--dry-run", "--preload", "2")
        self.assert_ok(result)
        self.assertIn("nothing was changed", result.stdout)
        result = self.run_script("uninstall.sh", "--dry-run")
        self.assert_ok(result)
        self.assertIn("nothing was removed", result.stdout)

    def test_dry_run_takes_no_lock(self):
        self.assert_ok(self.install("--dry-run"))
        self.assertFalse(os.path.exists(self.path(LOCK)))
        self.assert_ok(self.install())
        os.unlink(self.path(LOCK))
        self.assert_ok(self.run_script("uninstall.sh", "--dry-run"))
        self.assertFalse(os.path.exists(self.path(LOCK)))

    def test_killed_run_leaves_no_lock_and_the_next_run_refills_the_pool(self):
        # SIGKILL cannot be caught: the pool stays switched off and the lock
        # must not. The documented way out is to run install.sh again.
        process = self.start_blocked_install()
        time.sleep(0.3)
        os.killpg(process.pid, signal.SIGKILL)
        process.wait(timeout=20)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["preload-dispvm-max"], "0")
        self.assertEqual(features["vm-config.qtb-screen"], "1920x1200")
        result = self.install("--preload", "2", "--screen", "1280x800")
        self.assert_ok(result)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["preload-dispvm-max"], "2")
        self.assertEqual(features["vm-config.qtb-screen"], "1280x800")

    def test_lock_file_of_another_user_is_enough(self):
        # Created by another member of group qubes: readable, not writable.
        with open(self.path(LOCK), "w", encoding="ascii"):
            pass
        os.chmod(self.path(LOCK), 0o444)
        self.assert_ok(self.install())
        self.assert_ok(self.run_script("uninstall.sh"))

    def test_missing_run_directory_is_reported(self):
        os.rmdir(self.path("run/qubes"))
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot create", result.stderr)
        self.assertEqual(self.changing_calls(), [])


class Interrupted(InstallTestCase):
    """States an interrupted run leaves, and the documented ways out."""

    def interrupted_after_creating_the_template(self):
        # The run ends between "qvm-create" and the marker feature.
        result = self.install(env={"MOCK_FAIL": "qvm-features qtb-template"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("qtb-template", self.state())
        self.assertNotIn("qtb-managed", self.state()["qtb-template"]["features"])
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn("was not created by qtb", result.stderr)
        self.assertIn("docs/install.md", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        # uninstall.sh leaves it alone as well.
        result = self.run_script("uninstall.sh")
        self.assert_ok(result)
        self.assertIn("qtb-template", self.state())

    def test_unmarked_template_removed_by_hand(self):
        self.interrupted_after_creating_the_template()
        subprocess.run(["qvm-remove", "--force", "qtb-template"], env=self.env, check=True)
        self.assert_ok(self.install())
        self.assertEqual(self.state()["qtb-template"]["features"]["qtb-managed"], "1")

    def test_the_message_names_a_section_that_exists(self):
        # The refusal sends the reader to a section of the user document.
        with open(os.path.join(DOM0, "install.sh"), encoding="utf-8") as script:
            hint = re.search(r"see '([^']+)' in (docs/[a-z.]+)\)", script.read())
        self.assertIsNotNone(hint)
        document = os.path.join(os.path.dirname(DOM0), hint.group(2))
        with open(document, encoding="utf-8") as text:
            headings = [line.lstrip("#").strip() for line in text if line.startswith("#")]
        self.assertIn(hint.group(1), headings)

    def test_unmarked_template_adopted_by_hand(self):
        self.interrupted_after_creating_the_template()
        subprocess.run(
            ["qvm-features", "qtb-template", "qtb-managed", "1"], env=self.env, check=True
        )
        self.assert_ok(self.install())
        template = self.state()["qtb-template"]
        self.assertEqual(template["prefs"]["maxmem"], "0")
        self.assertEqual(template["volumes"]["root"]["imports"], 1)
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "1")
        self.assert_ok(self.run_script("uninstall.sh"))
        self.assertNotIn("qtb-template", self.state())


class Bundle(InstallTestCase):
    """mkdist.sh replaces a bundle of its own and nothing else."""

    def mkdist(self, out):
        source = os.path.join(self.tmp, "dist-src")
        return subprocess.run(
            [
                os.path.join(DOM0, "mkdist.sh"),
                "--image", os.path.join(source, "qtb-root.img"),
                "--kernel-dir", os.path.join(source, "qtb-6.18.71"),
                "--out", out,
            ],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False,
        )

    def test_own_bundle_is_replaced(self):
        stale = os.path.join(self.dist, "vm-kernels", "qtb-6.18.70")
        os.mkdir(stale)
        result = self.mkdist(self.dist)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(os.path.exists(stale))
        self.assert_ok(self.install("--dry-run"))

    def test_directory_that_only_has_a_checksum_list_is_kept(self):
        # A download directory, for example.
        other = os.path.join(self.tmp, "downloads")
        os.mkdir(other)
        for name in ("SHA256SUMS", "debian.iso"):
            with open(os.path.join(other, name), "w", encoding="ascii") as out:
                out.write("0" * 64 + "  debian.iso\n")
        result = self.mkdist(other)
        self.assertEqual(result.returncode, 1)
        self.assertIn("is not a qtb bundle", result.stderr)
        self.assertEqual(sorted(os.listdir(other)), ["SHA256SUMS", "debian.iso"])

    def test_bundle_with_something_added_is_kept(self):
        extra = os.path.join(self.dist, ".notes")
        with open(extra, "w", encoding="ascii") as out:
            out.write("mine\n")
        result = self.mkdist(self.dist)
        self.assertEqual(result.returncode, 1)
        self.assertTrue(os.path.exists(extra))

    def copy_as_printed(self, output, home):
        """Type into "dom0" what mkdist.sh printed; also the line to compare."""
        os.mkdir(home)
        commands = "".join(
            line[4:] + "\n" for line in output.splitlines() if line.startswith("    ")
        )
        # The one line between them is the value to compare with.
        expected = re.search(r"(?m)^[0-9a-f]{64}  SHA256SUMS$", commands).group(0)
        script = commands.replace(expected + "\n", "")
        return expected, subprocess.run(
            ["bash", "-c", script], env=dict(self.env, HOME=home), text=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False,
        )

    def test_the_printed_commands_write_nowhere_else(self):
        # The names come from the build qube. None may lead out of ~/qtb-dist.
        result = self.mkdist(self.dist)
        sums = os.path.join(self.dist, "SHA256SUMS")
        with open(sums, encoding="ascii") as handle:
            good = handle.read()
        for number, name in enumerate(("../planted", "dom0/../../planted", self.tmp + "/planted")):
            with open(sums, "w", encoding="ascii") as handle:
                handle.write("0" * 64 + "  " + name + "\n" + good)
            home = os.path.join(self.tmp, "home{}".format(number))
            _, copied = self.copy_as_printed(result.stdout, home)
            self.assertNotEqual(copied.returncode, 0)
            self.assertEqual(os.listdir(home), ["qtb-dist"], name)
            self.assertEqual(os.listdir(os.path.join(home, "qtb-dist")), ["SHA256SUMS"], name)
            self.assertFalse(os.path.exists(os.path.join(self.tmp, "planted")), name)

    def test_the_printed_commands_copy_the_bundle(self):
        result = self.mkdist(self.dist)
        home = os.path.join(self.tmp, "home of dom0")
        expected, copied = self.copy_as_printed(result.stdout, home)
        self.assertEqual(copied.returncode, 0, copied.stderr)
        lines = copied.stdout.splitlines()
        self.assertEqual(lines[0], expected)
        self.assertEqual(len(lines), 12)  # that one, and eleven files that are OK
        self.assertTrue(all(line.endswith(": OK") for line in lines[1:]), lines)
        copy = os.path.join(home, "qtb-dist")
        self.assertEqual(subprocess.run(["diff", "-r", self.dist, copy], check=False).returncode, 0)
        self.assert_ok(self.install(dist=copy))

    def test_a_build_in_another_home_directory_is_asked_for(self):
        # sudo sets HOME=/root; the build of the user is not below that.
        env = {k: v for k, v in os.environ.items() if not k.startswith("QTB_")}
        result = subprocess.run(
            [os.path.join(DOM0, "mkdist.sh")], env=dict(env, HOME=self.tmp),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False,
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("QTB_BUILD is not set", result.stderr)
        self.assertIn("HOME=" + self.tmp, result.stderr)

    def test_empty_out_is_refused(self):
        result = self.mkdist("")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--out needs a directory name", result.stderr)


class ImageInfo(InstallTestCase):
    """The version and the age of the browser: from the image into the bundle,
    from the bundle into dom0, and shown to the user."""

    def test_the_date_is_the_browsers_not_the_day_of_packing(self):
        self.dist = self.make_dist("dist2", b"old", browser="15.0a3", build_id="20260102030405")
        with open(os.path.join(self.dist, "qtb-image.info"), encoding="ascii") as info:
            self.assertEqual(info.read(), "browser 15.0a3\ndate 2026-01-02\n")
        with open(os.path.join(self.dist, "SHA256SUMS"), encoding="ascii") as sums:
            self.assertRegex(sums.read(), r"(?m)^[0-9a-f]{64}  qtb-image\.info$")
        # Packed again, much later: the same date.
        again = self.repack(os.path.join(self.tmp, "dist2-src"), os.path.join(self.tmp, "dist3"))
        self.assertEqual(again.returncode, 0, again.stderr)
        with open(os.path.join(self.tmp, "dist3", "qtb-image.info"), encoding="ascii") as info:
            self.assertIn("date 2026-01-02\n", info.read())
        result = self.install()
        self.assert_ok(result)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["qtb-image-browser"], "15.0a3")
        self.assertEqual(features["qtb-image-date"], "2026-01-02")
        self.assertRegex(
            result.stderr, r"^install.sh: warning: the browser in this image is \d+ days old"
        )

    def repack(self, source, out):
        return subprocess.run(
            [
                os.path.join(DOM0, "mkdist.sh"),
                "--image", os.path.join(source, "qtb-root.img"),
                "--kernel-dir", os.path.join(source, "qtb-6.18.71"),
                "--out", out,
            ],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False,
        )

    def test_an_image_whose_browser_cannot_be_read_is_not_packed(self):
        source = os.path.join(self.tmp, "dist-src")
        image = os.path.join(source, "qtb-root.img")
        good = self.image_content(b"x")
        other = self.image_content(b"x", browser="16.0.5", build_id="20270104120000")
        for content, message in (
            (b"no browser here" * 1000, "found 0 different texts 'tbb_version.json'"),
            (good + other, "found 2 different texts 'tbb_version.json'"),
            (good + b"\nBuildID=20270104120000\n", "found 2 different texts 'BuildID'"),
            (good.replace(b"BuildID=", b"BuildId="), "found 0 different texts 'BuildID'"),
            (self.image_content(b"x", build_id="20261340120000"), "does not begin with a date"),
        ):
            with open(image, "wb") as out:
                out.write(content)
            result = self.repack(source, os.path.join(self.tmp, "none"))
            self.assertEqual(result.returncode, 1, message)
            self.assertIn(message, result.stderr)
            self.assertFalse(os.path.exists(os.path.join(self.tmp, "none")))

    def test_the_real_image_when_there_is_one(self):
        # The stand-in proves the logic; that the two texts stand in a real
        # erofs image, once each, can only be seen there.
        image = os.path.join(os.environ.get("QTB_BUILD", "/nonexistent"), "out", "qtb-root.img")
        if not os.path.exists(image):
            self.skipTest("no built image")
        source = os.path.join(self.tmp, "dist-src")
        os.unlink(os.path.join(source, "qtb-root.img"))
        os.symlink(image, os.path.join(source, "qtb-root.img"))
        out = os.path.join(self.tmp, "real")
        result = self.repack(source, out)
        self.assertEqual(result.returncode, 0, result.stderr)
        with open(os.path.join(out, "qtb-image.info"), encoding="ascii") as info:
            self.assertRegex(info.read(), r"\Abrowser \d+\.[0-9a.]+\ndate 20\d\d-\d\d-\d\d\n\Z")

    def test_bundle_with_a_bad_info_file_is_refused(self):
        info = os.path.join(self.dist, "qtb-image.info")
        sums = os.path.join(self.dist, "SHA256SUMS")
        with open(info, encoding="ascii") as handle:
            good = handle.read()
        with open(sums, encoding="ascii") as handle:
            listed = handle.read()
        for text, message in (
            ("browser 16.0.4\n", "names no date"),
            ("date 2026-12-07\n", "names no Tor Browser version"),
            (good + "date 2026-12-07\n", "names no date"),
            ("browser 16.0.4\ndate 2026-02-31\n", "names no date"),
            ("browser 16.0.4; reboot\ndate 2026-12-07\n", "names no Tor Browser version"),
        ):
            with open(info, "w", encoding="ascii") as handle:
                handle.write(text)
            fixed = listed.replace(
                hashlib.sha256(good.encode()).hexdigest(), hashlib.sha256(text.encode()).hexdigest()
            )
            with open(sums, "w", encoding="ascii") as handle:
                handle.write(fixed)
            result = self.install()
            self.assertEqual(result.returncode, 1, text)
            self.assertIn(message, result.stderr)
            self.assertEqual(self.changing_calls(), [])
        os.unlink(info)
        self.assertIn("missing in the bundle: qtb-image.info", self.install().stderr)

    def test_an_installation_without_the_features_gets_them_and_keeps_its_pool(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        for name in ("qtb-image-browser", "qtb-image-date"):
            del state["vms"]["qtb-dvm"]["features"][name]
        self.write_state(state)
        self.assert_ok(self.install())
        self.assertEqual(
            [call[:3] for call in self.changing_calls()],
            [
                ["qvm-features", "qtb-dvm", "qtb-image-browser"],
                ["qvm-features", "qtb-dvm", "qtb-image-date"],
            ],
        )

    def test_every_run_ends_with_the_warning_that_nothing_updates_the_browser(self):
        for _ in ("first", "nothing to change"):
            result = self.install()
            self.assert_ok(result)
            last = " ".join(result.stdout.split("IMPORTANT: ")[1].split())
            self.assertIn("nothing updates this browser. Tor Browser 16.0.4", last)
            self.assertIn("build a new image and run install.sh", last)
            self.assertIn("docs/install.md, section 8", last)
            self.assertEqual(result.stderr, "")
        self.assertNotIn("IMPORTANT", self.install("--dry-run").stdout)


class InterruptedImport(InstallTestCase):
    """The import ends in the middle. With the qubes-core-admin sources at
    hand the copy is made by the real service script (see mock_qubes.py)."""

    def setUp(self):
        super().setUp()
        self.assert_ok(self.install("--preload", "2"))
        self.new = self.make_dist("dist2", b"second image")
        self.old_hash = self.root_volume()["sha256"]
        self.holding = os.path.join(self.tmp, "holding")
        self.env.update(QTB_IMPORT_WAIT="5")

    def root_volume(self):
        return self.state()["qtb-template"]["volumes"]["root"]

    def use_the_real_service(self):
        source = os.path.join(ADMIN_SRC, "qubes-rpc", "admin.vm.volume.Import")
        if not os.path.exists(source):
            self.skipTest("no qubes-core-admin sources")
        # The name tells the script which of its two calls it is.
        service = os.path.join(self.tmp, "admin.vm.volume.ImportWithSize")
        shutil.copy(source, service)
        os.chmod(service, 0o755)
        self.env.update(MOCK_IMPORT_SERVICE=service)

    def interrupt(self, send, output=subprocess.DEVNULL):
        """An update that is stopped by *send* when half of the image has
        been copied; returns its exit status and what it wrote to stderr."""
        self.use_the_real_service()
        errors = os.path.join(self.tmp, "stderr")
        with open(errors, "wb") as stderr:
            process = subprocess.Popen(  # pylint: disable=consider-using-with
                [os.path.join(DOM0, "install.sh"), "--preload", "2", self.new],
                env=dict(self.env, MOCK_IMPORT_HOLD=self.holding),
                stdout=output,
                stderr=stderr if output == subprocess.DEVNULL else subprocess.STDOUT,
                start_new_session=True,
            )

            def stop():
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()

            self.addCleanup(stop)
            deadline = time.monotonic() + 30
            while not os.path.exists(self.holding) and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertTrue(os.path.exists(self.holding))
            deadline = time.monotonic() + 10
            while "importing" not in self.root_volume() and time.monotonic() < deadline:
                time.sleep(0.05)
            self.assertIn("importing", self.root_volume())
            time.sleep(0.2)
            send(process)
            status = process.wait(timeout=60)
        with open(errors, encoding="utf-8") as stderr:
            return status, stderr.read()

    def assert_as_before(self):
        """The old image, a full pool, and nothing in the way of a new run."""
        self.assertNotIn("importing", self.root_volume())
        self.assertEqual(self.root_volume()["sha256"], self.old_hash)
        features = self.state()["qtb-dvm"]["features"]
        self.assertEqual(features["preload-dispvm-max"], "2")
        self.assertEqual(len(features["preload-dispvm"].split()), 2)
        self.assert_ok(self.install("--preload", "2", dist=self.new))
        self.assertNotEqual(self.root_volume()["sha256"], self.old_hash)

    def children(self, process, name):
        """Pids of processes in the group of *process* with *name* in their
        command line."""
        found = []
        for entry in filter(str.isdigit, os.listdir("/proc")):
            try:
                with open("/proc/{}/cmdline".format(entry), "rb") as cmdline:
                    words = cmdline.read().decode("utf-8", "replace")
                if os.getpgid(int(entry)) == process.pid and name in words:
                    found.append(int(entry))
            except (FileNotFoundError, ProcessLookupError):
                continue
        return found

    def test_the_real_service_script_imports_the_image(self):
        self.use_the_real_service()
        self.assert_ok(self.install("--preload", "2", dist=self.new))
        with open(os.path.join(self.new, "qtb-root.img"), "rb") as image:
            self.assertEqual(self.root_volume()["sha256"], hashlib.sha256(image.read()).hexdigest())

    def test_ctrl_c_discards_the_half_written_image(self):
        # A terminal sends SIGINT to all of them, the service included: it
        # dies without telling qubesd.
        status, stderr = self.interrupt(lambda p: os.killpg(p.pid, signal.SIGINT))
        self.assertNotEqual(status, 0)
        self.assertIn("no half-written image is left; run install.sh again", stderr)
        self.assert_as_before()

    def test_an_import_that_ended_before_the_signal_was_handled(self):
        # SIGTERM to the script alone: bash runs the trap when qvm-volume has
        # ended, here with success. The new image is in place, nothing has
        # recorded it, and the "fail" of the exit handler must not harm it.
        with open(os.path.join(self.new, "qtb-root.img"), "rb") as image:
            new_hash = hashlib.sha256(image.read()).hexdigest()

        def terminate(process):
            process.send_signal(signal.SIGTERM)
            time.sleep(0.3)
            os.unlink(self.holding)

        for driver in ("lvm", "reflink"):
            with self.subTest(driver=driver):
                self.env.update(MOCK_IMPORT_DRIVER=driver)
                status, stderr = self.interrupt(terminate)
                self.assertEqual(status, 143)
                self.assertEqual(self.root_volume()["sha256"], new_hash)
                self.assertIn(
                    "qubesd-query", [call[0] for call in self.calls()]
                )  # the case is only interesting when the handler ran
                self.assertNotIn("may hold an unfinished import", stderr)
                self.assertNotIn("discarded", stderr)
                self.assertIn("no half-written image is left; run install.sh again", stderr)
                self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "2")
                # Going back to the old bundle must not find the old hash and
                # keep the new image.
                self.assert_ok(self.install("--preload", "2"))
                self.assertEqual(self.root_volume()["sha256"], self.old_hash)
                self.assertEqual(
                    self.state()["qtb-template"]["features"]["qtb-image-sha256"], self.old_hash
                )

    def test_a_dry_run_ends_no_import(self):
        # Somebody else's import may be running, and a dry run takes no lock.
        # The signal arrives at the one moment that matters: with the line
        # that shows the import.
        hook = os.path.join(self.tmp, "hook.sh")
        with open(hook, "w", encoding="ascii") as script:
            script.write(
                'printf() {\n    builtin printf "$@"\n'
                '    case $* in *"would run"*"qvm-volume import"*) kill -TERM $$ ;; esac\n}\n'
            )
        before = self.state()
        result = self.install("--dry-run", dist=self.new, env={"BASH_ENV": hook})
        self.assertEqual(result.returncode, 143)
        self.assertIn("would run: qvm-volume import", result.stdout)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)

    def test_a_closed_terminal_discards_it_too(self):
        # SIGHUP to all, and every later write fails: the script must not die
        # of its own messages before it has cleaned up.
        read_end, write_end = os.pipe()
        self.addCleanup(os.close, write_end)

        def close_terminal(process):
            os.close(read_end)
            os.killpg(process.pid, signal.SIGHUP)

        status, _ = self.interrupt(close_terminal, output=write_end)
        self.assertNotEqual(status, 0)
        self.assert_as_before()

    def test_a_killed_qvm_volume_leaves_the_end_to_the_service(self):
        # The service sees the end of its input, reports the failure to
        # qubesd itself, and nothing remains to be done.
        def kill_the_client(process):
            for pid in self.children(process, "/bin/qvm-volume"):
                os.kill(pid, signal.SIGKILL)

        status, stderr = self.interrupt(kill_the_client)
        self.assertEqual(status, 1)
        self.assertIn("the root image was not imported", stderr)
        self.assertNotIn("may hold an unfinished import", stderr)
        self.assert_as_before()

    def test_kill_9_leaves_the_import_and_the_next_run_says_what_to_do(self):
        self.interrupt(lambda p: os.killpg(p.pid, signal.SIGKILL))
        self.assertIn("importing", self.root_volume())
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "0")
        # The next run cannot import, says why, and does not end an import
        # that might be somebody else's.
        result = self.install("--preload", "2", dist=self.new)
        self.assertEqual(result.returncode, 1)
        self.assertIn("Import operation in progress on", result.stderr)
        self.assertIn("After an interrupted run", result.stderr)
        self.assertIn("importing", self.root_volume())
        command = re.search(r"(?m)^ +(printf .*)$", result.stderr).group(1)
        answer = subprocess.run(
            ["sh", "-c", command], env=self.env, stdout=subprocess.PIPE, check=True
        ).stdout
        self.assertIn(b"Data import failed: interrupted", answer)
        self.assertNotIn("importing", self.root_volume())
        self.assertEqual(self.root_volume()["sha256"], self.old_hash)
        self.assert_ok(self.install("--preload", "2", dist=self.new))
        self.assertNotEqual(self.root_volume()["sha256"], self.old_hash)

    def test_the_command_in_the_document_is_the_one_the_script_prints(self):
        self.interrupt(lambda p: os.killpg(p.pid, signal.SIGKILL))
        result = self.install("--preload", "2", dist=self.new)
        command = re.search(r"(?m)^ +(printf .*)$", result.stderr).group(1)
        with open(os.path.join(DOM0, "..", "docs", "install.md"), encoding="utf-8") as document:
            text = re.sub(r"\\\n\s*", "", document.read())
        self.assertIn(" ".join(command.split()), text)

    def test_a_service_that_is_still_at_work_is_not_disturbed(self):
        # Something that looks like the service outlives the interruption.
        service = subprocess.Popen(  # pylint: disable=consider-using-with
            ["admin.vm.volume.ImportWithSize", "60"], executable="/bin/sleep"
        )
        self.addCleanup(service.wait)
        self.addCleanup(service.kill)
        self.env.update(QTB_IMPORT_WAIT="1")
        _, stderr = self.interrupt(lambda p: os.killpg(p.pid, signal.SIGINT))
        self.assertIn("may hold an unfinished import", stderr)
        self.assertIn("internal.vm.volume.ImportEnd qtb-template root", stderr)
        self.assertIn("importing", self.root_volume())
        self.assertNotIn("qubesd-query", [call[0] for call in self.calls()])
        # The pool is put back all the same.
        self.assertEqual(self.state()["qtb-dvm"]["features"]["preload-dispvm-max"], "2")

    def test_removing_and_installing_again_is_the_other_way_out(self):
        self.interrupt(lambda p: os.killpg(p.pid, signal.SIGKILL))
        subprocess.run(
            ["qvm-remove", "--force", "qtb-dvm", "qtb-template"], env=self.env, check=True
        )
        self.assert_ok(self.install("--preload", "2", dist=self.new))


class Preflight(InstallTestCase):
    """What install.sh finds out before it changes anything."""

    def set_globals(self, **values):
        with open(self.state_path, encoding="utf-8") as state_file:
            data = json.load(state_file)
        data["globals"] = values
        self.write_state(data)

    def refused(self, *args, dist=None, env=None):
        before = self.state()
        result = self.install(*args, dist=dist, env=env)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)
        return result.stderr

    def test_no_room_for_the_image(self):
        needed = 64 * 4096 + (1 << 30)
        message = self.refused(env={"MOCK_POOL_FREE": str(needed - 1)})
        self.assertIn("MiB free; the import needs", message)
        result = self.install("--dry-run", env={"MOCK_POOL_FREE": str(needed - 1)})
        self.assert_ok(result)
        self.assertIn("This would stop here: the storage pool", result.stdout)
        self.assert_ok(self.install(env={"MOCK_POOL_FREE": str(needed)}))
        # An update asks the pool the template is in. Without a new image
        # there is nothing to make room for.
        new = self.make_dist("dist2", b"second image")
        self.refused(dist=new, env={"MOCK_POOL_FREE": "0"})
        self.assertIn(["qvm-volume", "info", "qtb-template:root", "pool"], self.calls())
        self.assert_ok(self.install("--memory", "2500", env={"MOCK_POOL_FREE": "0"}))

    def test_a_pool_that_does_not_tell_its_size(self):
        result = self.install(env={"MOCK_POOL_FREE": "unknown"})
        self.assert_ok(result)
        self.assertIn("Could not read how much space is free", result.stdout)

    def test_qtb_dvm_as_the_default_with_a_global_pool(self):
        self.assert_ok(self.install())
        self.set_globals(default_dispvm="qtb-dvm")
        result = self.install()
        self.assert_ok(result)
        self.assertIn("warning: qtb-dvm is the default disposable template", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        subprocess.run(
            ["qvm-features", "dom0", "preload-dispvm-max", "3"], env=self.env, check=True
        )
        message = self.refused("--preload", "2")
        self.assertIn("preload-dispvm-max=3", message)
        self.assertIn("qubes-prefs default_dispvm default-dvm", message)
        self.assertIn("qvm-features --unset dom0 preload-dispvm-max", message)
        # The feature alone is about another template.
        self.set_globals()
        result = self.install("--preload", "2")
        self.assert_ok(result)
        self.assertEqual(result.stderr, "")

    def test_running_disposable_template(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["qtb-dvm"]["state"] = "Running"
        self.write_state(state)
        for new in (
            self.make_dist("dist2", b"second image"),
            self.make_dist("dist3", b"first image", kernel="qtb-6.18.72"),
        ):
            self.assertIn("qtb-dvm itself is running", self.refused(dist=new))
        self.assert_ok(self.install("--memory", "2500"))

    def test_an_empty_pool_is_filled_again(self):
        self.assert_ok(self.install("--preload", "2"))
        state = {"vms": self.state()}
        for name in state["vms"]["qtb-dvm"]["features"]["preload-dispvm"].split():
            del state["vms"][name]
        state["vms"]["qtb-dvm"]["features"]["preload-dispvm"] = ""
        self.write_state(state)
        result = self.install("--dry-run", "--preload", "2")
        self.assert_ok(result)
        self.assertIn("The pool is empty", result.stdout)
        self.assert_ok(self.install("--preload", "2"))
        self.assertEqual(
            self.changing_calls(),
            [
                ["qvm-features", "qtb-dvm", "preload-dispvm-max", "0"],
                ["qvm-features", "qtb-dvm", "preload-dispvm-max", "2"],
            ],
        )
        self.assertEqual(len(self.state()["qtb-dvm"]["features"]["preload-dispvm"].split()), 2)
        # Switched off on purpose: stays off.
        self.assert_ok(self.install("--preload", "0"))
        self.assert_ok(self.install("--preload", "0"))
        self.assertEqual(self.changing_calls(), [])

    def test_tcp_says_what_it_depends_on(self):
        result = self.install("--net", "tcp")
        self.assert_ok(result)
        self.assertIn("is decided by the firewall of sys-whonix, not by qtb", result.stdout)
        self.assertNotIn("firewall", self.install().stdout)


class EarlierPolicy(InstallTestCase):
    """Policy files that decide before 30-qtb.policy are shown."""

    def policy(self, name, text, directory="etc/qubes/policy.d"):
        path = self.path(os.path.join(directory, name))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="ascii") as out:
            out.write(text)

    def shown(self):
        result = self.install("--dry-run")
        self.assert_ok(result)
        return [
            line.strip().replace(self.root, "")
            for line in result.stdout.splitlines()
            if "/policy.d/" in line and "would run" not in line and self.root in line
        ]

    def test_nothing_to_show(self):
        self.policy("25-other.policy", "# qubes.Filecopy * @anyvm @anyvm allow\n\nqubes.Gpg * work vault allow\n")
        self.policy("30-user.policy", "qubes.Filecopy * @anyvm @anyvm allow\n")
        self.policy("90-default.policy", "* * @anyvm @anyvm ask\n")
        self.policy("20-old.policy.rpmsave", "* * @anyvm @anyvm allow\n")
        self.assertEqual(self.shown(), [])
        self.assertNotIn("Policy files that are read before", self.install().stdout)

    def test_lines_that_can_match_a_browser_qube(self):
        self.policy(
            "20-local.policy",
            "# mine\n"
            "qubes.Gpg * work vault allow\n"
            "qubes.Filecopy  *\t@anyvm @anyvm allow\n"
            "  qubes.OpenURL * @type:DispVM work allow\n"
            "qubes.VMShell * @type:AppVM work allow\n"
            "qubes.GetDate * @tag:created-by-dom0 @default allow target=dom0\n"
            "x.Y * disp12 work allow\n"
            "x.Y * * work allow\n"
            "x.Y * @dispvm:qtb-dvm work allow\n"
            "x.Y * @dispvm:default-dvm work allow\n"
            "x.Y * @adminvm work allow\n",
        )
        # By character code, whatever the locale: "-" sorts before ".".
        self.policy("30-qtb-user.policy", "x.Y * @anyvm work allow\n")
        self.policy("29-inc.policy", "!include include/something\n")
        self.policy("10-run.policy", "x.Y * @anyvm work allow\n", "run/qubes/policy.d")
        here = "/etc/qubes/policy.d/"
        self.assertEqual(
            self.shown(),
            [
                here + "20-local.policy:3: qubes.Filecopy * @anyvm @anyvm allow",
                here + "20-local.policy:4: qubes.OpenURL * @type:DispVM work allow",
                here + "20-local.policy:6: qubes.GetDate * @tag:created-by-dom0 @default allow target=dom0",
                here + "20-local.policy:7: x.Y * disp12 work allow",
                here + "20-local.policy:8: x.Y * * work allow",
                here + "20-local.policy:9: x.Y * @dispvm:qtb-dvm work allow",
                here + "29-inc.policy:1: !include include/something",
                here + "30-qtb-user.policy:1: x.Y * @anyvm work allow",
                "/run/qubes/policy.d/10-run.policy:1: x.Y * @anyvm work allow",
            ],
        )


class Uninstall(InstallTestCase):
    def test_uninstall_removes_exactly_what_was_installed(self):
        before = self.state()
        other = self.path("usr/local/bin/other-tool")
        os.makedirs(os.path.dirname(other))
        with open(other, "w", encoding="ascii") as handle:
            handle.write("not ours\n")
        foreign_kernel = self.path("var/lib/qubes/vm-kernels/qtb-foreign/vmlinuz")
        os.makedirs(os.path.dirname(foreign_kernel))
        with open(foreign_kernel, "w", encoding="ascii") as handle:
            handle.write("not ours either\n")
        self.assert_ok(self.install("--preload", "2"))
        # The template cannot be started; removing it needs no start.
        self.assertIn("prohibit-start", self.state()["qtb-template"]["features"])
        result = self.run_script("uninstall.sh")
        self.assert_ok(result)
        self.assertEqual(self.state(), before)
        self.assertEqual(
            sorted(self.tree()),
            ["usr/local/bin/other-tool", "var/lib/qubes/vm-kernels/qtb-foreign/vmlinuz"],
        )
        self.assertIn("left alone", result.stdout)

    def test_uninstall_refuses_while_a_browser_runs(self):
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["disp777"] = self.vm("DispVM", state="Running", template="qtb-dvm")
        self.write_state(state)
        result = self.run_script("uninstall.sh")
        self.assertEqual(result.returncode, 1)
        self.assertIn("disp777", result.stderr)
        self.assertIn("qtb-dvm", self.state())
        result = self.run_script("uninstall.sh", "--force")
        self.assert_ok(result)
        self.assertIn(["qvm-kill", "disp777"], self.changing_calls())
        for name in ("qtb-dvm", "qtb-template", "disp777"):
            self.assertNotIn(name, self.state())

    def test_uninstall_waits_for_discarded_preloads_to_be_removed(self):
        before = self.state()
        self.assert_ok(self.install("--preload", "2"))
        result = self.run_script("uninstall.sh", env={"MOCK_CLEANUP_LAG": "3"})
        self.assert_ok(result)
        self.assertEqual(self.state(), before)
        self.assertEqual([c for c in self.changing_calls() if c[0] == "qvm-kill"], [])

    def test_force_tolerates_a_browser_that_ends_before_it_is_killed(self):
        self.assert_ok(self.install("--preload", "0"))
        state = {"vms": self.state()}
        # Gone after ten calls of qvm-check or qvm-ls: the checks that
        # qubesd answers and that qtb-template exists, the listings of who is
        # based on it and of who uses the kernel, the check that qtb-dvm
        # exists, the two listings of who refers to it, the check that it does
        # not run, the listing that still shows the disposable and the check
        # that it runs.
        state["vms"]["disp777"] = dict(
            self.vm("DispVM", state="Running", template="qtb-dvm"), cleanup_after=10
        )
        self.write_state(state)
        result = self.run_script("uninstall.sh", "--force")
        self.assert_ok(result)
        self.assertIn(["qvm-kill", "disp777"], self.changing_calls())
        self.assertNotIn("qtb-dvm", self.state())

    def test_force_removes_a_disposable_that_was_never_started(self):
        # Left by a launch that was interrupted between its two requests.
        self.assert_ok(self.install())
        state = {"vms": self.state()}
        state["vms"]["disp777"] = self.vm("DispVM", template="qtb-dvm")
        self.write_state(state)
        refused = self.run_script("uninstall.sh")
        self.assertEqual(refused.returncode, 1)
        self.assertIn("disp777", refused.stderr)
        result = self.run_script("uninstall.sh", "--force")
        self.assert_ok(result)
        self.assertIn(["qvm-remove", "--force", "disp777"], self.changing_calls())
        for name in ("disp777", "qtb-dvm", "qtb-template"):
            self.assertNotIn(name, self.state())

    def test_uninstall_stops_when_qubes_cannot_be_listed(self):
        self.assert_ok(self.install())
        result = self.run_script("uninstall.sh", env={"MOCK_FAIL": "qvm-ls --raw-data"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot list the qubes", result.stderr)
        for name in ("qtb-dvm", "qtb-template"):
            self.assertIn(name, self.state())

    def test_a_foreign_qube_based_on_the_template_stops_the_removal(self):
        # Named qtb-dvm, but not marked as ours: it stays, so the template
        # cannot go.
        self.assert_ok(self.install("--preload", "0"))
        data = {"vms": self.state()}
        del data["vms"]["qtb-dvm"]["features"]["qtb-managed"]
        self.write_state(data)
        result = self.run_script("uninstall.sh")
        self.assertEqual(result.returncode, 1)
        self.assertIn("other qubes are based on qtb-template: qtb-dvm;", result.stderr)
        self.assertEqual(self.changing_calls(), [])

    def test_force_kills_a_running_template(self):
        before = self.state()
        self.assert_ok(self.install())
        data = {"vms": self.state()}
        data["vms"]["qtb-template"]["state"] = "Running"
        self.write_state(data)
        self.assert_ok(self.run_script("uninstall.sh", "--force"))
        self.assertIn(["qvm-kill", "qtb-template"], self.changing_calls())
        self.assertEqual(self.state(), before)

    def test_without_qubesd_nothing_is_removed(self):
        # Every qvm-check fails then, as for a qube that does not exist.
        self.assert_ok(self.install())
        before, tree = self.state(), self.tree()
        for args in ((), ("--force",), ("--dry-run",)):
            result = self.run_script("uninstall.sh", *args, env={"MOCK_FAIL": "qvm-check --quiet"})
            self.assertEqual(result.returncode, 1, args)
            self.assertIn("qubesd does not answer", result.stderr)
            self.assertEqual(self.changing_calls(), [], args)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.tree(), tree)

    def test_qubesd_that_goes_away_half_way_keeps_the_files(self):
        # Down from the removal of qtb-dvm on: the template looks as if it
        # were gone.
        self.assert_ok(self.install())
        tree = self.tree()
        result = self.run_script("uninstall.sh", env={"MOCK_DOWN_AFTER": "qvm-remove"})
        self.assertEqual(result.returncode, 1)
        self.assertIn("qubesd does not answer any more", result.stderr)
        self.assertIn("qtb-template", self.state())
        self.assertEqual(self.tree(), tree)
        os.unlink(self.state_path + ".down")
        self.assert_ok(self.run_script("uninstall.sh"))
        self.assertNotIn("qtb-template", self.state())
        self.assertEqual(self.tree(), {})

    def test_uninstall_twice_and_dry_run(self):
        self.assert_ok(self.install())
        before, tree = self.state(), self.tree()
        result = self.run_script("uninstall.sh", "--dry-run")
        self.assert_ok(result)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.state(), before)
        self.assertEqual(self.tree(), tree)
        self.assertIn("would run: qvm-remove --force qtb-dvm", result.stdout)
        self.assert_ok(self.run_script("uninstall.sh"))
        result = self.run_script("uninstall.sh")
        self.assert_ok(result)
        self.assertIn("Nothing to remove", result.stdout)
        self.assertEqual(self.changing_calls(), [])

    def test_uninstall_leaves_foreign_qubes(self):
        state = {"vms": self.state()}
        state["vms"]["qtb-dvm"] = self.vm("AppVM")
        self.write_state(state)
        result = self.run_script("uninstall.sh")
        self.assert_ok(result)
        self.assertIn("qtb-dvm", self.state())
        self.assertEqual(self.changing_calls(), [])

    def test_what_would_stop_the_removal_is_found_before_anything_changes(self):
        self.assert_ok(self.install())
        installed = self.state()
        for change, message in (
            (lambda data: data["vms"]["qtb-dvm"].update(state="Running"),
             "qtb-dvm itself is running"),
            (lambda data: data.update(globals={"default_dispvm": "qtb-dvm"}),
             "qubes-prefs default_dispvm default-dvm"),
            (lambda data: data.update(globals={"management_dispvm": "qtb-dvm"}),
             "qtb-dvm is the management_dispvm"),
            (lambda data: data["vms"]["work"]["prefs"].update(default_dispvm="qtb-dvm"),
             "qtb-dvm is the default_dispvm of: work;"),
            (lambda data: data["vms"]["work"]["prefs"].update(management_dispvm="qtb-dvm"),
             "qtb-dvm is the management_dispvm of: work; go back to the system's for each: "
             "qvm-prefs --default QUBE management_dispvm"),
            # Our own template counts: it is removed after qtb-dvm. The
            # disposable has the value from there, and does not.
            (lambda data: (
                data["vms"]["qtb-template"]["prefs"].update(management_dispvm="qtb-dvm"),
                data["vms"].update({"disp777": self.vm("DispVM", template="qtb-dvm")})),
             "qtb-dvm is the management_dispvm of: qtb-template;"),
            (lambda data: data["vms"]["work"]["prefs"].update(kernel=KERNEL),
             "other qubes use a kernel that would be removed: work (" + KERNEL + "); "
             "go back to the system's for each: qvm-prefs --default QUBE kernel"),
            # A disposable has the kernel of its template's template.
            (lambda data: data["vms"].update({
                "disp778": self.vm("DispVM", template="my-dvm"),
                "my-dvm": self.vm("AppVM", template="my-template"),
                "my-template": self.vm("TemplateVM", prefs={"kernel": KERNEL})}),
             ": disp778 ({0}), my-dvm ({0}), my-template ({0});".format(KERNEL)),
            (lambda data: data.update(globals={"default_kernel": KERNEL}),
             KERNEL + " is the default_kernel of this system;"),
            # A copy of qtb-dvm: qubesd would refuse to remove the template
            # when qtb-dvm is already gone.
            (lambda data: data["vms"].update({"my-dvm": self.vm("AppVM", template="qtb-template")}),
             "other qubes are based on qtb-template: my-dvm;"),
            (lambda data: data["vms"]["qtb-template"].update(state="Running"),
             "qtb-template is running"),
            (lambda data: data["vms"].update(
                {"disp777": self.vm("DispVM", state="Running", template="qtb-dvm")}),
             "Tor Browser disposables are running (disp777);"),
        ):
            data = {"vms": json.loads(json.dumps(installed))}
            change(data)
            self.write_state(data)
            changed = self.state()
            result = self.run_script("uninstall.sh")
            self.assertEqual(result.returncode, 1, message)
            self.assertIn(message, result.stderr)
            # The pool is still on.
            self.assertEqual(self.changing_calls(), [])
            self.assertEqual(self.state(), changed)
            result = self.run_script("uninstall.sh", "--dry-run")
            self.assert_ok(result)
            self.assertIn("would stop here: ", result.stdout)
            self.assertIn(message, result.stdout)

    def test_a_kernel_in_use_stays_although_our_qubes_are_gone(self):
        self.assert_ok(self.install("--preload", "0"))
        data = {"vms": self.state()}
        for name in ("qtb-dvm", "qtb-template"):
            del data["vms"][name]
        data["vms"]["work"]["prefs"].update(kernel=KERNEL)
        self.write_state(data)
        tree = self.tree()
        result = self.run_script("uninstall.sh")
        self.assertEqual(result.returncode, 1)
        self.assertIn("use a kernel that would be removed: work", result.stderr)
        self.assertEqual(self.changing_calls(), [])
        self.assertEqual(self.tree(), tree)

    def test_what_does_not_stop_the_removal(self):
        # A setting of qtb-dvm that names qtb-dvm (its disposables have the
        # same), and a kernel that is called like ours and is not.
        foreign = self.path("var/lib/qubes/vm-kernels/qtb-foreign/vmlinuz")
        os.makedirs(os.path.dirname(foreign))
        with open(foreign, "w", encoding="ascii") as handle:
            handle.write("not ours\n")
        self.assert_ok(self.install("--preload", "2"))
        data = {"vms": self.state()}
        data["vms"]["qtb-dvm"]["prefs"].update(
            default_dispvm="qtb-dvm", management_dispvm="qtb-dvm"
        )
        data["vms"]["work"]["prefs"].update(kernel="qtb-foreign")
        self.write_state(data)
        self.assert_ok(self.run_script("uninstall.sh"))
        self.assertNotIn("qtb-dvm", self.state())
        self.assertEqual(list(self.tree()), ["var/lib/qubes/vm-kernels/qtb-foreign/vmlinuz"])

    def test_force_kills_a_running_disposable_template(self):
        before = self.state()
        self.assert_ok(self.install())
        data = {"vms": self.state()}
        data["vms"]["qtb-dvm"]["state"] = "Running"
        self.write_state(data)
        self.assert_ok(self.run_script("uninstall.sh", "--force"))
        self.assertIn(["qvm-kill", "qtb-dvm"], self.changing_calls())
        self.assertEqual(self.state(), before)

    def test_reinstall_after_uninstall(self):
        self.assert_ok(self.install())
        self.assert_ok(self.run_script("uninstall.sh"))
        self.assert_ok(self.install())
        self.assertIn("qtb-dvm", self.state())


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]] + sys.argv[1:])
