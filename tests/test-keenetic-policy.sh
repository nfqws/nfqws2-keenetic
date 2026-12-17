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
# Start with the preferred UID, then exercise conflicts in both passwd files.
export account_root="$work"
fixture_paths() {
  sed -e "s#/opt/etc/passwd#$work/entware#g" -e "s#/etc/passwd#$work/firmware#g" -e "s#/opt/bin/busybox#$work/busybox#g"
}
sed -n '/^raw_socket_uid() {/,/^}/p' "$repo/etc/init.d/entware-end" | fixture_paths > "$work/lookup"
. "$work/lookup"
sed -n '/^install_raw_socket_user() {/,/^}/p' "$repo/common/ipk/postinst" | fixture_paths > "$work/install"
. "$work/install"

cat > "$work/busybox" <<'EOF'
#!/bin/sh
case "$1 $2" in
  'id -u') awk -F: -v name="$3" '$1 == name { print $3; found=1 } END { exit !found }' "$account_root/entware" ;;
  'id -gn') echo nogroup ;;
  'adduser -S') shift 5; uid=$1; shift 5; echo "$1:x:$uid:1::/:/bin/false" >> "$account_root/entware" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$work/busybox"
echo 'vpn:x:1:1::/:/bin/false' > "$work/firmware"
echo 'root:x:0:0::/:/bin/sh' > "$work/entware"
install_raw_socket_user
test "$(raw_socket_uid)" = 21984
echo 'another-service:x:21984:1::/:/bin/false' >> "$work/firmware"
if raw_socket_uid; then exit 1; fi
echo 'nfqws2-21983:x:42:1::/:/bin/false' >> "$work/entware"
echo 'entware-service:x:21982:1::/:/bin/false' >> "$work/entware"
install_raw_socket_user
grep -qx 'nfqws2-21981:x:21981:1::/:/bin/false' "$work/entware"
test "$(raw_socket_uid)" = 21981
cp "$work/entware" "$work/before"
install_raw_socket_user
cmp "$work/before" "$work/entware"

# Preserve accounts created by older packages with a different UID.
echo 'nfqws2:x:2:1::/:/bin/false' > "$work/entware"
install_raw_socket_user
test "$(raw_socket_uid)" = 2
test "$(wc -l < "$work/entware")" -eq 1
echo 'Keenetic raw socket routing checks passed'
