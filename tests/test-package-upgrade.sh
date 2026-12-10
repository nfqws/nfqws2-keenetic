#!/bin/sh
# Package scripts run against a temporary root; no installed service is touched.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TEST_ROOT="$work/root"
mkdir -p "$TEST_ROOT/etc/init.d" "$TEST_ROOT/etc/nfqws2" "$TEST_ROOT/tmp"

# Apply the same OpenWrt path conversion as packages.mk, then sandbox all paths.
# Replace /tmp first so it cannot rewrite the temporary prefix added for /etc. The bare
# `"/tmp"` rule is for preinst's `mkdir -p /opt/tmp`, which the `"/tmp/` rule cannot
# match and which would otherwise run against the real /tmp of whatever box runs the
# suite; it cannot match the output of the first rule, whose quote is followed by
# $TEST_ROOT and not by /tmp.
sed 's#/opt/#/#g' "$repo/common/ipk/preinst" |
  sed -e "s#\"/tmp/#\"$TEST_ROOT/tmp/#g" \
      -e "s#\"/tmp\"#\"$TEST_ROOT/tmp\"#g" \
      -e "s#\"/etc/#\"$TEST_ROOT/etc/#g" \
      -e 's/^CURRENT_VERSION=0 /CURRENT_VERSION=1 /' > "$work/preinst"

make_init_stub() {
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
}
make_init_stub

reset_config() {
  printf 'CONFIG_VERSION=0\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"
  rm -rf "$TEST_ROOT/tmp/nfqws2_install_type"
  : > "$TEST_ROOT/stops"
}

# APK sets PKG_UPGRADE=1; its argument is a version, not the word "upgrade".
reset_config
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test "$(cat "$TEST_ROOT/stops")" = stop
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"
# The marker carries the final mode and is written once: a config older than the
# package's schema is migrated away, so postinst has to detect the interface again.
test "$(cat "$TEST_ROOT/tmp/nfqws2_install_type")" = install ||
  { echo "a migrated config must force the install marker" >&2; exit 1; }

# An upgrade that needs no migration keeps the upgrade mode. The argument is a version,
# which is what apk passes, so the mode cannot come from it: postinst compares the marker
# to "install" and a version there means detection never runs.
reset_config
printf 'CONFIG_VERSION=1\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test "$(cat "$TEST_ROOT/stops")" = stop
test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"
test "$(cat "$TEST_ROOT/tmp/nfqws2_install_type")" = upgrade ||
  { echo "an apk upgrade marker must be upgrade, got [$(cat "$TEST_ROOT/tmp/nfqws2_install_type")]" >&2; exit 1; }

# The same install on the apk that runs no prerm and exports nothing: pre-install gets a
# version and no PKG_UPGRADE, and that is a fresh install as far as postinst is concerned.
reset_config
printf 'CONFIG_VERSION=1\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
env -u PKG_UPGRADE IPKG_INSTROOT= sh "$work/preinst" 1.5.2 >/dev/null
test ! -s "$TEST_ROOT/stops" || { echo 'a fresh install must not stop the service' >&2; exit 1; }
test "$(cat "$TEST_ROOT/tmp/nfqws2_install_type")" = install ||
  { echo "an apk fresh install marker must be install, got [$(cat "$TEST_ROOT/tmp/nfqws2_install_type")]" >&2; exit 1; }

# Fresh installs and offline image installation must not stop a live service, and an
# offline install must not touch the build host: with IPKG_INSTROOT set the absolute
# paths in the script point at the host, not at the image being assembled.
for mode in install offline offline-root offline-both; do
  reset_config
  printf 'NFQUEUE_NUM=300\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
  mkdir -p "$work/image/etc/nfqws2"
  printf 'CONFIG_VERSION=9\n' > "$work/image/etc/nfqws2/nfqws2.conf"
  if [ "$mode" = install ]; then
    # reset_config leaves CONFIG_VERSION=0, which is older than the injected
    # CURRENT_VERSION, so the migration branch would write `install` and this case
    # would pass whatever PKG_UPGRADE says. opkg exports PKG_UPGRADE=0 on a fresh
    # install, and a test that reads `0` as an upgrade makes Entware skip interface
    # detection forever, so the conf has to be at the current schema here.
    printf 'CONFIG_VERSION=1\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
    PKG_UPGRADE=0 IPKG_INSTROOT= sh "$work/preinst" install >/dev/null
    test "$(cat "$TEST_ROOT/tmp/nfqws2_install_type")" = install ||
      { echo "PKG_UPGRADE=0 must write install, got [$(cat "$TEST_ROOT/tmp/nfqws2_install_type")]" >&2; exit 1; }
  else
    if [ "$mode" = offline ]; then
      PKG_UPGRADE=1 IPKG_INSTROOT="$work/image" sh "$work/preinst" 1.4.0 >/dev/null
    elif [ "$mode" = offline-both ]; then
      # IPKG_INSTROOT alone makes this offline, and PKG_ROOT=/ is what opkg exports on a
      # normal install, so the second signal must not cancel the first: the gate is
      # `A || (B && C)`, and without the braces it parses as `(A || B) && C` and this
      # install runs against the host.
      PKG_UPGRADE=1 IPKG_INSTROOT="$work/image" PKG_ROOT=/ sh "$work/preinst" 1.4.0 >/dev/null
    else
      # `opkg --offline-root <dir>` and `-o <dir>` never export IPKG_INSTROOT; opkg has
      # no such variable at all. They export PKG_ROOT, the destination root of the
      # package. opkg runs no maintainer script under offline_root unless
      # --force-postinstall, so this is that invocation: the hook runs, PKG_ROOT names
      # the image, and without the second signal it acts on the host instead.
      PKG_UPGRADE=1 PKG_ROOT="$work/image" IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
    fi
    # An offline install runs nothing here at all, marker included.
    test ! -e "$TEST_ROOT/tmp/nfqws2_install_type" || { echo "an offline install ($mode) must not write the host marker" >&2; exit 1; }
  fi
  test ! -s "$TEST_ROOT/stops" || { echo "an offline install ($mode) must not touch the host service" >&2; exit 1; }
  if [ "$mode" != install ]; then
    test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf" || { echo "an offline install ($mode) must not move the host config" >&2; exit 1; }
    test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" || { echo "an offline install ($mode) must not migrate the host config" >&2; exit 1; }
    test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run" || { echo "an offline install ($mode) must not remove the host snapshot" >&2; exit 1; }
    grep -q 'CONFIG_VERSION=9' "$work/image/etc/nfqws2/nfqws2.conf" || { echo "an offline install ($mode) must not change the image" >&2; exit 1; }
  fi
done

# PKG_ROOT=/ is what opkg exports on every normal install and upgrade (dest root / in the
# shipped opkg.conf, setenv("PKG_ROOT", pkg->dest->root_dir) in libopkg/pkg.c), so the guard
# must not read it as an offline root: a gate on mere non-emptiness skips the migration, the
# marker and postinst detection on the device, silently, on every install.
reset_config
printf 'NFQUEUE_NUM=300\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
PKG_UPGRADE=1 PKG_ROOT=/ IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null
test "$(cat "$TEST_ROOT/tmp/nfqws2_install_type")" = install ||
  { echo 'PKG_ROOT=/ must not take the offline path (marker)' >&2; exit 1; }
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" ||
  { echo 'PKG_ROOT=/ must not take the offline path (migration)' >&2; exit 1; }
test ! -e "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run" ||
  { echo 'PKG_ROOT=/ must not take the offline path (snapshot)' >&2; exit 1; }

# A failed stop must abort before migrating the config.
reset_config
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= STOP_STATUS=7 sh "$work/preinst" 1.4.0 >/dev/null || rc=$?
test "$rc" -eq 7
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"

# A snapshot that cannot be removed must not leave the old package without its
# config. preinst failing means the new version is never unpacked, so the package
# still installed is the old one, and a conf that only exists at -old is a conf its
# daemon does not read. Staged as a directory: `rm -f` refuses one whatever the
# permissions, so the case bites for root too.
reset_config
printf 'ISP_INTERFACE="eth3"\n' >> "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
# An earlier case leaves a snapshot file here, and mkdir cannot replace it.
rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
mkdir -p "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null 2>&1 || rc=$?
test "$rc" -ne 0 || { echo 'preinst must fail when the snapshot cannot be removed' >&2; exit 1; }
grep -q 'ISP_INTERFACE="eth3"' "$TEST_ROOT/etc/nfqws2/nfqws2.conf" ||
  { echo 'a failed snapshot removal must put the config back' >&2; exit 1; }
test ! -e "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" ||
  { echo 'the restored config must not stay at -old' >&2; exit 1; }
rmdir "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"

# Same failure with no conf of this run: the -old left by an earlier migration is the
# retired old-schema conf, and moving it back is what the migration exists to prevent. An
# unguarded restore resurrects it, and the snapshot that could not be removed overrides it.
reset_config
# No OpenWrt init script: the stop gate is skipped, so the run reaches the snapshot
# removal, which is the point of this case. With the stub in place its `test -f` on the
# conf that this case deletes fails the stop, preinst exits at the gate and rc is
# non-zero for a reason that has nothing to do with the snapshot.
rm -f "$TEST_ROOT/etc/init.d/nfqws2-keenetic"
rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
printf 'CONFIG_VERSION=0\nISP_INTERFACE="eth1 retired-schema"\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old"
rm -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
mkdir -p "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >/dev/null 2>&1 || rc=$?
test "$rc" -ne 0 || { echo 'preinst must fail when the snapshot cannot be removed' >&2; exit 1; }
test ! -s "$TEST_ROOT/stops" || { echo 'this case must reach the snapshot removal, not the stop gate' >&2; exit 1; }
test ! -e "$TEST_ROOT/etc/nfqws2/nfqws2.conf" ||
  { echo 'a restore must not resurrect a -old this run never moved' >&2; exit 1; }
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" ||
  { echo 'the earlier migration backup must survive' >&2; exit 1; }
rmdir "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
make_init_stub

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
  # The device is the argument after `dev`. `${*##*dev }` is not an option: bash
  # applies the pattern to each positional parameter, dash to the joined string, so
  # the stub answers for the wrong device under one of them.
  dev=
  prev=
  for arg in "$@"; do
    if [ "$prev" = dev ]; then dev=$arg; fi
    prev=$arg
  done
  if [ -n "${GLOBAL_WAN:-}" ] && [ "$dev" = "$GLOBAL_WAN" ]; then
    printf 'inet6 2001:db8::1/64 scope global %s\n' "$dev"
  else
    printf 'inet6 fe80::1/64 scope link\n'
  fi
}
. "$1"
EOF
fixture_conf() {
  # $1 = the ISP_INTERFACE value to start with. `${1-eth3}` and not `${1:-eth3}`, so an
  # explicit empty string survives and a case can test it.
  printf 'CONFIG_VERSION=1\nISP_INTERFACE="%s"\nIPV6_ENABLED=0\n' "${1-eth3}" > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  echo install > "$TEST_ROOT/tmp/nfqws2_install_type"
}
conf() { cat "$TEST_ROOT/etc/nfqws2/nfqws2.conf"; }

# The polarity of ipv6_enabled_func is exactly what differs between these shells, and
# the reproduction that found it needed postinst itself run by the chosen interpreter,
# so every case below runs under each interpreter that is installed.
INTERPS=sh
for cand in dash bash; do
  command -v "$cand" >/dev/null 2>&1 && INTERPS="$INTERPS $cand"
done
# busybox needs its applet as an argument, and a list entry is word split, so it gets a
# wrapper: as "busybox sh" it would arrive as two entries and busybox would look for an
# applet named after the script.
if command -v busybox >/dev/null 2>&1; then
  printf '#!/bin/sh\nexec busybox sh "$@"\n' > "$work/interp-busybox"
  chmod +x "$work/interp-busybox"
  INTERPS="$INTERPS $work/interp-busybox"
fi

check_postinst() {
  # $1 interpreter, $2 ROUTE_OUT, $3 GLOBAL_WAN, $4 starting ISP_INTERFACE,
  # $5 expected conf substring, $6 what the case is about,
  # $7 expected postinst output, optional: a case whose expected conf value is the one
  # the fixture already wrote passes even when detection never ran at all.
  fixture_conf "$4"
  # IPKG_INSTROOT cleared, not merely unset: an OpenWrt SDK shell that runs the suite
  # exports it, and then postinst would take its offline path and every case below would
  # pass on a conf nothing touched.
  out=$(env IPKG_INSTROOT= PKG_ROOT= ROUTE_OUT="$2" GLOBAL_WAN="$3" $1 "$work/run" "$work/postinst" 2>&1)
  conf | grep -q "$5" || { echo "$6 [$1]" >&2; exit 1; }
  if [ -n "${7:-}" ]; then
    case "$out" in
      *"$7"*) ;;
      *) echo "$6: postinst reported nothing about it, said: $out [$1]" >&2; exit 1 ;;
    esac
  fi
}

for interp in $INTERPS; do
  check_postinst "$interp" \
    'default 1.1.1.1 0.0.0.0 UG 0 0 0 eth0\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 nwg1\n' \
    '' eth3 'ISP_INTERFACE="eth0 nwg1"' 'two default routes must join with a space'

  check_postinst "$interp" '' '' eth3 'ISP_INTERFACE="eth3"' \
    'no default route must leave ISP_INTERFACE alone' 'No default route detected'

  # Two default routes on one interface are one interface: _startup_args counts the
  # words to decide on --bind-fix4, and _firewall_start installs the rule set per word,
  # so a duplicate doubles the rules for the same device.
  check_postinst "$interp" \
    'default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 wan0\ndefault 3.3.3.3 0.0.0.0 UG 0 0 0 wan1\n' \
    '' eth3 'ISP_INTERFACE="wan0 wan1"' 'two default routes on one interface are one interface'

  # Interface names one of which is a substring of the other are two interfaces, and the
  # longer one has to come first: the seen list is space padded, and a `*$IFACE*` match
  # would drop eth0 as a substring of the eth0v64493 already seen.
  check_postinst "$interp" \
    'default 1.1.1.1 0.0.0.0 UG 0 0 0 eth0v64493\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 eth0\n' \
    '' eth3 'ISP_INTERFACE="eth0v64493 eth0"' 'substring interface names are two interfaces'

  # A config an earlier version left with ISP_INTERFACE="" has to be repaired by the
  # next auto-detection: `.+` requires a character inside the quotes.
  check_postinst "$interp" \
    'default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\n' \
    '' '' 'ISP_INTERFACE="wan0"' 'an empty ISP_INTERFACE must be replaced'

  # IPv6 has to be looked for on every detected interface: with an IPv4-only wan0 and a
  # global address on wan1, checking the first one and writing IPV6_ENABLED=0 leaves
  # every WAN without IPv6 rules.
  check_postinst "$interp" \
    'default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\ndefault 2.2.2.2 0.0.0.0 UG 0 0 0 wan1\n' \
    wan1 eth3 'IPV6_ENABLED=1' 'a global IPv6 on the second WAN must enable IPv6' 'Detected IPv6: 1'

  # IPV6_ENABLED=0 is also what the fixture wrote, so this case has to see the detection
  # report, not only the value it started with.
  check_postinst "$interp" 'default 1.1.1.1 0.0.0.0 UG 0 0 0 wan0\n' '' eth3 \
    'IPV6_ENABLED=0' 'no global IPv6 must keep IPv6 off' 'Detected IPv6: 0'
done

# postinst half of the PKG_ROOT=/ control: opkg exports it on a live install, so detection
# has to run with it set.
fixture_conf eth3
out=$(env IPKG_INSTROOT= PKG_ROOT=/ ROUTE_OUT='default 1.1.1.1 0.0.0.0 UG 0 0 0 eth0\n' GLOBAL_WAN= \
  sh "$work/run" "$work/postinst" 2>&1)
conf | grep -q 'ISP_INTERFACE="eth0"' || { echo "PKG_ROOT=/ must not take the offline path: $out" >&2; exit 1; }

# An offline image install must leave the build host alone. postinst walks the same
# absolute paths as preinst, and with no marker - preinst writes none when
# IPKG_INSTROOT is set - its NFQWS_INSTALL_TYPE defaults to `install`, so it would stop
# the host service, detect the host's WAN and start it again. The host conf here says
# ppp0 and the stub reports eth0, so a missing guard rewrites it.
# The stub is S51nfqws2 because that is the only name postinst's top level stop and
# start gates check; nfqws2-keenetic alone would leave the service path unreachable and
# the assertion below true for the wrong reason.
printf 'CONFIG_VERSION=1\nISP_INTERFACE="ppp0"\nIPV6_ENABLED=0\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
rm -f "$TEST_ROOT/tmp/nfqws2_install_type"
cat > "$TEST_ROOT/etc/init.d/S51nfqws2" <<EOF
#!/bin/sh
echo "\$1" >> "$TEST_ROOT/stops"
EOF
chmod +x "$TEST_ROOT/etc/init.d/S51nfqws2"
: > "$TEST_ROOT/stops"
# Both signals, because opkg sets only the second: `opkg --offline-root <dir>` and
# `-o <dir>` never export IPKG_INSTROOT, they export PKG_ROOT. A guard on the first
# alone leaves the host service stopped, the host WAN detected and the host conf
# rewritten by an install that was aimed at an image.
for sig in IPKG_INSTROOT PKG_ROOT; do
  printf 'CONFIG_VERSION=1\nISP_INTERFACE="ppp0"\nIPV6_ENABLED=0\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf"
  : > "$TEST_ROOT/stops"
  env ROUTE_OUT='default 1.1.1.1 0.0.0.0 UG 0 0 0 eth0\n' IPKG_INSTROOT= PKG_ROOT= "$sig"="$work/image" \
    sh "$work/run" "$work/postinst" >"$work/offline" 2>&1
  test ! -s "$TEST_ROOT/stops" || { echo "an offline install ($sig) must not stop or start the host service: $(cat "$TEST_ROOT/stops")" >&2; exit 1; }
  grep -q 'ISP_INTERFACE="ppp0"' "$TEST_ROOT/etc/nfqws2/nfqws2.conf" || { echo "an offline install ($sig) must not detect the host interface" >&2; exit 1; }
  grep -q 'IPV6_ENABLED=0' "$TEST_ROOT/etc/nfqws2/nfqws2.conf" || { echo "an offline install ($sig) must not touch IPV6_ENABLED" >&2; exit 1; }
  # A silent exit is worse than a loud one: the image ships a conf nothing detected
  # and a service nothing started, and the only trace is a package that installed
  # cleanly. The message has to name the root it saw, so a wrong value is diagnosable.
  grep -q 'Offline install' "$work/offline" || { echo "an offline install ($sig) must say why it did nothing: $(cat "$work/offline")" >&2; exit 1; }
  grep -q "$sig"="$work/image" "$work/offline" || { echo "the offline message must name the root ($sig): $(cat "$work/offline")" >&2; exit 1; }
done

# A marker preinst cannot write is worse than a failed preinst: postinst then treats
# the upgrade as a fresh install and rewrites ISP_INTERFACE and IPV6_ENABLED over the
# user's values. The marker is written before the service is stopped and before the
# config moves, so this failure has to leave the box exactly as it was.
reset_config
printf 'NFQUEUE_NUM=300\n' > "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run"
mkdir -p "$TEST_ROOT/tmp/nfqws2_install_type"
# An earlier case removes the init stub and the offline case installs one that only
# logs, so without this the stop is unreachable and the ordering assertion below would
# pass for the wrong reason.
make_init_stub
rc=0
PKG_UPGRADE=1 IPKG_INSTROOT= sh "$work/preinst" 1.4.0 >"$work/marker" 2>&1 || rc=$?
test "$rc" -ne 0 || { echo 'preinst must fail when the marker cannot be written' >&2; exit 1; }
grep -q 'nfqws2_install_type' "$work/marker" || { echo 'preinst must say what failed' >&2; exit 1; }
test ! -s "$TEST_ROOT/stops" || { echo 'a failed marker write must not stop the service' >&2; exit 1; }
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf" || { echo 'a failed marker write must not move the config' >&2; exit 1; }
test ! -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf-old" || { echo 'a failed marker write must not migrate the config' >&2; exit 1; }
test -f "$TEST_ROOT/etc/nfqws2/nfqws2.conf.run" || { echo 'a failed marker write must not remove the snapshot' >&2; exit 1; }
rmdir "$TEST_ROOT/tmp/nfqws2_install_type"

echo 'Package upgrade and interface detection checks passed'
