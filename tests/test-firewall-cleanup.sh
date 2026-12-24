#!/bin/sh
# Model one owned chain, its jump and its contents across retry subshells.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
PIDFILE="$work/pid"
RUNFILE="$work/run"
: > "$CONFFILE"
. "$repo/etc/init.d/common"
IPV6_ENABLED=0

seed() {
  family=$1 test_table=$2 test_chain=$3 fault=$4 failures=$5
  : > "$work/jump"
  : > "$work/rule"
  : > "$work/chain"
  : > "$work/calls"
  : > "$work/faults"
}

mock_table() {
  local tool=$1
  shift
  echo "$tool $*" >> "$work/calls"
  if [ "$tool:$3" != "$family:$test_table" ]; then
    [ "$4" = -S ] && [ -z "${5:-}" ]
    return
  fi
  case "$4" in
    -S)
      echo "-N ${test_chain}_other"
      if [ -f "$work/chain" ]; then echo "-N $test_chain"; fi
      return 0 ;;
    -C|-D) [ "$7" = "$test_chain" ] && [ -f "$work/jump" ] || return 1 ;;
    -F|-X) [ "$5" = "$test_chain" ] && [ -f "$work/chain" ] || return 1 ;;
    *) return 1 ;;
  esac
  if [ "$4" = "$fault" ]; then
    echo "$4" >> "$work/faults"
    [ "$(wc -l < "$work/faults")" -gt "$failures" ] || return 4
  fi
  case "$4" in
    -D) rm "$work/jump" ;;
    -F) rm -f "$work/rule" ;;
    -X) [ ! -f "$work/jump" ] && [ ! -f "$work/rule" ] && rm "$work/chain" ;;
  esac
}
iptables() { mock_table iptables "$@"; }
ip6tables() { mock_table ip6tables "$@"; }
sleep() { :; }

# Only the failed family gets a second cleanup. Missing chains are harmless.
for op in -D -F -X; do
  seed iptables nat nfqws_nat "$op" 1
  firewall_stop || exit 1
  test ! -f "$work/chain" || { echo "NAT chain survived $op failure" >&2; exit 1; }
  test "$(grep -c '^ip6tables .* -F nfqws_post$' "$work/calls")" -eq 1
  firewall_stop || exit 1
done

# Disabled IPv6 uses the existing hook retry budget, without nested retries.
seed ip6tables mangle nfqws_post -D 1
firewall_ip6tables
test ! -f "$work/chain"
test "$(wc -l < "$work/faults")" -eq 2
seed ip6tables mangle nfqws_post -D 5
is_running() { PID_SAVED=123; }
if firewall_ip6tables 123 2>"$work/error"; then exit 1; fi
test "$(wc -l < "$work/faults")" -eq 5
grep -q ip6tables "$work/error"

# An OUTPUT jump can remain, but MARK must be flushed and the daemon stopped.
entware_stop() (
  kill() { echo "$*" > "$work/signal"; }
  . "$repo/etc/init.d/entware-end"
)
for tool in iptables ip6tables; do
  seed "$tool" mangle nfqws_out -D 2
  : > "$PIDFILE"
  : > "$RUNFILE"
  rm -f "$work/signal"
  if entware_stop stop > /dev/null 2>"$work/error"; then exit 1; fi
  grep -q "$tool" "$work/error"
  grep -qx -- '-15 123' "$work/signal"
  test ! -f "$PIDFILE" && test ! -f "$RUNFILE" || exit 1
  test ! -f "$work/rule"
  test "$(wc -l < "$work/faults")" -eq 2
  grep -q '^iptables .* -F nfqws_nat$' "$work/calls"
  grep -q '^ip6tables .* -F nfqws_pre$' "$work/calls"
done

# rc.common ignores stop_service's status and runs service_stopped after procd_kill.
(
  ALL_HELP= ALL_COMMANDS=
  . "$repo/etc/init.d/openwrt-end"
  seed iptables mangle nfqws_pre -X 2
  : > "$RUNFILE"
  stop_service >/dev/null 2>"$work/error" || :
  test ! -f "$RUNFILE"
  if service_stopped; then exit 1; fi
  stop_service >/dev/null
  service_stopped
)

# A startup failure still rolls back both families after a transient cleanup error.
(
  seed iptables mangle nfqws_post -D 1
  firewall_iptables() { return 1; }
  stop() { firewall_stop; }
  if start_firewall 2>/dev/null; then exit 1; fi
  test ! -f "$work/chain"
  test "$(wc -l < "$work/faults")" -eq 2
)

# Unavailable IPv6 must not break IPv4-only systems. A read failure is different.
for code in 3 127 4; do
  ip6tables() { return "$code"; }
  rc=0
  firewall_ip6tables || rc=$?
  if [ "$code" = 4 ]; then test "$rc" -ne 0; else test "$rc" -eq 0; fi
  if IPV6_ENABLED=1 _firewall_stop ip6tables; then exit 1; fi
done
echo 'Firewall cleanup checks passed'
