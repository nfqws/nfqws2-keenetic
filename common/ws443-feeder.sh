#!/bin/sh
# Moves IPv4 marker files written by ws443-feed.lua into ipset ws443.
# Runs as root because nfqws2 drops privileges to the unprivileged nfqws2 user.

PATH=/opt/sbin:/opt/bin:/opt/usr/sbin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin

DIR="${WS443_DIR:-/opt/var/run/ws443}"
PIDFILE="${WS443_PIDFILE:-/opt/var/run/ws443-feeder.pid}"

trap '[ "$(cat "$PIDFILE" 2>/dev/null)" != "$$" ] || rm -f "$PIDFILE"; exit 0' TERM INT
echo "$$" > "$PIDFILE" || exit 1

# One malformed marker must not block retries for the whole batch.
valid_ipv4() {
  local IFS=. octet
  case "$1" in
    *[!0-9.]*|*.|0.0.0.0) return 1 ;;
  esac
  set -- $1
  [ "$#" -eq 4 ] || return 1
  for octet in "$@"; do
    case "$octet" in
      ''|0?*|????*) return 1 ;;
    esac
    [ "$octet" -le 255 ] || return 1
  done
}

while true; do
  set -- "$DIR"/ip_*
  if [ -e "$1" ]; then
    for f in "$@"; do
      ip="${f##*/ip_}"
      valid_ipv4 "$ip" || continue
      if ipset test ws443_exclude "$ip" 2>/dev/null; then
        continue
      fi
      # Rely on the set's default timeout configured by ipset create in S51nfqws2.
      printf 'add ws443 %s\n' "$ip"
    done | ipset -exist restore && rm -f "$@"
  fi
  usleep 200000 2>/dev/null || sleep 1
done
