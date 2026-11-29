#!/system/bin/sh
# jq helpers shared by bin/status.sh and the install-time key cross-check.
# JQ_BIN must already be set by lib/paths.sh. An absent state file reads as
# empty, never as a hard error, so status always renders.

json_ready() {
    [ -n "${JQ_BIN:-}" ] && [ -x "$JQ_BIN" ]
}

json_get() { # FILE FILTER
    json_ready || return 1
    [ -r "$1" ] || return 1
    jg_val=$("$JQ_BIN" -er "$2" "$1" 2>/dev/null) || return 1
    [ -n "$jg_val" ] || return 1
    printf '%s\n' "$jg_val"
}

json_get_nonnull() { # FILE FILTER
    json_ready || return 1
    [ -r "$1" ] || return 1
    jg_val=$("$JQ_BIN" -er "$2 | select(. != null)" "$1" 2>/dev/null) || return 1
    printf '%s\n' "$jg_val"
}

json_valid() { # FILE
    if json_ready && [ -r "$1" ] && "$JQ_BIN" -e 'type' "$1" >/dev/null 2>&1; then
        printf 'true\n'
    else
        printf 'false\n'
    fi
}

json_required_keys() { # SCHEMA
    json_ready || return 1
    "$JQ_BIN" -r '.required[]' "$1" 2>/dev/null
}

json_from_pairs() { # KEY VALUE [KEY VALUE ...]
    json_ready || return 1
    "$JQ_BIN" -nc '$ARGS.positional as $p
        | reduce range(0; ($p | length); 2) as $i ({}; .[$p[$i]] = $p[$i + 1])' \
        --args "$@"
}
