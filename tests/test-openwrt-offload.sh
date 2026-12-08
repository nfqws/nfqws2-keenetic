#!/bin/sh
# Exercise the packaged fw4 hook without root or changes to the host firewall.
set -eu
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export PATH="$work:$PATH"
sed -e "s|/var/run/|$work/|g" -e "s|/usr/share/nfqws2/flow-offload.sh|$work/hook|g" \
  "$repo/etc/init.d/openwrt-offload" >hook
printf "#!/bin/sh\nexit 0\n" >fw4; chmod +x fw4
ln -s fw4 flock
sed -e "s|/var/run/|$work/|g" -e "s|/usr/share/nfqws2/flow-offload.sh|$work/hook|g" \
  "$repo/common/ipk/openwrt-prerm" >prerm
sed "s|/usr/share/nfqws2/flow-offload.sh|$work/hook|g" "$repo/etc/uci-defaults/90-nfqws2-offload" >defaults
cat >uci <<'MOCK'
#!/bin/sh
case "$*" in
  '-q get firewall.nfqws2_offload') test -s section && echo include ;;
  '-q get firewall.nfqws2_offload.type') echo script ;;
  '-q get firewall.nfqws2_offload.path') cat path 2>/dev/null ;;
  '-q get firewall.nfqws2_offload.enabled') cat enabled 2>/dev/null ;;
  '-q get firewall.nfqws2_offload.fw4_compatible') echo 1 ;;
  '-q show firewall.nfqws2_offload') cat section 2>/dev/null ;;
  batch)
    test ! -f section || exit 1
    sed -e 's/^set //' -e "/[.].*[.]/s/=\(.*\)/='\1'/" >section
    sed -n "s/^firewall.nfqws2_offload.path='\(.*\)'$/\1/p" section >path ;;
  'changes firewall') [ ! -e fail-changes ] || exit 1; if [ -e pending ]; then echo pending; fi ;;
  'delete firewall.nfqws2_offload') rm section path ;;
  'commit firewall') touch committed ;;
  *) echo "$*" >>unexpected-uci; exit 1 ;;
esac
MOCK
cat >nft <<'MOCK'
#!/bin/sh
touch nft-called
case "$*" in
  '-a list chain inet fw4 forward') [ ! -e fail-read ] && cat forward ;;
  'list tables') cat tables ;;
  'list chain inet fw4 nfqws2_offload') cat chain ;;
  '-f -')
    [ ! -e fail-apply ] || exit 1
    cat >batch
    file=$(sed -n 's/^include "\(.*\)"$/\1/p' batch)
    if [ -n "$file" ]; then cat "$file" >rules; fi ;;
  *) exit 1 ;;
esac
MOCK
chmod +x nft uci
stock='meta l4proto { tcp, udp } flow add @ft # handle 27'
jump='meta l4proto { tcp, udp } jump nfqws2_offload comment "nfqws2-keenetic"'

echo "$stock" >forward
CONFFILE="$work/config"
RUNFILE="$work/nfqws2.conf.run"
PIDFILE="$work/pid"
NFQWS_BIN=nfqws2
ALL_COMMANDS= ALL_HELP=
cp "$repo/etc/nfqws2/nfqws2.conf" "$CONFFILE"
. "$repo/etc/init.d/common"
. "$repo/etc/init.d/openwrt-end"
offload_hook="$work/hook"
ndmc_cli() { :; }
kernel_modules() { :; }
procd_open_instance() { :; }
procd_set_param() { :; }
procd_close_instance() { :; }
system_config() { :; }
_firewall_start() { echo "$TCP_PORTS" >"$1"; }
_firewall_stop() { rm -f "$1"; }
stop() { stop_service; }

FLOW_OFFLOAD_CONTROL=0
start_service
sh -c '. ./hook'
test ! -e nft-called
FLOW_OFFLOAD_CONTROL=1
ISP_INTERFACE='wan ppp+'
IPV6_ENABLED=0 TCP_PORTS=9443 UDP_PORTS=
if (start_service) 2>/dev/null; then exit 1; fi
sh defaults
sh defaults
test ! -e committed
echo 0 >enabled
if (start_service) 2>/dev/null; then exit 1; fi
rm enabled
start_service
grep -Fq "replace rule inet fw4 forward handle 27 $jump" batch
grep -Fq 'meta nfproto ipv4 meta l4proto tcp ct direction original oifname "wan" ct reply proto-src { 9443 } ct original packets <= 64 return' rules
grep -Fq 'ct direction reply iifname "ppp*" ct reply proto-src { 9443 } ct reply packets <= 15 return' rules
if grep -q 'l4proto udp' rules; then exit 1; fi

# A rejected reload must not publish the new snapshot or touch NFQUEUE.
cp "$RUNFILE" before
TCP_PORTS=8443
: >fail-apply
if (start_service) >output 2>&1; then exit 1; fi
if grep -q 'Started NFQWS2' output; then exit 1; fi
cmp before "$RUNFILE"
test "$(cat iptables)" = 9443
rm fail-apply
sh -c '. ./hook'
grep -q 9443 rules

# Fail only the final rename, after nft has accepted the candidate.
cat >mv <<'MOCK'
#!/bin/sh
if [ "$3" = "$PWD/nfqws2.conf.run" ]; then exit 1; fi
PATH=/bin:/usr/bin exec mv "$@"
MOCK
chmod +x mv
if (start_service) 2>/dev/null; then exit 1; fi
rm mv
cmp before "$RUNFILE"
grep -q 9443 rules
test "$(cat iptables)" = 9443
start_service
grep -qx 'TCP_PORTS=8443' "$RUNFILE"
test "$(cat iptables)" = 8443
grep -q 8443 rules

# A repeated fw4 reload uses the new handle and the last accepted settings.
printf 'table inet fw4 {\n chain nfqws2_offload {\n comment "nfqws2-keenetic"\n }\n}\n' >chain
echo "$jump # handle 83" >forward
TCP_PORTS= UDP_PORTS=443 IPV6_ENABLED=1
start_service
grep -q '^flush chain inet fw4 nfqws2_offload' batch
grep -q 'l4proto udp .*ct original packets <= 15 return' rules
if grep -Eq 'nfproto ipv4|l4proto tcp' rules; then exit 1; fi
stop_service
grep -Fq 'replace rule inet fw4 forward handle 83 meta l4proto { tcp, udp } flow add @ft' batch
grep -q '^delete chain inet fw4 nfqws2_offload' batch
test ! -e "$RUNFILE"
rm batch chain
sh -c '. ./hook'
test ! -e batch

# No offload at startup. The next reload can enable it.
: >forward
start_service
test ! -e batch
echo "$stock" >forward
sh -c '. ./hook'
grep -Fq "replace rule inet fw4 forward handle 27 $jump" batch
rm batch
echo 'meta l4proto { tcp, udp } ct original packets >= 128 flow add @ft # handle 27' >forward
sh -c '. ./hook' 2>/dev/null
test ! -e batch
echo "$stock" >forward
echo foreign >chain
if (start_service) 2>/dev/null; then exit 1; fi
test ! -e batch
rm chain
: >fail-read
echo 'table inet fw4' >tables
if (start_service) 2>/dev/null; then exit 1; fi
: >tables
start_service
rm fail-read
echo "$jump # handle 83" >forward
FLOW_OFFLOAD_CONTROL=0
start_service
grep -Fq 'replace rule inet fw4 forward handle 83 meta l4proto { tcp, udp } flow add @ft' batch
rm -f nft-called
sh -c '. ./hook'
test ! -e nft-called
stop_service

# The upstream firewall failure path calls stop after partially installing rules.
FLOW_OFFLOAD_CONTROL=1
if (_firewall_start() { return 1; }; start_service) >output 2>&1; then exit 1; fi
grep -q 'Failed to install NFQWS2 firewall rules' output
test ! -e "$RUNFILE"
grep -Fq 'replace rule inet fw4 forward handle 83 meta l4proto { tcp, udp } flow add @ft' batch
# Registration survives service changes, upgrades and removal from offline roots.
test -f section
test ! -e committed
PKG_UPGRADE=1 sh prerm
IPKG_INSTROOT=/offline sh prerm
PKG_ROOT=/offline sh prerm
touch pending
sh prerm 2>/dev/null
test -f section
rm pending
touch fail-changes
sh prerm 2>/dev/null
rm fail-changes
cp section managed
echo "firewall.nfqws2_offload.enabled='0'" >>section
sh defaults
sh prerm
test -f section
test ! -e committed
cp managed section
sh prerm
test ! -e section
test -f committed
test ! -f unexpected-uci
echo 'OpenWrt offload checks passed'
