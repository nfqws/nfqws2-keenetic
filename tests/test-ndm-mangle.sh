#!/bin/sh
# Exercise the packaged Entware entry point without root, a daemon or netfilter.
set -e
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
RUNFILE="$work/active"
: > "$CONFFILE"
. "$repo/etc/init.d/common"
sed '/^case "\$1" in/,$d' "$repo/etc/init.d/entware-end" > "$work/functions"
. "$work/functions"
sed -n '/^case "\$1" in/,$p' "$repo/etc/init.d/entware-end" > "$work/actions"

fail() { echo "$*" >&2; exit 1; }
is_running() { PID_SAVED=$live; [ -n "$live" ]; }
export work failed mode
mkdir "$work/bin"
PATH="$work/bin:$PATH"
cat > "$work/bin/iptables-save" <<'STUB'
#!/bin/sh
[ "$2" != "$failed" ] || exit 1
cat "$work/$2"
STUB
iptables() {
  [ "$4" = -C ] || fail "unexpected write: $*"
  [ "$3" != "$lost" ]
}
cat > "$work/bin/iptables-restore" <<'STUB'
#!/bin/sh
[ "$*" = --noflush ] || exit 1
cat > "$work/batch"
echo restore >> "$work/calls"
[ "$mode" != failure ] || exit 1
cp "$work/full" "$work/mangle"
if [ "$mode" = damage ]; then echo broken > "$work/nat"; fi
[ "$mode" != race ]
STUB
chmod +x "$work/bin/iptables-save" "$work/bin/iptables-restore"
[ "$(command -v iptables-restore)" = "$work/bin/iptables-restore" ] || fail "restore stub missing"
[ "$(command -v iptables-save)" = "$work/bin/iptables-save" ] || fail "save stub missing"
firewall_iptables() { echo "fallback $1" >> "$work/calls"; }
firewall_ip6tables() { echo "v6 $1" >> "$work/calls"; }

empty() {
  {
    echo "*$1"
    echo ':PREROUTING ACCEPT [0:0]'
    echo ':POSTROUTING ACCEPT [0:0]'
    if [ "$1" = mangle ]; then
      echo ':INPUT ACCEPT [0:0]'
      echo ':FORWARD ACCEPT [0:0]'
      echo ':OUTPUT ACCEPT [0:0]'
    fi
    echo COMMIT
  } > "$work/$1"
}

# Generate the reference from the normal per-command installer, independently
# of the batch emitter. All jumps are absent on the initial installation.
seed() (
  empty nat
  empty mangle
  iptables() {
    tab=$3; shift 3
    case "$1" in
      -N) echo ":$2 - [0:0]" ;;
      -I) shift; echo "-A $*" ;;
      -A) echo "$*" ;;
      -C) return 1 ;;
      -F) return 0 ;;
      *) fail "unexpected operation $*" ;;
    esac >> "$work/$tab.rules"
  }
  : > "$work/nat.rules"
  : > "$work/mangle.rules"
  _firewall_start iptables || fail "initial installation"
  for tab in nat mangle; do
    { sed '$d' "$work/$tab"; cat "$work/$tab.rules"; echo COMMIT; } > "$work/tmp"
    mv "$work/tmp" "$work/$tab"
  done
  cp "$work/mangle" "$work/full"
  cp "$work/nat" "$work/fullnat"
  _ndm_remember "$live" || fail "missing startup reference"
)

check() {
  : > "$work/calls"
  (set -- "${2:-firewall_iptables}" 42; . "$work/actions")
  actual=$(tr '\n' ' ' < "$work/calls")
  [ "$actual" = "${1:+$1 }" ] || fail "expected '$1', got '$actual'"
}

live=42 type=iptables table=mangle failed= lost= mode=normal
ISP_INTERFACE='wan0 wan1'
NFQUEUE_NUM=345
echo "NFQUEUE_NUM=$NFQUEUE_NUM" > "$RUNFILE"
for RAW_SOCKET_UID in '' 1234; do
  for POLICY_MARK in '' 0x7/0xff; do
    for POLICY_EXCLUDE in 0 1; do
      TCP_PORTS=80,443 UDP_PORTS=443
      [ -z "$POLICY_MARK" ] || TCP_PORTS=
      [ -z "$RAW_SOCKET_UID" ] || [ -n "$POLICY_MARK" ] || UDP_PORTS=
      seed
      check ''
      empty mangle
      check restore
      # -N rather than a chain declaration prevents flushing a new chain.
      sed -e 's/^:\([^ ]*\) .*/-N \1/' -e 's/^-A INPUT /-I INPUT /' \
          -e 's/^-A OUTPUT /-I OUTPUT /' "$work/mangle.rules" > "$work/expected"
      { echo '*mangle'; cat "$work/expected"; echo COMMIT; } > "$work/transaction"
      cmp "$work/transaction" "$work/batch"
      cmp "$work/fullnat" "$work/nat"
      check ''
    done
  done
done

# Unexpected or incomplete state must still use the normal retry path.
for edit in '/^-A nfqws_post /d' 's/queue-num 345/queue-num 346/' '/^COMMIT/d' \
            's/^-A INPUT -j nfqws_pre/-A INPUT -j RETURN/' ; do
  sed "$edit" "$work/full" > "$work/mangle"
  check 'fallback 42'
done
# Reject moved anchors even if all private rules still match.
sed '/^-A INPUT /i\
-A INPUT -j RETURN
' "$work/full" > "$work/mangle"
check 'fallback 42'
sed '/^-A FORWARD /a\
-A FORWARD -j RETURN
' "$work/full" > "$work/mangle"
check 'fallback 42'
# An unrelated chain should not force a second restore.
sed '/^COMMIT/i\
-A PREROUTING -j RETURN
' "$work/full" > "$work/mangle"
check ''
empty mangle
sed '$d' "$work/mangle" > "$work/tmp"
{ cat "$work/tmp"; echo ':nfqws_pre - [0:0]'; echo COMMIT; } > "$work/mangle"
check 'fallback 42'
empty mangle
empty nat
check 'fallback 42'
cp "$work/fullnat" "$work/nat"
failed=nat; check 'fallback 42'
failed=mangle; check 'fallback 42'; failed=
mode=failure; check 'restore fallback 42'
mode=race; check restore
empty mangle
mode=damage; check 'restore fallback 42'
mode=normal
cp "$work/fullnat" "$work/nat"
lost=nat; check 'fallback 42'; lost=
live=43; check 'fallback 42'; live=42
table=nat; check 'fallback 42'; table=mangle
check 'v6 42' firewall_ip6tables
cp "$work/full" "$work/mangle"
sed '/^COMMIT/d' "$work/fullnat" > "$work/nat"
check 'fallback 42'
cp "$work/fullnat" "$work/nat"
echo 'NFQUEUE_NUM=346' > "$RUNFILE"
check 'fallback 42'
echo 'NFQUEUE_NUM=345' > "$RUNFILE"
rm -f "$RUNFILE.ndm"
check 'fallback 42'
empty mangle
if _ndm_remember "$live"; then fail 'cached reset at startup'; fi
[ ! -f "$RUNFILE.ndm" ] || fail 'left partial reference'
echo 'NDM mangle checks passed'
