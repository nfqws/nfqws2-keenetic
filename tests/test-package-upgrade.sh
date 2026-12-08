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

# postinst and prerm must drive the OpenWrt init script too: that package installs
# only nfqws2-keenetic, so a guard on the Entware name alone leaves the daemon on
# replaced files with nothing restarting it.
cat > "$TEST_ROOT/etc/init.d/nfqws2-keenetic" <<'EOF'
#!/bin/sh
echo "$1" >> "$TEST_ROOT/calls"
EOF
chmod +x "$TEST_ROOT/etc/init.d/nfqws2-keenetic"
for script in prerm postinst; do
  sed 's#/opt/#/#g' "$repo/common/ipk/$script" |
    sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
        -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" > "$work/$script"
done
# Mark the run as an upgrade so install_config_func stays out of this test: it only
# checks that both scripts reach the OpenWrt init script.
echo upgrade > "$TEST_ROOT/tmp/nfqws2_install_type"
reset_config

: > "$TEST_ROOT/calls"
IPKG_INSTROOT= sh "$work/prerm" >/dev/null
test "$(cat "$TEST_ROOT/calls")" = stop

: > "$TEST_ROOT/calls"
IPKG_INSTROOT= sh "$work/postinst" >/dev/null
test "$(tr '\n' ' ' < "$TEST_ROOT/calls")" = 'stop start '

echo 'Package upgrade stop checks passed'
