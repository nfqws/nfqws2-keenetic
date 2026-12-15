#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Load the Entware functions without dispatching a service action.
sed '/^case "\$1" in/,$d; s|/opt/sbin/ip|mock_ip|g' "$repo/etc/init.d/entware-end" > "$work/init"
. "$work/init"
RUNFILE=$work/config
MARK_PROCESSED=0x40000000/0x40000000
IPV6_ENABLED=1
mock_ip() {
  echo "$*" >> "$work/calls"
  case $3 in
    show) cat "$work/base$1" "$work/added$1";;
    add) echo "$5: from all fwmark $7 iif lo ${10} ${11:-}" >> "$work/added$1";;
    del) sed -i "/^$5: from all fwmark $7 iif lo /d" "$work/added$1";;
  esac
}
POLICY_EXCLUDE=1 POLICY_MARK=0x0ffffaaa/0x0fffffff
add_policy_routes
POLICY_EXCLUDE=0 POLICY_MARK=
add_policy_routes
test ! -e "$work/calls"

cat > "$work/base-4" <<'RULES'
100: from all fwmark 0xffffaaa lookup 4096
101: from all fwmark 0xffffaaa blackhole
102: from all fwmark 0xffffaab lookup 4098
RULES
cat > "$work/base-6" <<'RULES'
120: from all fwmark 0xffffaaa lookup 4102
120: from all fwmark 0x4ffffaaa iif lo lookup 4102
RULES
: > "$work/added-4"
: > "$work/added-6"
POLICY_MARK=0x0ffffaaa/0x0fffffff
add_policy_routes
grep -Fxq -- '-4 rule add pref 100 fwmark 0x4ffffaaa iif lo lookup 4096' "$work/calls"
grep -Fxq -- '-4 rule add pref 101 fwmark 0x4ffffaaa iif lo blackhole' "$work/calls"
test "$(grep -c ' rule add ' "$work/calls")" = 2
add_policy_routes
test "$(grep -c ' rule add ' "$work/calls")" = 2
remove_policy_routes
test ! -s "$work/added-4"
test ! -e "$RUNFILE.routes"
test "$(grep -c ' rule del ' "$work/calls")" = 2
echo 'Selected Keenetic policy routing checks passed'
