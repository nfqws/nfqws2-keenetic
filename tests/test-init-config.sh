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

# A failed start can leave a snapshot on Entware's persistent /opt.
RUNFILE="$work/snapshot"
PIDFILE="$work/missing.pid"
ISP_INTERFACE="wan'1 ppp+"
POLICY_NAME='Office "West"'
IPV6_ENABLED=1 TCP_PORTS=443 UDP_PORTS= POLICY_EXCLUDE=0 NFQUEUE_NUM=300
ndmc_cli() { :; }
(umask 022; create_running_config)
test "$(ls -l "$RUNFILE" | cut -c2-10)" = rw-r--r--
(umask 077; create_running_config)
test "$(ls -l "$RUNFILE" | cut -c2-10)" = rw-------
echo 'TCP_PORTS=8443' > "$CONFFILE"
(
  action=start
  . "$repo/etc/init.d/common"
  test "$TCP_PORTS" = 8443
)
(
  unset ISP_INTERFACE POLICY_NAME
  action=firewall_iptables
  . "$repo/etc/init.d/common"
  test "$TCP_PORTS" = 443
  test "$ISP_INTERFACE" = "wan'1 ppp+"
  test "$POLICY_NAME" = 'Office "West"'
)
cp "$RUNFILE" "$work/before"
if (mv() { return 1; }; TCP_PORTS=80; create_running_config); then exit 1; fi
cmp "$work/before" "$RUNFILE"
remove_running_config
test ! -e "$RUNFILE"
test "$TCP_PORTS" = 8443
