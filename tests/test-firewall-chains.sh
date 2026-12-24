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

# Firewall reloads must keep one OUTPUT jump and remove it when UID matching is disabled.
reset_commands
RAW_SOCKET_UID=21984
_firewall_start iptables || fail 'owner rules failed'
_firewall_start iptables || fail 'owner rule reload failed'
test "$(grep -Fc -- "-I OUTPUT -j $IPT_GROUP_OUT" "$work/commands")" -eq 1
RAW_SOCKET_UID=
_firewall_start iptables || fail 'fallback firewall failed'
test ! -e "$work/state/iptables:mangle:OUTPUT:$IPT_GROUP_OUT"

# NDM can replace a table after its last write. All installation commands
# succeed, so only a final check can notice the missing POSTROUTING jump.
(
  IPV6_ENABLED=1
  sleep() { :; }
  stop() { echo stop >> "$work/stops"; }
  record_install() {
    echo "$1" >> "$work/attempts"
    mock_firewall "$1" -w -t mangle -A POSTROUTING -j "$IPT_GROUP_POST"
    if [ "$1" = iptables ]; then
      mock_firewall "$1" -w -t nat -A POSTROUTING -j "$IPT_GROUP_NAT"
    fi
  }
  _firewall_start() {
    record_install "$1"
    if [ "$(wc -l < "$work/attempts")" -eq 1 ]; then
      rm -f "$work/state/$lost:"*
    fi
  }
  for lost in iptables:mangle iptables:nat ip6tables:mangle; do
    reset_commands
    : > "$work/attempts"
    "firewall_${lost%:*}" || fail "failed to restore $lost"
    test "$(wc -l < "$work/attempts")" -eq 2 || fail "missed reset of $lost"
  done

  # With IPv6 disabled the absence of the jump is the desired result.
  reset_commands
  record_install ip6tables
  IPV6_ENABLED=0
  firewall_ip6tables || fail 'IPv6 cleanup required a POSTROUTING jump'
  test ! -f "$work/state/ip6tables:mangle:POSTROUTING:$IPT_GROUP_POST"
  IPV6_ENABLED=1

  # IPv4 can disappear while IPv6 is waiting to retry.
  reset_commands
  : > "$work/attempts"
  _firewall_start() {
    record_install "$1"
    if [ "$1" = ip6tables ] && [ "$(grep -cx ip6tables "$work/attempts")" -eq 1 ]; then
      rm -f "$work/state/iptables:mangle:"*
      return 1
    fi
  }
  start_firewall || fail 'failed to restore IPv4 after IPv6 retry'
  test -f "$work/state/iptables:mangle:POSTROUTING:$IPT_GROUP_POST" || fail 'IPv4 lost during IPv6 retry'
  test "$(grep -cx ip6tables "$work/attempts")" -eq 2 || fail 'reapplied healthy IPv6'

  # Permanent loss must exhaust the existing retries and roll back startup.
  : > "$work/attempts"
  _firewall_start() {
    record_install "$1"
    rm -f "$work/state/iptables:nat:"*
  }
  if start_firewall 2>/dev/null; then fail 'permanent NAT loss reported success'; fi
  test "$(wc -l < "$work/attempts")" -eq 5
  test "$(cat "$work/stops")" = stop
)

# Stop removes jumps from current and legacy chains.
reset_commands
for chain in iptables:mangle:OUTPUT:$IPT_GROUP_OUT iptables:mangle:PREROUTING:$IPT_GROUP_PRE iptables:mangle:INPUT:$IPT_GROUP_PRE \
             iptables:mangle:FORWARD:$IPT_GROUP_PRE iptables:mangle:POSTROUTING:$IPT_GROUP_POST \
             iptables:nat:POSTROUTING:$IPT_GROUP_NAT; do
  : > "$work/state/$chain"
done
_firewall_stop iptables
for chain in iptables:mangle:OUTPUT:$IPT_GROUP_OUT iptables:mangle:PREROUTING:$IPT_GROUP_PRE iptables:mangle:INPUT:$IPT_GROUP_PRE \
             iptables:mangle:FORWARD:$IPT_GROUP_PRE iptables:mangle:POSTROUTING:$IPT_GROUP_POST \
             iptables:nat:POSTROUTING:$IPT_GROUP_NAT; do
  test ! -f "$work/state/$chain" || fail "jump $chain was not removed"
done

# A crashed IPv6-enabled run left jumps behind. The next Entware start writes
# an IPv6-disabled snapshot before the daemon fails. Stop must still remove the jumps.
reset_commands
RUNFILE="$work/snapshot"
PIDFILE="$work/pid"
NFQWS_BIN=false
LOG_LEVEL=0
entware_action() (
  set +eu
  . "$repo/etc/init.d/common"
  ndmc_cli() { :; }
  kernel_modules() { :; }
  . "$repo/etc/init.d/entware-end"
)
echo 'IPV6_ENABLED=1' > "$RUNFILE"
entware_action firewall_ip6tables || fail 'failed to install the previous IPv6 rules'
jump="$work/state/ip6tables:mangle:INPUT:$IPT_GROUP_PRE"
test -f "$jump" || fail 'missing IPv6 INPUT jump before start'

echo 'IPV6_ENABLED=0' > "$CONFFILE"
if entware_action start > "$work/start.log" 2>&1; then fail 'daemon failure must fail start'; fi
grep -q 'daemon exited with an error' "$work/start.log" || fail 'start did not reach the daemon'
grep -qx 'IPV6_ENABLED=0' "$RUNFILE" || fail 'failed start did not replace the snapshot'
test -f "$jump" || fail 'expected the previous IPv6 jump to survive the failed start'

entware_action stop >/dev/null 2>&1 || :  # No daemon is running.
test -z "$(ls "$work/state")" || fail 'IPv6 jumps survived stop after a failed start'

# The init command must roll back a partial start on either firewall failure.
start_with_firewall_error() (
  set +eu
  sleep() { :; }
  . "$repo/etc/init.d/common"
  kernel_modules() { :; }
  ndmc_cli() { :; }
  system_config() { :; }
  iptables() { [ "$family:$4:$5" != "ipv4:-A:$IPT_GROUP_POST" ] && mock_firewall iptables "$@"; }
  ip6tables() { [ "$family:$4:$5" != "ipv6:-A:$IPT_GROUP_POST" ] && mock_firewall ip6tables "$@"; }

  if [ "$platform" = entware ]; then
    NFQWS_BIN=fake_daemon
    fake_daemon() { echo 123 > "$PIDFILE"; }
    is_running() { PID_SAVED=123; test -f "$PIDFILE"; }
    kill() { echo "$*" > "$work/signal"; }
    . "$repo/etc/init.d/entware-end"
  else
    . "$repo/etc/init.d/openwrt-end"
    procd_open_instance() { :; }
    procd_set_param() { :; }
    procd_close_instance() { :; }
    stop() { stop_service; }
    start_service
    # rc.common calls procd_close_service even if start_service just returns.
    echo submitted
  fi
)

echo 'IPV6_ENABLED=1' > "$CONFFILE"
for platform in entware openwrt; do
  for family in ipv4 ipv6; do
    reset_commands
    rm -f "$work/signal"
    if start_with_firewall_error start > "$work/start.log" 2>&1; then fail "$platform ignored $family failure"; fi
    grep -q 'Failed to install NFQWS2 firewall rules' "$work/start.log"
    test ! -e "$RUNFILE" && test ! -e "$PIDFILE" || fail 'start left service state behind'
    test -z "$(ls "$work/state")" || fail 'start left firewall jumps behind'
    if [ "$platform" = entware ]; then grep -qx -- '-15 123' "$work/signal"; fi
  done
done

printf '%s\n' 'Firewall reply chain checks passed'
