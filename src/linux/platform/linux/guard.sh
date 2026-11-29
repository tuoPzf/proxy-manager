#!/bin/sh
# Health guard for the Linux package. One tick every GUARD_TICK seconds: probe
# the applied configuration, and reload Xray once when the probe fails. It runs
# as the ExecStart of UNIT_PREFIX.service, which passes --tick GUARD_TICK; the
# value is cross-checked against config/package.conf so an edited configuration
# that was never re-rendered cannot silently change the cadence.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/../.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"
conf_load "$PKG_ROOT/config/package.conf"

unit_tick=
while [ "$#" -gt 0 ]; do
    case $1 in
        --tick)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$unit_tick" ] || die 'usage: guard.sh [--tick SECONDS]'
            unit_tick=$2
            shift 2
            ;;
        *) die "unknown argument: $1" ;;
    esac
done
if [ -n "$unit_tick" ]; then
    [ "$unit_tick" = "$GUARD_TICK" ] ||
        die "guard tick $unit_tick does not match GUARD_TICK=$GUARD_TICK; re-run bin/install.sh to re-render units"
fi

health=$PLATFORM_DIR/health.sh
reload=$PLATFORM_DIR/reload.sh
latch=$STATE_DIR/reload-attempted
apply_lock=$STATE_DIR/apply.lock.d
regular "$health" && regular "$reload" || die 'missing platform health hooks'

tick() (
    # The state directory is the only writable location; anything else there is
    # evidence of a different owner and is left alone.
    private_dir "$STATE_DIR" || exit 0
    # Core owns the transaction and records its owner in $apply_lock. This guard
    # takes the same record, so the two exclude each other through the file
    # itself. Busy means a live apply or guard: skip this tick.
    [ ! -L "$apply_lock" ] || exit 0
    if ! lock_acquire "$apply_lock" "$STATE_DIR"; then
        lock_state=$(lock_status "$apply_lock") || lock_state=unknown
        case $lock_state in
            busy) exit 0 ;;
        esac
        printf 'proxy-package: apply lock not acquired (%s); no health or reload this tick\n' \
            "$lock_state" >&2
        exit 1
    fi
    trap 'lock_release "$apply_lock"' 0
    # Never recover a configuration whose apply is unresolved or which this
    # package has not applied. Core owns both flags and the committed rules.
    [ ! -e "$PENDING_STATE" ] && [ ! -L "$PENDING_STATE" ] &&
        [ -f "$APPLIED_STATE" ] && [ ! -L "$APPLIED_STATE" ] || exit 0

    rc=0
    sh "$health" >/dev/null 2>&1 || rc=$?
    case $rc in
        0)
            if [ -d "$latch" ]; then rmdir -- "$latch"; fi
            ;;
        1|124|137)
            if [ -d "$latch" ]; then
                printf '%s\n' 'proxy-package: health still failing; automatic reload suppressed'
                exit 0
            fi
            mkdir -- "$latch" # Set before reload, including if the reload fails.
            if sh "$reload" >/dev/null 2>&1; then
                printf '%s\n' 'proxy-package: health failed; Xray reloaded; awaiting next health check'
            else
                printf '%s\n' 'proxy-package: health failed; Xray reload unsuccessful'
            fi
            ;;
        2)
            if [ -d "$latch" ]; then rmdir -- "$latch"; fi
            printf '%s\n' 'proxy-package: health degraded (expected fail-closed); no reload'
            ;;
        *)
            printf 'proxy-package: health check unavailable (exit %s); no reload\n' "$rc"
            ;;
    esac
)

while :; do
    tick
    sleep "$GUARD_TICK"
done
