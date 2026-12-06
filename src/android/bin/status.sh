#!/system/bin/sh
# Read-only status of the installed package (v1.1 stage B).
#
#   status.sh          # key=value, one per line
#   status.sh --json   # one JSON object, same keys
#
# Nothing here writes, starts or stops anything: the transaction lock is only
# probed, state files are only read, and the data plane is only queried.
set -u
umask 077
# The forced descriptor verdict of contract/lock.sh is a test hook; a
# production entry point never accepts one from its environment.
unset PM_LOCK_FD_INHERIT
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/lock.sh"
. "$PKG_ROOT/lib/json.sh"
# status only probes the lock; when the running shell cannot hand its descriptor
# to flock the probe answers "cannot tell" (2), which the report already shows.
# Re-executing under the BusyBox shell keeps that answer exact on Android.
# A failed re-exec is not an error here: status is read-only, so it reports
# apply_lock=unknown and exits 0 instead of the 76 the write entry points use.
pm_lock_shell_init "$@" || :

json=no
case ${1:-} in
    '') ;;
    --json) json=yes ;;
    *) die 'usage: status.sh [--json]' ;;
esac
require_root
conf_load "$PKG_ROOT/config/android.conf"
conf_export
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH

version=unknown
if regular "$PREFIX/VERSION"; then
    version=$(bb sed -n '1p' "$PREFIX/VERSION" | bb tr -d '\r')
    [ -n "$version" ] || version=unknown
fi
device=
if regular "$DEVICE_FILE"; then
    device=$(bb sed -n '1p' "$DEVICE_FILE" | bb tr -d '\r') || device=
fi
applied_result=$(json_get_nonnull "$APPLIED_STATE" '.result' || true)
applied_snapshot=$(json_get_nonnull "$APPLIED_STATE" '.snapshot_id' || true)
applied_gen=$(json_get_nonnull "$APPLIED_STATE" '.gen' || true)
active=$(bb cat -- "$STATE/active" 2>/dev/null || true)
case $active in ''|*[!0-9a-f]*) active= ;; esac
[ "${#active}" -eq 16 ] || active=
last_result=
if regular "$STATE/receipt-latest.json"; then
    last_result=$(json_get_nonnull "$STATE/receipt-latest.json" '.result' || true)
fi
pending=false
[ ! -e "$STATE/pending.json" ] && [ ! -L "$STATE/pending.json" ] || pending=true
frozen=false
[ ! -e "$STATE/freeze" ] && [ ! -L "$STATE/freeze" ] || frozen=true
attention=false
[ ! -s "$STATE/attention" ] || attention=true

xray=stopped
stat_pid=$(bb sed -n 's/^pid=//p' "$XRAY_SERVICE_STAT" 2>/dev/null | bb sed -n '1p') || stat_pid=
stat_start=$(bb sed -n 's/^starttime=//p' "$XRAY_SERVICE_STAT" 2>/dev/null | bb sed -n '1p') || stat_start=
case $stat_pid in
    ''|*[!0-9]*) ;;
    *)
        if [ -d "/proc/$stat_pid" ] &&
            [ "$(proc_start "$stat_pid" 2>/dev/null)" = "$stat_start" ]; then
            xray=running
        fi
        ;;
esac

firewall=unknown
if regular "$PREFIX/platform/android/firewall.sh"; then
    if "$ANDROID_SH" "$PREFIX/platform/android/firewall.sh" status >/dev/null 2>&1; then
        firewall=ok
    else
        firewall=drift
    fi
fi

apply_lock=unknown
if [ -f "$STATE/apply.lock" ] && [ ! -L "$STATE/apply.lock" ]; then
    pm_lock_probe "$STATE/apply.lock"
    case $? in
        0) apply_lock=held ;;
        1) apply_lock=free ;;
        *) apply_lock=unknown ;;
    esac
fi

set -- \
    prefix "$PREFIX" \
    version "$version" \
    platform android \
    device "$device" \
    base_config "$CONFIG" \
    state_dir "$STATE" \
    inbox_dir "$INBOX" \
    applied_result "$applied_result" \
    applied_snapshot "$applied_snapshot" \
    applied_gen "$applied_gen" \
    active "$active" \
    last_receipt_result "$last_result" \
    pending "$pending" \
    frozen "$frozen" \
    attention "$attention" \
    xray "$xray" \
    firewall "$firewall" \
    apply_lock "$apply_lock"

if [ "$json" = yes ]; then
    json_from_pairs "$@" | "$JQ_BIN" -c '
        .pending = (.pending == "true")
        | .frozen = (.frozen == "true")
        | .attention = (.attention == "true")'
    exit 0
fi
while [ "$#" -ge 2 ]; do
    printf '%s=%s\n' "$1" "$2"
    shift 2
done
