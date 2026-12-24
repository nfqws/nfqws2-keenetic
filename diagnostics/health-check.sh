#!/bin/sh
# Check short HTTP responses from the current host. No daemon or LAN health claim.
set -eu
umask 077
usage() {
    echo 'Usage: health-check.sh [--runs N] [--expect TEXT] [--baseline FILE | --save-baseline FILE] [--quiet --log FILE] URL'
}
die() { echo "$*" >&2; exit 2; }
runs=3 quiet=0 save=0 log= baseline= marker=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --runs) runs=${2:?missing count}; shift ;;
        --expect) marker=${2:?missing text}; shift ;;
        --log) log=${2:?missing log}; shift ;;
        --quiet) quiet=1 ;;
        --baseline|--save-baseline)
            [ -z "$baseline" ] || die 'Specify only one baseline'
            baseline=${2:?missing baseline file}
            if [ "$1" = --save-baseline ]; then save=1; fi
            shift ;;
        --) shift; break ;;
        -*) die "Unknown option: $1" ;;
        *) break ;;
    esac
    shift
done
[ "$#" = 1 ] || { usage >&2; exit 2; }
url=$1
case "$url" in https://*|http://*) ;; *) die 'Expected an HTTP(S) URL' ;; esac
case "$runs" in ''|*[!0-9]*|0*) die 'Invalid run count' ;; esac
[ "$runs" -le 100 ] || die 'Maximum 100 runs'
case "$url$marker" in *'
'*) die 'Use single-line arguments' ;; esac
if [ "$quiet" = 1 ] && [ -z "$log" ]; then die '--quiet requires --log FILE'; fi
if [ -n "$log" ]; then
    [ "$log" != "$baseline" ] || die 'Log and baseline must differ'
    exec 3>>"$log"
fi
report() {
    if [ "$quiet" = 0 ]; then printf '%s\n' "$1"; fi
    if [ -n "$log" ]; then printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >&3; fi
}

ref=0
if [ -n "$baseline" ]; then
    [ -n "$marker" ] || die 'A baseline requires --expect TEXT'
    case "$baseline" in /*) ;; *) baseline=$PWD/$baseline ;; esac
    if [ "$save" = 0 ]; then
        { IFS= read -r saved_url && IFS= read -r saved_marker && IFS= read -r ref; } < "$baseline" || die 'Invalid baseline'
        [ "$saved_url" = "$url" ] && [ "$saved_marker" = "$marker" ] || die 'URL or expected text differs from baseline'
        case "$ref" in ''|0*|*[!0-9]*) die 'Invalid reference size' ;; esac
    fi
fi
if command -v curl >/dev/null; then downloader=curl
elif command -v wget >/dev/null; then downloader=wget
else die 'Install curl or wget with HTTPS support'; fi

work=$(mktemp -d "${TMPDIR:-/tmp}/health.XXXXXX") || exit 2
tmp=
cleanup() {
    rm -rf "$work"
    if [ -n "$tmp" ]; then rm -f "$tmp"; fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
body=$work/body
fetch() {
    if [ "$downloader" = curl ]; then
        curl -q -fsSL --max-time 15 --proto '=http,https' -o "$body" -w '%{http_code}' "$url" 2>"$work/error" || return 1
    else
        wget -S -T 15 -O "$body" "$url" 2>"$work/error" || return 1
        awk '$1 ~ /^HTTP\// { code=$2 } END { print code }' "$work/error"
    fi
}

i=1 failed=0 total=0
while [ "$i" -le "$runs" ]; do
    : > "$body"
    status=OK
    if ! code=$(fetch); then status=DOWNLOAD_FAILED; fi
    bytes=$(wc -c < "$body")
    if [ "$status" = OK ]; then
        case "$code" in
            2[0-9][0-9])
                if [ "$bytes" -eq 0 ]; then status=EMPTY
                elif [ -n "$marker" ] && ! grep -Fq -e "$marker" "$body"; then status=CONTENT_MISMATCH
                elif [ "$((bytes * 2))" -lt "$ref" ]; then status=DEGRADED
                fi ;;
            *) status=HTTP_FAILED ;;
        esac
    fi
    report "run=$i http=${code:-unknown} bytes=$bytes $status"
    if [ "$status" != OK ]; then failed=$((failed + 1)); fi
    total=$((total + bytes))
    i=$((i + 1))
done
report "runs=$runs failed=$failed"
[ "$failed" = 0 ] || exit 1
if [ "$save" = 1 ]; then
    [ ! -d "$baseline" ] || die 'Expected a file for the baseline'
    tmp=$(mktemp "$baseline.XXXXXX")
    printf '%s\n%s\n%s\n' "$url" "$marker" "$((total / runs))" > "$tmp"
    mv "$tmp" "$baseline"
    tmp=
fi
