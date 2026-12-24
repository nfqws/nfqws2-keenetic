#!/bin/sh
# Run from the repository root. No network or installed configuration required.
set -eu
script=$PWD/diagnostics/ipset-update.sh
work=$(mktemp -d)
trap 'cd "$start" && rm -rf "$work"' EXIT
start=$PWD
cd "$work"
mkdir lists
out=lists/ipset-generated.list
printf '# Manual\n192.0.2.1\n2001:db8::/32\n' > manual
cp manual lists/ipset.list
cp manual lists/ipset_exclude.list
printf '# Services\r\nFIRST.test\r\nfirst.test\nsecond.test' > ipset-sites.list

run() {
    expected=$1
    mode=$2
    shift 2
    : > requests
    set +e
    (
        flock() { [ "$1" = -n ] && [ "$2" = 9 ] && [ "$mode" != busy ]; }
        sleep() { :; }
        cp() {
            if [ "$mode" = backup ]; then return 1; fi
            command cp "$@"
        }
        curl() {
            while [ "$1" != -o ]; do shift; done
            file=$2
            url=$5
            echo "$url" >> requests
            case "$url" in
                *site=first.test)
                    count=100
                    if [ "$mode" = small ]; then count=2; fi
                    awk -v n="$count" 'BEGIN {for(i=1;i<=n;i++) print "192.0.2." i}' > "$file" ;;
                *site=second.test)
                    case "$mode" in
                        partial) echo 192.0.2.1 > "$file"; return 1 ;;
                        redirect) echo 192.0.2.1 > "$file"; echo 302; return ;;
                        empty) echo '# no addresses' > "$file" ;;
                        bad) printf '192.0.2.5\n256.1.2.3\n' > "$file" ;;
                        html) echo '<html>error</html>' > "$file" ;;
                        *) printf '192.0.2.1\r\n198.51.100.1' > "$file" ;;
                    esac ;;
                https://www.cloudflare.com/ips-v4)
                    awk 'BEGIN {for(i=0;i<10;i++) print "203.0.113." i*16 "/28"}' > "$file"
                    case "$mode" in
                        mask) echo '192.0.2.0/33' >> "$file" ;;
                        octet) echo '999.0.2.0/24' >> "$file" ;;
                        short) echo '192.0.2.0/24' > "$file" ;;
                    esac ;;
                *) return 1 ;;
            esac
            echo 200
        }
        set -- --dir . "$@"
        . "$script"
    ) > result 2>&1
    rc=$?
    set -e
    if [ "$rc" != "$expected" ]; then cat result; echo "Failed: $mode (rc=$rc)"; exit 1; fi
    set -- lists/ipset-generated.list.tmp.*
    test ! -d "$1"
    cmp manual lists/ipset.list
    cmp manual lists/ipset_exclude.list
}
run 0 normal
test "$(wc -l < requests)" -eq 2
test "$(wc -l < "$out")" -eq 101
test ! -e "$out.prev"
cp "$out" original
run 0 normal
grep -q 'Unchanged' result
run 1 busy
test ! -s requests
for mode in partial redirect empty bad html small; do
    run 1 "$mode"
    cmp original "$out"
done
for mode in mask octet short; do
    run 1 "$mode" --cloudflare
    cmp original "$out"
done
run 1 backup --cloudflare
cmp original "$out"
test ! -e "$out.prev"
run 0 normal --cloudflare
test "$(wc -l < requests)" -eq 3
test "$(wc -l < "$out")" -eq 111
cmp original "$out.prev"
run 0 normal
cmp original "$out"
test "$(wc -l < "$out.prev")" -eq 111
awk 'BEGIN {for(i=1;i<=210;i++) print "192.0.2." i}' > "$out"
run 1 normal
test "$(wc -l < "$out")" -eq 210
printf 'first.test\ninvalid.test&key=1\n' > ipset-sites.list
run 1 normal
test ! -s requests
echo 'ipset-update: PASS'
