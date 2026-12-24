#!/bin/sh
# All firewall commands and sleeps are mocked; no root or network needed.
set -e
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
: > "$CONFFILE"
. "$repo/etc/init.d/common"
ISP_INTERFACE='eth0 eth1'
TCP_PORTS=80,443
UDP_PORTS=443
NFQUEUE_NUM=300

mock_iptables() {
  count=$((count + 1))
  printf '%s\n' "$*" >> "$work/commands"
  [ "$count" -ne "$fail_at" ] || return 1
  # Existing chains and missing jumps are normal, handled by -F and -A.
  case " $* " in *' -N '*|*' -C '*) return 1 ;; esac
  return 0
}
iptables() { mock_iptables "$@"; }
ip6tables() { mock_iptables "$@"; }
for cmd in iptables ip6tables; do
  for POLICY_MARK in '' 0x1/0xff; do
    for POLICY_EXCLUDE in 0 1; do
      count=0 fail_at=0
      : > "$work/commands"
      _firewall_start "$cmd" || { echo "Baseline failed" >&2; exit 1; }
      cp "$work/commands" "$work/baseline"
      index=0
      while IFS= read -r args; do
        index=$((index + 1))
        case " $args " in *' -N '*|*' -C '*) continue ;; esac
        count=0 fail_at=$index
        : > "$work/commands"
        if _firewall_start "$cmd"; then
          echo "Lost error from $cmd $args" >&2
          exit 1
        fi
        # Remaining rules/interfaces must still be attempted.
        cmp "$work/commands" "$work/baseline"
      done < "$work/baseline"
    done
  done
done

printf '%s\n' "$$" > "$work/pid"
# The hook checks argv0 like is_running does, so the fixture has to be a process
# the hook recognises. Read our own argv0 the same way the hook reads the target.
SELF_ARGV0=$(tr '\0' '\n' < "/proc/$$/cmdline" | head -n 1)
sed -e "s|/opt/var/run/nfqws2.pid|$work/pid|" \
    -e 's|/opt/etc/init.d/S51nfqws2|fake_init|' \
    -e "s|NFQWS_BIN=\"/opt/usr/bin/nfqws2\"|NFQWS_BIN=\"$SELF_ARGV0\"|" \
    "$repo/etc/ndm/netfilter.d/100-nfqws2.sh" > "$work/hook"
fake_init() {
  echo "$1" >> "$work/calls"
  . "$repo/etc/init.d/entware-end"
}
record_attempt() {
  echo "$1" >> "$work/attempts"
  [ "$1" = "$cmd" ] || return 0
  [ "$(grep -cx "$cmd" "$work/attempts")" -gt "$failures" ] || return 7
}
_firewall_start() { record_attempt "$1"; }
_firewall_tables_present() { :; }
sleep() { echo "$*" >> "$work/sleeps"; }
stop() { echo stop >> "$work/stops"; }

check_attempts() {
  test "$(grep -cx "$cmd" "$work/attempts")" -eq "$((pauses + 1))"
  test "$(wc -l < "$work/sleeps")" -eq "$pauses"
  test "$(grep -cx 1 "$work/sleeps")" -eq "$pauses"
}

IPV6_ENABLED=1
for cmd in iptables ip6tables; do
  for failures in 0 2 4 5; do
    pauses=$failures
    [ "$pauses" -eq 5 ] && pauses=4

    # Only startup rolls back after the last failure.
    : > "$work/attempts"
    : > "$work/sleeps"
    : > "$work/stops"
    rc=0
    start_firewall 2>"$work/error" || rc=$?
    check_attempts
    if [ "$failures" -eq 5 ]; then
      test "$rc" -eq 1
      test "$(cat "$work/stops")" = stop
    else
      test "$rc" -eq 0
      test ! -s "$work/stops"
      # The other family must be applied exactly once.
      test "$(grep -vcx "$cmd" "$work/attempts")" -eq 1
    fi

    # A single init invocation handles all retries and returns the last error.
    : > "$work/attempts"
    : > "$work/sleeps"
    : > "$work/calls"
    rc=0
    (set +e; table=mangle; type=$cmd; . "$work/hook") 2>"$work/error" || rc=$?
    check_attempts
    test "$(cat "$work/calls")" = "firewall_$cmd"
    test "$(wc -l < "$work/attempts")" -eq "$((pauses + 1))"
    if [ "$failures" -eq 5 ]; then
      test "$rc" -eq 7
      grep -Fq "($cmd)" "$work/error"
    else
      test "$rc" -eq 0
      test ! -s "$work/error"
    fi
  done

  # The startup rollback can remove the pidfile while NDM waits to retry.
  # A replacement daemon also makes the original event obsolete.
  for change in stopped replaced; do
    printf '%s\n' "$$" > "$work/pid"
    : > "$work/attempts"
    : > "$work/sleeps"
    failures=1
    (
      set +e
      sleep() {
        echo "$1" >> "$work/sleeps"
        case "$change" in
          stopped) rm -f "$work/pid" ;;
          replaced) is_running() { PID_SAVED=$(( $$ + 1 )); } ;;
        esac
      }
      table=mangle type=$cmd
      . "$work/hook"
    )
    test "$(cat "$work/sleeps")" = 1
    test "$(cat "$work/attempts")" = "$cmd" || {
      echo "NDM retried $cmd after daemon was $change" >&2
      exit 1
    }
  done
done

# An IPv6 reload with IPv6 disabled retries cleanup, never installation.
IPV6_ENABLED=0
cmd=ip6tables failures=1 pauses=1
: > "$work/attempts"
: > "$work/sleeps"
_firewall_stop() { record_attempt "$1"; }
_firewall_start() { echo unexpected >> "$work/attempts"; return 1; }
firewall_ip6tables
check_attempts
test "$(wc -l < "$work/attempts")" -eq 2

: > "$work/calls"
run_skipped_hook() (
  set +e
  table=$1 type=iptables
  cat() { echo "$*" >> "$work/pid-reads"; command cat "$@"; }
  . "$work/hook"
)
run_skipped_hook filter
rm "$work/pid"
run_skipped_hook mangle
test ! -s "$work/pid-reads"
test ! -s "$work/calls"
# A live PID that is not nfqws2 (the kernel recycled it after the daemon died)
# must not make the hook install rules. kill -0 alone cannot tell the difference.
printf '%s\n' "$$" > "$work/pid"
sed -e "s|/opt/var/run/nfqws2.pid|$work/pid|" \
    -e 's|/opt/etc/init.d/S51nfqws2|fake_init|' \
    "$repo/etc/ndm/netfilter.d/100-nfqws2.sh" > "$work/hook-foreign"
: > "$work/calls"
(set +e; table=mangle; type=iptables; . "$work/hook-foreign")
test ! -s "$work/calls"
echo 'Firewall error propagation and retry checks passed'
