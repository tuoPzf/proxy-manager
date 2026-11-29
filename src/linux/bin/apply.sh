#!/bin/sh
# Entry point for a controller-published inbox bundle.
#
#   apply.sh --published [--dry-run] [--measurements FILE] [--out FILE]
#
# It loads config/package.conf, binds the transaction to the device id written
# at install time, and hands the work to core/apply.sh with absolute paths. The
# unit UNIT_PREFIX-apply.service runs this with --published; --published maps to
# the core's --claim-ready, which consumes inbox/.ready exactly once.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/package.conf"

claim=no
dry=no
measurements=
out=
while [ "$#" -gt 0 ]; do
    case $1 in
        --published)
            [ "$claim" = no ] || die 'usage: apply.sh [--published] [--dry-run] [--measurements FILE] [--out FILE]'
            claim=yes
            shift
            ;;
        --dry-run)
            [ "$dry" = no ] || die 'usage: apply.sh [--published] [--dry-run] [--measurements FILE] [--out FILE]'
            dry=yes
            shift
            ;;
        --measurements)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$measurements" ] || die 'usage: apply.sh --measurements FILE'
            measurements=$2
            shift 2
            ;;
        --out)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$out" ] || die 'usage: apply.sh --out FILE'
            out=$2
            shift 2
            ;;
        *)
            die "unknown argument: $1"
            ;;
    esac
done
[ "$claim" = no ] || [ "$dry" = no ] || die 'a published bundle is applied, not rehearsed'

regular "$DEVICE_FILE" || die "device id missing: $DEVICE_FILE (re-run bin/install.sh --device ID)"
[ "$(file_mode "$DEVICE_FILE")" = 600 ] || die "device id must be mode 0600: $DEVICE_FILE"
device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || die 'cannot read device id'
valid_device "$device" || die 'invalid device id'

# The core reads its platform adapter and tool paths from the environment; the
# values are configuration, never compiled in.
export CONFIG=$XRAY_CONFIG
export STATE=$STATE_DIR
export PLATFORM
export PLATFORM_DIR
export XRAY_BIN JQ_BIN CURL_BIN SS_BIN TIMEOUT_BIN
export APPLY_SETTLE_SECONDS
export SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END

if [ "$dry" = yes ]; then
    set -- --dry-run
else
    set --
    [ "$claim" = no ] || set -- --claim-ready
fi
[ -z "$measurements" ] || set -- "$@" --measurements "$measurements"
[ -z "$out" ] || set -- "$@" --out "$out"
exec sh "$PKG_ROOT/core/apply.sh" \
    --device "$device" \
    --inbox "$INBOX_DIR" \
    --state "$STATE_DIR" \
    --base-config "$XRAY_CONFIG" \
    "$@"
