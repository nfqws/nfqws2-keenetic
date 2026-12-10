#!/bin/sh
# The wrappers this package's postinst runs under order the service calls differently,
# and one of them must not touch a service at all. Everything runs in a temporary root:
# no installed daemon, no root, no network.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/etc/nfqws2" "$work/etc/init.d" "$work/tmp/nfqws2_binary" "$work/usr/bin" \
         "$work/image"

# The OpenWrt build only rewrites /opt/ -> /, so the sandboxed script plus the layout
# variable is the same script both targets run. Every absolute path it touches is
# redirected into the temporary root as well, the staging directory of the multiarch
# package and the architecture files it reads included: a test that leaves one of them
# absolute runs against the machine it runs on, and with a real /opt/tmp/nfqws2_binary
# present it would enter install_binary_func and delete that directory at the end.
# /proc/cpuinfo is the one path that is not quoted, so it gets its own rule; the
# architecture is supplied through opkg.conf, which also keeps the `uname -m` fallback,
# and with it the host, out of the run. The `[^"]` stops the rewrite at a bare `"/"`,
# which is a comparison and not a path: the offline gate tests `[ "$PKG_ROOT" != "/" ]`,
# and rewriting that to the sandbox would make every PKG_ROOT look offline and pass the
# case that proves a normal install is not.
sed -e 's#/opt/#/#g' \
    -e "s#\"/\([^\"]\)#\"$work/\1#g" \
    -e "s#/proc/cpuinfo#\"$work/proc-cpuinfo\"#g" \
    "$repo/common/ipk/postinst" > "$work/postinst.sh"

# The layout each build injects belongs to the recipe, not to this test: read it instead
# of repeating it, so a packages.mk that stops rewriting PKG_LAYOUT fails here rather
# than shipping an OpenWrt IPK that keeps entware and starts the service a second time.
owrt_layout=$(grep -oE 'PKG_LAYOUT=[a-z_]+' "$repo/packages.mk" | tail -n 1 | cut -d= -f2)
ent_layout=$(sed -n 's/^PKG_LAYOUT=//p' "$repo/common/ipk/postinst")
if [ -z "$owrt_layout" ] || [ -z "$ent_layout" ]; then
  echo "Cannot read PKG_LAYOUT: packages.mk '$owrt_layout', postinst '$ent_layout'" >&2
  exit 1
fi

make_init() {
  # $1 path, $2 tag written to the log, $3 the status `start` returns,
  # $4 the status `enabled` returns. `enabled` is a state query and not an action, so it
  # is answered without being logged. The stop removes the binary, which is how the BINARY
  # case proves the stop ran first: install_binary_func copies into $work/usr/bin, and a
  # copy that lands after the stop leaves the file there while one that lands before it
  # does not. On a device the order is not a style question, `cp` over a running binary
  # fails with ETXTBSY.
  cat > "$1" <<EOF
#!/bin/sh
if [ "\$1" = enabled ]; then exit $4; fi
echo "$2:\$1" >> "$work/calls"
if [ "\$1" = stop ]; then rm -f "$work/usr/bin/nfqws2"; fi
if [ "\$1" = start ]; then exit $3; fi
exit 0
EOF
  chmod +x "$1"
}

reset_knobs() {
  APK_SCRIPT=
  PKG_UPGRADE=1
  START_STATUS=0
  ENABLED_STATUS=0
  IPKG_INSTROOT=
  PKG_ROOT=
  OFFLINE=0
  APK_DB=0
  BINARY=0
}

# $1 layout, $2 the init script that layout ships. Runs the postinst. The actions the
# init scripts were asked to perform end up in $work/calls, its exit status in $work/rc
# and its output in $work/out. They are files and not a return value because a command
# substitution would run this in a subshell and take the status with it.
run() {
  : > "$work/calls"
  rm -f "$work/etc/init.d/S51nfqws2" "$work/etc/init.d/nfqws2-keenetic"
  rm -rf "$work/lib" "$work/usr/bin/nfqws2" "$work/tmp/nfqws2_binary" "$work/etc/opkg.conf"
  mkdir -p "$work/tmp/nfqws2_binary"
  make_init "$2" "$1" "$START_STATUS" "$ENABLED_STATUS"
  # postinst removes the marker, so every run starts from a plain upgrade and the
  # interface detection that test-package-upgrade.sh covers stays out of this one.
  echo upgrade > "$work/tmp/nfqws2_install_type"
  if [ "$APK_DB" = 1 ]; then
    mkdir -p "$work/lib/apk/db"
    : > "$work/lib/apk/db/installed"
  fi
  if [ "$BINARY" = 1 ]; then
    printf 'dest offset 0 x86_64\n' > "$work/etc/opkg.conf"
    : > "$work/tmp/nfqws2_binary/nfqws2-x86"
    : > "$work/tmp/nfqws2_binary/nfqws2-x86_64"
  fi
  sed "s#^PKG_LAYOUT=.*#PKG_LAYOUT=$1#" "$work/postinst.sh" > "$work/run.sh"
  rc=0
  # PKG_LAYOUT is not passed: the script assigns it and the sed above rewrites it, so an
  # environment value would be dead. PKG_ROOT is passed so that a PKG_ROOT exported by the
  # shell running the suite cannot decide a case that is not about it.
  env IPKG_INSTROOT="$IPKG_INSTROOT" PKG_ROOT="$PKG_ROOT" APK_SCRIPT="$APK_SCRIPT" \
      PKG_UPGRADE="$PKG_UPGRADE" sh "$work/run.sh" install > "$work/out" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$work/rc"
}

calls() { cat "$work/calls"; }

# $1 what the case is about, $2 the expected service calls, $3 the expected exit status.
# A bare `test` under `set -e` fails silently, which does not say which layout broke.
# The gate is asserted too, because an offline install produces the same empty calls and rc
# 0 as a case that should not have run at all: without this a gate that fired on a live
# install would pass every case here while leaving a real router without a daemon.
expect() {
  got_calls=$(calls)
  got_rc=$(cat "$work/rc")
  if [ "$2" != "$got_calls" ] || [ "$3" != "$got_rc" ]; then
    echo "$1: expected calls [$2] rc [$3], got calls [$got_calls] rc [$got_rc]" >&2
    echo "$1: postinst said: $(cat "$work/out")" >&2
    exit 1
  fi
  if [ "$OFFLINE" = 1 ]; then
    grep -q 'Offline install' "$work/out" || { echo "$1: an offline install said nothing" >&2; exit 1; }
  elif grep -q 'Offline install' "$work/out"; then
    echo "$1: a live install hit the offline gate: $(cat "$work/out")" >&2
    exit 1
  fi
}

# Entware opkg runs postinst by itself: nothing else starts the daemon.
reset_knobs
# PKG_ROOT=/ is what opkg exports on a normal install, so every live case runs with it.
PKG_ROOT=/
run "$ent_layout" "$work/etc/init.d/S51nfqws2"
expect "entware opkg" "$ent_layout:stop
$ent_layout:start" 0

# OpenWrt IPK: default_prerm stopped the old daemon before the files were replaced, and
# default_postinst enables and starts the service after this file. A stop here would run
# stop_service, the firewall cleanup and the snapshot removal a second time, and a start
# here would be a second start.
reset_knobs
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt ipk" "" 0

# OpenWrt APK, on the apk-tools that names its hook: post-install runs default_postinst
# first and inlines this file after it, so that start lands on the binary the previous
# version left (on a fresh install, there is none). The start that takes effect is the
# one here, and the stop before it is the only one after the files were replaced.
reset_knobs
APK_SCRIPT=post-install
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt apk, hook named" "$owrt_layout:stop
$owrt_layout:start" 0

# The same install on the apk-tools that does not export APK_SCRIPT: 2.12.7 through
# 2.16.4 run their hooks with a fixed PATH-only environment, so the database is the only
# clue left and it has to keep working or those installs never start.
reset_knobs
APK_DB=1
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt apk, database only" "$owrt_layout:stop
$owrt_layout:start" 0

# An IPK install on a system that still carries an apk database. opkg exports PKG_ROOT for
# every maintainer script, so that database cannot make this script start the service a
# second time. PKG_ROOT is "/" here, which is also what keeps the offline gate above from
# firing on a normal install.
reset_knobs
APK_DB=1
PKG_ROOT=/
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt ipk, leftover apk database" "" 0

# An upgrade must not switch on a service the user disabled: default_postinst skips the
# start when `enabled` answers no, and neither may this script.
reset_knobs
APK_SCRIPT=post-upgrade
ENABLED_STATUS=1
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt apk, service disabled" "$owrt_layout:stop" 0

# A start that fails is reported: for apk this body is the last thing in post-install, so
# a hidden status would be a successful install with no daemon behind it.
reset_knobs
APK_SCRIPT=post-install
START_STATUS=7
run "$owrt_layout" "$work/etc/init.d/nfqws2-keenetic"
expect "openwrt apk, start fails" "$owrt_layout:stop
$owrt_layout:start" 7

# The multiarch package: the staging directory belongs to the package and lives in the
# sandbox, and the pick reads the architecture from the image's opkg.conf, never from the
# host. A test that left the staging path absolute would run this against the machine it
# runs on and delete a real /opt/tmp/nfqws2_binary.
reset_knobs
PKG_ROOT=/
BINARY=1
run "$ent_layout" "$work/etc/init.d/S51nfqws2"
test -x "$work/usr/bin/nfqws2" || { echo "the binary was not installed" >&2; exit 1; }
test ! -e "$work/tmp/nfqws2_binary" || { echo "the staging directory was left behind" >&2; exit 1; }
grep -q 'Detected arch: x86_64' "$work/out" || { echo "wrong architecture: $(cat "$work/out")" >&2; exit 1; }

# Offline installation: IPKG_INSTROOT is the target root and the machine running the
# script is not the device. Nothing may run: no service call, no detection over the host's
# route, no pick of the host's architecture. The image keeps its conf, its marker and its
# staging directory.
for layout in "$ent_layout" "$owrt_layout"; do
  init="$work/etc/init.d/S51nfqws2"
  if [ "$layout" = "$owrt_layout" ]; then init="$work/etc/init.d/nfqws2-keenetic"; fi
  reset_knobs
  IPKG_INSTROOT="$work/image"
  APK_SCRIPT=post-install
  BINARY=1
  run "$layout" "$init"
  test -z "$(calls)" || { echo "an offline install called the service: $(calls)" >&2; exit 1; }
  test "$(cat "$work/rc")" = 0 || { echo "an offline install exited $(cat "$work/rc")" >&2; exit 1; }
  grep -q 'Offline install' "$work/out" || { echo "an offline install said nothing" >&2; exit 1; }
  test -f "$work/tmp/nfqws2_install_type" || { echo "an offline install removed the marker" >&2; exit 1; }
  test -f "$work/tmp/nfqws2_binary/nfqws2-x86_64" || { echo "an offline install consumed the staging directory" >&2; exit 1; }
  test ! -e "$work/usr/bin/nfqws2" || { echo "an offline install picked a binary" >&2; exit 1; }
done

# The same install with the other offline signal. opkg never sets IPKG_INSTROOT, not even
# for --offline-root or -o, so `opkg -o /mnt/usb install nfqws2-keenetic` on a live router
# would stop the running daemon and consume the live staging directory unless PKG_ROOT is
# honoured too.
reset_knobs
PKG_ROOT=/mnt/usb
OFFLINE=1
APK_SCRIPT=post-install
BINARY=1
run "$ent_layout" "$work/etc/init.d/S51nfqws2"
expect "opkg -o install" "" 0
grep -q 'Offline install' "$work/out" || { echo "opkg -o said nothing" >&2; exit 1; }
test -f "$work/tmp/nfqws2_binary/nfqws2-x86_64" || { echo "opkg -o consumed the staging directory" >&2; exit 1; }
test ! -e "$work/usr/bin/nfqws2" || { echo "opkg -o picked a binary" >&2; exit 1; }

echo "OK: postinst service calls per package format"
