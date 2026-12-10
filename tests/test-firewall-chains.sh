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

  key="$table:$chain:$target"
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
iptables() { mock_firewall "$@"; }
ip6tables() { mock_firewall "$@"; }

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
for chain in mangle:PREROUTING:$IPT_GROUP_PRE mangle:INPUT:$IPT_GROUP_PRE \
             mangle:FORWARD:$IPT_GROUP_PRE mangle:POSTROUTING:$IPT_GROUP_POST \
             nat:POSTROUTING:$IPT_GROUP_NAT; do
  : > "$work/state/$chain"
done
_firewall_stop iptables
for chain in mangle:PREROUTING:$IPT_GROUP_PRE mangle:INPUT:$IPT_GROUP_PRE \
             mangle:FORWARD:$IPT_GROUP_PRE mangle:POSTROUTING:$IPT_GROUP_POST \
             nat:POSTROUTING:$IPT_GROUP_NAT; do
  test ! -f "$work/state/$chain" || fail "jump $chain was not removed"
done

# A disabled IPv6 hook must retry if cleanup left a chain or listing failed.
IPV6_ENABLED=0
ip6tables() {
  [ "$4" = -S ] || return 1
  printf '%s\n' "$remaining"
  return "$list_status"
}
list_status=0
remaining="-N ${IPT_GROUP_PRE}_other"
firewall_ip6tables || fail 'unrelated chain blocked IPv6 cleanup'
for chain in "$IPT_GROUP_POST" "$IPT_GROUP_PRE"; do
  remaining="-N $chain"
  if firewall_ip6tables; then fail "leftover $chain was ignored"; fi
done
remaining=
list_status=4
rc=0
firewall_ip6tables || rc=$?
test "$rc" -eq 4 || fail 'IPv6 firewall listing error was lost'

printf '%s\n' 'Firewall reply chain checks passed'
