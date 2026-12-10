#!/bin/sh
# procd can call start_service again on reload without an intervening stop.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
RUNFILE="$work/snapshot"
PIDFILE="$work/pid"
NFQWS_BIN=nfqws2
ALL_HELP= ALL_COMMANDS=
: > "$CONFFILE"
. "$repo/etc/init.d/common"
. "$repo/etc/init.d/openwrt-end"

ndmc_cli() { :; }
validate_config() { :; }
kernel_modules() { :; }
system_config() { :; }
procd_open_instance() { :; }
procd_set_param() { :; }
procd_close_instance() { :; }
_startup_args() { :; }
_firewall_start() { echo "$NFQUEUE_NUM" > "$work/$1"; }
_firewall_stop() { rm -f "$work/$1"; }
ip6tables() {
  test "$*" = "-w -t mangle -S $chain" && test -f "$work/ip6tables"
}

ISP_INTERFACE=wan TCP_PORTS=443 UDP_PORTS=443 POLICY_EXCLUDE=0
POLICY_NAME='Office "West'
chain=$IPT_GROUP_POST
IPV6_ENABLED=1 NFQUEUE_NUM=300
(
  load_running_config() { echo 'Unexpected snapshot read during start' >&2; exit 1; }
  start_service
)
test "$(cat "$work/iptables")" = 300
test "$(cat "$work/ip6tables")" = 300

IPV6_ENABLED=0 NFQUEUE_NUM=301
start_service
test "$(cat "$work/iptables")" = 301
test ! -e "$work/ip6tables"

# A previous reload may have left only the incoming chain.
chain=$IPT_GROUP_PRE
: > "$work/ip6tables"
stop_service
test ! -e "$work/iptables"
test ! -e "$work/ip6tables"
test ! -e "$RUNFILE"
echo 'OpenWrt reload checks passed'
