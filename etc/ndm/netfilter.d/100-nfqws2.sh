#!/bin/sh

PIDFILE="/opt/var/run/nfqws2.pid"
# Numeric check, like is_running in the init script: an empty pidfile would hand kill
# extra arguments, and a PID recycled by an unrelated process would make the hook
# install rules for a daemon that is gone. With --queue-bypass that reads as a
# working service that filters nothing.
PID=$(cat "$PIDFILE" 2>/dev/null)
case "$PID" in
  ''|*[!0-9]*) exit 0 ;;
esac
# is_running also rejects a non-positive pid: `kill -0 0` targets every process in
# the current group and succeeds, so a zero pidfile would pass the check below.
if [ "$PID" -le 0 ]; then
  exit 0
fi
kill -0 "$PID" 2>/dev/null || exit 0
if [ "$table" != "mangle" ] && [ "$table" != "nat" ]; then
  exit 0
fi

# $type is `iptables` or `ip6tables`
for attempt in 1 2 3 4 5; do
  /opt/etc/init.d/S51nfqws2 firewall_"$type"
  rc=$?
  [ "$rc" -eq 0 ] && exit 0
  [ "$attempt" -eq 5 ] && break
  sleep 1
done
exit "$rc"
