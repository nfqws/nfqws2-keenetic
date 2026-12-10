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

# Interface detection on a fresh install. `route` prints one line per default route,
# so a router with a backup WAN gives two: they must collapse to the space separated
# form nfqws2.conf documents, because a newline inside the sed replacement kills sed,
# the status is ignored, and the conf keeps the packaged interface while postinst
# prints the detected one and exits 0. No default route at all must leave the conf
# alone: every NFQUEUE rule lives inside `for IFACE in $ISP_INTERFACE`, so an empty
# ISP_INTERFACE means chains with no queueing rules, "Started NFQWS2 service", and no
# inspection at all.
#
# Stubbed as shell functions: busybox ash has a `route` applet, and a builtin beats
# PATH, so a stub in a directory is invisible under busybox ash. `ip` answers per
# requested device, because a router can be IPv4-only on the first WAN.
sed 's#/opt/#/#g' "$repo/common/ipk/postinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" > "$work/postinst"
cat > "$work/run" <<'EOF'
#!/bin/sh
route() { printf "$ROUTE_OUT"; }
ip() {
  # -f inet6 addr show dev <iface>: a global address only on the GLOBAL_WAN interface,
  # link-local everywhere else. An empty GLOBAL_WAN means "nowhere".
  dev=${*##*dev }
  if [ -n "${GLOBAL_WAN:-}" ] && [ "$dev" = "$GLOBAL_WAN" ]; then
    printf 'inet6 2001:db8::1/64 scope global %s\n' "$dev"
  else
    printf 'inet6 fe80::1/64 scope link\n'
  fi
}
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

fixture_conf
ROUTE_OUT='' sh "$work/run" "$work/postinst" >/dev/null
conf | grep -q 'ISP_INTERFACE="eth3"' || { echo 'no default route must leave ISP_INTERFACE alone' >&2; exit 1; }

# IPv6 has to be looked for on every detected interface: with an IPv4-only wan0 and a
# global address on wan1, checking the first one and writing IPV6_ENABLED=0 leaves
# every WAN without IPv6 rules.
fixture_conf
GLOBAL_WAN=wan1 ROUTE_OUT='default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 wan1\n' \
  sh "$work/run" "$work/postinst" >/dev/null
conf | grep -q 'IPV6_ENABLED=1' || { echo 'a global IPv6 on the second WAN must enable IPv6' >&2; exit 1; }

fixture_conf
ROUTE_OUT='default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\n' sh "$work/run" "$work/postinst" >/dev/null
conf | grep -q 'IPV6_ENABLED=0' || { echo 'no global IPv6 must keep IPv6 off' >&2; exit 1; }

# A marker preinst cannot write is worse than a failed preinst: postinst then treats
# the upgrade as a fresh install and rewrites ISP_INTERFACE and IPV6_ENABLED over the
# user's values.
mkdir -p "$TEST_ROOT/tmp/nfqws2_install_type"
rc=0
PKG_UPGRADE=0 IPKG_INSTROOT= sh "$work/preinst" install >"$work/marker" 2>&1 || rc=$?
test "$rc" -ne 0 || { echo 'preinst must fail when the marker cannot be written' >&2; exit 1; }
grep -q 'nfqws2_install_type' "$work/marker" || { echo 'preinst must say what failed' >&2; exit 1; }
rmdir "$TEST_ROOT/tmp/nfqws2_install_type"

echo 'Package upgrade stop checks passed'
