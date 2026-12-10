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
  rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" "$TEST_ROOT/tmp/nfqws2_install_type"
  : > "$TEST_ROOT/stops"
}

# APK sets PKG_UPGRADE=1; its argument is a version, not the word "upgrade".
reset_config
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test "$(cat "$TEST_ROOT/stops")" = stop
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"

# Fresh installs and offline image installation must not stop a live service. An offline
# install must not touch this machine at all: no stop, no marker, no migration, because
# postinst exits at the same point and would not undo a stop with a start. The two offline
# modes are the two signals: the SDK exports IPKG_INSTROOT, opkg never does and exports
# PKG_ROOT instead, which is "/" on a normal install and the offline root otherwise.
for mode in install offline offline-root; do
  reset_config
  case "$mode" in
    install)
      env PKG_UPGRADE=0 IPKG_INSTROOT= PKG_ROOT= sh "$work/preinst" install >/dev/null ;;
    offline)
      env PKG_UPGRADE=1 IPKG_INSTROOT="$work/image" PKG_ROOT= sh "$work/preinst" 1.4.0 >/dev/null ;;
    offline-root)
      env PKG_UPGRADE=1 IPKG_INSTROOT= PKG_ROOT=/mnt/usb sh "$work/preinst" 1.4.0 >/dev/null ;;
  esac
  test ! -s "$TEST_ROOT/stops" || { echo "$mode stopped the live service" >&2; exit 1; }
  if [ "$mode" = install ]; then
    test -f "$TEST_ROOT/tmp/nfqws2_install_type" || { echo "$mode wrote no marker" >&2; exit 1; }
  else
    test ! -e "$TEST_ROOT/tmp/nfqws2_install_type" || { echo "$mode wrote the host marker" >&2; exit 1; }
    test ! -e "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" || { echo "$mode migrated the host conf" >&2; exit 1; }
  fi
done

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
