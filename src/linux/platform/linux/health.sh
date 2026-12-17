#!/bin/sh
# Read-only health probe for the applied configuration.
#
#   health.sh                                   # derive port and rules from state
#   health.sh CONFIG RULES PORT                 # explicit, used by core/apply.sh
#
# Exit states are those of core/check-pools.sh: 0 healthy, 2 degraded
# (fail-closed by design), 1 failure, 125 the probe itself is unavailable.
set -eu
DIE_STATUS=125
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/../.." && pwd) || exit 125
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/package.conf"
umask 077

case $# in
    0)
        active=$(tr -d '\r\n' < "$STATE_DIR/active" 2>/dev/null) || exit 125
        case $active in ''|*[!A-Za-z0-9_-]*) exit 125 ;; esac
        config=$STATE_DIR/generations/$active/config.json
        rules=$STATE_DIR/generations/$active/rules.json
        [ -f "$config" ] && [ ! -L "$config" ] || exit 125
        [ -f "$rules" ] && [ ! -L "$rules" ] || exit 125
        port=$("$JQ_BIN" -er '[.inbounds[] | select(.tag=="pm-health-socks")] | select(length==1) | .[0]
             | select(.listen=="127.0.0.1" and .protocol=="socks" and .settings.auth=="noauth" and .settings.udp==false)
             | .port | select(type=="number" and floor==. and .>=1 and .<=65535)' "$config" 2>/dev/null) || exit 125
        ;;
    3)
        config=$1
        rules=$2
        port=$3
        ;;
    *)
        printf 'Usage: %s [CONFIG RULES PORT]\n' "$0" >&2
        exit 2
        ;;
esac
core=$PKG_ROOT/core/check-pools.sh
[ -f "$core" ] && [ -x "$core" ] || { printf '%s\n' 'proxy-package: missing executable core/check-pools.sh' >&2; exit 125; }
[ -r "$config" ] && [ -r "$rules" ] || { printf '%s\n' 'proxy-package: health inputs are unavailable' >&2; exit 125; }
valid_uint "$port" 1 65535 || exit 125
JQ=$JQ_BIN
CURL=$CURL_BIN
XRAY=$XRAY_BIN
SS=$SS_BIN
XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR
TMPDIR=${TMPDIR:-/tmp}
HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-60}
export JQ CURL XRAY SS XRAY_LOCATION_ASSET TMPDIR HEALTH_TIMEOUT
export SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
if [ "$#" -eq 3 ]; then
    exec "$TIMEOUT_BIN" -k 5s "$HEALTH_TIMEOUT" "$core" "$config" "$rules" "socks5h://127.0.0.1:$port"
fi
"$TIMEOUT_BIN" -k 5s "$HEALTH_TIMEOUT" "$core" "$config" "$rules" "socks5h://127.0.0.1:$port"
