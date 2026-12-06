# jsonflat.awk - strict JSON validator that flattens a document into records.
#
#   awk -f jsonflat.awk [FILE]
#
# The document is read completely and must be consumed without trailing data.
# Every value becomes one tab-separated record on stdout:
#
#   o <path> <member count>     object
#   a <path> <element count>    array
#   s <path> <value>            string (\\, \t, \n and \r escaped)
#   n <path> <value>            number (raw JSON token)
#   b <path> <0|1>              boolean
#   z <path>                    null
#
# Paths start at "$"; members use ["key"] and array elements use [i], e.g.
# $["addr_info"][0]["local"]. Records are emitted for the whole document only
# after a successful parse, so a caller can treat any non-zero exit as "the
# document is not valid JSON" and ignore stdout entirely.
#
# Rejected as a parse error (exit 1, one "error<TAB>message" line on stderr):
# trailing data, an unterminated string, a control character or an unknown
# escape inside a string, a \uXXXX escape (decoding is not attempted; a
# mis-decoded name could flip a present/absent answer, so the caller treats any
# parse error as "unknown" and refuses), a malformed number, a malformed object/array, an
# empty document, a document larger than 4 MiB, nesting deeper than 64, and a
# duplicated member name inside one object. A duplicate would make the flat
# output ambiguous (two values at one path), so it is refused instead of
# letting the last value win silently.
#
# Strings are escaped on output so a value can never forge an extra record.
BEGIN {
    FS = "\t"
    err = ""
    p = 0
    n = 0
    out = ""
    SV = ""
}
{ doc = doc $0 "\n" }
END {
    s = doc
    n = length(s)
    if (n == 0) die("empty document")
    if (n > 4194304) die("document larger than 4 MiB")
    p = 1
    if (!parse_value("$", 0)) die(err)
    skipws()
    if (p <= n) die("trailing data at byte " p)
    printf "%s", out
    exit 0
}
function die(msg) {
    printf "error\t%s\n", msg > "/dev/stderr"
    exit 1
}
function skipws(   c) {
    while (p <= n) {
        c = substr(s, p, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") {
            p++
        } else {
            return
        }
    }
}
function esc(v,   r, i, c) {
    r = ""
    for (i = 1; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == "\\") r = r "\\\\"
        else if (c == "\t") r = r "\\t"
        else if (c == "\n") r = r "\\n"
        else if (c == "\r") r = r "\\r"
        else r = r c
    }
    return r
}
function read_string(   v, c, e, h) {
    v = ""
    while (p <= n) {
        c = substr(s, p, 1)
        if (c == "\"") {
            p++
            SV = v
            return 1
        }
        if (c == "\\") {
            p++
            if (p > n) { err = "unterminated escape"; return 0 }
            e = substr(s, p, 1)
            if (e == "u") {
                # Fail closed. A \uXXXX escape in a table or field name would
                # otherwise be decoded (or guessed at) into a different name,
                # and the present/absent decision would silently compare the
                # wrong strings. Refusing the whole document lets the caller
                # report "unknown" and refuse, which is the safe direction.
                err = "\\u escapes are rejected (cannot decode safely)"
                return 0
            }
            if (e == "\"" || e == "\\" || e == "/") v = v e
            else if (e == "b") v = v "\b"
            else if (e == "f") v = v "\f"
            else if (e == "n") v = v "\n"
            else if (e == "r") v = v "\r"
            else if (e == "t") v = v "\t"
            else { err = "unknown escape \\" e; return 0 }
            p++
            continue
        }
        if (c < " ") { err = "control character inside a string"; return 0 }
        v = v c
        p++
    }
    err = "unterminated string"
    return 0
}
function parse_number(path,   start, tok, c) {
    start = p
    if (substr(s, p, 1) == "-") p++
    c = substr(s, p, 1)
    if (c == "0") {
        p++
    } else if (c ~ /[1-9]/) {
        while (substr(s, p, 1) ~ /[0-9]/) p++
    } else {
        err = "malformed number at byte " start
        return 0
    }
    if (substr(s, p, 1) == ".") {
        p++
        if (substr(s, p, 1) !~ /[0-9]/) { err = "malformed fraction"; return 0 }
        while (substr(s, p, 1) ~ /[0-9]/) p++
    }
    c = substr(s, p, 1)
    if (c == "e" || c == "E") {
        p++
        c = substr(s, p, 1)
        if (c == "+" || c == "-") p++
        if (substr(s, p, 1) !~ /[0-9]/) { err = "malformed exponent"; return 0 }
        while (substr(s, p, 1) ~ /[0-9]/) p++
    }
    tok = substr(s, start, p - start)
    out = out "n\t" path "\t" tok "\n"
    return 1
}
function parse_value(path, d,   c) {
    if (d > 64) { err = "nesting deeper than 64 levels"; return 0 }
    skipws()
    if (p > n) { err = "unexpected end of document"; return 0 }
    c = substr(s, p, 1)
    if (c == "{") return parse_object(path, d)
    if (c == "[") return parse_array(path, d)
    if (c == "\"") {
        p++
        if (!read_string()) return 0
        out = out "s\t" path "\t" esc(SV) "\n"
        return 1
    }
    if (c == "-" || (c >= "0" && c <= "9")) return parse_number(path)
    if (substr(s, p, 4) == "true") { p += 4; out = out "b\t" path "\t1\n"; return 1 }
    if (substr(s, p, 5) == "false") { p += 5; out = out "b\t" path "\t0\n"; return 1 }
    if (substr(s, p, 4) == "null") { p += 4; out = out "z\t" path "\n"; return 1 }
    err = "unexpected byte at position " p
    return 0
}
function parse_object(path, d,   c, key, cnt) {
    p++
    cnt = 0
    skipws()
    if (substr(s, p, 1) == "}") {
        p++
        out = out "o\t" path "\t0\n"
        return 1
    }
    while (1) {
        skipws()
        if (substr(s, p, 1) != "\"") {
            err = "expected a member name at position " p
            return 0
        }
        p++
        if (!read_string()) return 0
        key = SV
        if ((path SUBSEP key) in member_seen) {
            err = "duplicate member name at position " p
            return 0
        }
        member_seen[path SUBSEP key] = 1
        skipws()
        if (substr(s, p, 1) != ":") {
            err = "expected a colon at position " p
            return 0
        }
        p++
        if (!parse_value(path "[\"" key "\"]", d)) return 0
        cnt++
        skipws()
        c = substr(s, p, 1)
        if (c == ",") { p++; continue }
        if (c == "}") {
            p++
            out = out "o\t" path "\t" cnt "\n"
            return 1
        }
        err = "expected , or } at position " p
        return 0
    }
}
function parse_array(path, d,   c, cnt) {
    p++
    cnt = 0
    skipws()
    if (substr(s, p, 1) == "]") {
        p++
        out = out "a\t" path "\t0\n"
        return 1
    }
    while (1) {
        if (!parse_value(path "[" cnt "]", d)) return 0
        cnt++
        skipws()
        c = substr(s, p, 1)
        if (c == ",") { p++; continue }
        if (c == "]") {
            p++
            out = out "a\t" path "\t" cnt "\n"
            return 1
        }
        err = "expected , or ] at position " p
        return 0
    }
}
