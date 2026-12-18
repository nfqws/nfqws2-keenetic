#!/bin/sh
# Empty TCP_PORTS/UDP_PORTS must disable the corresponding rules.
# iptables is mocked; no root or network needed.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
: > "$CONFFILE"
. "$repo/etc/init.d/common"

ISP_INTERFACE=eth0
POLICY_MARK=
POLICY_EXCLUDE=0
NFQUEUE_NUM=300

mock_iptables() {
  printf '%s\n' "$*" >> "$work/commands"
  # -N fails when the chain already exists; -C fails when a jump is absent.
  case " $* " in
    *' -N '*|*' -C '*) return 1 ;;
  esac
  return 0
}
iptables() { mock_iptables "$@"; }
ip6tables() { mock_iptables "$@"; }

reset_commands() {
  : > "$work/commands"
}

fail() {
  echo "$1" >&2
  exit 1
}

check_start() {
  reset_commands
  _firewall_start iptables || fail 'iptables start failed'
}

# Baseline: both protocols get rules.
TCP_PORTS=80,443
UDP_PORTS=443
check_start
grep -Fq -- '-p udp -m multiport --dports 443' "$work/commands" || fail 'UDP outgoing rule is missing'
grep -Fq -- '-p tcp -m multiport --dports 80,443' "$work/commands" || fail 'TCP outgoing rule is missing'

# UDP disabled: only TCP rules are generated.
TCP_PORTS=80,443
UDP_PORTS=''
check_start
if grep -Fq -- '-p udp' "$work/commands"; then
  fail 'empty UDP_PORTS still creates UDP rules'
fi
grep -Fq -- '-p tcp -m multiport --dports 80,443' "$work/commands" || fail 'TCP rules were lost with UDP disabled'

# TCP disabled: only UDP rules are generated.
TCP_PORTS=''
UDP_PORTS=443
check_start
if grep -Fq -- '-p tcp' "$work/commands"; then
  fail 'empty TCP_PORTS still creates TCP rules'
fi
grep -Fq -- '-p udp -m multiport --dports 443' "$work/commands" || fail 'UDP rules were lost with TCP disabled'

# Both disabled: no port-based rules at all.
TCP_PORTS=''
UDP_PORTS=''
check_start
if grep -Fq -e '-p udp' -e '-p tcp' -e '--dports' -e '--sports' "$work/commands"; then
  fail 'rules were created with both port lists empty'
fi

if grep -Fq -- '-j PPE' "$work/commands"; then fail 'keepalive active by default'; fi

TCP_PORTS=443
TCP_PORTS_KEEPALIVE=443,8443
POLICY_MARK=0x123/0x0fffffff
for POLICY_EXCLUDE in 0 1; do
  check_start
  match="--mark $POLICY_MARK"
  if [ "$POLICY_EXCLUDE" = 1 ]; then match="! $match"; fi
  grep -Fq -- "--ctdir ORIGINAL -m mark $match -j CONNMARK --set-xmark $MARK_KEEPALIVE" "$work/commands"
  grep -Fq -- "--sports 443,8443 -m connmark --mark $MARK_KEEPALIVE -m conntrack --ctdir REPLY -m connskip" "$work/commands"
  grep -Fq -- "--dports 443,8443 -m connmark --mark $MARK_KEEPALIVE -m conntrack --ctdir ORIGINAL -j NFQUEUE --queue-num 300" "$work/commands"
done
reset_commands
_firewall_start ip6tables || fail 'IPv6 firewall start failed'
if grep -Fq -- "$MARK_KEEPALIVE" "$work/commands"; then fail 'IPv4 keepalive affected IPv6'; fi

printf '%s\n' 'Firewall port checks passed'
