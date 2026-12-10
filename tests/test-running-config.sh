#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
export work
live=
trap 'if [ -n "$live" ]; then kill "$live" 2>/dev/null || :; fi; rm -rf "$work"' EXIT
mkdir "$work/run"
cat > "$work/config" <<'CONF'
NFQUEUE_NUM=301
ISP_INTERFACE=wan0
IPV6_ENABLED=0
TCP_PORTS=443
LOG_LEVEL=0
CONF

cat > "$work/stubs" <<'STUBS'
kernel_modules() { :; }
system_config() { :; }
ndmc_cli() { :; }
iptables() { echo "iptables $*" >> "$work/rules"; [ "$4" != -C ]; }
ip6tables() { echo "ip6tables $*" >> "$work/rules"; [ "$4" != -C ]; }
procd_open_instance() { :; }
procd_close_instance() { :; }
procd_set_param() { echo "$*" >> "$work/procd"; }
fake_daemon() { echo "$*" > "$work/daemon-args"; return 1; }
STUBS

for target in entware openwrt; do
  cat "$repo/etc/init.d/$target-start" "$repo/etc/init.d/common" \
      "$work/stubs" "$repo/etc/init.d/$target-end" |
    sed -e 's|^CONFFILE=.*|CONFFILE="$work/config"|' \
        -e 's|^RUNFILE=.*|RUNFILE="$work/run/snapshot"|' \
        -e 's|^PIDFILE=.*|PIDFILE="$work/run/pid"|' \
        -e 's|^NFQWS_BIN=.*|NFQWS_BIN=${TEST_DAEMON:-fake_daemon}|' > "$work/$target"
done

snapshot="$work/run/snapshot"
echo 'NFQUEUE_NUM=300' > "$snapshot"
# rc.common shifts the action out of the positional arguments before sourcing.
sh -c 'initscript=$1; action=$2; shift 2; . "$initscript"; start_service' sh "$work/openwrt" start >/dev/null
grep -q '^command .*--qnum=301 ' "$work/procd"
grep -q '^iptables .*--queue-num 301 ' "$work/rules"
grep -Fxq 'ip6tables -w -t mangle -F nfqws_post' "$work/rules"

# A second Entware start must preserve the live snapshot and leave the rules alone.
echo 'NFQUEUE_NUM=300' > "$snapshot"
cp "$snapshot" "$work/before"
# The child signals when its argv[0] is ready to read, then blocks until stop.
mkfifo "$work/ready" "$work/hold"
sh -c 'echo ready > "$work/ready"; read -r line < "$work/hold"' &
live=$!
read -r ready < "$work/ready"
echo "$live" > "$work/run/pid"
daemon_argv0=$(tr '\0' '\n' < "/proc/$live/cmdline" | head -n 1)
test -n "$daemon_argv0"
: > "$work/rules"
if TEST_DAEMON="$daemon_argv0" sh "$work/entware" start > "$work/out" 2>&1; then exit 1; fi
grep -q 'already running' "$work/out"
cmp "$work/before" "$snapshot"
test ! -s "$work/rules"

TEST_DAEMON="$daemon_argv0" sh "$work/entware" stop >/dev/null
test ! -e "$snapshot"
test ! -e "$work/run/pid"
kill "$live" 2>/dev/null || :
wait "$live" 2>/dev/null || :
live=

# A stop that finds no daemon running must drop the snapshot as well: that branch in
# stop() returns before removing it. The snapshot is the state of the running daemon
# and the standalone firewall_iptables / firewall_ip6tables actions source it, so
# running one after a crash installed rules for a daemon that is gone.
echo 'NFQUEUE_NUM=300' > "$snapshot"
rm -f "$work/run/pid"
if sh "$work/entware" stop > "$work/out" 2>&1; then
  echo 'stop with no daemon must exit non-zero' >&2
  exit 1
fi
test ! -e "$snapshot" || { echo 'stop with no daemon left the snapshot behind' >&2; exit 1; }
# The consequence: a standalone firewall_iptables must use the conf, not the old state.
: > "$work/rules"
sh "$work/entware" firewall_iptables >/dev/null
grep -q -- '--queue-num 301 ' "$work/rules" || {
  echo 'a stale snapshot leaked into the firewall rules' >&2
  exit 1
}

# After a crash, restart must pass the edited queue to the daemon.
cp "$work/before" "$snapshot"
if sh "$work/entware" restart > "$work/out" 2>&1; then exit 1; fi
grep -q -- '--qnum=301 ' "$work/daemon-args"
grep -Fxq 'NFQUEUE_NUM=301' "$snapshot"

# A failed snapshot write must prevent Entware from invoking the daemon.
mv "$work/run" "$work/saved-run"
rm "$work/daemon-args"
if sh "$work/entware" start >/dev/null 2>&1; then exit 1; fi
test ! -e "$work/daemon-args"

if sh "$work/entware" firewall_bogus >/dev/null 2>&1; then
  echo 'an unknown action must exit non-zero' >&2
  exit 1
fi
echo 'Running config snapshot checks passed'
