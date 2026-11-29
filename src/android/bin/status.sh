#!/system/bin/sh
# Read-only status of the installed package.
#
#   status.sh          # key=value, one per line
#   status.sh --json   # one JSON object, same keys
#
# Nothing here writes, starts or stops anything: locks are only classified,
# state files are only read, and the data plane is only queried.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"
. "$PKG_ROOT/lib/json.sh"
. "$PKG_ROOT/lib/sshd.sh"

json=no
case ${1:-} in
    '') ;;
    --json) json=yes ;;
    *) die 'usage: status.sh [--json]' ;;
esac
require_root
conf_load "$PKG_ROOT/config/android.conf"

version=unknown
if regular "$PREFIX/VERSION"; then
    version=$(bb sed -n '1p' "$PREFIX/VERSION" | bb tr -d '\r')
    [ -n "$version" ] || version=unknown
fi
device=
if regular "$DEVICE_FILE"; then
    device=$(bb sed -n '1p' "$DEVICE_FILE" | bb tr -d '\r') || device=
fi
applied_version=$(json_get_nonnull "$APPLIED_STATE" '.applied_version' || true)
snapshot_id=$(json_get_nonnull "$APPLIED_STATE" '.applied_snapshot_id' || true)
last_error=$(json_get_nonnull "$APPLIED_STATE" '.last_error' || true)
last_result=
if regular "$RESULT_STATE"; then
    last_result=$(bb sed -n '1p' "$RESULT_STATE" | bb tr -d '\r') || last_result=
fi
[ -n "$last_result" ] || last_result=$(json_get_nonnull "$APPLIED_STATE" '.last_result' || true)

pending=false
[ ! -e "$PENDING_STATE" ] && [ ! -L "$PENDING_STATE" ] || pending=true
inbox_ready=false
[ ! -e "$INBOX/.ready" ] && [ ! -L "$INBOX/.ready" ] || inbox_ready=true
inbox_attempted=false
[ ! -e "$INBOX/.attempted" ] && [ ! -L "$INBOX/.attempted" ] || inbox_attempted=true

xray=stopped
if xray_identity >/dev/null 2>&1; then xray=running; fi
sshd_port_value=$(sshd_port)
sshd_listening=$(sshd_port_listening "$sshd_port_value")

firewall=unknown
if regular "$PACKAGE_DIR/platform/android/firewall.sh"; then
    if "$ANDROID_SH" "$PACKAGE_DIR/platform/android/firewall.sh" status >/dev/null 2>&1; then
        firewall=ok
    else
        firewall=drift
    fi
fi
guard_lock=$(lock_status "$STATE/guard.lock.d")
apply_lock=$(lock_status "$STATE/apply.lock.d")

set -- \
    prefix "$PREFIX" \
    version "$version" \
    platform android \
    device "$device" \
    config "$CONFIG" \
    xray_bin "$XRAY_BIN" \
    state_dir "$STATE" \
    inbox_dir "$INBOX" \
    applied_version "$applied_version" \
    applied_snapshot_id "$snapshot_id" \
    last_result "$last_result" \
    last_error "$last_error" \
    pending "$pending" \
    inbox_ready "$inbox_ready" \
    inbox_attempted "$inbox_attempted" \
    xray "$xray" \
    firewall "$firewall" \
    sshd_port "$sshd_port_value" \
    sshd_listening "$sshd_listening" \
    guard_lock "$guard_lock" \
    apply_lock "$apply_lock"

if [ "$json" = yes ]; then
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
