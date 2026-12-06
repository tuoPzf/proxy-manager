#!/system/bin/sh
# Entry point for a controller-published inbox bundle (v1.1 stage B).
#
#   apply.sh [--published] [--dry-run] [--measurements FILE] [--out FILE]
#
# The transaction itself is core/apply-v11.sh: one exclusive flock over
# state/apply.lock, reconcile -> claim -> verify -> generation -> pending ->
# activate -> restart -> verify -> health -> commit, with receipts and rollback.
# This script only loads config/android.conf, binds the transaction to the device
# id written at install time, and exports the Android hook environment.
#
# Flag semantics under v1.1:
#   --published   apply the published inbox bundle (the controller/guard runs
#                 this). v1.1 has no separate claim trigger: every run claims at
#                 most one committed bundle.
#   --dry-run      build the newest committed bundle's candidate config, run
#                  `xray run -test`, write it to --out (or a temp path), and do
#                  not touch state or the Xray process.
#   --measurements FILE
#                 accepted for compatibility only. The device ranks its own
#                 snapshot through platform_measure; run.json is not a ranking
#                 and FILE is not consumed.
#   --out FILE     candidate destination for --dry-run.
#
# Exit codes are those of core/apply-v11.sh (0 applied/skipped/idle, 1 failed,
# 10 frozen, 75 busy, 76 lock unavailable, 78 state write failed).
set -u
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/android.conf"
conf_export
# The configured jq is the only jq the transaction may use.
export JQ_BIN
# The kernel flock contract and the contract helpers resolve ``busybox`` and
# the shell applets from PATH; put the configured BusyBox directory and
# /system/bin first instead of trusting an inherited environment.
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH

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
device=$(sed -n '1p' "$DEVICE_FILE" 2>/dev/null | tr -d '\r') || die 'cannot read device id'
valid_device "$device" || die 'invalid device id'

engine=unknown
if regular "$PKG_ROOT/VERSION"; then
    engine=$(sed -n '1p' "$PKG_ROOT/VERSION" 2>/dev/null | tr -d '\r')
fi
case $engine in ''|*[!A-Za-z0-9._+-]*) engine=unknown ;; esac

[ -d "$STATE" ] && [ ! -L "$STATE" ] || die "state directory is missing: $STATE"
if ! regular "$PARAMS_FILE"; then
    # Fixed Android platform params: only values that influence generation.
    # UTF-8 key name order (byte order) so the digest is reproducible.
    printf 'health_port=%s\000http_port=%s\000log_dir=%s\000platform=android\000socks_port=%s\000tproxy_port=%s\000' \
        "$HEALTH_PORT" "$HTTP_PORT" "$LOG_DIR" "$SOCKS_PORT" "$TPROXY_PORT" > "$PARAMS_FILE" 2>/dev/null ||
        die 'cannot write params file'
    chmod 600 -- "$PARAMS_FILE" 2>/dev/null || die 'cannot secure params file'
fi
regular "$CONFIG" || die "base config missing: $CONFIG (run bin/install.sh)"

# Environment the Android hooks and the engine consume.
export V11_PKG_ROOT=$PKG_ROOT
export V11_STATE_DIR=$STATE
export V11_XRAY_BIN=$XRAY_BIN
export V11_BUSYBOX_BIN=$BUSYBOX_BIN
export V11_SYSTEM_BIN=$SYSTEM_BIN
export V11_CURL_BIN=$SYSTEM_BIN/curl
export V11_JQ_BIN=$JQ_BIN
export V11_HEALTH_URL=${V11_HEALTH_URL:-https://www.gstatic.com/generate_204}
export V11_HEALTH_TIMEOUT=${V11_HEALTH_TIMEOUT:-${HEALTH_TIMEOUT:-30}}
export V11_SERVICE_STAT=$XRAY_SERVICE_STAT
export V11_LOG_DIR=$LOG_DIR
export V11_START_TIMEOUT=${V11_START_TIMEOUT:-30}
# platform_measure needs the install-time device id and the health port this
# package owns: both are configuration, never inferred from the bundle.
export V11_DEVICE_ID=$device
export V11_HEALTH_PORT=$HEALTH_PORT
export PM_REQUIRED_PARAM_KEYS='health_port http_port log_dir platform socks_port tproxy_port'
# Keep transaction temporaries inside the private state root.
export TMPDIR=${TMPDIR:-$STATE}

hooks=$XRAY_HOOKS
regular "$hooks" || die "missing platform hooks: $hooks"

if [ "$dry" = yes ]; then
    [ -d "$INBOX" ] || die "inbox directory is missing: $INBOX"
    list=$(mktemp) || die 'cannot stage bundle list'
    trap 'rm -f -- "$list"' 0
    for d in "$INBOX"/bundle-*; do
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
    . "$hooks"
    # The dry-run must show the config this device would really build, so it
    # measures locally too instead of trusting the controller's run.json.
    if command -v platform_measure >/dev/null 2>&1; then
        platform_measure "$work" "$meas" || die 'dry-run device measurement failed'
        V11_MEASUREMENTS=$meas
        export V11_MEASUREMENTS
    fi
    platform_materialize "$work" "$CONFIG" "$PARAMS_FILE" "$out" ||
        die 'dry-run build or xray -test failed'
    printf 'candidate=%s\n' "$(abs_dir "$out" 2>/dev/null || printf '%s' "$out")"
    exit 0
fi

[ -z "$measurements" ] ||
    note '--measurements is ignored: the device ranks its snapshot locally via platform_measure'

exec "$ANDROID_SH" "$PKG_ROOT/core/apply-v11.sh" \
    --state "$STATE" \
    --inbox "$INBOX" \
    --device "$device" \
    --platform "$PLATFORM" \
    --engine-version "$engine" \
    --base "$CONFIG" \
    --params "$PARAMS_FILE" \
    --hooks "$hooks"
