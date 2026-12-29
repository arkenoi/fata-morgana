#!/usr/bin/env python3
"""
test_onion_aliases.py - tools/onion_aliases.py accepts what it should and
nothing else.

Works offline on a rule set of its own, signed with a key made for the run,
and a stand-in for the browser's omni.ja that names this key.  With a built
tree ($QTB_BUILD/rootfs/tb-root) the module of the real browser is looked at,
too.  Needs the openssl command.  Run by tests/alias-check.sh.
"""
import base64
import gzip
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "..", "tools", "onion_aliases.py")
MODULE = "moz-src/browser/components/onionservices/OnionAliasStore.sys.mjs"
REAL_OMNI = os.path.join(os.environ.get("QTB_BUILD", os.path.expanduser("~/.cache/qtb-build")),
                         "rootfs/tb-root/opt/tor-browser/Browser/omni.ja")
CHANNEL = r'''import nothing;

const SECURE_DROP = {
  name: "SecureDropTorOnion2021",
  pathPrefix: "https://rules.invalid/2021/",
  jwk: {
    kty: "RSA",
    e: "AQAB",
    n: "%s",
  },
  scope: /^https?:\/\/[a-z0-9-]+(?:\.[a-z0-9-]+)*\.securedrop\.tor\.onion\//,
  enabled: true,
  mappings: [],
  currentTimestamp: 0,
};

export const more = 1;
'''
STAMP = 1700000000
LONG = "a" * 28 + "b" * 28


def rule(name, to=None, pattern=None, target=None, **more):
    alias = name + ".securedrop.tor.onion"
    return {"name": name, "target": target or [alias],
            "rule": [{"from": pattern or "^http[s]?://" + alias, "to": to or "http://%s.onion" % LONG}], **more}


def openssl(*args, **kw):
    return subprocess.run(["openssl"] + list(args), check=True, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, **kw).stdout


def modulus(key):
    text = openssl("rsa", "-in", key, "-noout", "-modulus").decode()
    return base64.urlsafe_b64encode(bytes.fromhex(text.strip().split("=")[1])).decode().rstrip("=")


class Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.keys = tempfile.mkdtemp(prefix="alias-test-")
        cls.addClassCleanup(shutil.rmtree, cls.keys)
        for name, bits in (("good", 4096), ("other", 4096), ("short", 2048)):
            openssl("genrsa", "-out", "%s/%s.pem" % (cls.keys, name), str(bits))

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="alias-test-")
        self.addCleanup(shutil.rmtree, self.dir)
        self.dl = self.dir + "/dl"
        self.out = self.dir + "/onion-aliases.json"
        os.mkdir(self.dl)
        self.module(CHANNEL % modulus(self.keys + "/good.pem"))

    def module(self, text):
        self.omni = self.dir + "/omni.ja"
        with zipfile.ZipFile(self.omni, "w") as z:
            z.writestr(MODULE, text)
        self.pin = hashlib.sha256(text.encode()).hexdigest()

    def publish(self, rulesets, stamp=STAMP, announced=STAMP, key="good", salt=32, raw=None):
        doc = {"timestamp": stamp, "reference": "x", "rulesets": rulesets}
        body = raw if raw is not None else gzip.compress(json.dumps(doc).encode())
        rules = "%s/default.rulesets.%d.gz" % (self.dl, announced)
        with open(rules, "wb") as f:
            f.write(body)
        with open("%s/rulesets-signature.%d.sha256" % (self.dl, announced), "wb") as f:
            f.write(openssl("dgst", "-sha256", "-sigopt", "rsa_padding_mode:pss", "-sigopt",
                            "rsa_pss_saltlen:%d" % salt, "-sign", "%s/%s.pem" % (self.keys, key), rules))
        with open(self.dl + "/latest-rulesets-timestamp", "w") as f:
            f.write("%d\n" % announced)

    def tool(self, *args, pin=None):
        # The rule set's address does not exist; the proxy (nothing listens
        # there) makes sure that nobody is asked for it.
        nowhere = dict(os.environ, https_proxy="http://127.0.0.1:9", HTTPS_PROXY="http://127.0.0.1:9")
        return subprocess.run([sys.executable, TOOL] + (["--module-sha256", pin] if pin else []) + list(args),
                              env=nowhere, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False)

    def make(self, *more, pin=None):
        return self.tool("make", "--omni", self.omni, "--dl", self.dl, "--out", self.out, *more,
                         pin=self.pin if pin is None else pin)

    def refused(self, why, *args, pin=None):
        r = self.make(*(args or ("--cached",)), pin=pin)
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertRegex(r.stderr, why)
        self.assertFalse(os.path.exists(self.out), "refused, but wrote the file")
        return r


class Accepted(Base):
    def test_file_is_what_the_browser_writes(self):
        self.publish([rule("one"), rule("two", to="https://%s.onion" % LONG.upper())])
        r = self.make("--cached")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(r.stdout.startswith("%d 2 names" % STAMP), r.stdout)
        with open(self.out) as f:
            text = f.read()
        self.assertEqual(text, '{"lastCheck":0,"channels":[{"name":"SecureDropTorOnion2021",'
                         '"pathPrefix":"https://rules.invalid/2021/","jwk":{"kty":"RSA","e":"AQAB","n":"%s"},'
                         r'"scope":"^https?:\\/\\/[a-z0-9-]+(?:\\.[a-z0-9-]+)*\\.securedrop\\.tor\\.onion\\/",'
                         '"enabled":true,"mappings":[["one.securedrop.tor.onion","%s.onion"],'
                         '["two.securedrop.tor.onion","%s.onion"]],"currentTimestamp":%d}]}'
                         % (modulus(self.keys + "/good.pem"), LONG, LONG, STAMP))
        r = self.tool("check", self.out, "--omni", self.omni, pin=self.pin)
        self.assertEqual((r.returncode, r.stdout), (0, "%d 2\n" % STAMP), r.stderr)

    def test_rules_the_browser_ignores(self):
        # The expected result is that of the browser's own #makeMappings, run on these rules by hand.
        self.publish([
            rule("good"),
            rule("norule", rule=[]),
            rule("tworules", rule=rule("tworules")["rule"] * 2),
            rule("shortonion", to="http://abc.onion"),
            rule("path", to="http://%s.onion/x" % LONG),
            rule("newline", to="http://%s.onion\n" % LONG),
            rule("nototheronion", target=["x.securedrop.tor.example"], pattern="^http"),
            rule("elsewhere", target=["x.other.tor.onion", "y.securedrop.tor.onion"], pattern="^http"),
            rule("Upper", target=["Upper.securedrop.tor.onion"], pattern="^http"),
            rule("wrongfrom", pattern="^http://somethingelse"),
            rule("broken", pattern="^http[s"),
        ])
        r = self.make("--cached")
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(self.out) as f:
            names = [m[0] for m in json.load(f)["channels"][0]["mappings"]]
        self.assertEqual(names, ["good.securedrop.tor.onion", "y.securedrop.tor.onion"])
        self.assertEqual(len(re.findall("ignoring the rule", r.stderr)), 10, r.stderr)


class Refused(Base):
    def test_changed_rules(self):
        self.publish([rule("one")])
        path = "%s/default.rulesets.%d.gz" % (self.dl, STAMP)
        with open(path, "r+b") as f:
            f.seek(4)                   # the time stamp in the gzip header: still a valid archive
            f.write(b"\1")
        self.refused("signature of the onion alias rules is NOT valid")

    def test_other_key(self):
        self.publish([rule("one")], key="other")
        self.refused("NOT valid")

    def test_other_salt_length(self):
        self.publish([rule("one")], salt=20)
        self.refused("NOT valid")

    def test_signature_of_other_size(self):
        self.publish([rule("one")], key="short")
        self.refused("signature has 256 bytes, expected 512")

    def test_old_rules_under_a_new_name(self):
        self.publish([rule("one")], announced=STAMP + 5)
        self.refused("announced as %d say they are %d" % (STAMP + 5, STAMP))

    def test_signed_nonsense(self):
        for raw in (b"no archive", gzip.compress(b"no json"), gzip.compress(b"[]"),
                    gzip.compress(b'{"timestamp":%d}' % STAMP),
                    gzip.compress(json.dumps({"timestamp": STAMP, "rulesets": [{"name": "x"}]}).encode())):
            self.publish([], raw=raw)
            self.refused("signed but malformed")

    def test_no_usable_rule(self):
        self.publish([rule("one", to="http://abc.onion")])
        self.refused("no usable rule")

    def test_pattern_python_might_read_differently(self):
        self.publish([rule("one", pattern=r"^https?://\d")])
        self.refused("does not know how the browser reads the pattern")

    def test_timestamp_that_is_no_number(self):
        self.publish([rule("one")])
        with open(self.dl + "/latest-rulesets-timestamp", "w") as f:
            f.write("../../etc/passwd")
        self.refused("is not a number")

    def test_browser_without_the_module(self):
        with zipfile.ZipFile(self.omni, "w") as z:
            z.writestr("other", "")
        self.refused("cannot read moz-src/")

    def test_browser_with_a_changed_key_literal(self):
        good = CHANNEL % modulus(self.keys + "/good.pem")
        for old, new in (('e: "AQAB"', 'e: "Aw"'), ('kty: "RSA"', 'kty: "EC"'), ("enabled: true", "enabled: false"),
                         ("  mappings", "  added: 1,\n  mappings"), ("https://rules", "http://rules"),
                         ("const SECURE_DROP", "const SECURE_DROP2")):
            self.assertIn(old, good)
            self.module(good.replace(old, new))
            self.publish([rule("one")])
            self.refused("no longer has the form")
        self.module(CHANNEL % modulus(self.keys + "/short.pem"))
        self.refused("no longer has the form")

    def test_browser_with_a_changed_module(self):
        self.publish([rule("one")])
        self.refused("has changed", pin="0" * 64)

    def test_no_network(self):
        self.publish([rule("one")])
        self.refused("cannot download https://rules.invalid/2021//latest-rulesets-timestamp", "--dl", self.dl)

    def test_nothing_cached(self):
        self.refused("no rule set to use without network")


class Check(Base):
    def test_other_files(self):
        self.publish([rule("one")])
        self.assertEqual(self.make("--cached").returncode, 0)
        with open(self.out) as f:
            good = f.read()
        for old, new, why in (('"lastCheck":0', '"lastCheck":1', "not the file this browser would have"),
                              ('"enabled":true', '"enabled":false', "not the file this browser would have"),
                              ('"kty":', '"kty": ', "not the file this browser would have"),
                              ("SecureDropTor", "SomebodyElses", "not the file this browser would have"),
                              ("one.securedrop", "one.example", "a name outside"),
                              (LONG, LONG[1:], "a name outside"),
                              ('"mappings":[[', '"mappings":[], "x":[[', "no rules"),
                              ('{"lastCheck"', "", "JSONDecodeError")):
            self.assertIn(old, good)
            with open(self.out, "w") as f:
                f.write(good.replace(old, new))
            r = self.tool("check", self.out, "--omni", self.omni, pin=self.pin)
            self.assertEqual(r.returncode, 1, new)
            self.assertIn(why, r.stderr)


@unittest.skipUnless(os.path.exists(REAL_OMNI), "no browser tree in $QTB_BUILD")
class RealBrowser(Base):
    def setUp(self):
        super().setUp()
        self.omni, self.pin = REAL_OMNI, ""         # "": the hash in the tool

    def test_module_is_the_one_the_tool_was_written_for(self):
        self.refused("no rule set to use without network")      # got past the module

    def test_rules_signed_with_another_key(self):
        self.publish([rule("one")])
        self.refused("NOT valid")


if __name__ == "__main__":
    unittest.main()
