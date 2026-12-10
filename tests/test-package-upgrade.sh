#!/bin/sh
# Package scripts run against a temporary root; no installed service is touched.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset IPKG_INSTROOT PKG_ROOT PKG_UPGRADE STOP_STATUS
export TEST_ROOT="$work/root"
mkdir -p "$TEST_ROOT/etc/init.d" "$TEST_ROOT/etc/nfqws2"

# Apply the same OpenWrt path conversion as packages.mk, then sandbox all paths.
# Replace /tmp first so it cannot rewrite the temporary prefix added for /etc.
sed 's#/opt/#/#g' "$repo/common/ipk/preinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/tmp\"#\"$TEST_ROOT/tmp\"#g" \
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

config="$TEST_ROOT/etc/nfqws2/nfqws2.conf"
marker="$TEST_ROOT/tmp/nfqws2_install_type"
reset_config() {
  printf 'CONFIG_VERSION=%s\n' "${1:-0}" > "$config"
  rm -f "$config-old" "$marker"
  : > "$TEST_ROOT/stops"
}

# APK supplies a version as the preinst argument. Opkg uses PKG_ROOT=/ on device.
reset_config
(umask 077; PKG_UPGRADE=1 PKG_ROOT=/ sh "$work/preinst" 1.4.0 >/dev/null)
find "$TEST_ROOT/tmp" -prune -perm 1777 | grep -q . || { echo 'preinst must create tmp with mode 1777' >&2; exit 1; }
test "$(cat "$TEST_ROOT/stops")" = stop
test -f "$config-old"
test "$(cat "$marker")" = install

reset_config 1
chmod 0750 "$TEST_ROOT/tmp"
PKG_UPGRADE=1 sh "$work/preinst" 1.4.0 >/dev/null
find "$TEST_ROOT/tmp" -prune -perm 0750 | grep -q . || { echo 'preinst changed existing tmp permissions' >&2; exit 1; }
test "$(cat "$TEST_ROOT/stops")" = stop
test ! -e "$config-old"
test "$(cat "$marker")" = upgrade

for manager in apk opkg; do
  reset_config 1
  if [ "$manager" = apk ]; then
    sh "$work/preinst" 1.5.2 >/dev/null
  else
    PKG_UPGRADE=0 sh "$work/preinst" install >/dev/null
  fi
  test ! -s "$TEST_ROOT/stops"
  test "$(cat "$marker")" = install
done

# A marker write failure after stop must leave the config in place.
reset_config
mkdir "$marker"
if PKG_UPGRADE=1 sh "$work/preinst" 1.4.0 >"$work/error" 2>&1; then
  echo 'preinst accepted an unwritable marker' >&2
  exit 1
fi
grep -Fq 'nfqws2_install_type' "$work/error"
test "$(cat "$TEST_ROOT/stops")" = stop
test -f "$config"
test ! -e "$config-old"
rmdir "$marker"

mkdir -p "$work/image/etc/nfqws2"
printf 'CONFIG_VERSION=9\n' > "$work/image/etc/nfqws2/nfqws2.conf"
check_offline_preinst() {
  reset_config
  IPKG_INSTROOT="$1" PKG_ROOT="$2" PKG_UPGRADE=1 sh "$work/preinst" 1.4.0 >/dev/null
  test ! -e "$marker"
  test ! -s "$TEST_ROOT/stops"
  grep -Fxq 'CONFIG_VERSION=0' "$config"
  test ! -e "$config-old"
  grep -Fxq 'CONFIG_VERSION=9' "$work/image/etc/nfqws2/nfqws2.conf"
}
check_offline_preinst "$work/image" ''
check_offline_preinst '' "$work/image"
check_offline_preinst "$work/image" /

# A failed stop must abort before migrating the config.
reset_config
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= STOP_STATUS=7 sh "$work/preinst" 1.4.0 >/dev/null || rc=$?
test "$rc" -eq 7
test ! -e "$marker"
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"

# An absent old init script is harmless (e.g. a previously incomplete install).
rm "$TEST_ROOT/etc/init.d/nfqws2-keenetic"
reset_config
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test ! -s "$TEST_ROOT/stops"

mkdir -p "$TEST_ROOT/usr/bin" "$TEST_ROOT/tmp/nfqws2_binary"
sed 's#/opt/#/#g' "$repo/common/ipk/postinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" \
      -e "s#\"/usr/#\"$TEST_ROOT/usr/#g" > "$work/postinst"

# Shell functions override the built-in BusyBox applets during the test.
cat > "$work/runner" <<'EOF'
#!/bin/sh
route() {
  for iface in $WAN_ROUTES; do printf 'default via 192.0.2.1 dev %s\n' "$iface"; done
}
ip() {
  dev=
  prev=
  for arg in "$@"; do
    [ "$prev" = dev ] && dev=$arg
    prev=$arg
  done
  if [ -n "${GLOBAL_WAN:-}" ] && [ "$dev" = "$GLOBAL_WAN" ]; then
    printf 'inet6 2001:db8::1/64 scope global %s\n' "$dev"
  else
    printf 'inet6 fe80::1/64 scope link\n'
  fi
}
uname() { printf 'i686\n'; }
. "$1"
EOF

write_conf() {
  printf 'CONFIG_VERSION=1\nISP_INTERFACE="%s"\nIPV6_ENABLED=%s\n' "$1" "$2" > "$config"
  echo install > "$marker"
}

for interp in sh bash dash busybox; do
  command -v "$interp" >/dev/null 2>&1 || continue
  set -- "$interp"
  if [ "$interp" = busybox ]; then set -- busybox ash; fi

  # Duplicate routes on the first WAN, global IPv6 only on the second.
  write_conf '' 0
  WAN_ROUTES='eth0v6 eth0v6 eth0' GLOBAL_WAN=eth0 PKG_ROOT=/ "$@" "$work/runner" "$work/postinst" >/dev/null
  grep -Fxq 'ISP_INTERFACE="eth0v6 eth0"' "$config"
  grep -Fxq 'IPV6_ENABLED=1' "$config"

  for want in 0 1; do
    write_conf oldwan "$((1 - want))"
    if [ "$want" = 1 ]; then GLOBAL_WAN=eth3; else GLOBAL_WAN=; fi
    WAN_ROUTES=eth3 GLOBAL_WAN="$GLOBAL_WAN" "$@" "$work/runner" "$work/postinst" >/dev/null
    grep -Fxq 'ISP_INTERFACE="eth3"' "$config"
    grep -Fxq "IPV6_ENABLED=$want" "$config"
  done

  write_conf ppp0 1
  cp "$config" "$work/before"
  WAN_ROUTES= GLOBAL_WAN= "$@" "$work/runner" "$work/postinst" > "$work/output"
  cmp "$work/before" "$config"
  grep -Fq 'No default route detected' "$work/output"

  rm -f "$TEST_ROOT/usr/bin/nfqws2"
  mkdir -p "$TEST_ROOT/tmp/nfqws2_binary"
  printf 'x86 binary\n' > "$TEST_ROOT/tmp/nfqws2_binary/nfqws2-x86"
  WAN_ROUTES= GLOBAL_WAN= "$@" "$work/runner" "$work/postinst" >/dev/null
  test "$(cat "$TEST_ROOT/usr/bin/nfqws2")" = 'x86 binary'
done

# An offline postinst must leave the host service and config alone.
cat > "$TEST_ROOT/etc/init.d/S51nfqws2" <<'EOF'
#!/bin/sh
echo "$1" >> "$TEST_ROOT/stops"
EOF
chmod +x "$TEST_ROOT/etc/init.d/S51nfqws2"
write_conf ppp0 0
cp "$config" "$work/before"
for sig in IPKG_INSTROOT PKG_ROOT; do
  env "$sig=$work/image" WAN_ROUTES=eth0 GLOBAL_WAN=eth0 sh "$work/runner" "$work/postinst" > "$work/output"
  test ! -s "$TEST_ROOT/stops"
  cmp "$work/before" "$config"
  grep -Fq 'Offline install' "$work/output"
  grep -Fq "$sig=$work/image" "$work/output"
done

echo 'Package upgrade and interface detection checks passed'
