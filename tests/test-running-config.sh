#!/bin/sh
# $CONFFILE.run is the snapshot of the config the daemon was started with
# (POLICY_MARK comes from live ndm state, not from the conf). The start paths must
# ignore it, the rule repair paths must read it, and nobody may delete it behind a
# running daemon.
#
# Both call shapes are reproduced, because they differ: Entware runs the assembled
# script with the action in $1, while OpenWrt runs it through /etc/rc.common, which
# keeps the action in its own variable and shifts it away before sourcing the script
# (openwrt-24.10 etc/rc.common: `initscript=$1; action=${2:-help}; shift 2`). Inside
# the script $1 is therefore empty on OpenWrt, so a snapshot decision made by $1 at
# source time is Entware only and every OpenWrt subcommand takes the repair branch.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
LIVE=
SLEEPPROG=
trap 'kill "$LIVE" 2>/dev/null || :; rm -rf "$work"' EXIT
CONF="$work/nfqws2.conf"
CONFFILE="$CONF"
SNAP="$work/nfqws2.conf.run"
PIDF="$work/nfqws2.pid"
RULES="$work/rules"
export RULES
mkdir -p "$work/bin"
export PATH="$work/bin:$PATH"

# iptables / ip6tables record their arguments instead of running; everything else
# the start path touches is neutralised the same way. `-C` must report "absent":
# _firewall_stop deletes jumps in a `while -C` loop, and a stub that always succeeds
# never leaves it.
for cmd in iptables ip6tables sysctl lsmod insmod; do
  printf '#!/bin/sh\necho "%s $*" >> "$RULES"\ncase " $* " in *" -C "*) exit 1 ;; esac\nexit 0\n' "$cmd" > "$work/bin/$cmd"
  chmod +x "$work/bin/$cmd"
done

# The fake daemon is a plain `sleep`, and NFQWS_BIN below is set to that binary:
# is_running compares /proc/<pid>/cmdline argv0 against NFQWS_BIN, so the stand-in has
# to report its own path there. A shebang script reports the interpreter, busybox
# applets report "busybox", Keenetic /bin/sh is a wrapper that rewrites it again, and
# the path itself differs per target (Entware keeps sleep in /opt/bin, the router has
# no /bin/sleep at all) - so probe by observation.
find_argv0_binary() {
  for cand in "$@"; do
    [ -x "$cand" ] || continue
    # The child may not have exec'd yet when /proc is read, and then its cmdline is
    # still the shell's. Retry before ruling a candidate out: on a loaded router all
    # of them can miss in one pass, which reports a failure that is not there.
    for try in 1 2 3 4 5; do
      "$cand" 5 >/dev/null 2>&1 &
      probe=$!
      argv0=$(tr '\0' '\n' 2>/dev/null < "/proc/$probe/cmdline" | head -n 1)
      kill "$probe" 2>/dev/null || :
      if [ "$argv0" = "$cand" ]; then
        printf '%s\n' "$cand"
        return 0
      fi
    done
  done
  return 1
}
SLEEPPROG=$(find_argv0_binary /usr/bin/sleep /bin/sleep /opt/bin/sleep /sbin/sleep) || {
  echo 'no sleep binary reports its own argv0: cannot run the daemon cases' >&2
  exit 1
}

start_fake_daemon() {
  # The fds must not stay attached: the fake daemon outlives the case, and an
  # inherited pipe keeps anyone reading the test output waiting for `sleep 60`.
  "$SLEEPPROG" 60 </dev/null >/dev/null 2>&1 &
  LIVE=$!
  printf '%s\n' "$LIVE" > "$PIDF"
}

# kernel_modules() insmod's for real: with the production function the test called
# `modprobe -a -q nfnetlink_queue ...` twice and scanned /lib/modules six times, which
# as root on a router loads modules. The queue assertions do not need it. The override
# has to be defined before the end fragment, whose `case $1` is what calls it.
printf 'kernel_modules() { :; }\n' > "$work/noop"

assemble() {
  # $1 = start fragment, $2 = end fragment, $3 = output
  # The PATH line keeps $PATH literal (the parent already exports the stub dir) and
  # expands $work: a single-quoted sed left the literal "$work" in the generated
  # script, which the child expanded to nothing, so its PATH started at /bin.
  cat "$repo/etc/init.d/$1" "$repo/etc/init.d/common" "$work/noop" "$repo/etc/init.d/$2" |
    sed -e "s#^PATH=.*#PATH=\"$work/bin:\"\$PATH#" \
        -e "s#^CONFFILE=.*#CONFFILE=\"$CONF\"#" \
        -e "s#^PIDFILE=.*#PIDFILE=\"$PIDF\"#" \
        -e "s#^NFQWS_BIN=.*#NFQWS_BIN=\"$SLEEPPROG\"#" > "$3"
}
assemble entware-start entware-end "$work/S51nfqws2"
assemble openwrt-start openwrt-end "$work/nfqws2-keenetic"

base_conf() {
  # $1 = NFQUEUE_NUM the conf should carry
  cat > "$CONF" <<EOF
NFQWS_BASE_ARGS=
NFQWS_ARGS=
NFQWS_ARGS_QUIC=
NFQWS_ARGS_UDP=
NFQWS_EXTRA_ARGS=
NFQWS_ARGS_IPSET=
NFQWS_ARGS_CUSTOM=
USER=nobody
NFQUEUE_NUM=$1
ISP_INTERFACE=eth3
IPV6_ENABLED=0
TCP_PORTS=80
UDP_PORTS=443
POLICY_NAME=
POLICY_EXCLUDE=0
POLICY_MARK=fresh
LOG_LEVEL=0
EOF
}
snapshot() { printf 'NFQUEUE_NUM=%s\nPOLICY_MARK=%s\n' "$1" "$2" > "$SNAP"; }
rules() { cat "$RULES" 2>/dev/null | tr '\n' '|'; }

# Sourcing the init script reads the conf only: a snapshot left behind by a crashed
# daemon must not override the user's edits for the whole run, and
# create_running_config must not write those stale values straight back.
base_conf 301
snapshot 300 stale
set -- start
. "$repo/etc/init.d/common"
test "$POLICY_MARK" = fresh || { echo 'sourcing must read the conf, not the snapshot' >&2; exit 1; }

# The rule repair paths opt in.
load_running_config
test "$POLICY_MARK" = stale || { echo 'load_running_config must read the snapshot' >&2; exit 1; }
test -f "$SNAP" || { echo 'load_running_config must not delete the snapshot' >&2; exit 1; }

# OpenWrt `start`: start_service must build the daemon and the rules from the conf.
# With the snapshot read at source time this got NFQUEUE_NUM from the snapshot, so
# the daemon listened on 300 while the conf said 301.
base_conf 301
snapshot 300 stale
: > "$RULES"
cat > "$work/procd.sh" <<EOF
procd_open_instance() { :; }
procd_set_param() { echo "procd_set_param \$*" >> "$RULES"; }
procd_close_instance() { :; }
EOF
sh -c '. "$1"; initscript="$2"; shift 2; . "$initscript"; start_service' \
  sh "$work/procd.sh" "$work/nfqws2-keenetic" >/dev/null
case "$(rules)" in
  *"--qnum=301"*) ;;
  *) echo "OpenWrt start_service must use the conf queue (got $(rules))" >&2; exit 1 ;;
esac
case "$(rules)" in
  *"--queue-num 301"*) ;;
  *) echo 'OpenWrt start_service must install rules for the conf queue' >&2; exit 1 ;;
esac
case "$(rules)" in
  *300*) echo 'OpenWrt start_service must not read the stale snapshot' >&2; exit 1 ;;
esac

# Entware `firewall_iptables` (the ndm hook path): rules have to match the daemon
# that is running, so here the snapshot is the correct source.
base_conf 301
snapshot 300 stale
: > "$RULES"
sh "$work/S51nfqws2" firewall_iptables >/dev/null
case "$(rules)" in
  *"--queue-num 300"*) ;;
  *) echo "firewall_iptables must use the snapshot queue (got $(rules))" >&2; exit 1 ;;
esac

# A second `start` on a live daemon is refused. Deleting the snapshot at source time,
# before the is_running check, dropped the snapshot the live daemon still depends on:
# the next ndm event rebuilt the rules without POLICY_MARK.
base_conf 301
snapshot 300 stale
: > "$RULES"
rm -f "$PIDF"
start_fake_daemon
rc=0
out=$(sh "$work/S51nfqws2" start 2>&1) || rc=$?
test "$rc" -ne 0 || { echo 'start on a live daemon must fail' >&2; exit 1; }
case "$out" in *'already running'*) ;; *) echo "expected 'already running', got: $out" >&2; exit 1 ;; esac
test -f "$SNAP" || { echo 'a refused start must keep the snapshot' >&2; exit 1; }
grep -q 'POLICY_MARK=stale' "$SNAP" || { echo 'a refused start must not rewrite the snapshot' >&2; exit 1; }
test ! -s "$RULES" || { echo 'a refused start must not install rules' >&2; exit 1; }

# Stopping the live daemon flushes the chains (from the snapshot) and removes it.
: > "$RULES"
sh "$work/S51nfqws2" stop >/dev/null 2>&1
test ! -e "$SNAP" || { echo 'stop must remove the snapshot' >&2; exit 1; }
case "$(rules)" in
  *'-t mangle -F nfqws_post'*) ;;
  *) echo 'stop must flush the chains (got $(rules))' >&2; exit 1 ;;
esac
kill "$LIVE" 2>/dev/null || :
LIVE=

# `restart` after the daemon died: stop returns 1 before remove_running_config when
# nothing is running, and Entware restart then calls start in the same shell. Loading
# the snapshot in firewall_stop leaked the crashed run's NFQUEUE_NUM into that shell, so
# the new daemon got 300 and create_running_config wrote 300 back - from then on the
# edited conf was ignored, with nothing on the box to recover it.
base_conf 301
snapshot 300 stale
rm -f "$PIDF"
: > "$RULES"
sh "$work/S51nfqws2" restart >/dev/null 2>&1 || :
grep -q '^NFQUEUE_NUM=301$' "$SNAP" || {
  echo "restart with a dead daemon must use the conf queue (snapshot: $(tr '\n' ' ' < "$SNAP"))" >&2
  exit 1
}

# A snapshot that cannot be written must stop the start: rules are built from the
# snapshot, so a start past a failed write runs the daemon on the conf's queue and keeps
# the rules on the queue of the snapshot it could not replace (read-only Entware volume,
# full storage). Staged as a directory in the temp file's place with a regular file at
# the snapshot's: the write fails and the rename cannot replace a file with a directory,
# for the root user too (this suite runs as root on a router, so no permission bits),
# and no mv stub is needed (busybox ash resolves mv to its own applet, ignoring PATH).
# A dangling symlink temp path is NOT a usable stand-in: `mv -f symlink file` succeeds
# and moves the link over the snapshot - a destroyed snapshot, not a failed write.
mkdir -p "$work/ro/nfqws2.conf.run.tmp"
printf 'NFQUEUE_NUM=300\nPOLICY_MARK=stale\n' > "$work/ro/nfqws2.conf.run"
CONF="$work/ro/nfqws2.conf"
assemble entware-start entware-end "$work/S51-ro"
base_conf 301
: > "$RULES"
rc=0
out=$(sh "$work/S51-ro" start 2>&1) || rc=$?
test "$rc" -ne 0 || { echo 'start must fail when the snapshot cannot be written' >&2; exit 1; }
case "$out" in
  *'snapshot'*) ;;
  *) echo "start must say why it refused, got: $out" >&2; exit 1 ;;
esac
test ! -s "$RULES" || { echo 'a refused start must not install rules' >&2; exit 1; }
grep -q 'POLICY_MARK=stale' "$work/ro/nfqws2.conf.run" || {
  echo 'a failed snapshot write must not clobber the snapshot the daemon runs on' >&2
  exit 1
}

# The same guard on OpenWrt, assembled while CONF still points at the unwritable tree:
# procd must not be handed an instance whose rules cannot match it.
assemble openwrt-start openwrt-end "$work/nfqws2-keenetic-ro"
: > "$RULES"
rc=0
out=$(sh -c '. "$1"; initscript="$2"; shift 2; . "$initscript"; start_service' \
  sh "$work/procd.sh" "$work/nfqws2-keenetic-ro" 2>&1) || rc=$?
test "$rc" -ne 0 || { echo 'OpenWrt start_service must fail when the snapshot cannot be written' >&2; exit 1; }
case "$out" in
  *'snapshot'*) ;;
  *) echo "OpenWrt start_service must say why it refused, got: $out" >&2; exit 1 ;;
esac
case "$(rules)" in
  *'--qnum='*) echo 'OpenWrt start_service must not define an instance' >&2; exit 1 ;;
esac
CONF="$work/nfqws2.conf"
assemble entware-start entware-end "$work/S51nfqws2"
assemble openwrt-start openwrt-end "$work/nfqws2-keenetic"

# An unexpected action must not be reported as success: the ndm hook calls
# firewall_"$type", so an empty or renamed $type has to come back non-zero rather than
# look like a repair that worked.
rc=0
sh "$work/S51nfqws2" firewall_bogus >/dev/null 2>&1 || rc=$?
test "$rc" -ne 0 || { echo 'an unknown action must exit non-zero' >&2; exit 1; }

# IPv6 switched off between runs, with the chains of the previous run still installed:
# a crash leaves the rules behind and a direct start does not go through stop, so the
# IPv6 installer has to remove them when it decides there is nothing to install.
base_conf 301
sed -i 's/^IPV6_ENABLED=0/IPV6_ENABLED=1/' "$CONF"
rm -f "$SNAP" "$PIDF"
: > "$RULES"
sh "$work/S51nfqws2" firewall_ip6tables >/dev/null
base_conf 301
: > "$RULES"
sh "$work/S51nfqws2" firewall_ip6tables >/dev/null
case "$(rules)" in
  *'ip6tables -w -t mangle -F nfqws_post'*) ;;
  *) echo "IPv6 off must remove the chains of the previous run (got $(rules))" >&2; exit 1 ;;
esac
case "$(rules)" in
  *'ip6tables -w -t mangle -A'*) echo 'IPv6 off must not install rules' >&2; exit 1 ;;
esac

echo 'Running config snapshot checks passed'
