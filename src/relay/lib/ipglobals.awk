# ipglobals.awk - validate a flattened `ip -j ... addr show` document and print
# the host's global addresses, one per line, in document order.
#
#   awk -f ipglobals.awk -v fam=4|6 -v mode=filtered|all FLAT
#
# FLAT is the output of jsonflat.awk for `ip -j -4|6 addr show` (mode=all) or
# `ip -j -4|6 addr show scope global` (mode=filtered).
#
# Every structural surprise is fatal (exit 1, "ipglobals<TAB>message" on
# stderr): a non-array document, an element that is not an object, a missing or
# non-array addr_info, an address record that is not an object, a record whose
# family is not the requested one, a record with a missing or non-string
# scope/local, a non-integer prefix length out of range, or an address that is
# not a plain IPv4/IPv6 literal.
#
# Two deliberate tolerances, both documented in docs/INSTALL.md:
#   * an addr_info element that is a completely empty object is accepted. The
#     iproute2 JSON writer emits such a placeholder for an address that its
#     own `scope global` filter dropped from a multi-address interface
#     (observed with iproute2 6.1); it carries no address.
#   * in mode=all, records whose scope is not "global" are ignored. In
#     mode=filtered a non-global record is an error, because the query itself
#     asked for global scope only.
BEGIN {
    FS = "\t"
    want = (fam == 4) ? "inet" : "inet6"
}
{ kind[$2] = $1; if ($1 == "o" || $1 == "a") cnt[$2] = $3; else val[$2] = $3 }
END {
    if (kind["$"] != "a") die("the top-level value is not an array")
    total = cnt["$"] + 0
    for (i = 0; i < total; i++) {
        ep = "$[" i "]"
        if (kind[ep] != "o") die("element " i " is not an object")
        ap = ep "[\"addr_info\"]"
        if (kind[ap] != "a") die("element " i " has no addr_info array")
        na = cnt[ap] + 0
        for (j = 0; j < na; j++) {
            ai = ap "[" j "]"
            if (kind[ai] != "o") die("addr_info[" j "] of element " i " is not an object")
            if (cnt[ai] + 0 == 0) continue
            if (kind[ai "[\"family\"]"] != "s") die("addr_info[" j "] has no family string")
            if (val[ai "[\"family\"]"] != want)
                die("addr_info[" j "] is family " val[ai "[\"family\"]"] ", expected " want)
            if (kind[ai "[\"scope\"]"] != "s") die("addr_info[" j "] has no scope string")
            if (val[ai "[\"scope\"]"] != "global") {
                if (mode == "filtered")
                    die("addr_info[" j "] has scope " val[ai "[\"scope\"]"] ", not global")
                continue
            }
            if (kind[ai "[\"local\"]"] != "s") die("addr_info[" j "] has no local address")
            loc = val[ai "[\"local\"]"]
            if (kind[ai "[\"prefixlen\"]"] != "n") die("addr_info[" j "] has no numeric prefixlen")
            pl = val[ai "[\"prefixlen\"]"]
            if (pl !~ /^[0-9]+$/) die("addr_info[" j "] prefixlen is not an integer: " pl)
            if (fam == 4) {
                if (!valid4(loc)) die("addr_info[" j "] is not an IPv4 address: " loc)
                if (pl + 0 > 32) die("addr_info[" j "] prefixlen out of range: " pl)
            } else {
                if (!valid6(loc)) die("addr_info[" j "] is not an IPv6 address: " loc)
                if (pl + 0 > 128) die("addr_info[" j "] prefixlen out of range: " pl)
            }
            sub(/%.*$/, "", loc)
            loc = tolower(loc)
            if (!(loc in seen)) {
                seen[loc] = 1
                print loc
            }
        }
    }
    exit 0
}
function die(msg) {
    printf "ipglobals\t%s\n", msg > "/dev/stderr"
    exit 1
}
function valid4(a,   parts, k, o) {
    if (a !~ /^[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*$/) return 0
    k = split(a, parts, ".")
    if (k != 4) return 0
    for (o = 1; o <= 4; o++) {
        if (parts[o] + 0 > 255) return 0
    }
    return 1
}
function valid6(a,   t, groups, k, o) {
    if (a !~ /^[0-9A-Fa-f:]+$/) return 0
    if (a !~ /:/) return 0
    if (length(a) > 45) return 0
    if (a ~ /:::/) return 0
    t = a
    if (gsub(/::/, "", t) > 1) return 0
    if (a !~ /^::/ && a !~ /::$/ && a !~ /::/) {
        k = split(a, groups, ":")
        if (k != 8) return 0
    }
    t = a
    gsub(/::/, ":", t)
    gsub(/^:|:$/, "", t)
    k = split(t, groups, ":")
    if (k > 8) return 0
    for (o = 1; o <= k; o++) {
        if (groups[o] == "" || length(groups[o]) > 4) return 0
    }
    return 1
}
