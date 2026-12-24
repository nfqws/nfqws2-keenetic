#!/bin/sh
set -eu
script=$PWD/diagnostics/health-check.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mock() {
    while [ "$1" != -o ] && [ "$1" != -O ]; do shift; done
    printf '%s' "$BODY" > "$2"
    case "$tool" in
        wget) echo "  HTTP/1.1 $CODE Test" >&2 ;;
        *) printf '%s' "$CODE" ;;
    esac
    if [ -f once ]; then rm once; return 1; fi
    return "$RC"
}
url=https://example.com/resource
check() (
    wget() { mock "$@"; }
    curl() { mock "$@"; }
    command() {
        if [ "$1" = -v ]; then [ "$2" = "$tool" ]; else return 1; fi
    }
    . "$script"
)
reject() { if check "$@" > result 2>&1; then echo "Unexpected success: $*"; exit 1; fi; }
tool=none
reject "$url"
for tool in wget curl; do
    export BODY='expected normal content with stable marker' CODE=200 RC=0
    check --expect expected --save-baseline base "$url" > result
    grep -qx 'runs=3 failed=0' result
    cp base original
    check --quiet --log log --expect expected --baseline base "$url" > result
    test ! -s result
    grep -q 'runs=3 failed=0' log
    reject --baseline base --expect expected "$url/other"
    reject --save-baseline base "$url"
    touch once
    reject --expect expected --save-baseline base "$url"
    grep -qx 'runs=3 failed=1' result
    cmp original base
    BODY=expected
    reject --baseline base --expect expected "$url"
    grep -q DEGRADED result
    RC=1
    reject "$url"
    grep -q DOWNLOAD_FAILED result
    RC=0 CODE=503
    reject "$url"
    grep -q HTTP_FAILED result
    CODE=200 BODY='other content'
    reject --expect expected --save-baseline base "$url"
    cmp original base
    BODY=''
    reject "$url"
    grep -q EMPTY result
    echo "health-check ($tool): PASS"
done
