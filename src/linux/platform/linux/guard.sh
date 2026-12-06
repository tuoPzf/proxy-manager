#!/bin/sh
# Health guard for the Linux package (v1.1 stage B).
#
# One tick hands a read-only health observation to core/apply-v11.sh --guard:
# the engine takes the same transaction lock as apply, resolves the active
# generation and calls platform_health. It never reconciles, claims, restarts or
# writes state on this path; a busy lock (a live apply) is simply skipped.
#
#   guard.sh --tick SECONDS
#
# --tick is cross-checked against config/package.conf so an edited configuration
# that was never re-rendered cannot silently change the cadence.
set -u
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/../.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/package.conf"
# Only the configured jq may be used; never let the hooks fall back to PATH.
export JQ_BIN

unit_tick=
once=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --tick)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$unit_tick" ] || die 'usage: guard.sh [--tick SECONDS] [--once]'
            unit_tick=$2
            shift 2
            ;;
        --once) [ "$once" = no ] || die 'usage: guard.sh [--tick SECONDS] [--once]'; once=yes; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [ -n "$unit_tick" ]; then
    [ "$unit_tick" = "$GUARD_TICK" ] ||
        die "guard tick $unit_tick does not match GUARD_TICK=$GUARD_TICK; re-run bin/install.sh to re-render units"
fi

hooks=$PLATFORM_DIR/v11-hooks.sh
regular "$hooks" || die "missing platform hooks: $hooks"

export V11_PKG_ROOT=$PKG_ROOT
export V11_STATE_DIR=$STATE_DIR
export V11_XRAY_BIN=$XRAY_BIN
export V11_XRAY_UNIT=$XRAY_UNIT
export V11_SYSTEMCTL_BIN=$SYSTEMCTL_BIN
export V11_TIMEOUT_BIN=$TIMEOUT_BIN
export V11_CURL_BIN=$CURL_BIN
export V11_JQ_BIN=$JQ_BIN
export V11_HEALTH_URL=${V11_HEALTH_URL:-https://www.gstatic.com/generate_204}
export V11_SERVICE_TIMEOUT=${V11_SERVICE_TIMEOUT:-90}
export V11_HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-30}
export V11_XRAY_TARGET_ENV=$XRAY_TARGET_ENV
export V11_SERVICE_STAT=$XRAY_SERVICE_STAT
export TMPDIR=${TMPDIR:-/tmp}

run_tick() { sh "$PKG_ROOT/core/apply-v11.sh" --state "$STATE_DIR" --guard --hooks "$hooks"; }

if [ "$once" = yes ]; then
    run_tick
    exit $?
fi
# Type=simple unit: one read-only observation per tick, forever. A failed or
# busy tick is not a service failure, so the loop keeps the cadence.
while :; do
    run_tick >/dev/null 2>&1 || :
    sleep "$GUARD_TICK"
done
