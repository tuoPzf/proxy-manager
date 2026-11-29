#!/system/bin/sh
# Entry point for one controller-published inbox bundle.
#
#   apply.sh --device ID --inbox DIR [--dry-run]
#
# It loads config/android.conf, binds the transaction to the device id written at
# install time, and hands the work to core/apply.sh with absolute paths. A
# legacy transition is not part of this path: platform/android/legacy/migrate.sh
# owns that and refuses to start while this entry is used.
set -eu
umask 077
entry_dir=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$entry_dir/.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
. "$root/lib/lock.sh"
conf_load "$root/config/android.conf"
conf_export

usage() { printf '%s\n' 'Usage: apply.sh --device ID --inbox DIRECTORY [--dry-run]' >&2; exit 2; }
device= inbox= dry=no
while [ "$#" -ne 0 ]; do
    if [ "$1" = --dry-run ]; then dry=yes; shift; continue; fi
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    case $1 in
        --device) [ -z "$device" ] || usage; device=$2 ;;
        --inbox) [ -z "$inbox" ] || usage; inbox=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$device" ] && [ -n "$inbox" ] || usage
regular "$root/core/apply.sh" || die 'missing package core/apply.sh'
[ "$root" = "$PACKAGE_DIR" ] && [ "$(id -u)" = 0 ] && private_dir "$STATE" || die 'run the installed apply entry as root'

# Every refusal before the core runs still leaves a dispatchable receipt: the
# guard only retires a claimed marker after a terminal last_result.
receipt_fail() {
    rf_code=${1:-unknown}
    case $rf_code in ''|*[!a-z0-9-]*) rf_code=unknown ;; esac
    [ "${dry:-no}" = no ] || return 0
    [ "$(id -u)" = 0 ] || return 0
    private_dir "$STATE" || return 0
    rf_tmp=$(bb mktemp "$STATE/.last_result.XXXXXXXX") || return 0
    if ! printf '%s\n' failed > "$rf_tmp" || ! bb chmod 600 "$rf_tmp" ||
       ! bb mv -fT -- "$rf_tmp" "$RESULT_STATE"; then
        bb rm -f -- "$rf_tmp"
    fi
    rf_tmp=$(bb mktemp "$STATE/.last_error.XXXXXXXX") || return 0
    if ! printf '%s\n' "$rf_code" > "$rf_tmp" || ! bb chmod 600 "$rf_tmp" ||
       ! bb mv -fT -- "$rf_tmp" "$STATE/last_error"; then
        bb rm -f -- "$rf_tmp"
    fi
    return 0
}
# A migration marker means the optional legacy transition owns this device; the
# regular apply must not replace the base behind it.
if migration_pending; then
    receipt_fail migration-pending
    die 'a migration marker exists; settle it with platform/android/legacy/migrate.sh'
fi
regular "$inbox/devices.json" && "$JQ_BIN" -es --arg id "$device" --arg c "$CONFIG" \
    --arg s "$STATE" --arg d "$PACKAGE_DIR" --argjson p "$HEALTH_PORT" '
    select(length==1) | [.[0].devices[] | select(.id==$id)] | select(length==1) | .[0] |
    .platform=="android" and .paths.config==$c and .paths.state==$s and .paths.package==$d and .health_port==$p
    ' "$inbox/devices.json" >/dev/null 2>&1 || { receipt_fail device-mismatch; die 'Android device entry does not match installed paths/health port'; }
if [ "$dry" = no ]; then
    boot_registered || { receipt_fail boot-hook-missing; die 'phone runtime not ready for apply'; }
    apply_allowed || { receipt_fail device-disabled; die 'phone runtime not ready for apply'; }
    health_listener || { receipt_fail runtime-not-ready; die 'phone runtime not ready for apply'; }
fi
# The core reads its platform adapter and tools from the environment; the values
# are configuration, never compiled in.
CONFIG=$CONFIG; STATE=$STATE; PLATFORM=android; PLATFORM_DIR=$PACKAGE_DIR/platform/android
JQ=$JQ_BIN; XRAY=$XRAY_BIN; CURL=$SYSTEM_BIN/curl; SS=$SYSTEM_BIN/ss
PATH=$PACKAGE_DIR/bin:$PATH
export CONFIG STATE PLATFORM PLATFORM_DIR JQ XRAY CURL SS PATH
export JQ_BIN XRAY_BIN HEALTH_TIMEOUT APPLY_SETTLE_SECONDS
export SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
export SOCKS_PORT HTTP_PORT HEALTH_PORT TPROXY_PORT
set -- --device "$device" --inbox "$inbox" --state "$STATE" --base-config "$CONFIG"
[ "$dry" = no ] || set -- "$@" --dry-run
exec "$ANDROID_SH" "$root/core/apply.sh" "$@"
