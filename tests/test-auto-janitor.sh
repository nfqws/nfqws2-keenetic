#!/bin/sh
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
script=$PWD/diagnostics/auto-janitor.sh
cd "$work"
active=0
check() (
    pidof() { case "$active" in 0) return 1 ;; 1) return 0 ;; *) return 2 ;; esac; }
    set -- -f auto.list "$@"
    . "$script"
)
printf '# comment\nserver01.example.org\nexample.net\nmail.example.net\ndrop.example\n' > auto.list
chmod 640 auto.list
cp auto.list original
printf 'drop.example\nnet\n' > rules
check --rules rules > report
grep -qx 'DROP drop.example' report
grep -qx 'KEEP server01.example.org' report
grep -qx 'KEEP example.net' report
cmp original auto.list
test ! -e auto.list.janitor.tsv
if check --apply 2>/dev/null; then exit 1; fi
if check --record --rules rules --apply 2>/dev/null; then exit 1; fi
active=2
if check --rules rules --apply >/dev/null 2>&1; then exit 1; fi
active=0
check --record >/dev/null
check --record >/dev/null
awk '$1=="example.net" && $2==1 && $3==2 {ok=1} END{exit !ok}' auto.list.janitor.tsv
: > auto.list
check --record
cp original auto.list
check --record >/dev/null
awk '$1=="example.net" && $2==2 && $3==3 {ok=1} END{exit !ok}' auto.list.janitor.tsv
active=1
if check --rules rules --apply >/dev/null 2>&1; then exit 1; fi
cmp original auto.list
active=0
check --rules rules --apply >/dev/null
cmp original auto.list.janitor-prev
grep -v '^drop\.example$' original > expected
cmp expected auto.list
test "$(stat -c %a auto.list)" = 640
cp original auto.list
if check --rules rules --apply >/dev/null 2>&1; then exit 1; fi
cmp original auto.list
echo 'auto-janitor: PASS'
