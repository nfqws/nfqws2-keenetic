#!/bin/sh
# The wrappers this package's postinst runs under order the service calls differently,
# and one of them must not touch a service at all. Everything runs in a temporary
# root: no installed daemon, no root, no network.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/etc/nfqws2"

# Each target ships exactly one of the two init scripts, and stop_func/start_func
# choose by which path exists, so a run has to install the one its layout ships.
make_init() {
  printf '#!/bin/sh\necho %s:$1 >> "%s"\n' "$2" "$work/calls" > "$1"
  chmod +x "$1"
}

# The OpenWrt build only rewrites /opt/ -> /, so the sandboxed Entware script plus the
# layout variable is the same script both targets run.
sed -e "s#^CONFFILE=.*#CONFFILE=\"$work/etc/nfqws2/nfqws2.conf\"#" \
    -e "s#^INIT_SCRIPT=.*#INIT_SCRIPT=\"$work/entware-init\"#" \
    -e "s#^INIT_SCRIPT_OWRT=.*#INIT_SCRIPT_OWRT=\"$work/openwrt-init\"#" \
    -e "s#^BINFILE=.*#BINFILE=\"$work/nfqws2\"#" \
    -e "s#^APK_DB=.*#APK_DB=\"$work/apk-db\"#" \
    -e 's#"/opt/tmp/nfqws2_install_type"#'"$work"'/marker#g' \
    "$repo/common/ipk/postinst" > "$work/postinst.sh"

run() {
  # $1 = PKG_LAYOUT. Prints the actions the init scripts were asked to perform.
  layout=$1
  : > "$work/calls"
  rm -f "$work/entware-init" "$work/openwrt-init"
  make_init "$work/$layout-init" "$layout"
  # postinst removes the marker, so every run starts from a plain upgrade.
  echo upgrade > "$work/marker"
  sed "s#^PKG_LAYOUT=.*#PKG_LAYOUT=$layout#" "$work/postinst.sh" > "$work/run.sh"
  IPKG_INSTROOT="${INSTROOT:-}" sh "$work/run.sh" install >/dev/null
  cat "$work/calls"
}

# Entware opkg runs postinst by itself: nothing else starts the daemon.
test "$(run entware)" = "entware:stop
entware:start"

# OpenWrt IPK: the generated postinst calls functions.sh default_postinst, which
# sources this file and only then enables and starts the service, with the binary
# already installed. default_prerm stopped the old daemon, so a start here is a second
# start for nothing.
test "$(run openwrt)" = "openwrt:stop"

# OpenWrt APK: post-install runs default_postinst first and inlines this file after
# it, so that start happens on the binary the previous version left (on a fresh
# install, there is none). The start that takes effect is the one after the binary.
touch "$work/apk-db"
test "$(run openwrt)" = "openwrt:stop
openwrt:start"

# Offline installation: IPKG_INSTROOT is the target root in both packaging systems
# (opkg --offline-root / --add-dest, apk --root). The running system must not be
# stopped, started, or enabled, and that must not depend on which format is installed
# on it.
for layout in entware openwrt; do
  test -z "$(INSTROOT="$work/image" run "$layout")"
done

echo "OK: postinst service calls per package format"
