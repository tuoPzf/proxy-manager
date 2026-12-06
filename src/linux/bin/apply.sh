#!/bin/sh
# Entry point for a controller-published inbox bundle (v1.1 stage B).
#
#   apply.sh --published [--dry-run] [--measurements FILE] [--out FILE]
#
# The transaction itself is core/apply-v11.sh: one exclusive flock over
# state/apply.lock, reconcile -> claim -> verify -> generation -> pending ->
# activate -> restart -> verify -> health -> commit, with receipts and rollback.
# This script only loads config/package.conf, binds the transaction to the
# device id written at install time, and exports the Linux hook environment.
#
# Flag semantics under v1.1:
#   --published   apply the published inbox bundle (the unit runs this). v1.1
#                 has no separate "claim" trigger: every run claims at most one
#                 committed bundle.
#   --dry-run      build the next committed bundle's candidate config, run
#                  `xray run -test`, write it to --out (or a temp path), and do
#                 not touch state or the service.
#   --measurements FILE
#                 accepted for compatibility only. The device ranks the
#                 snapshot itself (core/sample.sh + score.jq through
#                 platform_measure); the controller's run.json is not a
#                 ranking and FILE is not consumed.
#   --out FILE     candidate destination for --dry-run.
#
# Exit codes are those of core/apply-v11.sh (0 applied/skipped/idle, 1 failed,
# 10 frozen, 75 busy, 76 lock unavailable, 78 state write failed).
set -u
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/package.conf"
# The configured jq is the only jq the transaction may use: export it
# explicitly so hooks and the engine never fall back to PATH.
export JQ_BIN

usage() {
    printf '%s\n' 'usage: apply.sh [--published] [--dry-run] [--measurements FILE] [--out FILE]' >&2
    exit 2
}
published=no
dry=no
measurements=
out=
while [ "$#" -gt 0 ]; do
    case $1 in
        --published) [ "$published" = no ] || usage; published=yes; shift ;;
        --dry-run) [ "$dry" = no ] || usage; dry=yes; shift ;;
        --measurements)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$measurements" ] || usage
            measurements=$2; shift 2 ;;
        --out)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$out" ] || usage
            out=$2; shift 2 ;;
        *) usage ;;
    esac
done
[ "$dry" = no ] || [ "$published" = no ] || die '--dry-run and --published are mutually exclusive'

regular "$DEVICE_FILE" || die "device id missing: $DEVICE_FILE (run bin/install.sh --device ID)"
[ "$(file_mode "$DEVICE_FILE")" = 600 ] || die "device id must be mode 0600: $DEVICE_FILE"
device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || die 'cannot read device id'
valid_device "$device" || die 'invalid device id'

engine=unknown
if regular "$PKG_ROOT/VERSION"; then
    engine=$(sed -n '1p' "$PKG_ROOT/VERSION" | tr -d '\r')
fi
case $engine in ''|*[!A-Za-z0-9._+-]*) engine=unknown ;; esac

# Platform params that influence generation. Linux generation is fully derived
# from the device bundle + base config, so the only fixed key is the platform
# name; the health port is a device property carried in devices.json.
if ! regular "$PARAMS_FILE"; then
    [ -d "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ] || die "state directory is missing: $STATE_DIR"
    printf 'platform=linux\000' > "$PARAMS_FILE" 2>/dev/null || die 'cannot write params file'
    chmod 600 -- "$PARAMS_FILE" 2>/dev/null || die 'cannot secure params file'
fi
regular "$BASE_CONFIG" || die "base config missing: $BASE_CONFIG (run bin/install.sh)"

# Environment the Linux hooks and the engine consume. Nothing is resolved via
# PATH beyond what the configuration names.
export V11_PKG_ROOT=$PKG_ROOT
export V11_STATE_DIR=$STATE_DIR
export V11_XRAY_BIN=$XRAY_BIN
export V11_XRAY_UNIT=$XRAY_UNIT
export V11_SYSTEMCTL_BIN=$SYSTEMCTL_BIN
export V11_TIMEOUT_BIN=$TIMEOUT_BIN
export V11_CURL_BIN=$CURL_BIN
export V11_SS_BIN=$SS_BIN
export V11_JQ_BIN=$JQ_BIN
export SAMPLE_PORT_WINDOW_START=$SAMPLE_PORT_WINDOW_START
export SAMPLE_PORT_WINDOW_END=$SAMPLE_PORT_WINDOW_END
# The transaction is bound to the install-time device id; platform_measure uses
# it to select the device entry (health port, DNS) it probes from.
export V11_DEVICE_ID=$device
export V11_HEALTH_URL=${V11_HEALTH_URL:-https://www.gstatic.com/generate_204}
export V11_SERVICE_TIMEOUT=${V11_SERVICE_TIMEOUT:-90}
export V11_HEALTH_TIMEOUT=${HEALTH_TIMEOUT:-30}
export V11_XRAY_TARGET_ENV=$XRAY_TARGET_ENV
export V11_SERVICE_STAT=$XRAY_SERVICE_STAT
# The transaction keeps the health probe's pool status lines as evidence when a
# candidate commits degraded or fails. The guard path never sets this, so a
# read-only tick still writes nothing.
export V11_HEALTH_EVIDENCE=$STATE_DIR/diagnostics
# The params file has a single fixed key on Linux.
export PM_REQUIRED_PARAM_KEYS=platform
# Keep transaction temporaries off shared /tmp unless the operator set one.
export TMPDIR=${TMPDIR:-/tmp}

hooks=$PLATFORM_DIR/v11-hooks.sh
regular "$hooks" || die "missing platform hooks: $hooks"

if [ "$dry" = yes ]; then
    # Build the newest committed bundle's candidate without claiming it.
    [ -d "$INBOX_DIR" ] || die "inbox directory is missing: $INBOX_DIR"
    list=$(mktemp) || die 'cannot stage bundle list'
    trap 'rm -f -- "$list"' 0
    for d in "$INBOX_DIR"/bundle-*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        [ -f "$d/bundle.json" ] && [ ! -L "$d/bundle.json" ] || continue
        ver=$("$JQ_BIN" -er '.version' "$d/snapshot.json" 2>/dev/null) || continue
        case $ver in ''|*[!0-9]*) continue ;; esac
        att=$("$JQ_BIN" -er '.attempt_id' "$d/bundle.json" 2>/dev/null) || continue
        printf '%s\t%s\t%s\n' "$ver" "$att" "$d" >> "$list"
    done
    [ -s "$list" ] || die 'no committed bundle in the inbox'
    pick=$(LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2r "$list" | sed -n '1p')
    src=$(printf '%s\n' "$pick" | cut -f3)
    att=$(printf '%s\n' "$pick" | cut -f2)
    work=$(mktemp -d "${TMPDIR%/}/v11-dryrun.XXXXXXXX") || die 'cannot stage dry-run copy'
    meas=${TMPDIR%/}/v11-candidate-measurements.$att.json
    trap 'rm -rf -- "$list" "$work"; rm -f -- "$meas"' 0
    cp -a -- "$src/." "$work/" 2>/dev/null || die 'cannot copy bundle for dry-run'
    chmod 700 -- "$work" 2>/dev/null || :
    if [ -z "$out" ]; then
        out=${TMPDIR%/}/v11-candidate.$att.json
    fi
    JQ_BIN=$JQ_BIN
    export JQ_BIN
    . "$hooks"
    # A candidate has to be the config this device would really build, so the
    # dry-run measures too: the pools come from the local ranking, not from the
    # controller's run.json.
    if command -v platform_measure >/dev/null 2>&1; then
        platform_measure "$work" "$meas" || die 'dry-run device measurement failed'
        V11_MEASUREMENTS=$meas
        export V11_MEASUREMENTS
    fi
    platform_materialize "$work" "$BASE_CONFIG" "$PARAMS_FILE" "$out" ||
        die 'dry-run build or xray -test failed'
    printf 'candidate=%s\n' "$(abs_dir "$out" 2>/dev/null || printf '%s' "$out")"
    exit 0
fi

[ -z "$measurements" ] ||
    note '--measurements is ignored: the device ranks its snapshot locally via platform_measure'

exec sh "$PKG_ROOT/core/apply-v11.sh" \
    --state "$STATE_DIR" \
    --inbox "$INBOX_DIR" \
    --device "$device" \
    --platform "$PLATFORM" \
    --engine-version "$engine" \
    --base "$BASE_CONFIG" \
    --params "$PARAMS_FILE" \
    --hooks "$hooks"
