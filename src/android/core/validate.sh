#!/bin/sh
# Source files are mode 0644: invoke as sh validate.sh <kind> <file>.
JQ=${JQ_BIN:-${JQ:-jq}}
fail() {
    printf '["%s"]\n' "$1" >&2
    exit 1
}

validate_refs() {
    refs=$(printf '%s\n' "$result" | "$JQ" -ers '
        select(length == 1) | .[0] | select(.ok == true)
        | .refs | select(type == "array" and length > 0)
        | select(all(.[]; type == "string"
            and test("^[A-Za-z0-9][A-Za-z0-9._-]*\\.json$(?![\\s\\S])")
            and (contains("..") | not))) | .[]
    ' 2>/dev/null) || fail validation-error

    case $1 in /*) manifest=$1 ;; *) manifest=./$1 ;; esac
    # The sentinel preserves newlines in the manifest path during substitution.
    manifest=$(realpath "$manifest" 2>/dev/null && printf '.') || fail ref-resolution-failed
    manifest=${manifest%?}
    manifest=${manifest%?}
    dir=${manifest%/*}
    while IFS= read -r ref; do
        target=$dir/$ref
        [ ! -L "$target" ] || fail ref-symlink
        [ -e "$target" ] || fail ref-missing
        [ -f "$target" ] || fail ref-not-regular
        resolved=$(realpath "$target" 2>/dev/null) || fail ref-resolution-failed
        [ "$target" = "$resolved" ] || fail ref-outside-directory
        [ ! -L "$target" ] || fail ref-symlink
        [ -f "$target" ] || fail ref-not-regular
    done <<EOF
$refs
EOF
}

if [ "$#" -ne 2 ] || [ -z "$2" ]; then
    printf '%s\n' 'Usage: sh validate.sh <devices|rules|snapshot> <file>' >&2
    exit 2
fi
case $1 in
    devices|rules|snapshot) ;;
    *) printf '%s\n' '["missing-or-invalid-kind"]' >&2; exit 2 ;;
esac

if [ ! -f "$2" ] || [ ! -r "$2" ]; then
    printf '%s\n' '["unreadable-input"]' >&2
    exit 1
fi

core_dir=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || {
    printf '%s\n' '["validation-error"]' >&2
    exit 1
}
status=0
result=$("$JQ" -nc -L "$core_dir" -L "$core_dir/../schema" --arg kind "$1" --arg emit_refs yes \
    -f "$core_dir/validate-input.jq" 2>/dev/null < "$2") || status=$?

# Devices with refs emit the refs from the same validated input parse.
if [ "$status" -eq 0 ]; then
    [ "$result" != '{"ok":true}' ] || exit 0
    if [ "$1" = devices ]; then
        validate_refs "$2"
        exit 0
    fi
fi

errors=$(printf '%s\n' "$result" | "$JQ" -ces '
    select(length == 1) | .[0] | select(.ok == false)
    | .errors | select(type == "array" and length > 0)
    | select(all(.[]; type == "string" and test("^[a-z][a-z0-9-]*$")))
' 2>/dev/null) || errors='["validation-error"]'
printf '%s\n' "$errors" >&2
exit 1
