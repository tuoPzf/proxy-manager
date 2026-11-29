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
. "$PKG_ROOT/lib/lock.sh"
. "$PKG_ROOT/lib/json.sh"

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

version=unknown
if regular "$PREFIX/VERSION"; then
    version=$(sed -n '1p' "$PREFIX/VERSION" | tr -d '\r')
    [ -n "$version" ] || version=unknown
fi
device=
if regular "$DEVICE_FILE"; then
    device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || device=
fi
applied_version=$(json_get_nonnull "$APPLIED_STATE" '.applied_version' || true)
snapshot_id=$(json_get_nonnull "$APPLIED_STATE" '.applied_snapshot_id' || true)
last_error=$(json_get_nonnull "$APPLIED_STATE" '.last_error' || true)
last_result=
if regular "$RESULT_STATE"; then
    last_result=$(sed -n '1p' "$RESULT_STATE" | tr -d '\r') || last_result=
fi
[ -n "$last_result" ] || last_result=$(json_get_nonnull "$APPLIED_STATE" '.last_result' || true)

pending=false
[ ! -e "$PENDING_STATE" ] && [ ! -L "$PENDING_STATE" ] || pending=true
inbox_ready=false
[ ! -e "$INBOX_DIR/.ready" ] && [ ! -L "$INBOX_DIR/.ready" ] || inbox_ready=true
inbox_attempted=false
[ ! -e "$INBOX_DIR/.attempted" ] && [ ! -L "$INBOX_DIR/.attempted" ] || inbox_attempted=true

service=$(unit_state "$GUARD_UNIT")
apply_service=$(unit_state "$APPLY_UNIT")
timer_service=$(unit_state "$TIMER_UNIT")
lock_apply=$(lock_status "$STATE_DIR/apply.lock.d")
lock_install=$(lock_status "$STATE_DIR/install.lock.d")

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
