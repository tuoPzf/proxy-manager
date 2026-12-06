#!/bin/sh
# Linux platform hooks for the v1.1 transaction engine (design v6 section 2.5,
# v7 items 2/8; stage B).
#
# Sourced by core/apply-v11.sh through --hooks. The engine calls these with the
# transaction lock held and (for anything that may outlive it) through
# pm_run_hook, so no descriptor bookkeeping happens here. This file defines
# functions only; it never runs a transaction on its own.
#
# Contract between bin/apply.sh / platform/linux/guard.sh and this file: the
# caller exports the package configuration as V11_* variables before invoking
# the engine. Nothing is guessed from PATH and no config is re-parsed here.
#
#   V11_PKG_ROOT        installed package root (holds core/build.jq)
#   V11_STATE_DIR       private state root (state/apply.lock lives here)
#   V11_XRAY_BIN        Xray executable ("xray run -config FILE")
#   V11_XRAY_UNIT       systemd unit that runs Xray (default xray.service)
#   V11_SYSTEMCTL_BIN   systemctl binary
#   V11_TIMEOUT_BIN     timeout binary used to bound systemctl/probes
#   V11_CURL_BIN        curl binary used for the 204 probe
#   V11_JQ_BIN          jq binary (the engine also exports JQ_BIN)
#   V11_HEALTH_URL      URL probed for its HTTP status (default gstatic 204)
#   V11_SERVICE_TIMEOUT seconds to wait for a MainPID after restart (default 60)
#   V11_HEALTH_TIMEOUT  seconds for one health probe (default 30)
#   V11_XRAY_TARGET_ENV EnvironmentFile read by the unit (PM_XRAY_CONFIG=...)
#   V11_SERVICE_STAT    diagnostic pid/starttime record written by restart
#   V11_HEALTH_EVIDENCE directory that keeps the pool status lines of a
#                       degraded/failed health probe (apply only; unset for the
#                       read-only guard tick)
#
# Health (platform_health) runs platform/linux/health.sh over the generation's
# own config.json and persisted rules.json after proving the process still owns
# the health listener: 0 healthy, 2 only for a provable expected fail-closed
# empty pool, anything else a failure.
#
# Run generation proof (platform_verify): MainPID -> starttime -> the process
# cmdline carries exactly this generation's config.json -> that file hashes to
# meta.json, is mode 0400 root-owned -> the health port is a LISTEN socket owned
# by the pid (via /proc/<pid>/net/tcp{,6} + /proc/<pid>/fd) -> the socks health
# probe answers 204. Any unprovable step fails; a 204 alone never substitutes.

_v11_jq() {
    if [ -n "${JQ_BIN:-}" ]; then printf '%s\n' "$JQ_BIN"
    else printf '%s\n' "${V11_JQ_BIN:-jq}"; fi
}
_v11_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_v11_gen_config() { printf '%s/config.json\n' "$1"; }

# Bound a systemctl invocation. A missing timeout binary is a hard failure: a
# service command that can hang must never run unbounded inside the lock.
_v11_systemctl() {
    [ -n "${V11_SYSTEMCTL_BIN:-}" ] && [ -n "${V11_TIMEOUT_BIN:-}" ] || return 1
    "$V11_TIMEOUT_BIN" -k 5s "${V11_SERVICE_TIMEOUT:-60}" "$V11_SYSTEMCTL_BIN" "$@"
}

_v11_unit() { printf '%s\n' "${V11_XRAY_UNIT:-xray.service}"; }

_v11_active() {
    _v11_systemctl is-active --quiet "$(_v11_unit)" >/dev/null 2>&1
}

# MainPID as a decimal, or empty when the unit reports none.
_v11_mainpid() {
    _vmp_out=$(_v11_systemctl show -p MainPID --value "$(_v11_unit)" 2>/dev/null) || return 1
    _vmp_out=$(printf '%s' "$_vmp_out" | tr -d ' \r\n')
    case $_vmp_out in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_vmp_out"
}

# starttime field (field 22) from /proc/PID/stat. The comm field can contain
# spaces and parentheses, so the fields are counted only after the last ')'.
_v11_starttime() {
    _vst_pid=$1
    [ -r "/proc/$_vst_pid/stat" ] || return 1
    _vst_rest=$(sed -e 's/^.*) //' "/proc/$_vst_pid/stat" 2>/dev/null) || return 1
    _vst_val=$(printf '%s\n' "$_vst_rest" | awk '{print $20}')
    case $_vst_val in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_vst_val"
}

# True when PATH is one argv element of the running process (exact, not a
# substring: /proc/<pid>/cmdline is NUL separated).
_v11_cmdline_has() {
    _vch_pid=$1
    _vch_want=$2
    [ -r "/proc/$_vch_pid/cmdline" ] || return 1
    tr '\000' '\n' < "/proc/$_vch_pid/cmdline" 2>/dev/null |
        awk -v w="$_vch_want" '$0==w{f=1} END{exit !f}'
}

# The generation config must still be the committed bytes: sha256 == meta,
# mode 0400, root owned, plain file in a plain directory.
_v11_config_ok() {
    _vco_gen=$1
    _vco_cfg=$_vco_gen/config.json
    _vco_meta=$_vco_gen/meta.json
    [ -f "$_vco_cfg" ] && [ ! -L "$_vco_cfg" ] || return 1
    [ -f "$_vco_meta" ] && [ ! -L "$_vco_meta" ] || return 1
    _vco_want=$("$(_v11_jq)" -er '.config_sha256' "$_vco_meta" 2>/dev/null) || return 1
    case $_vco_want in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_vco_want}" -eq 64 ] || return 1
    _vco_got=$(sha256sum -- "$_vco_cfg" 2>/dev/null) || return 1
    [ "${_vco_got%% *}" = "$_vco_want" ] || return 1
    [ "$(stat -c '%a' -- "$_vco_cfg" 2>/dev/null)" = 400 ] || return 1
    [ "$(stat -c '%u' -- "$_vco_cfg" 2>/dev/null)" = 0 ] || return 1
    return 0
}

# Health port from the built config's reserved pm-health-socks inbound.
_v11_health_port() {
    _vhp_cfg=$(_v11_gen_config "$1")
    [ -f "$_vhp_cfg" ] && [ ! -L "$_vhp_cfg" ] || return 1
    _vhp=$("$(_v11_jq)" -er '
        [.inbounds[]? | select(.tag=="pm-health-socks") | .port]
        | select(length==1) | .[0]
        | select(type=="number" and .>=1 and .<=65535 and floor==.)' \
        "$_vhp_cfg" 2>/dev/null) || return 1
    printf '%s\n' "$_vhp"
}

# Listener ownership: is PORT a LISTEN socket whose inode appears in PID's fd
# table? /proc/<pid>/net/tcp is that process's network-namespace view, so a
# match here is a socket in *its* namespace, and the fd scan proves it is the
# process's own descriptor and not merely the same port elsewhere.
_v11_listener_owned() {
    _vlo_pid=$1
    _vlo_port=$2
    case $_vlo_port in ''|*[!0-9]*) return 1 ;; esac
    _vlo_hex=$(printf '%04X' "$_vlo_port" 2>/dev/null) || return 1
    _vlo_inodes=
    for _vlo_tbl in "/proc/$_vlo_pid/net/tcp" "/proc/$_vlo_pid/net/tcp6"; do
        [ -r "$_vlo_tbl" ] || continue
        _vlo_found=$(awk -v p="$_vlo_hex" '
            NR>1 {
                n = split($2, a, ":")
                if (n == 2 && $4 == "0A" && a[2] == p) print $10
            }' "$_vlo_tbl" 2>/dev/null) || :
        [ -n "$_vlo_found" ] && _vlo_inodes="$_vlo_inodes $_vlo_found"
    done
    [ -n "$_vlo_inodes" ] || return 1
    for _vlo_ino in $_vlo_inodes; do
        [ -n "$_vlo_ino" ] || continue
        for _vlo_fd in "/proc/$_vlo_pid/fd/"*; do
            [ -L "$_vlo_fd" ] || continue
            _vlo_target=$(readlink -- "$_vlo_fd" 2>/dev/null) || continue
            [ "$_vlo_target" = "socket:[$_vlo_ino]" ] && return 0
        done
    done
    return 1
}

# HTTP status through the generation's socks health inbound, printed on stdout.
_v11_probe_status() {
    _vps_port=$1
    [ -n "${V11_CURL_BIN:-}" ] || return 1
    _vps_url=${V11_HEALTH_URL:-https://www.gstatic.com/generate_204}
    "$V11_CURL_BIN" -sS -o /dev/null -w '%{http_code}' \
        --max-time "${V11_HEALTH_TIMEOUT:-30}" \
        --socks5-hostname "127.0.0.1:$_vps_port" "$_vps_url" 2>/dev/null
}

_v11_probe_204() { # PORT
    _vp2_code=$(_v11_probe_status "$1") || return 1
    [ "$_vp2_code" = 204 ]
}

# Point the unit at GEN's config through the EnvironmentFile it reads. Atomic
# replace, root-owned 0600: a half-written target file would make the unit read
# an empty PM_XRAY_CONFIG.
_v11_write_target() {
    _vwt_cfg=$1
    _vwt_file=${V11_XRAY_TARGET_ENV:-}
    [ -n "$_vwt_file" ] || return 1
    _vwt_dir=${_vwt_file%/*}
    [ -d "$_vwt_dir" ] && [ ! -L "$_vwt_dir" ] || return 1
    _vwt_tmp=$_vwt_dir/.xray-target.tmp-$$
    printf 'PM_XRAY_CONFIG=%s\n' "$_vwt_cfg" > "$_vwt_tmp" 2>/dev/null || {
        rm -f -- "$_vwt_tmp"; return 1; }
    chmod 600 -- "$_vwt_tmp" 2>/dev/null || { rm -f -- "$_vwt_tmp"; return 1; }
    chown 0:0 "$_vwt_tmp" 2>/dev/null || { rm -f -- "$_vwt_tmp"; return 1; }
    mv -f -- "$_vwt_tmp" "$_vwt_file" 2>/dev/null || { rm -f -- "$_vwt_tmp"; return 1; }
    return 0
}

_v11_record_service() { # PID STARTTIME CONFIG
    _vrs_file=${V11_SERVICE_STAT:-}
    [ -n "$_vrs_file" ] || return 0
    _vrs_dir=${_vrs_file%/*}
    [ -d "$_vrs_dir" ] || return 0
    _vrs_tmp=$_vrs_dir/.service.tmp-$$
    printf 'pid=%s\nstarttime=%s\nconfig=%s\nat=%s\n' \
        "$1" "$2" "$3" "$(_v11_now)" > "$_vrs_tmp" 2>/dev/null || {
        rm -f -- "$_vrs_tmp"; return 0; }
    chmod 600 -- "$_vrs_tmp" 2>/dev/null || :
    mv -f -- "$_vrs_tmp" "$_vrs_file" 2>/dev/null || rm -f -- "$_vrs_tmp" 2>/dev/null || :
    return 0
}

# Wait for a stable MainPID whose starttime can be read twice unchanged (a
# pid that is reused between the two reads is not this unit's process).
_v11_wait_stable_pid() {
    _vws_deadline=$(( $(date +%s) + ${V11_SERVICE_TIMEOUT:-60} ))
    _vws_pid=
    while [ "$(date +%s)" -le "$_vws_deadline" ]; do
        _vws_pid=$(_v11_mainpid 2>/dev/null || :)
        if [ -n "$_vws_pid" ] && [ "$_vws_pid" -gt 0 ] 2>/dev/null; then
            _vws_a=$(_v11_starttime "$_vws_pid" 2>/dev/null || :)
            if [ -n "$_vws_a" ]; then
                _vws_b=$(_v11_starttime "$_vws_pid" 2>/dev/null || :)
                if [ "$_vws_a" = "$_vws_b" ]; then
                    V11_PID=$_vws_pid
                    V11_STARTTIME=$_vws_a
                    return 0
                fi
            fi
        fi
        sleep 1
    done
    return 1
}

# Fan-out measurement: one sampler per index shard, each with its own
# out/work/state tree and its own non-overlapping slice of the configured port
# window. Each shard publishes only its residue class and keeps the original
# snapshot index as the row key; the merge restores snapshot order, so the
# ranking sees the same array a single run would have produced. Any shard
# failure, or a merge with a missing or duplicated node, fails the measurement.
_v11_measure_fanout() { # WORK SAMPLE DEVICE PORT SHARDS TMP MERGED
    _v11mf_work=$1 _v11mf_sample=$2 _v11mf_dev=$3 _v11mf_port=$4
    _v11mf_k=$5 _v11mf_tmp=$6 _v11mf_out=$7
    _v11mf_jq=$(_v11_jq)
    _v11mf_ws=${SAMPLE_PORT_WINDOW_START:-}
    _v11mf_we=${SAMPLE_PORT_WINDOW_END:-}
    case $_v11mf_ws in ''|*[!0-9]*) return 1 ;; esac
    case $_v11mf_we in ''|*[!0-9]*) return 1 ;; esac
    _v11mf_step=$(( (_v11mf_we - _v11mf_ws) / _v11mf_k ))
    [ "$_v11mf_step" -ge 1 ] || return 1
    _v11mf_pids=
    _v11mf_i=0
    while [ "$_v11mf_i" -lt "$_v11mf_k" ]; do
        _v11mf_sh=$_v11mf_tmp/sh$_v11mf_i
        mkdir -p -- "$_v11mf_sh/state" || return 1
        chmod 700 -- "$_v11mf_sh" "$_v11mf_sh/state" || return 1
        _v11mf_a=$(( _v11mf_ws + _v11mf_i * _v11mf_step ))
        if [ $(( _v11mf_i + 1 )) -eq "$_v11mf_k" ]; then
            _v11mf_b=$_v11mf_we
        else
            _v11mf_b=$(( _v11mf_a + _v11mf_step ))
        fi
        JQ=$_v11mf_jq XRAY=${V11_XRAY_BIN:-xray} CURL=${V11_CURL_BIN:-curl} \
            SS=${V11_SS_BIN:-ss} \
            PM_SAMPLE_BUDGET=${V11_SAMPLE_BUDGET:-3600} \
            SAMPLE_PORT_WINDOW_START=$_v11mf_a \
            SAMPLE_PORT_WINDOW_END=$_v11mf_b \
            sh "$_v11mf_sample" --inbox "$_v11mf_work" \
                --out "$_v11mf_sh/out" --work "$_v11mf_sh/work" \
                --device "$_v11mf_dev" --health-port "$_v11mf_port" \
                --state "$_v11mf_sh/state" --run-id "shard$_v11mf_i" \
                --shard "$_v11mf_i/$_v11mf_k" >/dev/null 2>&1 &
        _v11mf_pids="$_v11mf_pids $!"
        _v11mf_i=$(( _v11mf_i + 1 ))
    done
    _v11mf_bad=0
    for _v11mf_p in $_v11mf_pids; do
        _v11mf_rc=0
        wait "$_v11mf_p" || _v11mf_rc=$?
        [ "$_v11mf_rc" -eq 0 ] || _v11mf_bad=1
    done
    [ "$_v11mf_bad" -eq 0 ] || return 1
    _v11mf_i=0
    while [ "$_v11mf_i" -lt "$_v11mf_k" ]; do
        _v11mf_f=$_v11mf_tmp/sh$_v11mf_i/out/measurements.json
        [ -f "$_v11mf_f" ] && [ ! -L "$_v11mf_f" ] || return 1
        _v11mf_i=$(( _v11mf_i + 1 ))
    done
    "$_v11mf_jq" -s --slurpfile snap "$_v11mf_work/snapshot.json" '
        add as $m
        | ($snap[0].nodes | map(.tag)) as $order
        | ($m | map({key:(.tag|tostring), value:.}) | from_entries) as $by
        | if ($m | length) != ($order | length) then error("shard-merge")
          else [$order[] | $by[.]] end
    ' "$_v11mf_tmp"/sh*/out/measurements.json > "$_v11mf_out" 2>/dev/null || return 1
    return 0
}

# --------------------------------------------------------------- hooks
# Device-local ranking. The controller ships the subscribed snapshot; the pools
# must be built from what *this* device measures on its own network, so
# core/sample.sh probes every node in WORK and core/score.jq turns the rows into
# the ranked array build.jq consumes. OUT is created only on success; any
# failure removes it and the temporary probe tree and answers non-zero, which
# the engine records as failed/measure-failed.
platform_measure() { # WORK OUT
    _pmn_work=$1
    _pmn_out=$2
    [ -n "$_pmn_work" ] && [ -d "$_pmn_work" ] && [ ! -L "$_pmn_work" ] || return 1
    [ -n "$_pmn_out" ] || return 1
    _pmn_device=${V11_DEVICE_ID:-}
    [ -n "$_pmn_device" ] || return 1
    _pmn_jq=$(_v11_jq)
    # The health port is a device property: an explicit V11_HEALTH_PORT wins,
    # otherwise it is read from the device entry of the bundle; a missing or
    # malformed value refuses the measurement instead of guessing a port.
    _pmn_port=${V11_HEALTH_PORT:-}
    if [ -z "$_pmn_port" ]; then
        _pmn_port=$("$_pmn_jq" -er --arg id "$_pmn_device" '
            [.devices[]? | select(.id==$id) | .health_port]
            | select(length==1) | .[0]
            | select(type=="number" and .>=1 and .<=65535 and floor==.)' \
            "$_pmn_work/devices.json" 2>/dev/null) || return 1
    fi
    case $_pmn_port in ''|*[!0-9]*) return 1 ;; esac
    _pmn_sample=${V11_PKG_ROOT:-}/core/sample.sh
    _pmn_score=${V11_PKG_ROOT:-}/core/score.jq
    [ -f "$_pmn_sample" ] && [ ! -L "$_pmn_sample" ] || return 1
    [ -f "$_pmn_score" ] && [ ! -L "$_pmn_score" ] || return 1
    _pmn_state=${V11_STATE_DIR:-}
    [ -n "$_pmn_state" ] && [ -d "$_pmn_state" ] || return 1
    _pmn_tmp=$(mktemp -d "${PM_TMPROOT:-${TMPDIR:-/tmp}}/v11-measure.XXXXXXXX") || return 1
    rm -f -- "$_pmn_out" 2>/dev/null || :
    # Parallel shards are the package default; K=1 stays the original single
    # run. The shard count is bounded by 8 and never exceeds the node count.
    _pmn_shards=${V11_SAMPLE_SHARDS:-4}
    case $_pmn_shards in ''|*[!0-9]*) _pmn_shards=0 ;; esac
    [ "$_pmn_shards" -le 8 ] || _pmn_shards=0
    if [ "$_pmn_shards" -gt 1 ]; then
        _pmn_nodes=$("$_pmn_jq" -r '.nodes | length' \
            "$_pmn_work/snapshot.json" 2>/dev/null) || _pmn_nodes=
        case $_pmn_nodes in ''|*[!0-9]*) _pmn_nodes=0 ;; esac
        if [ "$_pmn_nodes" -le 1 ]; then
            _pmn_shards=1
        elif [ "$_pmn_shards" -gt "$_pmn_nodes" ]; then
            _pmn_shards=$_pmn_nodes
        fi
        # Each shard's window slice must hold its widest residue class; a
        # narrow configured window degrades to fewer shards (never to a
        # different port range) instead of failing every shard.
        _pmn_span=$(( ${SAMPLE_PORT_WINDOW_END:-0} - ${SAMPLE_PORT_WINDOW_START:-0} ))
        while [ "$_pmn_shards" -gt 1 ]; do
            _pmn_need=$(( (_pmn_nodes + _pmn_shards - 1) / _pmn_shards ))
            [ $(( _pmn_span / _pmn_shards )) -ge "$_pmn_need" ] && break
            _pmn_shards=$(( _pmn_shards - 1 ))
        done
    fi
    [ "$_pmn_shards" -ge 1 ] || { rm -rf -- "$_pmn_tmp" 2>/dev/null || :; return 1; }
    if [ "$_pmn_shards" -eq 1 ]; then
        if ! JQ=$_pmn_jq XRAY=${V11_XRAY_BIN:-xray} CURL=${V11_CURL_BIN:-curl} \
                PM_SAMPLE_BUDGET=${V11_SAMPLE_BUDGET:-3600} \
                SS=${V11_SS_BIN:-ss} \
                sh "$_pmn_sample" --inbox "$_pmn_work" --out "$_pmn_tmp/out" \
                --work "$_pmn_tmp/work" --device "$_pmn_device" \
                --health-port "$_pmn_port" --state "$_pmn_state" >/dev/null 2>&1 ||
            [ ! -f "$_pmn_tmp/out/measurements.json" ] ||
            ! "$_pmn_jq" -e -f "$_pmn_score" "$_pmn_tmp/out/measurements.json" \
                > "$_pmn_tmp/ranked" 2>/dev/null ||
            ! "$_pmn_jq" -e 'type == "array" and length > 0' \
                "$_pmn_tmp/ranked" >/dev/null 2>&1; then
            rm -rf -- "$_pmn_tmp" 2>/dev/null || :
            rm -f -- "$_pmn_out" 2>/dev/null || :
            return 1
        fi
    else
        _pmn_meas=$_pmn_tmp/merged.json
        if ! _v11_measure_fanout "$_pmn_work" "$_pmn_sample" "$_pmn_device" \
                "$_pmn_port" "$_pmn_shards" "$_pmn_tmp" "$_pmn_meas" ||
            ! "$_pmn_jq" -e -f "$_pmn_score" "$_pmn_meas" \
                > "$_pmn_tmp/ranked" 2>/dev/null ||
            ! "$_pmn_jq" -e 'type == "array" and length > 0' \
                "$_pmn_tmp/ranked" >/dev/null 2>&1; then
            rm -rf -- "$_pmn_tmp" 2>/dev/null || :
            rm -f -- "$_pmn_out" 2>/dev/null || :
            return 1
        fi
    fi
    if ! mv -f -- "$_pmn_tmp/ranked" "$_pmn_out" 2>/dev/null; then
        rm -f -- "$_pmn_out" 2>/dev/null || :
        rm -rf -- "$_pmn_tmp" 2>/dev/null || :
        return 1
    fi
    rm -rf -- "$_pmn_tmp" 2>/dev/null || :
    return 0
}

platform_materialize() { # WORK BASE PARAMS OUT
    _pm_work=$1
    _pm_base=$2
    _pm_out=$4
    [ -n "$_pm_work" ] && [ -d "$_pm_work" ] && [ ! -L "$_pm_work" ] || return 1
    [ -n "$_pm_base" ] && [ -f "$_pm_base" ] && [ ! -L "$_pm_base" ] || return 1
    [ -n "$_pm_out" ] || return 1
    for _pm_name in snapshot.json run.json rules.json devices.json; do
        [ -f "$_pm_work/$_pm_name" ] && [ ! -L "$_pm_work/$_pm_name" ] || return 1
    done
    _pm_build=${V11_PKG_ROOT:-}/core/build.jq
    [ -f "$_pm_build" ] && [ ! -L "$_pm_build" ] || return 1
    [ -n "${V11_XRAY_BIN:-}" ] || return 1
    # The engine exports the ranking it measured on this device. run.json is
    # never used here: it only summarises what the controller delivered.
    _pm_measurements=${V11_MEASUREMENTS:-}
    [ -n "$_pm_measurements" ] && [ -f "$_pm_measurements" ] &&
        [ ! -L "$_pm_measurements" ] || return 1
    _pm_jq=$(_v11_jq)
    "$_pm_jq" -e \
        --slurpfile snapshot "$_pm_work/snapshot.json" \
        --slurpfile measurements "$_pm_measurements" \
        --slurpfile rules "$_pm_work/rules.json" \
        --slurpfile devices "$_pm_work/devices.json" \
        -f "$_pm_build" "$_pm_base" > "$_pm_out" 2>/dev/null || {
        rm -f -- "$_pm_out"; return 1; }
    [ -s "$_pm_out" ] || { rm -f -- "$_pm_out"; return 1; }
    "$V11_XRAY_BIN" run -test -format=json -config "$_pm_out" >/dev/null 2>&1 || {
        rm -f -- "$_pm_out"; return 1; }
    return 0
}

platform_restart() { # GEN_DIR
    _pr_gen=$1
    _pr_cfg=$(_v11_gen_config "$_pr_gen")
    [ -f "$_pr_cfg" ] && [ ! -L "$_pr_cfg" ] || return 1
    _v11_write_target "$_pr_cfg" || return 1
    # An EnvironmentFile change is read on the next start/restart; daemon-reload
    # is only needed for unit files, and is harmless to repeat.
    _v11_systemctl daemon-reload >/dev/null 2>&1 || :
    if _v11_active; then
        _v11_systemctl restart "$(_v11_unit)" >/dev/null 2>&1 || return 1
    else
        _v11_systemctl start "$(_v11_unit)" >/dev/null 2>&1 || return 1
    fi
    _v11_wait_stable_pid || return 1
    _v11_record_service "$V11_PID" "$V11_STARTTIME" "$_pr_cfg"
    return 0
}

# Run-generation proof only: the same MainPID runs exactly this generation's
# config, owns the health listener, and its identity (pid + starttime) is
# unchanged from the first read to the last. The HTTP 204 belongs to
# platform_health; a 204 here would turn a fail-closed empty pool into a
# "verify failed" rollback instead of the documented degraded commit.
platform_verify() { # GEN_DIR
    _pv_gen=$1
    _pv_cfg=$(_v11_gen_config "$_pv_gen")
    [ -f "$_pv_cfg" ] && [ ! -L "$_pv_cfg" ] || return 1
    _pv_pid=$(_v11_mainpid) || return 1
    [ -n "$_pv_pid" ] && [ "$_pv_pid" -gt 0 ] 2>/dev/null || return 1
    _pv_st1=$(_v11_starttime "$_pv_pid") || return 1
    # argv must carry exactly this generation's config path.
    _v11_cmdline_has "$_pv_pid" "$_pv_cfg" || return 1
    _v11_config_ok "$_pv_gen" || return 1
    _pv_port=$(_v11_health_port "$_pv_gen") || return 1
    # A freshly restarted Xray needs a moment to bind; poll the owned
    # listener for up to V11_HEALTH_TIMEOUT seconds before failing.
    _pv_waited=0
    _pv_limit=${V11_HEALTH_TIMEOUT:-30}
    while ! _v11_listener_owned "$_pv_pid" "$_pv_port"; do
        [ "$_pv_waited" -lt "$_pv_limit" ] || return 1
        sleep 1
        _pv_waited=$((_pv_waited + 1))
        _pv_pid_chk=$(_v11_mainpid) || return 1
        [ "$_pv_pid_chk" = "$_pv_pid" ] || return 1
    done
    # Closure: after the file and socket checks the unit must still report the
    # same MainPID, and that pid must still carry the same start time. A restart
    # or pid reuse during the probe invalidates the whole proof.
    _pv_pid2=$(_v11_mainpid) || return 1
    [ "$_pv_pid2" = "$_pv_pid" ] || return 1
    _pv_st2=$(_v11_starttime "$_pv_pid2") || return 1
    [ "$_pv_st1" = "$_pv_st2" ] || return 1
    return 0
}

# Full health probe for the engine: the process still owns the listener, and
# this generation's own pool plan (config + persisted rules) decides the
# result. Exit 0 healthy; 2 only for a *provable* expected fail-closed empty
# pool (check-pools prints it as mode=blocked status=empty); any other failure
# - local probe unreachable, a populated pool without its own evidence, a
# wrong answer - is a real failure the engine rolls back.
#
# When V11_HEALTH_EVIDENCE names a directory (bin/apply.sh sets it; the guard
# path does not, so a read-only tick never writes), the pool status lines are
# kept in health-last.log for a degraded or failed run.
platform_health() { # GEN_DIR
    _ph_gen=$1
    _ph_cfg=$_ph_gen/config.json
    _ph_rules=$_ph_gen/rules.json
    [ -f "$_ph_cfg" ] && [ ! -L "$_ph_cfg" ] || return 1
    [ -f "$_ph_rules" ] && [ ! -L "$_ph_rules" ] || return 1
    _ph_port=$(_v11_health_port "$_ph_gen") || return 1
    _ph_pid=$(_v11_mainpid 2>/dev/null || :)
    case $_ph_pid in ''|0) return 1 ;; esac
    _v11_listener_owned "$_ph_pid" "$_ph_port" || return 1
    _ph_health=${V11_PKG_ROOT:-}/platform/linux/health.sh
    [ -n "${V11_PKG_ROOT:-}" ] && [ -f "$_ph_health" ] && [ ! -L "$_ph_health" ] || return 1
    [ -n "${V11_TIMEOUT_BIN:-}" ] || return 1
    _ph_rc=0
    if [ -n "${V11_HEALTH_EVIDENCE:-}" ] && [ -d "${V11_HEALTH_EVIDENCE}" ]; then
        _ph_tmp=$V11_HEALTH_EVIDENCE/.health.tmp-$$
        "$V11_TIMEOUT_BIN" -k 5s "${V11_HEALTH_TIMEOUT:-30}" sh "$_ph_health" \
            "$_ph_cfg" "$_ph_rules" "$_ph_port" > "$_ph_tmp" 2>/dev/null || _ph_rc=$?
        if [ "$_ph_rc" -eq 0 ]; then
            rm -f -- "$_ph_tmp" "$V11_HEALTH_EVIDENCE/health-last.log"
        else
            chmod 600 -- "$_ph_tmp" 2>/dev/null || :
            mv -f -- "$_ph_tmp" "$V11_HEALTH_EVIDENCE/health-last.log" 2>/dev/null ||
                rm -f -- "$_ph_tmp"
            cat -- "$V11_HEALTH_EVIDENCE/health-last.log" >&2 2>/dev/null || :
        fi
    else
        "$V11_TIMEOUT_BIN" -k 5s "${V11_HEALTH_TIMEOUT:-30}" sh "$_ph_health" \
            "$_ph_cfg" "$_ph_rules" "$_ph_port" >/dev/null 2>&1 || _ph_rc=$?
    fi
    return "$_ph_rc"
}

# Read-only probe used by the guard/status path: no writes, no restart, no
# state change. Returns 0 only on a 204 through the health inbound.
platform_healthy() { # GEN_DIR
    _gh_port=$(_v11_health_port "$1") || return 1
    _v11_probe_204 "$_gh_port"
}

platform_stop() { # GEN_DIR
    _ps_gen=$1
    _v11_systemctl stop "$(_v11_unit)" >/dev/null 2>&1 || return 1
    # Confirm the unit really went down: inactive and no MainPID. A stop that
    # cannot be confirmed must not be reported as a safe stop.
    if _v11_active; then return 1; fi
    _ps_pid=$(_v11_mainpid 2>/dev/null || printf 0)
    case $_ps_pid in ''|0) return 0 ;; *) return 1 ;; esac
}
