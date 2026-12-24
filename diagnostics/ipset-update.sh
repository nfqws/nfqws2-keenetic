#!/bin/sh
# Build a separate IPv4 list. Never edit the package's lists or configuration.
set -eu
umask 077
export LC_ALL=C

die() { echo "ipset-update: $*" >&2; exit 1; }
usage() { echo 'Usage: ipset-update.sh [--dir CONFIG_DIR] [--cloudflare]'; }

dir=/etc/nfqws2
if [ -d /opt/etc/nfqws2 ]; then dir=/opt/etc/nfqws2; fi
cf=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --dir) dir=${2:?missing config directory}; shift ;;
        --cloudflare) cf=1 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
case "$dir" in /*) ;; *) dir=$PWD/$dir ;; esac
sites=$dir/ipset-sites.list
out=$dir/lists/ipset-generated.list
[ -f "$sites" ] && [ -r "$sites" ] || die "Cannot read $sites"
[ -d "$dir/lists" ] || die "Missing $dir/lists"
command -v curl >/dev/null || die 'Install curl with HTTPS support and CA certificates'

# Keep the inode. The lock expires when the last inherited descriptor closes.
[ ! -L "$out.lock" ] || die 'Refusing a symbolic lock file'
exec 9>>"$out.lock"
if command -v flock >/dev/null; then
    flock -n 9 || die 'Update lock busy or unavailable'
elif command -v python3 >/dev/null; then
    python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' ||
        die 'Update lock busy or unavailable'
else
    die 'Install flock or Python 3 with fcntl'
fi
for file in "$out" "$out.prev"; do
    [ ! -L "$file" ] || die "Refusing symbolic link: $file"
    [ ! -e "$file" ] || [ -f "$file" ] || die "Not a regular file: $file"
done
work=$(mktemp -d "$out.tmp.XXXXXX") || die 'Cannot create staging directory'
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM HUP

# Validate all site names before the first network request.
awk '
    { sub(/\r$/, ""); sub(/#.*/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
    length($0)==0 { next }
    {
        if (length($0) > 253 || split($0, labels, "[.]") < 2) exit 1
        for (i in labels)
            if (length(labels[i]) > 63 || labels[i] !~ /^[A-Za-z0-9-]+$/ || labels[i] ~ /^-|-$/) exit 1
        if (!seen[tolower($0)]++) print tolower($0)
    }
' "$sites" > "$work/sites" || die 'Invalid site name'
[ -s "$work/sites" ] || die 'Empty site list'

fetch() {
    attempt=1
    while [ "$attempt" -le 3 ]; do
        if code=$(curl -q -fsS --proto '=https' --connect-timeout 10 --max-time 30 \
            -o "$work/body" -w '%{http_code}' "$1") &&
            [ "$code" = 200 ] && [ -s "$work/body" ]; then
            return 0
        fi
        echo "Download failed: $2 ($attempt/3)" >&2
        [ "$attempt" -lt 3 ] || die "Incomplete update: $2"
        sleep 4
        attempt=$((attempt + 1))
    done
}

validate() {
    awk -v mode="$1" '
        { sub(/\r$/, "") }
        /^[ \t]*(#|$)/ { next }
        {
            n=split($0, net, "/")
            if (mode=="ip" && n!=1) exit 1
            if (mode=="cidr" && (n!=2 || net[2] !~ /^[1-9][0-9]?$/ || net[2]+0>32)) exit 1
            if (split(net[1], octet, "[.]")!=4) exit 1
            for (i=1; i<=4; i++)
                if (octet[i] !~ /^(0|[1-9][0-9]?[0-9]?)$/ || octet[i]+0>255) exit 1
            print
            count++
        }
        END { if (!count) exit 1 }
    ' "$work/body" > "$work/checked" || die "Invalid or empty response: $2"
    cat "$work/checked" >> "$work/all"
}

while IFS= read -r site; do
    fetch "https://iplist.opencck.org/?format=text&data=ip4&site=$site" "$site"
    validate ip "$site"
done < "$work/sites"
if [ "$cf" = 1 ]; then
    fetch 'https://www.cloudflare.com/ips-v4' Cloudflare
    validate cidr Cloudflare
    sort -u "$work/checked" > "$work/ranges"
    [ "$(wc -l < "$work/ranges")" -ge 10 ] || die 'Too few Cloudflare ranges'
fi

sort -u "$work/all" > "$work/new"
count=$(wc -l < "$work/new")
[ "$count" -ge 100 ] || die "Too few entries: $count"
chmod 644 "$work/new"
if [ -f "$out" ]; then
    old=$(wc -l < "$out")
    [ "$((count * 2))" -ge "$old" ] || die "List shrank from $old to $count"
    if cmp -s "$work/new" "$out"; then echo "Unchanged: $count"; exit 0; fi
    cp -p "$out" "$work/backup"
    cmp -s "$out" "$work/backup" || die 'Backup verification failed'
    mv -f "$work/backup" "$out.prev"
fi
mv -f "$work/new" "$out"
echo "Updated $out: $count entries"
