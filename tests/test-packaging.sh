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
    rm -rf unpack
done
# opkg extracts as root and restores the owner recorded in the archive. Without
# --owner=0 --group=0 --numeric-owner tar writes the builder, which in CI is uid 1001:
# the conf, the init script and the blobs then belong to a uid the router does not know,
# and on a multi-user x86 host to a real local user who can edit the conf that root's
# init script sources.
#
# Every package comes out of the one _ipk recipe, so the check runs over all three tar
# sites of all four packages: the outer .ipk and the control and data tars staged for it.
# The multiarch entry is the point of listing them by hand: it is the package most Keenetic
# users install, and it is the one this assertion missed while it read the per-arch
# archives only. Flags dropped for BUILD_DIR=all, and a zero-byte all .ipk, both left the
# gate green.
#
# The awk has no `exit`: an early exit SIGPIPEs its writer under set -o pipefail, which
# turns a real failure into rc 141 with no message once a listing passes the 64 KiB pipe
# buffer. Draining the input costs nothing at these sizes.
# The globs are the whole recipe output, so a new target is covered without editing this.
for f in out/*.ipk out/*/control.tar.gz out/*/data.tar.gz; do
    listing=$(tar -tvzf "$f")
    bad=$(printf '%s\n' "$listing" | awk '$2 != "0/0" {print $2}')
    test -z "$bad" || { echo "$f is owned by ${bad%%$'\n'*}, not 0/0" >&2; exit 1; }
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
# Exercise the SDK recipes on the same build directory used for both formats.
sed -En '/^define (nfqws2_install_hook|Package\/nfqws2-keenetic\/(install|preinst|postinst))$/,/^endef$/p' \
    "$repo/openwrt/nfqws2-keenetic/Makefile" > sdk-install.mk
cat >> sdk-install.mk <<'EOF'
SHELL := /bin/bash
INSTALL_DIR := install -d -m0755
CP := cp -fpR
PKG_BUILD_DIR := .
.PHONY: install preinst postinst
install:
	$(call Package/nfqws2-keenetic/install,out/sdk-data)
preinst postinst:
	@$(file >$(format).$@,$(Package/nfqws2-keenetic/$@)):
EOF
make -f sdk-install.mk install >>build.log 2>&1 || { cat build.log; exit 1; }
tar -C out/sdk-data -czf out/openwrt-data.tar.gz .
tmp_mode=$(tar -tvzf out/openwrt-data.tar.gz | awk '$NF == "./tmp/" {print $1}')
if [[ "$tmp_mode" != drwxrwxrwt ]]; then
    echo "OpenWrt package /tmp must have mode 1777, got: $tmp_mode" >&2
    exit 1
fi
make -f sdk-install.mk preinst postinst CONFIG_USE_APK=y format=apk
make -f sdk-install.mk preinst postinst CONFIG_USE_APK= format=ipk
cp out/all/control/preinst entware.preinst
cp out/all/control/postinst entware.postinst

export root="$work/router"
mkdir -p "$root"/{etc/init.d,etc/nfqws2,usr/bin,tmp}
cp etc/nfqws2/nfqws2.conf "$root/etc/nfqws2/"
ln -s /bin/true "$root/usr/bin/route"
echo 'arch x86_64' > "$root/etc/opkg.conf"
cat > "$root/etc/init.d/nfqws2-keenetic" <<'EOF'
#!/bin/sh
echo "${0##*/} $1 $(cat "$root/usr/bin/nfqws2")" >> "$root/calls"
case "$1" in
    enabled) exit "${enabled_rc:-0}" ;;
    start) exit "${start_rc:-0}" ;;
esac
EOF
chmod +x "$root/etc/init.d/nfqws2-keenetic"
ln -s nfqws2-keenetic "$root/etc/init.d/S51nfqws2"

run_hook() {
    sed -E "s#/opt/#/#g; s#\"/(etc|tmp|usr)(/|\")#\"$root/\1\2#g" "$1" > run.sh
    PATH="$root/usr/bin:$PATH" IPKG_INSTROOT= PKG_ROOT=/ sh run.sh
}

check_install() {
    local format=$1 expected=$2 rc=0
    local init="$root/etc/init.d/nfqws2-keenetic"
    echo old > "$root/usr/bin/nfqws2"
    : > "$root/calls"

    # On an IPK upgrade, OpenWrt calls stop in default_prerm and start after postinst.
    if [[ $format == ipk ]]; then "$init" stop; fi
    run_hook "$format.preinst"
    mkdir -p "$root/tmp/nfqws2_binary"
    touch "$root/tmp/nfqws2_binary/nfqws2-x86"
    echo new > "$root/tmp/nfqws2_binary/nfqws2-x86_64"
    run_hook "$format.postinst" || rc=$?
    if [[ $format == ipk ]]; then "$init" start; fi

    [[ $rc == "${start_rc:-0}" && $(cat "$root/usr/bin/nfqws2") == new ]]
    diff -u <(printf '%s' "$expected") "$root/calls"
}

PKG_UPGRADE=1 check_install ipk $'nfqws2-keenetic stop old\nnfqws2-keenetic start new\n'
PKG_UPGRADE=1 check_install entware $'S51nfqws2 stop old\nS51nfqws2 start new\n'
PKG_UPGRADE=0 enabled_rc=1 check_install apk $'nfqws2-keenetic stop old\nnfqws2-keenetic start new\n'
PKG_UPGRADE=1 enabled_rc=1 check_install apk $'nfqws2-keenetic stop old\nnfqws2-keenetic stop old\nnfqws2-keenetic enabled new\n'
PKG_UPGRADE=1 start_rc=7 check_install apk $'nfqws2-keenetic stop old\nnfqws2-keenetic stop old\nnfqws2-keenetic enabled new\nnfqws2-keenetic start new\n'

printf 'corrupt archive\n' > out/nfqws2/nfqws2-arm64.tar.gz
if make _prepare_bins >corrupt.log 2>&1; then
    echo 'Corrupt artifacts must fail' >&2
    exit 1
fi
echo 'PASS: package version, all architectures, executable modes, /tmp permissions, Lua, service lifecycle, missing/corrupt artifacts'
