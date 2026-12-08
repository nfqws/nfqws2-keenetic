#!/bin/sh

PIDFILE="/opt/var/run/nfqws2.pid"
NFQWS_BIN="/opt/usr/bin/nfqws2"
# The same two checks as is_running in the init script, in the same order: a
# numeric pidfile (an empty or multiline one would hand kill extra arguments),
# then argv0. kill -0 alone is not enough: it also succeeds for a PID the kernel
# handed to another process after nfqws2 died, and the hook would then reinstall
# rules for a daemon that is gone. With --queue-bypass that reads as a working
# service that filters nothing.
PID=$(cat "$PIDFILE" 2>/dev/null)
case "$PID" in
  ''|*[!0-9]*) exit 0 ;;
esac
ARGV0=$(tr '\0' '\n' 2>/dev/null < "/proc/$PID/cmdline" | head -n 1)
[ "$ARGV0" = "$NFQWS_BIN" ] || exit 0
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
