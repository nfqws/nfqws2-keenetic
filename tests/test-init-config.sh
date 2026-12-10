#!/bin/sh
# Run with sh, dash, or busybox ash.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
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

RUNFILE="$work/snapshot"
ISP_INTERFACE="wan'1 ppp+"
POLICY_NAME='Monitor 27" ($HOME) `West` \'
expected_fields="443|$ISP_INTERFACE|$POLICY_NAME"
IPV6_ENABLED=1 TCP_PORTS=443 UDP_PORTS= POLICY_EXCLUDE=0 NFQUEUE_NUM=300
ndmc_cli() { :; }
(umask 022; create_running_config)
test "$(ls -l "$RUNFILE" | cut -c2-10)" = rw-r--r--
(umask 077; create_running_config)
test "$(ls -l "$RUNFILE" | cut -c2-10)" = rw-------
echo 'TCP_PORTS=8443' > "$CONFFILE"
ISP_INTERFACE=wan2 POLICY_NAME=updated
# A failed launch left port 443 in the snapshot; startup must see the edit.
. "$repo/etc/init.d/common"
test "$TCP_PORTS" = 8443
_firewall_start() { printf '%s\n' "$TCP_PORTS|$ISP_INTERFACE|$POLICY_NAME"; }
test "$(firewall_iptables)" = "$expected_fields"
_firewall_stop() { printf '%s\n' "$1 $TCP_PORTS"; }
IPV6_ENABLED=0
test "$(firewall_stop)" = 'iptables 443
ip6tables 443'
test "$TCP_PORTS" = 8443
cp "$RUNFILE" "$work/before"
if (mv() { return 1; }; TCP_PORTS=80; create_running_config); then exit 1; fi
cmp "$work/before" "$RUNFILE"
remove_running_config
test ! -e "$RUNFILE"
test "$TCP_PORTS" = 8443

# rc.common continues to procd_close_service even if start_service returns 1.
rc=0
(
  ALL_HELP= ALL_COMMANDS=
  . "$repo/etc/init.d/openwrt-end"
  RUNFILE="$work/missing/snapshot"
  start_service || :
  touch "$work/submitted"
) 2>/dev/null || rc=$?
test "$rc" -eq 1
test ! -e "$work/submitted"
