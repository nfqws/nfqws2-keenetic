#!/bin/sh
# Run with sh, dash, or busybox ash.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
RUNFILE="$work/run/nfqws2.conf.run"
: > "$CONFFILE"
. "$repo/etc/init.d/common"

reset_args() {
  NFQWS_BASE_ARGS=
  NFQWS_ARGS=
  NFQWS_ARGS_QUIC=
  NFQWS_ARGS_UDP=
  NFQWS_EXTRA_ARGS=
  NFQWS_ARGS_IPSET=
}
reset_args
validate_config
NFQWS_ARGS='--filter-tcp=443
--lua-desync=fake:blob=0x00000000'
validate_config

for name in NFQWS_BASE_ARGS NFQWS_ARGS NFQWS_ARGS_QUIC NFQWS_ARGS_UDP NFQWS_EXTRA_ARGS NFQWS_ARGS_IPSET; do
  reset_args
  # Names come only from the fixed list above.
  eval "$name='--filter-tcp=443
--new'"
  if validate_config > "$work/output" 2> "$work/error"; then
    echo "Accepted forbidden --new in $name" >&2
    exit 1
  fi
  grep -q "Using --new in $name is not allowed" "$work/output"
  test ! -s "$work/error"
done
reset_args
NFQWS_ARGS_CUSTOM='--filter-tcp=80 --new --filter-tcp=443'
validate_config
printf '%s\n' 'Config validation checks passed'

# The running service keeps its original firewall settings until stopped.
mkdir "$work/run"
echo 'TCP_PORTS=443' > "$CONFFILE"
echo 'TCP_PORTS=80' > "$CONFFILE.run"
. "$repo/etc/init.d/common"
test "$TCP_PORTS" = 443
ndmc_cli() { :; }
expected_iface="wan'1 ppp+ \"\$(touch '$work/expanded')\" \\$"
ISP_INTERFACE="$expected_iface"
IPV6_ENABLED=1
UDP_PORTS=
POLICY_NAME='Office "West'
POLICY_EXCLUDE=0
NFQUEUE_NUM=300
# Match the read permissions of a regular file under the caller's umask.
# Only the owner may write a snapshot sourced by the init script.
for mask in 022 027 077 002; do
  (umask "$mask"; create_running_config)
  case "$mask" in
    022|002) expected=rw-r--r-- ;;
    027) expected=rw-r----- ;;
    077) expected=rw------- ;;
  esac
  test "$(ls -l "$RUNFILE" | cut -c2-10)" = "$expected"
done
test ! -e "$CONFFILE.run"
# A failed replacement must leave the previous snapshot readable.
if (mv() { return 1; }; TCP_PORTS=80; create_running_config); then
  echo 'Ignored a failed snapshot replacement' >&2
  exit 1
fi
test "$(ls -A "$work/run")" = nfqws2.conf.run

echo 'TCP_PORTS=8443' > "$CONFFILE"
unset ISP_INTERFACE POLICY_NAME UDP_PORTS
. "$repo/etc/init.d/common"
_firewall_start() {
  test "$TCP_PORTS" = 443
  test "$ISP_INTERFACE" = "$expected_iface"
  test -z "${POLICY_NAME+x}"
  test -z "$UDP_PORTS"
}
firewall_iptables
firewall_ip6tables
test ! -e "$work/expanded"
test "$TCP_PORTS" = 8443
# restart must pick up edits saved while stop was removing firewall rules.
echo 'TCP_PORTS=9443' > "$CONFFILE"
remove_running_config
test ! -e "$RUNFILE"
test "$TCP_PORTS" = 9443
printf '%s\n' 'Running config checks passed'
