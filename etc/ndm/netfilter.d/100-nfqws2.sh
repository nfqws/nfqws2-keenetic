#!/bin/sh

PATH=/opt/sbin:/opt/bin:/opt/usr/sbin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin

PIDFILE="/opt/var/run/nfqws2.pid"
NFQWS_BIN="/opt/usr/bin/nfqws2"
if [ "$table" != "mangle" ] && [ "$table" != "nat" ]; then
  exit 0
fi
[ -f "$PIDFILE" ] || exit 0
PID=$(cat "$PIDFILE" 2>/dev/null)
case "$PID" in
  ''|*[!0-9]*) exit 0 ;;
esac
ARGV0=$(tr '\0' '\n' 2>/dev/null < "/proc/$PID/cmdline" | head -n 1)
[ "$ARGV0" = "$NFQWS_BIN" ] || exit 0

# $type is `iptables` or `ip6tables`
for attempt in 1 2 3 4 5; do
  /opt/etc/init.d/S51nfqws2 firewall_"$type" "$PID"
  rc=$?
  [ "$rc" -eq 0 ] && exit 0
  [ "$attempt" -eq 5 ] || sleep 1
  [ "$(cat "$PIDFILE" 2>/dev/null)" = "$PID" ] || exit "$rc"
done
echo "Failed to restore nfqws2 rules for $type, stopping the service" >&2
/opt/etc/init.d/S51nfqws2 stop "$PID"
exit "$rc"
