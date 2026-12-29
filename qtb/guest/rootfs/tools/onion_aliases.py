#!/usr/bin/env python3
"""
onion_aliases.py - SecureDrop's onion alias rules for the profile seed.

  onion_aliases.py make  --omni OMNI --dl DIR --out FILE [--cached]
                         fetch the current rule set, verify its signature and
                         write FILE, the profile's onion-aliases.json
  onion_aliases.py check FILE --omni OMNI
                         is FILE what "make" writes for this browser?  Prints
                         "<rule set timestamp> <number of names>"

Tor Browser turns names like <paper>.securedrop.tor.onion into the long onion
name of that newspaper's SecureDrop.  The rules come from securedrop.org,
signed with a key that is part of the browser, and are kept in the profile as
onion-aliases.json.  The browser asks for them at start and then every 24
hours; the one request of a browser that starts behind the activation gate
always fails, so the image brings the rules along (DESIGN.md section 5).

This file is a port of the browser's own
moz-src/browser/components/onionservices/OnionAliasStore.sys.mjs, as far as it
turns a downloaded rule set into that JSON file.  The address of the rules,
the key and the scope of the names are read from the module in OMNI (the
Browser/omni.ja of the browser that goes into the image), never from here.
MODULE_SHA256 is the module this port was made from: if a browser release
changes it, somebody has to read the change before images are built again.

"make" does what the browser does at an update: it fetches
latest-rulesets-timestamp, rulesets-signature.<ts>.sha256 and
default.rulesets.<ts>.gz below the channel's pathPrefix over HTTPS, checks the
RSA-PSS signature (SHA-256, 32 bytes of salt) of the compressed rules and
applies the browser's conditions to every rule.  The three files are kept in
DIR with a SHA256SUMS; --cached uses the ones that lie there instead of the
network, and verifies them all the same.  Nothing is written unless
everything succeeded.

Needs the commands curl and openssl.  Exit status 0, or 1 with one line on
stderr.  Standard library only.
"""
import argparse
import base64
import gzip
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import zipfile

MODULE = "moz-src/browser/components/onionservices/OnionAliasStore.sys.mjs"
MODULE_SHA256 = "b4329b4d9b36283e434d23f0844cf14109a357326a1e4a8bb0ad41093f96901e"

# The one channel the browser has by itself, as the module spells it.  Every
# line of the literal is matched: an added, missing or reordered member means
# that the file the browser would write looks different, too.
CHANNEL = re.compile(
    r'^const SECURE_DROP = \{\n'
    r'  name: "(?P<name>[A-Za-z0-9]+)",\n'
    r'  pathPrefix: "(?P<prefix>https://[a-z0-9./-]+)",\n'
    r'  jwk: \{\n'
    r'    kty: "(?P<kty>RSA)",\n'
    r'    e: "(?P<e>AQAB)",\n'
    r'    n: "(?P<n>[A-Za-z0-9_-]{683})",\n'
    r'  \},\n'
    r'  scope: /(?P<scope>\^[^\n]+)/,\n'
    r'  enabled: true,\n'
    r'  mappings: \[\],\n'
    r'  currentTimestamp: 0,\n'
    r'\};\n', re.M)
KEY_BYTES = 512             # 683 base64url characters

# Bounds for what comes from the network.  The rule set of 2026 has 3 KB
# compressed and 12 KB as JSON.
MAX_DOWNLOAD = 1 << 20
MAX_RULES = 16 << 20

TIMESTAMP_FILE = "latest-rulesets-timestamp"
SIGNATURE_FILE = "rulesets-signature.%d.sha256"
RULES_FILE = "default.rulesets.%d.gz"

# The rules' "from" patterns are JavaScript regular expressions.  Those made of
# these characters alone mean the same to Python; anything else stops the
# build instead of being guessed at.
COMMON_REGEXP = re.compile(r"[A-Za-z0-9^$./:\[\]?-]+")


class Problem(Exception):
    """What is wrong, in one line."""


# ---- the browser's own module ------------------------------------------------------
def read_channel(omni, module_sha256):
    """The channel literal of the browser's module, as {name, prefix, jwk, scope}."""
    try:
        with zipfile.ZipFile(omni) as z:
            source = z.read(MODULE)
    except (OSError, zipfile.BadZipFile, KeyError) as e:
        raise Problem("cannot read %s in %s: %s" % (MODULE, omni, e)) from None
    found = CHANNEL.findall(source.decode("utf-8", "replace"))
    if len(found) != 1:
        raise Problem("%s: the SecureDrop channel no longer has the form this tool knows; compare the module with "
                      "%s and adapt CHANNEL" % (MODULE, os.path.basename(__file__)))
    m = CHANNEL.search(source.decode())
    digest = hashlib.sha256(source).hexdigest()
    if digest != module_sha256:
        raise Problem("%s has changed (sha256 %s, this tool is a port of %s): read what changed, adapt %s if it "
                      "matters, run tests/alias-live.sh and set MODULE_SHA256"
                      % (MODULE, digest, module_sha256, os.path.basename(__file__)))
    return {"name": m["name"], "pathPrefix": m["prefix"],
            "jwk": {"kty": m["kty"], "e": m["e"], "n": m["n"]}, "scope": m["scope"]}


# ---- signature ------------------------------------------------------------------------
def der(tag, body):
    """One DER element."""
    n = len(body)
    if n < 128:
        length = bytes([n])
    else:
        raw = n.to_bytes((n.bit_length() + 7) // 8, "big")
        length = bytes([0x80 | len(raw)]) + raw
    return bytes([tag]) + length + body


def public_key_pem(jwk):
    """The RSA key of a JWK as the SubjectPublicKeyInfo openssl reads."""
    def number(text):
        raw = base64.urlsafe_b64decode(text + "=" * (-len(text) % 4)).lstrip(b"\0")
        return raw, der(0x02, b"\0" + raw if raw[0] & 0x80 else raw)
    modulus, n = number(jwk["n"])
    _, e = number(jwk["e"])
    if len(modulus) != KEY_BYTES:
        raise Problem("the key in %s has %d bits, expected %d" % (MODULE, 8 * len(modulus), 8 * KEY_BYTES))
    rsa_encryption = der(0x30, bytes.fromhex("06092a864886f70d010101") + der(0x05, b""))
    spki = der(0x30, rsa_encryption + der(0x03, b"\0" + der(0x30, n + e)))
    text = base64.b64encode(spki).decode()
    lines = [text[i:i + 64] for i in range(0, len(text), 64)]
    return "\n".join(["-----BEGIN PUBLIC KEY-----"] + lines + ["-----END PUBLIC KEY-----", ""])


def verify(jwk, signature, data):
    """RSA-PSS with SHA-256 and 32 bytes of salt, as Channel.SIGN_ALGORITHM; raises Problem if it does not hold."""
    if len(signature) != KEY_BYTES:
        raise Problem("the rules' signature has %d bytes, expected %d" % (len(signature), KEY_BYTES))
    with tempfile.TemporaryDirectory(prefix="onion-aliases-") as d:
        for name, content in (("key.pem", public_key_pem(jwk).encode()), ("signature", signature), ("data", data)):
            with open(os.path.join(d, name), "wb") as f:
                f.write(content)
        try:
            r = subprocess.run(["openssl", "dgst", "-sha256", "-sigopt", "rsa_padding_mode:pss",
                                "-sigopt", "rsa_pss_saltlen:32", "-sigopt", "rsa_mgf1_md:sha256",
                                "-verify", "key.pem", "-signature", "signature", "data"],
                               cwd=d, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               text=True, check=False)
        except FileNotFoundError:
            raise Problem("the openssl command is not installed") from None
    if r.returncode != 0 or r.stdout.strip() != "Verified OK":
        raise Problem("the signature of the onion alias rules is NOT valid (openssl: %s)"
                      % " ".join(r.stdout.split())[:200])


# ---- network ----------------------------------------------------------------------------
def download(url):
    """
    The body of an HTTPS resource.  curl verifies the certificate and uses
    HTTPS_PROXY if it is set; like fetch() it follows redirects, but only to
    HTTPS.  It goes by its own name on purpose: securedrop.org serves curl and
    turns Python's HTTP client away (403, "error code: 1010"), and pretending
    to be something else is not this tool's business.
    """
    try:
        r = subprocess.run(["curl", "--silent", "--show-error", "--fail", "--location", "--proto", "=https",
                            "--proto-redir", "=https", "--tlsv1.2", "--max-time", "60", "--retry", "2",
                            "--max-filesize", str(MAX_DOWNLOAD), "--", url],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    except FileNotFoundError:
        raise Problem("the curl command is not installed") from None
    if r.returncode != 0:
        raise Problem("cannot download %s: %s" % (url, " ".join(r.stderr.decode("utf-8", "replace").split())[-300:]
                                                  or "curl exit status %d" % r.returncode))
    if len(r.stdout) > MAX_DOWNLOAD:
        raise Problem("%s is larger than %d bytes" % (url, MAX_DOWNLOAD))
    return r.stdout


def parse_timestamp(raw):
    m = re.fullmatch(rb"([1-9][0-9]{0,11})\s*", raw)
    if not m:
        raise Problem("%s is not a number: %r" % (TIMESTAMP_FILE, raw[:40]))
    return int(m[1])


def replace_file(path, data):
    """Write a file under a temporary name and rename it, so that nobody reads half of it."""
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(path) + ".", dir=os.path.dirname(os.path.abspath(path)))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def get_rules(channel, dl, cached):
    """The verified, still compressed rules and the timestamp they were announced with."""
    def get(name):
        if not cached:
            # the browser joins the two with a slash although the prefix ends in one
            return download(channel["pathPrefix"] + "/" + name)
        try:
            with open(os.path.join(dl, name), "rb") as f:
                return f.read(MAX_DOWNLOAD)
        except OSError as e:
            raise Problem("no rule set to use without network: %s" % e) from None

    files = {TIMESTAMP_FILE: get(TIMESTAMP_FILE)}
    timestamp = parse_timestamp(files[TIMESTAMP_FILE])
    signature, rules = SIGNATURE_FILE % timestamp, RULES_FILE % timestamp
    files[signature] = get(signature)
    files[rules] = get(rules)
    verify(channel["jwk"], files[signature], files[rules])
    if not cached:
        os.makedirs(dl, exist_ok=True)
        for name, body in files.items():
            replace_file(os.path.join(dl, name), body)
        # older rule sets stay: they say what earlier images were made of
        sums = ""
        for name in sorted(os.listdir(dl)):
            if name == TIMESTAMP_FILE or re.fullmatch(r"(rulesets-signature|default\.rulesets)\.\d+\.\w+", name):
                with open(os.path.join(dl, name), "rb") as f:
                    sums += "%s  %s\n" % (hashlib.sha256(f.read()).hexdigest(), name)
        replace_file(os.path.join(dl, "SHA256SUMS"), sums.encode())
    return files[rules], timestamp


# ---- from the rules to the profile's file ----------------------------------------------------
def make_mappings(rules, scope):
    """
    Channel.#makeMappings: the [alias, onion host] pairs of a rule set.  What
    the browser ignores with a warning is ignored with a warning here; what
    would make it give up (a missing member) raises.
    """
    mappings = []

    def ignored(rule, why):
        print("onion_aliases.py: ignoring the rule %r: %s" % (rule.get("name"), why), file=sys.stderr)

    for rule in rules["rulesets"]:
        if len(rule["rule"]) != 1:
            ignored(rule, "%d rules instead of one" % len(rule["rule"]))
            continue
        to = rule["rule"][0]["to"]
        if not re.fullmatch(r"https?://[a-zA-Z0-9.]{56}\.onion", to):
            ignored(rule, "malformed target address %r" % to)
            continue
        # URL.parse(to).hostname: a host name is always lower case
        host = to.split("//", 1)[1].lower()
        pattern = rule["rule"][0]["from"]
        if not COMMON_REGEXP.fullmatch(pattern):
            raise Problem("rule %r: this tool does not know how the browser reads the pattern %r"
                          % (rule.get("name"), pattern))
        try:
            pattern = re.compile(pattern)
        except re.error as e:
            ignored(rule, "malformed pattern: %s" % e)
            continue
        for target in rule["target"]:
            url = "http://%s/" % target
            if target.endswith(".tor.onion") and re.search(scope, url) and pattern.search(url):
                mappings.append([target, host])
            else:
                ignored(rule, "the name %r is not one it may define" % target)
    return mappings


def profile_json(channel, mappings, timestamp):
    """
    The content of onion-aliases.json: JSON.stringify() of what #saveSettings
    puts together, in the order in which the browser creates the members.

    lastCheck is the one member that differs from a browser that has just
    updated: there it is the time of the update.  Here it is 0, the value the
    browser itself starts from.  It makes the rules look older than a day, so
    that a cold start asks for newer ones at once, as a new profile does, and
    it keeps the time of the build out of every session.
    """
    doc = {"lastCheck": 0,
           "channels": [{"name": channel["name"], "pathPrefix": channel["pathPrefix"], "jwk": channel["jwk"],
                         "scope": channel["scope"], "enabled": True, "mappings": mappings,
                         "currentTimestamp": timestamp}]}
    return json.dumps(doc, separators=(",", ":"), ensure_ascii=False).encode()


def cmd_make(a):
    channel = read_channel(a.omni, a.module_sha256)
    compressed, announced = get_rules(channel, a.dl, a.cached)
    try:
        with gzip.GzipFile(fileobj=io.BytesIO(compressed)) as f:
            raw = f.read(MAX_RULES + 1)
        if len(raw) > MAX_RULES:
            raise Problem("the rules are larger than %d bytes" % MAX_RULES)
        rules = json.loads(raw)
        timestamp = rules["timestamp"]
        # The announcement is not signed, the time inside the rules is: an old
        # rule set under a new name must not pass for the current one.
        if type(timestamp) is not int or timestamp != announced:
            raise Problem("the rules announced as %d say they are %r" % (announced, timestamp))
        mappings = make_mappings(rules, channel["scope"])
    except (OSError, EOFError, ValueError, KeyError, TypeError, AttributeError) as e:
        raise Problem("the rules are signed but malformed: %s: %s" % (type(e).__name__, e)) from None
    if not mappings:
        raise Problem("the rule set %d has no usable rule" % timestamp)
    replace_file(a.out, profile_json(channel, mappings, timestamp))
    print("%d %d names, rules sha256 %s%s" % (timestamp, len(mappings), hashlib.sha256(compressed).hexdigest(),
                                              ", from %s" % a.dl if a.cached else ""))


def cmd_check(a):
    channel = read_channel(a.omni, a.module_sha256)
    try:
        with open(a.file, "rb") as f:
            raw = f.read(MAX_RULES)
        entry = json.loads(raw)["channels"][0]
        mappings, timestamp = entry["mappings"], entry["currentTimestamp"]
        good = (type(timestamp) is int and timestamp > 0 and len(mappings) > 0
                and all(re.search(channel["scope"], "http://%s/" % alias)
                        and re.fullmatch(r"[a-z0-9.]{56}\.onion", host) for alias, host in mappings))
    except (OSError, ValueError, KeyError, TypeError, IndexError) as e:
        raise Problem("%s: %s: %s" % (a.file, type(e).__name__, e)) from None
    if not good:
        raise Problem("%s: no rules, or a name outside %s" % (a.file, channel["scope"]))
    if raw != profile_json(channel, mappings, timestamp):
        raise Problem("%s is not the file this browser would have (channel, key, lastCheck or form differ)" % a.file)
    print("%d %d" % (timestamp, len(mappings)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--module-sha256", default=MODULE_SHA256, help=argparse.SUPPRESS)   # the tests bring their own
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("make")
    p.add_argument("--omni", required=True, help="Browser/omni.ja of the browser")
    p.add_argument("--dl", required=True, help="directory the downloads are kept in")
    p.add_argument("--out", required=True)
    p.add_argument("--cached", action="store_true", help="use the rule set in --dl, not the network")
    p.set_defaults(run=cmd_make)
    p = sub.add_parser("check")
    p.add_argument("file")
    p.add_argument("--omni", required=True)
    p.set_defaults(run=cmd_check)
    a = ap.parse_args()
    try:
        a.run(a)
    except Problem as e:
        sys.exit("onion_aliases.py: %s" % e)
    return 0


if __name__ == "__main__":
    sys.exit(main())
