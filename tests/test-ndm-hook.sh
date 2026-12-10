#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
hook="$repo/etc/ndm/netfilter.d/100-nfqws2.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/empty-bin"

for var in NFQWS_BIN PIDFILE; do
  setting=$(grep "^$var=" "$repo/etc/init.d/entware-start")
  grep -Fxq "$setting" "$hook" || { echo "$var differs from the init script" >&2; exit 1; }
done

# Use the live test shell as the process named by the pidfile.
daemon_argv0=$(tr '\0' '\n' < "/proc/$$/cmdline" | head -n 1)
test -n "$daemon_argv0"
sed -e 's|^PIDFILE=.*|PIDFILE="$work/pid"|' \
    -e 's|^NFQWS_BIN=.*|NFQWS_BIN="$daemon_argv0"|' \
    -e 's|/opt/etc/init.d/S51nfqws2|record_call|' "$hook" > "$work/hook"

record_call() {
  printf '%s\n' "$1" >> "$work/calls"
  printf '%s\n' "$PATH" > "$work/hook-path"
}
run_hook() (
  set +eu
  PATH="$work/empty-bin"
  table=nat type=ip6tables
  . "$work/hook"
)

: > "$work/calls"
for pid in '' 'abc' '7 8' '0' '-1' '0x10'; do
  printf '%s\n' "$pid" > "$work/pid"
  run_hook
  test ! -s "$work/calls" || { echo "unexpected firewall call for pid '$pid'" >&2; exit 1; }
done

printf '%s\n' "$$" > "$work/pid"
run_hook
test "$(cat "$work/calls")" = firewall_ip6tables || {
  echo 'hook did not restore IPv6 rules with a restricted PATH' >&2
  exit 1
}
case ":$(cat "$work/hook-path"):" in
  *:/opt/bin:*) ;;
  *) echo 'hook PATH is missing /opt/bin' >&2; exit 1 ;;
esac
echo 'NDM hook checks passed'
