# nftneighbours.awk - list every nft table except (skip_family, skip_name).
#
#   awk -f nftneighbours.awk -v skip_family=inet -v skip_name=proxy_relay FLAT
#
# FLAT is the output of jsonflat.awk for `nft -j list tables`. Prints
# "family<TAB>name" per table, in the order nft reported them. Used to build
# the neighbouring-table snapshot that proves the installer only touched its
# own table.
#
# The same shape rules as nftables.awk apply, and for the same reason: a
# half-understood document would produce a snapshot that misses a table, and
# a comparison against a missing table proves nothing. The top level must be
# an object holding exactly the nftables array; every element must be an
# object with exactly one member, either "metainfo" (an object) or "table"
# (an object with string family/name). Unknown keys, missing fields, fused
# objects and duplicated member names are fatal (exit 1); the caller must not
# compare against a snapshot built from such input.
BEGIN { FS = "\t" }
{ kind[$2] = $1; if ($1 == "o" || $1 == "a") cnt[$2] = $3; else val[$2] = $3 }
END {
    if (kind["$"] != "o") die("the top-level value is not an object")
    top = cnt["$"] + 0
    if (top != 1) die("the top-level object has " top " member(s); expected exactly the nftables array")
    arr = "$[\"nftables\"]"
    if (kind[arr] != "a") die("the document has no nftables array")
    total = cnt[arr] + 0
    for (i = 0; i < total; i++) {
        ep = arr "[" i "]"
        if (kind[ep] != "o") die("element " i " is not an object")
        members = cnt[ep] + 0
        if (members != 1)
            die("element " i " has " members " member(s); expected exactly one metainfo or table")
        tp = ep "[\"table\"]"
        if (kind[tp] != "") {
            check_table(i, tp)
            if (val[tp "[\"family\"]"] == skip_family && val[tp "[\"name\"]"] == skip_name)
                continue
            printf "%s\t%s\n", val[tp "[\"family\"]"], val[tp "[\"name\"]"]
            continue
        }
        mp = ep "[\"metainfo\"]"
        if (kind[mp] != "") {
            check_metainfo(i, mp)
            continue
        }
        die("element " i " is neither a metainfo nor a table record")
    }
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
    printf "nftneighbours\t%s\n", msg > "/dev/stderr"
    exit 1
}
