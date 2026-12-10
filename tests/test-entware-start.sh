#!/bin/sh
# Exercise the Entware command dispatcher with a failing daemon.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
RUNFILE="$work/snapshot"
PIDFILE="$work/missing.pid"
NFQWS_BIN=false

run_service() (
  set +e  # The production dispatcher continues after stop reports a stopped daemon.
  . "$repo/etc/init.d/common"
  ndmc_cli() { :; }
  validate_config() { :; }
  kernel_modules() { :; }
  _startup_args() { :; }
  ip6tables() { return 1; }
  _firewall_start() { echo "$1 $TCP_PORTS"; }
  _firewall_stop() {
    echo "$1 $TCP_PORTS"
    if [ -n "${edit_during_stop:-}" ]; then
      echo "TCP_PORTS=$edit_during_stop" >> "$CONFFILE"
    fi
  }
  . "$repo/etc/init.d/entware-end"
)

cat > "$CONFFILE" <<'EOF'
ISP_INTERFACE=wan
IPV6_ENABLED=0
UDP_PORTS=
POLICY_NAME=
POLICY_EXCLUDE=0
NFQUEUE_NUM=300
EOF

# Each failed launch must still have attempted the current settings.
for port in 443 8443; do
  echo "TCP_PORTS=$port" >> "$CONFFILE"
  if run_service start 2>"$work/error"; then exit 1; fi
  grep -q 'daemon exited with an error' "$work/error"
  test -f "$RUNFILE"
  test "$(run_service firewall_iptables)" = "iptables $port"
done

# Reapply and stop use the previous settings. The start half of restart
# must pick up the edit even when stop finds no running daemon.
echo 'TCP_PORTS=9443' >> "$CONFFILE"
edit_during_stop=10443
if run_service restart >"$work/stop" 2>"$work/error"; then exit 1; fi
grep -qx 'iptables 8443' "$work/stop"
grep -q 'daemon exited with an error' "$work/error"
echo 'TCP_PORTS=11443' >> "$CONFFILE"
test "$(run_service firewall_iptables)" = 'iptables 10443'
rc=0
run_service stop >"$work/stop" 2>"$work/error" || rc=$?
test "$rc" = 1
grep -qx 'iptables 10443' "$work/stop"
test ! -e "$RUNFILE"
echo 'Entware start and restart checks passed'
