# nftables.awk - decide whether (family, name) is present in `nft -j list tables`.
#
#   awk -f nftables.awk -v want_family=inet -v want_name=proxy_relay FLAT
#
# FLAT is the output of jsonflat.awk for `nft -j list tables`. Prints
# "present" or "absent" and exits 0. Any structural surprise is fatal (exit 1,
# message on stderr) so the caller reports "unknown" instead of guessing.
#
# The document shape is checked, not assumed:
#   * the top level is an object with exactly one member, the nftables array;
#   * every element of that array is an object with exactly one member;
#   * that member is either "metainfo" (an object, the only non-table record
#     `nft -j list tables` emits) or "table" (an object with string
#     family/name).
# An element with an unknown key, with a missing/renamed key, with more than
# one member (two records fused into one object) or with a duplicated member
# name (jsonflat rejects duplicates) is an error, never "absent". A truncated
# or re-shaped document must not be able to produce a confident answer.
#
# Matching is structural: the family and name come from the parsed JSON, never
# from stderr text and never from /proc.
BEGIN { FS = "\t" }
{ kind[$2] = $1; if ($1 == "o" || $1 == "a") cnt[$2] = $3; else val[$2] = $3 }
END {
    if (kind["$"] != "o") die("the top-level value is not an object")
    top = cnt["$"] + 0
    if (top != 1) die("the top-level object has " top " member(s); expected exactly the nftables array")
    arr = "$[\"nftables\"]"
    if (kind[arr] != "a") die("the document has no nftables array")
    total = cnt[arr] + 0
    found = 0
    for (i = 0; i < total; i++) {
        ep = arr "[" i "]"
        if (kind[ep] != "o") die("element " i " is not an object")
        members = cnt[ep] + 0
        if (members != 1)
            die("element " i " has " members " member(s); expected exactly one metainfo or table")
        tp = ep "[\"table\"]"
        if (kind[tp] != "") {
            check_table(i, tp)
            if (val[tp "[\"family\"]"] == want_family && val[tp "[\"name\"]"] == want_name)
                found = 1
            continue
        }
        mp = ep "[\"metainfo\"]"
        if (kind[mp] != "") {
            check_metainfo(i, mp)
            continue
        }
        die("element " i " is neither a metainfo nor a table record")
    }
    print found ? "present" : "absent"
    exit 0
}
function check_table(i, tp) {
    if (kind[tp] != "o") die("element " i " has a non-object table field")
    if (kind[tp "[\"family\"]"] != "s" || kind[tp "[\"name\"]"] != "s")
        die("table entry " i " has no string family/name")
}
function check_metainfo(i, mp) {
    if (kind[mp] != "o") die("element " i " has a non-object metainfo field")
    if (cnt[mp] + 0 == 0) die("element " i " has an empty metainfo object")
    if (kind[mp "[\"version\"]"] != "" && kind[mp "[\"version\"]"] != "s")
        die("element " i " metainfo.version is not a string")
    if (kind[mp "[\"json_schema_version\"]"] != "" &&
        kind[mp "[\"json_schema_version\"]"] != "n")
        die("element " i " metainfo.json_schema_version is not a number")
}
function die(msg) {
    printf "nftables\t%s\n", msg > "/dev/stderr"
    exit 1
}
