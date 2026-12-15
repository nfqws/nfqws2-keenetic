#!/bin/sh
# Exercise Entware hook retries and rule ownership without changing host routes.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
RUNFILE=$workdir/config
MARK_PROCESSED=0x40000000/0x40000000
sed -e 's|\[ -x /bin/ndmc \]|true|' -e 's|/opt/sbin/ip|mock_ip|g' \
  "$repo/etc/init.d/keenetic-policy" > "$workdir/policy"
. "$workdir/policy"
is_running() { return 0; }
mock_ip() {
  local db="$workdir/kernel$1"
  shift 2 # family, rule
  case $1 in
    show) cat "$db";;
    add|del)
      local action=$1
      shift 2 # action, priority
      local pref=$1
      shift
      local line="$pref: from all $*"
      if [ "$action" = add ]; then
        echo "$line" >> "$db"
      else
        grep -Fxq "$line" "$db" || return 2
        awk -v line="$line" '$0 != line' "$db" > "$db.new" && mv "$db.new" "$db"
      fi;;
  esac
}
cat > "$workdir/base" <<'RULES'
100: from all fwmark 0xffffaaa lookup 4096
101: from all fwmark 0xffffaaa blackhole
102: from all fwmark 0xffffaab lookup 4098
103: from all fwmark 0xffffaab/0xfffffff lookup 4098
104: from 192.0.2.1 fwmark 0xffffaaa lookup 4100
105: from all fwmark 0x4ffffaaa lookup 12
102: from all fwmark 0x4ffffaab iif lo lookup 4098
RULES
POLICY_MARK=0x0ffffaaa/0x0fffffff POLICY_EXCLUDE=0
for family in -4 -6; do
  db="$workdir/kernel$family"
  cp "$workdir/base" "$db"
  policy_routes "$family" apply
  policy_routes "$family" apply
  test "$(wc -l < "$db")" -eq 9
  grep -Fxq '100: from all fwmark 0x4ffffaaa iif lo lookup 4096' "$db"
  grep -Fxq '101: from all fwmark 0x4ffffaaa iif lo blackhole' "$db"
  # NDM changes the table and removes the terminal rule during a reload.
  sed -e '1s/4096/4110/' -e '2d' "$db" > "$db.new" && mv "$db.new" "$db"
  policy_routes "$family" apply
  test "$(wc -l < "$db")" -eq 7
  grep -Fxq '100: from all fwmark 0x4ffffaaa iif lo lookup 4110' "$db"
  POLICY_EXCLUDE=1
  policy_routes "$family" apply
  policy_routes "$family" clear
  sed -e '1s/4096/4110/' -e '2d' "$workdir/base" > "$workdir/expected"
  cmp "$workdir/expected" "$db"
  POLICY_EXCLUDE=0
done
echo 'Keenetic policy routing checks passed'
