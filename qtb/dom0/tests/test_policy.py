#!/usr/bin/python3
"""30-qtb.policy evaluated by the real qrexec policy parser.

The parser is the one qrexec-policy-daemon uses in dom0 (module
qrexec.policy.parser of qubes-core-qrexec, release4.3). It is imported from a
copy of the sources named by $QTB_QREXEC_SRC; without that variable the tests
are skipped.

$QTB_POLICY_DEFAULTS names a directory with the policy files Qubes itself
installs into /etc/qubes/policy.d (run-tests.sh fills it from the reference
checkouts; see there for which files). Every test loads a directory that
holds those files, once without 30-qtb.policy ("before": the system as it is
without qtb) and once with it ("after"). Without the variable the tests that
need the shipped files are skipped.

The policy template is rendered the way install.sh does it. Run with -v to
see the tables of example calls and decisions.
"""

import asyncio
import importlib.machinery
import importlib.util
import itertools
import logging
import os
import pathlib
import re
import shutil
import sys
import tempfile
import types
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
TEMPLATE = os.path.join(os.path.dirname(HERE), "30-qtb.policy.in")
QREXEC_SRC = os.environ.get("QTB_QREXEC_SRC", "")
DEFAULTS = os.environ.get("QTB_POLICY_DEFAULTS", "")
VERBOSE = "-v" in sys.argv or "--verbose" in sys.argv

if QREXEC_SRC:
    sys.path.insert(0, QREXEC_SRC)
    from qrexec import exc  # pylint: disable=import-error,wrong-import-position
    from qrexec.policy import parser  # pylint: disable=import-error,wrong-import-position

# DESIGN.md section 7, with the Tor qube of these tests.
DESIGN_RULES = """\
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


def render(torvm="sys-whonix", autostart=True):
    """The policy file as install.sh writes it (with --no-autostart when
    autostart is false)."""
    with open(TEMPLATE, encoding="ascii") as template:
        text = template.read()
    return text.replace("@TORVM@", torvm).replace(
        "@ALLOW_OPTIONS@", "" if autostart else " autostart=no"
    )


def rules(text):
    return "".join(
        line + "\n" for line in text.splitlines() if line and not line.startswith("#")
    )


def qube(klass, tags=(), dvm_template=False, uuid_tail=0, default_dispvm="default-dvm"):
    return {
        "tags": tuple(tags),
        "type": klass,
        "template_for_dispvms": dvm_template,
        "default_dispvm": default_dispvm,
        "power_state": "Running",
        "icon": "appvm-red",
        "guivm": "dom0",
        "uuid": "00000000-0000-0000-0000-{:012d}".format(uuid_tail),
    }


def system_info(tor_state="Running"):
    """What qubesd would report: the qubes of a small system. disp4242 is a
    browser qube: a disposable of qtb-dvm carries the tag "qtb" copied from
    it, and its default_dispvm is its own disposable template (the default of
    that property in qubes/vm/dispvm.py)."""
    domains = {
        "dom0": qube("AdminVM", uuid_tail=0),
        "sys-whonix": qube("AppVM", uuid_tail=1),
        "sys-net": qube("AppVM", uuid_tail=9),
        "anon-whonix": qube("AppVM", tags=("anon-vm",), uuid_tail=2),
        "work": qube("AppVM", uuid_tail=3),
        "default-dvm": qube("AppVM", dvm_template=True, uuid_tail=4),
        "qtb-dvm": qube("AppVM", tags=("qtb",), dvm_template=True, uuid_tail=5),
        "disp4242": qube(
            "DispVM",
            tags=("qtb", "created-by-dom0", "disp-created-by-dom0"),
            uuid_tail=6,
            default_dispvm="qtb-dvm",
        ),
        "disp4343": qube("DispVM", tags=("qtb",), uuid_tail=10, default_dispvm="qtb-dvm"),
        "disp100": qube("DispVM", tags=("disp-created-by-work",), uuid_tail=7),
        "qtb-template": qube("TemplateVM", uuid_tail=8),
    }
    domains["sys-whonix"]["power_state"] = tor_state
    for name, entry in list(domains.items()):
        entry["name"] = name
        domains["uuid:" + entry["uuid"]] = entry
    return types.MappingProxyType({"domains": types.MappingProxyType(domains)})


SILENT = "deny (silent)"
NOTIFY = "deny (notify)"
NO_RULE = "deny (no rule matches)"
TOR = "allow target=sys-whonix"

# The two qtb services: (service, argument, source, target) -> decision
QTB_CALLS = [
    (("qtb.SocksMux", "+", "disp4242", "@default"), TOR),
    (("qtb.Socks", "+", "disp4242", "@default"), TOR),
    (("qtb.SocksMux", "+", "disp4242", ""), TOR),
    (("qtb.SocksMux", "+", "qtb-dvm", "@default"), TOR),
    # With an argument: not the service the Tor qube offers.
    (("qtb.Socks", "+9150", "disp4242", "@default"), NOTIFY),
    (("qtb.SocksMux", "+x", "disp4242", "@default"), NOTIFY),
    (("qtb.SocksMux", "+" + "A" * 200, "disp4242", "@default"), NOTIFY),
    # A browser qube that names a target.
    (("qtb.SocksMux", "+", "disp4242", "sys-whonix"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "work"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "dom0"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "@adminvm"), NOTIFY),
    (("qtb.Socks", "+", "disp4242", "@adminvm"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "@dispvm"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "@dispvm:qtb-dvm"), NOTIFY),
    (("qtb.Socks", "+", "disp4242", "@dispvm:default-dvm"), NOTIFY),
    (("qtb.Socks", "+", "disp4242", "anon-whonix"), NOTIFY),
    (("qtb.SocksMux", "+", "disp4242", "uuid:00000000-0000-0000-0000-000000000001"), NOTIFY),
    # Qubes without the tag.
    (("qtb.SocksMux", "+", "work", "@default"), NOTIFY),
    (("qtb.SocksMux", "+", "work", "sys-whonix"), NOTIFY),
    (("qtb.Socks", "+", "disp100", "@default"), NOTIFY),
    (("qtb.Socks", "+", "anon-whonix", "sys-whonix"), NOTIFY),
    (("qtb.SocksMux", "+", "sys-whonix", "@default"), NOTIFY),
    (("qtb.SocksMux", "+", "qtb-template", "@default"), NOTIFY),
    # Other spellings of the services: caught by the last two lines for a
    # browser qube, unknown to the policy for any other.
    (("qtb.SocksMuxx", "+", "disp4242", "@default"), SILENT),
    (("qtb.socks", "+", "disp4242", "@default"), SILENT),
    (("qtb.socks", "+", "work", "@default"), NO_RULE),
]

# What a browser qube may call: call -> (before, after). "before" is the
# shipped policy alone.
OWN_DVM = "allow target=@dispvm:qtb-dvm"
BROWSER_CALLS = [
    (("qubes.OpenURL", "+", "disp4242", "@dispvm"), OWN_DVM, SILENT),
    (("qubes.VMShell", "+", "disp4242", "@dispvm"), OWN_DVM, SILENT),
    (("qubes.StartApp", "+firefox", "disp4242", "@dispvm"), OWN_DVM, SILENT),
    (("qubes.VMExec", "+id", "disp4242", "@dispvm"), OWN_DVM, SILENT),
    # The shipped "@dispvm allow" lines cover the caller's default disposable
    # template only; naming another one is an "ask".
    (("qubes.OpenURL", "+", "disp4242", "@dispvm:default-dvm"), "ask", SILENT),
    (("qubes.OpenURL", "+", "disp4242", "work"), "ask", SILENT),
    (("qubes.StartApp", "+firefox", "disp4242", "work"), "ask", SILENT),
    (("qubes.VMShell", "+", "disp4242", "work"), NOTIFY, SILENT),
    (("qubes.GetDate", "+", "disp4242", "@default"), "allow target=dom0", SILENT),
    (("qubes.GetDate", "+", "disp4242", "dom0"), NO_RULE, SILENT),
    (("qubes.FeaturesRequest", "+", "disp4242", "dom0"), "allow target=dom0", SILENT),
    (("qubes.FeaturesRequest", "+", "disp4242", "@adminvm"), "allow target=dom0", SILENT),
    (("qubes.Filecopy", "+", "disp4242", "work"), "ask", SILENT),
    (("qubes.Filecopy", "+", "disp4242", "@default"), "ask", SILENT),
    (("qubes.Notifications", "+", "disp4242", "@default"), "allow target=dom0", SILENT),
    (("qubes.SyncAppMenus", "+", "disp4242", "dom0"), "allow target=dom0", SILENT),
    (("qubes.ConnectTCP", "+22", "disp4242", "work"), NOTIFY, SILENT),
    (("admin.vm.List", "+", "disp4242", "dom0"), NO_RULE, SILENT),
    (("no.such.Service", "+", "disp4242", "work"), NO_RULE, SILENT),
    (("qtb.SocksMux", "+", "disp4242", "@default"), NO_RULE, TOR),
    (("qtb.SocksMux", "+9150", "disp4242", "@default"), NO_RULE, NOTIFY),
    (("qtb.Socks", "+", "disp4242", "@default"), NO_RULE, TOR),
    (("qtb.Socks", "+9150", "disp4242", "@default"), NO_RULE, NOTIFY),
    # The disposable template carries the tag too (it is never started by
    # qtb, but nothing else stops a user from starting it).
    (("qubes.OpenURL", "+", "qtb-dvm", "@dispvm"), "allow target=@dispvm:default-dvm", SILENT),
    (("qubes.GetDate", "+", "qtb-dvm", "@default"), "allow target=dom0", SILENT),
]

UNTAGGED = ("work", "anon-whonix", "disp100", "sys-whonix", "default-dvm", "qtb-template")
# qtb-template is there for the one shipped line with a redirect by qube type
# (qubes.UpdatesProxy for templates), which must keep working for it.
TARGETS = (
    "@default",
    "@dispvm",
    "@dispvm:default-dvm",
    "@dispvm:qtb-dvm",
    "@adminvm",
    "dom0",
    "work",
    "sys-whonix",
    "disp4242",
    "qtb-dvm",
)


CLIPBOARD = "qubes.ClipboardPaste"

# Ctrl+Shift+V in the target qube, with text copied in the source qube. The
# request carries both names; "ask" lets the paste happen (see ClipboardTest).
# (source of the text, target) -> decision, the same with and without qtb.
PASTES = [
    # Out of a browser qube.
    ("disp4242", "work", "ask"),
    ("disp4242", "disp100", "ask"),
    ("disp4242", "sys-whonix", "ask"),
    ("disp4242", "disp4343", "ask"),
    # Into a browser qube.
    ("work", "disp4242", "ask"),
    ("disp100", "disp4242", "ask"),
    ("dom0", "disp4242", "ask"),
    # Text goes nowhere into dom0: no shipped line says so, none is needed.
    ("disp4242", "dom0", None),
    # Not our business.
    ("work", "disp100", "ask"),
    ("work", "dom0", NO_RULE),
]


def shipped_services():
    """Every service the shipped policy files for ordinary services
    (90-default.policy, 90-default-gui-daemon.policy) have a line for."""
    names = set()
    for name in ("90-default.policy", "90-default-gui-daemon.policy"):
        with open(os.path.join(DEFAULTS, name), encoding="ascii") as source:
            for line in source:
                match = re.match(r"([A-Za-z][A-Za-z0-9._-]*)\s", line)
                if match:
                    names.add(match.group(1))
    return sorted(names)


class PolicyCase(unittest.TestCase):
    """A policy directory with the shipped files, with or without ours."""

    def setUp(self):
        self.base = tempfile.mkdtemp(prefix="qtb-policy-test-")
        self.addCleanup(shutil.rmtree, self.base)
        self.before = self.new_directory("before")
        self.after = self.new_directory("after")
        self.loaded = {}
        self.write(self.after, "30-qtb.policy", render())
        self.info = system_info()

    def new_directory(self, name):
        path = os.path.join(self.base, name)
        if DEFAULTS:
            shutil.copytree(DEFAULTS, path)
        else:
            os.mkdir(path)
        return path

    def write(self, directory, name, text):
        with open(os.path.join(directory, name), "w", encoding="ascii") as out:
            out.write(text)
        self.loaded.pop(directory, None)

    def policy(self, directory):
        """The directory as the policy daemon loads it; parsed once and again
        after a file in it was written."""
        if directory not in self.loaded:
            self.loaded[directory] = parser.FilePolicy(policy_path=pathlib.Path(directory))
        return self.loaded[directory]

    def decide(self, call, directory=None, info=None):
        policy = self.policy(directory or self.after)
        request = parser.Request(*call, system_info=info or self.info)
        try:
            resolution = policy.evaluate(request)
        except exc.AccessDenied as denied:
            if "no matching rule" in str(denied):
                return NO_RULE
            return NOTIFY if denied.notify else SILENT
        if isinstance(resolution, parser.AllowResolution):
            return "allow target={}".format(resolution.target)
        return "ask"

    @staticmethod
    def show(title, rows):
        if VERBOSE:
            sys.stderr.write("\n{}\n{}\n".format(title, "\n".join(rows)))


def describe(call):
    return "{:22s} {:9s} {:11s} -> {:19s}".format(
        call[0], call[1][:9], call[2], (call[3] or '""')[:19]
    )


@unittest.skipUnless(QREXEC_SRC, "QTB_QREXEC_SRC is not set")
class TemplateTest(PolicyCase):
    def test_rules_are_the_nine_of_the_design(self):
        self.assertEqual(rules(render()), DESIGN_RULES)

    def test_lint_accepts_every_line(self):
        from qrexec.tools import qubes_policy_lint  # pylint: disable=import-error,import-outside-toplevel

        for autostart in (True, False):
            self.write(self.after, "30-qtb.policy", render(autostart=autostart))
            path = os.path.join(self.after, "30-qtb.policy")
            self.assertFalse(qubes_policy_lint.parse_file(path), autostart)

    def test_allow_to_default_without_target_is_rejected(self):
        # Why the allow lines carry target=: the parser refuses them otherwise.
        with self.assertRaises(exc.PolicySyntaxError):
            parser.StringPolicy(
                policy={"__main__": "qtb.SocksMux + @tag:qtb @default allow\n"}
            )

    def test_qtb_services(self):
        rows = []
        for call, expected in QTB_CALLS:
            decision = self.decide(call)
            rows.append("{} : {}".format(describe(call), decision))
            self.assertEqual(decision, expected, call)
        self.show("the two qtb services, with 30-qtb.policy:", rows)

    def test_target_that_does_not_exist_is_taken_as_default(self):
        # The parser does that itself, before any rule is looked at; the
        # call still ends in the Tor qube and nowhere else.
        with self.assertLogs(level="WARNING") as logs:
            decision = self.decide(("qtb.SocksMux", "+", "disp4242", "no-such-qube"))
        self.assertEqual(decision, TOR)
        self.assertIn("using @default instead", logs.output[0])

    def test_wins_over_files_that_sort_later(self):
        self.write(self.after, "35-compat.policy", "qtb.SocksMux * @anyvm @anyvm allow\n")
        self.write(
            self.after,
            "95-late.policy",
            "qtb.Socks * @anyvm @anyvm allow\nqubes.GetDate * @tag:qtb @anyvm allow target=dom0\n",
        )
        self.assertEqual(self.decide(("qtb.SocksMux", "+", "work", "sys-whonix")), NOTIFY)
        self.assertEqual(self.decide(("qtb.Socks", "+", "work", "sys-whonix")), NOTIFY)
        self.assertEqual(self.decide(("qubes.GetDate", "+", "disp4242", "@default")), SILENT)
        self.assertEqual(self.decide(("qtb.SocksMux", "+", "disp4242", "@default")), TOR)

    def test_a_file_that_sorts_earlier_overrides(self):
        # How a user opens something for the browser qubes on purpose.
        self.write(
            self.after,
            "20-local-qtb.policy",
            "qtb.SocksMux + work @default allow target=anon-whonix\n"
            "qubes.Filecopy * @tag:qtb work ask\n"
            "qubes.ClipboardPaste * @tag:qtb @anyvm deny\n",
        )
        self.assertEqual(
            self.decide(("qtb.SocksMux", "+", "work", "@default")),
            "allow target=anon-whonix",
        )
        self.assertEqual(self.decide(("qubes.Filecopy", "+", "disp4242", "work")), "ask")
        self.assertEqual(self.decide(("qubes.Filecopy", "+", "disp4242", "sys-whonix")), SILENT)
        self.assertEqual(self.decide((CLIPBOARD, "+", "disp4242", "work")), NOTIFY)

    def test_clipboard_rules_in_later_files_apply_to_pasting_in_only(self):
        # What the comment in the policy file says about the file the Global
        # Config tool writes.
        self.write(
            self.after,
            "50-config-clipboard.policy",
            "qubes.ClipboardPaste * @anyvm @anyvm deny\n",
        )
        self.assertEqual(self.decide((CLIPBOARD, "+", "disp4242", "work")), "ask")
        self.assertEqual(self.decide((CLIPBOARD, "+", "work", "disp4242")), NOTIFY)


@unittest.skipUnless(QREXEC_SRC, "QTB_QREXEC_SRC is not set")
class AutostartTest(PolicyCase):
    """autostart=no on the allow lines (install.sh --no-autostart)."""

    def decide_with(self, autostart, tor_state):
        self.write(self.after, "30-qtb.policy", render(autostart=autostart))
        return self.decide(
            ("qtb.SocksMux", "+", "disp4242", "@default"), info=system_info(tor_state)
        )

    def test_parser_accepts_it_on_allow_and_only_yes_or_no(self):
        text = render(autostart=False)
        self.assertEqual(rules(text).count(" autostart=no\n"), 2)
        parser.StringPolicy(policy={"__main__": text})
        with self.assertRaises(exc.PolicySyntaxError):
            parser.StringPolicy(
                policy={"__main__": text.replace("autostart=no", "autostart=never")}
            )
        # A deny line does not take it: the option belongs to allow and ask.
        with self.assertRaises(exc.PolicySyntaxError):
            parser.StringPolicy(
                policy={"__main__": "qtb.SocksMux * @anyvm @anyvm deny autostart=no\n"}
            )

    def test_default_starts_a_tor_qube_that_is_not_running(self):
        rows = []
        for state in ("Running", "Halted", "Paused", "Transient"):
            decision = self.decide_with(True, state)
            rows.append("autostart (default)  tor qube {:9s} : {}".format(state, decision))
            self.assertEqual(decision, TOR, state)
        request = parser.Request(
            "qtb.SocksMux", "+", "disp4242", "@default", system_info=system_info("Halted")
        )
        # This flag is what makes qrexec-daemon call admin.vm.Start.
        self.assertTrue(self.policy(self.after).evaluate(request).autostart)
        self.show("allow lines as shipped:", rows)

    def test_autostart_no_refuses_unless_the_tor_qube_runs(self):
        rows = []
        for state, expected in (
            ("Running", TOR),
            ("Halted", SILENT),
            ("Paused", SILENT),
            ("Transient", SILENT),
        ):
            decision = self.decide_with(False, state)
            rows.append("autostart=no         tor qube {:9s} : {}".format(state, decision))
            self.assertEqual(decision, expected, state)
        policy = self.policy(self.after)
        request = parser.Request(
            "qtb.SocksMux", "+", "disp4242", "@default", system_info=system_info("Halted")
        )
        with self.assertRaises(exc.AccessDenied) as caught:
            policy.evaluate(request)
        self.assertIn("would require autostart", str(caught.exception))
        running = parser.Request(
            "qtb.SocksMux", "+", "disp4242", "@default", system_info=system_info("Running")
        )
        self.assertFalse(policy.evaluate(running).autostart)
        self.show("allow lines with --no-autostart:", rows)


@unittest.skipUnless(QREXEC_SRC, "QTB_QREXEC_SRC is not set")
@unittest.skipUnless(DEFAULTS, "QTB_POLICY_DEFAULTS is not set")
class ShippedPolicyTest(PolicyCase):
    """30-qtb.policy next to the policy files Qubes installs."""

    def test_the_shipped_files_are_there(self):
        for name in (
            "90-default.policy",
            "90-default-gui-daemon.policy",
            "91-admin-default-deny.policy",
        ):
            self.assertTrue(os.path.isfile(os.path.join(self.before, name)), name)
        self.assertFalse(os.path.exists(os.path.join(self.before, "30-qtb.policy")))
        self.assertIn("qubes.OpenURL", shipped_services())
        self.assertIn(CLIPBOARD, shipped_services())
        self.assertIn("qubes.WindowIconUpdater", shipped_services())
        self.assertGreater(len(shipped_services()), 15)

    def test_browser_qube_before_and_after(self):
        rows = []
        for call, before, after in BROWSER_CALLS:
            was = self.decide(call, self.before)
            now = self.decide(call, self.after)
            rows.append("{} : {:32s} | {}".format(describe(call), was, now))
            self.assertEqual((was, now), (before, after), call)
        self.show(
            "a browser qube (tag qtb): shipped policy alone | with 30-qtb.policy", rows
        )

    def test_browser_qube_gets_nothing_but_the_two_services(self):
        # Every service of the shipped files, to every kind of target. The
        # clipboard is not a call of the browser qube; ClipboardTest has it.
        count = 0
        for service, target, source in itertools.product(
            [name for name in shipped_services() if name != CLIPBOARD],
            TARGETS,
            ("disp4242", "qtb-dvm"),
        ):
            for argument in ("+", "+argument"):
                decision = self.decide((service, argument, source, target))
                self.assertEqual(decision, SILENT, (service, argument, source, target))
                count += 1
        self.show("denied silently to a browser qube:", ["{} calls".format(count)])

    def test_untagged_qubes_are_unaffected(self):
        # The same decision with and without our file, for every service of
        # the shipped file. The two qtb services are the one difference, and
        # only in wording: unknown before, denied after.
        services = shipped_services()
        changed = []
        count = 0
        for service, source, target in itertools.product(services, UNTAGGED, TARGETS):
            if source == target:
                continue
            for argument in ("+", "+argument"):
                call = (service, argument, source, target)
                was = self.decide(call, self.before)
                now = self.decide(call, self.after)
                count += 1
                if was != now:
                    changed.append((call, was, now))
        self.assertEqual(changed, [])
        seen = set()
        for service in services:
            for source in UNTAGGED:
                seen.add(self.decide((service, "+", source, "@dispvm"), self.after))
        # The matrix is not all one answer: it would prove nothing then.
        self.assertGreaterEqual(len(seen), 3, seen)
        for source in UNTAGGED:
            for service in ("qtb.SocksMux", "qtb.Socks"):
                call = (service, "+", source, "@default")
                self.assertEqual(self.decide(call, self.before), NO_RULE)
                self.assertEqual(self.decide(call, self.after), NOTIFY)
        self.show(
            "qubes without the tag ({}):".format(", ".join(UNTAGGED)),
            ["{} calls decided the same with and without 30-qtb.policy".format(count)],
        )

    def test_calls_into_a_browser_qube_are_not_ours_to_decide(self):
        # Every line for the browser qubes matches the source only.
        for call in (
            ("qubes.Filecopy", "+", "work", "disp4242"),
            ("qubes.OpenURL", "+", "work", "disp4242"),
            ("qubes.VMShell", "+", "work", "disp4242"),
        ):
            self.assertEqual(self.decide(call, self.before), self.decide(call, self.after), call)


@unittest.skipUnless(QREXEC_SRC, "QTB_QREXEC_SRC is not set")
@unittest.skipUnless(DEFAULTS, "QTB_POLICY_DEFAULTS is not set")
class ClipboardTest(PolicyCase):
    """Text between qubes with the Qubes clipboard. The GUI daemon of the
    qube in which Ctrl+Shift+V is pressed asks the policy daemon about
    qubes.ClipboardPaste, with the qube the text was copied in as the source
    (evaluate_clipboard_policy in gui-daemon/xside.c); it pastes when the
    answer is result=allow."""

    def paste(self, source, target, directory):
        """The policy daemon's answer to the GUI daemon: the request goes
        through the daemon's own function for that socket."""
        # The daemon watches the policy directory with pyinotify. Not needed
        # here, and not in Python's standard library.
        if importlib.util.find_spec("pyinotify") is None:
            sys.modules["pyinotify"] = types.SimpleNamespace(
                ProcessEvent=object, __spec__=importlib.machinery.ModuleSpec("pyinotify", None)
            )
        from qrexec.tools import qrexec_policy_daemon as daemon  # pylint: disable=import-error,import-outside-toplevel

        answer = bytearray()

        async def evaluate():
            reader = asyncio.StreamReader()
            reader.feed_data(source.encode() + b"\0" + target.encode())
            reader.feed_eof()

            async def drain():
                pass

            await daemon.qrexec_policy_eval(
                logging.getLogger("qtb-test"),
                types.SimpleNamespace(get_policy=lambda: self.policy(directory)),
                False,
                b"policy.EvalSimple",
                reader,
                types.SimpleNamespace(write=answer.extend, drain=drain),
                "dom0",
                CLIPBOARD.encode() + b"+",
            )

        with mock.patch.object(daemon, "get_system_info", lambda: self.info):
            asyncio.run(evaluate())
        return answer.decode()

    def test_each_direction(self):
        rows = []
        for source, target, expected in PASTES:
            was = self.decide((CLIPBOARD, "+", source, target), self.before)
            now = self.decide((CLIPBOARD, "+", source, target), self.after)
            rows.append("{:10s} -> {:10s} : {:24s} | {}".format(source, target, was, now))
            if expected is None:
                self.assertEqual((was, now), (NO_RULE, SILENT), (source, target))
            else:
                self.assertEqual((was, now), (expected, expected), (source, target))
        self.show("clipboard: shipped policy alone | with 30-qtb.policy", rows)

    def test_the_gui_daemon_is_told_to_paste(self):
        for directory in (self.before, self.after):
            self.assertIn("result=allow", self.paste("disp4242", "work", directory))
            self.assertIn("result=allow", self.paste("work", "disp4242", directory))
            self.assertIn("result=allow", self.paste("dom0", "disp4242", directory))
            self.assertEqual("result=deny\n", self.paste("disp4242", "dom0", directory))


if __name__ == "__main__":
    unittest.main()
