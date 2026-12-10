#!/bin/sh
# The ndm netfilter hook runs standalone (it does not source the init script), so
# it repeats the is_running checks by hand. Each case here drives the hook as a
# separate process with sandboxed paths, the same way the package tests do.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
TEST_ROOT="$work/root"
mkdir -p "$TEST_ROOT" "$work/bin"

# `sleep` is stubbed: the retry loop would otherwise cost four seconds per failing
# case. External command, so a PATH stub is enough for busybox ash too.
printf '#!/bin/sh\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/sleep"
export PATH="$work/bin:$PATH"

cat > "$TEST_ROOT/S51nfqws2" <<EOF
#!/bin/sh
echo "\$1" >> "$TEST_ROOT/calls"
exit \${INIT_RC:-0}
EOF
chmod +x "$TEST_ROOT/S51nfqws2"

sed -e "s#^PIDFILE=.*#PIDFILE=\"$TEST_ROOT/nfqws2.pid\"#" \
    -e "s#/opt/etc/init.d/S51nfqws2#\"$TEST_ROOT/S51nfqws2\"#" \
    "$repo/etc/ndm/netfilter.d/100-nfqws2.sh" > "$work/hook"

run_hook() {
  # $1 = table, $2 = type
  : > "$TEST_ROOT/calls"
  set +e
  table="$1" type="$2" sh "$work/hook"
  echo $? > "$work/rc"
  set -e
}

calls() { tr '\n' ' ' < "$TEST_ROOT/calls"; }

# No pidfile at all: the service is not running, the hook must stay out of the way.
rm -f "$TEST_ROOT/nfqws2.pid"
run_hook mangle iptables
test "$(cat "$work/rc")" -eq 0
test -z "$(calls)"

# The pidfile is world-writable, so anything can end up in it. It must not reach
# kill as extra arguments, and 0 means "every process in my process group", which
# kill accepts.
for pid in '' 'abc' '7 8' '0' '-1' '0x10'; do
  printf '%s' "$pid" > "$TEST_ROOT/nfqws2.pid"
  run_hook mangle iptables
  test "$(cat "$work/rc")" -eq 0 || { echo "pid '$pid': hook must exit 0" >&2; exit 1; }
  test -z "$(calls)" || { echo "pid '$pid': hook must not install rules" >&2; exit 1; }
done

# The daemon is alive: rules are reapplied, once, for the table ndm rewrote.
printf '%s' "$$" > "$TEST_ROOT/nfqws2.pid"
run_hook mangle iptables
test "$(cat "$work/rc")" -eq 0
test "$(calls)" = 'firewall_iptables '

run_hook nat ip6tables
test "$(cat "$work/rc")" -eq 0
test "$(calls)" = 'firewall_ip6tables '

# Other tables are not ours, and ndm rewrites them constantly.
run_hook filter iptables
test "$(cat "$work/rc")" -eq 0
test -z "$(calls)"

# A failing init script is retried, and the hook exits with its status so ndm can
# see that the repair failed.
INIT_RC=3
export INIT_RC
run_hook mangle iptables
test "$(cat "$work/rc")" -eq 3
test "$(calls)" = 'firewall_iptables firewall_iptables firewall_iptables firewall_iptables firewall_iptables '

echo 'NDM hook checks passed'
