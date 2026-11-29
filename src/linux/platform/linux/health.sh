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
        config=$XRAY_CONFIG
        applied=$APPLIED_STATE
        [ -f "$applied" ] && [ ! -L "$applied" ] || exit 125
        port=$("$JQ_BIN" -ers 'select(length==1) | .[0] | select(.applied_version!=null)
             | .health_port | select(type=="number" and floor==.)' "$applied" 2>/dev/null) || exit 125
        rules=$(mktemp "$STATE_DIR/.health-rules.XXXXXXXX") || exit 125
        trap 'rm -f -- "$rules"' 0
        trap 'exit 125' HUP INT TERM
        "$JQ_BIN" -ces 'select(length==1) | .[0].rules | objects' "$applied" > "$rules" 2>/dev/null || exit 125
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
export JQ CURL
if [ "$#" -eq 3 ]; then
    exec "$TIMEOUT_BIN" -k 5s "$HEALTH_TIMEOUT" "$core" "$config" "$rules" "socks5h://127.0.0.1:$port"
fi
"$TIMEOUT_BIN" -k 5s "$HEALTH_TIMEOUT" "$core" "$config" "$rules" "socks5h://127.0.0.1:$port"
