#!/bin/sh
# Review auto.list. Only literal names in an explicit rules file may be removed.
set -eu
umask 077

usage() {
    echo 'Usage: auto-janitor.sh [-f FILE] [--rules FILE] [--record] [--apply]'
}
die() { echo "$*" >&2; exit 1; }
list=/etc/nfqws2/lists/auto.list
if [ -d /opt/etc/nfqws2 ]; then list=/opt/etc/nfqws2/lists/auto.list; fi
apply=0 record=0 rules=
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -f|--file) list=${2:?missing file}; shift ;;
        --rules) rules=${2:?missing rules}; shift ;;
        --record) record=1 ;;
        --apply) apply=1 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
case "$list" in /*) ;; *) list=$PWD/$list ;; esac
[ -f "$list" ] && [ ! -L "$list" ] || die "Expected a regular list: $list"
[ "$apply" = 0 ] || [ -n "$rules" ] || die '--apply requires --rules FILE'
[ "$apply" = 0 ] || [ "$record" = 0 ] || die 'Use --record and --apply separately'
if [ -n "$rules" ]; then
    case "$rules" in /*) ;; *) rules=$PWD/$rules ;; esac
    [ -f "$rules" ] && [ -r "$rules" ] || die "Cannot read rules: $rules"
else
    rules=/dev/null
fi

# Stage changes on the target filesystem. Preview needs no write access there.
dir=${TMPDIR:-/tmp}
if [ "$record" = 1 ] || [ "$apply" = 1 ]; then dir=${list%/*}; fi
work=$(mktemp -d "$dir/.janitor.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
cp "$list" "$work/input"
: > "$work/output"
awk -v out="$work/output" '
    { name=$0; sub(/\r$/, "", name) }
    FILENAME==ARGV[1] {
        if (name !~ /^(#|$)/) drop[tolower(name)]=1
        next
    }
    name ~ /^(#|$)/ { print $0 > out; next }
    tolower(name) in drop { print "DROP", name; next }
    { print "KEEP", name; print $0 > out }
' "$rules" "$work/input" > "$work/report"
cat "$work/report"

state=$list.janitor.tsv
backup=$list.janitor-prev
if [ "$record" = 1 ]; then
    # One snapshot stores both counters and presence, even for an empty list.
    old=/dev/null
    if [ -e "$state" ]; then
        [ -f "$state" ] && [ ! -L "$state" ] || die 'Invalid state file'
        old=$state
    fi
    awk -F '\t' '
        FILENAME==ARGV[1] {
            if (NF!=4 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ || $4 !~ /^[01]$/) exit 1
            episodes[$1]=$2; runs[$1]=$3; prior[$1]=$4; next
        }
        { sub(/\r$/, "") }
        !/^(#|$)/ && !seen[$0]++ {
            if (index($0,"\t")) exit 1
            runs[$0]++
            if (!prior[$0]) episodes[$0]++
        }
        END { for (h in runs) printf "%s\t%d\t%d\t%d\n", h, episodes[h], runs[h], !!seen[h] }
    ' "$old" "$work/input" > "$work/state"
fi

if [ "$apply" = 1 ] && grep -q '^DROP ' "$work/report"; then
    # Refuse a live writer. A stale check alone cannot serialize daemon appends.
    command -v pidof >/dev/null || die 'pidof required for --apply'
    if pidof nfqws2 >/dev/null; then
        die 'Stop nfqws2 before applying changes'
    else
        [ "$?" = 1 ] || die 'Cannot check nfqws2 status'
    fi
    [ ! -e "$backup" ] && [ ! -L "$backup" ] || die "Move the previous backup first: $backup"
    cp -p "$list" "$work/saved"
    cmp -s "$work/input" "$work/saved" || die 'List changed during review'
    cp -p "$work/saved" "$work/new"
    cat "$work/output" > "$work/new"
    ln "$work/saved" "$backup" || die 'Cannot reserve backup'
    cmp -s "$work/input" "$list" || die 'List changed before replacement'
    mv "$work/new" "$list"
    echo "Backup: $backup"
fi
if [ "$record" = 1 ]; then mv "$work/state" "$state"; fi
