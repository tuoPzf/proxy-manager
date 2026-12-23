#!/bin/sh
# Fake platform hooks for the v1.1 stage-A test harness.
#
# Sourced by apply-v11.sh through PM_PLATFORM_HOOKS. The "service" is a marker
# file per generation, so restart/verify/stop are observable without any real
# process or system service. Outcome knobs:
#
#   FAKE_RESTART=fail          platform_restart returns 1
#   FAKE_VERIFY=fail           platform_verify returns 1 for every generation
#   FAKE_VERIFY=ownership      platform_verify fails as "listener not owned"
#   FAKE_VERIFY=attempt        platform_verify fails only for FAKE_FAIL_ATTEMPT
#   FAKE_STOP=unconfirmed      platform_stop cannot confirm the process exited
#   FAKE_MATERIALIZE=fail      platform_materialize fails
#   FAKE_MATERIALIZE_LOG=FILE  append the WORK/BASE/PARAMS it was handed
#   FAKE_MEASURE=fail          platform_measure returns 1
#   FAKE_MEASURE_BODY=JSON     body written to OUT (default: one eligible row
#                              per joint path, old-only paths scored lower)
#   FAKE_MEASURE_LOG=FILE      append the WORK/OUT it was handed
JQ_FAKE=${JQ_BIN:-jq}

# platform_measure WORK OUT
# Stand-in for the shipped device-local sampler: no probes, just a known array.
platform_measure() { # WORK OUT
    _fms_work=$1
    _fms_out=$2
    [ -n "$_fms_work" ] && [ -d "$_fms_work" ] || return 1
    [ -n "$_fms_out" ] || return 1
    if [ "${FAKE_MEASURE:-ok}" = fail ]; then
        return 1
    fi
    if [ -n "${FAKE_MEASURE_LOG:-}" ]; then
        _fms_pub=no
        [ -f "$_fms_work/published.json" ] && [ ! -L "$_fms_work/published.json" ] && _fms_pub=yes
        printf 'work=%s\nout=%s\npublished=%s\n' "$_fms_work" "$_fms_out" "$_fms_pub" >> "$FAKE_MEASURE_LOG" 2>/dev/null || :
    fi
    _fms_body=${FAKE_MEASURE_BODY:-}
    if [ -z "$_fms_body" ]; then
        # A deterministic joint sample: every path gets one eligible row;
        # paths that exist only in the running generation score lower, so a
        # genuinely new candidate wins while an identical path ties and keeps.
        _fms_body=$("$JQ_FAKE" -c \
            --slurpfile plan "$_fms_work/plan.json" \
            --slurpfile rules "$_fms_work/rules.json" '
            ($plan[0].snapshot.nodes | map(.tag)) as $tags
            | ([$plan[0].pools[].old[]] | unique) as $old
            | ([$plan[0].pools[].new[].path] | unique) as $new
            | [$tags[] as $t
               | (if (($old | index($t)) != null and ($new | index($t)) == null)
                  then "old-only" else "candidate" end) as $kind
               | {tag:$t, measured:true, eligible:true,
                  reliability:(if $kind=="old-only" then 0.4 else 1 end),
                  rtt:(if $kind=="old-only" then 3 else 0.1 end),
                  speed:(if $kind=="old-only" then 131072 else 1048576 end),
                  country:"US",
                  sites:([$rules[0].pools[]? | select(.enabled != false) | .name]
                         | map({key:.,value:true}) | from_entries)}]
        ' "$_fms_work/snapshot.json") || return 1
    fi
    printf '%s\n' "$_fms_body" > "$_fms_out" 2>/dev/null || return 1
    [ -s "$_fms_out" ]
}

# platform_materialize WORK BASE PARAMS OUT
# Mirrors the shipped default: the bundle copy is an input. The engine exports
# the device-local ranking as V11_MEASUREMENTS; that file is the measurement
# input (run.json is only the fallback when no measurement hook ran).
platform_materialize() { # WORK BASE PARAMS OUT
    _fm_work=$1
    _fm_base=$2
    _fm_params=$3
    _fm_out=$4
    if [ "${FAKE_MATERIALIZE:-ok}" = fail ]; then
        return 1
    fi
    if [ -n "${FAKE_MATERIALIZE_LOG:-}" ]; then
        _fm_meas=${V11_MEASUREMENTS:-none}
        _fm_meas_present=no
        [ "$_fm_meas" != none ] && [ -f "$_fm_meas" ] && _fm_meas_present=yes
        printf 'work=%s\nbase=%s\nparams=%s\nout=%s\nmeasurements=%s\nmeasurements-present=%s\n' \
            "$_fm_work" "$_fm_base" "$_fm_params" "$_fm_out" "$_fm_meas" \
            "$_fm_meas_present" >> "$FAKE_MATERIALIZE_LOG" 2>/dev/null || :
    fi
    _fm_measurements=${V11_MEASUREMENTS:-}
    [ -n "$_fm_measurements" ] && [ -f "$_fm_measurements" ] || return 1
    [ -f "$_fm_work/run.json" ] || return 1
    [ -f "$_fm_base" ] || return 1
    [ -f "$_fm_params" ] || return 1
    "$JQ_FAKE" -c -n --slurpfile base "$_fm_base" --rawfile params "$_fm_params" \
        --slurpfile run "$_fm_measurements" --slurpfile snap "$_fm_work/snapshot.json" '
        (($snap[0].nodes // []) | map({key:.tag, value:.outbound}) | from_entries) as $by
        | [($run[0] // [])[] | .tag as $t | $by[$t] // empty] as $objs
        | {schema:1, base:$base[0],
           params:($params | split("\u0000") | map(select(length>0))),
           run:$run[0],
           outbounds:[$objs | to_entries[] | .key as $i | .value
                      | .tag=("pm-auto-" + ($i | tostring))],
           routing:{rules:[],
                    balancers:(if ($objs | length) > 0 then
                      [{tag:"auto",
                        selector:[range(0; ($objs|length)) as $i | "pm-auto-" + ($i|tostring)],
                        fallbackTag:"pm-auto-0",
                        strategy:{type:"leastPing"}}]
                    else [] end)}}
    ' > "$_fm_out" 2>/dev/null
}

platform_restart() { # GEN_DIR
    _fr_gen=$1
    [ -d "$_fr_gen" ] || return 1
    if [ "${FAKE_RESTART:-ok}" = fail ]; then
        return 1
    fi
    : > "$_fr_gen/.running" 2>/dev/null || return 1
    printf '%s\n' "$$" > "$_fr_gen/.pid" 2>/dev/null || return 1
    # Optional barrier: let a test hold the transaction in the middle of its
    # work so a second invocation really overlaps it.
    if [ -n "${FAKE_RESTART_FIFO:-}" ]; then
        [ -z "${FAKE_RESTART_MARK:-}" ] || : > "$FAKE_RESTART_MARK" 2>/dev/null || :
        read _fr_gate < "$FAKE_RESTART_FIFO"
    fi
    return 0
}

platform_verify() { # GEN_DIR
    _fv_gen=$1
    [ -f "$_fv_gen/.running" ] || return 1
    case ${FAKE_VERIFY:-ok} in
        fail) return 1 ;;
        ownership)
            if [ -n "${FAKE_FAIL_ATTEMPT:-}" ]; then
                _fv_attempt=$("$JQ_FAKE" -r '.attempt // empty' "$_fv_gen/meta.json" 2>/dev/null) || return 1
                [ "$_fv_attempt" = "${FAKE_FAIL_ATTEMPT}" ] && return 1
            else
                return 1
            fi
            ;;
        attempt)
            _fv_attempt=$("$JQ_FAKE" -r '.attempt // empty' "$_fv_gen/meta.json" 2>/dev/null) || return 1
            [ "$_fv_attempt" = "${FAKE_FAIL_ATTEMPT:-}" ] && return 1
            ;;
        *) : ;;
    esac
    return 0
}

platform_stop() { # GEN_DIR
    _fs_gen=$1
    if [ "${FAKE_STOP:-ok}" = unconfirmed ]; then
        return 1
    fi
    rm -f -- "$_fs_gen/.running" "$_fs_gen/.pid" 2>/dev/null || :
    return 0
}
