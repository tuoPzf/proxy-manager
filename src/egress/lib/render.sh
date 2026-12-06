#!/bin/sh
# Render the egress Xray config from the controller configuration.
#
# The egress listener is fixed: SOCKS5 on the loopback address, UDP off. Only
# the upstream is taken from the controller configuration
# (`relay.profiles.<profile>`), so rotating a relay password does not leave a
# stale copy behind here.
#
# Routes (the policy itself lives in config/egress.template.json):
#   port 443          -> relay profile   (fixed, self-controlled exit)
#   every other port  -> local agent SOCKS (hosts the relay refuses)
#
# Three entry points:
#   egress_render_config TEMPLATE CTL PROFILE PORT AGENT_HOST AGENT_PORT ERROR_LOG
#       writes the rendered JSON to stdout; used by install.sh phase A.
#   the script itself (no arguments)
#       renders from the environment into $PROXY_EGRESS_CONFIG atomically.
#   the script itself with `--check FILE`
#       read-only verdict for uninstall.sh: does FILE still equal a fresh render
#       for the same parameters? Writes nothing.
#
# The relay password is read by jq from the controller file. It is never an
# argument: the values on jq's command line are only the profile name, the
# loopback port, the agent address, the log path and the file paths themselves.
set -eu

# The one password rule used by both entry points: 44 base64 characters that
# decode to exactly 32 bytes. The value is only ever read from the file (or
# carried in a variable), never placed on a command line.
egress_password_ok() { # PASSWORD
    epw=$1
    case $epw in
        ''|*[!A-Za-z0-9+/=]*) return 1 ;;
    esac
    printf '%s' "$epw" | grep -Eq '^[A-Za-z0-9+/]{43}=$' || return 1
    [ "$(printf '%s' "$epw" | base64 -d 2>/dev/null | wc -c)" -eq 32 ]
}

# Rewrite the single log.error value so two renders can be compared with only
# that field removed. Used to prove the test copy differs nowhere else.
egress_redact_error() { # FILE
    sed 's|^\([[:space:]]*"error"[[:space:]]*:[[:space:]]*\)".*"\([[:space:]]*,*\)$|\1"@ERROR@"\2|' -- "$1"
}

egress_render_config() { # TEMPLATE CTL PROFILE PORT AGENT_HOST AGENT_PORT ERROR_LOG
    erc_template=$1
    erc_ctl=$2
    erc_profile=$3
    erc_port=$4
    erc_agent_host=$5
    erc_agent_port=$6
    erc_error_log=$7
    jq -e \
        --arg profile "$erc_profile" \
        --arg agent_host "$erc_agent_host" \
        --argjson agent_port "$erc_agent_port" \
        --argjson listen_port "$erc_port" \
        --arg error_log "$erc_error_log" \
        --slurpfile template "$erc_template" '
        .relay.profiles[$profile] as $p
        | if $p == null
          then error("relay profile \($profile) is absent") else . end
        | if ($p.host | type) != "string" or ($p.host | length) == 0
          then error("relay profile \($profile): host must be a non-empty string")
          else . end
        | if ($p.port | type) != "number" or ($p.port | floor) != $p.port
             or $p.port < 1 or $p.port > 65535
          then error("relay profile \($profile): port must be an integer 1..65535")
          else . end
        | if $p.method != "2022-blake3-aes-256-gcm"
          then error("relay profile \($profile): method must be 2022-blake3-aes-256-gcm")
          else . end
        | if ($p.password | type) != "string" or ($p.password | length) != 44
          then error("relay profile \($profile): password must be 44 base64 characters")
          else . end
        | if ($p.password | test("^[A-Za-z0-9+/]{43}=$") | not)
          then error("relay profile \($profile): password must be 44 base64 characters encoding 32 bytes")
          else . end
        | if ($p.network // "tcp") != "tcp"
          then error("relay profile \($profile): network must be tcp") else . end
        | if ($p.protocol // "shadowsocks") != "shadowsocks"
          then error("relay profile \($profile): protocol must be shadowsocks")
          else . end
        | $p as $value
        | $template[0]
        | .log.error = $error_log
        | .inbounds[0].port = $listen_port
        | .outbounds[0].settings.servers = [{
            address: $value.host,
            port: $value.port,
            method: $value.method,
            password: $value.password
          }]
        | .outbounds[1].settings.servers = [{
            address: $agent_host,
            port: $agent_port
          }]
        ' "$erc_ctl" || return 5
    # The base64/decode rule cannot be expressed in jq; run the same shell
    # check the installer uses. A failure is reported as invalid (5), not as a
    # generic render error, so the two entry points agree on the verdict.
    erc_password=$(jq -r --arg p "$erc_profile" '.relay.profiles[$p].password' "$erc_ctl") ||
        return 1
    egress_password_ok "$erc_password" || {
        printf '%s\n' "render: $erc_profile: password must be 44 base64 characters encoding 32 bytes" >&2
        return 5
    }
}

# Read-only verdict for uninstall.sh: is FILE still exactly what this renderer
# would write now, for the recorded parameters? The runtime rewrites the file on
# every start, so a `dynamic` managed object cannot carry a fixed digest; the
# ownership question is "a fresh render from the recorded inputs still produces
# these bytes". A rotated relay key is not a mismatch (the last start already
# re-rendered the file from the rotated controller config); an operator edit —
# even one that leaves valid JSON — is. The target is never written. The
# comparison is byte-for-byte through two private 0600 temporary files plus
# `cmp -s`, not a command-substitution string compare: `$(cat FILE)` drops
# trailing newlines, so an edit that only adds or removes the final newline
# would otherwise be accepted and the file wrongly deleted at uninstall.
#
# Exit: 0 match, 1 no match or unreadable/invalid inputs, 2 usage.
egress_render_check() { # FILE
    chk_file=$1
    chk_template=${PROXY_EGRESS_TEMPLATE:-/opt/proxy-egress/config/egress.template.json}
    chk_ctl=${PROXY_MANAGER_CONFIG:-/etc/proxy-manager/config.json}
    chk_profile=${PROXY_EGRESS_PROFILE:-relay}
    chk_port=${PROXY_EGRESS_PORT:-20808}
    chk_agent=${PROXY_EGRESS_AGENT:-127.0.0.1:10808}
    chk_error_log=${PROXY_EGRESS_LOG:-/var/log/proxy-egress/error.log}
    chk_agent_host=${chk_agent%:*}
    chk_agent_port=${chk_agent##*:}

    if [ -L "$chk_file" ] || [ ! -f "$chk_file" ]; then
        printf '%s\n' "check: $chk_file is missing or not a regular file" >&2
        return 1
    fi
    if [ ! -r "$chk_file" ]; then
        printf '%s\n' "check: cannot read $chk_file" >&2
        return 1
    fi
    chk_tmp_base=${TMPDIR:-/tmp}
    chk_want=$(mktemp "$chk_tmp_base/proxy-egress-check.XXXXXX") || {
        printf '%s\n' 'check: cannot create a temporary file' >&2
        return 1
    }
    chk_have=$(mktemp "$chk_tmp_base/proxy-egress-check.XXXXXX") || {
        rm -f -- "$chk_want" 2>/dev/null || :
        printf '%s\n' 'check: cannot create a temporary file' >&2
        return 1
    }
    chk_rc=1
    if ! chmod 0600 "$chk_want" "$chk_have"; then
        printf '%s\n' 'check: cannot restrict the temporary files' >&2
    elif ! egress_render_config "$chk_template" "$chk_ctl" "$chk_profile" \
        "$chk_port" "$chk_agent_host" "$chk_agent_port" "$chk_error_log" >"$chk_want"; then
        printf '%s\n' "check: cannot render the expected config from $chk_ctl (profile $chk_profile)" >&2
    elif ! cat -- "$chk_file" >"$chk_have"; then
        printf '%s\n' "check: cannot read $chk_file" >&2
    elif cmp -s -- "$chk_want" "$chk_have"; then
        printf '%s\n' "check: $chk_file matches a fresh render (profile $chk_profile)" >&2
        chk_rc=0
    else
        printf '%s\n' "check: $chk_file differs from a fresh render (profile $chk_profile)" >&2
    fi
    rm -f -- "$chk_want" "$chk_have" 2>/dev/null || :
    return "$chk_rc"
}

# Runtime renderer. Reads only the environment, writes the config through an
# exclusive temporary file in the target directory plus rename, and never
# replaces an existing config with something it could not validate. The
# candidate is validated exactly like the installer validates it and is then
# run through `xray run -test` with log.error redirected to a private path
# that is not the live log. A failure leaves the previous file (bytes and
# permissions) in place and exits non-zero, so the unit fails to start instead
# of running with stale credentials.
egress_render_main() {
    set -eu
    erm_template=${PROXY_EGRESS_TEMPLATE:-/opt/proxy-egress/config/egress.template.json}
    erm_ctl=${PROXY_MANAGER_CONFIG:-/etc/proxy-manager/config.json}
    erm_out=${PROXY_EGRESS_CONFIG:-/etc/proxy-egress/config.json}
    erm_profile=${PROXY_EGRESS_PROFILE:-relay}
    erm_port=${PROXY_EGRESS_PORT:-20808}
    erm_agent=${PROXY_EGRESS_AGENT:-127.0.0.1:10808}
    erm_error_log=${PROXY_EGRESS_LOG:-/var/log/proxy-egress/error.log}
    erm_xray=${PROXY_EGRESS_XRAY:-/opt/proxy-egress/xray}
    rm_agent_host=${erm_agent%:*}
    rm_agent_port=${erm_agent##*:}

    [ -r "$erm_ctl" ] || { printf '%s\n' "render: cannot read $erm_ctl" >&2; return 1; }
    [ -r "$erm_template" ] || { printf '%s\n' "render: cannot read $erm_template" >&2; return 1; }
    rm_dir=$(dirname -- "$erm_out") || return 1
    [ -d "$rm_dir" ] || { printf '%s\n' "render: $rm_dir does not exist" >&2; return 1; }
    # The rendered file carries the key, so refuse to write through a symlinked
    # directory anywhere in the chain: rename() would land outside the managed
    # tree. The installer refuses this at install time; this covers a later
    # change to the live filesystem.
    rm_chk=$rm_dir
    while :; do
        if [ -L "$rm_chk" ]; then
            printf '%s\n' "render: $rm_chk is a symbolic link; refusing to write through it" >&2
            return 1
        fi
        [ "$rm_chk" = / ] && break
        rm_chk=$(dirname -- "$rm_chk")
    done
    [ -x "$erm_xray" ] || { printf '%s\n' "render: cannot execute $erm_xray" >&2; return 1; }

    rm_tmp=
    rm_test=
    rm_testlog=
    rm_red_a=
    rm_red_b=
    rm_cleanup() {
        [ -n "${rm_tmp:-}" ] && rm -f -- "$rm_tmp" 2>/dev/null || :
        [ -n "${rm_test:-}" ] && rm -f -- "$rm_test" 2>/dev/null || :
        [ -n "${rm_testlog:-}" ] && rm -f -- "$rm_testlog" 2>/dev/null || :
        [ -n "${rm_red_a:-}" ] && rm -f -- "$rm_red_a" 2>/dev/null || :
        [ -n "${rm_red_b:-}" ] && rm -f -- "$rm_red_b" 2>/dev/null || :
    }
    rm_fail() {
        printf '%s\n' "render: $*" >&2
        rm_cleanup
        return 1
    }

    rm_tmp=$(mktemp "$rm_dir/.proxy-egress-config.XXXXXX") || return 1
    if ! egress_render_config "$erm_template" "$erm_ctl" "$erm_profile" \
        "$erm_port" "$rm_agent_host" "$rm_agent_port" "$erm_error_log" >"$rm_tmp"; then
        rm_cleanup
        printf '%s\n' 'render: refusing to write an invalid configuration' >&2
        return 1
    fi

    # Independently re-check the password that actually landed in the file,
    # with the same rule the installer applies.
    rm_password=$(jq -r '.outbounds[] | select(.tag == "relay") | .settings.servers[0].password' "$rm_tmp") ||
        { rm_cleanup; return 1; }
    egress_password_ok "$rm_password" ||
        { rm_fail 'the rendered relay password is not 44 base64 characters encoding 32 bytes'; }

    # Private test copy: only log.error differs from the candidate. The file
    # name keeps a .json suffix because Xray derives the config format from the
    # file extension.
    rm_test=$(mktemp "$rm_dir/.proxy-egress-test.XXXXXX.json") || { rm_cleanup; return 1; }
    rm_testlog=$rm_test.log
    if ! jq --arg error_log "$rm_testlog" '.log.error = $error_log' "$rm_tmp" >"$rm_test"; then
        rm_fail 'cannot derive the test copy'
    fi
    rm_red_a=$(mktemp "$rm_dir/.proxy-egress-redact.XXXXXX") || { rm_cleanup; return 1; }
    rm_red_b=$(mktemp "$rm_dir/.proxy-egress-redact.XXXXXX") || { rm_cleanup; return 1; }
    egress_redact_error "$rm_tmp" >"$rm_red_a" || rm_fail 'cannot normalise the candidate'
    egress_redact_error "$rm_test" >"$rm_red_b" || rm_fail 'cannot normalise the test copy'
    [ "$(grep -c '@ERROR@' "$rm_red_a")" -eq 1 ] ||
        rm_fail 'the candidate has no single log.error line; cannot derive a safe test copy'
    cmp -s "$rm_red_a" "$rm_red_b" ||
        rm_fail 'the test copy differs from the candidate beyond log.error'
    if cmp -s "$rm_tmp" "$rm_test"; then
        rm_fail 'the test copy did not redirect log.error'
    fi

    if ! "$erm_xray" run -test -c "$rm_test" >/dev/null 2>&1; then
        rm_fail "xray rejected the rendered configuration (tested with log.error at $rm_testlog)"
    fi

    if ! chmod 0600 "$rm_tmp"; then
        rm_cleanup
        return 1
    fi
    if ! mv -f -- "$rm_tmp" "$erm_out"; then
        rm_cleanup
        return 1
    fi
    rm_tmp=
    rm_cleanup
    printf '%s\n' "render: wrote $erm_out (profile $erm_profile, socks 127.0.0.1:$erm_port)"
}

case ${0##*/} in
    render.sh)
        case ${1:-} in
            --check)
                [ "$#" -eq 2 ] || {
                    printf '%s\n' 'usage: render.sh --check FILE' >&2
                    exit 2
                }
                egress_render_check "$2"
                ;;
            '') egress_render_main ;;
            *)
                printf '%s\n' "render: unknown argument: $1" >&2
                exit 2
                ;;
        esac
        ;;
esac
