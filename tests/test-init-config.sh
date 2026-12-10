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
ISP_INTERFACE='wan ppp+'
IPV6_ENABLED=1
UDP_PORTS=
POLICY_NAME='Test policy'
POLICY_EXCLUDE=0
NFQUEUE_NUM=300
create_running_config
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
test "$TCP_PORTS" = 443
test "$ISP_INTERFACE" = 'wan ppp+'
test "$POLICY_NAME" = 'Test policy'
test -z "$UDP_PORTS"
remove_running_config
test ! -e "$RUNFILE"
test "$TCP_PORTS" = 8443
printf '%s\n' 'Running config checks passed'

# A non-root status check cannot source the private snapshot. Fail on any read,
# even when the test itself runs as root.
echo 'exit 1' > "$CONFFILE"
echo 'exit 1' > "$RUNFILE"
chmod 600 "$RUNFILE"
(
  set -- status
  . "$repo/etc/init.d/entware-start"
  CONFFILE="$work/config"
  RUNFILE="$work/run/nfqws2.conf.run"
  PIDFILE="$work/missing.pid"
  . "$repo/etc/init.d/common"
  . "$repo/etc/init.d/entware-end"
) > "$work/status"
grep -qx 'Service NFQWS2 is stopped' "$work/status"
