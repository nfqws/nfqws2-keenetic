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

# Reload keeps one PPE jump in FORWARD; stop also cleans up after an edit.
reset_commands
TCP_PORTS_KEEPALIVE=443
_firewall_start iptables || fail 'keepalive start failed'
_firewall_start iptables || fail 'keepalive reapply failed'
if grep -Fq -- '-I PREROUTING -j nfqws_ppe' "$work/commands"; then fail 'unexpected PPE hook in PREROUTING'; fi
test "$(grep -Fc -- '-I FORWARD -j nfqws_ppe_fwd' "$work/commands")" -eq 1
# A partial setup can leave a chain without its jump.
iptables -w -t mangle -D FORWARD -j nfqws_ppe_fwd
: > "$work/commands"
TCP_PORTS_KEEPALIVE=
_firewall_start iptables || fail 'disabling keepalive failed'
grep -Fqx -- '-w -t mangle -X nfqws_ppe_fwd' "$work/commands"
test ! -e "$work/state/iptables:mangle:FORWARD:nfqws_ppe_fwd"
TCP_PORTS_KEEPALIVE=443
_firewall_start iptables || fail 'enabling keepalive again failed'
_firewall_stop iptables || fail 'keepalive stop failed'
test -z "$(ls "$work/state")" || fail 'keepalive jumps survived stop'
TCP_PORTS_KEEPALIVE=

# A failed PPE reload must still reinstall all ordinary TCP and UDP queue rules.
(
  reset_commands
  ISP_INTERFACE='eth0 eth1'
  _firewall_start iptables || fail 'baseline start failed'
  grep -F -- '-j NFQUEUE' "$work/commands" > "$work/normal-queues"

  TCP_PORTS_KEEPALIVE=443
  _firewall_start iptables || fail 'keepalive start failed'
  check_failed_reload() {
    : > "$work/commands"
    if firewall_iptables; then fail 'PPE reload failure was ignored'; fi
    grep -F -- '-j NFQUEUE' "$work/commands" > "$work/reloaded-queues" || fail 'reload left no queue rules'
    cmp "$work/normal-queues" "$work/reloaded-queues" || fail 'reload did not restore the normal queues'
  }
  (
    TCP_PORTS_KEEPALIVE=
    iptables() {
      [ "$*" != '-w -t mangle -D FORWARD -j nfqws_ppe_fwd' ] || return 1
      mock_firewall iptables "$@"
    }
    check_failed_reload
  )
  iptables() {
    case " $* " in *' -A nfqws_ppe_fwd -o eth1 '*) return 1 ;; esac
    mock_firewall iptables "$@"
  }
  check_failed_reload
  test ! -e "$work/state/iptables:mangle:FORWARD:nfqws_ppe_fwd" || fail 'partial PPE rules are still hooked'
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
