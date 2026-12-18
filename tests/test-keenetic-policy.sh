#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/nfqws2.conf"
cp "$repo/etc/nfqws2/nfqws2.conf" "$CONFFILE"
echo 'USER=proxy' >> "$CONFFILE"  # Legacy setting must not select the daemon identity.
. "$repo/etc/init.d/common"
RUNFILE="$work/config"
RAW_SOCKET_UID=1234
ISP_INTERFACE=wan
IPV6_ENABLED=1
ndmc_cli() { printf '%s\n' "description = $POLICY_NAME:" 'mark: ffffaaa'; }
iptables() { echo "$*" >> "$work/rules"; [ "$4" != -C ]; }
ip6tables() { iptables "$@"; }

for POLICY_EXCLUDE in 0 1; do
  create_running_config >/dev/null
  for family in firewall_iptables firewall_ip6tables; do
    : > "$work/rules"
    (RAW_SOCKET_UID=; "$family")
    first=$(grep -F -- '-A nfqws_post ' "$work/rules" | head -1)
    test "$first" = '-w -t mangle -A nfqws_post -m owner --uid-owner 1234 -j MARK --or-mark 0x40000000'
    grep -Fxq -- '-w -t mangle -A nfqws_out -m owner --uid-owner 1234 -m mark --mark 0x40000000/0x40000000 -j MARK --set-xmark 0x0/0x40000000' "$work/rules"
    grep -Fxq -- '-w -t mangle -I OUTPUT -j nfqws_out' "$work/rules"
    grep -q -- '-m mark ! --mark 0x40000000/0x40000000 .* -j NFQUEUE' "$work/rules"
  done
done
RAW_SOCKET_UID=
create_running_config >/dev/null
: > "$work/rules"
firewall_iptables
! grep -q -- '--uid-owner' "$work/rules" || exit 1

(
  TCP_PORTS_KEEPALIVE=443
  ndmc_cli() { :; }
  POLICY_NAME=missing
  create_running_config >/dev/null
  TCP_PORTS_KEEPALIVE=
  load_running_config
  test "$TCP_PORTS_KEEPALIVE" = 443
  test -z "$POLICY_MARK"
  : > "$work/rules"
  firewall_iptables
  grep -Fq -- "--ctdir ORIGINAL -m connskip --connskip 2147483647 -j PPE" "$work/rules"
  # Store the literal option value; multiport validates it when installing rules.
  TCP_PORTS_KEEPALIVE='443,"$ports"'
  create_running_config >/dev/null
  TCP_PORTS_KEEPALIVE=
  load_running_config
  test "$TCP_PORTS_KEEPALIVE" = '443,"$ports"'
  echo 'NFQUEUE_NUM=300' > "$RUNFILE"
  load_running_config
  test -z "$TCP_PORTS_KEEPALIVE"
)

# Start with the preferred UID, then exercise conflicts in both passwd files.
export account_root="$work"
fixture_paths() {
  sed -e "s#/opt/etc/passwd#$work/entware#g" -e "s#/etc/passwd#$work/firmware#g" -e "s#/opt/etc/group#$work/entware-groups#g" -e "s#/etc/group#$work/firmware-groups#g" -e "s#/opt/bin/busybox#$work/busybox#g"
}
sed '/^case "\$1" in/,$d' "$repo/etc/init.d/entware-end" | fixture_paths | sed "s#/bin/ndmc#$work/busybox#g" > "$work/lookup"
. "$work/lookup"
sed -n '/^install_raw_socket_user() {/,/^}/p' "$repo/common/ipk/postinst" | fixture_paths > "$work/install"
. "$work/install"

cat > "$work/busybox" <<'EOF'
#!/bin/sh
case "$1 $2" in
  'id -u') awk -F: -v name="$3" '$1 == name { print $3; found=1 } END { exit !found }' "$account_root/entware" ;;
  'id -g') awk -F: -v name="$3" '$1 == name { print $4; found=1 } END { exit !found }' "$account_root/entware" ;;
  'adduser -D')
    [ "$*" = "adduser -D -H -u $5 -s /bin/false nfqws2" ] || exit 1
    echo "nfqws2:x:$5:$5::/:/bin/false" >> "$account_root/entware" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/busybox"
: > "$work/entware-groups"
: > "$work/firmware-groups"
echo 'vpn:x:1:1::/:/bin/false' > "$work/firmware"
echo 'root:x:0:0::/:/bin/sh' > "$work/entware"
install_raw_socket_user
test "$("$work/busybox" id -u nfqws2)" = 21984

# Skip group IDs in either database and primary GIDs without a group entry.
echo 'vpn:x:21984:' > "$work/firmware-groups"
echo 'proxy:x:21983:' > "$work/entware-groups"
echo 'vpn:x:1:21982::/:/bin/false' > "$work/firmware"
: > "$work/entware"
install_raw_socket_user
test "$("$work/busybox" id -g nfqws2)" = 21981
: > "$work/firmware-groups"
: > "$work/entware-groups"
: > "$work/firmware"

# The firmware may use the same name. Only its numeric UID is occupied.
echo 'nfqws2:x:21984:1::/:/bin/false' >> "$work/firmware"
echo 'entware-service:x:21983:1::/:/bin/false' > "$work/entware"
install_raw_socket_user
test "$("$work/busybox" id -u nfqws2)" = 21982

# A later collision does not change accounts, even if a legacy suffix exists.
echo 'another-service:x:21982:1::/:/bin/false' >> "$work/firmware"
echo 'nfqws2-21981:x:21981:1::/:/bin/false' >> "$work/entware"
cp "$work/entware" "$work/before"
install_raw_socket_user
cmp "$work/before" "$work/entware"

(
  PIDFILE="$work/pid"
  NFQWS_BIN=mock_daemon
  mock_daemon() { echo "$*" > "$PIDFILE"; }
  is_running() { test -s "$PIDFILE"; }
  kernel_modules() { :; }
  system_config() { :; }
  start_firewall() { firewall_iptables; }
  for conflict in '--user=nobody' '--uid 65534:65534' '-us=nobody'; do
    if (NFQWS_ARGS_CUSTOM=$conflict; start) > "$work/output" 2> "$work/warning"; then exit 1; fi
    grep -q 'Remove --user/--uid' "$work/warning"
    test ! -e "$PIDFILE"
  done
  : > "$work/rules"
  start > "$work/output" 2> "$work/warning"
  grep -qx 'RAW_SOCKET_UID=21982' "$RUNFILE"
  grep -q -- '--uid=21982:21982' "$PIDFILE"
  grep -q -- '--uid-owner 21982' "$work/rules"

  rm "$PIDFILE"
  : > "$work/entware"
  : > "$work/rules"
  start > "$work/output" 2> "$work/warning"
  grep -q 'using the default socket mark' "$work/warning"
  grep -qx 'Started NFQWS2 service' "$work/output"
  grep -qx 'RAW_SOCKET_UID=' "$RUNFILE"
  grep -q -- '--user=nobody' "$PIDFILE"
  if grep -q -- '--uid=' "$PIDFILE" || grep -q -- '--uid-owner' "$work/rules"; then exit 1; fi
)

# Only the lower endpoint remains free, then the whole range is occupied.
awk 'BEGIN { for (i=21976; i<=21984; i++) print "service-" i ":x:" i ":1::/:/bin/false" }' > "$work/firmware"
: > "$work/entware"
install_raw_socket_user
test "$("$work/busybox" id -u nfqws2)" = 21975
: > "$work/entware"
echo 'last-service:x:21975:1::/:/bin/false' >> "$work/firmware"
if install_raw_socket_user; then exit 1; fi
test ! -s "$work/entware"

# Preserve accounts created by older packages with a different UID.
echo 'nfqws2:x:2:1::/:/bin/false' > "$work/entware"
install_raw_socket_user
test "$("$work/busybox" id -u nfqws2)" = 2
test "$(wc -l < "$work/entware")" -eq 1
echo 'Keenetic raw socket routing checks passed'
