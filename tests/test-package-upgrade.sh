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

# Interface detection on a fresh install. `route` prints one line per default
# route, so a router with a backup WAN gives two: they must collapse to the space
# separated form the conf documents, because a newline in the sed replacement
# kills sed and the conf keeps a stale interface. No default route at all must
# leave the conf alone: an empty ISP_INTERFACE queues nothing, while postinst
# would still report a successful install.
#
# Stubbed as shell functions: busybox ash has a `route` applet, and a builtin
# beats PATH, so a stub in a directory is invisible under busybox ash.
cat > "$work/run" <<'EOF'
#!/bin/sh
route() { printf "$ROUTE_OUT"; }
ip() { printf 'inet6 2001:db8::1/64 scope global eth0\n'; }
. "$1"
EOF
fixture_conf() {
  printf 'CONFIG_VERSION=1\nISP_INTERFACE="eth3"\nIPV6_ENABLED=0\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  echo install > "$TEST_ROOT/tmp/nfqws2_install_type"
}
conf() { cat "$TEST_ROOT/etc/nfqws2/nfqws2.conf"; }

fixture_conf
ROUTE_OUT='default 1.1.1.1 0.0.0.0 UG 0 0 0 eth0\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 nwg1\n' \
  sh "$work/run" "$work/postinst" >/dev/null
conf | grep -q 'ISP_INTERFACE="eth0 nwg1"' || { echo 'two default routes must join with a space' >&2; exit 1; }
conf | grep -q 'IPV6_ENABLED=1' || { echo 'a global IPv6 address must set IPV6_ENABLED=1' >&2; exit 1; }

fixture_conf
ROUTE_OUT='' sh "$work/run" "$work/postinst" >/dev/null
conf | grep -q 'ISP_INTERFACE="eth3"' || { echo 'no default route must leave ISP_INTERFACE alone' >&2; exit 1; }

echo 'Package upgrade stop checks passed'
