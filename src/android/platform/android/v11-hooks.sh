#!/system/bin/sh
# Android platform hooks for the v1.1 transaction engine (design v6 section 2.5,
# v7 items 2/8; stage B).
#
# Sourced by core/apply-v11.sh through --hooks. The engine calls these with the
# transaction lock held and through pm_run_hook, so the lock descriptor is
# already closed in this process tree. This file defines functions only; it
# never runs a transaction on its own.
#
# Data plane: every path that may run `ensure` (platform_restart, and
# platform_guard on a locked tick) passes exactly one gate,
# _v11_fw_ensure_gate:
#   * no ensure while any transaction scene object (pending.json, claim.json)
#     is open unless that object names this run's attempt (V11_TXN_ATTEMPT);
#   * without a plane marker the live rules must still match the recorded
#     pre-install baseline (platform/android/firewall-baseline.sh). There is no
#     configuration opt-out: an unbaselined takeover is refused outright;
#   * with a plane marker the marker itself must still validate (schema=2, the
#     three digests present, the capture and the baseline hashing to what it
#     recorded, and the managed-chain digest recomputing to what it recorded),
#     and the live rules must not have drifted outside the chains this package
#     builds.
# Anything else is an attention note and no rule or process is touched. restart
# then runs platform/android/firewall.sh ensure before Xray may start (a failed
# or unproven ensure keeps Xray stopped; restart answers exit 3 because the
# running generation was never touched, and the engine settles the attempt as
# "not switched" instead of restarting the previous generation).
# platform_stop never touches the rules: the plane is static and removal is
# uninstall's job.
#
# The caller (bin/apply.sh, platform/android/guard.sh) exports:
#   V11_PKG_ROOT        installed package root (holds core/build.jq)
#   V11_STATE_DIR       private state root
#   V11_XRAY_BIN        Xray executable ("xray run -config FILE")
#   V11_BUSYBOX_BIN     BusyBox used for every helper applet
#   V11_SYSTEM_BIN      /system/bin (curl lives here)
#   V11_CURL_BIN        curl binary used for the 204 probe
#   V11_JQ_BIN          jq binary (the engine also exports JQ_BIN)
#   V11_HEALTH_URL      URL probed for its HTTP status (default gstatic 204)
#   V11_HEALTH_TIMEOUT  seconds for one health probe (default 30)
#   V11_HEALTH_EXTERNAL_EVERY
#                       seconds between external 204 probes on the guard tick
#                       (default 300; 0 = every tick). Failures back off 60,
#                       120, 300 s; success or a generation change resets it.
#   V11_HEALTH_SAMPLE   "1" makes platform_health honour that schedule. Only the
#                       recurring guard tick sets it: a transaction always probes
#                       fresh, because there the answer decides applied vs
#                       applied-degraded.
#   V11_GUARD_MANAGED_EVERY
#                       run the non-gating drift diagnostic every N guard ticks
#                       (default 10; 1 = every tick)
#   V11_SERVICE_STAT    pid/starttime/config record written by restart
#   V11_LOG_DIR         package log directory (Xray stdout/stderr)
#   V11_START_TIMEOUT   seconds to wait for a stable new pid (default 30)
#
# Run-generation proof (platform_verify): the pid recorded by restart is alive
# with the same starttime, its cmdline is exactly "<xray> run -config <gen>",
# that config hashes to meta.json and is mode 0400 root-owned, and the health
# port is a LISTEN socket in the pid's own network namespace whose inode is one
# of the pid's descriptors (/proc/<pid>/net/tcp{,6} + /proc/<pid>/fd). A 204
# alone never substitutes for that proof; the HTTP probe belongs to
# platform_health so a fail-closed empty pool commits as applied-degraded.

_v11_bb() { "$V11_BUSYBOX_BIN" "$@"; }
_v11_jq() {
    if [ -n "${JQ_BIN:-}" ]; then printf '%s\n' "$JQ_BIN"
    else printf '%s\n' "${V11_JQ_BIN:-jq}"; fi
}
_v11_now() { _v11_bb date -u +%Y-%m-%dT%H:%M:%SZ; }
_v11_gen_config() { printf '%s/config.json\n' "$1"; }
_v11_gen_meta() { printf '%s/meta.json\n' "$1"; }

_v11_stat_file() { printf '%s\n' "${V11_SERVICE_STAT:-}"; }

_v11_stat_field() { # FIELD
    _vsf_file=$(_v11_stat_file)
    [ -n "$_vsf_file" ] && [ -f "$_vsf_file" ] && [ ! -L "$_vsf_file" ] || return 1
    _vsf_val=$(_v11_bb sed -n "s/^$1=//p" "$_vsf_file" 2>/dev/null | _v11_bb sed -n '1p') || return 1
    [ -n "$_vsf_val" ] || return 1
    printf '%s\n' "$_vsf_val"
}

# starttime (field 22) from /proc/PID/stat; comm may contain spaces/parentheses.
_v11_starttime() {
    _vst_pid=$1
    [ -r "/proc/$_vst_pid/stat" ] || return 1
    _vst_rest=$(_v11_bb sed -e 's/^.*) //' "/proc/$_vst_pid/stat" 2>/dev/null) || return 1
    _vst_val=$(printf '%s\n' "$_vst_rest" | _v11_bb awk '{print $20}')
    case $_vst_val in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_vst_val"
}

# Exact argv equality: "<xray> run -config <config>" and nothing else. A
# substring test would accept a sibling generation path that shares a prefix.
_v11_cmdline_exact() {
    _vce_pid=$1
    _vce_bin=$2
    _vce_cfg=$3
    [ -r "/proc/$_vce_pid/cmdline" ] || return 1
    _v11_bb tr '\000' '\n' < "/proc/$_vce_pid/cmdline" 2>/dev/null |
        _v11_bb awk -v b="$_vce_bin" -v c="$_vce_cfg" '
            { a[NR]=$0 }
            END {
                if (NR != 4 || a[1] != b || a[2] != "run" || a[3] != "-config" || a[4] != c) exit 1
            }'
}

# Committed generation bytes: sha256 == meta.json, mode 0400, root owned.
_v11_config_ok() {
    _vco_gen=$1
    _vco_cfg=$(_v11_gen_config "$_vco_gen")
    _vco_meta=$(_v11_gen_meta "$_vco_gen")
    [ -f "$_vco_cfg" ] && [ ! -L "$_vco_cfg" ] || return 1
    [ -f "$_vco_meta" ] && [ ! -L "$_vco_meta" ] || return 1
    _vco_want=$("$(_v11_jq)" -er '.config_sha256' "$_vco_meta" 2>/dev/null) || return 1
    case $_vco_want in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_vco_want}" -eq 64 ] || return 1
    _vco_got=$(_v11_bb sha256sum < "$_vco_cfg" 2>/dev/null) || return 1
    [ "${_vco_got%% *}" = "$_vco_want" ] || return 1
    [ "$(_v11_bb stat -c '%a' -- "$_vco_cfg" 2>/dev/null)" = 400 ] || return 1
    [ "$(_v11_bb stat -c '%u' -- "$_vco_cfg" 2>/dev/null)" = 0 ] || return 1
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

# Listener ownership: PORT is a LISTEN socket in PID's network namespace whose
# socket inode is one of PID's own descriptors. /proc/<pid>/net/tcp is that
# process's namespace view, so a match elsewhere cannot prove this process.
_v11_listener_owned() {
    _vlo_pid=$1
    _vlo_port=$2
    case $_vlo_port in ''|*[!0-9]*) return 1 ;; esac
    _vlo_hex=$(_v11_bb printf '%04X' "$_vlo_port" 2>/dev/null) || return 1
    _vlo_inodes=
    for _vlo_tbl in "/proc/$_vlo_pid/net/tcp" "/proc/$_vlo_pid/net/tcp6"; do
        [ -r "$_vlo_tbl" ] || continue
        _vlo_found=$(_v11_bb awk -v p="$_vlo_hex" '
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
            _vlo_target=$(_v11_bb readlink -- "$_vlo_fd" 2>/dev/null) || continue
            [ "$_vlo_target" = "socket:[$_vlo_ino]" ] && return 0
        done
    done
    return 1
}

# HTTP status through the generation's socks health inbound, on stdout.
_v11_probe_status() {
    _vps_port=$1
    _vps_curl=${V11_CURL_BIN:-${V11_SYSTEM_BIN:-}/curl}
    [ -n "$_vps_curl" ] && [ -x "$_vps_curl" ] || return 1
    _vps_url=${V11_HEALTH_URL:-https://www.gstatic.com/generate_204}
    "$_vps_curl" -sS -o /dev/null -w '%{http_code}' \
        --max-time "${V11_HEALTH_TIMEOUT:-30}" \
        --socks5-hostname "127.0.0.1:$_vps_port" "$_vps_url" 2>/dev/null
}

_v11_probe_204() { # PORT
    _vp2_code=$(_v11_probe_status "$1") || return 1
    [ "$_vp2_code" = 204 ]
}

# Record the pid/starttime/config of the process this hook started. Atomic
# replace, 0600: a half-written file would make verify read a partial record.
_v11_write_stat() { # PID STARTTIME CONFIG
    _vws_file=$(_v11_stat_file)
    [ -n "$_vws_file" ] || return 1
    _vws_dir=${_vws_file%/*}
    [ -d "$_vws_dir" ] && [ ! -L "$_vws_dir" ] || return 1
    _vws_tmp=$(_v11_bb mktemp "$_vws_dir/.xray-stat.XXXXXXXX") || return 1
    if ! printf 'pid=%s\nstarttime=%s\nconfig=%s\nat=%s\n' \
            "$1" "$2" "$3" "$(_v11_now)" > "$_vws_tmp" 2>/dev/null ||
        ! _v11_bb chmod 600 -- "$_vws_tmp" ||
        ! _v11_bb chown 0:0 "$_vws_tmp" ||
        ! _v11_bb mv -fT -- "$_vws_tmp" "$_vws_file"; then
        _v11_bb rm -f -- "$_vws_tmp"
        return 1
    fi
    return 0
}

_v11_clear_stat() {
    _vcs_file=$(_v11_stat_file)
    [ -n "$_vcs_file" ] || return 0
    _v11_bb rm -f -- "$_vcs_file" 2>/dev/null || :
    return 0
}

# True when the config path in STAT is a package generation (or the base). Only
# a process started by this package may be signalled.
_v11_package_config() { # CONFIG
    case $1 in
        "${V11_STATE_DIR:-}"/generations/*/config.json|"${V11_STATE_DIR:-}"/base-config.json) return 0 ;;
    esac
    return 1
}

# Stop the process recorded by restart, if it is (still) exactly that process.
# Signals only after the pid+starttime+argv identity proves it is ours.
# Signal only the process we started, never a reused pid.
_v11_stop_pid() { # PID STARTTIME
    _sp_pid=$1
    _sp_start=$2
    case $_sp_pid in ''|*[!0-9]*) return 0 ;; esac
    [ -d "/proc/$_sp_pid" ] || return 0
    [ "$(_v11_starttime "$_sp_pid" 2>/dev/null)" = "$_sp_start" ] || return 0
    _v11_bb kill -TERM "$_sp_pid" 2>/dev/null || :
    _v11_bb kill -KILL "$_sp_pid" 2>/dev/null || :
    return 0
}

_v11_stop_owned() {
    # The external-probe record describes the process this call is about to
    # replace or stop; the next tick must measure the new one.
    _v11_health_cache_drop
    _vso_file=$(_v11_stat_file)
    [ -n "$_vso_file" ] && [ -f "$_vso_file" ] || return 0
    _vso_pid=$(_v11_stat_field pid 2>/dev/null) || _vso_pid=
    _vso_start=$(_v11_stat_field starttime 2>/dev/null) || _vso_start=
    _vso_cfg=$(_v11_stat_field config 2>/dev/null) || _vso_cfg=
    case $_vso_pid in ''|*[!0-9]*) _v11_clear_stat; return 0 ;; esac
    case $_vso_start in ''|*[!0-9]*) _v11_clear_stat; return 0 ;; esac
    _v11_package_config "$_vso_cfg" || { _v11_clear_stat; return 0; }
    if [ ! -d "/proc/$_vso_pid" ] ||
        [ "$(_v11_starttime "$_vso_pid" 2>/dev/null)" != "$_vso_start" ] ||
        ! _v11_cmdline_exact "$_vso_pid" "$V11_XRAY_BIN" "$_vso_cfg"; then
        # The recorded process is gone or its pid was reused: nothing of ours
        # is left to signal, and the stale record must not authorize a kill.
        _v11_clear_stat
        return 0
    fi
    _v11_bb kill -TERM "$_vso_pid" 2>/dev/null || :
    _vso_n=0
    while [ "$_vso_n" -lt 10 ]; do
        [ -d "/proc/$_vso_pid" ] || { _v11_clear_stat; return 0; }
        [ "$(_v11_starttime "$_vso_pid" 2>/dev/null)" = "$_vso_start" ] || {
            _v11_clear_stat; return 0; }
        _vso_n=$((_vso_n + 1))
        _v11_bb sleep 1
    done
    _v11_bb kill -KILL "$_vso_pid" 2>/dev/null || :
    _vso_n=0
    while [ "$_vso_n" -lt 5 ]; do
        if [ ! -d "/proc/$_vso_pid" ] ||
            [ "$(_v11_starttime "$_vso_pid" 2>/dev/null)" != "$_vso_start" ]; then
            _v11_clear_stat
            return 0
        fi
        _vso_n=$((_vso_n + 1))
        _v11_bb sleep 1
    done
    return 1
}

# ----------------------------------------------------------- data plane
# The transparent capture plane is platform/android/firewall.sh, next to this
# file. It is a static, idempotent rule set driven by config/android.conf, so
# the engine never has to know about iptables: a generation only starts once
# `ensure` succeeds, and the locked guard tick repairs drift.
_v11_fw() { # ARGS...
    _vf_fw=${V11_PKG_ROOT:-}/platform/android/firewall.sh
    [ -n "${V11_PKG_ROOT:-}" ] || return 1
    [ -f "$_vf_fw" ] && [ ! -L "$_vf_fw" ] || return 1
    "$V11_BUSYBOX_BIN" sh "$_vf_fw" "$@"
}

# Healthy plane: `FW ok`, with or without the recorded-IPv6 parenthetical.
_v11_fw_ok() {
    _vfo_out=$(_v11_fw status 2>/dev/null) || return 1
    case $_vfo_out in
        'FW ok'*) return 0 ;;
    esac
    return 1
}

# Read-only baseline tool. It is invoked with the package's own configuration so
# the tool paths and the mark/table it records are exactly the ones the plane
# would use; nothing here writes kernel state.
_v11_fw_baseline() { # ARGS...
    _vfb_tool=${V11_PKG_ROOT:-}/platform/android/firewall-baseline.sh
    _vfb_conf=${V11_PKG_ROOT:-}/config/android.conf
    [ -n "${V11_PKG_ROOT:-}" ] || return 1
    [ -f "$_vfb_tool" ] && [ ! -L "$_vfb_tool" ] || return 1
    [ -f "$_vfb_conf" ] && [ ! -L "$_vfb_conf" ] || return 1
    "$V11_BUSYBOX_BIN" sh "$_vfb_tool" --config "$_vfb_conf" "$@"
}

# The plane marker is the ownership proof (state/firewall-plane). It is
# written by platform/android/firewall.sh once a build completed, and it also
# records what that build looked like: the digest of the capture taken right
# after it (state/firewall-plane-baseline.json), the digest of the managed
# chains inside that capture, and the digest of the pre-install takeover
# baseline it was authorised by.
_v11_plane_file() {
    [ -n "${V11_STATE_DIR:-}" ] || return 1
    printf '%s\n' "$V11_STATE_DIR/firewall-plane"
}

_v11_plane_owned() {
    _vpo_file=$(_v11_plane_file) || return 1
    [ -f "$_vpo_file" ] && [ ! -L "$_vpo_file" ]
}

# FIELD=value from the marker; non-zero when the marker or the field is absent.
_v11_plane_field() { # FIELD
    _vpf_file=$(_v11_plane_file) || return 1
    [ -f "$_vpf_file" ] && [ ! -L "$_vpf_file" ] || return 1
    _vpf_val=$(_v11_bb sed -n "s/^$1=//p" "$_vpf_file" 2>/dev/null | _v11_bb sed -n '1p') || return 1
    [ -n "$_vpf_val" ] || return 1
    printf '%s\n' "$_vpf_val"
}

_v11_file_sha256() { # PATH
    _vfh_path=$1
    [ -f "$_vfh_path" ] && [ ! -L "$_vfh_path" ] || return 1
    _vfh_out=$(_v11_bb sha256sum < "$_vfh_path" 2>/dev/null) || return 1
    printf '%s\n' "${_vfh_out%% *}"
}

# One precondition for every path that may run `ensure` (platform_restart and
# the guard tick), answered before a single rule or process is touched:
#   * a transaction scene (pending.json / claim.json) is open: the plane belongs
#     to that attempt. Every scene object present must name this run's attempt.
#     The engine exports V11_TXN_ATTEMPT with its own attempt id, and nothing
#     else ever sets it, so a guard tick or a stale scene is refused with a
#     note. Checking only the first object found would let a foreign claim hide
#     behind our own pending.json (or the reverse), so each one is compared.
#   * no plane marker: this package does not own the plane yet, so the live
#     rules must still be the ones captured before it was installed. A missing
#     or drifting baseline is always a refusal: there is deliberately no
#     configuration opt-out (FW_BASELINE_REQUIRED is kept as a parsed key but
#     no longer relaxes the gate), because an unbaselined takeover is exactly
#     the case the gate exists for.
# The attention key names the reason, and the caller keeps Xray stopped or
# leaves the plane alone: fail closed, no rule change.
_v11_fw_precondition() {
    _vfp_state=${V11_STATE_DIR:-}
    [ -n "$_vfp_state" ] && [ -d "$_vfp_state" ] && [ ! -L "$_vfp_state" ] || return 1
    for _vfp_obj in pending.json claim.json; do
        if [ ! -e "$_vfp_state/$_vfp_obj" ] &&
            [ ! -L "$_vfp_state/$_vfp_obj" ]; then
            continue
        fi
        _vfp_att=$("$(_v11_jq)" -er '.attempt // empty' \
            "$_vfp_state/$_vfp_obj" 2>/dev/null) || _vfp_att=
        if [ -z "$_vfp_att" ] || [ "$_vfp_att" != "${V11_TXN_ATTEMPT:-}" ]; then
            _v11_attention firewall-transaction-open
            _v11_fw_log "$_vfp_obj is open and not owned by this run; leaving the plane alone"
            return 1
        fi
    done
    if _v11_plane_owned; then return 0; fi
    _vfp_base=$_vfp_state/firewall-baseline.json
    if [ ! -f "$_vfp_base" ] || [ -L "$_vfp_base" ]; then
        _v11_attention firewall-baseline-missing
        _v11_fw_log 'baseline required but missing; refusing to take over the plane'
        return 1
    fi
    _v11_fw_baseline --check "$_vfp_base" >/dev/null 2>&1
    case $? in
        0) return 0 ;;
        1)
            _v11_attention firewall-baseline-drift
            _v11_fw_log 'live rules differ from the recorded baseline; refusing to take over the plane'
            return 1 ;;
        *)
            _v11_attention firewall-probe-failed
            _v11_fw_log 'live rules could not be read; refusing to take over the plane'
            return 1 ;;
    esac
}

# The marker layout platform/android/firewall.sh writes and the only one this
# gate trusts. A marker of another schema describes a different package.
_V11_PLANE_SCHEMA=2

# Exactly one lowercase sha256 digest.
_v11_digest_ok() {
    case ${1:-} in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#1}" -eq 64 ]
}

# The marker is the ownership proof *and* the record of what the build looked
# like. Re-read in full by every ensure path, because a repair started from a
# stale, truncated or hand-edited marker would rebuild the plane from a record
# nobody measured:
#   * schema=2, a plane name, and baseline_sha256 / plane_sha256 / chains_sha256
#     all present as 64 hex characters (an empty digest proves nothing);
#   * plane_sha256 is the current digest of state/firewall-plane-baseline.json;
#   * baseline_sha256 is the current digest of state/firewall-baseline.json;
#   * chains_sha256 recomputes from that capture over the managed chains only
#     (platform/android/firewall-baseline.sh --managed-digest, the same filter
#     the build used), so a capture whose managed chains were edited in place
#     is caught even when its own bytes still hash to plane_sha256.
# One attention key per refusal reason; the caller changes no rule.
_v11_plane_marker_ok() {
    _vmo_file=$(_v11_plane_file) || { _v11_attention firewall-plane-unverified; return 1; }
    [ -f "$_vmo_file" ] && [ ! -L "$_vmo_file" ] ||
        { _v11_attention firewall-plane-unverified; return 1; }
    _vmo_schema=$(_v11_plane_field schema) || _vmo_schema=
    if [ "$_vmo_schema" != "$_V11_PLANE_SCHEMA" ]; then
        _v11_attention firewall-plane-unverified
        return 1
    fi
    _vmo_plane=$(_v11_plane_field plane) || _vmo_plane=
    _vmo_ref_sha=$(_v11_plane_field plane_sha256) || _vmo_ref_sha=
    _vmo_chain_sha=$(_v11_plane_field chains_sha256) || _vmo_chain_sha=
    _vmo_base_sha=$(_v11_plane_field baseline_sha256) || _vmo_base_sha=
    if [ -z "$_vmo_plane" ] || ! _v11_digest_ok "$_vmo_ref_sha" ||
        ! _v11_digest_ok "$_vmo_chain_sha" || ! _v11_digest_ok "$_vmo_base_sha"; then
        _v11_attention firewall-plane-unverified
        return 1
    fi
    _vmo_ref=${V11_STATE_DIR:-}/firewall-plane-baseline.json
    if [ ! -f "$_vmo_ref" ] || [ -L "$_vmo_ref" ]; then
        _v11_attention firewall-plane-reference-missing
        return 1
    fi
    if [ "$(_v11_file_sha256 "$_vmo_ref")" != "$_vmo_ref_sha" ]; then
        _v11_attention firewall-plane-reference-changed
        return 1
    fi
    if [ "$(_v11_file_sha256 "${V11_STATE_DIR:-}/firewall-baseline.json")" != "$_vmo_base_sha" ]; then
        _v11_attention firewall-baseline-changed
        return 1
    fi
    _vmo_got=$(_v11_fw_baseline --managed-digest "$_vmo_ref" 2>/dev/null) || _vmo_got=
    if [ "$_vmo_got" != "$_vmo_chain_sha" ]; then
        _v11_attention firewall-plane-chains-mismatch
        return 1
    fi
    return 0
}

# Guard-side gate of a plane this package owns, with the marker already
# validated.
#
# The hot path may only be refused for drift of the objects this package itself
# built (platform/android/firewall-baseline.sh --check-owned): its five chains,
# its five entry jumps, every ip rule below the plane's priority, its routing
# rule, the route set of its table, the two sysctls, the exemption set and the
# IPv6 state. Everything else on the device - netd/vendor chains, ip rules of a
# higher priority, other tables, a foreign chain an entry rule also jumps to -
# is somebody else's business: a vendor update that appends a rule must not
# freeze the device into a rollback loop. Those changes are still reported, but
# only as a diagnostic line in firewall.log.
#
# The takeover path is unchanged and stays strict: `--check` still compares the
# whole capture before this package owns the plane, and `--check-managed` is
# still the classifier the build/install tools use.
#
# Cost: one capture per tick. The owned verdict is computed from one reading of
# the kernel, and the managed classification (which never gates) reuses those
# bytes through --capture-out/--live; it is also sampled by the guard tick
# (GUARD_MANAGED_EVERY) because an outside change is only a log line.
#
# What "owned" relies on: the entry jump is the first rule of its chain; no ip
# rule of a lower priority than the plane's changed (such a rule can end
# routing before our lookup); our RPDB rule is the only one at the configured
# priority and its text is exactly `from all fwmark <mark> lookup <table>` (so
# nothing else shadows the fwmark lookup); and the route set of the dedicated
# table is exactly the recorded one and keeps a terminating `local default dev
# lo` without a `throw` (so no more specific route or throw can divert captured
# traffic). Those are compared exactly; a change there refuses the repair. This
# verdict covers only the capture plane's own routing/marking/capture
# invariants: it does not claim the rest of the device's firewall semantics are
# unchanged (a RETURN from one of our chains, a later rule in the same hook
# chain, another table or another hook can still act on traffic).
# 0 = repair allowed; non-zero = do not ensure (attention already written).
_v11_plane_drift_managed() {
    # Cold boot: the kernel keeps no iptables/ip rules across a reboot while the
    # marker file survives in /data. An absent plane is not "someone else moved
    # it" — without this the gate would refuse the very rebuild the tick needs,
    # and the device would stay without a proxy after every reboot.
    # Only a tool that *positively* reports the chain missing counts as absent;
    # a read error is "unknown" and keeps the normal, refusing path.
    _pdm_ipt=$V11_SYSTEM_BIN/iptables
    _pdm_ip6=$V11_SYSTEM_BIN/ip6tables
    _pdm_absent() { # TOOL TABLE CHAIN
        # Only a failing tool whose message says the chain is missing counts.
        # A successful listing means the chain exists; any other failure is an
        # unreadable plane and must not be mistaken for a cold boot.
        _pda_out=$("$1" -t "$2" -S "$3" 2>&1) && return 1
        case $_pda_out in
            *'No chain/target/match'*|*'does not exist'*|*'no such'*) return 0 ;;
            *) return 1 ;;
        esac
    }
    if [ -x "$_pdm_ipt" ] && [ -x "$_pdm_ip6" ] &&
        _pdm_absent "$_pdm_ipt" nat PH_BG_NAT &&
        _pdm_absent "$_pdm_ipt" mangle PH_BG_OUT &&
        _pdm_absent "$_pdm_ip6" mangle PH_BG_OUT; then
        _v11_fw_log 'capture plane absent (cold boot); rebuild allowed'
        return 0
    fi
    _vdm_ref=${V11_STATE_DIR:-}/firewall-plane-baseline.json
    # One capture per tick. `--check-owned` has to read the kernel anyway to
    # judge the plane, so it publishes the bytes it judged (`--capture-out`) and
    # the diagnostic classifier below re-reads that file (`--live`) instead of
    # walking every vendor chain a second time. The verdict that gates a repair
    # is still this package's own objects, measured live on every tick.
    _vdm_cap=
    if [ -n "${TMPDIR:-}" ] && [ -d "${TMPDIR:-}" ] && [ ! -L "${TMPDIR:-}" ]; then
        _vdm_cap=$(_v11_bb mktemp "${TMPDIR%/}/fw-guard-live.XXXXXXXX" 2>/dev/null) || _vdm_cap=
    fi
    if [ -n "$_vdm_cap" ]; then
        _v11_fw_baseline --check-owned "$_vdm_ref" --capture-out "$_vdm_cap" \
            >/dev/null 2>&1
    else
        _v11_fw_baseline --check-owned "$_vdm_ref" >/dev/null 2>&1
    fi
    _vdm_rc=$?
    case $_vdm_rc in
        0)
            # Allowed. Re-run the classifier only to put a diagnostic line in
            # firewall.log when something outside the plane differs; its verdict
            # is not consulted, because an outside change is not a reason to
            # refuse a switch. An unchanged diagnostic is not appended again, so
            # a device with constant netd churn does not flood the log at the
            # tick cadence. This classifier is the non-gating half, so the guard
            # tick samples it (see _v11_guard_sample); the gating comparison
            # above ran on this tick either way.
            if [ "${_V11_GUARD_SAMPLE:-yes}" = yes ]; then
                if [ -n "$_vdm_cap" ]; then
                    _vdm_diag=$(_v11_fw_baseline --check-managed "$_vdm_ref" \
                        --live "$_vdm_cap" 2>/dev/null) || :
                else
                    _vdm_diag=$(_v11_fw_baseline --check-managed "$_vdm_ref" 2>/dev/null) || :
                fi
                case $_vdm_diag in
                    *'managed-drift: outside'*)
                        _vdm_first=$(printf '%s\n' "$_vdm_diag" |
                            _v11_bb sed -n 's/^- //p' | _v11_bb sed -n '1p') || _vdm_first=
                        _vdm_msg="drift outside the managed chains (not gating): ${_vdm_first:-unreported}"
                        _vdm_last=
                        [ -n "${V11_LOG_DIR:-}" ] && [ -f "$V11_LOG_DIR/firewall.log" ] &&
                            _vdm_last=$(_v11_bb tail -n 1 "$V11_LOG_DIR/firewall.log" 2>/dev/null) || :
                        case $_vdm_last in
                            *"$_vdm_msg") ;;
                            *) _v11_fw_log "$_vdm_msg" ;;
                        esac
                        ;;
                esac
            fi
            [ -n "$_vdm_cap" ] && _v11_bb rm -f -- "$_vdm_cap" 2>/dev/null
            return 0 ;;
        1)
            [ -n "$_vdm_cap" ] && _v11_bb rm -f -- "$_vdm_cap" 2>/dev/null
            _v11_fw_log 'drift inside the resources this package built; plane left alone'
            _v11_attention firewall-owned-drift
            return 1 ;;
        *)
            [ -n "$_vdm_cap" ] && _v11_bb rm -f -- "$_vdm_cap" 2>/dev/null
            _v11_attention firewall-probe-failed
            return 1 ;;
    esac
}

# The single gate of every `ensure`: scene ownership, then either the takeover
# baseline (no plane yet) or the full marker validation plus the live drift
# classification (plane owned). platform_restart, the guard tick and the
# guard-repair restart all go through it, so a drift the guard refused can never
# be repaired by the other entry point.
_v11_fw_ensure_gate() {
    _v11_fw_precondition || return 1
    _v11_plane_owned || return 0
    if ! _v11_plane_marker_ok; then
        _v11_fw_log 'plane marker does not validate; leaving the plane alone'
        return 1
    fi
    _v11_plane_drift_managed || return 1
    return 0
}

# Durable note in state/attention: same file and key format the engine uses
# (pm_note), deduplicated by key and appended as one line so a guard tick can
# record a failed repair without a read-modify-write.
_v11_attention() { # KEY
    _va_key=$1
    _va_dir=${V11_STATE_DIR:-}
    [ -n "$_va_dir" ] && [ -d "$_va_dir" ] && [ ! -L "$_va_dir" ] || return 0
    _va_file=$_va_dir/attention
    if [ -e "$_va_file" ] || [ -L "$_va_file" ]; then
        [ -f "$_va_file" ] && [ ! -L "$_va_file" ] || return 0
        _v11_bb awk -F '	' -v k="$_va_key" '$2==k{found=1} END{exit !found}' \
            "$_va_file" 2>/dev/null && return 0
    fi
    printf '%s\t%s\n' "$(_v11_now)" "$_va_key" >> "$_va_file" 2>/dev/null || :
    return 0
}

# Operator-visible line in the package log; never affects the verdict.
_v11_fw_log() { # MESSAGE
    _vfl_dir=${V11_LOG_DIR:-}
    case $_vfl_dir in ''|/dev/null) return 0 ;; esac
    [ -d "$_vfl_dir" ] || return 0
    printf '%s firewall: %s\n' "$(_v11_now)" "$1" \
        >> "$_vfl_dir/firewall.log" 2>/dev/null || :
    return 0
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
        _v11_bb mkdir -p -- "$_v11mf_sh/state" || return 1
        _v11_bb chmod 700 -- "$_v11mf_sh" "$_v11mf_sh/state" || return 1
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
            "${ANDROID_SH:-sh}" "$_v11mf_sample" --inbox "$_v11mf_work" \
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
    # The health port is package/device configuration: an explicit
    # V11_HEALTH_PORT wins, otherwise the device entry of the bundle is read.
    # A missing or malformed value refuses the measurement instead of guessing.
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
    _pmn_tmp=$(_v11_bb mktemp -d "${TMPDIR:-$_pmn_state}/v11-measure.XXXXXXXX") || return 1
    _v11_bb rm -f -- "$_pmn_out" 2>/dev/null || :
    # PM_SAMPLE_BUDGET bounds the whole batch (wall-clock, shards in parallel)
    # so a snapshot full of dead nodes cannot hold the window open forever.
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
    [ "$_pmn_shards" -ge 1 ] || { _v11_bb rm -rf -- "$_pmn_tmp" 2>/dev/null || :; return 1; }
    if [ "$_pmn_shards" -eq 1 ]; then
        if ! JQ=$_pmn_jq XRAY=${V11_XRAY_BIN:-xray} CURL=${V11_CURL_BIN:-curl} \
                PM_SAMPLE_BUDGET=${V11_SAMPLE_BUDGET:-3600} \
                "${ANDROID_SH:-sh}" "$_pmn_sample" --inbox "$_pmn_work" \
                --out "$_pmn_tmp/out" --work "$_pmn_tmp/work" \
                --device "$_pmn_device" --health-port "$_pmn_port" \
                --state "$_pmn_state" >/dev/null 2>&1 ||
            [ ! -f "$_pmn_tmp/out/measurements.json" ] ||
            ! "$_pmn_jq" -e -f "$_pmn_score" "$_pmn_tmp/out/measurements.json" \
                > "$_pmn_tmp/ranked" 2>/dev/null ||
            ! "$_pmn_jq" -e 'type == "array" and length > 0' \
                "$_pmn_tmp/ranked" >/dev/null 2>&1; then
            _v11_bb rm -rf -- "$_pmn_tmp" 2>/dev/null || :
            _v11_bb rm -f -- "$_pmn_out" 2>/dev/null || :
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
            _v11_bb rm -rf -- "$_pmn_tmp" 2>/dev/null || :
            _v11_bb rm -f -- "$_pmn_out" 2>/dev/null || :
            return 1
        fi
    fi
    if ! _v11_bb mv -f -- "$_pmn_tmp/ranked" "$_pmn_out" 2>/dev/null; then
        _v11_bb rm -f -- "$_pmn_out" 2>/dev/null || :
        _v11_bb rm -rf -- "$_pmn_tmp" 2>/dev/null || :
        return 1
    fi
    _v11_bb rm -rf -- "$_pmn_tmp" 2>/dev/null || :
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
        _v11_bb rm -f -- "$_pm_out"; return 1; }
    [ -s "$_pm_out" ] || { _v11_bb rm -f -- "$_pm_out"; return 1; }
    XRAY_LOCATION_ASSET=${V11_XRAY_BIN%/*}; export XRAY_LOCATION_ASSET
    "$V11_XRAY_BIN" run -test -format=json -config "$_pm_out" >/dev/null 2>&1 || {
        _v11_bb rm -f -- "$_pm_out"; return 1; }
    return 0
}

# Exit codes (the engine dispatches on them; see core/apply-v11.sh):
#   0  the new generation is running and ready
#   3  refused before touching the running generation: the generation config is
#      missing, or the data-plane gate/`ensure` refused. Nothing was signalled
#      and nothing was started, so the generation that was running before this
#      call is still exactly as it was - there is nothing to roll back to.
#   1  failed after the running generation was touched (`_v11_stop_owned` ran):
#      the start or the readiness wait failed and the engine must roll back.
# No other hook uses exit code 3.
platform_restart() { # GEN_DIR
    _pr_gen=$1
    _pr_cfg=$(_v11_gen_config "$_pr_gen")
    [ -f "$_pr_cfg" ] && [ ! -L "$_pr_cfg" ] || return 3
    # The capture plane is a precondition of the run: Xray is never started on
    # top of a missing or drifted plane, never on a marker that does not
    # validate, and never while a transaction scene is open. The gate runs first
    # (baseline match until the package owns the plane): a live rule set that no
    # longer matches it, or a marker whose digests do not, is refused, never
    # repaired over. `ensure` is idempotent and only rebuilds on drift, so one
    # retry is enough to repair a partially applied plane (a first-run
    # failure); the outcome is recorded either way. A second failure keeps Xray
    # stopped and lets the engine settle the attempt. After a rebuild the gate
    # is answered again: a plane that cannot prove itself is not one Xray
    # starts on. The rules are static, so no rollback path tears them down
    # again - platform_stop leaves them in place.
    #
    # Every refusal above happens before `_v11_stop_owned`, i.e. before this
    # call has touched the running generation, and answers 3: the engine then
    # settles the attempt as "not switched" instead of restarting the previous
    # generation into the same refusing gate (which used to freeze the phone).
    _v11_fw_ensure_gate || return 3
    if ! _v11_fw ensure >/dev/null 2>&1; then
        if ! _v11_fw ensure >/dev/null 2>&1; then
            _v11_fw_log 'ensure failed before start; Xray not started'
            return 3
        fi
        _v11_fw_log 'ensure failed once and succeeded on retry'
    fi
    if ! _v11_fw_ensure_gate; then
        _v11_fw_log 'ensure left the plane unproven; Xray not started'
        return 3
    fi
    # Past this point the previous process is signalled: every failure is 1
    # (the engine must roll back), never 3.
    _v11_stop_owned || return 1
    _pr_log=${V11_LOG_DIR:-/dev/null}
    case $_pr_log in
        /dev/null) _pr_redir=/dev/null ;;
        *) _pr_redir=$_pr_log/xray.log ;;
    esac
    XRAY_LOCATION_ASSET=${V11_XRAY_BIN%/*}; export XRAY_LOCATION_ASSET
    "$V11_BUSYBOX_BIN" setsid "$V11_XRAY_BIN" run -config "$_pr_cfg" \
        </dev/null >>"$_pr_redir" 2>&1 9>&- 8>&- 7>&- 6>&- 5>&- &
    _pr_pid=$!
    _pr_wait=${V11_START_TIMEOUT:-30}
    _pr_n=0
    _pr_start=
    while [ "$_pr_n" -le "$_pr_wait" ]; do
        _pr_start=$(_v11_starttime "$_pr_pid" 2>/dev/null) || _pr_start=
        if [ -n "$_pr_start" ] && [ -d "/proc/$_pr_pid" ] &&
            [ "$(_v11_bb readlink "/proc/$_pr_pid/exe" 2>/dev/null)" = "$V11_XRAY_BIN" ] &&
            _v11_cmdline_exact "$_pr_pid" "$V11_XRAY_BIN" "$_pr_cfg"; then
            _v11_write_stat "$_pr_pid" "$_pr_start" "$_pr_cfg" || return 1
            # Closure: the pid must still be the one recorded a moment later.
            [ "$(_v11_stat_field pid 2>/dev/null)" = "$_pr_pid" ] &&
                [ "$(_v11_starttime "$_pr_pid" 2>/dev/null)" = "$_pr_start" ] || return 1
            # The switch verifies the reserved health listener right after this
            # returns; wait for the bind (bounded) so a fast exec cannot race it.
            # A health port that cannot be read is a broken generation, not a
            # reason to skip the readiness wait.
            if ! _pr_hp=$(_v11_health_port "$(dirname "$_pr_cfg")" 2>/dev/null) ||
                [ -z "$_pr_hp" ]; then
                _v11_stop_pid "$_pr_pid" "$_pr_start"
                return 1
            fi
            _pr_ln=0
            while [ "$_pr_ln" -lt 10 ]; do
                _v11_listener_owned "$_pr_pid" "$_pr_hp" && break
                # Stop waiting as soon as the process we started is gone or its
                # pid was reused: neither state can ever become ready.
                [ -d "/proc/$_pr_pid" ] || break
                [ "$(_v11_starttime "$_pr_pid" 2>/dev/null)" = "$_pr_start" ] || break
                _pr_ln=$((_pr_ln + 1))
                _v11_bb sleep 1
            done
            if ! _v11_listener_owned "$_pr_pid" "$_pr_hp"; then
                _v11_stop_pid "$_pr_pid" "$_pr_start"
                return 1
            fi
            return 0
        fi
        [ -d "/proc/$_pr_pid" ] || break
        _pr_n=$((_pr_n + 1))
        _v11_bb sleep 1
    done
    _v11_bb kill -TERM "$_pr_pid" 2>/dev/null || :
    _v11_bb kill -KILL "$_pr_pid" 2>/dev/null || :
    return 1
}

# Run-generation proof only (see the file header). The HTTP 204 is left to
# platform_health; a 204 here would turn a fail-closed empty pool into a
# "verify failed" rollback instead of the documented degraded commit.
platform_verify() { # GEN_DIR
    _pv_gen=$1
    _pv_cfg=$(_v11_gen_config "$_pv_gen")
    [ -f "$_pv_cfg" ] && [ ! -L "$_pv_cfg" ] || return 1
    _pv_pid=$(_v11_stat_field pid 2>/dev/null) || return 1
    _pv_st1=$(_v11_stat_field starttime 2>/dev/null) || return 1
    _pv_rec_cfg=$(_v11_stat_field config 2>/dev/null) || return 1
    [ "$_pv_rec_cfg" = "$_pv_cfg" ] || return 1
    case $_pv_pid in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$_pv_pid" ] || return 1
    [ "$(_v11_starttime "$_pv_pid" 2>/dev/null)" = "$_pv_st1" ] || return 1
    [ "$(_v11_bb readlink "/proc/$_pv_pid/exe" 2>/dev/null)" = "$V11_XRAY_BIN" ] || return 1
    _v11_cmdline_exact "$_pv_pid" "$V11_XRAY_BIN" "$_pv_cfg" || return 1
    _v11_config_ok "$_pv_gen" || return 1
    _pv_port=$(_v11_health_port "$_pv_gen") || return 1
    _v11_listener_owned "$_pv_pid" "$_pv_port" || return 1
    # Closure: after the file and socket checks the record, the pid and the
    # start time must all still be the same. A restart or pid reuse during the
    # probe invalidates the whole proof.
    [ "$(_v11_stat_field pid 2>/dev/null)" = "$_pv_pid" ] || return 1
    [ "$(_v11_stat_field starttime 2>/dev/null)" = "$_pv_st1" ] || return 1
    [ "$(_v11_starttime "$_pv_pid" 2>/dev/null)" = "$_pv_st1" ] || return 1
    return 0
}

# Full health probe: 0 healthy, 2 degraded (the process still owns the listener
# but the 204 probe failed - fail-closed empty pools look like this and must
# commit rather than roll back), other = failure.
platform_health() { # GEN_DIR
    _ph_gen=$1
    _ph_port=$(_v11_health_port "$_ph_gen") || return 1
    _ph_pid=$(_v11_stat_field pid 2>/dev/null) || return 1
    _ph_st=$(_v11_stat_field starttime 2>/dev/null) || return 1
    case $_ph_pid in ''|*[!0-9]*) return 1 ;; esac
    [ -d "/proc/$_ph_pid" ] || return 1
    [ "$(_v11_starttime "$_ph_pid" 2>/dev/null)" = "$_ph_st" ] || return 1
    _v11_listener_owned "$_ph_pid" "$_ph_port" || return 1
    # The local proof above ran on this tick; the external probe follows its own
    # schedule (guard tick only - a transaction always probes fresh).
    _v11_health_external "$_ph_gen" "$_ph_port"
}

# Read-only probe used by the guard/status path: no writes, no restart, no
# state change. Returns 0 only on a 204 through the health inbound.
platform_healthy() { # GEN_DIR
    _gh_port=$(_v11_health_port "$1") || return 1
    _v11_probe_204 "$_gh_port"
}

# ------------------------------------------------------ external probe schedule
# The local half of platform_health (pid, starttime, argv, listener socket inode)
# runs on every tick and is not sampled: it is the proof that this process is the
# generation we started. The external 204 is the expensive half - a TCP+TLS
# handshake through the device - and a nighttime guard tick every 30 s does not
# need a fresh one to know the process is alive. So the recurring tick samples it:
# HEALTH_EXTERNAL_EVERY seconds between probes (default 300), and after a failure
# a 60 -> 120 -> 300 s backoff. A success, a new generation or a restart clears
# the record and the next tick probes immediately.
#
# The record is state/health-external (fields gen, next, delay, last). It is only written
# by a caller that marked itself as the recurring tick (V11_HEALTH_SAMPLE=1), so
# the lock-free observers and the transaction paths keep probing fresh and keep
# writing nothing.
_v11_health_cache_file() {
    [ -n "${V11_STATE_DIR:-}" ] && printf '%s\n' "$V11_STATE_DIR/health-external"
}

# Read the four fields in one pass with shell builtins only: this runs on every
# guard tick, and four `sed` forks to read four lines would be a silly price.
# A missing or unreadable record leaves the fields empty (the caller then probes).
_v11_health_cache_read() {
    _hcr_gen=
    _hcr_next=
    _hcr_delay=
    _hcr_last=
    _hcr_file=$(_v11_health_cache_file) || return 1
    [ -f "$_hcr_file" ] && [ ! -L "$_hcr_file" ] || return 1
    while IFS='=' read -r _hcr_key _hcr_val; do
        case $_hcr_key in
            gen) _hcr_gen=$_hcr_val ;;
            next) _hcr_next=$_hcr_val ;;
            delay) _hcr_delay=$_hcr_val ;;
            last) _hcr_last=$_hcr_val ;;
        esac
    done < "$_hcr_file"
    return 0
}

# Atomic replace, 0600: a half-written record would be read next tick, and a
# parse failure there just means "probe now".
_v11_health_cache_write() { # GEN NEXT DELAY LAST
    _hcw_file=$(_v11_health_cache_file) || return 1
    _hcw_dir=${_hcw_file%/*}
    [ -n "$_hcw_dir" ] && [ -d "$_hcw_dir" ] && [ ! -L "$_hcw_dir" ] || return 1
    _hcw_tmp=$(_v11_bb mktemp "$_hcw_dir/.health-external.XXXXXXXX" 2>/dev/null) || return 1
    if ! printf 'gen=%s\nnext=%s\ndelay=%s\nlast=%s\n' \
            "$1" "$2" "$3" "$4" > "$_hcw_tmp" 2>/dev/null ||
        ! _v11_bb chmod 600 -- "$_hcw_tmp" ||
        ! _v11_bb mv -fT -- "$_hcw_tmp" "$_hcw_file"; then
        _v11_bb rm -f -- "$_hcw_tmp" 2>/dev/null || :
        return 1
    fi
    return 0
}

# Drop the schedule: the process it describes is being replaced or stopped, so
# the next tick must measure the new one instead of answering about the old one.
_v11_health_cache_drop() {
    [ -n "${V11_STATE_DIR:-}" ] || return 0
    _hcd_file=$(_v11_health_cache_file) || return 0
    _v11_bb rm -f -- "$_hcd_file" 2>/dev/null || :
    return 0
}

# Full per-member health check through the shared core health engine.
# Runs the generation's own config/rules; never touches the live data plane.
_v11_health_full() { # GEN_DIR
    _hf_gen=$1
    _hf_cfg=$(_v11_gen_config "$_hf_gen")
    _hf_rules=$_hf_gen/rules.json
    [ -f "$_hf_cfg" ] && [ ! -L "$_hf_cfg" ] || return 1
    [ -f "$_hf_rules" ] && [ ! -L "$_hf_rules" ] || return 1
    _hf_core=${V11_PKG_ROOT:-}/core/check-pools.sh
    [ -n "${V11_PKG_ROOT:-}" ] && [ -f "$_hf_core" ] && [ ! -L "$_hf_core" ] || return 1
    _hf_port=$(_v11_health_port "$_hf_gen") || return 1
    _hf_jq=$(_v11_jq)
    _hf_curl=${V11_CURL_BIN:-curl}
    _hf_xray=${V11_XRAY_BIN:-xray}
    _hf_ss=${V11_SS_BIN:-ss}
    _hf_asset=${V11_XRAY_BIN%/*}
    _hf_timeout=${V11_HEALTH_TIMEOUT:-30}
    _hf_workers=${HEALTH_PROBE_WORKERS:-2}
    _hf_tmp=${TMPDIR:-${V11_STATE_DIR:-/data/local/tmp}}
    _hf_rc=0
    _hf_ws=${SAMPLE_PORT_WINDOW_START:-18000}
    _hf_we=${SAMPLE_PORT_WINDOW_END:-30000}
    _hf_diag=
    _hf_out=
    if [ "${V11_HEALTH_SAMPLE:-}" != 1 ] && [ -n "${V11_STATE_DIR:-}" ] &&
        [ -d "$V11_STATE_DIR/diagnostics" ] && [ ! -L "$V11_STATE_DIR/diagnostics" ]; then
        _hf_diag=$V11_STATE_DIR/diagnostics
        _hf_out=$(_v11_bb mktemp "$_hf_diag/.health.XXXXXXXX" 2>/dev/null) || _hf_out=
    fi
    if [ -n "$_hf_out" ]; then
        TMPDIR=$_hf_tmp HEALTH_TIMEOUT=$_hf_timeout HEALTH_PROBE_WORKERS=$_hf_workers \
            XRAY_LOCATION_ASSET=$_hf_asset \
            SAMPLE_PORT_WINDOW_START=$_hf_ws SAMPLE_PORT_WINDOW_END=$_hf_we \
            JQ=$_hf_jq CURL=$_hf_curl XRAY=$_hf_xray SS=$_hf_ss \
            "${ANDROID_SH:-sh}" "$_hf_core" "$_hf_cfg" "$_hf_rules" \
            "socks5h://127.0.0.1:$_hf_port" > "$_hf_out" 2>/dev/null || _hf_rc=$?
        if [ "$_hf_rc" -eq 0 ]; then
            _v11_bb rm -f -- "$_hf_out" "$_hf_diag/health-last.log" 2>/dev/null || :
        else
            _v11_bb chmod 600 -- "$_hf_out" 2>/dev/null || :
            if _v11_bb mv -fT -- "$_hf_out" "$_hf_diag/health-last.log" 2>/dev/null; then
                _v11_bb chmod 600 -- "$_hf_diag/health-last.log" 2>/dev/null || :
                _v11_bb cat -- "$_hf_diag/health-last.log" >&2 2>/dev/null || :
            else
                _v11_bb rm -f -- "$_hf_out" 2>/dev/null || :
            fi
        fi
    else
        TMPDIR=$_hf_tmp HEALTH_TIMEOUT=$_hf_timeout HEALTH_PROBE_WORKERS=$_hf_workers \
            XRAY_LOCATION_ASSET=$_hf_asset \
            SAMPLE_PORT_WINDOW_START=$_hf_ws SAMPLE_PORT_WINDOW_END=$_hf_we \
            JQ=$_hf_jq CURL=$_hf_curl XRAY=$_hf_xray SS=$_hf_ss \
            "${ANDROID_SH:-sh}" "$_hf_core" "$_hf_cfg" "$_hf_rules" \
            "socks5h://127.0.0.1:$_hf_port" >/dev/null 2>&1 || _hf_rc=$?
    fi
    return "$_hf_rc"
}
_v11_health_full_ok() { # GEN_DIR
    _hfo_rc=0
    _v11_health_full "$1" || _hfo_rc=$?
    case $_hfo_rc in 0|2) return 0 ;; *) return 1 ;; esac
}

# 0 healthy, 2 degraded: the same two answers the 204 probe gave before, only
# not computed on every tick.
_v11_health_external() { # GEN_DIR PORT
    _hx_gen=$1
    _hx_port=$2
    _hx_every=${V11_HEALTH_EXTERNAL_EVERY:-300}
    case $_hx_every in ''|*[!0-9]*) _hx_every=300 ;; esac
    if [ "${V11_HEALTH_SAMPLE:-}" != 1 ]; then
        _v11_health_full "$_hx_gen"
        return $?
    fi
    _hx_now=$(_v11_bb date +%s 2>/dev/null) || _hx_now=
    case $_hx_now in ''|*[!0-9]*) _hx_now=0 ;; esac
    _v11_health_cache_read
    _hx_c_gen=${_hcr_gen:-}
    _hx_c_next=${_hcr_next:-}
    _hx_c_delay=${_hcr_delay:-}
    _hx_c_last=${_hcr_last:-}
    case $_hx_c_next in ''|*[!0-9]*) _hx_c_next=0 ;; esac
    case $_hx_c_delay in ''|*[!0-9]*) _hx_c_delay=0 ;; esac
    # A record of another generation (or one without a verdict) says nothing
    # about the process running now: measure it and start the ladder over.
    if [ "$_hx_c_gen" != "$_hx_gen" ] || [ -z "$_hx_c_last" ]; then
        _hx_c_next=0
        _hx_c_delay=0
    fi
    if [ "$_hx_c_next" -gt "$_hx_now" ]; then
        [ "$_hx_c_last" = ok ] && return 0
        return 2
    fi
    if _v11_health_full_ok "$_hx_gen"; then
        _v11_health_cache_write "$_hx_gen" "$((_hx_now + _hx_every))" 0 ok
        return 0
    fi
    case $_hx_c_delay in
        60) _hx_wait=120 ;;
        120) _hx_wait=300 ;;
        300) _hx_wait=300 ;;
        *) _hx_wait=60 ;;
    esac
    _v11_health_cache_write "$_hx_gen" "$((_hx_now + _hx_wait))" "$_hx_wait" fail
    return 2
}

# The guard tick's diagnostic schedule. The gating verdict (`--check-owned`)
# still runs on every tick: a drift of the objects this package builds must
# refuse immediately, never "next sample". Only the non-gating classifier is
# sampled - a change outside the plane is a log line, not a reason to repair or
# refuse, and it was the second full capture of every tick. The counter lives in
# state/guard-managed-sample because every tick is a new process. Tick 1 samples,
# then every GUARD_MANAGED_EVERY ticks (1 = every tick); a repair removes the
# counter so the next tick samples again.
_v11_guard_sample_file() {
    [ -n "${V11_STATE_DIR:-}" ] && printf '%s\n' "$V11_STATE_DIR/guard-managed-sample"
}

_v11_guard_sample() { # -> _V11_GUARD_SAMPLE=yes|no
    _gs_every=${V11_GUARD_MANAGED_EVERY:-10}
    case $_gs_every in ''|*[!0-9]*) _gs_every=10 ;; esac
    [ "$_gs_every" -ge 1 ] || _gs_every=10
    _V11_GUARD_SAMPLE=yes
    [ "$_gs_every" -gt 1 ] || return 0
    _gs_dir=${V11_STATE_DIR:-}
    # No private state root: nothing to count with, so keep doing the work.
    [ -n "$_gs_dir" ] && [ -d "$_gs_dir" ] && [ ! -L "$_gs_dir" ] || return 0
    _gs_file=$(_v11_guard_sample_file) || return 0
    _gs_n=0
    if [ -f "$_gs_file" ] && [ ! -L "$_gs_file" ]; then
        _gs_n=$(_v11_bb sed -n 's/^\([0-9][0-9]*\)$/\1/p' "$_gs_file" 2>/dev/null |
            _v11_bb sed -n '1p') || _gs_n=
    fi
    case $_gs_n in ''|*[!0-9]*) _gs_n=0 ;; esac
    _gs_n=$((_gs_n + 1))
    # A torn write here (the process dies mid-line) reads back as "no counter",
    # which samples: the failure direction is more measurement, not less.
    printf '%s\n' "$_gs_n" > "$_gs_file" 2>/dev/null || :
    if [ "$_gs_n" -eq 1 ] || [ $(( (_gs_n - 1) % _gs_every )) -eq 0 ]; then
        return 0
    fi
    _V11_GUARD_SAMPLE=no
    # One line per gap - the tick right after a sample - so the operator can tell
    # "nothing changed" from "not looked at" without a line every 30 s.
    [ "$_gs_n" -eq 2 ] && _v11_fw_log 'drift: not sampled this tick'
    return 0
}

# Locked guard-tick repair: called by core/apply-v11.sh --guard with the
# transaction lock held, after the health probe. `status` changes no rule (it
# only reads the tables and may refresh its private verdict cache); only a
# non-ok verdict rebuilds, and a failed rebuild leaves an attention key instead
# of failing the tick. Nothing here is reachable from a lock-free observer
# (status.sh, platform_health/platform_healthy), so observation alone can never
# write kernel rules.
platform_guard() { # GEN_DIR
    # The active generation already owns its run proof; the plane is regenerated
    # from config/android.conf, not from GEN_DIR.
    # Same gate as restart, and the same one the guard-repair restart uses: an
    # open scene that is not ours, a marker that no longer validates, or drift
    # outside the mandatory chains means no rule and no process is touched. The
    # comparison runs on every tick - whether or not `status` reports drift,
    # because an extra or reordered rule outside the managed chains is exactly
    # what `status` cannot see. Which of those two halves is sampled is decided
    # here, once per tick, and never weakens the gating half.
    _v11_guard_sample
    _v11_fw_ensure_gate || return 1
    if _v11_fw_ok; then return 0; fi
    if _v11_fw ensure >/dev/null 2>&1; then
        # A rebuilt plane is a new diagnostic subject: sample it next tick.
        _v11_bb rm -f -- "$(_v11_guard_sample_file)" 2>/dev/null || :
        # The rebuild has to prove itself too: a plane that still fails the
        # gate after `ensure` is not repaired, only rewritten.
        if ! _v11_fw_ensure_gate; then
            _v11_attention firewall-drift-unrepaired
            _v11_fw_log 'repair left the plane unproven; leaving it alone'
            return 1
        fi
        _v11_fw_log 'guard repaired data plane drift'
        return 0
    fi
    _v11_attention firewall-drift-unrepaired
    _v11_fw_log 'guard could not repair data plane drift'
    return 1
}

platform_stop() { # GEN_DIR
    # The data plane is deliberately left attached: the rules are static and an
    # engine-driven stop must not open the capture path mid-rollback. Uninstall
    # removes the plane through `firewall.sh remove`.
    _v11_stop_owned || return 1
    _ps_file=$(_v11_stat_file)
    [ -n "$_ps_file" ] || return 0
    [ ! -e "$_ps_file" ] && [ ! -L "$_ps_file" ] || {
        _ps_pid=$(_v11_stat_field pid 2>/dev/null) || _ps_pid=
        [ -z "$_ps_pid" ] || [ ! -d "/proc/$_ps_pid" ]
    }
}
