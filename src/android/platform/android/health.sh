#!/system/bin/sh
# Read-only health probe for one applied configuration.
#
#   health.sh CONFIG RULES HEALTH_PORT
#
# Exit states are those of core/check-pools.sh: 0 healthy, 2 degraded
# (fail-closed by design), 1 failure, 125 the probe itself is unavailable.
set -eu
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
conf_load "$root/config/android.conf"
conf_export
case $# in
    3) config=$1; rules=$2; port=$3 ;;
    *) printf '%s\n' 'Usage: health.sh CONFIG RULES HEALTH_PORT' >&2; exit 125 ;;
esac
core=$root/core/check-pools.sh
valid_port "$port" && [ "$port" = "$HEALTH_PORT" ] && regular "$config" && regular "$rules" &&
    regular "$core" && [ -x "$JQ_BIN" ] && [ -x "$BUSYBOX_BIN" ] || exit 125
JQ=$JQ_BIN CURL=$SYSTEM_BIN/curl
export JQ CURL
# exec preserves the core's 0/2/1 and BusyBox's native timeout status.
exec "$BUSYBOX_BIN" timeout -k 5 "$HEALTH_TIMEOUT" "$ANDROID_SH" "$core" "$config" "$rules" "socks5h://127.0.0.1:$port"
