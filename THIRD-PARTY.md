# Third-party components

The MIT licence in `LICENSE` covers the files written for this project. These
files change or follow code of others and have the licence of that code; the
texts are in `LICENSES/`:

| Path | What | Licence |
|---|---|---|
| `qtb/guest/agents/patches/gui-agent-client-strings.patch` | patch for [qubes-gui-agent-linux](https://github.com/QubesOS/qubes-gui-agent-linux) | GPL-2.0-or-later |
| `qtb/guest/agents/patches/qrexec-agent-nopam-setuid.patch`, `qtb/test/xen-harness/patches/qrexec-agent-nopam-setuid.patch` | patches for [qubes-core-qrexec](https://github.com/QubesOS/qubes-core-qrexec) | GPL-2.0-or-later |
| `qtb/guest/agents/src/qtb-set-monitor-layout.c` | does what `qubes-set-monitor-layout` of qubes-gui-agent-linux does, in C | GPL-2.0-or-later |
| `qtb/kernel/patches/` | patch for Linux | GPL-2.0-only |
| `qtb/test/xen-harness/patches/qemu-*.patch` | patches for [QEMU](https://gitlab.com/qemu-project/qemu) | LGPL-2.1-or-later |
| `qtb/guest/rootfs/tools/onion_aliases.py` | port of `OnionAliasStore.sys.mjs` of [Tor Browser](https://gitlab.torproject.org/tpo/applications/tor-browser) | MPL-2.0 |

What `qtb/build.sh` makes contains much more: Linux, the Qubes agents, files of
some 200 Debian packages, and Tor Browser. Each keeps its own licence. Whoever
passes the image on has to pass on those licences, and for the parts under the
GPL and LGPL the source as well. The packages are listed in
`qtb/guest/rootfs/manifests/image-packages-default.txt`.

This is not a product of the Tor Project or the Qubes OS Project, and neither
endorses it.
