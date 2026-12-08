#!/bin/sh
# Replies must be intercepted after reverse NAT, in INPUT/FORWARD.
# iptables is mocked; no root or network needed.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
: > "$CONFFILE"
. "$repo/etc/init.d/common"

ISP_INTERFACE=eth0
POLICY_MARK=
POLICY_EXCLUDE=0
NFQUEUE_NUM=300
TCP_PORTS=80,443
UDP_PORTS=443

# Minimal stateful iptables replacement. Only jumps between built-in chains
# are tracked, which is enough to exercise the add/remove logic.
mock_firewall() {
  # $1 is the firewall command, and it takes part in the key: with shared keys a
  # v4 teardown deletes the state a v6 start created, and a missing v6 teardown
  # becomes invisible.
  cmd=$1
  shift
  printf '%s\n' "$*" >> "$work/commands"

  action=$4
  case "$action" in
    -N)
      return 1
      ;;
    -C|-D|-I|-A)
      ;;
    *)
      return 0
      ;;
  esac

  table=$3
  chain=$5
  target=
  [ "$6" = "-j" ] && target=$7
  [ -n "$target" ] || return 0

  key="$cmd:$table:$chain:$target"
  case "$action" in
    -C)
      test -f "$work/state/$key"
      ;;
    -I|-A)
      : > "$work/state/$key"
      ;;
    -D)
      rm -f "$work/state/$key"
      ;;
  esac
}
iptables() { mock_firewall iptables "$@"; }
ip6tables() { mock_firewall ip6tables "$@"; }

reset_commands() {
  : > "$work/commands"
  rm -rf "$work/state"
  mkdir -p "$work/state"
}

fail() {
  echo "$1" >&2
  exit 1
}

# Replies are queued after reverse NAT, but never in PREROUTING.
reset_commands
_firewall_start iptables || fail 'iptables start failed'
grep -Fq -- "-I INPUT -j $IPT_GROUP_PRE" "$work/commands" || fail 'INPUT jump is missing or not inserted first'
grep -Fq -- "-A FORWARD -j $IPT_GROUP_PRE" "$work/commands" || fail 'FORWARD jump is missing'
if grep -Fq -- "PREROUTING -j $IPT_GROUP_PRE" "$work/commands"; then
  fail 'start must not manage the legacy PREROUTING jump'
fi

# Stop removes jumps from current and legacy chains.
reset_commands
for chain in iptables:mangle:PREROUTING:$IPT_GROUP_PRE iptables:mangle:INPUT:$IPT_GROUP_PRE \
             iptables:mangle:FORWARD:$IPT_GROUP_PRE iptables:mangle:POSTROUTING:$IPT_GROUP_POST \
             iptables:nat:POSTROUTING:$IPT_GROUP_NAT; do
  : > "$work/state/$chain"
done
_firewall_stop iptables
for chain in iptables:mangle:PREROUTING:$IPT_GROUP_PRE iptables:mangle:INPUT:$IPT_GROUP_PRE \
             iptables:mangle:FORWARD:$IPT_GROUP_PRE iptables:mangle:POSTROUTING:$IPT_GROUP_POST \
             iptables:nat:POSTROUTING:$IPT_GROUP_NAT; do
  test ! -f "$work/state/$chain" || fail "jump $chain was not removed"
done

# IPv6 teardown must not depend on IPV6_ENABLED: the flag can change between
# start and stop, and a skipped teardown leaves nfqws_post/nfqws_pre hooked into
# INPUT/FORWARD forever, queueing IPv6 to a daemon that is gone.
reset_commands
IPV6_ENABLED=1
_firewall_start ip6tables || fail 'ip6tables start failed'
test -n "$(ls "$work/state")" || fail 'ip6tables start installed no jumps'
IPV6_ENABLED=0
firewall_stop
test -z "$(ls "$work/state")" || fail 'IPv6 jumps survived a stop with IPV6_ENABLED=0'

printf '%s\n' 'Firewall reply chain checks passed'
