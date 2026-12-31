#!/bin/bash
# What gvpool adds to a new Tor Browser. Used by build.sh, and in the template
# by fata-morgana-browser: both make the same image.
#
#   assemble.sh LAYER TREE
#
# TREE    has Tor Browser and its profile as qtb's build leaves them, in
#         opt/tor-browser and home/user. It is only read.
# LAYER   has what is the same for every version: gvp/bin, gvp/lib, gvp/xkb and
#         the add-on gvp/redirector.xpi. The templates of the directories that
#         the browser writes to are added, and the browser's policy file.
#
# LAYER over TREE is then the root of a session. Prints the browser's version.
set -euo pipefail
l=${1:?} m=${2:?} id=qubes-url-redirector@arkenoi
die() { echo "assemble.sh: $*" >&2; exit 1; }

rm -rf "$l/gvp/private"
mkdir -p "$l/gvp/private" "$l/opt/tor-browser/Browser/distribution"
cp -a "$m/home/user" "$l/gvp/private/home"
cp -a "$m/opt/tor-browser/Browser/TorBrowser/Data" "$l/gvp/private/data"
version=$(sed -n 's/^.*"version" *: *"\([0-9][0-9a-z.]*\)".*$/\1/p' "$m/opt/tor-browser/Browser/tbb_version.json")
[ -n "$version" ] || die "$m: the browser does not tell its version"

# The home page searches through the search engine's .onion site, which
# its button Onionize changes; and no compiler for scripts in the process
# that has the browser's own rights.
f=$l/gvp/private/data/Browser/profile.default/prefs.js
[ -s "$f" ] || die "$m: the browser has no profile at the place for its settings"
printf 'user_pref("%s", true);\n' torbrowser.homepage.search.onionize javascript.options.main_process_disable_jit >> "$f"
# gvp-inner sets, at the beginning of this file, when a browser asks for a
# newer list of the short onion names: names_due in backend/inner/src/main.rs
names=$l/gvp/private/data/Browser/profile.default/onion-aliases.json
if [ ! -e "$names" ]; then
    echo "assemble.sh: there is no list of short onion names: NAME.securedrop.tor.onion will not work" >&2
elif ! head -c 40 "$names" | grep -Eq '^\{"lastCheck":[0-9]+[,}]'; then
    die "$m: its list of short onion names does not begin with the time of the last look, as gvp-inner needs it"
fi

# The add-on for links to other qubes, and the program it calls. The browser's
# policy file installs it in each session: only so may it work in private
# windows, and all of Tor Browser's are. It is not signed by Mozilla, so
# signatures are not required; in return add-ons come from Mozilla's site only,
# and what is there is signed.
hosts=$l/gvp/private/data/Browser/.mozilla/native-messaging-hosts
mkdir -p "$hosts"
printf '{"name": "qvm_open_in_vm", "description": "Links to other qubes", "type": "stdio", "path": "/gvp/bin/gvp-open-link", "allowed_extensions": ["%s"]}\n' \
    "$id" > "$hosts/qvm_open_in_vm.json"
python3 -I - "$id" "$m/opt/tor-browser/Browser/distribution/policies.json" > "$l/opt/tor-browser/Browser/distribution/policies.json" <<'P'
import json, sys
file = json.load(open(sys.argv[2]))
file["policies"]["ExtensionSettings"] = {
    "*": {"install_sources": ["https://addons.mozilla.org/*"]},
    sys.argv[1]: {"installation_mode": "normal_installed", "install_url": "file:///gvp/redirector.xpi", "private_browsing": True, "updates_disabled": True},
}
print(json.dumps(file, indent=2))
P
printf 'user_pref("xpinstall.signatures.required", false);\n' >> "$f"
chown -R 0:0 "$l/gvp/private"
chmod -R u=rwX,go=rX "$l/gvp/private"
echo "$version"
