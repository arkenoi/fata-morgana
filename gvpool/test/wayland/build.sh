#!/bin/bash
# build.sh OUT: makes what run.sh needs, in the directory OUT:
#   gvp-proxy    the proxy's own code (../../proxy) on stubs.ml, a process
#   qubes-guid   Qubes' GUI daemon from its source, with Qubes' libvchan-socket
#                in place of Xen; GUID_REF: another version
#   grants.so    see grants.c
# As root it also makes what guid looks for in the system, if it is not there.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?usage: build.sh OUT}
: "${GUID_REF:=v4.3.24}" "${COMMON_REF:=v4.3.1}"
mkdir -p "$OUT/src"
OUT=$(cd "$OUT" && pwd)
get() {
    [ ! -d "$OUT/src/${1##*/}" ] || return 0
    git init -q "$OUT/src/${1##*/}"
    git -C "$OUT/src/${1##*/}" fetch -q --depth 1 "https://github.com/$1" "$2"
    git -C "$OUT/src/${1##*/}" -c advice.detachedHead=false checkout -q FETCH_HEAD
}
cp "$HERE"/{stubs,main}.ml "$HERE"/../../proxy/{wire,unikernel}.ml "$OUT/src/"
CSTRUCT=(-package cstruct)
if ! ocamlfind query cstruct > /dev/null 2>&1; then     # Fedora has none
    get mirage/ocaml-cstruct v6.2.0
    cp "$OUT"/src/ocaml-cstruct/lib/{cstruct.ml,cstruct.mli,cstruct_stubs.c} "$OUT/src/"
    CSTRUCT=(cstruct_stubs.c cstruct.mli cstruct.ml)
fi
(
    cd "$OUT/src"
    sed -i '1i open Stubs' unikernel.ml
    ocamlfind ocamlopt -thread -package lwt.unix,logs,logs.fmt,fmt "${CSTRUCT[@]}" -linkpkg stubs.ml wire.ml unikernel.ml main.ml -o "$OUT/gvp-proxy"
)
gcc -Wall -shared -fPIC -O2 -o "$OUT/grants.so" "$HERE/grants.c" -ldl
get QubesOS/qubes-core-vchan-socket main
get QubesOS/qubes-linux-utils main
get QubesOS/qubes-gui-common "$COMMON_REF"
get QubesOS/qubes-gui-daemon "$GUID_REF"
cd "$OUT/src"
# nothing is installed in the system: one directory with headers and libraries
I=$OUT/src/prefix
mkdir -p "$I/qubes"
make -s -C qubes-core-vchan-socket/vchan LIBDIR="$I" libvchan-socket.so vchan-socket.pc CFLAGS='-g -Wall -fPIC -O2'
make -s -C qubes-linux-utils/qrexec-lib libqubes-pure.so.0
cp qubes-core-vchan-socket/vchan/{libvchan-socket.so,libvchan.h,vchan-socket.pc} qubes-linux-utils/qrexec-lib/libqubes-pure.so.0 qubes-gui-common/include/*.h "$I/"
ln -sf libqubes-pure.so.0 "$I/libqubes-pure.so"
cp qubes-linux-utils/qrexec-lib/pure.h "$I/qubes/"
CPATH=$I LIBRARY_PATH=$I PKG_CONFIG_PATH=$I make -s -C qubes-gui-daemon/gui-daemon BACKEND_VMM=socket CFLAGS='-Wno-error' qubes-guid
cp qubes-gui-daemon/gui-daemon/qubes-guid "$I"/lib*.so* "$OUT/"
[ -e /dev/xen/gntdev ] || { mkdir -p /dev/xen && touch /dev/xen/gntdev; }
# dom0's answer to Ctrl+Shift+V
[ -e /usr/bin/qrexec-client-vm ] || { printf '#!/bin/sh\ncat > /dev/null\necho result=allow\n' > /usr/bin/qrexec-client-vm && chmod 755 /usr/bin/qrexec-client-vm; }
mkdir -p /run/qubes /var/log/qubes && chmod 1777 /run/qubes /var/log/qubes
ls -l "$OUT"
