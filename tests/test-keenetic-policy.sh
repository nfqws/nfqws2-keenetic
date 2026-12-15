#!/bin/sh
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$repo/etc/nfqws2/nfqws2.conf"
. "$repo/etc/init.d/common"
RUNFILE="$work/config"
RAW_SOCKET_UID=1234
ISP_INTERFACE=wan
IPV6_ENABLED=1
ndmc_cli() { printf '%s\n' "description = $POLICY_NAME:" 'mark: ffffaaa'; }
iptables() { echo "$*" >> "$work/rules"; }
ip6tables() { iptables "$@"; }

for POLICY_EXCLUDE in 0 1; do
  create_running_config >/dev/null
  case " $(_startup_args) " in *" --raw-socket-uid=1234 "*) ;; *) exit 1 ;; esac
  for family in firewall_iptables firewall_ip6tables; do
    : > "$work/rules"
    (RAW_SOCKET_UID=; "$family")
    first=$(grep -F -- '-A nfqws_post ' "$work/rules" | head -1)
    test "$first" = '-w -t mangle -A nfqws_post -m owner --uid-owner 1234 -j MARK --or-mark 0x40000000'
    grep -q -- '-m mark ! --mark 0x40000000/0x40000000 .* -j NFQUEUE' "$work/rules"
  done
done
RAW_SOCKET_UID=
create_running_config >/dev/null
case " $(_startup_args) " in *' --raw-socket-uid='*) exit 1 ;; esac
: > "$work/rules"
firewall_iptables
! grep -q -- '--uid-owner' "$work/rules" || exit 1
echo 'Keenetic raw socket routing checks passed'
