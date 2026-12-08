#!/bin/bash
# Run on Linux: bash tests/test-packaging.sh
set -euo pipefail
umask 022
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$repo/Makefile" "$repo/packages.mk" "$repo/repository.mk" "$repo/VERSION" "$work/"
cp -R "$repo/common" "$repo/etc" "$work/"
cd "$work"
mkdir -p out/nfqws2
if make _prepare_bins >missing.log 2>&1; then
    echo 'Missing artifacts must fail' >&2
    exit 1
fi
grep -q 'Missing patched binaries' missing.log
for arch in arm64 arm mips64 mipselsf mipssf x86 x86_64; do
    case "$arch" in
        mipselsf) bin=mipsel ;;
        mipssf) bin=mips ;;
        *) bin=$arch ;;
    esac
    mkdir -p "fixture/$arch/binaries/linux-$bin"
    printf 'patched-%s\n' "$arch" > "fixture/$arch/binaries/linux-$bin/nfqws2"
    chmod +x "fixture/$arch/binaries/linux-$bin/nfqws2"
    if [[ "$arch" == arm64 ]]; then
        mkdir -p "fixture/$arch/lua"
        printf 'lua-from-pinned-source\n' | gzip > "fixture/$arch/lua/zapret-lib.lua.gz"
    fi
    tar -C "fixture/$arch" -czf "out/nfqws2/nfqws2-$arch.tar.gz" .
done
make entware openwrt >build.log 2>&1 || { cat build.log; exit 1; }
version=$(cat VERSION)
for entry in 'mipsel:mipsel-3.4:mipselsf' 'mips:mips-3.4:mipssf' 'aarch64:aarch64-3.10:arm64'; do
    IFS=: read -r dir package arch <<< "$entry"
    mkdir unpack
    tar -xzf "out/nfqws2-keenetic_${version}_${package}.ipk" -C unpack
    tar -xzf unpack/control.tar.gz -C unpack
    grep -qx "Version: $version" unpack/control
    tar -xzf unpack/data.tar.gz -C unpack
    cmp "fixture/$arch/binaries/linux-${dir/aarch64/arm64}/nfqws2" unpack/opt/usr/bin/nfqws2
    test -x unpack/opt/usr/bin/nfqws2
    cmp fixture/arm64/lua/zapret-lib.lua.gz unpack/opt/etc/nfqws2/lua/zapret-lib.lua.gz
    # opkg extracts as root and restores the owner recorded in the archive.
    # Without --owner=0 --group=0 --numeric-owner tar writes the builder, which in
    # CI is uid 1001: the conf, the init script and the blobs then belong to a uid
    # the router does not know, and on a multi-user x86 host to a real local user
    # who can edit the conf that root's init script sources.
    listing=$(tar -tvzf unpack/data.tar.gz)
    bad=$(printf '%s\n' "$listing" | awk '$2 != "0/0" {print $2; exit}')
    test -z "$bad" || { echo "data.tar.gz is owned by $bad, not 0/0" >&2; exit 1; }
    rm -rf unpack
done
for dir in out/all/data/opt out/openwrt/data; do
    test "$(find "$dir/tmp/nfqws2_binary" -type f | wc -l)" -eq 7
    for entry in 'mipsel:mipselsf' 'mips:mipssf' 'mips64:mips64' 'aarch64:arm64' 'armv7:arm' 'x86:x86' 'x86_64:x86_64'; do
        IFS=: read -r bin arch <<< "$entry"
        printf 'patched-%s\n' "$arch" | cmp - "$dir/tmp/nfqws2_binary/nfqws2-$bin"
        test -x "$dir/tmp/nfqws2_binary/nfqws2-$bin"
    done
    cmp fixture/arm64/lua/zapret-lib.lua.gz "$dir/etc/nfqws2/lua/zapret-lib.lua.gz"
    for blob in "$repo/etc/nfqws2/blobs/"*.bin; do
        cmp "$blob" "$dir/etc/nfqws2/blobs/${blob##*/}"
    done
done
# Exercise the actual SDK install recipe without downloading the SDK.
sed -n '/^define Package\/nfqws2-keenetic\/install$/,/^endef$/p' \
    "$repo/openwrt/nfqws2-keenetic/Makefile" > sdk-install.mk
cat >> sdk-install.mk <<'EOF'
SHELL := /bin/bash
INSTALL_DIR := install -d -m0755
CP := cp -fpR
PKG_BUILD_DIR := .
.PHONY: install
install:
	$(call Package/nfqws2-keenetic/install,out/sdk-data)
EOF
make -f sdk-install.mk install >>build.log 2>&1 || { cat build.log; exit 1; }
tar -C out/sdk-data -czf out/openwrt-data.tar.gz .
tmp_mode=$(tar -tvzf out/openwrt-data.tar.gz | awk '$NF == "./tmp/" {print $1}')
if [[ "$tmp_mode" != drwxrwxrwt ]]; then
    echo "OpenWrt package /tmp must have mode 1777, got: $tmp_mode" >&2
    exit 1
fi
printf 'corrupt archive\n' > out/nfqws2/nfqws2-arm64.tar.gz
if make _prepare_bins >corrupt.log 2>&1; then
    echo 'Corrupt artifacts must fail' >&2
    exit 1
fi
echo 'PASS: package version, all architectures, executable modes, /tmp permissions, Lua, missing/corrupt artifacts'
