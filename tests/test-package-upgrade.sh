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

# The two shell fixes in common/ipk, run under every interpreter the target boxes have.
# postinst goes to the interpreter itself, not to the `sh` of this test: the polarity of
# `return $(...)` and the `[ x == y ]` syntax are interpreter dependent, so checking
# them with the outer shell says nothing about what the package script will do.
mkdir -p "$TEST_ROOT/usr/bin" "$TEST_ROOT/tmp/nfqws2_binary"
sed 's#/opt/#/#g' "$repo/common/ipk/postinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" \
      -e "s#\"/usr/#\"$TEST_ROOT/usr/#g" > "$work/postinst"

# Stubs as shell functions, sourced into the same interpreter as postinst: busybox ash
# has `ip`, `route` and `uname` as applets, and an applet beats a PATH entry, so
# executables in a prefixed bin/ would be silently ignored there.
cat > "$work/runner" <<'EOF'
#!/bin/sh
route() { printf 'default via 192.0.2.1 dev eth3\n'; }
# Answers per requested device: the global address is on $GLOBAL_WAN only.
ip() {
  # The device is the argument after `dev`. `${*##*dev }` is not an option: bash applies
  # the pattern to each positional parameter, dash to the joined string.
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
# The multiarch package picks by `uname -m` when no opkg/apk config reveals the arch.
uname() { printf 'i686\n'; }
. "$1"
EOF
printf 'x86 binary\n' > "$TEST_ROOT/tmp/nfqws2_binary/nfqws2-x86"

for interp in sh bash dash; do
  command -v "$interp" >/dev/null 2>&1 || continue

  # ipv6_enabled_func: grep status, not `return $(...)`, which expands to empty stdout
  # and falls back to the last command's status with shell dependent polarity (inverted
  # under bash).
  for want in 1 0; do
    printf 'CONFIG_VERSION=1\nISP_INTERFACE="eth3"\nIPV6_ENABLED=0\n' > \
      "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
    echo install > "$TEST_ROOT/tmp/nfqws2_install_type"
    if [ "$want" = 1 ]; then GLOBAL_WAN=eth3; else GLOBAL_WAN=; fi
    GLOBAL_WAN="$GLOBAL_WAN" "$interp" "$work/runner" "$work/postinst" >/dev/null
    got=$(grep '^IPV6_ENABLED=' "$TEST_ROOT/etc/nfqws2/nfqws2.conf")
    [ "$got" = "IPV6_ENABLED=$want" ] || {
      echo "$interp: global IPv6 on eth3 expected IPV6_ENABLED=$want, got $got" >&2
      exit 1
    }
  done

  # `[ "$ARCH" == "i686" ]` is a syntax error under dash and busybox ash: the elif fails,
  # ARCH stays i686, and postinst copies a binary the package does not ship.
  # install_binary_func removes the staging directory, so every leg stages its own.
  rm -f "$TEST_ROOT/usr/bin/nfqws2"
  mkdir -p "$TEST_ROOT/tmp/nfqws2_binary"
  printf 'x86 binary\n' > "$TEST_ROOT/tmp/nfqws2_binary/nfqws2-x86"
  GLOBAL_WAN= "$interp" "$work/runner" "$work/postinst" >/dev/null
  test -f "$TEST_ROOT/usr/bin/nfqws2" || {
    echo "$interp: uname -m=i686 must install the x86 binary as /usr/bin/nfqws2" >&2
    exit 1
  }
done

echo 'Package upgrade stop checks passed'
