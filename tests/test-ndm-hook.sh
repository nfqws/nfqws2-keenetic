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

# is_running compares /proc/<pid>/cmdline argv0 against NFQWS_BIN, so the daemon
# stand-in must be a binary that reports its own path there: a shebang script reports
# the interpreter, busybox applets report "busybox", and Keenetic /bin/sh is a wrapper
# that rewrites it again. Probe by observation, because the path differs per target
# (Entware keeps sleep in /opt/bin, and the router has no /bin/sleep at all).
find_argv0_binary() {
  for cand in "$@"; do
    [ -x "$cand" ] || continue
    "$cand" 5 >/dev/null 2>&1 &
    probe=$!
    argv0=$(tr '\0' '\n' 2>/dev/null < "/proc/$probe/cmdline" | head -n 1)
    kill "$probe" 2>/dev/null || :
    if [ "$argv0" = "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}
DAEMON=$(find_argv0_binary /usr/bin/sleep /bin/sleep /opt/bin/sleep /sbin/sleep) || {
  echo 'no sleep binary reports its own argv0: cannot run the daemon cases' >&2
  exit 1
}

sed -e "s#^PIDFILE=.*#PIDFILE=\"$TEST_ROOT/nfqws2.pid\"#" \
    -e "s#^NFQWS_BIN=.*#NFQWS_BIN=\"$DAEMON\"#" \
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
# argv0 has to match, so the process is the binary the init script was built with.
"$DAEMON" 30 </dev/null >/dev/null 2>&1 &
LIVE=$!
trap 'kill "$LIVE" 2>/dev/null || :; rm -rf "$work"' EXIT
printf '%s' "$LIVE" > "$TEST_ROOT/nfqws2.pid"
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
