#!/bin/sh
# Receipt / barrier / attempts-index contract (design v6 sections 2.2 and 2.6,
# v7 items 10 and 4).
#
# A receipt is written once and never overwritten :
# the record is built in a temporary file, validated, then linked into place
# with ``ln`` (atomic create-if-absent). If the target already exists the write
# is refused, the existing receipt is left byte-for-byte untouched, and a
# structured diagnostic is dropped under ``state/diagnostics/`` instead. The
# caller sees rc=3 and can report the conflict without rewriting history.
#
# ``attempts.log`` is a rebuildable index over ``receipts/<attempt>.json``: the
# receipt is the source of truth, the log is append-only convenience. Barriers
# record attempts that must not be re-published; they block only that attempt.
#
# Result vocabulary (top level):
#   applied            switch committed, run generation proven
#   applied-degraded   legacy value still accepted for existing state and
#                      receipts; the current engine never produces it
#   skipped            identical snapshot+digests and the run generation proved, or
#                      the candidate did not score strictly higher (with comparison)
#   failed             any non-committed outcome; ``error`` carries the reason
#   disabled           the device entry says enabled=false
#
# Error tokens (when result=failed, or null otherwise) - this is the complete
# enumeration; the controller mirrors it verbatim in
# lib/v11/publish.py:RECEIPT_ERRORS and a format-valid token outside it never
# settles an attempt:
#   conflict invalid-bundle version-regression unknown pre-commit rolled-back
#   rollback-unconfirmed restart-refused attempt-collision invalid-input
#   invalid-state pending-unresolved measure-failed
#
# ``restart-refused`` is the "not switched" terminal state: the platform restart
# hook refused before it touched the running generation (data-plane gate or
# `ensure`), so nothing was stopped, nothing was started, and the device is
# still running the previous generation. Recovery settles it by putting the
# active pointer back - never by restarting the old generation and never by
# freezing.
#
# The JSON shape is fixed; free-form remote text is never stored.

PM_RECEIPT_RESULTS='applied applied-degraded skipped failed disabled'
PM_RECEIPT_ERRORS='conflict invalid-bundle version-regression unknown pre-commit
rolled-back rollback-unconfirmed restart-refused attempt-collision invalid-input
invalid-state pending-unresolved measure-failed'

# The one attempt identifier format . The publisher, the device
# and the receipt contract all use exactly this: lowercase UUIDv4. Anything else
# - uppercase, a nil/other version, a short label - is refused at every layer.
PM_ATTEMPT_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'

pm_attempt_uuid_ok() { # ATTEMPT
    _pau=${1:-}
    [ "${#_pau}" -eq 36 ] || return 1
    case $_pau in ''|*[!0-9a-f-]*) return 1 ;; esac
    printf '%s\n' "$_pau" | grep -Eq "$PM_ATTEMPT_RE" 2>/dev/null
}

pm_receipt_jq() {
    if [ -n "${JQ_BIN:-}" ]; then
        printf '%s\n' "$JQ_BIN"
    else
        printf '%s\n' "${JQ:-jq}"
    fi
}

pm_receipt_result_valid() { # RESULT
    case " $(printf '%s' "$PM_RECEIPT_RESULTS" | tr '\n' ' ') " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

pm_receipt_error_valid() { # ERROR (empty allowed)
    [ -n "$1" ] || return 0
    case " $(printf '%s' "$PM_RECEIPT_ERRORS" | tr '\n' ' ') " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}

pm_receipt_token_ok() { # TOKEN
    case $1 in ''|*[!a-z0-9-]*) return 1 ;; esac
    [ "${#1}" -le 64 ] || return 1
    return 0
}
pm_receipt_sha_ok() { # "sha256:<64hex>" or empty
    [ -n "$1" ] || return 0
    case $1 in sha256:*) ;; *) return 1 ;; esac
    _prh=${1#sha256:}
    case $_prh in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_prh}" -eq 64 ] || return 1
    return 0
}

pm_receipt_path() { # STATE ATTEMPT
    printf '%s/receipts/%s.json\n' "$1" "$2"
}

pm_receipt_has() { # STATE ATTEMPT
    [ -f "$1/receipts/$2.json" ] && [ ! -L "$1/receipts/$2.json" ]
}

# Validate one receipt file against the fixed shape. Read-only.
pm_receipt_validate() { # FILE
    _prv_jq=$(pm_receipt_jq)
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    "$_prv_jq" -e '
        type=="object" and
        (.schema==1) and
        ((.attempt|type)=="string" and
         (.attempt|test("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"))) and
        ((.device_id|type)=="string" and (.device_id|test("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"))) and
        ((.snapshot_id|type)=="string" and (.snapshot_id|test("^v[0-9]+-[0-9a-f]{12}$"))) and
        ([.result] | inside(["applied","applied-degraded","skipped","failed","disabled"])) and
        ((.error==null) or ((.error|type)=="string" and (.error|test("^[a-z][a-z0-9-]{0,63}$")))) and
        ((.result!="failed") or ((.error|type)=="string")) and
        ((.result=="failed") or (.error==null)) and
        ((.comparison == null) or
         ((.comparison|type)=="object" and
          ((.comparison|keys)==["candidate","current","decision"]) and
          ((.comparison.candidate|type)=="number") and
          ((.comparison.current|type)=="number") and
          .comparison.candidate >= 0 and .comparison.candidate <= 100 and
          .comparison.current >= 0 and .comparison.current <= 100 and
          .comparison.decision == (if .comparison.candidate > .comparison.current
                                   then "apply" else "keep" end) and
          (.result=="failed" or
           (if .comparison.candidate > .comparison.current
            then ([.result]|inside(["applied","applied-degraded"]))
            else (.result=="skipped" and ((.gen|type)=="string") and
                  .stage=="score-not-higher") end)))) and
        ((.stage!="score-not-higher") or (.comparison!=null)) and
        ((.gen==null) or ((.gen|type)=="string" and (.gen|test("^[0-9a-f]{16}$")))) and
        ((.bundle_digest==null) or ((.bundle_digest|type)=="string" and (.bundle_digest|test("^sha256:[0-9a-f]{64}$")))) and
        ((.declared_bundle_digest==null) or ((.declared_bundle_digest|type)=="string" and (.declared_bundle_digest|test("^sha256:[0-9a-f]{64}$")))) and
        ((.declared_bundle_digest==null) or ((.result=="failed") and (.error=="invalid-bundle"))) and
        ((.local_inputs_digest==null) or ((.local_inputs_digest|type)=="string" and (.local_inputs_digest|test("^sha256:[0-9a-f]{64}$")))) and
        ((.stage==null) or ((.stage|type)=="string" and (.stage|test("^[a-z-]{1,32}$")))) and
        ((.at|type)=="string" and (.at|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")))
    ' "$1" >/dev/null 2>&1
}

# True when the receipt already stored for ATTEMPT validates and describes
# exactly the terminal state the caller is about to record . All eight identity fields are compared:
#
#   attempt, device_id, snapshot_id, result, error, gen, bundle_digest,
#   local_inputs_digest
#
# An empty expected value is *not* a wildcard: it means the caller expects that
# field to be empty (JSON null). That is the only way "the same terminal state"
# can be a real equality check - silently skipping a field would accept a
# receipt that records a different generation or digest as if it matched. A
# mismatch is never a success: the caller freezes instead of clearing the scene
# over a receipt that says something else.
pm_receipt_matches() { # STATE ATTEMPT DEVICE SNAPSHOT GEN BUNDLE LOCAL RESULT ERROR
    _prm_state=$1
    _prm_attempt=$2
    _prm_device=$3
    _prm_snapshot=$4
    _prm_gen=${5:-}
    _prm_bundle=${6:-}
    _prm_local=${7:-}
    _prm_result=${8:-}
    _prm_error=${9:-}
    _prm_file=$_prm_state/receipts/$_prm_attempt.json
    pm_receipt_validate "$_prm_file" || return 1
    _prm_jq=$(pm_receipt_jq)
    "$_prm_jq" -e --arg a "$_prm_attempt" --arg d "$_prm_device" \
        --arg s "$_prm_snapshot" --arg g "$_prm_gen" --arg b "$_prm_bundle" \
        --arg l "$_prm_local" --arg r "$_prm_result" --arg e "$_prm_error" '
        (.attempt == $a) and (.device_id == $d) and (.snapshot_id == $s) and
        (.result == $r) and
        ((.error // "") == $e) and
        ((.gen // "") == $g) and
        ((.bundle_digest // "") == $b) and
        ((.local_inputs_digest // "") == $l)
    ' "$_prm_file" >/dev/null 2>&1
}

# Strict identity of a stored receipt against a *fully known* expectation.
# Every one of the six identity fields must be present on both sides and equal:
# attempt, device, snapshot, generation, bundle_digest, local_inputs_digest.
# A missing field, a null, a different value or an unreadable receipt answers 1;
# the caller must then freeze and keep the evidence. Nothing here is a wildcard.
pm_receipt_identity_strict() { # STATE ATTEMPT DEVICE SNAPSHOT GEN BUNDLE LOCAL
    _prs_state=${1:-}
    _prs_attempt=${2:-}
    _prs_device=${3:-}
    _prs_snapshot=${4:-}
    _prs_gen=${5:-}
    _prs_bundle=${6:-}
    _prs_local=${7:-}
    [ -n "$_prs_state" ] && [ -n "$_prs_attempt" ] && [ -n "$_prs_device" ] &&
        [ -n "$_prs_snapshot" ] && [ -n "$_prs_gen" ] && [ -n "$_prs_bundle" ] &&
        [ -n "$_prs_local" ] || return 1
    pm_attempt_uuid_ok "$_prs_attempt" || return 1
    case $_prs_device in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
    case $_prs_snapshot in v[0-9]*-*) ;; *) return 1 ;; esac
    case $_prs_gen in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_prs_gen}" -eq 16 ] || return 1
    pm_receipt_sha_ok "$_prs_bundle" || return 1
    [ -n "$_prs_bundle" ] || return 1
    pm_receipt_sha_ok "$_prs_local" || return 1
    [ -n "$_prs_local" ] || return 1
    _prs_file=$_prs_state/receipts/$_prs_attempt.json
    pm_receipt_validate "$_prs_file" || return 1
    _prs_jq=$(pm_receipt_jq)
    "$_prs_jq" -e --arg a "$_prs_attempt" --arg d "$_prs_device" \
        --arg s "$_prs_snapshot" --arg g "$_prs_gen" --arg b "$_prs_bundle" \
        --arg l "$_prs_local" '
        (.attempt == $a) and (.device_id == $d) and (.snapshot_id == $s) and
        ((.gen | type) == "string") and (.gen == $g) and
        ((.bundle_digest | type) == "string") and (.bundle_digest == $b) and
        ((.local_inputs_digest | type) == "string") and (.local_inputs_digest == $l)
    ' "$_prs_file" >/dev/null 2>&1
}

# Print the terminal outcome of a stored receipt as one tab-separated line:
#   result<TAB>error<TAB>gen<TAB>bundle_digest<TAB>local_inputs_digest
# Empty JSON nulls print as empty strings. rc=1 when the receipt is unreadable
# or does not validate.
pm_receipt_terminal() { # STATE ATTEMPT
    _prt_file=$1/receipts/$2.json
    pm_receipt_validate "$_prt_file" || return 1
    _prt_jq=$(pm_receipt_jq)
    "$_prt_jq" -r '[.result, (.error // ""), (.gen // ""),
                    (.bundle_digest // ""), (.local_inputs_digest // "")] | @tsv' \
        "$_prt_file" 2>/dev/null
}

# Record a refused write without touching the record it collided with. The
# diagnostic carries both sides so an operator can see what was attempted.
pm_receipt_conflict_note() { # STATE ATTEMPT KIND ATTEMPTED_FILE
    _prc_state=$1
    _prc_attempt=$2
    _prc_kind=$3
    _prc_candidate=${4:-}
    _prc_dir=$_prc_state/diagnostics
    mkdir -p -- "$_prc_dir" 2>/dev/null || return 1
    [ -d "$_prc_dir" ] && [ ! -L "$_prc_dir" ] || return 1
    _prc_ts=$(date -u +%Y%m%dT%H%M%SZ) || _prc_ts=00000000T000000Z
    _prc_out=$_prc_dir/$_prc_attempt-$_prc_ts.json
    _prc_jq=$(pm_receipt_jq)
    _prc_existing=$_prc_state/receipts/$_prc_attempt.json
    _prc_existing_arg=null
    if [ -n "$_prc_existing" ] && [ -f "$_prc_existing" ] && [ ! -L "$_prc_existing" ]; then
        _prc_existing_arg=$("$_prc_jq" -c '.' "$_prc_existing" 2>/dev/null) || _prc_existing_arg=null
    fi
    _prc_attempted_arg=null
    if [ -n "$_prc_candidate" ] && [ -f "$_prc_candidate" ] && [ ! -L "$_prc_candidate" ]; then
        _prc_attempted_arg=$("$_prc_jq" -c '.' "$_prc_candidate" 2>/dev/null) || _prc_attempted_arg=null
    fi
    "$_prc_jq" -cn --arg attempt "$_prc_attempt" --arg kind "$_prc_kind" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --argjson existing "$_prc_existing_arg" \
        --argjson attempted "$_prc_attempted_arg" '
        {schema:1, attempt:$attempt, kind:$kind, at:$at,
         existing:$existing, attempted:$attempted}
    ' > "$_prc_out" 2>/dev/null || return 1
    chmod 600 -- "$_prc_out" 2>/dev/null || :
    return 0
}

# pm_receipt_write_once STATE ATTEMPT SNAPSHOT DEVICE RESULT ERROR GEN BUNDLE_DIGEST LOCAL_INPUTS_DIGEST STAGE [DECLARED_BUNDLE_DIGEST]
# 0 written, 3 already present (untouched), 1 write failure, 2 invalid input.
# DECLARED_BUNDLE_DIGEST is the manifest's own digest recorded only on a
# failed/invalid-bundle receipt; it is never a substitute for a verified
# bundle_digest on any other outcome.
pm_receipt_write() {
    _prw_state=$1
    _prw_attempt=$2
    _prw_snapshot=$3
    _prw_device=$4
    _prw_result=$5
    _prw_error=$6
    _prw_gen=$7
    _prw_bundle=$8
    _prw_local=$9
    _prw_stage=${10:-}
    _prw_declared=${11:-}
    pm_receipt_result_valid "$_prw_result" || return 2
    pm_receipt_error_valid "$_prw_error" || return 2
    pm_attempt_uuid_ok "$_prw_attempt" || return 2
    pm_receipt_sha_ok "$_prw_bundle" || return 2
    pm_receipt_sha_ok "$_prw_local" || return 2
    case $_prw_declared in
        '') ;;
        sha256:*) pm_receipt_sha_ok "$_prw_declared" || return 2 ;;
        *) _prw_declared= ;;
    esac
    if [ -n "$_prw_declared" ] && { [ "$_prw_result" != failed ] || [ "$_prw_error" != invalid-bundle ]; }; then
        return 2
    fi
    case $_prw_gen in ''|*[!0-9a-f]*) [ -z "$_prw_gen" ] || return 2 ;; esac
    [ -z "$_prw_gen" ] || [ "${#_prw_gen}" -eq 16 ] || return 2
    _prw_dir=$_prw_state/receipts
    [ -d "$_prw_dir" ] && [ ! -L "$_prw_dir" ] || return 1
    _prw_target=$_prw_dir/$_prw_attempt.json
    _prw_jq=$(pm_receipt_jq)
    _prw_tmp=$_prw_dir/.tmp-$_prw_attempt-$$
    _prw_now=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
    _prw_gen_json=null
    [ -z "$_prw_gen" ] || _prw_gen_json="\"$_prw_gen\""
    _prw_bundle_json=null
    [ -z "$_prw_bundle" ] || _prw_bundle_json="\"$_prw_bundle\""
    _prw_local_json=null
    [ -z "$_prw_local" ] || _prw_local_json="\"$_prw_local\""
    _prw_error_json=null
    [ -z "$_prw_error" ] || _prw_error_json="\"$_prw_error\""
    _prw_stage_json=null
    [ -z "$_prw_stage" ] || _prw_stage_json="\"$_prw_stage\""
    _prw_declared_json=null
    [ -z "$_prw_declared" ] || _prw_declared_json="\"$_prw_declared\""
    _prw_comparison=${PM_RECEIPT_COMPARISON:-null}
    printf '%s\n' "$_prw_comparison" | "$_prw_jq" -e '
        . == null or (type == "object" and
        (keys == ["candidate","current","decision"]) and
        (.candidate|type)=="number" and (.current|type)=="number" and
        .candidate >= 0 and .candidate <= 100 and
        .current >= 0 and .current <= 100 and
        (.decision == (if .candidate > .current then "apply" else "keep" end)))
    ' >/dev/null 2>&1 || return 2
    "$_prw_jq" -cn \
        --arg attempt "$_prw_attempt" --arg snapshot "$_prw_snapshot" \
        --arg device "$_prw_device" --arg result "$_prw_result" \
        --arg error "$_prw_error" --arg stage "$_prw_stage" \
        --argjson gen "$_prw_gen_json" --argjson bundle "$_prw_bundle_json" \
        --argjson local "$_prw_local_json" --argjson declared "$_prw_declared_json" \
        --argjson comparison "$_prw_comparison" --arg at "$_prw_now" '
        {schema:1, attempt:$attempt, snapshot_id:$snapshot, device_id:$device,
         result:$result,
         error:(if $error=="" then null else $error end),
         gen:$gen, bundle_digest:$bundle, local_inputs_digest:$local,
         stage:(if $stage=="" then null else $stage end), at:$at}
        + (if $comparison == null then {} else {comparison:$comparison} end)
        + (if $declared == null then {} else {declared_bundle_digest:$declared} end)
    ' > "$_prw_tmp" 2>/dev/null || { rm -f -- "$_prw_tmp"; return 1; }
    if ! pm_receipt_validate "$_prw_tmp"; then
        pm_receipt_conflict_note "$_prw_state" "$_prw_attempt" receipt-invalid "$_prw_tmp" 2>/dev/null || :
        rm -f -- "$_prw_tmp"
        return 2
    fi
    if [ -e "$_prw_target" ] || [ -L "$_prw_target" ]; then
        # Never replace an existing receipt; record both sides instead.
        pm_receipt_conflict_note "$_prw_state" "$_prw_attempt" receipt-conflict "$_prw_tmp" 2>/dev/null || :
        rm -f -- "$_prw_tmp"
        return 3
    fi
    if ! pm_state_sync_path "$_prw_tmp"; then
        rm -f -- "$_prw_tmp"
        return 1
    fi
    pm_state_link_new "$_prw_tmp" "$_prw_target"
    _prw_rc=$?
    rm -f -- "$_prw_tmp" 2>/dev/null || :
    case $_prw_rc in
        0)
            # A create that did not land a valid record is a write failure, not
            # a success: the caller keeps the scene and reports it.
            if ! pm_receipt_validate "$_prw_target"; then
                pm_receipt_conflict_note "$_prw_state" "$_prw_attempt" receipt-corrupt \
                    "$_prw_target" 2>/dev/null || :
                return 1
            fi
            ;;
        3)
            # Lost a race with another writer: the winner's receipt stands.
            pm_receipt_conflict_note "$_prw_state" "$_prw_attempt" receipt-conflict 2>/dev/null || :
            return 3
            ;;
        *) return 1 ;;
    esac
    if ! pm_state_sync_path "$_prw_dir" || ! pm_state_sync_path "$_prw_state"; then
        return 1
    fi
    # Latest copy is a convenience pointer, not the source of truth.
    cp -f -- "$_prw_target" "$_prw_dir/.latest.tmp-$$" 2>/dev/null &&
        mv -f -- "$_prw_dir/.latest.tmp-$$" "$_prw_state/receipt-latest.json" 2>/dev/null || :
    pm_receipt_log_line "$_prw_state" "$_prw_target" || :
    return 0
}

# Like pm_receipt_write but treats "already present" as success: used on the
# recovery path, where the original receipt must be preserved, never replaced.
pm_receipt_write_once() {
    pm_receipt_write "$@"
    _prwo_rc=$?
    [ "$_prwo_rc" -eq 3 ] && return 0
    return "$_prwo_rc"
}

pm_receipt_log_line() { # STATE RECEIPT_FILE
    _prl_jq=$(pm_receipt_jq)
    _prl_line=$("$_prl_jq" -r '
        [.attempt, .result, .snapshot_id, .device_id, (.error // "-")] | @tsv
    ' "$2" 2>/dev/null) || return 1
    case $_prl_line in '') return 1 ;; esac
    printf '%s\n' "$_prl_line" >> "$1/attempts.log" || return 1
    return 0
}

# Rebuild attempts.log from receipts. Used when the index and receipts diverge
# (v6 2.3 A7); the receipts are never modified. Idempotent.
pm_receipt_rebuild_log() { # STATE
    _prb_state=$1
    _prb_jq=$(pm_receipt_jq)
    [ -d "$_prb_state/receipts" ] || return 1
    _prb_tmp=$_prb_state/.attempts.log.tmp-$$
    : > "$_prb_tmp" || return 1
    for _prb_file in "$_prb_state"/receipts/*.json; do
        [ -f "$_prb_file" ] && [ ! -L "$_prb_file" ] || continue
        case ${_prb_file##*/} in .*) continue ;; esac
        pm_receipt_validate "$_prb_file" || continue
        "$_prb_jq" -r '[.attempt, .result, .snapshot_id, .device_id, (.error // "-")] | @tsv' \
            "$_prb_file" >> "$_prb_tmp" 2>/dev/null || :
    done
    LC_ALL=C sort -o "$_prb_tmp" "$_prb_tmp" 2>/dev/null || :
    mv -f -- "$_prb_tmp" "$_prb_state/attempts.log" || { rm -f -- "$_prb_tmp"; return 1; }
    return 0
}

pm_receipt_barrier() { # STATE ATTEMPT RESULT ERROR
    _prbb_dir=$1/barriers
    [ -d "$_prbb_dir" ] || mkdir -p -- "$_prbb_dir" 2>/dev/null || return 1
    [ -d "$_prbb_dir" ] && [ ! -L "$_prbb_dir" ] || return 1
    _prbb_tmp=$_prbb_dir/.tmp-$2-$$
    printf 'attempt=%s\nresult=%s\nerror=%s\n' "$2" "$3" "$4" > "$_prbb_tmp" || return 1
    if ! pm_state_sync_path "$_prbb_tmp"; then
        rm -f -- "$_prbb_tmp"
        return 1
    fi
    mv -f -- "$_prbb_tmp" "$_prbb_dir/$2" || { rm -f -- "$_prbb_tmp"; return 1; }
    pm_state_sync_path "$_prbb_dir" || return 1
    return 0
}

pm_receipt_barrier_exists() { # STATE ATTEMPT
    [ -f "$1/barriers/$2" ] && [ ! -L "$1/barriers/$2" ]
}

# ds_append_index: idempotently ensure one (attempt, snapshot, device) row is
# represented in the index. Used by the device to discover attempt collisions
# without trusting the append-only log.
pm_receipt_index_lookup() { # STATE ATTEMPT -> "snapshot<TAB>device" or empty
    [ -f "$1/attempts.log" ] && [ ! -L "$1/attempts.log" ] || return 1
    awk -F '\t' -v a="$2" '$1==a {print $3 "\t" $4; found=1; exit} END{exit !found}' \
        "$1/attempts.log" 2>/dev/null
}
