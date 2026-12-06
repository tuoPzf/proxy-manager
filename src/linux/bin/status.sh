#!/bin/sh
# Read-only status of the installed package.
#
#   status.sh          # key=value, one per line
#   status.sh --json   # one JSON object, same keys
#
# Nothing here writes, starts or stops anything: services are queried with
# systemctl is-active, locks are only classified, state files are only read.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/json.sh"
. "$PKG_ROOT/contract/lock.sh"

json=no
case ${1:-} in
    '') ;;
    --json) json=yes ;;
    *) die 'usage: status.sh [--json]' ;;
esac
require_root
conf_load "$PKG_ROOT/config/package.conf"

unit_state() { # UNIT
    us_state=
    if have_bin "$SYSTEMCTL_BIN" && have_bin "$TIMEOUT_BIN"; then
        us_state=$("$TIMEOUT_BIN" -k 1s 5s "$SYSTEMCTL_BIN" is-active "$1" 2>/dev/null) || :
    fi
    [ -n "$us_state" ] || us_state=unknown
    printf '%s\n' "$us_state"
}

lock_class() { # LOCKFILE -> busy|free|unknown
    lc_rc=0
    pm_lock_probe "$1" 2>/dev/null || lc_rc=$?
    case $lc_rc in
        0) printf 'busy\n' ;;
        1) printf 'free\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

version=unknown
if regular "$PREFIX/VERSION"; then
    version=$(sed -n '1p' "$PREFIX/VERSION" | tr -d '\r')
    [ -n "$version" ] || version=unknown
fi
device=
if regular "$DEVICE_FILE"; then
    device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || device=
fi
applied_version=$(json_get_nonnull "$APPLIED_STATE" '.version' || true)
snapshot_id=$(json_get_nonnull "$APPLIED_STATE" '.snapshot_id' || true)
applied_gen=$(json_get_nonnull "$APPLIED_STATE" '.gen' || true)
last_error=''
last_result=$(json_get_nonnull "$APPLIED_STATE" '.result' || true)

pending=false
[ ! -e "$PENDING_STATE" ] && [ ! -L "$PENDING_STATE" ] || pending=true
inbox_ready=false
for b in "$INBOX_DIR"/bundle-*; do
    [ -d "$b" ] && [ ! -L "$b" ] && [ -f "$b/bundle.json" ] && inbox_ready=true
done
inbox_attempted=false
for b in "$INBOX_DIR"/claimed-*; do
    [ -d "$b" ] && [ ! -L "$b" ] && inbox_attempted=true
done

service=$(unit_state "$GUARD_UNIT")
apply_service=$(unit_state "$APPLY_UNIT")
timer_service=$(unit_state "$TIMER_UNIT")
lock_apply=$(lock_class "$STATE_DIR/apply.lock")
# install/upgrade/uninstall take the same kernel transaction lock, so the
# installer view is the transaction view (one kernel flock for all writers).
lock_install=$lock_apply

set -- \
    prefix "$PREFIX" \
    version "$version" \
    platform "$PLATFORM" \
    device "$device" \
    xray_unit "$XRAY_UNIT" \
    xray_config "$XRAY_CONFIG" \
    state_dir "$STATE_DIR" \
    inbox_dir "$INBOX_DIR" \
    applied_version "$applied_version" \
    applied_snapshot_id "$snapshot_id" \
    last_result "$last_result" \
    last_error "$last_error" \
    pending "$pending" \
    inbox_ready "$inbox_ready" \
    inbox_attempted "$inbox_attempted" \
    service "$service" \
    apply_service "$apply_service" \
    timer "$timer_service" \
    lock_apply "$lock_apply" \
    lock_install "$lock_install"

if [ "$json" = yes ]; then
    # Booleans stay typed in JSON; the key=value form keeps them as words.
    json_from_pairs "$@" | "$JQ_BIN" -c '
        .pending = (.pending == "true")
        | .inbox_ready = (.inbox_ready == "true")
        | .inbox_attempted = (.inbox_attempted == "true")'
    exit 0
fi
while [ "$#" -ge 2 ]; do
    printf '%s=%s\n' "$1" "$2"
    shift 2
done
