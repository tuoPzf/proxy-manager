#!/bin/sh
# proxy-manager v1.1 device transaction engine (design v6/v7, stage A).
#
# One invocation = at most one attempt, holding an exclusive kernel flock on
# state/apply.lock for the whole transaction (freeze check -> reconcile -> claim
# -> commit -> rollback/freeze -> safe stop). The lock is a file, not a
# directory: the kernel releases it when the holder dies, so there is no stale
# lock and no reclaim path.
# guard and reconcile use the same lock; a caller that cannot take it skips the
# round. Ownership/adopt (v6 section 4) is stage B and is only stubbed here.
#
# Platform hooks (sourced from PM_PLATFORM_HOOKS / --hooks):
#   platform_measure WORK OUT
#                           optional. Measures the private joint plan in WORK
#                           (candidate paths plus the active generation's own
#                           pool members) on this device and writes the raw
#                           measurement array to OUT. A failure (missing tool,
#                           incomplete sample, unwritable output) is a pre-switch
#                           failure: failed/measure-failed + barrier, the
#                           running service is untouched.
#   platform_materialize WORK BASE PARAMS OUT
#                           optional; writes the run config. WORK is the
#                           verified bundle copy. The comparison's selected
#                           measurements are exported as V11_MEASUREMENTS and
#                           are the build input; run.json is delivery metadata
#                           and is not read.
#   platform_restart GEN_DIR               0 on success; 3 refused before the
#                                          running generation was touched (no
#                                          process signalled, nothing started:
#                                          the engine settles the attempt as
#                                          failed/restart-refused without a
#                                          rollback restart and without a
#                                          freeze); any other non-zero = failed
#                                          after the old process was signalled,
#                                          so the engine rolls back.
#   platform_verify  GEN_DIR               0 = run generation proven
#   platform_stop    GEN_DIR               0 = service stopped, exit confirmed
#   platform_guard   GEN_DIR               optional; in-lock repair hook run on
#                                          every guard tick. Called with the
#                                          transaction lock held, after the
#                                          run-generation proof; its result
#                                          never changes the guard exit code,
#                                          and lock-free observers never run it.
#
# Guard repair (``--guard-repair``): a second, in-lock path a guard tick uses
# when its read-only observation failed. It reads the active generation, proves
# it with platform_verify, and only when that proof fails restarts the *same*
# generation and proves it again. It never claims, never reconciles, never
# writes a receipt (it is not an attempt), and never changes active/applied.
# A restart is only allowed on a consistent scene: applied.json must exist and
# read as committed, its ``gen`` must be the active generation, and that
# generation's meta and config bytes must still hash to each other. Any
# mismatch is an attention note and no action - restarting a process on top of
# a divergent record would bury the only evidence of what went wrong.
# A frozen device, a pending/claim scene or an undecidable applied record is
# left untouched; a repair that still fails leaves an attention key and exits
# non-zero. Exit codes: 0 proven/repaired/not applicable, 1 repair failed,
# 10 frozen, 75 busy, 76 lock unproven.
#
# Commit point: the transaction is committed once applied.json
# names this attempt and generation. Recovery never rolls back past that point;
# it may only re-prove the running generation or freeze, and it never replaces a
# success receipt with a failure. ``applied.json`` that exists but cannot be
# read or validated is undecidable: freeze, never roll back or restart.
#
# Reconcile order: the attempt named by pending.json - with its
# own claimed directory - is settled first; unrelated claimed directories are
# settled afterwards. A claimed directory that belongs to the committed attempt
# is only dropped: no failure receipt, no quarantine.
#
# Receipts: written create-once. An existing receipt is only
# accepted when it matches the terminal state being recorded; a mismatch freezes
# and keeps the scene. A terminal receipt finishes its attempt from what it
# proves - it is never overwritten.
#
# A receipt may only settle a pending transaction or drop a
# claimed/work leftover when all six identity fields are present on both sides
# and equal: attempt, device, snapshot, generation, bundle_digest,
# local_inputs_digest. The pending record and the claim record (extended with
# the transaction identity once the digests are known) are the evidence; the
# claimed directory must also re-digest to the recorded bundle. Anything
# missing, conflicting or unprovable freezes and keeps the evidence.
#
# Recovery cross-checks *every* record that still exists for
# the pending attempt - the claim record, the claimed directory and the work
# copy - against pending on those six fields before writing or dropping
# anything. Cleanup runs in a fixed order (claimed -> pending -> claim -> work)
# chosen so that every interruption point is still decidable; a leftover work
# copy is only removed by reconcile when its attempt already has a terminal
# receipt or barrier.
#
# The transaction is only entered after ``pm_lock_capability``
# proved that the kernel flock really excludes a second holder here; otherwise
# the run refuses with 76 and touches nothing.
#
# Platform hooks are invoked through ``pm_run_hook`` so the
# lock descriptor is closed in every child; a resident process a hook starts
# cannot keep the transaction lock after this process dies.
#
# ``state/freeze`` is checked read-only *before* the lock is
# taken (no directory, no lock file is created on a frozen device) and again
# after the lock is held. The lock file itself is an init-time object.
#
# Paths: the caller-provided state/inbox/base/params paths are
# inspected component by component (lstat) and resolved; the resolved identity
# must be the same object before anything is chmod-ed.
#
# Fault injection:
#   PM_FAIL_AT=<step>          kill -9 at the step (crash; lock left stale)
#   PM_FAIL_AT=<step>:abort    exit 78 preserving the scene
#   PM_FAIL_AT=<step>:write    simulated write failure; exit 78, no switch
# These knobs are convenience only. The suite also drives real write failures
# (read-only mount, ENOSPC) - see src/common/tests/run_tests.py.
# Step names are fixed and listed by --steps.
#
# Exit codes: 0 applied/skipped/idle (legacy applied-degraded accepted)
#             1 failed (see the receipt)
#             2 usage
#             10 frozen / refused by reconcile
#             75 lock busy (a live holder owns state/apply.lock)
#             76 no working flock / lock capability not proven (fail closed;
#                the transaction is refused and no state is touched)
#             78 state/receipt write failed or injected write failure
set -u
umask 077
LC_ALL=C
export LC_ALL

PM_STEPS='lock reconcile claim work verify dedupe measure generation pending
activate restart verify-run commit receipt log installed cleanup'

usage() {
    cat >&2 <<'EOF'
usage: apply-v11.sh --state DIR --inbox DIR --device ID --platform NAME
                    --engine-version VER --base FILE [--params FILE]
                    [--hooks FILE]
                    [--reconcile-only|--guard|--guard-repair|--steps]
EOF
    exit 2
}

die() { printf 'apply-v11: %s\n' "$1" >&2; exit "${2:-1}"; }

# The contract is loaded before the arguments are parsed so the shell capability
# can be fixed while the argument vector is still intact (parsing shifts it
# away). Nothing below this point has written anything.
core=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd) || die core-directory
PKG_ROOT=${core%/*}
PM_CONTRACT_DIR=${PM_CONTRACT_DIR:-$PKG_ROOT/contract}
for lib in digest.sh lock.sh receipt.sh state.sh; do
    [ -r "$PM_CONTRACT_DIR/$lib" ] || die "missing-contract-library:$lib"
    # shellcheck disable=SC1090
    . "$PM_CONTRACT_DIR/$lib"
done
# The kernel flock is taken by a ``flock`` child, so the lock descriptor this
# shell opens has to survive the exec. Android's mksh marks every descriptor it
# opens FD_CLOEXEC, which makes the lock impossible to take; when that is proven
# the engine re-executes itself under the configured BusyBox shell, and refuses
# with 76 when no such shell exists. Nothing has been written yet at this point.
if ! pm_lock_shell_init "$@"; then printf "apply-v11: lock-shell\n" >&2; exit 76; fi

ST= INBOX= DEVICE= PLATFORM= ENGINE= BASE= PARAMS= HOOKS= MODE=apply
BUNDLE_DIGEST= LOCAL_DIGEST= DECLARED_BUNDLE_DIGEST=
while [ "$#" -ne 0 ]; do
    case $1 in
        --steps) MODE=steps; shift; continue ;;
        --guard) MODE=guard; shift; continue ;;
        --guard-repair) MODE=guard-repair; shift; continue ;;
        --reconcile-only) MODE=reconcile; shift; continue ;;
        --state|--inbox|--device|--platform|--engine-version|--base|--params|--hooks)
            [ "$#" -ge 2 ] && [ -n "$2" ] || usage ;;
        *) usage ;;
    esac
    case $1 in
        --state) ST=$2 ;;
        --inbox) INBOX=$2 ;;
        --device) DEVICE=$2 ;;
        --platform) PLATFORM=$2 ;;
        --engine-version) ENGINE=$2 ;;
        --base) BASE=$2 ;;
        --params) PARAMS=$2 ;;
        --hooks) HOOKS=$2 ;;
    esac
    shift 2
done

if [ "$MODE" = steps ]; then
    printf '%s\n' $PM_STEPS
    exit 0
fi

JQ_BIN=${JQ_BIN:-$(command -v jq 2>/dev/null || true)}
[ -n "$JQ_BIN" ] || die missing-jq
export JQ_BIN

# Temporary files never leave the caller-provided root.
PM_TMPROOT=${PM_TMPROOT:-${V11_TMPDIR:-${TMPDIR:-/tmp}}}
export PM_TMPROOT

# ---------------------------------------------------------------- helpers
absdir() { case $1 in /*) printf '%s\n' "$1" ;; *) printf '%s\n' "$PWD/$1" ;; esac; }

pm_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

pm_step() { # STEP
    _ps_step=$1
    case ${PM_FAIL_AT:-} in
        '') return 0 ;;
        "${_ps_step}") printf 'apply-v11: injected-crash:%s\n' "$_ps_step" >&2; kill -9 "$$" ;;
        "${_ps_step}:abort") printf 'apply-v11: injected-abort:%s\n' "$_ps_step" >&2; exit 78 ;;
        "${_ps_step}:write") printf 'apply-v11: injected-write-failure:%s\n' "$_ps_step" >&2; exit 78 ;;
    esac
    return 0
}

# One structured key per note; duplicates are dropped.
pm_note() { # STATE KEY
    _pn_state=$1
    _pn_key=$2
    [ -n "$_pn_key" ] || return 0
    _pn_file=$_pn_state/attention
    if [ -f "$_pn_file" ] && [ ! -L "$_pn_file" ] &&
        awk -F '	' -v k="$_pn_key" '$2==k{found=1} END{exit !found}' "$_pn_file" 2>/dev/null; then
        return 0
    fi
    printf '%s\t%s\n' "$(pm_now)" "$_pn_key" >> "$_pn_file" 2>/dev/null || :
    return 0
}

pm_freeze() { # STATE REASON
    pm_state_write_text "$1/freeze" "$2" 2>/dev/null || :
    printf 'apply-v11: frozen:%s\n' "$2" >&2
}

pm_get() { # FILE FILTER
    _pg=$("$JQ_BIN" -er "$2" "$1" 2>/dev/null) && { printf '%s\n' "$_pg"; return 0; }
    return 1
}

# The manifest's declared digest, used only as identity evidence on a failed
# invalid-bundle receipt. It is returned only after bundle.json is a plain file
# whose attempt/device/snapshot name this claim and whose digest is well formed.
pm_declared_bundle_digest() { # DIR
    _dbd_dir=$1
    [ -f "$_dbd_dir/bundle.json" ] && [ ! -L "$_dbd_dir/bundle.json" ] || return 1
    _dbd=$(pm_get "$_dbd_dir/bundle.json" '.bundle_digest' 2>/dev/null) || return 1
    case $_dbd in sha256:*) ;; *) return 1 ;; esac
    case ${_dbd#sha256:} in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_dbd}" -eq 71 ] || return 1
    [ "$(pm_get "$_dbd_dir/bundle.json" '.attempt_id' 2>/dev/null || :)" = "${CLAIM_ATTEMPT:-}" ] || return 1
    [ "$(pm_get "$_dbd_dir/bundle.json" '.device_id' 2>/dev/null || :)" = "$DEVICE" ] || return 1
    [ "$(pm_get "$_dbd_dir/bundle.json" '.snapshot_id' 2>/dev/null || :)" = "${CLAIM_SNAPSHOT:-}" ] || return 1
    printf '%s\n' "$_dbd"
}

# Read the immutable identity of a claimed bundle directory: the snapshot id and
# device id its own bundle.json / snapshot.json declare. When both files exist
# they must agree, and the snapshot must be well formed; anything else is
# undecidable and the caller keeps the evidence. Prints "snapshot<TAB>device".
pm_claimed_identity() { # DIR
    _ci_dir=$1
    _ci_snap=
    _ci_bsnap=
    _ci_dev=
    if [ -f "$_ci_dir/snapshot.json" ] && [ ! -L "$_ci_dir/snapshot.json" ]; then
        _ci_snap=$(pm_get "$_ci_dir/snapshot.json" '.snapshot_id' 2>/dev/null || :)
    fi
    if [ -f "$_ci_dir/bundle.json" ] && [ ! -L "$_ci_dir/bundle.json" ]; then
        _ci_bsnap=$(pm_get "$_ci_dir/bundle.json" '.snapshot_id' 2>/dev/null || :)
        _ci_dev=$(pm_get "$_ci_dir/bundle.json" '.device_id' 2>/dev/null || :)
    fi
    if [ -n "$_ci_snap" ] && [ -n "$_ci_bsnap" ] && [ "$_ci_snap" != "$_ci_bsnap" ]; then
        return 1
    fi
    [ -n "$_ci_snap" ] || _ci_snap=$_ci_bsnap
    [ -n "$_ci_snap" ] || return 1
    pm_snapshot_valid "$_ci_snap" || return 1
    # A claimed bundle always belongs to this device; if it declares a device it
    # must be this one.
    if [ -n "$_ci_dev" ] && [ "$_ci_dev" != "$DEVICE" ]; then
        return 1
    fi
    printf '%s\t%s\n' "$_ci_snap" "${_ci_dev:-$DEVICE}"
}

pm_gen_valid() { case $1 in ''|*[!0-9a-f]*) return 1 ;; esac; [ "${#1}" -eq 16 ]; }
# One attempt format everywhere: lowercase UUIDv4, as defined by
# the receipt contract so the publisher, the device and the receipt agree.
pm_attempt_valid() { pm_attempt_uuid_ok "${1:-}"; }
pm_snapshot_valid() { pm_state_snapshot_ok "$1"; }

pm_read_active() { pm_state_active "$ST"; }
pm_applied_exists() { pm_state_file_ok "$ST/applied.json"; }
pm_installed_exists() { pm_state_file_ok "$ST/installed"; }

# The commit point is only decidable when applied.json is *readable and valid*
# ``none`` means the path is genuinely
# absent. Every other object at that path - a directory, a symlink (dangling or
# not), a FIFO/device, or a regular file that cannot be read or does not parse -
# is ``invalid``: the record may or may not name this attempt, so nothing may be
# rolled back, restarted or re-judged. Freeze, never treat a non-file as "no
# commit".
pm_applied_state() { # -> none | ok | invalid
    if [ ! -e "$ST/applied.json" ] && [ ! -L "$ST/applied.json" ]; then
        printf 'none\n'
        return 0
    fi
    if pm_applied_exists && pm_state_applied_ok "$ST"; then
        printf 'ok\n'
        return 0
    fi
    printf 'invalid\n'
}

# --------------------------------------------------------- state records
pm_claim_write() { # ATTEMPT SNAPSHOT DIR
    _pcw_tmp=$ST/.claim.tmp-$$
    _pcw_boot=$(pm_boot_id) || return 1
    "$JQ_BIN" -cn --arg attempt "$1" --arg snapshot "$2" --arg dir "$3" \
        --arg device "$DEVICE" --argjson pid "$$" --arg boot "$_pcw_boot" \
        --arg at "$(pm_now)" '
        {schema:1, attempt:$attempt, snapshot_id:$snapshot, dir:$dir,
         device_id:$device, gen:null, bundle_digest:null,
         local_inputs_digest:null, pid:$pid, boot_id:$boot, at:$at}
    ' > "$_pcw_tmp" 2>/dev/null || { rm -f -- "$_pcw_tmp"; return 1; }
    pm_state_sync_path "$_pcw_tmp" || { rm -f -- "$_pcw_tmp"; return 1; }
    mv -f -- "$_pcw_tmp" "$ST/claim.json" || { rm -f -- "$_pcw_tmp"; return 1; }
    pm_state_sync_path "$ST" || return 1
    return 0
}

# Record the transaction identity on the claim once the digests are known
# A later recovery can compare a receipt against
# *all six* fields only if the claim carries them: attempt, device, snapshot,
# generation, bundle_digest, local_inputs_digest. Only an existing claim that
# names the same attempt and directory may be extended.
pm_claim_attach() { # ATTEMPT SNAPSHOT DIR GEN BUNDLE LOCAL
    _pca_tmp=$ST/.claim.tmp-$$
    pm_state_file_ok "$ST/claim.json" || return 1
    _pca_cur=$(pm_get "$ST/claim.json" '.attempt // empty' 2>/dev/null || :)
    [ "$_pca_cur" = "$1" ] || return 1
    _pca_dir=$(pm_get "$ST/claim.json" '.dir // empty' 2>/dev/null || :)
    [ -n "$_pca_dir" ] || return 1
    _pca_boot=$(pm_boot_id) || return 1
    "$JQ_BIN" -cn --arg attempt "$1" --arg snapshot "$2" --arg dir "$3" \
        --arg device "$DEVICE" --arg gen "$4" --arg bundle "$5" --arg local "$6" \
        --argjson pid "$$" --arg boot "$_pca_boot" --arg at "$(pm_now)" '
        {schema:1, attempt:$attempt, snapshot_id:$snapshot, dir:$dir,
         device_id:$device, gen:$gen, bundle_digest:$bundle,
         local_inputs_digest:$local, pid:$pid, boot_id:$boot, at:$at}
    ' > "$_pca_tmp" 2>/dev/null || { rm -f -- "$_pca_tmp"; return 1; }
    pm_state_sync_path "$_pca_tmp" || { rm -f -- "$_pca_tmp"; return 1; }
    mv -f -- "$_pca_tmp" "$ST/claim.json" || { rm -f -- "$_pca_tmp"; return 1; }
    pm_state_sync_path "$ST" || return 1
    return 0
}

# Read the full evidence a claim record carries. Prints one tab-separated line:
#   attempt<TAB>snapshot<TAB>device<TAB>gen<TAB>bundle<TAB>local
# rc=1 when the record is missing, does not name ATTEMPT, or any of the six
# fields is absent/malformed. There is no "unknown but close enough" answer:
# a caller that cannot get this line must freeze and keep the evidence.
pm_claim_evidence() { # STATE ATTEMPT
    _pce_file=$1/claim.json
    pm_state_file_ok "$_pce_file" || return 1
    _pce_att=$(pm_get "$_pce_file" '.attempt // empty' 2>/dev/null || :)
    [ "$_pce_att" = "$2" ] || return 1
    _pce_snap=$(pm_get "$_pce_file" '.snapshot_id // empty' 2>/dev/null || :)
    _pce_dev=$(pm_get "$_pce_file" '.device_id // empty' 2>/dev/null || :)
    _pce_gen=$(pm_get "$_pce_file" '.gen // empty' 2>/dev/null || :)
    _pce_bundle=$(pm_get "$_pce_file" '.bundle_digest // empty' 2>/dev/null || :)
    _pce_local=$(pm_get "$_pce_file" '.local_inputs_digest // empty' 2>/dev/null || :)
    pm_snapshot_valid "$_pce_snap" || return 1
    [ "$_pce_dev" = "$DEVICE" ] || return 1
    pm_gen_valid "$_pce_gen" || return 1
    case $_pce_bundle in sha256:*) ;; *) return 1 ;; esac
    case ${_pce_bundle#sha256:} in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_pce_bundle}" -eq 71 ] || return 1
    case $_pce_local in sha256:*) ;; *) return 1 ;; esac
    case ${_pce_local#sha256:} in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_pce_local}" -eq 71 ] || return 1
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$_pce_att" "$_pce_snap" "$_pce_dev" "$_pce_gen" "$_pce_bundle" "$_pce_local"
}

pm_pending_write() { # STAGE GEN_OLD GEN_NEW SNAPSHOT VERSION BUNDLE LOCAL ATTEMPT
    if [ -n "${PM_FAIL_AT:-}" ] && [ "$1" = prepared ]; then pm_step pending; fi
    _ppw_tmp=$ST/.pending.tmp-$$
    _ppw_go=null; pm_gen_valid "$2" && _ppw_go="\"$2\""
    "$JQ_BIN" -cn \
        --arg attempt "$8" --arg stage "$1" --arg snapshot "$4" \
        --arg bundle "$6" --arg local "$7" --argjson gen_old "$_ppw_go" \
        --arg gen_new "$3" --argjson version "$5" --arg device "$DEVICE" '
        {schema:1, attempt:$attempt, stage:$stage, device_id:$device,
         snapshot_id:$snapshot, version:$version, gen_old:$gen_old,
         gen_new:$gen_new, bundle_digest:$bundle, local_inputs_digest:$local,
         service_snapshot:null, backup_path:null, at:(now|todate)}
    ' > "$_ppw_tmp" 2>/dev/null || { rm -f -- "$_ppw_tmp"; return 1; }
    pm_state_sync_path "$_ppw_tmp" || { rm -f -- "$_ppw_tmp"; return 1; }
    mv -f -- "$_ppw_tmp" "$ST/pending.json" || { rm -f -- "$_ppw_tmp"; return 1; }
    pm_state_sync_path "$ST" || return 1
    return 0
}

pm_quarantine() { # STATE ATTEMPT REASON SRC_DIR
    _pq_dst=$1/quarantine/$2
    rm -rf -- "$_pq_dst" 2>/dev/null || :
    mkdir -p -- "$_pq_dst" 2>/dev/null || return 1
    if [ -n "${4:-}" ] && [ -d "$4" ] && [ ! -L "$4" ]; then
        mv -- "$4" "$_pq_dst/bundle" 2>/dev/null || :
    fi
    printf 'attempt=%s\nreason=%s\nat=%s\n' "$2" "$3" "$(pm_now)" > "$_pq_dst/reason" 2>/dev/null || :
    pm_note "$1" "quarantine:${2}:${3}"
}

pm_clear_txn() { # STATE ATTEMPT
    _pct_state=$1
    _pct_attempt=$2
    pm_step cleanup
    [ -n "$_pct_attempt" ] || return 0
    # Nothing is dropped without a durable terminal record.
    # The caller always writes the receipt (and, for failure outcomes, the
    # barrier) first; if neither is provably there, the whole scene stays.
    if ! pm_receipt_has "$_pct_state" "$_pct_attempt" &&
        ! pm_receipt_barrier_exists "$_pct_state" "$_pct_attempt"; then
        pm_note "$_pct_state" "cleanup-unproven:$_pct_attempt"
        return 1
    fi
    # (1) claimed directory first, while claim.json still proves its identity.
    if [ -e "$INBOX/claimed-$_pct_attempt" ] || [ -L "$INBOX/claimed-$_pct_attempt" ]; then
        if [ ! -d "$INBOX/claimed-$_pct_attempt" ] ||
            [ -L "$INBOX/claimed-$_pct_attempt" ] ||
            ! pm_claimed_matches_claim "$INBOX/claimed-$_pct_attempt" "$_pct_attempt"; then
            pm_freeze "$_pct_state" "cleanup-claimed-mismatch:$_pct_attempt"
            return 1
        fi
        rm -rf -- "$INBOX/claimed-$_pct_attempt" 2>/dev/null || {
            pm_freeze "$_pct_state" "cleanup-claimed-unremovable:$_pct_attempt"
            return 1
        }
        pm_state_sync_path "$INBOX" 2>/dev/null || :
    fi
    # (2) pending before claim, so an interrupted cleanup never leaves a
    # pending record without its claim.
    if pm_state_file_ok "$_pct_state/pending.json"; then
        _pct_pa=$(pm_get "$_pct_state/pending.json" '.attempt // empty' 2>/dev/null || :)
        if [ "$_pct_pa" = "$_pct_attempt" ]; then
            rm -f -- "$_pct_state/pending.json" 2>/dev/null || {
                pm_freeze "$_pct_state" "cleanup-pending-unremovable:$_pct_attempt"
                return 1
            }
            pm_state_sync_path "$_pct_state" 2>/dev/null || :
        fi
    fi
    # (3) claim: still only when it names this attempt.
    if pm_state_file_ok "$_pct_state/claim.json"; then
        _pct_ca=$(pm_get "$_pct_state/claim.json" '.attempt // empty' 2>/dev/null || :)
        if [ "$_pct_ca" = "$_pct_attempt" ]; then
            rm -f -- "$_pct_state/claim.json" 2>/dev/null || {
                pm_freeze "$_pct_state" "cleanup-claim-unremovable:$_pct_attempt"
                return 1
            }
            pm_state_sync_path "$_pct_state" 2>/dev/null || :
        fi
    fi
    # (4) the work copy last: a crash before this point leaves a copy that
    # reconcile only removes once the terminal record above proves it dead.
    if [ -d "$_pct_state/work-$_pct_attempt" ] &&
        [ ! -L "$_pct_state/work-$_pct_attempt" ]; then
        rm -rf -- "$_pct_state/work-$_pct_attempt" 2>/dev/null || :
    fi
    # (5) the attempt-scoped measurement file. It is a probe artifact of this
    # attempt, not an input of any record, so it is dropped with the rest once
    # the terminal record above is durable.
    rm -f -- "$_pct_state/measurements-$_pct_attempt.json" 2>/dev/null || :
    return 0
}

pm_write_applied() { # GEN ATTEMPT SNAPSHOT VERSION BUNDLE LOCAL RESULT
    _pwa_tmp=$ST/.applied.tmp-$$
    "$JQ_BIN" -cn \
        --arg gen "$1" --arg attempt "$2" --arg snapshot "$3" \
        --argjson version "$4" --arg bundle "$5" --arg local "$6" \
        --arg result "$7" --arg device "$DEVICE" --arg at "$(pm_now)" '
        {schema:1, device_id:$device, snapshot_id:$snapshot, version:$version,
         gen:$gen, attempt:$attempt, bundle_digest:$bundle,
         local_inputs_digest:$local, result:$result, at:$at}
    ' > "$_pwa_tmp" 2>/dev/null || { rm -f -- "$_pwa_tmp"; return 1; }
    pm_state_sync_path "$_pwa_tmp" || { rm -f -- "$_pwa_tmp"; return 1; }
    mv -f -- "$_pwa_tmp" "$ST/applied.json" || { rm -f -- "$_pwa_tmp"; return 1; }
    pm_state_sync_path "$ST" || return 1
    cp -f -- "$ST/applied.json" "$ST/.last-good.tmp-$$" 2>/dev/null &&
        mv -f -- "$ST/.last-good.tmp-$$" "$ST/last-good.json" 2>/dev/null || :
    return 0
}

# Remove a generation unless it is the one ``active`` names. Returns 0 removed
# or absent, 2 refused because it is active, 1 delete failure.
pm_gen_remove_if_inactive() { # GEN
    _gri_gen=$1
    pm_gen_valid "$_gri_gen" || return 1
    [ "$(pm_read_active)" = "$_gri_gen" ] && return 2
    _gri_dir=$(pm_state_gen_dir "$ST" "$_gri_gen")
    if [ ! -e "$_gri_dir" ] && [ ! -L "$_gri_dir" ]; then
        return 0
    fi
    [ -d "$_gri_dir" ] && [ ! -L "$_gri_dir" ] || return 1
    rm -rf -- "$_gri_dir" 2>/dev/null || return 1
    pm_state_sync_path "$ST/generations" 2>/dev/null || :
    return 0
}

# ------------------------------------------------------------------ hooks
# Default stage-A generator. Its inputs are the verified bundle copy, the
# private base/params snapshots and the device-local ranking the engine
# exported as V11_MEASUREMENTS. snapshot/devices/rules also change the bundle
# digest (and so the generation id); run.json is delivery metadata and is not
# read here at all.
platform_materialize() { # WORK BASE PARAMS OUT
    _pdm_work=$1
    _pdm_base=$2
    _pdm_params=$3
    _pdm_out=$4
    [ -n "$_pdm_work" ] && [ -d "$_pdm_work" ] && [ ! -L "$_pdm_work" ] || return 1
    for _pdm_name in snapshot.json run.json rules.json devices.json; do
        [ -f "$_pdm_work/$_pdm_name" ] && [ ! -L "$_pdm_work/$_pdm_name" ] || return 1
    done
    # The device-local ranking is the measurement input. run.json is only the
    # controller's delivery summary and is never read here: without the ranking
    # the engine exported there is nothing to build pools from, so refuse.
    _pdm_measurements=${V11_MEASUREMENTS:-}
    [ -n "$_pdm_measurements" ] && [ -f "$_pdm_measurements" ] &&
        [ ! -L "$_pdm_measurements" ] || return 1
    "$JQ_BIN" -c -n --arg E "$ENGINE" --slurpfile base "$_pdm_base" \
        --rawfile params "$_pdm_params" \
        --slurpfile snapshot "$_pdm_work/snapshot.json" \
        --slurpfile measurements "$_pdm_measurements" \
        --slurpfile rules "$_pdm_work/rules.json" \
        --slurpfile devices "$_pdm_work/devices.json" '
        {schema:1, engine:$E, base:$base[0],
         params:($params | split("\u0000") | map(select(length>0))),
         snapshot:$snapshot[0], measurements:$measurements[0], rules:$rules[0],
         devices:$devices[0]}
    ' > "$_pdm_out" 2>/dev/null
}

pm_load_hooks() { # FILE
    [ -n "$1" ] || return 0
    [ -r "$1" ] || die missing-platform-hooks
    # shellcheck disable=SC1090
    . "$1" || die platform-hooks-load
    for _ph in platform_restart platform_verify platform_stop; do
        command -v "$_ph" >/dev/null 2>&1 || die "missing-hook:$_ph"
    done
    return 0
}

# --------------------------------------------------------------- receipts
# Write a receipt; an existing receipt for this attempt is only acceptable when
# it validates and describes exactly the terminal state being recorded.
# A conflict is never a success: a mismatch freezes and keeps the scene, a real
# write failure is fatal for the caller, which must keep the scene too.
pm_receipt_at() { # ATTEMPT SNAPSHOT RESULT ERROR GEN BUNDLE LOCAL STAGE DECLARED
    PM_RECEIPT_COMPARISON=null
    if [ -f "$ST/work-$1/comparison.json" ] && [ ! -L "$ST/work-$1/comparison.json" ]; then
        PM_RECEIPT_COMPARISON=$(cat "$ST/work-$1/comparison.json") || return 1
    fi
    export PM_RECEIPT_COMPARISON
    # The historical callers pass a non-digest ninth word (pending/claimed) that
    # the receipt contract never accepted; only a well-formed digest is evidence.
    _pra_declared=${9:-}
    case $_pra_declared in
        sha256:*) pm_receipt_sha_ok "$_pra_declared" || _pra_declared= ;;
        *) _pra_declared= ;;
    esac
    pm_receipt_write "$ST" "$1" "$2" "$DEVICE" "$3" "$4" "$5" "$6" "$7" "${8:-}" "$_pra_declared"
    _pra_rc=$?
    case $_pra_rc in
        0) return 0 ;;
        3)
            if pm_receipt_matches "$ST" "$1" "$DEVICE" "$2" "$5" "$6" "$7" "$3" "$4"; then
                pm_note "$ST" "receipt-exists:$1"
                return 0
            fi
            pm_freeze "$ST" "receipt-mismatch:$1"
            printf 'apply-v11: receipt-mismatch:%s\n' "$1" >&2
            return 2
            ;;
        *)
            printf 'apply-v11: receipt-write-failed:%s\n' "${8:-unknown}" >&2
            return 1
            ;;
    esac
}

pm_barrier_or_die() { # ATTEMPT RESULT ERROR
    if ! pm_receipt_barrier "$ST" "$1" "$2" "$3"; then
        printf 'apply-v11: barrier-write-failed:%s\n' "$1" >&2
        exit 78
    fi
    return 0
}

# Idempotently confirm or write the barrier ATTEMPT/RESULT/ERROR. Recovery needs
# this because a crash can land between the durable receipt and the barrier: the
# terminal state is the *pair*, so the next run must complete it before it
# settles anything (same format as pm_receipt_barrier). An existing barrier is
# evidence: it is confirmed only when it already names the same result/error,
# and never overwritten with different content.
# Returns 0 confirmed/written, 1 write failure, 2 conflicting barrier.
pm_barrier_ensure() { # ATTEMPT RESULT ERROR
    _pbe_file=$ST/barriers/$1
    if [ -e "$_pbe_file" ] || [ -L "$_pbe_file" ]; then
        [ -f "$_pbe_file" ] && [ ! -L "$_pbe_file" ] || return 2
        [ "$(sed -n 's/^result=//p' "$_pbe_file" 2>/dev/null)" = "$2" ] || return 2
        [ "$(sed -n 's/^error=//p' "$_pbe_file" 2>/dev/null)" = "$3" ] || return 2
        return 0
    fi
    pm_receipt_barrier "$ST" "$1" "$2" "$3" || return 1
    return 0
}

# True when applied.json already records this attempt and generation (the
# commit point). Read-only. Returns 1 when applied.json is absent (definitely
# uncommitted) and 2 when it exists but cannot be read or validated
# (undecidable - the caller must freeze, not roll back).
pm_commit_of_attempt() { # ATTEMPT GEN
    case $(pm_applied_state) in
        none) return 1 ;;
        ok) ;;
        *) return 2 ;;
    esac
    _coa_att=$(pm_state_applied_get "$ST" attempt 2>/dev/null) || return 2
    _coa_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null) || return 2
    [ "$_coa_att" = "$1" ] && [ "$_coa_gen" = "$2" ] || return 1
    _coa_res=$(pm_state_applied_get "$ST" result 2>/dev/null) || return 2
    case $_coa_res in
        applied|applied-degraded) return 0 ;;
    esac
    return 1
}

# A committed transaction is finished: re-prove the running generation and make
# sure a success receipt exists. Never roll back, never write a failed receipt
# over the committed one.
pm_finalize_committed() { # ATTEMPT GEN
    _fc_att=$1
    _fc_gen=$2
    _fc_dir=$(pm_state_gen_dir "$ST" "$_fc_gen")
    _fc_snapshot=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null || :)
    _fc_bundle=$(pm_state_applied_get "$ST" bundle_digest 2>/dev/null || :)
    _fc_local=$(pm_state_applied_get "$ST" local_inputs_digest 2>/dev/null || :)
    _fc_result=$(pm_state_applied_get "$ST" result 2>/dev/null || :)
    case $_fc_result in
        applied|applied-degraded) ;;
        *) _fc_result=applied ;;
    esac
    if ! pm_state_gen_exists "$ST" "$_fc_gen"; then
        pm_freeze "$ST" committed-generation-missing
        return 10
    fi
    # The generation's meta and content must still be the committed ones before
    # anything is proven against it.
    if ! pm_state_gen_meta_ok "$ST" "$_fc_gen" "$_fc_snapshot"; then
        pm_freeze "$ST" committed-generation-corrupt
        return 10
    fi
    if ! pm_run_hook platform_verify "$_fc_dir" >/dev/null 2>&1; then
        pm_freeze "$ST" committed-verify-failed
        return 10
    fi
    if [ "$(pm_read_active)" != "$_fc_gen" ]; then
        pm_state_set_active "$ST" "$_fc_gen" || { pm_freeze "$ST" committed-active-restore; return 10; }
    fi
    pm_receipt_at "$_fc_att" "$_fc_snapshot" "$_fc_result" "" "$_fc_gen" \
        "$_fc_bundle" "$_fc_local" verified || exit 78
    pm_clear_txn "$ST" "$_fc_att" || :
    return 0
}

# Prove that a *crashed* attempt never crossed the "stop the old generation"
# boundary, so that settling it as not-switched is safe. Exit 3 of a recovery
# restart only says that call signalled nothing; it says nothing about what an
# earlier, interrupted call did before the crash. The proof is the running
# process itself, never the exit code:
#   * platform_verify(OLD) answers 0: exactly one process, with the pid,
#     starttime, argv and config of this generation (the shipped hooks prove
#     all four), so the old process was never stopped and replaced;
#   * platform_verify(NEW) does not answer 0: the new generation was never
#     started, or is not the one running;
#   * applied.json is absent or still names OLD: the running generation is the
#     committed one, not a half-committed new one.
# Read-only: no receipt, barrier, pointer or generation change. Anything that
# cannot be proven keeps the scene for the caller to freeze.

# Resolve a running generation after a switch: re-verify, then commit or roll
# back. Returns 0 resolved, 10 refused/frozen.
pm_resolve_running() { # ATTEMPT GEN_OLD GEN_NEW SNAPSHOT VERSION BUNDLE LOCAL
    _rr_attempt=$1
    _rr_old=$2
    _rr_new=$3
    _rr_snapshot=$4
    _rr_version=$5
    _rr_bundle=$6
    _rr_local=$7
    _rr_dir=$(pm_state_gen_dir "$ST" "$_rr_new")

    # Commit point first: nothing below may undo a committed switch, and an
    # unreadable applied.json means "cannot tell" - freeze, never roll back.
    pm_commit_of_attempt "$_rr_attempt" "$_rr_new"
    case $? in
        0) pm_finalize_committed "$_rr_attempt" "$_rr_new"; return $? ;;
        2) pm_freeze "$ST" applied-undecidable; return 10 ;;
    esac

    _rr_active=$(pm_read_active)
    _rr_restart=0
    pm_run_hook platform_restart "$_rr_dir" >/dev/null 2>&1 || _rr_restart=$?
    if [ "$_rr_restart" -eq 3 ]; then
        # Exit 3 proves only that *this* call signalled nothing. This is crash
        # recovery, so the interrupted attempt may already have stopped the old
        # generation and started the new one before it died; treating 3 as
        # "nothing was ever touched" would then delete the generation that is
        # actually running. Only a process-level proof that the switch never
        # crossed the stop boundary may settle lightly. Anything that cannot be
        # proven keeps the generations, the records and the pointer exactly as
        # they are, and freezes for an operator.
        # A refused restart during *recovery* proves nothing about the crashed
        # run: the same records it would read were written by that run. Without
        # a durable "touching" marker the only safe answer is to keep every
        # object and freeze for an operator.
        pm_freeze "$ST" restart-refused-unproven
        return 10
    fi
    if [ "$_rr_active" != "$_rr_new" ]; then
        # Re-point at the generation this attempt meant to run before proving.
        # Deliberately after the refusal branch: an unprovable refusal must not
        # leave the pointer moved.
        if ! pm_state_set_active "$ST" "$_rr_new"; then
            pm_freeze "$ST" pending-active-unrestorable
            return 10
        fi
    fi
    if [ "$_rr_restart" -eq 0 ] &&
       pm_run_hook platform_verify "$_rr_dir" >/dev/null 2>&1; then
        _rr_result=applied
        pm_write_applied "$_rr_new" "$_rr_attempt" "$_rr_snapshot" "$_rr_version" \
            "$_rr_bundle" "$_rr_local" "$_rr_result" || { pm_freeze "$ST" applied-write; return 10; }
        if ! pm_installed_exists; then
            pm_state_write_installed "$ST" "$_rr_new" ||
                { pm_freeze "$ST" installed-write; return 10; }
        fi
        pm_receipt_at "$_rr_attempt" "$_rr_snapshot" "$_rr_result" "" "$_rr_new" \
            "$_rr_bundle" "$_rr_local" verified || exit 78
        pm_clear_txn "$ST" "$_rr_attempt" || :
        return 0
    fi
    # Verification failed.
    if [ "$_rr_old" = "$_rr_new" ]; then
        # gen_old == gen_new: there is no distinct generation to return to and
        # deleting or stopping the active generation would destroy the running
        # service. Report and keep everything in place.
        pm_receipt_at "$_rr_attempt" "$_rr_snapshot" failed unknown "$_rr_new" \
            "$_rr_bundle" "$_rr_local" switched || exit 78
        pm_barrier_or_die "$_rr_attempt" failed unknown
        pm_clear_txn "$ST" "$_rr_attempt" || :
        return 0
    fi
    if pm_gen_valid "$_rr_old"; then
        pm_state_set_active "$ST" "$_rr_old" || { pm_freeze "$ST" rollback-switch; return 10; }
        if pm_run_hook platform_restart "$(pm_state_gen_dir "$ST" "$_rr_old")" >/dev/null 2>&1 &&
           pm_run_hook platform_verify "$(pm_state_gen_dir "$ST" "$_rr_old")" >/dev/null 2>&1; then
            pm_receipt_at "$_rr_attempt" "$_rr_snapshot" failed rolled-back "$_rr_new" \
                "$_rr_bundle" "$_rr_local" switched || exit 78
            pm_barrier_or_die "$_rr_attempt" failed rolled-back
            pm_gen_remove_if_inactive "$_rr_new" || :
            pm_quarantine "$ST" "$_rr_attempt" rolled-back "$INBOX/claimed-$_rr_attempt" || :
            pm_clear_txn "$ST" "$_rr_attempt" || :
            return 0
        fi
        pm_receipt_at "$_rr_attempt" "$_rr_snapshot" failed rollback-unconfirmed "$_rr_new" \
            "$_rr_bundle" "$_rr_local" switched || exit 78
        pm_barrier_or_die "$_rr_attempt" failed rollback-unconfirmed
        pm_freeze "$ST" rollback-unconfirmed
        return 10
    fi
    # First install: no old generation to return to; stop and confirm exit.
    if pm_run_hook platform_stop "$_rr_dir" >/dev/null 2>&1; then
        # Receipt first, generation removal only after it is durable.
        pm_receipt_at "$_rr_attempt" "$_rr_snapshot" failed pre-commit "$_rr_new" \
            "$_rr_bundle" "$_rr_local" switched || exit 78
        pm_barrier_or_die "$_rr_attempt" failed pre-commit
        pm_state_clear_active "$ST" || { pm_freeze "$ST" active-clear; return 10; }
        pm_gen_remove_if_inactive "$_rr_new" || :
        pm_quarantine "$ST" "$_rr_attempt" pre-commit "$INBOX/claimed-$_rr_attempt" || :
        pm_clear_txn "$ST" "$_rr_attempt" || :
        return 0
    fi
    pm_receipt_at "$_rr_attempt" "$_rr_snapshot" failed unknown "$_rr_new" \
        "$_rr_bundle" "$_rr_local" switched || exit 78
    pm_barrier_or_die "$_rr_attempt" failed unknown
    pm_freeze "$ST" stop-unconfirmed
    return 10
}

# Complete the settlement of a terminal attempt from its receipt.
# A durable receipt ends the attempt: it is never replaced, and its result
# decides what the leftover scene means. Only states that the receipt proves are
# cleaned up; anything else freezes and keeps the evidence.
pm_finish_from_receipt() { # ATTEMPT GEN_OLD GEN_NEW
    _ffr_att=$1
    _ffr_old=$2
    _ffr_new=$3
    _ffr_file=$ST/receipts/$_ffr_att.json
    pm_receipt_validate "$_ffr_file" || return 1
    _ffr_res=$(pm_state_json_get "$_ffr_file" '.result' 2>/dev/null) || return 1
    _ffr_err=$(pm_state_json_get "$_ffr_file" '.error // empty' 2>/dev/null) || :
    _ffr_gen=$(pm_state_json_get "$_ffr_file" '.gen // empty' 2>/dev/null) || :
    case $_ffr_res in
        applied|applied-degraded)
            # A success receipt only stands behind a real commit record.
            pm_commit_of_attempt "$_ffr_att" "$_ffr_gen"
            case $? in
                0) pm_finalize_committed "$_ffr_att" "$_ffr_gen"; return $? ;;
                2) pm_freeze "$ST" applied-undecidable; return 10 ;;
            esac
            pm_freeze "$ST" receipt-applied-without-commit
            return 10
            ;;
        failed)
            case $_ffr_err in
                pre-commit)
                    # The receipt was written after a confirmed stop.
                    if [ -n "$_ffr_gen" ] && [ "$(pm_read_active)" = "$_ffr_gen" ]; then
                        pm_state_clear_active "$ST" ||
                            { pm_freeze "$ST" active-clear; return 10; }
                    fi
                    pm_gen_remove_if_inactive "$_ffr_gen" || :
                    pm_quarantine "$ST" "$_ffr_att" pre-commit \
                        "$INBOX/claimed-$_ffr_att" || :
                    pm_clear_txn "$ST" "$_ffr_att" || :
                    return 0
                    ;;
                rolled-back)
                    if pm_gen_valid "$_ffr_old"; then
                        if [ "$(pm_read_active)" != "$_ffr_old" ]; then
                            pm_state_set_active "$ST" "$_ffr_old" ||
                                { pm_freeze "$ST" rollback-switch; return 10; }
                        fi
                        pm_gen_remove_if_inactive "$_ffr_new" || :
                        pm_quarantine "$ST" "$_ffr_att" rolled-back \
                            "$INBOX/claimed-$_ffr_att" || :
                        pm_clear_txn "$ST" "$_ffr_att" || :
                        return 0
                    fi
                    pm_freeze "$ST" receipt-rolled-back-without-old
                    return 10
                    ;;
                restart-refused)
                    # The restart was refused before it touched the running
                    # generation (platform_restart exit 3): nothing was
                    # stopped, nothing was started, and only the engine's
                    # pointer had moved. Put it back on the old generation (or
                    # clear it on a first install), drop the generation this
                    # attempt never started, and settle - no rollback restart,
                    # no freeze. This is a terminal, provable state.
                    #
                    # The terminal state is receipt *and* barrier, and a crash
                    # can land between the two (the receipt is written first).
                    # Confirm or write the barrier - same format as the live
                    # path - before anything is cleaned up. If it cannot be
                    # written, or an existing barrier disagrees, the whole
                    # transaction stays: nothing is settled.
                    pm_barrier_ensure "$_ffr_att" failed restart-refused
                    case $? in
                        0) ;;
                        *)
                            pm_freeze "$ST" "barrier-unproven:$_ffr_att"
                            return 10
                            ;;
                    esac
                    if pm_gen_valid "$_ffr_old"; then
                        if [ "$(pm_read_active)" != "$_ffr_old" ]; then
                            pm_state_set_active "$ST" "$_ffr_old" ||
                                { pm_freeze "$ST" rollback-switch; return 10; }
                        fi
                    elif [ -n "$_ffr_gen" ] &&
                        [ "$(pm_read_active)" = "$_ffr_gen" ]; then
                        pm_state_clear_active "$ST" ||
                            { pm_freeze "$ST" active-clear; return 10; }
                    fi
                    pm_gen_remove_if_inactive "$_ffr_gen" || :
                    pm_quarantine "$ST" "$_ffr_att" restart-refused \
                        "$INBOX/claimed-$_ffr_att" || :
                    pm_clear_txn "$ST" "$_ffr_att" || :
                    return 0
                    ;;
                *)
                    # unknown / rollback-unconfirmed / anything else: the scene
                    # is undecidable, so it is kept and the device freezes.
                    pm_freeze "$ST" "receipt-terminal:${_ffr_err:-none}"
                    return 10
                    ;;
            esac
            ;;
    esac
    pm_freeze "$ST" "receipt-terminal:$_ffr_res"
    return 10
}

pm_handle_pending() {
    _hp_file=$ST/pending.json
    pm_state_file_ok "$_hp_file" || return 0
    # applied.json decides whether this attempt may still be rolled back or
    # re-proved. An unreadable record is undecidable: freeze, keep everything.
    if [ "$(pm_applied_state)" = invalid ]; then
        pm_freeze "$ST" applied-undecidable
        return 10
    fi
    _hp_attempt=$(pm_get "$_hp_file" '.attempt' || :)
    _hp_stage=$(pm_get "$_hp_file" '.stage' || :)
    _hp_gen_old=$(pm_get "$_hp_file" '.gen_old // empty' || :)
    _hp_gen_new=$(pm_get "$_hp_file" '.gen_new' || :)
    _hp_snapshot=$(pm_get "$_hp_file" '.snapshot_id' || :)
    _hp_version=$(pm_get "$_hp_file" '.version' || :)
    _hp_bundle=$(pm_get "$_hp_file" '.bundle_digest' || :)
    _hp_local=$(pm_get "$_hp_file" '.local_inputs_digest' || :)
    _hp_device=$(pm_get "$_hp_file" '.device_id' || :)
    if ! pm_attempt_valid "$_hp_attempt" || ! pm_gen_valid "$_hp_gen_new" ||
        ! pm_snapshot_valid "$_hp_snapshot" || [ "$_hp_device" != "$DEVICE" ] ||
        [ -z "$_hp_bundle" ] || [ -z "$_hp_local" ] ||
        { [ -n "$_hp_gen_old" ] && ! pm_gen_valid "$_hp_gen_old"; }; then
        # A receipt is keyed by the attempt id, so a record that cannot name one
        # (or that is otherwise unreadable) can only freeze: no receipt is
        # invented from a malformed identifier.
        if pm_attempt_valid "$_hp_attempt"; then
            _hp_snap=${_hp_snapshot:-v0-000000000000}
            pm_snapshot_valid "$_hp_snap" || _hp_snap=v0-000000000000
            pm_receipt_at "$_hp_attempt" "$_hp_snap" failed unknown "" "" "" "" pending \
                || exit 78
        else
            pm_note "$ST" "pending-invalid-attempt:${_hp_attempt:-none}"
        fi
        pm_freeze "$ST" pending-corrupt
        return 10
    fi
    # Every still-existing record for this attempt must agree
    # with pending on all six identity fields *before* a receipt is written or
    # anything is dropped. A missing claim record is not "nothing to check" -
    # a pending transaction is always preceded by its claim, so its absence is
    # itself an unprovable scene and the device freezes.
    _hp_claim=$(pm_claim_evidence "$ST" "$_hp_attempt") || {
        pm_freeze "$ST" "pending-claim-missing:$_hp_attempt"
        return 10
    }
    if [ "$(printf '%s\n' "$_hp_claim" | cut -f2)" != "$_hp_snapshot" ] ||
        [ "$(printf '%s\n' "$_hp_claim" | cut -f3)" != "$_hp_device" ] ||
        [ "$(printf '%s\n' "$_hp_claim" | cut -f4)" != "$_hp_gen_new" ] ||
        [ "$(printf '%s\n' "$_hp_claim" | cut -f5)" != "$_hp_bundle" ] ||
        [ "$(printf '%s\n' "$_hp_claim" | cut -f6)" != "$_hp_local" ]; then
        pm_freeze "$ST" "pending-claim-mismatch:$_hp_attempt"
        return 10
    fi
    _hp_claimed=$INBOX/claimed-$_hp_attempt
    if [ -e "$_hp_claimed" ] || [ -L "$_hp_claimed" ]; then
        if [ ! -d "$_hp_claimed" ] || [ -L "$_hp_claimed" ] ||
            ! pm_claimed_matches_claim "$_hp_claimed" "$_hp_attempt"; then
            pm_freeze "$ST" "pending-claimed-mismatch:$_hp_attempt"
            return 10
        fi
    fi
    _hp_work=$ST/work-$_hp_attempt
    if [ -e "$_hp_work" ] || [ -L "$_hp_work" ]; then
        if [ ! -d "$_hp_work" ] || [ -L "$_hp_work" ]; then
            pm_freeze "$ST" "pending-work-mismatch:$_hp_attempt"
            return 10
        fi
        _hp_wid=$(pm_claimed_identity "$_hp_work") || {
            pm_freeze "$ST" "pending-work-mismatch:$_hp_attempt"
            return 10
        }
        _hp_wdig=$(pm_digest_bundle "$_hp_work" "$DEVICE" "$ENGINE") || {
            pm_freeze "$ST" "pending-work-mismatch:$_hp_attempt"
            return 10
        }
        if [ "${_hp_wid%%	*}" != "$_hp_snapshot" ] ||
            [ "${_hp_wid#*	}" != "$_hp_device" ] ||
            [ "$_hp_wdig" != "$_hp_bundle" ]; then
            pm_freeze "$ST" "pending-work-mismatch:$_hp_attempt"
            return 10
        fi
    fi
    _hp_active=$(pm_read_active)
    # A durable receipt already ended this attempt: settle from it, never
    # re-commit and never overwrite it. The receipt must
    # first be proven to describe *this* pending transaction - same attempt,
    # snapshot and device, and (when it names one) the same gen_new.
    # The comparison is strict over all six identity fields (attempt, device,
    # snapshot, generation, bundle_digest, local_inputs_digest); a receipt that
    # cannot prove one of them (null, missing, different) is not trusted to drop
    # or settle the scene: freeze and keep everything.
    if pm_receipt_has "$ST" "$_hp_attempt"; then
        if ! pm_receipt_identity_strict "$ST" "$_hp_attempt" "$DEVICE" \
            "$_hp_snapshot" "$_hp_gen_new" "$_hp_bundle" "$_hp_local"; then
            pm_freeze "$ST" "receipt-pending-mismatch:$_hp_attempt"
            return 10
        fi
        pm_finish_from_receipt "$_hp_attempt" "$_hp_gen_old" "$_hp_gen_new"
        return $?
    fi
    case $_hp_stage in
        prepared)
            if [ "$_hp_gen_new" = "$_hp_active" ]; then
                # The pointer already moved: this is a switched transaction, so
                # verify it. The generation is never deleted here.
                pm_resolve_running "$_hp_attempt" "$_hp_gen_old" "$_hp_gen_new" \
                    "$_hp_snapshot" "$_hp_version" "$_hp_bundle" "$_hp_local"
                return $?
            fi
            if [ "$_hp_active" = "$_hp_gen_old" ] ||
               { [ -z "$_hp_active" ] && [ -z "$_hp_gen_old" ]; }; then
                # Nothing was switched yet: report first, then drop gen_new.
                pm_receipt_at "$_hp_attempt" "$_hp_snapshot" failed pre-commit \
                    "$_hp_gen_new" "$_hp_bundle" "$_hp_local" prepared || exit 78
                pm_barrier_or_die "$_hp_attempt" failed pre-commit
                pm_gen_remove_if_inactive "$_hp_gen_new" || :
                pm_quarantine "$ST" "$_hp_attempt" pre-commit "$INBOX/claimed-$_hp_attempt" || :
                pm_clear_txn "$ST" "$_hp_attempt" || :
                return 0
            fi
            pm_freeze "$ST" pending-prepared-active-mismatch
            return 10
            ;;
        switched|verified)
            pm_resolve_running "$_hp_attempt" "$_hp_gen_old" "$_hp_gen_new" \
                "$_hp_snapshot" "$_hp_version" "$_hp_bundle" "$_hp_local"
            return $?
            ;;
        *)
            pm_freeze "$ST" pending-stage-invalid
            return 10
            ;;
    esac
}

# Prove that a claimed bundle directory is exactly the leftover copy of the
# transaction its *claim record* describes. Every one
# of the six fields must be provable - attempt (directory name vs the record),
# device, snapshot, bundle_digest (recomputed from the directory's bytes),
# generation and local_inputs_digest (from the claim record). A claim record
# without all of them, a directory whose bytes disagree, or a record naming
# another directory answers 1: the caller freezes and keeps the evidence.
pm_claimed_matches_claim() { # DIR ATTEMPT
    _cmc_dir=$1
    _cmc_att=$2
    _cmc_claim=$(pm_claim_evidence "$ST" "$_cmc_att") || return 1
    _cmc_snap=$(printf '%s\n' "$_cmc_claim" | cut -f2)
    _cmc_dev=$(printf '%s\n' "$_cmc_claim" | cut -f3)
    _cmc_bundle=$(printf '%s\n' "$_cmc_claim" | cut -f5)
    [ "$_cmc_dev" = "$DEVICE" ] || return 1
    _cmc_rec=$(pm_get "$ST/claim.json" '.dir // empty' 2>/dev/null || :)
    case $_cmc_rec in
        "$_cmc_dir"|"$INBOX/bundle-$_cmc_snap-$_cmc_att") ;;
        *) return 1 ;;
    esac
    _cmc_id=$(pm_claimed_identity "$_cmc_dir") || return 1
    [ "${_cmc_id%%	*}" = "$_cmc_snap" ] || return 1
    [ "${_cmc_id#*	}" = "$_cmc_dev" ] || return 1
    _cmc_bd=$(pm_digest_bundle "$_cmc_dir" "$DEVICE" "$ENGINE") || return 1
    [ "$_cmc_bd" = "$_cmc_bundle" ] || return 1
    return 0
}

# Prove that a claimed directory is the leftover copy of the attempt that
# applied.json records as committed. applied.json is the authority for the
# transaction identity; the directory must agree on attempt, snapshot, device
# and byte-level bundle digest, and the recorded generation must exist with a
# meta record that carries the same bundle/local digests. Anything unprovable
# answers 1 (freeze, keep).
pm_claimed_matches_committed() { # DIR ATTEMPT
    _cmk_dir=$1
    _cmk_att=$2
    [ "$(pm_applied_state)" = ok ] || return 1
    _cmk_appatt=$(pm_state_applied_get "$ST" attempt 2>/dev/null || :)
    [ "$_cmk_appatt" = "$_cmk_att" ] || return 1
    _cmk_snap=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null || :)
    _cmk_dev=$(pm_state_applied_get "$ST" device_id 2>/dev/null || :)
    _cmk_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null || :)
    _cmk_bundle=$(pm_state_applied_get "$ST" bundle_digest 2>/dev/null || :)
    _cmk_local=$(pm_state_applied_get "$ST" local_inputs_digest 2>/dev/null || :)
    [ -n "$_cmk_snap" ] && [ -n "$_cmk_dev" ] && [ -n "$_cmk_gen" ] &&
        [ -n "$_cmk_bundle" ] && [ -n "$_cmk_local" ] || return 1
    pm_snapshot_valid "$_cmk_snap" || return 1
    pm_gen_valid "$_cmk_gen" || return 1
    [ "$_cmk_dev" = "$DEVICE" ] || return 1
    _cmk_id=$(pm_claimed_identity "$_cmk_dir") || return 1
    [ "${_cmk_id%%	*}" = "$_cmk_snap" ] || return 1
    [ "${_cmk_id#*	}" = "$_cmk_dev" ] || return 1
    _cmk_bd=$(pm_digest_bundle "$_cmk_dir" "$DEVICE" "$ENGINE") || return 1
    [ "$_cmk_bd" = "$_cmk_bundle" ] || return 1
    pm_state_gen_exists "$ST" "$_cmk_gen" || return 1
    pm_state_gen_meta_ok "$ST" "$_cmk_gen" "$_cmk_snap" || return 1
    _cmk_meta=$(pm_state_gen_meta "$ST" "$_cmk_gen")
    [ "$(pm_state_json_get "$_cmk_meta" '.bundle_digest' 2>/dev/null || :)" = "$_cmk_bundle" ] ||
        return 1
    [ "$(pm_state_json_get "$_cmk_meta" '.local_inputs_digest' 2>/dev/null || :)" = "$_cmk_local" ] ||
        return 1
    return 0
}

# Settle one leftover claimed directory: keep an existing receipt, otherwise
# record failed/unknown and quarantine. Receipt and barrier come before the
# directory is moved, so a write failure keeps the evidence.
pm_settle_claimed() { # DIR REASON [BARRIER]
    _sc_dir=$1
    _sc_reason=$2
    _sc_barrier=${3:-yes}
    _sc_att=${_sc_dir##*/claimed-}
    if ! pm_attempt_valid "$_sc_att"; then
        pm_note "$ST" "claimed-invalid:${_sc_dir##*/}"
        return 0
    fi
    if pm_receipt_has "$ST" "$_sc_att"; then
        # Never drop a claimed directory on the strength of a receipt that does
        # not describe it. The claim record must carry all six identity fields,
        # the directory must agree with it byte for byte, and the receipt must
        # match all six strictly. Anything else keeps the evidence and freezes.
        _sc_claim=$(pm_claim_evidence "$ST" "$_sc_att") || {
            pm_freeze "$ST" "claimed-claim-undecidable:$_sc_att"
            return 1
        }
        if ! pm_claimed_matches_claim "$_sc_dir" "$_sc_att"; then
            pm_freeze "$ST" "claimed-evidence-mismatch:$_sc_att"
            return 1
        fi
        _sc_snap=$(printf '%s\n' "$_sc_claim" | cut -f2)
        _sc_dev=$(printf '%s\n' "$_sc_claim" | cut -f3)
        _sc_gen=$(printf '%s\n' "$_sc_claim" | cut -f4)
        _sc_bundle=$(printf '%s\n' "$_sc_claim" | cut -f5)
        _sc_local=$(printf '%s\n' "$_sc_claim" | cut -f6)
        if ! pm_receipt_identity_strict "$ST" "$_sc_att" "$_sc_dev" \
            "$_sc_snap" "$_sc_gen" "$_sc_bundle" "$_sc_local"; then
            pm_freeze "$ST" "claimed-receipt-mismatch:$_sc_att"
            return 1
        fi
        rm -rf -- "$_sc_dir" 2>/dev/null || :
        return 0
    fi
    _sc_snapshot=$(pm_get "$_sc_dir/snapshot.json" '.snapshot_id' 2>/dev/null || :)
    pm_snapshot_valid "$_sc_snapshot" || _sc_snapshot=v0-000000000000
    pm_receipt_at "$_sc_att" "$_sc_snapshot" failed unknown "" "" "" "" claimed || exit 78
    if [ "$_sc_barrier" = yes ]; then
        pm_barrier_or_die "$_sc_att" failed unknown
    fi
    pm_quarantine "$ST" "$_sc_att" "$_sc_reason" "$_sc_dir" || :
    return 0
}

# Phase 1 of reconcile: read-only survey, then settle pending/claim/claimed by
# attempt:
#
#   1. applied.json must be decidable first; an invalid record freezes.
#   2. the attempt named by pending.json is settled first, with its own claimed
#      directory - a committed transaction is never re-judged or quarantined.
#   3. only then are the unrelated claimed directories settled. A directory of
#      an attempt that applied.json records as committed is dropped (no receipt,
#      no quarantine); one with a receipt is dropped; the rest is failed/unknown
#      and quarantined.
#   4. the round refuses to start a new transaction when it had to clean up more
#      than one claim or any unattributed claim.
pm_reconcile_attempts() {
    _ra_pending_att=
    if pm_state_file_ok "$ST/pending.json"; then
        _ra_pending_att=$(pm_get "$ST/pending.json" '.attempt' 2>/dev/null || :)
    fi
    _ra_claim_att=
    if pm_state_file_ok "$ST/claim.json"; then
        _ra_claim_att=$(pm_get "$ST/claim.json" '.attempt' 2>/dev/null || :)
    fi

    # The claim invariant is judged on what was found, not on what survives the
    # settling below: two claimed directories at survey time always stop the
    # round, even when one of them belongs to the pending attempt.
    _ra_total=0
    for _ra_dir in "$INBOX"/claimed-*; do
        [ -d "$_ra_dir" ] && [ ! -L "$_ra_dir" ] || continue
        _ra_total=$((_ra_total + 1))
    done

    _ra_applied=$(pm_applied_state)
    if [ "$_ra_applied" = invalid ]; then
        pm_freeze "$ST" applied-undecidable
        return 1
    fi

    if [ -n "$_ra_pending_att" ]; then
        if [ -n "$_ra_claim_att" ] && [ "$_ra_claim_att" != "$_ra_pending_att" ]; then
            # A claim naming a different attempt than pending
            # is a contradiction, not a stale record to be deleted. Freeze and
            # keep both records.
            pm_freeze "$ST" "pending-claim-attempt-mismatch:$_ra_claim_att"
            return 1
        fi
        pm_handle_pending
        [ "$?" -eq 0 ] || return 1
    fi

    _ra_applied_att=
    _ra_applied_gen=
    _ra_applied_snap=
    _ra_applied_dev=
    if [ "$_ra_applied" = ok ]; then
        _ra_applied_att=$(pm_state_applied_get "$ST" attempt 2>/dev/null || :)
        _ra_applied_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null || :)
        _ra_applied_snap=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null || :)
        _ra_applied_dev=$(pm_state_applied_get "$ST" device_id 2>/dev/null || :)
    fi
    # Pass 1: directories whose attempt is already terminated by its own
    # record (committed, or a durable receipt). They are only dropped - no
    # receipt, no quarantine, no re-judgement. Before a claimed
    # directory is dropped, its own identity must agree with the record that
    # terminates it (applied snapshot/device, or the receipt's identity).
    # The whole six-field identity must be provable - attempt,
    # device, snapshot, generation, bundle_digest (recomputed from the bytes)
    # and local_inputs_digest. Anything missing, conflicting or unprovable
    # freezes and keeps the directory.
    for _ra_dir in "$INBOX"/claimed-*; do
        [ -d "$_ra_dir" ] && [ ! -L "$_ra_dir" ] || continue
        _ra_att=${_ra_dir##*/claimed-}
        if ! pm_attempt_valid "$_ra_att"; then
            # Nothing can be recorded for an id that is not a valid attempt.
            pm_note "$ST" "claimed-invalid:${_ra_dir##*/}"
            continue
        fi
        if [ -n "$_ra_applied_att" ] && [ "$_ra_att" = "$_ra_applied_att" ] &&
            pm_commit_of_attempt "$_ra_att" "$_ra_applied_gen"; then
            if ! pm_claimed_matches_committed "$_ra_dir" "$_ra_att"; then
                pm_freeze "$ST" "committed-claimed-undecidable:$_ra_att"
                return 1
            fi
            pm_note "$ST" "committed-claimed-cleaned:$_ra_att"
            rm -rf -- "$_ra_dir" 2>/dev/null || :
            continue
        fi
        if pm_receipt_has "$ST" "$_ra_att"; then
            # The receipt is the authority, but only after the claim record and
            # the directory prove all six fields. Otherwise the evidence stays.
            if ! pm_claim_evidence "$ST" "$_ra_att" >/dev/null 2>&1; then
                pm_freeze "$ST" "claimed-claim-undecidable:$_ra_att"
                return 1
            fi
            if ! pm_claimed_matches_claim "$_ra_dir" "$_ra_att"; then
                pm_freeze "$ST" "claimed-receipt-mismatch:$_ra_att"
                return 1
            fi
            _ra_claim=$(pm_claim_evidence "$ST" "$_ra_att")
            if ! pm_receipt_identity_strict "$ST" "$_ra_att" \
                "$(printf '%s\n' "$_ra_claim" | cut -f3)" \
                "$(printf '%s\n' "$_ra_claim" | cut -f2)" \
                "$(printf '%s\n' "$_ra_claim" | cut -f4)" \
                "$(printf '%s\n' "$_ra_claim" | cut -f5)" \
                "$(printf '%s\n' "$_ra_claim" | cut -f6)"; then
                pm_freeze "$ST" "claimed-receipt-mismatch:$_ra_att"
                return 1
            fi
            rm -rf -- "$_ra_dir" 2>/dev/null || :
        fi
    done
    # Pass 2: anything still claimed has no record of its own and is settled as
    # failed/unknown + quarantine, after the associated attempts above.
    for _ra_dir in "$INBOX"/claimed-*; do
        [ -d "$_ra_dir" ] && [ ! -L "$_ra_dir" ] || continue
        _ra_att=${_ra_dir##*/claimed-}
        pm_attempt_valid "$_ra_att" || continue
        pm_receipt_has "$ST" "$_ra_att" && continue
        pm_settle_claimed "$_ra_dir" unclaimed-orphan
    done
    rm -f -- "$ST/claim.json" 2>/dev/null || :

    # Work copies left over from an interrupted cleanup. Only
    # an attempt with a durable terminal record - its receipt or its barrier -
    # authorises deleting the copy; anything else is kept as evidence.
    for _ra_work in "$ST"/work-*; do
        [ -d "$_ra_work" ] && [ ! -L "$_ra_work" ] || continue
        _ra_watt=${_ra_work##*/work-}
        pm_attempt_valid "$_ra_watt" || continue
        if pm_receipt_has "$ST" "$_ra_watt" ||
            pm_receipt_barrier_exists "$ST" "$_ra_watt"; then
            rm -rf -- "$_ra_work" 2>/dev/null || :
        else
            pm_note "$ST" "work-unproven:$_ra_watt"
        fi
    done

    # Uncommitted bundle directories (no bundle.json) are only ever noticed;
    # they are never claimed, quarantined or deleted (v6 1.2 / v7 5).
    for _ra_dir in "$INBOX"/bundle-*; do
        [ -d "$_ra_dir" ] && [ ! -L "$_ra_dir" ] || continue
        [ -f "$_ra_dir/bundle.json" ] && [ ! -L "$_ra_dir/bundle.json" ] && continue
        pm_note "$ST" "uncommitted:${_ra_dir##*/}"
    done

    if [ "$_ra_total" -gt 1 ]; then
        # More than one claimed directory is the abnormal invariant: every one
        # of them has been settled above (associated ones first), and this round
        # must not go on to claim anything new.
        pm_note "$ST" "multiple-claimed-settled:$_ra_total"
        printf 'apply-v11: multiple-claimed-settled\n' >&2
        return 1
    fi
    return 0
}

# Phase 2: applied x active x installed consistency. Only runs after every
# attempt-level record is settled, so the normal transient between "active
# replaced" and "applied written" cannot be mistaken for corruption.
pm_reconcile_global() {
    [ -e "$ST/freeze" ] && { printf 'apply-v11: frozen\n' >&2; return 1; }

    _rg_installed=no; pm_installed_exists && _rg_installed=yes
    _rg_applied=no; pm_applied_exists && _rg_applied=yes
    _rg_active=$(pm_read_active)

    if [ "$_rg_applied" = yes ]; then
        if ! pm_state_applied_ok "$ST"; then
            pm_freeze "$ST" applied-corrupt
            return 1
        fi
        _rg_device=$(pm_state_applied_get "$ST" device_id 2>/dev/null || :)
        if [ "$_rg_device" != "$DEVICE" ]; then
            pm_freeze "$ST" applied-device-mismatch
            return 1
        fi
        _rg_aver=$(pm_state_applied_get "$ST" version 2>/dev/null || :)
        case $_rg_aver in ''|*[!0-9]*) pm_freeze "$ST" applied-corrupt; return 1 ;; esac
    fi
    if [ "$_rg_installed" = yes ] && ! pm_state_installed_ok "$ST"; then
        pm_freeze "$ST" installed-corrupt
        return 1
    fi

    if [ -z "$_rg_active" ]; then
        if [ "$_rg_applied" = yes ]; then
            pm_freeze "$ST" active-missing-applied-present
            return 1
        fi
        if [ "$_rg_installed" = yes ]; then
            pm_freeze "$ST" active-missing-installed-present
            return 1
        fi
        return 0
    fi

    if ! pm_state_gen_exists "$ST" "$_rg_active"; then
        pm_freeze "$ST" active-generation-missing
        return 1
    fi
    _rg_asnap=$(pm_state_json_get "$(pm_state_gen_meta "$ST" "$_rg_active")" '.snapshot_id' 2>/dev/null || :)
    if ! pm_state_gen_meta_ok "$ST" "$_rg_active" "$_rg_asnap"; then
        pm_freeze "$ST" active-generation-corrupt
        return 1
    fi

    if [ "$_rg_applied" = yes ]; then
        _rg_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null || :)
        pm_gen_valid "$_rg_gen" || { pm_freeze "$ST" applied-corrupt; return 1; }
        _rg_snapshot=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null || :)
        if ! pm_state_gen_exists "$ST" "$_rg_gen"; then
            pm_freeze "$ST" applied-generation-missing
            return 1
        fi
        if ! pm_state_gen_meta_ok "$ST" "$_rg_gen" "$_rg_snapshot"; then
            pm_freeze "$ST" applied-generation-mismatch
            return 1
        fi
        if [ "$_rg_gen" != "$_rg_active" ]; then
            # Divergence is only resolved by proving the applied generation
            # actually runs; flipping the pointer is never enough.
            _rg_dir=$(pm_state_gen_dir "$ST" "$_rg_gen")
            if pm_run_hook platform_restart "$_rg_dir" >/dev/null 2>&1 &&
               pm_run_hook platform_verify "$_rg_dir" >/dev/null 2>&1; then
                pm_state_set_active "$ST" "$_rg_gen" ||
                    { pm_freeze "$ST" active-write; return 1; }
                _rg_active=$_rg_gen
            else
                pm_freeze "$ST" applied-active-mismatch
                return 1
            fi
        fi
        if [ "$_rg_installed" = no ]; then
            if pm_run_hook platform_verify "$(pm_state_gen_dir "$ST" "$_rg_active")" >/dev/null 2>&1; then
                pm_state_write_installed "$ST" "$_rg_active" ||
                    { pm_freeze "$ST" installed-write; return 1; }
                _rg_installed=yes
            else
                pm_freeze "$ST" installed-missing-verify-failed
                return 1
            fi
        fi
    elif [ "$_rg_installed" = yes ]; then
        pm_freeze "$ST" applied-missing-with-active
        return 1
    fi

    if [ "$_rg_installed" = yes ]; then
        _rg_igen=$(pm_state_installed_gen "$ST" 2>/dev/null || :)
        if ! pm_gen_valid "$_rg_igen" || ! pm_state_gen_exists "$ST" "$_rg_igen"; then
            pm_freeze "$ST" installed-generation-missing
            return 1
        fi
    fi

    pm_receipt_rebuild_log "$ST" 2>/dev/null || :
    return 0
}

pm_reconcile() {
    pm_step reconcile
    pm_reconcile_attempts || return 10
    pm_reconcile_global || return 10
    return 0
}

pm_space_check() { # NEED_BYTES [DIR]
    _psc_need=$1
    _psc_dir=${2:-$ST}
    _psc_avail=$(df -Pk -- "$_psc_dir" 2>/dev/null | awk 'NR==2{print $4}')
    case $_psc_avail in ''|*[!0-9]*) return 1 ;; esac
    [ $((_psc_avail * 1024)) -ge "$_psc_need" ]
}

# --------------------------------------------------------------- claim
# Owner of an attempt according to any immutable record: receipts first, then
# the rebuildable index, then a not-yet-claimed bundle or a claimed directory.
# SELF_DIR (optional) is excluded so a bundle never collides with itself.
pm_attempt_owner() { # ATTEMPT [SELF_DIR]
    _pao_att=$1
    _pao_self=${2:-}
    [ -n "$_pao_att" ] || return 1
    pm_attempt_valid "$_pao_att" || return 1
    if pm_receipt_has "$ST" "$_pao_att"; then
        _pao_s=$(pm_state_json_get "$ST/receipts/$_pao_att.json" '.snapshot_id' 2>/dev/null || :)
        _pao_d=$(pm_state_json_get "$ST/receipts/$_pao_att.json" '.device_id' 2>/dev/null || :)
        if [ -n "$_pao_s" ]; then
            printf '%s\t%s\n' "$_pao_s" "$_pao_d"
            return 0
        fi
    fi
    if [ -f "$ST/attempts.log" ] && [ ! -L "$ST/attempts.log" ]; then
        _pao_row=$(awk -F '	' -v a="$_pao_att" '$1==a{print $3 "\t" $4; exit}' \
            "$ST/attempts.log" 2>/dev/null)
        if [ -n "$_pao_row" ]; then
            printf '%s\n' "$_pao_row"
            return 0
        fi
    fi
    for _pao_dir in "$INBOX/bundle-"*"-$_pao_att" "$INBOX/claimed-$_pao_att"; do
        [ -d "$_pao_dir" ] && [ ! -L "$_pao_dir" ] || continue
        if [ -n "$_pao_self" ] && [ "$_pao_dir" = "$_pao_self" ]; then
            continue
        fi
        _pao_s=$(pm_get "$_pao_dir/bundle.json" '.snapshot_id' 2>/dev/null || :)
        [ -n "$_pao_s" ] || _pao_s=$(pm_get "$_pao_dir/snapshot.json" '.snapshot_id' 2>/dev/null || :)
        _pao_d=$(pm_get "$_pao_dir/bundle.json" '.device_id' 2>/dev/null || :)
        if [ -n "$_pao_s" ]; then
            printf '%s\t%s\n' "$_pao_s" "$_pao_d"
            return 0
        fi
    done
    return 1
}

pm_scan_bundles() {
    for _sb_dir in "$INBOX"/bundle-*; do
        [ -d "$_sb_dir" ] && [ ! -L "$_sb_dir" ] || continue
        [ -f "$_sb_dir/bundle.json" ] && [ ! -L "$_sb_dir/bundle.json" ] || continue
        _sb_attempt=$(pm_get "$_sb_dir/bundle.json" '.attempt_id' || :)
        _sb_sid=$(pm_get "$_sb_dir/bundle.json" '.snapshot_id' || :)
        _sb_dev=$(pm_get "$_sb_dir/bundle.json" '.device_id' || :)
        _sb_ver=$(pm_get "$_sb_dir/snapshot.json" '.version' || :)
        pm_attempt_valid "$_sb_attempt" || continue
        pm_snapshot_valid "$_sb_sid" || continue
        [ "$_sb_dev" = "$DEVICE" ] || continue
        case $_sb_ver in ''|*[!0-9]*) continue ;; esac
        # An attempt is globally unique. If any record already owns it the
        # bundle is refused untouched - never claimed, never rewritten.
        if _sb_owner=$(pm_attempt_owner "$_sb_attempt" "$_sb_dir" 2>/dev/null) &&
           [ -n "$_sb_owner" ]; then
            pm_note "$ST" "attempt-collision-skipped:$_sb_attempt"
            continue
        fi
        printf '%s\t%s\t%s\t%s\n' "$_sb_ver" "$_sb_attempt" "$_sb_dir" "$_sb_sid"
    done
}

pm_claim_next() {
    pm_step claim
    _cn_list=$ST/.bundles.tmp-$$
    pm_scan_bundles > "$_cn_list" 2>/dev/null || :
    if [ ! -s "$_cn_list" ]; then
        rm -f -- "$_cn_list"
        return 1
    fi
    _cn_pick=$(LC_ALL=C sort -t "$(printf '\t')" -k1,1nr -k2,2r "$_cn_list" | sed -n '1p')
    rm -f -- "$_cn_list"
    [ -n "$_cn_pick" ] || return 1
    CLAIM_ATTEMPT=$(printf '%s\n' "$_cn_pick" | cut -f2)
    CLAIM_DIR=$(printf '%s\n' "$_cn_pick" | cut -f3)
    CLAIM_SNAPSHOT=$(printf '%s\n' "$_cn_pick" | cut -f4)
    pm_claim_write "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" "$CLAIM_DIR" || return 2
    if ! mv -- "$CLAIM_DIR" "$INBOX/claimed-$CLAIM_ATTEMPT" 2>/dev/null; then
        rm -f -- "$ST/claim.json"
        return 1
    fi
    CLAIM_DIR=$INBOX/claimed-$CLAIM_ATTEMPT
    # The platform hooks run *inside* this transaction, so a scene file naming
    # this attempt is this transaction and not a foreign one. Exported (hooks
    # run in the same shell, but a hook may start a child) and never set by any
    # other path: a guard tick cannot claim ownership of an open scene.
    V11_TXN_ATTEMPT=$CLAIM_ATTEMPT
    export V11_TXN_ATTEMPT
    return 0
}

pm_verify_work() { # DIR -> 0 ok, 1 bad
    pm_step work
    _vw_dir=$1
    for _vw_name in $PM_BUNDLE_FILES; do
        [ -f "$_vw_dir/$_vw_name" ] && [ ! -L "$_vw_dir/$_vw_name" ] || return 1
    done
    [ -f "$_vw_dir/bundle.json" ] && [ ! -L "$_vw_dir/bundle.json" ] || return 1
    DECLARED_BUNDLE_DIGEST=$(pm_declared_bundle_digest "$_vw_dir" 2>/dev/null || :)
    pm_step verify
    _vw_count=$("$JQ_BIN" -er '.files | length' "$_vw_dir/bundle.json" 2>/dev/null) || return 1
    [ "$_vw_count" = 4 ] || return 1
    _vw_names=$("$JQ_BIN" -cer '[.files[].name] | sort' "$_vw_dir/bundle.json" 2>/dev/null) || return 1
    [ "$_vw_names" = '["devices.json","rules.json","run.json","snapshot.json"]' ] || return 1
    _vw_attempt=$(pm_get "$_vw_dir/bundle.json" '.attempt_id' || :)
    [ "$_vw_attempt" = "$CLAIM_ATTEMPT" ] || return 1
    _vw_i=0
    while [ "$_vw_i" -lt 4 ]; do
        _vw_name=$(pm_get "$_vw_dir/bundle.json" ".files[$_vw_i].name" || :)
        _vw_expected=$(pm_get "$_vw_dir/bundle.json" ".files[$_vw_i].sha256" || :)
        _vw_size=$(pm_get "$_vw_dir/bundle.json" ".files[$_vw_i].size" || :)
        case $_vw_name in snapshot.json|devices.json|rules.json|run.json) ;; *) return 1 ;; esac
        [ -f "$_vw_dir/$_vw_name" ] && [ ! -L "$_vw_dir/$_vw_name" ] || return 1
        _vw_actual=$(pm_digest_sha256_hex "$_vw_dir/$_vw_name") || return 1
        [ "$_vw_actual" = "$_vw_expected" ] || return 1
        [ "$(pm_digest_size "$_vw_dir/$_vw_name")" = "$_vw_size" ] || return 1
        _vw_i=$((_vw_i + 1))
    done
    _vw_dev=$(pm_get "$_vw_dir/bundle.json" '.device_id' || :)
    [ "$_vw_dev" = "$DEVICE" ] || return 1
    _vw_sid=$(pm_get "$_vw_dir/bundle.json" '.snapshot_id' || :)
    _vw_ssid=$(pm_get "$_vw_dir/snapshot.json" '.snapshot_id' || :)
    [ "$_vw_sid" = "$_vw_ssid" ] || return 1
    BUNDLE_DIGEST=$(pm_digest_bundle "$_vw_dir" "$DEVICE" "$ENGINE") || return 1
    _vw_declared=$(pm_get "$_vw_dir/bundle.json" '.bundle_digest' || :)
    [ "$BUNDLE_DIGEST" = "$_vw_declared" ] || return 1
    return 0
}

# --------------------------------------------------------------- generation
# Persist the verified bundle's rules next to the generation config so the
# committed generation always carries the pool plan it was built from: private,
# root-owned, 0400. A generation without them is unusable.
pm_gen_store_rules() { # WORK GEN
    _gsr_work=$1
    _gsr_gen=$2
    _gsr_dir=$(pm_state_gen_dir "$ST" "$_gsr_gen")
    _gsr_dst=$_gsr_dir/rules.json
    [ -d "$_gsr_dir" ] && [ ! -L "$_gsr_dir" ] || return 1
    if [ -f "$_gsr_dst" ] && [ ! -L "$_gsr_dst" ]; then
        return 0
    fi
    [ -f "$_gsr_work/rules.json" ] && [ ! -L "$_gsr_work/rules.json" ] || return 1
    _gsr_tmp=$ST/.gen-rules.tmp-$$
    cat -- "$_gsr_work/rules.json" > "$_gsr_tmp" 2>/dev/null || { rm -f -- "$_gsr_tmp"; return 1; }
    chmod 400 -- "$_gsr_tmp" 2>/dev/null || { rm -f -- "$_gsr_tmp"; return 1; }
    mv -f -- "$_gsr_tmp" "$_gsr_dst" 2>/dev/null || { rm -f -- "$_gsr_tmp"; return 1; }
    if ! pm_state_sync_path "$_gsr_dst" || ! pm_state_sync_path "$_gsr_dir"; then
        return 1
    fi
    return 0
}

pm_make_generation() { # WORK RAW32_FILE GEN
    _mg_work=$1
    _mg_gen=$3
    # Re-applying an identical bundle reuses the existing generation: gen is a
    # pure function of the same inputs, so the directory must be identical.
    if [ -d "$(pm_state_gen_dir "$ST" "$_mg_gen")" ]; then
        if pm_state_gen_exists "$ST" "$_mg_gen"; then
            _mg_b=$(pm_state_json_get "$(pm_state_gen_meta "$ST" "$_mg_gen")" '.bundle_digest' 2>/dev/null || :)
            _mg_l=$(pm_state_json_get "$(pm_state_gen_meta "$ST" "$_mg_gen")" '.local_inputs_digest' 2>/dev/null || :)
            if [ "$_mg_b" = "$BUNDLE_DIGEST" ] && [ "$_mg_l" = "$LOCAL_DIGEST" ]; then
                pm_gen_store_rules "$_mg_work" "$_mg_gen" || return 1
                return 0
            fi
        fi
        return 1
    fi
    _mg_cfg=$ST/.gen-config.tmp-$$
    _mg_meta=$ST/.gen-meta.tmp-$$
    pm_run_hook platform_materialize "$_mg_work" "$BASE_SNAP" "$PARAMS_SNAP" "$_mg_cfg" >/dev/null 2>&1 ||
        { rm -f -- "$_mg_cfg"; return 1; }
    [ -f "$_mg_cfg" ] && [ ! -L "$_mg_cfg" ] || { rm -f -- "$_mg_cfg"; return 1; }
    _mg_sha=$(pm_digest_sha256_hex "$_mg_cfg") || { rm -f -- "$_mg_cfg"; return 1; }
    "$JQ_BIN" -cn \
        --arg gen "$_mg_gen" --arg attempt "$CLAIM_ATTEMPT" --arg device "$DEVICE" \
        --arg snapshot "$CLAIM_SNAPSHOT" --arg bundle "$BUNDLE_DIGEST" \
        --arg local "$LOCAL_DIGEST" --arg config "$_mg_sha" \
        --arg engine "$ENGINE" --arg platform "$PLATFORM" --arg at "$(pm_now)" '
        {schema:1, gen:$gen, attempt:$attempt, device_id:$device,
         snapshot_id:$snapshot, bundle_digest:$bundle, local_inputs_digest:$local,
         config_sha256:$config, engine_version:$engine, platform:$platform, at:$at}
    ' > "$_mg_meta" 2>/dev/null || { rm -f -- "$_mg_cfg" "$_mg_meta"; return 1; }
    pm_state_gen_create "$ST" "$_mg_gen" "$_mg_cfg" "$_mg_meta" ||
        { rm -f -- "$_mg_cfg" "$_mg_meta"; return 1; }
    rm -f -- "$_mg_cfg" "$_mg_meta"
    if ! pm_gen_store_rules "$_mg_work" "$_mg_gen"; then
        rm -rf -- "$(pm_state_gen_dir "$ST" "$_mg_gen")" 2>/dev/null || :
        return 1
    fi
    return 0
}

# --------------------------------------------------------------- transaction
# A failed or invalid comparison is a pre-switch failure: receipt + barrier
# first, then quarantine/cleanup and exit. Nothing has been switched yet.
pm_measure_failed() {
    CLAIM_STAGE=measure
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed measure-failed ""
    pm_barrier_or_die "$CLAIM_ATTEMPT" failed measure-failed
    pm_quarantine "$ST" "$CLAIM_ATTEMPT" measure-failed "$CLAIM_DIR" || :
    pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
    die measure-failed 1
}

pm_receipt_or_die() { # ATTEMPT SNAPSHOT RESULT ERROR GEN DECLARED
    pm_receipt_at "$1" "$2" "$3" "$4" "$5" "${BUNDLE_DIGEST:-}" \
        "${LOCAL_DIGEST:-}" "${CLAIM_STAGE:-}" "${6:-}" || exit 78
    return 0
}

# Settle an attempt whose restart was REFUSED before it touched the running
# generation (platform_restart exit 3: the data-plane gate or `ensure` refused,
# so no process was signalled and nothing was started). The previous generation
# is still running exactly as it was, so there is nothing to roll back *to*:
# restarting it would only meet the same refusing gate and turn a clean refusal
# into rollback-unconfirmed + freeze. The attempt therefore ends as
# failed/restart-refused ("not switched"):
#   * receipt and barrier first (the terminal record is durable before
#     any pointer or generation change);
#   * `active` goes back to the old generation, or is cleared on a first
#     install - either way it must never keep naming a generation this attempt
#     never started;
#   * the new generation, the claimed bundle and the scene are dropped;
#   * no restart of the old generation, no freeze.
# The same path is used by the live switch and by crash recovery (a scene left
# between `active` and restart is settled here once the hook answers 3 again).
pm_settle_restart_refused() { # ATTEMPT GEN_OLD GEN_NEW SNAPSHOT BUNDLE LOCAL SRC_DIR
    _srr_att=$1
    _srr_old=$2
    _srr_new=$3
    _srr_snap=$4
    _srr_bundle=${5:-}
    _srr_local=${6:-}
    _srr_src=${7:-}
    pm_note "$ST" "apply-fail:restart-refused:${_srr_att:-}"
    CLAIM_STAGE=restart
    pm_receipt_at "$_srr_att" "$_srr_snap" failed restart-refused "$_srr_new" \
        "$_srr_bundle" "$_srr_local" restart || exit 78
    # Test-only crash point: the window between the durable receipt and its
    # barrier. Recovery must complete the barrier (pm_finish_from_receipt).
    pm_step restart-refused-barrier
    pm_barrier_or_die "$_srr_att" failed restart-refused
    if pm_gen_valid "$_srr_old"; then
        if [ "$(pm_read_active)" != "$_srr_old" ]; then
            pm_state_set_active "$ST" "$_srr_old" || exit 78
        fi
    else
        pm_state_clear_active "$ST" || exit 78
    fi
    pm_gen_remove_if_inactive "$_srr_new" || :
    pm_quarantine "$ST" "$_srr_att" restart-refused "$_srr_src" || :
    pm_clear_txn "$ST" "$_srr_att" || :
    printf 'apply-v11: failed:restart-refused\n' >&2
    return 1
}

pm_fail_transaction() { # REASON
    # The receipt keeps its fixed vocabulary (recovery branches read it), but
    # the step that actually failed must survive for the operator.
    pm_note "$ST" "apply-fail:$1:${CLAIM_ATTEMPT:-}"
    if [ "$GEN_OLD" = "$GEN_NEW" ]; then
        # Re-applying the generation that is already active: there is no other
        # generation to return to, and stopping would kill the committed one.
        CLAIM_STAGE=${CLAIM_STAGE:-verify}
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed unknown "$GEN_NEW"
        pm_barrier_or_die "$CLAIM_ATTEMPT" failed unknown
        pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
        printf 'apply-v11: failed:unknown\n' >&2
        return 1
    fi
    if pm_gen_valid "$GEN_OLD"; then
        pm_state_set_active "$ST" "$GEN_OLD" || exit 78
        if pm_run_hook platform_restart "$(pm_state_gen_dir "$ST" "$GEN_OLD")" >/dev/null 2>&1 &&
           pm_run_hook platform_verify "$(pm_state_gen_dir "$ST" "$GEN_OLD")" >/dev/null 2>&1; then
            CLAIM_STAGE=rollback
            pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed rolled-back "$GEN_NEW"
            pm_barrier_or_die "$CLAIM_ATTEMPT" failed rolled-back
            pm_gen_remove_if_inactive "$GEN_NEW" || :
            pm_quarantine "$ST" "$CLAIM_ATTEMPT" rolled-back "$CLAIM_DIR" || :
            pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
            printf 'apply-v11: failed:rolled-back\n' >&2
            return 1
        fi
        CLAIM_STAGE=rollback
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed rollback-unconfirmed "$GEN_NEW"
        pm_barrier_or_die "$CLAIM_ATTEMPT" failed rollback-unconfirmed
        pm_freeze "$ST" rollback-unconfirmed
        printf 'apply-v11: failed:rollback-unconfirmed\n' >&2
        return 1
    fi
    if pm_run_hook platform_stop "$(pm_state_gen_dir "$ST" "$GEN_NEW")" >/dev/null 2>&1; then
        # Receipt and barrier first; only then clear the pointer and the
        # generation.
        CLAIM_STAGE=stop
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed pre-commit "$GEN_NEW"
        pm_barrier_or_die "$CLAIM_ATTEMPT" failed pre-commit
        pm_state_clear_active "$ST" || exit 78
        pm_gen_remove_if_inactive "$GEN_NEW" || :
        pm_quarantine "$ST" "$CLAIM_ATTEMPT" pre-commit "$CLAIM_DIR" || :
        pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
        printf 'apply-v11: failed:pre-commit\n' >&2
        return 1
    fi
    CLAIM_STAGE=stop
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed unknown "$GEN_NEW"
    pm_barrier_or_die "$CLAIM_ATTEMPT" failed unknown
    pm_freeze "$ST" stop-unconfirmed
    printf 'apply-v11: failed:unknown\n' >&2
    return 1
}

# --------------------------------------------------------------- guard repair
# Durable operator line for a guard repair. Never a receipt: a repair is not an
# attempt and must not settle one. Appends one deduplicated timestamped line to
# state/guard-repair.log (create-once directory object, never read by apply).
pm_repair_log() { # MESSAGE
    printf '%s guard-repair: %s\n' "$(pm_now)" "$1" >> "$ST/guard-repair.log" 2>/dev/null || :
    return 0
}

# In-lock self-heal for the active generation (see the header). Called only
# from --guard-repair, i.e. with the transaction lock held, so it can never
# interleave with a transaction. It reads active/applied and proves the running
# generation; a failed proof is the *only* thing that leads to a restart, and
# the restart is the platform one, which re-checks pid/starttime/argv before it
# signals anything. Nothing here writes claim/pending/receipt or the pointers.
pm_guard_repair() {
    _gr_gen=$(pm_state_active "$ST")
    if [ -z "$_gr_gen" ]; then
        printf 'apply-v11: guard-repair:no-active\n'
        return 0
    fi
    if ! pm_gen_valid "$_gr_gen"; then
        pm_note "$ST" guard-repair:active-invalid
        printf 'apply-v11: guard-repair:active-invalid\n' >&2
        return 1
    fi
    # An unreadable/invalid commit record may or may not name this attempt:
    # restarting on top of it could bury the only evidence. Freeze-class scene,
    # so leave it to reconcile and an operator.
    case $(pm_applied_state) in
        invalid)
            pm_note "$ST" guard-repair:applied-undecidable
            printf 'apply-v11: guard-repair:applied-undecidable\n' >&2
            return 1 ;;
    esac
    # A transaction in flight (or the scene of a crashed one) is settled by
    # reconcile, never by the guard: repairing here could restart a process the
    # open transaction is about to replace.
    for _gr_obj in pending.json claim.json; do
        if [ -e "$ST/$_gr_obj" ] || [ -L "$ST/$_gr_obj" ]; then
            pm_repair_log "skipped: $_gr_obj present"
            printf 'apply-v11: guard-repair:skipped:%s\n' "$_gr_obj"
            return 0
        fi
    done
    if ! pm_state_gen_exists "$ST" "$_gr_gen"; then
        pm_note "$ST" guard-repair:generation-missing
        printf 'apply-v11: guard-repair:generation-missing\n' >&2
        return 1
    fi
    # Repair consistency: the restart is allowed only on the scene the commit
    # record describes. applied.json must exist and read as committed (an absent
    # record is not "nothing committed" here: active already names a generation,
    # so the two disagree and an operator has to look), it must name the active
    # generation, and that generation's meta must still hash its config bytes.
    # Every mismatch is an attention note and no restart.
    _gr_applied_gen=
    _gr_applied_snap=
    case $(pm_applied_state) in
        ok) ;;
        *)
            pm_note "$ST" guard-repair:applied-missing
            pm_repair_log 'skipped: applied.json missing or unreadable'
            printf 'apply-v11: guard-repair:applied-missing\n' >&2
            return 1 ;;
    esac
    _gr_applied_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null) || _gr_applied_gen=
    _gr_applied_snap=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null) || _gr_applied_snap=
    if [ "$_gr_applied_gen" != "$_gr_gen" ]; then
        pm_note "$ST" guard-repair:applied-mismatch
        pm_repair_log "skipped: applied names ${_gr_applied_gen:-nothing}, active is $_gr_gen"
        printf 'apply-v11: guard-repair:applied-mismatch\n' >&2
        return 1
    fi
    if ! pm_state_gen_meta_ok "$ST" "$_gr_gen" "$_gr_applied_snap"; then
        pm_note "$ST" guard-repair:generation-unverified
        pm_repair_log "skipped: generation $_gr_gen does not match its recorded meta"
        printf 'apply-v11: guard-repair:generation-unverified\n' >&2
        return 1
    fi
    command -v platform_verify >/dev/null 2>&1 || {
        printf 'apply-v11: guard-repair:no-hooks\n'
        return 0
    }
    _gr_dir=$(pm_state_gen_dir "$ST" "$_gr_gen")
    if pm_run_hook platform_verify "$_gr_dir" >/dev/null 2>&1; then
        printf 'apply-v11: guard-repair:ok\n'
        return 0
    fi
    pm_repair_log "verify failed for $_gr_gen; restarting"
    if ! pm_run_hook platform_restart "$_gr_dir" >/dev/null 2>&1; then
        pm_note "$ST" guard-repair:restart-failed
        pm_repair_log "restart failed for $_gr_gen"
        printf 'apply-v11: guard-repair:restart-failed\n' >&2
        return 1
    fi
    if ! pm_run_hook platform_verify "$_gr_dir" >/dev/null 2>&1; then
        pm_note "$ST" guard-repair:verify-failed
        pm_repair_log "verify failed after restart for $_gr_gen"
        printf 'apply-v11: guard-repair:verify-failed\n' >&2
        return 1
    fi
    pm_repair_log "repaired $_gr_gen"
    printf 'apply-v11: guard-repair:repaired\n'
    return 0
}

pm_main() {
    pm_step lock
    # Freeze is the very first read after the lock: a frozen device is
    # read-only. No pending/claimed reconciliation and no write happens first.
    if [ -e "$ST/freeze" ] || [ -L "$ST/freeze" ]; then
        printf 'apply-v11: frozen\n' >&2
        printf 'apply-v11: frozen\n'
        exit 10
    fi

    # Not frozen: now it is safe to write. Initialise the state tree, tighten
    # the inbox, and materialise the default params file that were deliberately
    # deferred until after the freeze check. The two guard modes are read-only
    # on this path: they never create the state tree.
    if [ "$MODE" != guard ] && [ "$MODE" != guard-repair ]; then
        pm_state_init "$ST" || die state-directory
        pm_path_safe "$INBOX" || die insecure-inbox
        pm_path_secure "$INBOX" 700 || die insecure-inbox
        if [ "$PARAMS_DEFAULT" = yes ]; then
            : > "$PARAMS" 2>/dev/null || die state-directory
        fi
    fi

if [ "$MODE" = guard ]; then
    _g_active=$(pm_state_active "$ST")
    [ -n "$_g_active" ] || { printf 'apply-v11: guard:no-active\n'; exit 0; }
    _g_dir=$(pm_state_gen_dir "$ST" "$_g_active")
    # Optional in-lock repair (platform_guard). It is offered only here, on the
    # guard tick with the transaction lock held, so a lock-free observer can
    # never repair anything. A platform without the hook skips it, and its
    # verdict never changes the guard result: a failed repair is an attention
    # note the hook leaves behind, not a guard failure.
    if command -v platform_guard >/dev/null 2>&1; then
        pm_run_hook platform_guard "$_g_dir" >/dev/null 2>&1 || :
    fi
    # The guard observes process ownership only. Network quality is measured
    # for a candidate before a switch and never gates a running generation.
    pm_run_hook platform_verify "$_g_dir" >/dev/null 2>&1 || exit 1
    printf 'apply-v11: guard:ok\n'
    exit 0
fi

if [ "$MODE" = guard-repair ]; then
    pm_guard_repair || exit 1
    exit 0
fi

pm_reconcile || exit 10

if [ "$MODE" = reconcile ]; then
    printf 'apply-v11: reconcile:ok\n'
    exit 0
fi

# Free space check before touching the inbox: 3x bundle + 64 MiB.
pm_space_check 67108864 || die insufficient-space 78

# Private snapshots of base and params: digest and generation both read these
# copies, so a concurrent edit of the originals cannot split the two.
INPUTS=$ST/.inputs-$$
rm -rf -- "$INPUTS" 2>/dev/null || :
mkdir -- "$INPUTS" 2>/dev/null || die state-write 78
chmod 700 -- "$INPUTS" 2>/dev/null || die state-write 78
cp -f -- "$BASE" "$INPUTS/base.json" 2>/dev/null || die state-write 78
cp -f -- "$PARAMS" "$INPUTS/params" 2>/dev/null || die state-write 78
chmod 600 -- "$INPUTS/base.json" "$INPUTS/params" 2>/dev/null || die state-write 78
BASE_SNAP=$INPUTS/base.json
PARAMS_SNAP=$INPUTS/params
[ "$(pm_digest_size "$BASE_SNAP" 2>/dev/null)" = "$(pm_digest_size "$BASE" 2>/dev/null)" ] ||
    die invalid-base
[ "$(pm_digest_size "$PARAMS_SNAP" 2>/dev/null)" = "$(pm_digest_size "$PARAMS" 2>/dev/null)" ] ||
    die invalid-params
if ! pm_digest_params_check "$PARAMS_SNAP" >/dev/null 2>&1; then
    die invalid-params
fi

pm_claim_next
_claim_rc=$?
if [ "$_claim_rc" -eq 1 ]; then
    printf 'apply-v11: idle\n'
    exit 0
elif [ "$_claim_rc" -ne 0 ]; then
    die claim-failed 1
fi

# Identity evidence for a failed/invalid-bundle receipt: read from the claimed
# bundle before it is copied, so a copy failure is still bound to this attempt.
DECLARED_BUNDLE_DIGEST=$(pm_declared_bundle_digest "$CLAIM_DIR" 2>/dev/null || :)
WORK=$ST/work-$CLAIM_ATTEMPT
rm -rf -- "$WORK" 2>/dev/null || :
cp -a -- "$CLAIM_DIR" "$WORK" 2>/dev/null || {
    CLAIM_STAGE=work
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed invalid-bundle "" "${DECLARED_BUNDLE_DIGEST:-}"
    pm_quarantine "$ST" "$CLAIM_ATTEMPT" invalid-bundle "$CLAIM_DIR" || :
    pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
    die invalid-bundle 1
}

[ -d "$WORK" ] && chmod 700 -- "$WORK" 2>/dev/null || :
if ! pm_verify_work "$WORK"; then
    CLAIM_STAGE=verify
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed invalid-bundle "" "${DECLARED_BUNDLE_DIGEST:-}"
    pm_barrier_or_die "$CLAIM_ATTEMPT" failed invalid-bundle
    pm_quarantine "$ST" "$CLAIM_ATTEMPT" invalid-bundle "$CLAIM_DIR" || :
    pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
    die invalid-bundle 1
fi

# Derived size, then a second space check against the real bundle.
_bundle_bytes=$(du -sk -- "$WORK" 2>/dev/null | awk '{print $1 * 1024}')
case $_bundle_bytes in ''|*[!0-9]*) _bundle_bytes=0 ;; esac
pm_space_check $((_bundle_bytes * 3 + 67108864)) || die insufficient-space 78

if private_ac=$(pm_receipt_index_lookup "$ST" "$CLAIM_ATTEMPT" 2>/dev/null) && [ -n "$private_ac" ]; then
    private_s=${private_ac%%	*}
    private_d=${private_ac#*	}
    if [ "$private_s" != "$CLAIM_SNAPSHOT" ] || [ "$private_d" != "$DEVICE" ]; then
        CLAIM_STAGE=verify
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed attempt-collision ""
        pm_quarantine "$ST" "$CLAIM_ATTEMPT" attempt-collision "$CLAIM_DIR" || :
        pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
        die attempt-collision 1
    fi
elif pm_receipt_has "$ST" "$CLAIM_ATTEMPT"; then
    private_s=$(pm_state_json_get "$ST/receipts/$CLAIM_ATTEMPT.json" '.snapshot_id' 2>/dev/null || :)
    private_d=$(pm_state_json_get "$ST/receipts/$CLAIM_ATTEMPT.json" '.device_id' 2>/dev/null || :)
    if [ "$private_s" != "$CLAIM_SNAPSHOT" ] || [ "$private_d" != "$DEVICE" ]; then
        CLAIM_STAGE=verify
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed attempt-collision ""
        pm_quarantine "$ST" "$CLAIM_ATTEMPT" attempt-collision "$CLAIM_DIR" || :
        pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
        die attempt-collision 1
    fi
fi

# A barrier blocks redelivery of the same attempt only; new attempts proceed.
if pm_receipt_barrier_exists "$ST" "$CLAIM_ATTEMPT"; then
    pm_quarantine "$ST" "$CLAIM_ATTEMPT" barrier "$CLAIM_DIR" || :
    pm_note "$ST" "barrier-blocked:$CLAIM_ATTEMPT"
    pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
    printf 'apply-v11: barrier\n'
    exit 0
fi

pm_step dedupe
RAW32=$ST/.bundle-raw32-$$
pm_digest_bundle_raw32 "$WORK" "$DEVICE" "$ENGINE" > "$RAW32" || die digest-failed 1
[ "$(pm_digest_size "$RAW32" 2>/dev/null)" = 32 ] || die digest-failed 1
LOCAL_DIGEST=$(pm_digest_local_inputs "$RAW32" "$BASE_SNAP" "$PARAMS_SNAP" "$ENGINE") ||
    die digest-failed 1
GEN_NEW=$(pm_digest_generation "$RAW32" "$BASE_SNAP" "$PARAMS_SNAP" "$ENGINE") ||
    die digest-failed 1
pm_gen_valid "$GEN_NEW" || die digest-failed 1
VERSION=$(pm_get "$WORK/snapshot.json" '.version' || :)
case $VERSION in ''|*[!0-9]*) die invalid-snapshot 1 ;; esac

# Persist the full transaction identity on the claim record now that all six
# fields are known. A later recovery can only prove a
# receipt describes this claim when the record carries them; failing to write
# it keeps the scene.
pm_claim_attach "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" "$CLAIM_DIR" "$GEN_NEW" \
    "$BUNDLE_DIGEST" "$LOCAL_DIGEST" || die state-write 78


if pm_applied_exists; then
    if ! pm_state_applied_ok "$ST"; then
        pm_freeze "$ST" applied-undecidable
        printf 'apply-v11: applied-undecidable\n' >&2
        exit 10
    fi
    _dd_snapshot=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null || :)
    _dd_version=$(pm_state_applied_get "$ST" version 2>/dev/null || :)
    _dd_bundle=$(pm_state_applied_get "$ST" bundle_digest 2>/dev/null || :)
    _dd_local=$(pm_state_applied_get "$ST" local_inputs_digest 2>/dev/null || :)
    _dd_result=$(pm_state_applied_get "$ST" result 2>/dev/null || :)
    _dd_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null || :)
    if [ "$_dd_snapshot" = "$CLAIM_SNAPSHOT" ]; then
        if [ "$_dd_bundle" != "$BUNDLE_DIGEST" ] || [ "$_dd_local" != "$LOCAL_DIGEST" ]; then
            CLAIM_STAGE=dedupe
            pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed conflict ""
            pm_barrier_or_die "$CLAIM_ATTEMPT" failed conflict
            pm_quarantine "$ST" "$CLAIM_ATTEMPT" conflict "$CLAIM_DIR" || :
            pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
            die conflict 1
        fi
        if [ "$_dd_result" = applied ] || [ "$_dd_result" = applied-degraded ]; then
            if pm_state_gen_exists "$ST" "$_dd_gen" &&
               pm_state_gen_meta_ok "$ST" "$_dd_gen" "$_dd_snapshot" &&
               pm_run_hook platform_verify "$(pm_state_gen_dir "$ST" "$_dd_gen")" >/dev/null 2>&1; then
                CLAIM_STAGE=dedupe
                pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" skipped "" "$_dd_gen"
                pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
                printf 'apply-v11: skipped\n'
                exit 0
            fi
            # Proof failed: fall through and re-apply.
        fi
    else
        case $_dd_version in ''|*[!0-9]*) _dd_version=0 ;; esac
        if [ "$VERSION" -lt "$_dd_version" ] || [ "$VERSION" -eq "$_dd_version" ]; then
            if [ "$VERSION" -lt "$_dd_version" ]; then
                _dd_reason=version-regression
            else
                _dd_reason=conflict
            fi
            CLAIM_STAGE=dedupe
            pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed "$_dd_reason" ""
            pm_barrier_or_die "$CLAIM_ATTEMPT" failed "$_dd_reason"
            pm_quarantine "$ST" "$CLAIM_ATTEMPT" "$_dd_reason" "$CLAIM_DIR" || :
            pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
            die "$_dd_reason" 1
        fi
    fi
fi

# ------------------------------------------------- device-local measurement
# Pool selection is what *this* device just measured on this network; the
# controller's run.json is a delivery summary, not a ranking. The comparison
# runs on the verified WORK copy after dedupe (so a skipped identical bundle
# never compares again) and before the generation, because its output is the
# materialise input. Candidate paths and the active generation's current paths
# are measured together in one round and compared pool by pool; only a strictly
# higher candidate score is applied, a tie keeps the running generation. A
# failed or invalid comparison is a pre-switch failure: failed/measure-failed,
# a barrier so the attempt is not redelivered, and no pointer, service or
# generation change.
MEASUREMENTS=
if command -v platform_measure >/dev/null 2>&1; then
    pm_step measure
    MEASUREMENTS=$ST/measurements-$CLAIM_ATTEMPT.json
    rm -f -- "$MEASUREMENTS" 2>/dev/null || :
    _cmp_engine=${V11_PKG_ROOT:-}/core/compare.jq
    [ -f "$_cmp_engine" ] && [ ! -L "$_cmp_engine" ] || _cmp_engine=$core/compare.jq
    [ -f "$_cmp_engine" ] && [ ! -L "$_cmp_engine" ] || pm_measure_failed
    _cmp_dir=$INPUTS/compare
    rm -rf -- "$_cmp_dir" 2>/dev/null || :
    mkdir -- "$_cmp_dir" 2>/dev/null || pm_measure_failed
    chmod 700 -- "$_cmp_dir" 2>/dev/null || pm_measure_failed
    # The untouched published snapshot stays beside the private union plan:
    # the sampler validates publication and reproduces this exact plan before
    # it spends any further outbound request.
    cp -- "$WORK/snapshot.json" "$_cmp_dir/published.json" || pm_measure_failed
    cp -- "$WORK/devices.json" "$WORK/rules.json" "$WORK/run.json" "$_cmp_dir/" ||
        pm_measure_failed
    # Baseline: the active generation must still be the committed one. An
    # active pointer is only usable when applied.json names it and its meta
    # still hashes the config bytes; a first install has neither.
    _cmp_active=$(pm_read_active)
    if [ -n "$_cmp_active" ]; then
        pm_gen_valid "$_cmp_active" || pm_measure_failed
        [ "$(pm_applied_state)" = ok ] || pm_measure_failed
        _cmp_applied_snapshot=$(pm_state_applied_get "$ST" snapshot_id 2>/dev/null) || pm_measure_failed
        _cmp_applied_gen=$(pm_state_applied_get "$ST" gen 2>/dev/null) || pm_measure_failed
        [ "$_cmp_applied_gen" = "$_cmp_active" ] || pm_measure_failed
        pm_state_gen_meta_ok "$ST" "$_cmp_active" "$_cmp_applied_snapshot" ||
            pm_measure_failed
        cat -- "$(pm_state_gen_config "$ST" "$_cmp_active")" > "$_cmp_dir/active.json" ||
            pm_measure_failed
    else
        [ "$(pm_applied_state)" = none ] || pm_measure_failed
        printf 'null\n' > "$_cmp_dir/active.json" || pm_measure_failed
    fi
    "$JQ_BIN" -e --arg id "$DEVICE" \
        '[.devices[] | select(.id == $id)] | select(length == 1) | .[0]' \
        "$WORK/devices.json" > "$_cmp_dir/device.json" || pm_measure_failed
    "$JQ_BIN" -n --arg phase prepare --slurpfile snapshot "$WORK/snapshot.json" \
        --slurpfile active "$_cmp_dir/active.json" --slurpfile rules "$WORK/rules.json" \
        --slurpfile device "$_cmp_dir/device.json" -f "$_cmp_engine" \
        > "$_cmp_dir/plan.json" || pm_measure_failed
    "$JQ_BIN" -e '.snapshot | select(type == "object")' "$_cmp_dir/plan.json" \
        > "$_cmp_dir/snapshot.json" || pm_measure_failed
    pm_run_hook platform_measure "$_cmp_dir" "$MEASUREMENTS" >/dev/null 2>&1 ||
        pm_measure_failed
    [ -f "$MEASUREMENTS" ] && [ ! -L "$MEASUREMENTS" ] || pm_measure_failed
    "$JQ_BIN" -e 'type == "array"' "$MEASUREMENTS" >/dev/null 2>&1 || pm_measure_failed
    "$JQ_BIN" -n --arg phase decide --slurpfile plan "$_cmp_dir/plan.json" \
        --slurpfile measurements "$MEASUREMENTS" -f "$_cmp_engine" \
        > "$_cmp_dir/decision.json" || pm_measure_failed
    "$JQ_BIN" -e '(.measurements|type)=="array" and
        ((.comparison|type)=="object") and
        ((.comparison|keys)==["candidate","current","decision"]) and
        (.comparison.candidate|type)=="number" and
        .comparison.candidate >= 0 and .comparison.candidate <= 100 and
        (.comparison.current|type)=="number" and
        .comparison.current >= 0 and .comparison.current <= 100 and
        .comparison.decision == (if .comparison.candidate > .comparison.current
                                 then "apply" else "keep" end)' \
        "$_cmp_dir/decision.json" >/dev/null 2>&1 || pm_measure_failed
    "$JQ_BIN" -c '.comparison' "$_cmp_dir/decision.json" > "$WORK/comparison.json" ||
        pm_measure_failed
    pm_state_sync_path "$WORK/comparison.json" && pm_state_sync_path "$WORK" ||
        die state-write 78
    "$JQ_BIN" '.measurements' "$_cmp_dir/decision.json" > "$MEASUREMENTS" ||
        die state-write 78
    _cmp_decision=$("$JQ_BIN" -r '.comparison.decision' "$_cmp_dir/decision.json") ||
        pm_measure_failed
    if [ "$_cmp_decision" = keep ]; then
        # A tie or a weaker candidate keeps the active generation untouched.
        # The receipt records the bounded scores, a valid active generation and
        # stage score-not-higher; error stays null (the outcome is skipped, not
        # a failure) or the controller refuses it.
        [ "$(pm_read_active)" = "$_cmp_active" ] || pm_measure_failed
        pm_gen_valid "$_cmp_active" || pm_measure_failed
        # The kept attempt never created a new generation: bind its claim
        # record to the active generation as well, so the receipt identity is
        # provable (all six fields) if a crash lands before cleanup.
        pm_claim_attach "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" "$CLAIM_DIR" \
            "$_cmp_active" "$BUNDLE_DIGEST" "$LOCAL_DIGEST" || die state-write 78
        CLAIM_STAGE=score-not-higher
        pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" skipped "" "$_cmp_active"
        pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
        printf 'apply-v11: skipped:score-not-higher\n'
        exit 0
    fi
    [ "$_cmp_decision" = apply ] || pm_measure_failed
    [ "$(pm_read_active)" = "$_cmp_active" ] || pm_measure_failed
    export V11_MEASUREMENTS=$MEASUREMENTS
else
    # No measurement hook: a platform that never measured this snapshot must
    # not inherit a ranking from the environment.
    unset V11_MEASUREMENTS 2>/dev/null || :
    pm_measure_failed
fi

CLAIM_STAGE=generation
pm_step generation
GEN_OLD=$(pm_read_active)
pm_make_generation "$WORK" "$RAW32" "$GEN_NEW" || {
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed unknown ""
    die generation-failed 1
}
rm -f -- "$RAW32" 2>/dev/null || :

CLAIM_STAGE=prepared
pm_pending_write prepared "$GEN_OLD" "$GEN_NEW" "$CLAIM_SNAPSHOT" "$VERSION" \
    "$BUNDLE_DIGEST" "$LOCAL_DIGEST" "$CLAIM_ATTEMPT" || {
    pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" failed unknown ""
    die pending-write 78
}

CLAIM_STAGE=activate
pm_step activate
pm_state_set_active "$ST" "$GEN_NEW" || exit 78

CLAIM_STAGE=switched
pm_step restart
# Exit code 3 means the hook refused before it touched the running generation
# (no process signalled, nothing started). Restarting the previous generation
# would meet the same refusing gate and freeze the device, so the attempt is
# settled as "not switched" instead. Every other non-zero means the old
# process was already signalled: that keeps the existing rollback path.
_restart_rc=0
pm_run_hook platform_restart "$(pm_state_gen_dir "$ST" "$GEN_NEW")" >/dev/null 2>&1 ||
    _restart_rc=$?
case $_restart_rc in
    0) ;;
    3)
        pm_settle_restart_refused "$CLAIM_ATTEMPT" "$GEN_OLD" "$GEN_NEW" \
            "$CLAIM_SNAPSHOT" "$BUNDLE_DIGEST" "$LOCAL_DIGEST" "$CLAIM_DIR"
        exit 1
        ;;
    *)
        pm_fail_transaction restart-failed
        exit 1
        ;;
esac

pm_step verify-run
pm_run_hook platform_verify "$(pm_state_gen_dir "$ST" "$GEN_NEW")" >/dev/null 2>&1 || {
    pm_fail_transaction verify-failed
    exit 1
}
_result=applied

CLAIM_STAGE=verified
pm_pending_write verified "$GEN_OLD" "$GEN_NEW" "$CLAIM_SNAPSHOT" "$VERSION" \
    "$BUNDLE_DIGEST" "$LOCAL_DIGEST" "$CLAIM_ATTEMPT" || die pending-write 78
pm_step commit
pm_write_applied "$GEN_NEW" "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" "$VERSION" \
    "$BUNDLE_DIGEST" "$LOCAL_DIGEST" "$_result" || die state-write 78

pm_step receipt
pm_receipt_or_die "$CLAIM_ATTEMPT" "$CLAIM_SNAPSHOT" "$_result" "" "$GEN_NEW"
pm_step log
pm_step installed
if ! pm_installed_exists; then
    # The installed record is part of the terminal state: a failed write keeps
    # the scene instead of reporting success.
    pm_state_write_installed "$ST" "$GEN_NEW" || die installed-write 78
fi

pm_clear_txn "$ST" "$CLAIM_ATTEMPT" || :
printf 'apply-v11: %s\n' "$_result"
exit 0
}

# --------------------------------------------------------------- main
if [ "${PM_LIB_ONLY:-0}" = 1 ]; then
    # Test hook: load the functions without running a transaction.
    return 0 2>/dev/null || exit 0
fi

[ -n "$ST" ] || usage
# The state root is resolved the same way: the caller's path is inspected
# component by component (no symlink, no ``..``) and the resolved directory must
# be the same object, so a chmod below can only ever hit the directory the
# caller named.
ST=$(absdir "$ST")
case $ST in *..*) die insecure-state ;; esac
if [ -e "$ST" ] || [ -L "$ST" ]; then
    [ -L "$ST" ] && die insecure-state
    ST=$(pm_path_resolve "$ST") || die insecure-state
fi
if [ "$MODE" != guard ] && [ "$MODE" != guard-repair ]; then
    [ -n "$INBOX" ] && [ -n "$DEVICE" ] && [ -n "$ENGINE" ] && [ -n "$BASE" ] || usage
    # Raw path first: a symlink anywhere on the caller-provided inbox path is
    # refused *before* any resolved form can hide it.
    pm_path_safe "$INBOX" || die insecure-inbox
    INBOX=$(pm_path_resolve "$INBOX") || die insecure-inbox
    BASE=$(absdir "$BASE")
    pm_path_safe "$BASE" || die invalid-base
    [ -f "$BASE" ] && [ ! -L "$BASE" ] || die invalid-base
fi
export PM_ENGINE_VERSION=$ENGINE

INPUTS= RAW32= MEASUREMENTS= PARAMS_DEFAULT=no
# Read-only freeze gate. This runs before *anything* is
# created: no state subdirectory, no params file, and - importantly - no lock
# file. A frozen device is read-only, so a refused run must leave the file tree
# byte-for-byte as it found it.
if [ -e "$ST/freeze" ] || [ -L "$ST/freeze" ]; then
    printf 'apply-v11: frozen\n' >&2
    printf 'apply-v11: frozen\n'
    exit 10
fi

# Pre-lock: only the state root and its (init-time) lock file are created, and
# only now that the device is known not to be frozen. Nothing is chmod-ed and no
# transaction subdirectory or record is written; the full initialisation (mode
# 0700, receipts/generations/..., the default params file) happens inside
# pm_main *after* the in-lock freeze re-check.
if [ "$MODE" = guard ] || [ "$MODE" = guard-repair ]; then
    [ -d "$ST" ] || exit 0
    pm_state_ensure_lock "$ST" 2>/dev/null || :
else
    pm_path_safe "$ST" || die insecure-state
    [ -d "$ST" ] || mkdir -p -- "$ST" 2>/dev/null || die state-directory
    [ -d "$ST" ] && [ ! -L "$ST" ] || die state-directory
    # The lock file is an install/init object; pm_lock_run never creates it.
    pm_state_ensure_lock "$ST" || die state-directory
    if [ -n "$PARAMS" ]; then
        PARAMS=$(absdir "$PARAMS")
        pm_path_safe "$PARAMS" || die invalid-params
        [ -f "$PARAMS" ] && [ ! -L "$PARAMS" ] || die invalid-params
    else
        PARAMS=$ST/.params-empty
        PARAMS_DEFAULT=yes
    fi
fi

HOOKS=${HOOKS:-${PM_PLATFORM_HOOKS:-}}
pm_load_hooks "$HOOKS"

cleanup() {
    _cl_rc=$?
    trap - 0
    trap '' HUP INT TERM
    if [ -n "${INPUTS:-}" ]; then rm -rf -- "$INPUTS" 2>/dev/null || :; fi
    if [ -n "${RAW32:-}" ]; then rm -f -- "$RAW32" 2>/dev/null || :; fi
    if [ -n "${MEASUREMENTS:-}" ]; then rm -f -- "$MEASUREMENTS" 2>/dev/null || :; fi
    # The flock descriptor (if any) is released by the kernel when this process
    # exits; there is no owner record and nothing to reap or restore.
    exit "$_cl_rc"
}
trap cleanup 0
trap 'exit 1' HUP INT TERM

# Everything from here down runs inside the one exclusive transaction lock.
# pm_lock_run runs this function in the current process, so a crash (kill -9
# $$) closes the descriptor and the kernel releases the lock: no stale lock.

# Prove the kernel lock actually excludes a second holder on
# this filesystem before entering the transaction. The probe writes and removes
# one private temporary file in the state root, and only after the read-only
# freeze gate above, so a frozen device is never touched. A read-only mode
# (--guard, --guard-repair) on an absent state root already exited above without a lock; when
# the state root exists but the capability cannot be proven, the run refuses
# with 76 and no transaction state is created or changed.
pm_lock_capability "$ST" || die lock-capability 76

# Single exclusive flock over the whole transaction. Busy => 75 and no state is
# touched; a missing flock implementation => 76 (fail closed), never a
# directory-lock fallback.
pm_lock_run "$ST/apply.lock" pm_main
_pm_lock_rc=$?
case $_pm_lock_rc in
    0) exit 0 ;;
    75) die busy 75 ;;
    76) die lock-unavailable 76 ;;
    *) exit "$_pm_lock_rc" ;;
esac
