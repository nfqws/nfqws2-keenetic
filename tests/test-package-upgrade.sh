#!/bin/sh
# Package scripts run against a temporary root; no installed service is touched.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TEST_ROOT="$work/root"
mkdir -p "$TEST_ROOT/etc/init.d" "$TEST_ROOT/etc/nfqws2" "$TEST_ROOT/tmp"

# Apply the same OpenWrt path conversion as packages.mk, then sandbox all paths.
# Replace /tmp first so it cannot rewrite the temporary prefix added for /etc.
sed 's#/opt/#/#g' "$repo/common/ipk/preinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" \
      -e 's/^CURRENT_VERSION=0 /CURRENT_VERSION=1 /' > "$work/preinst"

cat > "$TEST_ROOT/etc/init.d/nfqws2-keenetic" <<'EOF'
#!/bin/sh
set -eu
test "$1" = stop
# Stop must read the old config before migration moves it away.
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
echo stop >> "$TEST_ROOT/stops"
exit "${STOP_STATUS:-0}"
EOF
chmod +x "$TEST_ROOT/etc/init.d/nfqws2-keenetic"

reset_config() {
  printf 'CONFIG_VERSION=0\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"
  : > "$TEST_ROOT/stops"
}

# APK sets PKG_UPGRADE=1; its argument is a version, not the word "upgrade".
reset_config
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test "$(cat "$TEST_ROOT/stops")" = stop
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"

# Fresh installs and offline image installation must not stop a live service.
for mode in install offline; do
  reset_config
  if [ "$mode" = install ]; then
    PKG_UPGRADE=0 IPKG_INSTROOT= sh "$work/preinst" install >/dev/null
  else
    PKG_UPGRADE=1 IPKG_INSTROOT="$work/image" sh "$work/preinst" 1.4.0 >/dev/null
  fi
  test ! -s "$TEST_ROOT/stops"
done

# The marker is what postinst compares to "install" to decide whether to detect the
# interface, so its value is the point and not its existence. A conf already at the current
# schema version keeps the migration from rewriting it. $1 is opkg's "install"/"upgrade" on
# the first two lines and a package version on the apk lines, because that is what apk
# passes; only PKG_UPGRADE separates a fresh install from an upgrade on both.
#
# The schema version comes from the sandboxed script and not from a literal here: the fixture
# seds CURRENT_VERSION in, and a conf written against a stale guess would fail these cases
# with "marker should be [upgrade], got [install]", which points at the marker and not at the
# version the migration compared.
CURRENT_SCHEMA=$(sed -n 's/^CURRENT_VERSION=\([0-9]*\) .*/\1/p' "$work/preinst")
if [ -z "$CURRENT_SCHEMA" ]; then
  echo "Cannot read CURRENT_VERSION from the sandboxed preinst" >&2
  exit 1
fi

reset_config_current() {
  printf 'CONFIG_VERSION=%s\n' "$CURRENT_SCHEMA" > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" "$TEST_ROOT/tmp/nfqws2_install_type"
  : > "$TEST_ROOT/stops"
}

# $1 the expected marker, $2 PKG_UPGRADE, $3 the argument the manager passes.
check_marker() {
  reset_config_current
  env PKG_UPGRADE="$2" IPKG_INSTROOT= sh "$work/preinst" "$3" >/dev/null
  got=$(cat "$TEST_ROOT/tmp/nfqws2_install_type")
  test "$got" = "$1" || { echo "marker should be [$1], got [$got]" >&2; exit 1; }
}

check_marker install ""  1.5.2   # apk fresh install: pre-install, nothing exports PKG_UPGRADE
check_marker upgrade 1   1.5.2   # apk upgrade: the pre-upgrade wrapper exports PKG_UPGRADE=1
check_marker install 0   install # opkg fresh install
check_marker upgrade 1   upgrade # opkg upgrade

# A failed stop must abort before migrating the config.
reset_config
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= STOP_STATUS=7 sh "$work/preinst" 1.4.0 >/dev/null || rc=$?
test "$rc" -eq 7
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"

# An absent old init script is harmless (e.g. a previously incomplete install).
rm "$TEST_ROOT/etc/init.d/nfqws2-keenetic"
reset_config
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test ! -s "$TEST_ROOT/stops"

echo 'Package upgrade stop checks passed'
