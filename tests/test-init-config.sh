#!/bin/sh
# Run with sh, dash, or busybox ash.
set -eu
repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CONFFILE="$work/config"
: > "$CONFFILE"
. "$repo/etc/init.d/common"

reset_args() {
  NFQWS_BASE_ARGS=
  NFQWS_ARGS=
  NFQWS_ARGS_QUIC=
  NFQWS_ARGS_UDP=
  NFQWS_EXTRA_ARGS=
  NFQWS_ARGS_IPSET=
}
reset_args
validate_config
NFQWS_ARGS='--filter-tcp=443
--lua-desync=fake:blob=0x00000000'
validate_config

for name in NFQWS_BASE_ARGS NFQWS_ARGS NFQWS_ARGS_QUIC NFQWS_ARGS_UDP NFQWS_EXTRA_ARGS NFQWS_ARGS_IPSET; do
  reset_args
  # Names come only from the fixed list above.
  eval "$name='--filter-tcp=443
--new'"
  if validate_config > "$work/output" 2> "$work/error"; then
    echo "Accepted forbidden --new in $name" >&2
    exit 1
  fi
  grep -q "Using --new in $name is not allowed" "$work/output"
  test ! -s "$work/error"
done
reset_args
NFQWS_ARGS_CUSTOM='--filter-tcp=80 --new --filter-tcp=443'
validate_config
# _startup_args reads LOG_LEVEL from the conf. A conf installed by an older version
# has no such key, and an unguarded `[ "$LOG_LEVEL" -eq 1 ]` then prints "integer
# expression expected" on every invocation and skips --debug silently.
USER=test
NFQUEUE_NUM=300
ISP_INTERFACE=eth0
LOG_DEBUG_PATH=
reset_args
for level in '' 0 1; do
  LOG_LEVEL=$level
  if ! out=$(_startup_args 2> "$work/args-error"); then
    echo "_startup_args failed for LOG_LEVEL='$level'" >&2
    exit 1
  fi
  # stderr, not a phrase from it: the wording is shell specific ("integer expression
  # expected" in bash, "Illegal number" in dash), and the failing test does not make
  # _startup_args return non-zero, because the status is consumed by the `if` that
  # guards it. Any output on stderr means the comparison ran.
  if [ -s "$work/args-error" ]; then
    echo "LOG_LEVEL='$level' must not reach the -eq test, stderr: $(cat "$work/args-error")" >&2
    exit 1
  fi
done
# stdout is checked on its own, so the two --debug cases do not depend on stderr.
LOG_LEVEL=1
case "$(_startup_args 2>/dev/null)" in
  *--debug=syslog*) ;;
  *) echo 'LOG_LEVEL=1 must add --debug' >&2; exit 1 ;;
esac
LOG_LEVEL=0
case "$(_startup_args 2>/dev/null)" in
  *--debug*) echo 'LOG_LEVEL=0 must not add --debug' >&2; exit 1 ;;
esac

printf '%s\n' 'Config validation checks passed'
