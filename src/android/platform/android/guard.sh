#!/system/bin/sh
# Health guard for the Android package (v1.1 stage B).
#
# One tick drains the inbox and then observes health.
#
# The Linux package polls its inbox with a systemd timer; Android has no timer,
# so the guard tick is the one place that turns a published bundle into a
# transaction. When a committed bundle (bundle-*/bundle.json) is waiting and the
# scene is clean - no pending.json, no claim.json, no freeze - the tick runs one
# normal apply (bin/apply.sh --published, i.e. the engine without --guard:
# reconcile -> claim -> measure -> build -> apply, writing its receipt). A busy
# lock means a live transaction already owns the scene: the tick is skipped
# (75/76) rather than raced. A failed apply leaves one attention key and is not
# retried in a loop; the receipt keeps the failure detail.
#
# Then, as before, the tick hands a read-only health observation to
# core/apply-v11.sh --guard: the engine takes the same transaction lock,
# resolves the active generation and calls platform_health. It never
# reconciles, claims or writes state on this path; a busy lock is skipped.
#
# A failed observation then hands one *locked* repair run to
# core/apply-v11.sh --guard-repair: it proves the active generation and only
# restarts that same generation when the proof fails (a dead or replaced
# process). A busy/frozen/unproven-lock tick is never a repair trigger, and a
# repair never runs concurrently with a transaction - both paths use the one
# apply lock. A failed repair leaves an attention key instead of a retry loop.
#
#   guard.sh [--tick SECONDS] [--once]
#   guard.sh --supervise          # what the service.d hook runs
#
# --tick is cross-checked against config/android.conf so an edited configuration
# that was never re-rendered cannot silently change the cadence.
set -u
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/../.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
conf_load "$PKG_ROOT/config/android.conf"
conf_export
# Only the configured jq may be used; never let the hooks fall back to PATH.
export JQ_BIN
# The kernel flock contract resolves ``busybox`` and the shell applets from
# PATH. Put the configured BusyBox directory and /system/bin first so a guard
# started from service.d never depends on an inherited environment.
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH

unit_tick=
once=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --tick)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$unit_tick" ] || die 'usage: guard.sh [--supervise] [--tick SECONDS] [--once]'
            unit_tick=$2
            shift 2
            ;;
        --once) [ "$once" = no ] || die 'usage: guard.sh [--supervise] [--tick SECONDS] [--once]'; once=yes; shift ;;
        --supervise) shift ;;   # the service.d hook's default loop
        *) die "unknown argument: $1" ;;
    esac
done
if [ -n "$unit_tick" ]; then
    [ "$unit_tick" = "$GUARD_TICK" ] ||
        die "guard tick $unit_tick does not match GUARD_TICK=$GUARD_TICK; re-run bin/install.sh"
fi

hooks=$XRAY_HOOKS
regular "$hooks" || die "missing platform hooks: $hooks"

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
export TMPDIR=${TMPDIR:-$STATE}

# One tick. The two sampling knobs are handed to this run only: a published
# apply started by the same tick must keep probing health on its own terms
# (applied vs applied-degraded), and a repair restart must not inherit the
# tick's sampling either.
run_tick() {
    V11_HEALTH_SAMPLE=1 \
    V11_HEALTH_EXTERNAL_EVERY=$HEALTH_EXTERNAL_EVERY \
    V11_GUARD_MANAGED_EVERY=$GUARD_MANAGED_EVERY \
        "$ANDROID_SH" "$PKG_ROOT/core/apply-v11.sh" --state "$STATE" --guard --hooks "$hooks"
}

# Durable note in state/attention: same file and key format the engine and the
# hooks use there (timestamp<TAB>key, deduplicated by key), so a failed apply
# cannot grow the file on every tick.
note_attention() { # KEY
    _na_key=$1
    [ -d "$STATE" ] && [ ! -L "$STATE" ] || return 0
    _na_file=$STATE/attention
    if [ -f "$_na_file" ] && [ ! -L "$_na_file" ] &&
        "$BUSYBOX_BIN" awk -F '	' -v k="$_na_key" '$2==k{found=1} END{exit !found}' \
            "$_na_file" 2>/dev/null; then
        return 0
    fi
    printf '%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_na_key" >> "$_na_file" 2>/dev/null || :
}

# A committed bundle is a bundle-* directory whose bundle.json is already in
# place; the controller writes that file last, so anything else is an
# unfinished publish and the engine would not claim it either.
inbox_ready() {
    [ -d "$INBOX" ] && [ ! -L "$INBOX" ] || return 1
    for _ir_dir in "$INBOX"/bundle-*; do
        [ -d "$_ir_dir" ] && [ ! -L "$_ir_dir" ] || continue
        [ -f "$_ir_dir/bundle.json" ] && [ ! -L "$_ir_dir/bundle.json" ] && return 0
    done
    return 1
}

# Apply only on a clean scene: an open transaction (pending/claim) belongs to
# reconcile, and a frozen device is read-only. Both are the engine's own gates,
# repeated here so a tick does not even try.
scene_clean() {
    [ ! -e "$STATE/freeze" ] && [ ! -L "$STATE/freeze" ] || return 1
    [ ! -e "$STATE/pending.json" ] && [ ! -L "$STATE/pending.json" ] || return 1
    [ ! -e "$STATE/claim.json" ] && [ ! -L "$STATE/claim.json" ] || return 1
    return 0
}

# The engine without --guard: the same entry the controller's apply uses.
run_published() {
    "$ANDROID_SH" "$PKG_ROOT/bin/apply.sh" --published
}

# A failed observation is the only repair trigger. The repair is a second
# engine run, so it takes the same transaction lock: a concurrent apply wins
# the lock and this tick is skipped (75/76), never overlapped. A frozen device
# (10) and an unproven lock (76) are not repair triggers either. The repair
# proves the active generation itself and restarts it only when that proof
# fails; it writes no receipt and never touches active/applied.
run_repair() {
    "$ANDROID_SH" "$PKG_ROOT/core/apply-v11.sh" --state "$STATE" \
        --guard-repair --hooks "$hooks"
}

tick_once() {
    if scene_clean && inbox_ready; then
        _ap_rc=0
        run_published || _ap_rc=$?
        case $_ap_rc in
            0) ;;                       # applied (or skipped-degraded): observe below
            10) ;;                      # frozen: the observation reports it
            75|76) return $_ap_rc ;;    # a live transaction owns the scene
            *) note_attention inbox-apply-failed ;;   # one key, no retry loop
        esac
    fi
    _to_rc=0
    run_tick || _to_rc=$?
    case $_to_rc in
        0|10|75|76) return $_to_rc ;;
    esac
    run_repair
}

if [ "$once" = yes ]; then
    tick_once
    exit $?
fi
# One observation per tick, forever; a failed observation triggers one repair
# attempt. A busy or failed tick keeps the cadence; nothing here loops on a
# failure or turns into a retry storm.
while :; do
    tick_once >/dev/null 2>&1 || :
    "$BUSYBOX_BIN" sleep "$GUARD_TICK"
done
