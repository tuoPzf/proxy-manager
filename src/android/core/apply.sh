#!/bin/sh
# --measurements exports this run's raw sample; it is never an input.
# --out exports tested candidate bytes (not proof of commit).
# Platform hooks: reload.sh; health.sh CONFIG RULES PORT (0 and 2 accepted).
# State: applied.json (private: includes rules and managed outbound copies),
# last-good.json (private bytes), and pending.json (unconfirmed transaction).
set -uf
umask 077
LC_ALL=C; export LC_ALL
usage() { printf '%s\n' 'usage: apply.sh --device ID --inbox DIR --state DIR --base-config FILE [--dry-run] [--measurements FILE] [--out FILE]' >&2; exit 2; }
die() { printf 'apply: %s\n' "$1" >&2; exit 1; }
inbox= device= measurements= base= out= state= dry=no claim=no
while [ "$#" -ne 0 ]; do
    if [ "$1" = --dry-run ]; then
        [ "$dry" = no ] || usage
        dry=yes; shift; continue
    fi
    if [ "$1" = --claim-ready ]; then
        [ "$claim" = no ] || usage
        claim=yes; shift; continue
    fi
    [ "$#" -ge 2 ] && [ -n "$2" ] || usage
    case $1 in
        --inbox) [ -z "$inbox" ] || usage; inbox=$2;;
        --device) [ -z "$device" ] || usage; device=$2;;
        --measurements) [ -z "$measurements" ] || usage; measurements=$2;;
        --base-config) [ -z "$base" ] || usage; base=$2;;
        --out) [ -z "$out" ] || usage; out=$2;;
        --state) [ -z "$state" ] || usage; state=$2;;
        *) usage;;
    esac
    shift 2
done
[ -n "$inbox" ] && [ -n "$device" ] && [ -n "$state" ] && [ -n "$base" ] || usage
[ "$claim" = no ] || [ "$dry" = no ] || usage
abspath() { case $1 in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac; }
base=$(abspath "$base"); state=$(abspath "$state")
core=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || die core-directory
PKG_ROOT=${core%/*}
# The package has exactly one lock implementation; guard, install, upgrade and
# uninstall source the same file, so the record format cannot drift.
. "$PKG_ROOT/lib/lock.sh" || die missing-lock-library
validator=$core/validate.sh
[ -r "$validator" ] || die missing-input-validator
vdir=${validator%/*}
inbox=$(CDPATH= cd -P -- "$inbox" && pwd) || die inbox-directory
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
regular "$inbox/devices.json" || die invalid-devices
# The jq path comes from the entry point when it exports JQ_BIN; otherwise the
# core resolves jq from PATH. No host-specific path is guessed or probed.
JQ=${JQ_BIN:-}
[ -n "$JQ" ] || JQ=$(command -v jq 2>/dev/null || true)
[ -n "$JQ" ] || die missing-jq
# The adapter directory is package configuration exported by the entry point
# (bin/apply.sh, or the legacy migration script); this file sources no platform
# environment file and refuses to run without the exported values. The platform
# name defaults to the adapter directory name, and a device declaring another
# platform is refused instead of being applied with the wrong hooks.
[ -n "${PLATFORM_DIR:-}" ] || die missing-platform-directory
adapter=${PLATFORM_DIR%/}
[ -n "$adapter" ] && [ -d "$adapter" ] || die missing-platform-directory
platform=${PLATFORM:-${adapter##*/}}
case $platform in ''|*/*|*[!a-z0-9-]*) die invalid-platform-name ;; esac
platform=$("$JQ" -ers --arg id "$device" --arg p "$platform" '
    select(length==1) | [.[0].devices[] | select(.id==$id)] | select(length==1)
    | .[0].platform | select(. == $p)' "$inbox/devices.json" 2>/dev/null) || die invalid-device-platform
case ${CONFIG:-}:${STATE:-} in /*:/*) ;; *) die invalid-platform-paths;; esac
[ "$dry" = yes ] || { [ "$base" = "$CONFIG" ] && [ "$state" = "$STATE" ]; } || die platform-path-mismatch
XRAY=${XRAY_BIN:-${XRAY:-xray}}; export JQ XRAY
[ -z "${CURL_BIN:-}" ] || { CURL=$CURL_BIN; export CURL; }
[ -z "${SS_BIN:-}" ] || { SS=$SS_BIN; export SS; }
[ ! -L "$state" ] && mkdir -p -- "$state" || die state-directory
[ "$(stat -c '%a:%u' -- "$state")" = "700:$(id -u)" ] || die state-directory-not-private
state=$(CDPATH= cd -P -- "$state" && pwd) || die state-directory
lockdir="$state/apply.lock.d"
lock_acquire "$lockdir" "$state" || { printf '%s\n' 'apply: busy' >&2; exit 75; }
trap 'lock_release "$lockdir"' 0
# The durable migration marker is re-read now that the lock is held: prepare
# may have written it after the caller's own pre-checks, and this transaction
# must stop before anything is written. The platform passes the marker path and,
# in migration mode, the token; a token that does not match the marker is a
# refusal, so an inherited variable alone is never migration authority.
migration_marker=${PLATFORM_MIGRATION_MARKER:-$state/migration.json}
migration_mode=no
[ -z "${PLATFORM_MIGRATION_MARKER:-}" ] || migration_mode=yes
if [ -e "$migration_marker" ] || [ -L "$migration_marker" ]; then
    regular "$migration_marker" || die migration-marker-invalid
    marker_phase=$("$JQ" -er 'select(type=="object") | .phase | select(type=="string")' \
        "$migration_marker" 2>/dev/null) || die migration-marker-invalid
    marker_token=$("$JQ" -er '.token | select(type=="string")' \
        "$migration_marker" 2>/dev/null) || die migration-marker-invalid
    case $marker_token in ''|*[!0-9a-f]*) die migration-marker-invalid ;; esac
    [ "${#marker_token}" -eq 32 ] || die migration-marker-invalid
    if [ "$migration_mode" = yes ]; then
        [ "$marker_token" = "${PLATFORM_MIGRATION_TOKEN:-}" ] || die migration-token-mismatch
        case $marker_phase in
            # 'prepared' stops nothing: the platform stops the legacy system at
            # the pre-write gate, after this candidate was tested.
            prepared|stopping-old) ;;
            committed) die migration-committed ;;
            rolled-back|rollback-unconfirmed) die migration-not-prepared ;;
            *) die migration-pending ;;
        esac
    else
        case $marker_phase in
            committed) die migration-committed ;;
            rolled-back|rollback-unconfirmed) ;;
            *) die migration-pending ;;
        esac
    fi
elif [ "$migration_mode" = yes ]; then
    die migration-marker-missing
fi
db=$state/applied.json; pending=$state/pending.json; good=$state/last-good.json
[ ! -e "$pending" ] && [ ! -L "$pending" ] || die pending-transaction
if [ "$claim" = yes ]; then
    marker=$inbox/.ready
    [ ! -L "$marker" ] || die invalid-inbox-marker
    [ -e "$marker" ] || exit 0
    [ ! -e "$inbox/.attempted" ] && [ ! -L "$inbox/.attempted" ] || die inbox-attempt-pending
    regular "$marker" && mv -nT -- "$marker" "$inbox/.attempted" && [ ! -e "$marker" ] || die inbox-claim-failed
fi
work=$(mktemp -d "$state/.apply.XXXXXXXX") || die work-directory
stage= restore= publish_stage= interrupted=no active=no
clean() {
    rc=$?
    trap - 0
    trap '' HUP INT TERM
    [ -z "$stage" ] || rm -f -- "$stage"
    [ -z "$restore" ] || rm -f -- "$restore"
    [ -z "$publish_stage" ] || rm -f -- "$publish_stage"
    rm -rf -- "$work"
    lock_release "$lockdir"
    exit "$rc"
}
trap clean 0
trap 'interrupted=yes' HUP INT TERM
check_signal() { [ "$interrupted" = no ] || fail interrupted; }
receipt() {
    [ "$dry" = no ] || return 0
    "$JQ" -c --arg result "$1" --arg error "$2" \
        '.last_result=$result | .last_error=(if $error=="" then null else $error end)' "$work/old.json" \
        > "$work/receipt.json" 2>/dev/null && mv -fT -- "$work/receipt.json" "$db" && write_result "$1"
}
write_result() { printf '%s\n' "$1" > "$work/last_result" && mv -fT -- "$work/last_result" "$state/last_result"; }
identity() { stat -c '%d:%i:%u:%g:%a' -- "$1"; }
same() { regular "$1" && [ "$(identity "$1")" = "$3" ] && cmp -s -- "$1" "$2"; }
reload() { sh "$adapter/reload.sh" >/dev/null 2>&1; }
fail() {
    reason=$1 result=failed
    if [ "$active" = yes ]; then
        trap '' HUP INT TERM
        result=rollback-unconfirmed
        if [ -n "${PLATFORM_ROLLBACK:-}" ] && regular "${PLATFORM_MIGRATION_MARKER:-/nonexistent}"; then
            # Migration mode: the legacy system owns this device again. Restore
            # the original base bytes, then let the platform hook stop the
            # package runtime, restart the legacy system and verify it. Reloading
            # here would leave a new Xray running the old configuration.
            if same "$base" "$work/candidate.json" "$candidate_inode"; then
                if mv -fT -- "$restore" "$base"; then restore=; fi
            fi
            if sh "$PLATFORM_ROLLBACK" rollback "$reason" >/dev/null 2>&1; then
                result=rolled-back
            fi
        elif same "$base" "$work/candidate.json" "$candidate_inode" &&
           mv -fT -- "$restore" "$base" && reload && same "$base" "$good" "$restore_inode"; then
            restore= result=rolled-back
        elif same "$base" "$good" "$base_inode"; then
            result=failed
        fi
    fi
    if receipt "$result" "$reason"; then
        if [ "$dry" != yes ] && [ "$result" != rollback-unconfirmed ]; then
            # Publish the terminal failure only after the pending barrier is
            # removed; a crash or failed unlink must remain unknown.
            if rm -f -- "$pending"; then
                write_result failed || printf '%s\n' 'apply: state-write-failed' >&2
            fi
        fi
    else
        printf '%s\n' 'apply: state-write-failed' >&2
    fi
    die "$reason:$result"
}

if [ -e "$db" ] || [ -L "$db" ]; then
    regular "$db" || die invalid-applied-state
    "$JQ" -ces --arg dev "$device" 'select(length==1)|.[0]|objects|select(.device_id==$dev
      and ((.applied_version==null and .applied_snapshot_id==null and .applied_content_hash==null and .applied_inputs_id==null)
       or ((.applied_version|type)=="number" and (.applied_version|floor)==.applied_version
        and (.applied_content_hash|test("^[0-9a-f]{12}$")) and (.applied_inputs_id|test("^[0-9a-f]{12}$"))
        and .applied_snapshot_id==("v"+(.applied_version|tostring)+"-"+.applied_content_hash)
        and ((.managed|type)=="object"))))' "$db" > "$work/old.json" 2>/dev/null || die invalid-applied-state
else
    "$JQ" -cn --arg dev "$device" '{device_id:$dev,applied_version:null,applied_snapshot_id:null,
      applied_content_hash:null,applied_inputs_id:null}' > "$work/old.json" || die state-init
fi

inputs=$work/inbox
mkdir -- "$inputs" || fail work-directory
for kind in snapshot rules devices; do
    name=$kind.json
    regular "$inbox/$name" && cp -- "$inbox/$name" "$inputs/$name" || fail "invalid-$kind"
done
validate() {
    if ! sh "$validator" "$1" "$2" > /dev/null 2> "$work/validation.json"; then
        reason=$("$JQ" -er '.[0] | select(type=="string" and test("^[a-z][a-z0-9-]*$"))' "$work/validation.json" 2>/dev/null) || reason=invalid-$1
        fail "$reason"
    fi
}
validate snapshot "$inputs/snapshot.json"
validate rules "$inputs/rules.json"
validate devices "$inbox/devices.json"
"$JQ" -er '[.devices[] | (.owner_rules,.dns,.inbounds)|objects|.ref // empty] | unique
  | all(.[]; type=="string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*\\.json$(?![\\s\\S])") and (contains("..")|not))' \
  "$inputs/devices.json" >/dev/null 2>&1 || fail invalid-device-refs
"$JQ" -r '[.devices[] | (.owner_rules,.dns,.inbounds)|objects|.ref // empty] | unique[]' \
    "$inputs/devices.json" > "$work/refs" 2>/dev/null || fail invalid-device-refs
while IFS= read -r ref; do
    regular "$inbox/$ref" || fail missing-device-ref
    [ -f "$inputs/$ref" ] || cp -- "$inbox/$ref" "$inputs/$ref" || fail copy-device-ref
done < "$work/refs"
validate devices "$inputs/devices.json"
"$JQ" -cer --arg id "$device" --arg p "$platform" '
    [.devices[]|select(.id==$id and .platform==$p)]|select(length==1)|.[0]' \
    "$inputs/devices.json" > "$work/device-entry.json" 2>/dev/null || fail invalid-device
if "$JQ" -e '.enabled==false' "$work/device-entry.json" >/dev/null 2>&1; then
    receipt disabled '' || die state-write-failed
    printf '%s\n' 'apply: disabled'
    exit 0
fi
[ "$dry" = yes ] || "$JQ" -e --arg c "$base" --arg s "$state" '.paths.config==$c and .paths.state==$s' \
   "$work/device-entry.json" >/dev/null 2>&1 || fail device-path-mismatch
cp -- "$work/device-entry.json" "$work/device.json" || fail copy-device-entry
for part in owner_rules inbounds dns; do
    if ref=$("$JQ" -er --arg key "$part" '.[$key] | objects | .ref // empty' "$work/device-entry.json" 2>/dev/null); then
        "$JQ" -ce --arg key "$part" --slurpfile fragment "$inputs/$ref" '
            if ($fragment|length)!=1 then error("bad fragment") else .[$key]=$fragment[0] end' \
            "$work/device.json" > "$work/device-next.json" 2>/dev/null &&
            mv -fT -- "$work/device-next.json" "$work/device.json" || fail invalid-device-ref
    fi
done
"$JQ" -e '(.owner_rules == null or (.owner_rules|type)=="array") and
    (.inbounds == null or (.inbounds|type)=="array") and
    (.dns == null or ((.dns|type)=="object" and (.dns|has("ref")|not)))' \
    "$work/device.json" >/dev/null 2>&1 || fail invalid-device-ref
"$JQ" -ce --slurpfile selected "$work/device.json" '.devices=$selected' "$inputs/devices.json" \
    > "$work/resolved-devices.json" 2>/dev/null || fail invalid-device-ref
validate devices "$work/resolved-devices.json"

hash12() {
    "$JQ" -jer -L "$vdir" 'include "canonical-json"; canonical_json' "$1" > "$work/canonical" 2>/dev/null || return 1
    hash=$(sha256sum < "$work/canonical") || return 1
    hash=${hash%% *}
    printf '%.12s\n' "$hash"
}
snapshot=$inputs/snapshot.json; rules=$inputs/rules.json
rules_hash=$(hash12 "$rules") && entry_hash=$(hash12 "$work/device.json") || fail inputs-hash-failed
"$JQ" -ce --arg r "$rules_hash" --arg d "$entry_hash" \
    '{snapshot_id,rules_hash:$r,device_entry_hash:$d}' "$snapshot" > "$work/tuple.json" 2>/dev/null || fail inputs-hash-failed
inputs_id=$(hash12 "$work/tuple.json") || fail inputs-hash-failed
decision=$("$JQ" -er --arg id "$inputs_id" --slurpfile s "$snapshot" '
    $s[0] as $new | if .applied_version==null or $new.version>.applied_version then "apply"
    elif $new.version<.applied_version then "rollback-detected"
    elif $new.content_hash!=.applied_content_hash then "snapshot-version-conflict"
    elif $id==.applied_inputs_id then "skip" else "apply" end' "$work/old.json" 2>/dev/null) || fail state-comparison
case $decision in
    apply) ;;
    skip) receipt skipped '' || die state-write-failed; printf '%s\n' 'apply: skipped'; exit 0;;
    *) fail "$decision";;
esac

regular "$base" || fail invalid-base-config
base=$(realpath "$base") || fail invalid-base-config
base_inode=$(identity "$base") && cp -p -- "$base" "$work/base.json" || fail capture-base-config
same "$base" "$work/base.json" "$base_inode" || fail base-config-changed
for file in "$measurements" "$out"; do
    [ -n "$file" ] || continue
    parent=$(CDPATH= cd -P -- "$(dirname -- "$file")" && pwd) || fail output-directory
    case $parent/ in "$inbox/"*|"$state/"*) fail output-overlaps-input-state;; esac
    case $parent/$(basename -- "$file") in "$base") fail output-overlaps-base;; esac
    if [ -e "$file" ] || [ -L "$file" ]; then regular "$file" || fail invalid-output; fi
done
if [ -n "$measurements" ] && [ -n "$out" ]; then
    [ "$(realpath -m "$measurements")" != "$(realpath -m "$out")" ] || fail overlapping-outputs
fi
publish() {
    publish_stage=$(mktemp "$(dirname -- "$2")/.proxy-output.XXXXXXXX") || return 1
    cat -- "$1" > "$publish_stage" && mv -fT -- "$publish_stage" "$2" || return 1
    publish_stage=
}
[ -r "$core/sample.sh" ] || fail missing-sampler
[ -r "$core/score.jq" ] || fail missing-scorer
[ "$dry" = yes ] || { [ -r "$adapter/reload.sh" ] && [ -r "$adapter/health.sh" ]; } || fail missing-platform-hooks
check_signal
sh "$core/sample.sh" --inbox "$inputs" --device "$device" \
    --out "$work" --work "$work" --run-id "${work##*/}" >/dev/null 2>&1 || fail sample-failed
report=$work/measurements.json
regular "$report" || fail missing-measurements
if [ -n "$measurements" ]; then publish "$report" "$measurements" || fail measurements-write; fi
"$JQ" -e -f "$core/score.jq" "$report" > "$work/rank.json" 2>/dev/null || fail score-failed
"$JQ" -ce '.managed // {}' "$work/old.json" > "$work/owned.json" 2>/dev/null || fail invalid-applied-state
"$JQ" -ce --slurpfile selected "$work/device.json" '.devices=$selected' "$inputs/devices.json" \
    > "$work/build-devices.json" 2>/dev/null || fail build-device-input
build_rc=0
"$JQ" -e --slurpfile snapshot "$snapshot" --slurpfile rules "$rules" --slurpfile devices "$work/build-devices.json" \
    --slurpfile measurements "$work/rank.json" --slurpfile owned "$work/owned.json" --arg emit bundle \
    -f "$core/build.jq" "$work/base.json" > "$work/bundle.json" 2>"$work/build.stderr" || build_rc=$?
if [ "$build_rc" -ne 0 ]; then
    # jq diagnostics can contain private input values. Publish only into the
    # private state directory, never onto the command's output streams.
    { printf 'exit_code=%s\n' "$build_rc"; cat "$work/build.stderr"; } > "$work/last_error" &&
        mv -fT -- "$work/last_error" "$state/last_error" || fail diagnostic-write-failed
    printf '%s\n' 'build-conflict-or-invalid-input:failed'
    fail build-conflict-or-invalid-input
fi
"$JQ" -e '.config' "$work/bundle.json" > "$work/candidate.json" 2>/dev/null || fail build-output
"$XRAY" run -test -config "$work/candidate.json" >/dev/null 2>&1 || fail xray-test-failed
check_signal
if [ -n "$out" ]; then publish "$work/candidate.json" "$out" || fail candidate-write; fi
if [ "$dry" = yes ]; then
    if [ -z "$out" ]; then
        out=$(mktemp "$state/candidate.XXXXXXXX") || fail candidate-write
        if ! publish "$work/candidate.json" "$out"; then rm -f -- "$out"; fail candidate-write; fi
    fi
    printf 'candidate=%s\n' "$(abspath "$out")"
    exit 0
fi
port=$("$JQ" -er '.health_port' "$work/device.json" 2>/dev/null) || fail invalid-health-port

# Both stages live beside the config, so replacement and restoration each use
# one same-filesystem rename. A killed process leaves an explicit pending
# barrier; no later invocation silently retries an unknown transaction.
check_signal
same "$base" "$work/base.json" "$base_inode" || fail base-config-changed
stage=$(mktemp "${base%/*}/.proxy-candidate.XXXXXXXX") &&
    restore=$(mktemp "${base%/*}/.proxy-restore.XXXXXXXX") || fail config-stage
config_stage() {
    cat -- "$1" > "$2" && chown "$(stat -c '%u:%g' -- "$work/base.json")" -- "$2" &&
        chmod "$(stat -c '%a' -- "$work/base.json")" -- "$2"
}
config_stage "$work/candidate.json" "$stage" && config_stage "$work/base.json" "$restore" || fail config-stage
candidate_inode=$(identity "$stage") && restore_inode=$(identity "$restore") || fail config-stage
publish "$work/base.json" "$good" || fail last-good-write
old_hash=$(sha256sum < "$good") && new_hash=$(sha256sum < "$work/candidate.json") || fail pending-hash
"$JQ" -cn --arg id "$inputs_id" --arg old "${old_hash%% *}" --arg new "${new_hash%% *}" \
    '{inputs_id:$id,last_good_sha256:$old,candidate_sha256:$new}' > "$work/pending.json" &&
    mv -fT -- "$work/pending.json" "$pending" || fail pending-write
check_signal
same "$base" "$good" "$base_inode" || fail base-config-changed
if [ -n "${PLATFORM_PRE_WRITE_GATE:-}" ]; then
    sh "$PLATFORM_PRE_WRITE_GATE" || fail platform-gate-failed
fi
check_signal
same "$base" "$good" "$base_inode" || fail base-config-changed
active=yes
mv -fT -- "$stage" "$base" || fail config-replace
stage=
check_signal
reload || fail reload-failed
check_signal
health=0
# The settle delay is package configuration, not a build-time constant.
case ${APPLY_SETTLE_SECONDS:-} in
    ''|*[!0-9]*) fail invalid-settle-seconds ;;
esac
sleep "$APPLY_SETTLE_SECONDS"
sh "$adapter/health.sh" "$base" "$rules" "$port" >/dev/null 2>&1 || health=$?
case $health in 0) result=applied;; 2) result=applied-degraded;; *) fail health-failed;; esac
check_signal
same "$base" "$work/candidate.json" "$candidate_inode" || fail live-config-changed
"$JQ" -ce --arg id "$inputs_id" --arg dev "$device" --arg res "$result" --argjson port "$port" --slurpfile s "$snapshot" \
    --slurpfile r "$rules" '$s[0] as $s | {device_id:$dev,applied_version:$s.version,applied_snapshot_id:$s.snapshot_id,
    applied_content_hash:$s.content_hash,applied_inputs_id:$id,last_result:$res,last_error:null,health_port:$port,managed:.managed,rules:$r[0]}' \
    "$work/bundle.json" > "$work/commit.json" 2>/dev/null || fail state-build
check_signal
trap '' HUP INT TERM
mv -fT -- "$work/commit.json" "$db" || fail state-commit
rm -f -- "$pending" || die pending-cleanup-unconfirmed
write_result "$result" || die state-write-failed
printf 'apply: %s\n' "$result"
