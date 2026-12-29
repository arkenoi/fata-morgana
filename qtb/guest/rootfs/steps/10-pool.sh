#!/bin/bash
# Step 10: the package pool.
#
# A Debian root made with debootstrap (which verifies the Release signature
# with the keyring named in QTB_KEYRING) and filled by apt running inside it
# (which verifies with the keyring package debootstrap installed).  Nothing is
# ever installed unverified: no --no-check-gpg, no [trusted=yes].
#
# The pool is a quarry, not the image: it holds complete packages, including
# maintainer-script results such as the compiled GSettings schemas, and the
# later steps copy single files out of it.
#
# Re-running adds packages that were added to config/pool-packages.txt or to
# $QTB_BUILD/stage/20-agents.pkgs since the last run and rewrites the manifest.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR source=../lib/common.sh
. "$(dirname "$0")/../lib/common.sh"
need_root
need_tools debootstrap unshare sha256sum

APT_OPTS=(-o Acquire::Retries=3 -o APT::Install-Recommends=false
          -o Dpkg::Use-Pty=0 -o APT::Sandbox::User=root)
POOL_CA=
if [ -n "${HTTPS_PROXY:-${https_proxy:-}}" ]; then
    # Behind a TLS-terminating proxy apt needs the proxy's CA.  SSL_CERT_FILE
    # is where such environments publish it.  The file is put on the tmpfs
    # that in_pool mounts on /tmp, so it never becomes part of the pool.
    APT_OPTS+=(-o "Acquire::https::Proxy=${HTTPS_PROXY:-$https_proxy}")
    POOL_CA=${SSL_CERT_FILE:-}
fi

apt_in_pool() {
    if [ -n "$POOL_CA" ]; then
        in_pool -b "$POOL_CA:/tmp/qtb-build-ca.crt" -- \
            apt-get "${APT_OPTS[@]}" -o Acquire::https::CAInfo=/tmp/qtb-build-ca.crt "$@"
    else
        in_pool -- apt-get "${APT_OPTS[@]}" "$@"
    fi
}

mkdir -p "$RB"
if [ ! -e "$POOL/.debootstrap-done" ]; then
    [ -r "$QTB_KEYRING" ] || die "keyring $QTB_KEYRING missing (package debian-archive-keyring)"
    log "debootstrap $QTB_SUITE into $POOL"
    rm -rf --one-file-system "$POOL"
    nice -n 5 debootstrap --variant=minbase --arch=amd64 --keyring="$QTB_KEYRING" \
        "$QTB_SUITE" "$POOL" "$QTB_MIRROR"
    touch "$POOL/.debootstrap-done"
fi

cat > "$POOL/etc/apt/sources.list" <<SRC
deb $QTB_MIRROR $QTB_SUITE main
deb $QTB_MIRROR $QTB_SUITE-updates main
deb $QTB_SECURITY_MIRROR $QTB_SUITE-security main
SRC

# Packages: ours, plus what the agents' binaries need (written by
# guest/agents/build.sh; absent until that component has been built).
mapfile -t PKGS < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' \
    "$ROOTFS_SRC/config/pool-packages.txt")
AGENT_PKGS=$STAGE/20-agents.pkgs
if [ -r "$AGENT_PKGS" ]; then
    mapfile -t EXTRA < <(sed -e 's/#.*//' "$AGENT_PKGS" | tr -s '[:space:]' '\n' | sed '/^$/d')
    log "adding ${#EXTRA[@]} package(s) from $AGENT_PKGS"
    PKGS+=("${EXTRA[@]}")
else
    warn "$AGENT_PKGS not found: pool built without the agents' package list"
fi

log "apt: update, upgrade, install ${#PKGS[@]} named packages"
apt_in_pool update
apt_in_pool -y dist-upgrade
apt_in_pool -y install "${PKGS[@]}"

# Mount points used when the pool itself is entered for tracing.
mkdir -p "$POOL$TB_PREFIX" "$POOL/etc/qtb" "$POOL/home/user" "$POOL/run/qtb"

# Manifest: one line per installed package with the SHA-256 of the .deb it
# was unpacked from.  The hash is taken from the file in apt's archive
# directory and compared with the signed package index.
log "writing the pool manifest"
MAN=$RB/pool-manifest.txt
# shellcheck disable=SC2016  # dpkg-query format, not shell
in_pool -- dpkg-query -W -f '${binary:Package} ${Version} ${Architecture}\n' | sort > "$RB/pool-installed.txt"
: > "$MAN.tmp"
missing=0
while read -r pkg ver arch; do
    name=${pkg%%:*}
    # apt stores epochs URL-encoded in archive file names
    fver=${ver//:/%3a}
    deb=$POOL/var/cache/apt/archives/${name}_${fver}_${arch}.deb
    if [ ! -f "$deb" ]; then
        warn "no .deb kept for $pkg $ver"
        missing=$((missing + 1))
        continue
    fi
    sum=$(sha256sum "$deb" | cut -d' ' -f1)
    printf '%s %s %s %s\n' "$name" "$ver" "$arch" "$sum" >> "$MAN.tmp"
done < "$RB/pool-installed.txt"
[ "$missing" = 0 ] || die "$missing installed package(s) without a .deb: manifest would be incomplete"

# Cross-check against the index apt verified.
# shellcheck disable=SC2016  # expanded by the shell inside the pool
in_pool -b "$RB:/mnt/rb" -- /bin/sh -c '
    while read -r name ver arch sum; do
        want=$(apt-cache show "$name:$arch=$ver" 2>/dev/null | sed -n "s/^SHA256: //p" | head -n1)
        if [ "$want" != "$sum" ]; then
            echo "MISMATCH $name $ver: index=$want file=$sum"
        fi
    done < /mnt/rb/pool-manifest.txt.tmp' > "$RB/pool-manifest.check"
if [ -s "$RB/pool-manifest.check" ]; then
    cat "$RB/pool-manifest.check" >&2
    die "package hashes differ from the signed index"
fi
{
    echo "# Debian $QTB_SUITE packages in the pool: name version architecture sha256(.deb)"
    echo "# every hash was compared with the SHA256 field of the signed package index"
    cat "$MAN.tmp"
} > "$MAN"
rm -f "$MAN.tmp" "$RB/pool-manifest.check"
log "pool ready: $(grep -vc '^#' "$MAN") packages, manifest $MAN"
