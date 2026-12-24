#!/bin/sh
# Exercise WS443_ENABLED startup args, firewall rules, ipset lifecycle, and
# ws443-feeder.sh filtering without root or network.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Supply the packaged nfqws2 and zapret-lib.lua[.gz] to include Lua checks.
if [ "$#" -gt 0 ]; then
  WRITABLE="$work" "$1" --interpreter --lua-init="@$2" \
    --lua-init="@$repo/common/ws443-feed.lua" --lua-init="@$repo/tests/ws443-feed.lua"
fi

mkdir -p "$work/etc/nfqws2/lists" "$work/etc/nfqws2/lua"
mkdir -p "$work/var/run" "$work/bin" "$work/state"
CONFFILE="$work/etc/nfqws2/nfqws2.conf"
PIDFILE="$work/var/run/nfqws2.pid"
RUNFILE="$work/var/run/nfqws2.conf.run"
: > "$CONFFILE"
cat > "$work/etc/nfqws2/lists/ws443_exclude.list" <<'EOF'
# Private and ISP cache ranges
10.0.0.0/8
5.187.84.0/24
EOF

export USER=root
. "$repo/etc/init.d/common"

fail() {
  echo "$1" >&2
  exit 1
}

assert_line() {
  grep -Fqx -- "$2" "$1" || fail "missing line in $1: $2"
}

assert_no_ws443_args() {
  label=$1
  args=$(_startup_args)
  case " $args " in
    *ws443*|*wssize_fixer*|*--writable=*)
      fail "$label leaked ws443 args: $args"
      ;;
  esac
}

ISP_INTERFACE=eth0
POLICY_NAME=
POLICY_MARK=
POLICY_EXCLUDE=0
NFQUEUE_NUM=300
TCP_PORTS=80,443
UDP_PORTS=443
IPV6_ENABLED=0
NFQWS_BASE_ARGS=
NFQWS_ARGS=
NFQWS_ARGS_QUIC=
NFQWS_ARGS_UDP=
NFQWS_EXTRA_ARGS=
NFQWS_ARGS_IPSET=
NFQWS_ARGS_CUSTOM=
LOG_LEVEL=0
LOG_DEBUG_PATH=

# Startup args stay clean when disabled or when Entware helper files are absent.
WS443_ENABLED=0
assert_no_ws443_args 'WS443_ENABLED=0'

WS443_ENABLED=1
assert_no_ws443_args 'missing helper files'

cp "$repo/common/ws443-feed.lua" "$WS443_LUA"
# Strip the fixed PATH assignment once so the mock bin dir shadows system tools.
sed '/^PATH=/d' "$repo/common/ws443-feeder.sh" > "$WS443_FEEDER"
chmod +x "$WS443_FEEDER"

WS443_DESYNC='--lua-desync=multisplit:pos=1,midsld'
tls_match="--filter-l3=ipv4 --filter-tcp=443 --filter-l7=tls"
tls_match="$tls_match --hostlist-domains=@&() --hostlist=$WS443_LIST"
args_on=$(_startup_args)
for expected in \
  "--writable=$WS443_RUN_DIR" \
  "--lua-init=@$WS443_LUA" \
  "--name=ws443 --filter-l3=ipv4 --filter-tcp=443 --filter-mark=$MARK_WS443" \
  "--lua-desync=wssize_fixer:dir=out:wsize=1:scale=1" \
  "--name=ws443_feed $tls_match" \
  "--ipset-exclude=$WS443_EXCLUDE" \
  "--lua-desync=ws443_feed $WS443_DESYNC --new" \
  "--name=ws443_excl $tls_match"
do
  case " $args_on " in
    *"$expected"*) ;;
    *) fail "missing expected startup fragment: $expected" ;;
  esac
done

for name in ws443_feed ws443_excl; do
  profile=${args_on#*--name="$name" }
  profile=${profile%% --new*}
  for filter in "--hostlist-exclude=$work/etc/nfqws2/lists/exclude.list" \
                "--ipset-exclude=$work/etc/nfqws2/lists/ipset_exclude.list"; do
    case " $profile " in
      *" $filter "*) ;;
      *) fail "$name ignores $filter" ;;
    esac
  done
done
case " $profile " in
  *" --ipset=$WS443_EXCLUDE "*"--ipset-ip=0.0.0.0 "*) ;;
  *) fail 'ws443_excl must not match every IP with an empty list' ;;
esac

# Stateful iptables and ipset mocks for firewall and lifecycle checks.
iptables() {
  printf '%s\n' "$*" >> "$work/ipt_log"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -w) shift ;;
      -t) shift 2 ;;
      -C|-I|-A|-D)
        action="$1"
        chain="$2"
        shift 2
        if [ "$action" = "-I" ]; then
          case "${1:-}" in [0-9]*) shift ;; esac
        fi
        key=$(printf '%s:%s' "$chain" "$*" | cksum)
        key=${key%% *}
        case "$action" in
          -C) test -f "$work/state/$key"; return $? ;;
          -I|-A) : > "$work/state/$key"; return 0 ;;
          -D) rm "$work/state/$key" 2>/dev/null; return $? ;;
        esac
        ;;
      -N) return 1 ;;
      *) shift ;;
    esac
  done
  return 0
}

ipset() {
  printf '%s\n' "$*" >> "$work/ipset_log"
  if [ "${1:-}" = "-exist" ] && [ "${2:-}" = "restore" ]; then
    cat > "$work/ipset_restore"
    return "${restore_status:-0}"
  fi
  return 0
}

WS443_TIMEOUT=86400
global_list="$work/etc/nfqws2/lists/ipset_exclude.list"
printf '%s\n' '::1' '  192.0.2.0/24 # global' > "$global_list"
: > "$work/ipset_log"
_ws443_ensure_ipsets || fail '_ws443_ensure_ipsets failed'
assert_line "$work/ipset_restore" 'create ws443 hash:ip timeout 86400'
assert_line "$work/ipset_restore" 'create ws443_exclude hash:net'
tmp_set="ws443_excl_$$"
assert_line "$work/ipset_restore" "add $tmp_set 10.0.0.0/8"
assert_line "$work/ipset_restore" "add $tmp_set 5.187.84.0/24"
assert_line "$work/ipset_restore" "add $tmp_set 192.0.2.0/24"
if grep -Eq '#|::1' "$work/ipset_restore"; then
  fail 'comments or IPv6 leaked into ipset restore'
fi
: > "$work/ipset_log"
if restore_status=1 _ws443_ensure_ipsets; then fail 'ignored restore failure'; fi
if grep -q '^swap ' "$work/ipset_log"; then fail 'published a partial set'; fi
assert_line "$work/ipset_log" "destroy $tmp_set"
: > "$WS443_EXCLUDE"
: > "$global_list"
: > "$work/ipset_log"
_ws443_ensure_ipsets
assert_line "$work/ipset_log" "swap $tmp_set ws443_exclude"
assert_line "$work/ipset_log" "destroy $tmp_set"
if grep -q '^add ' "$work/ipset_restore"; then fail 'kept stale exclusions'; fi

ndmc_cli() { :; }
create_running_config

fwd_mark="-i br+ -o eth0 -p tcp --dport 443 --syn"
fwd_mark="$fwd_mark -m conntrack ! --ctstatus CONFIRMED"
sets="-m set --match-set ws443 dst -m set ! --match-set ws443_exclude dst"
select_flow="$sets -j CONNMARK --set-xmark $MARK_WS443"
post_match="-A $IPT_GROUP_POST -o eth0 -m mark ! --mark $MARK_PROCESSED"
post_match="$post_match -p tcp --dport 443 -m connmark --mark $MARK_WS443"
post_nfq="$post_match -j NFQUEUE --queue-num 300 --queue-bypass"

: > "$work/ipt_log"
firewall_iptables || fail 'firewall_iptables failed with WS443_ENABLED=1'
grep -Fq -- "$post_nfq" "$work/ipt_log" || fail 'missing ws443 NFQUEUE rule'
assert_line "$work/ipt_log" "-w -t mangle $post_match -j MARK --or-mark 0x10000000"
assert_line "$work/ipt_log" "-w -t mangle -I FORWARD 1 $fwd_mark $select_flow"

: > "$work/ipt_log"
firewall_iptables || fail 'second firewall_iptables failed'
if grep -Fq -- '-I FORWARD 1' "$work/ipt_log"; then
  fail 'firewall_iptables duplicated existing WS443 rule'
fi

: > "$work/ipt_log"
firewall_stop || fail 'firewall_stop failed'
assert_line "$work/ipt_log" "-w -t mangle -D FORWARD $fwd_mark $select_flow"

for mode in 0 1; do
  : > "$work/ipt_log"
  policy='-m mark --mark 0x42/0x0fffffff'
  if [ "$mode" = 1 ]; then policy='-m mark ! --mark 0x42/0x0fffffff'; fi
  POLICY_EXCLUDE=$mode POLICY_MARK=0x42/0x0fffffff _ws443_apply_rules add
  assert_line "$work/ipt_log" "-w -t mangle -I FORWARD 1 $fwd_mark $policy $select_flow"
  POLICY_EXCLUDE=$mode POLICY_MARK=0x42/0x0fffffff _ws443_apply_rules del
done

# ipset preservation on restart, teardown on disable, untouched when inactive.
: > "$work/ipset_log"
WS443_ENABLED=0
printf 'WS443_ENABLED=0\n' > "$RUNFILE"
KEEP_WS443_IPSET=0 _ws443_stop_feeder
if grep -Fq 'destroy ws443' "$work/ipset_log"; then
  fail 'destroyed ws443 ipset when ws443 was never active'
fi

: > "$work/ipset_log"
WS443_ENABLED=1
printf 'WS443_ENABLED=1\n' > "$RUNFILE"
KEEP_WS443_IPSET=1 _ws443_stop_feeder
if grep -Fq 'destroy ws443' "$work/ipset_log"; then
  fail 'destroyed ws443 ipset during KEEP_WS443_IPSET=1 restart'
fi

: > "$work/ipset_log"
WS443_ENABLED=0
printf 'WS443_ENABLED=1\n' > "$RUNFILE"
KEEP_WS443_IPSET=0 _ws443_stop_feeder
assert_line "$work/ipset_log" 'destroy ws443'
assert_line "$work/ipset_log" 'destroy ws443_exclude'

# Real ws443-feeder.sh filtering, batching, marker cleanup, and TERM handling.
mkdir -p "$work/feed"
cat > "$work/bin/ipset" <<EOF
#!/bin/sh
if [ "\$1" = "test" ] && [ "\$2" = "ws443_exclude" ]; then
  [ "\$3" = "5.187.84.17" ] && exit 0
  exit 1
fi
if [ "\$1" = "-exist" ] && [ "\$2" = "restore" ]; then
  cat >> "$work/feeder_restored"
  exit "\${RESTORE_RC:-0}"
fi
exit 0
EOF
cat > "$work/bin/usleep" <<EOF
#!/bin/sh
kill -TERM "\$(cat "$work/feeder.pid")"
EOF
chmod +x "$work/bin/ipset" "$work/bin/usleep"

: > "$work/feeder_restored"
for suffix in 173.194.160.130 5.187.84.17 1.2..3 1.2.3.256 1.2.3.4.5 'bad;rm' ''; do
  : > "$work/feed/ip_$suffix"
done

run_feeder() {
  PATH="$work/bin:$PATH" WS443_DIR="$work/feed" WS443_PIDFILE="$work/feeder.pid" \
    sh "$WS443_FEEDER"
}
RESTORE_RC=1 run_feeder
test -f "$work/feed/ip_173.194.160.130" || fail 'lost marker on ipset failure'
: > "$work/feeder_restored"
run_feeder

test "$(cat "$work/feeder_restored")" = 'add ws443 173.194.160.130' ||
  fail "unexpected feeder restore payload: $(cat "$work/feeder_restored")"
set -- "$work/feed"/ip_*
test ! -e "$1" || fail 'feeder left marker files behind'
test ! -e "$work/feeder.pid" || fail 'feeder did not remove pidfile on TERM'

# Race a restart against the old shell waiting for usleep.
mkdir -p "$WS443_RUN_DIR"
KEEP_WS443_IPSET=1
_ws443_start_feeder
_ws443_feeder_running || fail 'feeder not ready on start'
old_pid=$WS443_PID_SAVED
_ws443_stop_feeder
_ws443_start_feeder
_ws443_feeder_running || fail 'lost feeder on restart'
[ "$old_pid" != "$WS443_PID_SAVED" ] || fail 'old feeder still running'
_ws443_stop_feeder
test ! -e "$WS443_PIDFILE" || fail 'stale feeder pidfile'

printf '%s\n' 'WS443 checks passed'
