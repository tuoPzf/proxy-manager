#!/system/bin/sh
# Android package configuration: parse, validate, derive.
#
# config/android.conf is a root-owned KEY=VALUE file (0600 or 0400). Only the
# keys in CONF_KEYS are read. It is parsed line by line; it is never sourced and
# no value is evaluated as shell. A missing key, an unknown key, a duplicate key
# or a value of the wrong kind stops the caller before anything is written.
# SSHD_PORT is an optional key: it may be absent or left empty. GUARD_MANAGED_EVERY
# and HEALTH_EXTERNAL_EVERY are optional in the same way: a configuration written
# before they existed keeps parsing and gets their defaults (10 ticks, 300 s),
# because a strict parser that rejected an older file would turn a package
# upgrade into an outage. All the SSHD_* keys and SSHD_RETRY_SECONDS are retained
# for configuration compatibility; this version does not supervise, start or
# signal sshd, and the port value is only validated, never acted on. Every other
# key must be present.
#
# Every path, port, mark, table, exemption and timing limit the package uses is
# defined here. No platform script carries a default of its own.

CONF_KEYS='PHONE_ROOT PREFIX STATE_DIR INBOX_DIR LOG_DIR
XRAY_BIN JQ_BIN BUSYBOX_BIN SYSTEM_BIN SERVICE_D_DIR HOOK_NAME
SSHD_BIN SSHD_CONFIG SSHD_LIB SSHD_PORT
SOCKS_PORT HTTP_PORT HEALTH_PORT TPROXY_PORT
FW_MARK FW_TABLE FW_PRIORITY
FW_CLEAR_MARK FW_SET_MARK FW_CONNMASK
FW_ALIAS_SOCKS_PORT FW_ALIAS_HTTP_PORT FW_ALIAS_HEALTH_PORT
FW_BASELINE_REQUIRED
EXEMPT_UIDS EXEMPT_DESTS
GUARD_TICK HEALTH_TIMEOUT APPLY_SETTLE_SECONDS SSHD_RETRY_SECONDS
ATTEMPTED_ORPHAN_SECONDS SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
GUARD_MANAGED_EVERY HEALTH_EXTERNAL_EVERY'

conf_keys() { printf '%s\n' $CONF_KEYS; }

# BUSYBOX_BIN is needed to read the configuration at all (ownership, mode, CR
# stripping). It is taken from the file with shell builtins only, validated, and
# exported before the full parse. Nothing else is trusted at this stage.
conf_bootstrap_busybox() { # FILE
    cbb_val=
    while IFS= read -r cbb_line || [ -n "$cbb_line" ]; do
        case $cbb_line in
            BUSYBOX_BIN=*)
                cbb_val=${cbb_line#BUSYBOX_BIN=}
                cbb_val=${cbb_val%$'\r'}
                case $cbb_val in
                    \"*\") cbb_val=${cbb_val#\"}; cbb_val=${cbb_val%\"} ;;
                esac
                break ;;
        esac
    done < "$1"
    [ -n "$cbb_val" ] || die 'configuration does not set BUSYBOX_BIN'
    case $cbb_val in /*) ;; *) die 'BUSYBOX_BIN must be an absolute path' ;; esac
    [ -x "$cbb_val" ] || die "BUSYBOX_BIN is not an executable: $cbb_val"
    BUSYBOX_BIN=$cbb_val
    export BUSYBOX_BIN
}

conf_has_key() { # KEY
    case " $(printf '%s' "$CONF_KEYS" | bb tr '\n' ' ') " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# One pair of surrounding double quotes is stripped. The value charset excludes
# quotes, backslashes, '$', '`', ';', '&', '|', '<', '>' and '..', so a value can
# never break out of the KEY=VALUE line or inject shell syntax. Spaces are
# allowed because EXEMPT_UIDS and EXEMPT_DESTS are space-separated lists; a
# space in a path or number is rejected by the per-kind checks below.
conf_clean_value() { # VALUE -> CCV
    ccv=$1
    case $ccv in
        \"*\")
            [ "${#ccv}" -ge 2 ] || return 1
            ccv=${ccv#\"}
            ccv=${ccv%\"}
            case $ccv in *\"*) return 1 ;; esac
            ;;
        *\"*) return 1 ;;
    esac
    [ -n "$ccv" ] || return 1
    case $ccv in *[!A-Za-z0-9._:/@+=,\ -]*) return 1 ;; esac
    case $ccv in *..*) return 1 ;; esac
    CCV=$ccv
    return 0
}

conf_load() { # FILE
    cl_file=$1
    [ -n "$cl_file" ] || die 'no configuration file given'
    regular "$cl_file" || die "configuration is not a regular file: $cl_file"
    conf_bootstrap_busybox "$cl_file"
    [ "$(file_uid "$cl_file")" = 0 ] || die "configuration must be owned by root: $cl_file"
    case $(file_mode "$cl_file") in
        600|400) ;;
        *) die "configuration mode must be 0600 or 0400: $cl_file" ;;
    esac
    cl_seen=' '
    cl_lineno=0
    while IFS= read -r cl_raw || [ -n "$cl_raw" ]; do
        cl_lineno=$((cl_lineno + 1))
        cl_line=${cl_raw%$'\r'}
        case $cl_line in ''|'#'*) continue ;; esac
        case $cl_line in [A-Z_]*=*) ;; *) die "invalid configuration line $cl_lineno" ;; esac
        cl_key=${cl_line%%=*}
        cl_val=${cl_line#*=}
        case $cl_key in *[!A-Z0-9_]*) die "invalid configuration key at line $cl_lineno" ;; esac
        conf_has_key "$cl_key" || die "unknown configuration key: $cl_key"
        case $cl_seen in *" $cl_key "*) die "duplicate configuration key: $cl_key" ;; esac
        cl_seen="$cl_seen$cl_key "
        # SSHD_PORT is optional: an explicitly empty value means "not set".
        # The two sampling keys are optional too: an empty value keeps the
        # default (see conf_defaults), so an old or hand-edited file stays valid.
        case $cl_key in
            SSHD_PORT) [ -n "$cl_val" ] || { SSHD_PORT=; continue; } ;;
            GUARD_MANAGED_EVERY) [ -n "$cl_val" ] || { GUARD_MANAGED_EVERY=; continue; } ;;
            HEALTH_EXTERNAL_EVERY) [ -n "$cl_val" ] || { HEALTH_EXTERNAL_EVERY=; continue; } ;;
        esac
        conf_clean_value "$cl_val" || die "invalid value for $cl_key (line $cl_lineno)"
        eval "$cl_key=\$CCV"
    done < "$cl_file"
    SSHD_PORT=${SSHD_PORT:-}
    CONF_FILE=$cl_file
    conf_normalize
    conf_defaults
    conf_validate
    conf_derive
    return 0
}

# Defaults for the optional keys. They are applied after the file was read and
# before validation, so a configuration that predates them (or leaves them
# empty) is exactly as valid as one that sets them explicitly.
conf_defaults() {
    case ${GUARD_MANAGED_EVERY:-} in
        '') GUARD_MANAGED_EVERY=10 ;;
    esac
    case ${HEALTH_EXTERNAL_EVERY:-} in
        '') HEALTH_EXTERNAL_EVERY=300 ;;
    esac
    export GUARD_MANAGED_EVERY HEALTH_EXTERNAL_EVERY
}

conf_normalize() {
    for cn_key in PHONE_ROOT PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_BIN JQ_BIN \
        BUSYBOX_BIN SYSTEM_BIN SERVICE_D_DIR SSHD_BIN SSHD_CONFIG SSHD_LIB; do
        eval "cn_val=\$$cn_key"
        while [ "${#cn_val}" -gt 1 ]; do
            case $cn_val in
                */) cn_val=${cn_val%/} ;;
                *) break ;;
            esac
        done
        eval "$cn_key=\$cn_val"
    done
}

conf_require() {
    for cr_key in $CONF_KEYS; do
        # Optional: retained for compatibility, validated but not acted on.
        [ "$cr_key" != SSHD_PORT ] || continue
        # Optional: defaulted by conf_defaults (old configurations lack them).
        [ "$cr_key" != GUARD_MANAGED_EVERY ] || continue
        [ "$cr_key" != HEALTH_EXTERNAL_EVERY ] || continue
        eval "cr_val=\${$cr_key:-}"
        [ -n "$cr_val" ] || die "missing required configuration key: $cr_key"
    done
}

conf_paths_absolute() {
    for cv_key in PHONE_ROOT PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_BIN JQ_BIN \
        BUSYBOX_BIN SYSTEM_BIN SERVICE_D_DIR SSHD_BIN SSHD_CONFIG SSHD_LIB; do
        eval "cv_val=\$$cv_key"
        valid_abs "$cv_val" || die "$cv_key must be an absolute path"
        case $cv_val in *' '*) die "$cv_key must not contain a space" ;; esac
    done
}

conf_inside_phone_root() {
    for cv_key in PREFIX STATE_DIR INBOX_DIR LOG_DIR; do
        eval "cv_val=\$$cv_key"
        case $cv_val in
            "$PHONE_ROOT"/*) ;;
            *) die "$cv_key must live below PHONE_ROOT ($PHONE_ROOT)" ;;
        esac
    done
}

conf_ports_distinct() {
    [ "$SOCKS_PORT" != "$HTTP_PORT" ] && [ "$SOCKS_PORT" != "$HEALTH_PORT" ] &&
        [ "$SOCKS_PORT" != "$TPROXY_PORT" ] && [ "$HTTP_PORT" != "$HEALTH_PORT" ] &&
        [ "$HTTP_PORT" != "$TPROXY_PORT" ] && [ "$HEALTH_PORT" != "$TPROXY_PORT" ] ||
        die 'SOCKS_PORT, HTTP_PORT, HEALTH_PORT and TPROXY_PORT must be distinct'
}

conf_list_uids() {
    for cu_tok in $EXEMPT_UIDS; do
        case $cu_tok in
            *-*)
                cu_lo=${cu_tok%%-*}; cu_hi=${cu_tok#*-}
                case $cu_lo:$cu_hi in *[!0-9:]*|:*|*:) die "invalid EXEMPT_UIDS entry: $cu_tok" ;; esac
                [ "$cu_lo" -le "$cu_hi" ] || die "invalid EXEMPT_UIDS range: $cu_tok" ;;
            *)
                case $cu_tok in ''|*[!0-9]*) die "invalid EXEMPT_UIDS entry: $cu_tok" ;; esac ;;
        esac
    done
}

conf_list_dests() {
    for cd_tok in $EXEMPT_DESTS; do
        case $cd_tok in
            ''|*[!0-9A-Fa-f:./]*) die "invalid EXEMPT_DESTS entry: $cd_tok" ;;
        esac
    done
}

conf_validate() {
    conf_require
    conf_paths_absolute
    conf_inside_phone_root
    case $HOOK_NAME in
        ''|[!a-z]*|*[!a-z0-9-]*) die 'HOOK_NAME must match [a-z][a-z0-9-]*' ;;
    esac
    [ "${#HOOK_NAME}" -le 48 ] || die 'HOOK_NAME is too long'
    for cv_key in SOCKS_PORT HTTP_PORT HEALTH_PORT TPROXY_PORT \
        FW_ALIAS_SOCKS_PORT FW_ALIAS_HTTP_PORT FW_ALIAS_HEALTH_PORT; do
        eval "cv_val=\$$cv_key"
        valid_uint "$cv_val" 1 65535 || die "$cv_key must be 1..65535"
    done
    conf_ports_distinct
    if [ -n "${SSHD_PORT:-}" ]; then
        valid_port "$SSHD_PORT" || die 'SSHD_PORT must be 1..65535 or empty'
    fi
    for cv_key in FW_MARK FW_CLEAR_MARK FW_SET_MARK; do
        eval "cv_val=\$$cv_key"
        case $cv_val in
            0x*/0x*) ;;
            *) die "$cv_key must look like 0xVALUE/0xMASK" ;;
        esac
        case $cv_val in *[!0-9A-Fa-fx/]*) die "$cv_key must look like 0xVALUE/0xMASK" ;; esac
    done
    case $FW_CONNMASK in
        0x*) ;;
        *) die 'FW_CONNMASK must look like 0xMASK' ;;
    esac
    case $FW_CONNMASK in *[!0-9A-Fa-fx]*) die 'FW_CONNMASK must look like 0xMASK' ;; esac
    valid_uint "$FW_TABLE" 1 2147483647 || die 'FW_TABLE must be a positive integer'
    valid_uint "$FW_PRIORITY" 1 32765 || die 'FW_PRIORITY must be 1..32765'
    case $FW_BASELINE_REQUIRED in
        yes|no) ;;
        *) die 'FW_BASELINE_REQUIRED must be yes or no' ;;
    esac
    valid_uint "$GUARD_TICK" 5 86400 || die 'GUARD_TICK must be 5..86400'
    valid_uint "$HEALTH_TIMEOUT" 1 3600 || die 'HEALTH_TIMEOUT must be 1..3600'
    # 1 = run the non-gating drift diagnostic on every tick (the old behaviour);
    # 0 would mean "never", which the guard does not offer.
    valid_uint "$GUARD_MANAGED_EVERY" 1 10000 ||
        die 'GUARD_MANAGED_EVERY must be 1..10000'
    # 0 = probe the external 204 on every tick (the old behaviour).
    valid_uint "$HEALTH_EXTERNAL_EVERY" 0 86400 ||
        die 'HEALTH_EXTERNAL_EVERY must be 0..86400'
    valid_uint "$APPLY_SETTLE_SECONDS" 0 600 || die 'APPLY_SETTLE_SECONDS must be 0..600'
    valid_uint "$SSHD_RETRY_SECONDS" 1 86400 || die 'SSHD_RETRY_SECONDS must be 1..86400'
    valid_uint "$ATTEMPTED_ORPHAN_SECONDS" 60 86400 || die 'ATTEMPTED_ORPHAN_SECONDS must be 60..86400'
    valid_uint "$SAMPLE_PORT_WINDOW_START" 1024 65535 ||
        die 'SAMPLE_PORT_WINDOW_START must be 1024..65535'
    valid_uint "$SAMPLE_PORT_WINDOW_END" 1025 65536 ||
        die 'SAMPLE_PORT_WINDOW_END must be 1025..65536'
    [ "$SAMPLE_PORT_WINDOW_END" -gt "$SAMPLE_PORT_WINDOW_START" ] ||
        die 'SAMPLE_PORT_WINDOW_END must be greater than SAMPLE_PORT_WINDOW_START'
    conf_list_uids
    conf_list_dests
    return 0
}

# Derived names. Scripts below the package use these, never a literal path.
conf_derive() {
    PACKAGE_DIR=$PREFIX
    STATE=$STATE_DIR
    INBOX=$INBOX_DIR
    CONFIG=$STATE/base-config.json
    BOOT_HOOK=$SERVICE_D_DIR/$HOOK_NAME.sh
    ANDROID_SH=$SYSTEM_BIN/sh
    XRAY_ASSET_DIR=${XRAY_BIN%/*}
    # Xray looks up geoip.dat/geosite.dat through XRAY_LOCATION_ASSET. The assets
    # are installed next to the binary, so the variable is derived here and
    # exported: apply (xray run -test) and reload (xray run) both inherit it.
    XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR
    GUARD_LOG=$LOG_DIR/guard.log
    DEVICE_FILE=$PACKAGE_DIR/device-id
    INSTALLED_MANIFEST=$STATE/installed.manifest
    APPLIED_STATE=$STATE/applied.json
    PENDING_STATE=$STATE/pending.json
    RESULT_STATE=$STATE/last_result
    # v1.1 stage B: the transaction engine owns these fixed package paths.
    # CONFIG is the base config build.jq consumes; PARAMS_FILE is the platform
    # params byte string; XRAY_SERVICE_STAT records the pid/starttime/config of
    # the package Xray started for the active generation.
    PLATFORM=android
    PLATFORM_DIR=$PREFIX/platform/android
    PARAMS_FILE=$STATE/params
    SYNC_MODE_FILE=$STATE/sync-mode
    XRAY_SERVICE_STAT=$STATE/xray.stat
    XRAY_HOOKS=$PLATFORM_DIR/v11-hooks.sh
    ADOPT_DIR=$STATE/adopt
}

conf_export() {
    export PHONE_ROOT PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_BIN JQ_BIN BUSYBOX_BIN
    export SYSTEM_BIN SERVICE_D_DIR HOOK_NAME SSHD_BIN SSHD_CONFIG SSHD_LIB SSHD_PORT
    export SOCKS_PORT HTTP_PORT HEALTH_PORT TPROXY_PORT
    export FW_MARK FW_TABLE FW_PRIORITY
    export FW_CLEAR_MARK FW_SET_MARK FW_CONNMASK
    export FW_ALIAS_SOCKS_PORT FW_ALIAS_HTTP_PORT FW_ALIAS_HEALTH_PORT
    export FW_BASELINE_REQUIRED
    export EXEMPT_UIDS EXEMPT_DESTS
    export GUARD_TICK HEALTH_TIMEOUT APPLY_SETTLE_SECONDS SSHD_RETRY_SECONDS
    export ATTEMPTED_ORPHAN_SECONDS SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
    export GUARD_MANAGED_EVERY HEALTH_EXTERNAL_EVERY
    export PACKAGE_DIR STATE INBOX CONFIG BOOT_HOOK ANDROID_SH XRAY_ASSET_DIR XRAY_LOCATION_ASSET
    export GUARD_LOG DEVICE_FILE INSTALLED_MANIFEST APPLIED_STATE PENDING_STATE RESULT_STATE
    export PLATFORM PLATFORM_DIR PARAMS_FILE SYNC_MODE_FILE XRAY_SERVICE_STAT XRAY_HOOKS ADOPT_DIR
    export CONF_FILE
}

# Renders a template into DST. Values cannot contain the sed delimiter or '&'
# (conf_clean_value), so plain substitution is safe. An unrendered placeholder
# is a hard error.
conf_render() { # SRC DST
    cr_src=$1
    cr_dst=$2
    bb sed -e "s|@PREFIX@|$PREFIX|g" \
        -e "s|@PHONE_ROOT@|$PHONE_ROOT|g" \
        -e "s|@STATE_DIR@|$STATE_DIR|g" \
        -e "s|@INBOX_DIR@|$INBOX_DIR|g" \
        -e "s|@LOG_DIR@|$LOG_DIR|g" \
        -e "s|@SYSTEM_BIN@|$SYSTEM_BIN|g" \
        -e "s|@HOOK_NAME@|$HOOK_NAME|g" \
        -- "$cr_src" > "$cr_dst" || return 1
    if bb grep -q '@[A-Z_][A-Z0-9_]*@' "$cr_dst" 2>/dev/null; then
        return 1
    fi
    return 0
}

# Resolves the package root from an entry point's own directory and depth.
pkg_root_from() { # SCRIPT_DIR DEPTH
    prf_dir=$1
    prf_depth=$2
    while [ "$prf_depth" -gt 0 ]; do
        prf_dir=$prf_dir/..
        prf_depth=$((prf_depth - 1))
    done
    abs_dir "$prf_dir"
}
