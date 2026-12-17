# Read firmware passwd first, then Entware passwd with entware=1.
BEGIN { FS = ":" }
NF >= 7 {
    name = $1
    names[name] = 1
    if ($3 !~ /^[0-9]+$/) next
    uid = $3 + 0
    if (uid in owner && owner[uid] != name) shared[uid] = 1
    owner[uid] = name
    if (entware && (name == "nfqws2" || name == ("nfqws2-" uid))) accounts[name] = uid
}
END {
    for (name in accounts) {
        uid = accounts[name]
        if (uid == 0 || uid == 65534 || uid >= 4294967295 || shared[uid]) continue
        if (name == "nfqws2" || !selected || uid < accounts[selected]) selected = name
        if (name == "nfqws2") break
    }
    if (selected) {
        if (install) printf "%s ", selected
        printf "%.0f\n", accounts[selected]
        exit
    }
    if (install) {
        # Pick a free system UID, and a new name if the original is already taken.
        for (uid = 1; uid <= 999; uid++) {
            name = ("nfqws2" in names) ? "nfqws2-" uid : "nfqws2"
            if (!(uid in owner) && !(name in names)) {
                print name, uid
                exit
            }
        }
    }
    exit 1
}
