#!/bin/sh
# Reload the Xray unit named by XRAY_UNIT. Called by core/apply.sh after the
# candidate configuration is in place, and by the guard after one failed health
# tick. Nothing here starts a unit that is not already running.
set -eu
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/../.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/package.conf"

if ! "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" --job-mode=fail try-restart "$XRAY_UNIT"; then
    printf 'proxy-package: %s try-restart failed\n' "$XRAY_UNIT" >&2
    exit 1
fi
if ! "$TIMEOUT_BIN" -k 5s 10s "$SYSTEMCTL_BIN" is-active --quiet "$XRAY_UNIT"; then
    printf 'proxy-package: %s is not active after try-restart\n' "$XRAY_UNIT" >&2
    exit 1
fi
