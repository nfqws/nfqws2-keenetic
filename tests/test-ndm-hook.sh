#!/bin/sh
# The pidfile cases of the ndm netfilter hook. Retries, the exit status, the foreign
# table and the absent pidfile are covered by test-firewall-retry.sh; this file only
# adds what that one cannot: the pidfile is a world-writable file, so its *content* has
# to survive before it reaches kill, and a pid that is alive is not necessarily ours.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
TEST_ROOT="$work/root"
mkdir -p "$TEST_ROOT" "$work/bin"

# `sleep` is stubbed: the retry loop would otherwise cost four seconds per failing case.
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

# Drive the hook with the interpreter this test itself runs under: `sh` would always be
# /bin/sh, so starting the suite as `busybox ash tests/test-ndm-hook.sh` would check
# nothing about ash.
SHELL_CMD=$(
  argv0=$(tr '\0' '\n' < "/proc/$$/cmdline" 2>/dev/null | head -n 1)
  case "${argv0##*/}" in
    busybox) printf '%s sh\n' "$argv0" ;;
    sh | ash | dash | bash) printf '%s\n' "$argv0" ;;
    *) printf 'sh\n' ;;
  esac
)

run_hook() {
  # $1 = table, $2 = type
  : > "$TEST_ROOT/calls"
  set +e
  table="$1" type="$2" $SHELL_CMD "$work/hook"
  echo $? > "$work/rc"
  set -e
}

calls() { tr '\n' ' ' < "$TEST_ROOT/calls"; }

# A truncated, padded, empty or shell-metacharacter pid must not reach kill as extra
# arguments, and 0 in particular means "every process in my process group", which kill
# accepts.
for pid in '' 'abc' '7 8' '0' '-1' '0x10' '  '; do
  printf '%s' "$pid" > "$TEST_ROOT/nfqws2.pid"
  run_hook mangle iptables
  test "$(cat "$work/rc")" -eq 0 || { echo "pid '$pid': hook must exit 0" >&2; exit 1; }
  test -z "$(calls)" || { echo "pid '$pid': hook must not install rules" >&2; exit 1; }
done

# The daemon is alive: rules are reapplied, once, for the table ndm rewrote. This shell
# is a live pid, which is all the check on this commit looks at. Checking that the pid
# belongs to nfqws2 comes with the argv[0] comparison, and the case there stages a real
# binary, so a live unrelated process is rejected.
printf '%s' "$$" > "$TEST_ROOT/nfqws2.pid"
run_hook mangle iptables
test "$(cat "$work/rc")" -eq 0
test "$(calls)" = 'firewall_iptables '

# $type picks the firewall function: ndm reports iptables and ip6tables separately.
run_hook nat ip6tables
test "$(cat "$work/rc")" -eq 0
test "$(calls)" = 'firewall_ip6tables '

echo 'NDM hook pidfile checks passed'
