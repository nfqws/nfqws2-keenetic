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
# $CONFFILE.run is the snapshot of the config a running daemon was started with.
# A start must ignore a snapshot left behind by a crashed daemon, otherwise the
# user's edits are overridden for the whole run and written straight back, so
# the edited conf is ignored forever. The rule-repair paths must keep reading it.
printf 'POLICY_MARK=fresh\n' > "$CONFFILE"
printf 'POLICY_MARK=stale\n' > "$CONFFILE.run"
set -- start
. "$repo/etc/init.d/common"
test "$POLICY_MARK" = fresh || { echo 'start must not read the stale snapshot' >&2; exit 1; }
test ! -e "$CONFFILE.run" || { echo 'start must drop the stale snapshot' >&2; exit 1; }

printf 'POLICY_MARK=stale\n' > "$CONFFILE.run"
set -- firewall_iptables
. "$repo/etc/init.d/common"
test "$POLICY_MARK" = stale || { echo 'firewall_iptables must read the snapshot' >&2; exit 1; }

printf '%s\n' 'Config validation checks passed'
