#!/bin/sh
# Package configuration: parse, validate, derive. Sourced by every entry point.
#
# config/package.conf is a root-owned KEY=VALUE file (0600 or 0400). Only the
# keys in CONF_KEYS are read; every value is checked against its kind before it
# is used. The file is parsed line by line: it is never sourced and no value is
# ever evaluated as shell. A missing key, an unknown key, a duplicate key or a
# value of the wrong kind stops the caller before anything is written.

CONF_KEYS='PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_CONFIG BASE_CONFIG XRAY_ASSET_DIR XRAY_ASSET_DROPIN
XRAY_BIN JQ_BIN CURL_BIN SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN SYSTEMD_UNIT_DIR
LOGROTATE_DIR XRAY_UNIT UNIT_PREFIX PLATFORM GUARD_TICK
SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END'
# Retired keys from the removed network-health gate. They are still accepted
# (and ignored) so an existing configuration keeps parsing across an upgrade;
# they are not part of the required key set and never reach the runtime.
RETIRED_CONF_KEYS='HEALTH_TIMEOUT APPLY_SETTLE_SECONDS'

conf_keys() { printf '%s\n' $CONF_KEYS; }

conf_has_key() { # KEY
    case " $(printf '%s' "$CONF_KEYS" | tr '\n' ' ') " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

conf_is_retired_key() { # KEY
    case " $(printf '%s' "$RETIRED_CONF_KEYS" | tr '\n' ' ') " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

# Strips one pair of surrounding double quotes and enforces the value charset.
# The charset deliberately excludes whitespace, quotes, backslashes, '$', '`',
# '|', '&', ';' and '..' so a value is always safe to interpolate unquoted and
# safe as a sed replacement in conf_render.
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
    case $ccv in *[!A-Za-z0-9._:/@+=,-]*) return 1 ;; esac
    case $ccv in *..*) return 1 ;; esac
    CCV=$ccv
    return 0
}

conf_load() { # FILE
    cl_file=$1
    [ -n "$cl_file" ] || die 'no configuration file given'
    regular "$cl_file" || die "configuration is not a regular file: $cl_file"
    [ "$(file_uid "$cl_file")" = 0 ] || die "configuration must be owned by root: $cl_file"
    case $(file_mode "$cl_file") in
        600|400) ;;
        *) die "configuration mode must be 0600 or 0400: $cl_file" ;;
    esac
    cl_seen=' '
    cl_lineno=0
    while IFS= read -r cl_raw || [ -n "$cl_raw" ]; do
        cl_lineno=$((cl_lineno + 1))
        cl_line=$(printf '%s' "$cl_raw" | tr -d '\r')
        case $cl_line in ''|'#'*) continue ;; esac
        case $cl_line in [A-Z_]*=*) ;; *) die "invalid configuration line $cl_lineno" ;; esac
        cl_key=${cl_line%%=*}
        cl_val=${cl_line#*=}
        case $cl_key in *[!A-Z0-9_]*) die "invalid configuration key at line $cl_lineno" ;; esac
        if conf_is_retired_key "$cl_key"; then
            case $cl_seen in *" $cl_key "*) die "duplicate configuration key: $cl_key" ;; esac
            cl_seen="$cl_seen$cl_key "
            continue
        fi
        conf_has_key "$cl_key" || die "unknown configuration key: $cl_key"
        case $cl_seen in *" $cl_key "*) die "duplicate configuration key: $cl_key" ;; esac
        cl_seen="$cl_seen$cl_key "
        conf_clean_value "$cl_val" || die "invalid value for $cl_key (line $cl_lineno)"
        eval "$cl_key=\$CCV"
    done < "$cl_file"
    CONF_FILE=$cl_file
    conf_normalize
    conf_validate
    conf_derive
}

# Strips a trailing slash from every path key (a lone "/" is kept) so derived
# paths never contain "//" and comparisons are exact.
conf_normalize() {
    for cn_key in PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_CONFIG BASE_CONFIG XRAY_ASSET_DIR \
        XRAY_BIN JQ_BIN CURL_BIN SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN SYSTEMD_UNIT_DIR \
        LOGROTATE_DIR; do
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
        eval "cr_val=\${$cr_key:-}"
        [ -n "$cr_val" ] || die "missing required configuration key: $cr_key"
    done
}

conf_validate() {
    conf_require
    for cv_key in PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_CONFIG BASE_CONFIG XRAY_ASSET_DIR \
        XRAY_ASSET_DROPIN XRAY_BIN JQ_BIN CURL_BIN SS_BIN TIMEOUT_BIN FLOCK_BIN \
        SYSTEMCTL_BIN SYSTEMD_UNIT_DIR LOGROTATE_DIR; do
        eval "cv_val=\$$cv_key"
        valid_abs "$cv_val" || die "$cv_key must be an absolute path"
    done
    valid_unit_name "$XRAY_UNIT" || die 'XRAY_UNIT must be a systemd unit name'
    valid_unit_prefix "$UNIT_PREFIX" || die 'UNIT_PREFIX must match [a-z][a-z0-9-]* (max 32)'
    case $PLATFORM in
        ''|[!a-z]*|*[!a-z0-9-]*) die 'PLATFORM must match [a-z][a-z0-9-]*' ;;
    esac
    valid_uint "$GUARD_TICK" 1 86400 || die 'GUARD_TICK must be 1..86400'
    valid_uint "$SAMPLE_PORT_WINDOW_START" 1024 65535 ||
        die 'SAMPLE_PORT_WINDOW_START must be 1024..65535'
    valid_uint "$SAMPLE_PORT_WINDOW_END" 1025 65536 ||
        die 'SAMPLE_PORT_WINDOW_END must be 1025..65536'
    [ "$SAMPLE_PORT_WINDOW_END" -gt "$SAMPLE_PORT_WINDOW_START" ] ||
        die 'SAMPLE_PORT_WINDOW_END must be greater than SAMPLE_PORT_WINDOW_START'
}

conf_derive() {
    PLATFORM_DIR=$PREFIX/platform/$PLATFORM
    GUARD_UNIT=$UNIT_PREFIX.service
    APPLY_UNIT=$UNIT_PREFIX-apply.service
    TIMER_UNIT=$UNIT_PREFIX.timer
    LOGROTATE_FILE=$LOGROTATE_DIR/$UNIT_PREFIX
    # The drop-in lives beside the Xray unit and tells it where the geo data this
    # package publishes is; XRAY_ASSET_DROPIN_DIR is its (package-created) parent.
    XRAY_ASSET_DROPIN_DIR=${XRAY_ASSET_DROPIN%/*}
    DEVICE_FILE=$STATE_DIR/device-id
    INSTALLED_MANIFEST=$STATE_DIR/installed.manifest
    GUARD_LOG=$LOG_DIR/guard.log
    APPLIED_STATE=$STATE_DIR/applied.json
    PENDING_STATE=$STATE_DIR/pending.json
    RESULT_STATE=$STATE_DIR/last_result
    # v1.1 stage B: the transaction engine reads its base config and its
    # platform params from fixed package paths, and drives the Xray unit through
    # the EnvironmentFile below (PM_XRAY_CONFIG=<generation>/config.json).
    PARAMS_FILE=$STATE_DIR/params
    SYNC_MODE_FILE=$STATE_DIR/sync-mode
    XRAY_TARGET_ENV=$STATE_DIR/xray-target.env
    XRAY_SERVICE_STAT=$STATE_DIR/service.stat
    XRAY_ADOPT_DROPIN_DIR=$SYSTEMD_UNIT_DIR/$XRAY_UNIT.d
    XRAY_ADOPT_DROPIN=$XRAY_ADOPT_DROPIN_DIR/10-proxy-manager.conf
    ADOPT_DIR=$STATE_DIR/adopt
    # Package-owned destinations for the bundled payload. The vendored
    # Xray/jq/curl are published here (never on a system path), and the geo
    # assets sit beside them so the package's own drop-in can point the running
    # Xray at a directory this installation owns. bin/install.sh renders the
    # three binary keys and XRAY_ASSET_DIR of the installed configuration to
    # these paths for a bundled install.
    BIN_DIR=$PREFIX/bin
    BUNDLE_ASSET_DIR=$PREFIX/share/xray
}

conf_export() {
    export PREFIX STATE_DIR INBOX_DIR LOG_DIR XRAY_CONFIG XRAY_ASSET_DIR XRAY_ASSET_DROPIN
    export XRAY_BIN JQ_BIN CURL_BIN
    export SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN SYSTEMD_UNIT_DIR LOGROTATE_DIR
    export XRAY_UNIT UNIT_PREFIX PLATFORM GUARD_TICK
    export SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
    export PLATFORM_DIR GUARD_UNIT APPLY_UNIT TIMER_UNIT LOGROTATE_FILE
    export XRAY_ASSET_DROPIN_DIR
    export DEVICE_FILE INSTALLED_MANIFEST GUARD_LOG APPLIED_STATE PENDING_STATE
    export RESULT_STATE CONF_FILE
    export BASE_CONFIG PARAMS_FILE SYNC_MODE_FILE XRAY_TARGET_ENV XRAY_SERVICE_STAT
    export XRAY_ADOPT_DROPIN_DIR XRAY_ADOPT_DROPIN ADOPT_DIR
    export BIN_DIR BUNDLE_ASSET_DIR
}

# Renders a unit or logrotate template. The value charset enforced by
# conf_clean_value cannot contain the sed delimiter or '&', so plain
# substitution is safe. A placeholder left unrendered is an error.
conf_render() { # SRC DST
    cr_src=$1
    cr_dst=$2
    sed -e "s|@PREFIX@|$PREFIX|g" \
        -e "s|@PLATFORM_DIR@|$PLATFORM_DIR|g" \
        -e "s|@STATE_DIR@|$STATE_DIR|g" \
        -e "s|@INBOX_DIR@|$INBOX_DIR|g" \
        -e "s|@LOG_DIR@|$LOG_DIR|g" \
        -e "s|@XRAY_CONFIG@|$XRAY_CONFIG|g" \
        -e "s|@XRAY_ASSET_DIR@|$XRAY_ASSET_DIR|g" \
        -e "s|@XRAY_BIN@|$XRAY_BIN|g" \
        -e "s|@BASE_CONFIG@|$BASE_CONFIG|g" \
        -e "s|@XRAY_TARGET_ENV@|$XRAY_TARGET_ENV|g" \
        -e "s|@XRAY_ADOPT_DROPIN@|$XRAY_ADOPT_DROPIN|g" \
        -e "s|@XRAY_UNIT@|$XRAY_UNIT|g" \
        -e "s|@UNIT_PREFIX@|$UNIT_PREFIX|g" \
        -e "s|@GUARD_TICK@|$GUARD_TICK|g" \
        -- "$cr_src" > "$cr_dst" || return 1
    if grep -q '@[A-Z_][A-Z0-9_]*@' "$cr_dst" 2>/dev/null; then
        return 1
    fi
    return 0
}

# Resolves the package root from an entry point's own path. Depth is the number
# of directory levels between PKG_ROOT and the script (bin=1, platform/linux=2).
pkg_root_from() { # SCRIPT_DIR DEPTH
    prf_dir=$1
    prf_depth=$2
    while [ "$prf_depth" -gt 0 ]; do
        prf_dir=$prf_dir/..
        prf_depth=$((prf_depth - 1))
    done
    abs_dir "$prf_dir"
}
