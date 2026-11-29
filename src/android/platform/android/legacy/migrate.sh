#!/system/bin/sh
# Transitional Android migration entry. The migration phase is durable state in
# $STATE/migration.json, never an environment variable; MIGRATION_SWITCH only
# selects this entry point for one explicit run and is never persisted.
#
#   prepare  : writer pre-check, evidence backup, legacy identity gate (the
#              legacy Xray and both legacy supervisors must be proven live),
#              durable 'prepared' marker. Nothing is stopped here: the legacy
#              runtime keeps serving while the core samples, builds and tests
#              the candidate.
#   stop-legacy : the only step that stops the legacy system. The pre-write gate
#              calls it after the candidate is tested and immediately before the
#              base config is replaced: it stops the legacy supervision and the
#              identified legacy Xray, proves the transparent data plane still
#              carries every captured entry, and advances the marker to
#              'stopping-old'. A failure here is a core failure, so the caller
#              rolls back.
#   rollback : stop the package runtime (a start that lost its pidfile is
#              reclaimed by argv identity), restore the base config, restart the
#              legacy system and verify its supervisors, capture plane and
#              listeners; anything unproven is rollback-unconfirmed
#              (also used by core/apply.sh on failure)
#   commit   : mark the successful migration committed and remove the marker
#   status   : print the recorded phase
#
# The legacy generation directory and proxy/config.json are read-only inputs.
# The legacy capture plane (PH_BG_*, PH_SVC_*, the configured table policy) is an
# input too: this entry never detaches it, and an entry observed missing after
# the legacy runtime is stopped is rebuilt from the evidence backup or ends in a
# verified rollback. No stop path relies on the legacy supervisor's own detach
# action, because that action removes the transparent capture jumps wholesale.
# Exit codes: 0 done, 1 refused or unconfirmed, 3 interrupted migration rolled
# back to the legacy system, 4 prepare found a committed marker.
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
. "$root/lib/lock.sh"
conf_load "$root/config/android.conf"
conf_export

[ "$adapter" = "$PACKAGE_DIR/platform/android/legacy" ] && [ "$(id -u)" = 0 ] ||
    die 'run the installed platform/android/legacy/migrate.sh as root'
private_dir "$STATE" || die 'invalid private package state'
private_dir "$LOG_DIR" || die 'invalid private log directory'

# --- durable migration marker (owned by this optional component) -------------
MIGRATION_MARKER=$STATE/migration.json
MIGRATION_BACKUP=$STATE/migration-backup
MIGRATION_PHASES='prepared stopping-old config-replaced verifying committed rolled-back rollback-unconfirmed'
marker_field() { # FIELD
    regular "$MIGRATION_MARKER" || return 1
    m_value=$("$JQ_BIN" -r --arg f "$1" 'if type=="object" then .[$f] else empty end' "$MIGRATION_MARKER" 2>/dev/null) || return 1
    [ -n "$m_value" ] || return 1
    printf '%s\n' "$m_value"
}
migration_token() {
    m_token=$(marker_field token) || return 1
    case $m_token in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#m_token}" = 32 ] || return 1
    printf '%s\n' "$m_token"
}
migration_phase() {
    m_phase=$(marker_field phase) || return 1
    regular "$MIGRATION_MARKER" && migration_token >/dev/null && marker_field boot_id >/dev/null || return 1
    "$JQ_BIN" -e --arg p "$m_phase" '.schema==1 and .phase==$p' "$MIGRATION_MARKER" >/dev/null 2>&1 || return 1
    case " $MIGRATION_PHASES " in *" $m_phase "*) ;; *) return 1 ;; esac
    printf '%s\n' "$m_phase"
}
migration_backup_dir() { marker_field backup; }
migration_marker_write() { # PHASE TOKEN [BACKUP]
    mw_phase=$1; mw_token=$2; mw_backup=${3:-}
    case " $MIGRATION_PHASES " in *" $mw_phase "*) ;; *) return 1 ;; esac
    case $mw_token in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#mw_token}" = 32 ] || return 1
    [ -n "$mw_backup" ] || mw_backup=$(marker_field backup 2>/dev/null) || mw_backup=
    private_dir "$STATE" || return 1
    mw_tmp=$(bb mktemp "$STATE/.migration.XXXXXXXX") || return 1
    if ! "$JQ_BIN" -n --arg p "$mw_phase" --arg t "$mw_token" --arg b "$(boot_id)" --arg d "$mw_backup" \
        '{schema:1,phase:$p,token:$t,boot_id:$b,backup:$d}' > "$mw_tmp"; then
        bb rm -f -- "$mw_tmp"; return 1
    fi
    if ! bb chmod 600 "$mw_tmp" || ! bb chown 0:0 "$mw_tmp" ||
       ! bb mv -fT -- "$mw_tmp" "$MIGRATION_MARKER"; then
        bb rm -f -- "$mw_tmp"; return 1
    fi
    bb sync 2>/dev/null || true
    [ "$(migration_phase 2>/dev/null)" = "$mw_phase" ]
}
migration_marker_remove() { # TOKEN
    [ "$(migration_token 2>/dev/null)" = "$1" ] || return 1
    bb rm -f -- "$MIGRATION_MARKER" || return 1
    bb sync 2>/dev/null || true
    absent "$MIGRATION_MARKER"
}

HANDOFF=$PHONE_ROOT/pool/state/handoff
ACTIVE=$HANDOFF/active.json
LEGACY_CONTROL=$PHONE_ROOT/control.sh
LEGACY_RUNTIME=$PHONE_ROOT/pool/phone-handoff.sh
LEGACY_XRAY_PID=$PHONE_ROOT/xray.pid
RULE_APP=$PHONE_ROOT/rule-app
SLOT_PORTS="$SOCKS_PORT $HTTP_PORT $HEALTH_PORT $TPROXY_PORT"
IP_BIN=$SYSTEM_BIN/ip
FW4=$SYSTEM_BIN/iptables
FW6=$SYSTEM_BIN/ip6tables
FW4_SAVE=$SYSTEM_BIN/iptables-save
FW6_SAVE=$SYSTEM_BIN/ip6tables-save
FW4_RESTORE=$SYSTEM_BIN/iptables-restore
FW6_RESTORE=$SYSTEM_BIN/ip6tables-restore
PLANE_TABLE=$FW_TABLE

refuse() { printf 'migration: %s\n' "$1" >&2; exit 1; }
note() { printf 'migration: %s\n' "$*" >&2; }
busy() { printf 'migration: %s\n' "$1" >&2; exit 75; }

# --- apply transaction lock -------------------------------------------------
# core/apply.sh holds one fixed-path ownership record (pid, process start time,
# boot id) for the whole transaction: STATE/apply.lock.d. prepare takes that
# same record, so it can never overtake an apply that is already stopping or
# replacing this device, stops the legacy system and writes the durable marker
# under it, then releases so the core can take it. No descriptor and no flock is
# involved, so this works under /system/bin/sh (mksh opens `exec N>>` with
# O_CLOEXEC and a child flock would answer EBADF).
APPLY_LOCK_DIR=$STATE/apply.lock.d
apply_lock_held=no

apply_locks_acquire() { # 0 acquired, 75 busy, 1 unavailable
    if ! lock_acquire "$APPLY_LOCK_DIR" "$STATE"; then
        case $(lock_status "$APPLY_LOCK_DIR") in
            busy) return 75 ;;
        esac
        return 1
    fi
    apply_lock_held=yes
    return 0
}

apply_locks_release() {
    [ "$apply_lock_held" = no ] || { apply_lock_held=no; lock_release "$APPLY_LOCK_DIR"; }
}

# True when the given pid is this process or one of its ancestors. The pre-write
# gate runs inside the core transaction, which already holds the apply record;
# that record must be recognized, not fought over or released by a child.
apply_lock_owner_is_ancestor() {
    alo_pid=${PPID:-}
    alo_n=0
    while [ -n "$alo_pid" ] && [ "$alo_pid" -gt 1 ] && [ "$alo_n" -lt 8 ]; do
        [ "$alo_pid" = "$1" ] && return 0
        alo_pid=$(bb awk '{print $4}' "/proc/$alo_pid/stat" 2>/dev/null) || return 1
        alo_n=$((alo_n+1))
    done
    return 1
}

new_token() {
    t=$(bb tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null) || return 1
    case $t in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#t}" = 32 ] || return 1
    printf '%s\n' "$t"
}

proc_argv() { bb tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null; }

# Stops one process only when its recorded start time still matches, so a
# recycled pid or a restarted peer is never signalled.
stop_verified_pid() { # PID START
    sv_pid=$1; sv_start=$2
    [ -d "/proc/$sv_pid" ] || return 0
    [ -n "$sv_start" ] && [ "$(proc_start "$sv_pid")" = "$sv_start" ] || return 0
    kill -TERM "$sv_pid" 2>/dev/null || true
    sv_n=0
    while [ -d "/proc/$sv_pid" ] && [ "$(proc_start "$sv_pid")" = "$sv_start" ]; do
        [ "$sv_n" -lt 15 ] || { kill -KILL "$sv_pid" 2>/dev/null || true; break; }
        bb sleep 1; sv_n=$((sv_n+1))
    done
    [ ! -d "/proc/$sv_pid" ] || [ "$(proc_start "$sv_pid")" != "$sv_start" ]
}

# --- legacy identities ------------------------------------------------------

# The legacy supervisor pidfile never records a start time, so the command line
# must name the exact legacy script and the interpreter must be the documented
# one. Anything else is a reason to refuse, not to kill.
stop_legacy_supervisor() { # NAME SCRIPT
    ls_name=$1; ls_script=$2
    ls_pid=$(proc_pid "$PHONE_ROOT/$ls_name.pid" 2>/dev/null) || ls_pid=
    [ -n "$ls_pid" ] || return 0
    [ -d "/proc/$ls_pid" ] || return 0
    ls_start=$(proc_start "$ls_pid") || ls_start=
    [ -n "$ls_start" ] || return 1
    ls_argv0=$(proc_argv "$ls_pid" | bb sed -n '1p') || return 1
    ls_cmd=$(bb tr '\000' ' ' < "/proc/$ls_pid/cmdline" 2>/dev/null) || return 1
    [ "$ls_argv0" = "$BUSYBOX_BIN" ] || [ "$ls_argv0" = "$ANDROID_SH" ] || return 1
    case $ls_cmd in *"$ls_script"*) ;; *) return 1 ;; esac
    stop_verified_pid "$ls_pid" "$ls_start"
}

stop_legacy_supervision() {
    # The watchdog restarts the guardian, so it leaves first.
    stop_legacy_supervisor watchdog "$PHONE_ROOT/watchdog.sh" || return 1
    stop_legacy_supervisor guardian "$PHONE_ROOT/guardian.sh" || return 1
    legacy_supervisors_absent
}

# A process that vanishes while /proc is being read cannot be a supervisor; a
# process that is still there but cannot be inspected is a reason to refuse.
legacy_supervisors_absent() {
    for d in /proc/[0-9]*; do
        [ -r "$d/cmdline" ] || continue
        if ! c=$(bb tr '\000' ' ' < "$d/cmdline" 2>/dev/null); then
            [ ! -d "$d" ] && continue
            return 1
        fi
        case $c in
            *"$PHONE_ROOT/guardian.sh"*|*"$PHONE_ROOT/watchdog.sh"*) return 1 ;;
        esac
    done
}

# The generation the legacy coordinator currently points at.
active_generation() {
    regular "$ACTIVE" || return 1
    ag=$("$JQ_BIN" -er '.generation | select(type=="string")' "$ACTIVE" 2>/dev/null) || return 1
    case $ag in "$HANDOFF"/generations/*) ;; *) return 1 ;; esac
    ag_tok=${ag##*/}
    case $ag_tok in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#ag_tok}" = 32 ] || return 1
    [ "$ag" = "$HANDOFF/generations/$ag_tok" ] || return 1
    printf '%s\n' "$ag"
}

# Prints "pid:start:generation" for the legacy Xray described by the legacy
# pidfile: the package binary as both argv[0] and exec target, exactly
# ./xray run -config <handoff generation>/runtime.json.
legacy_xray_probe() (
    lxp_pid=$(proc_pid "$LEGACY_XRAY_PID") || exit 1
    [ -d "/proc/$lxp_pid" ] || exit 1
    [ "$(bb readlink "/proc/$lxp_pid/exe" 2>/dev/null)" = "$XRAY_BIN" ] || exit 1
    lxp_argv=$(proc_argv "$lxp_pid") || exit 1
    [ "$(printf '%s\n' "$lxp_argv" | bb wc -l)" = 4 ] || exit 1
    [ "$(printf '%s\n' "$lxp_argv" | bb sed -n '1p')" = "$XRAY_BIN" ] || exit 1
    [ "$(printf '%s\n' "$lxp_argv" | bb sed -n '2p')" = run ] || exit 1
    [ "$(printf '%s\n' "$lxp_argv" | bb sed -n '3p')" = -config ] || exit 1
    lxp_cfg=$(printf '%s\n' "$lxp_argv" | bb sed -n '4p') || exit 1
    case $lxp_cfg in "$HANDOFF"/generations/*/runtime.json) ;; *) exit 1 ;; esac
    lxp_gen=${lxp_cfg%/runtime.json}
    [ -d "$lxp_gen" ] && [ ! -L "$lxp_gen" ] || exit 1
    lxp_tok=${lxp_gen##*/}
    case $lxp_tok in ''|*[!0-9a-f]*) exit 1 ;; esac
    [ "${#lxp_tok}" = 32 ] || exit 1
    [ "$lxp_gen" = "$HANDOFF/generations/$lxp_tok" ] || exit 1
    lxp_start=$(proc_start "$lxp_pid") || exit 1
    printf '%s:%s:%s\n' "$lxp_pid" "$lxp_start" "$lxp_gen"
)

# Prints "pid:start" only for the generation the legacy coordinator points at.
legacy_xray_identity() {
    lxi_id=$(legacy_xray_probe 2>/dev/null) || return 1
    lxi_rest=${lxi_id#*:}
    lxi_gen=${lxi_rest#*:}
    lxi_active=$(active_generation 2>/dev/null) || return 1
    [ "$lxi_gen" = "$lxi_active" ] || return 1
    printf '%s:%s\n' "${lxi_id%%:*}" "${lxi_rest%%:*}"
}

# Any live Xray that still carries the legacy generation argv, whether or not
# the pidfile was rewritten. Used only to prove that nothing is left behind.
legacy_xray_running() {
    for lxr_d in /proc/[0-9]*; do
        [ -r "$lxr_d/cmdline" ] || continue
        lxr_c=$(bb tr '\000' '\n' < "$lxr_d/cmdline" 2>/dev/null) || continue
        [ "$(printf '%s\n' "$lxr_c" | bb sed -n '1p')" = "$XRAY_BIN" ] || continue
        [ "$(printf '%s\n' "$lxr_c" | bb sed -n '2p')" = run ] || continue
        [ "$(printf '%s\n' "$lxr_c" | bb sed -n '3p')" = -config ] || continue
        lxr_cfg=$(printf '%s\n' "$lxr_c" | bb sed -n '4p')
        case $lxr_cfg in "$HANDOFF"/generations/*/runtime.json) return 0 ;; esac
    done
    return 1
}

# Stops exactly the legacy Xray the legacy pidfile points at. The legacy
# supervisor's own teardown action is deliberately not used: it removes the
# capture jumps and chains and would silently drop transparent proxying.
stop_legacy_runtime() {
    lr=$(legacy_xray_identity 2>/dev/null) || lr=
    if [ -n "$lr" ]; then
        stop_verified_pid "${lr%%:*}" "${lr#*:}" || return 1
    fi
    if legacy_xray_running; then return 1; fi
    return 0
}

legacy_slot_listening() { # TABLE FILE
    bb awk -v want="$SLOT_PORTS" '
        BEGIN { m=split(want, w, " ") }
        $1=="LISTEN" {n=split($4,x,":"); port=x[n];
            for (i=1;i<=m;i++) if (port==w[i]) f=1}
        END {exit f?0:1}' "$1"
}

ports_released() {
    pr_n=0
    while [ "$pr_n" -lt 10 ]; do
        ports_clear && return 0
        bb sleep 1; pr_n=$((pr_n+1))
    done
    return 1
}

# Same slot-port scan as ports_clear, but a port held by one of the tolerated
# pids (the legacy Xray a rollback is keeping) is not a conflict. Exit 1 means at
# least one slot port is held by anything else; a listing whose owner cannot be
# read is not proof of release, so it fails the same way.
sockets_busy_foreign() { # SS-OUTPUT "PORT PORT ..." "PID PID"
    printf '%s\n' "$1" | bb awk -v list="$2" -v ok="$3" '
      function tolerated(line,   i,n,p) {
        n=split(ok,p," ")
        for (i=1;i<=n;i++) if (p[i]!="" && index(line,"pid=" p[i] ",")) return 1
        return 0
      }
      NF >= 4 {n=split($4,x,":"); m=split(list,want," ");
        for (i=1;i<=m;i++) if (x[n]==want[i] && !tolerated($0)) found=1}
      END {exit found?1:0}'
}

ports_released_owned() { # "PID PID"
    pro_tcp=$(bb timeout -k 1 2 "$SS_BIN" -ltnp 2>/dev/null) || return 1
    sockets_busy_foreign "$pro_tcp" "$SOCKS_PORT $HTTP_PORT $HEALTH_PORT $TPROXY_PORT" "${1:-}" || return 1
    # An unreadable udp table is not proof that the udp slot ports are free.
    pro_udp=$(bb timeout -k 1 2 "$SS_BIN" -lunp 2>/dev/null) || return 1
    sockets_busy_foreign "$pro_udp" "$UDP_SLOT_PORTS" "${1:-}"
}

# The pids that may legitimately own a slot port while the package runtime is
# being torn down for a rollback: the legacy Xray that is still running (the
# rollback keeps it), plus any process this package still identifies. A pid that
# cannot be proven is simply absent from the list, which keeps the check strict.
rollback_tolerated_pids() {
    rtp_pids=
    rtp_legacy=$(legacy_xray_probe 2>/dev/null) || rtp_legacy=
    [ -z "$rtp_legacy" ] || rtp_pids=${rtp_legacy%%:*}
    rtp_id=$(xray_identity 2>/dev/null) || rtp_id=
    [ -z "$rtp_id" ] || rtp_pids="${rtp_pids:+$rtp_pids }${rtp_id%%:*}"
    rtp_stray=$(package_xray_strays) || rtp_stray=
    for rtp_pid in $rtp_stray; do
        rtp_pids="${rtp_pids:+$rtp_pids }$rtp_pid"
    done
    printf '%s\n' "$rtp_pids"
}

confirm_legacy_stopped() {
    legacy_supervisors_absent || return 1
    legacy_xray_identity >/dev/null 2>&1 && return 1
    if legacy_xray_running; then return 1; fi
    ports_released
}

# --- writer check -----------------------------------------------------------

rule_app_quiet() {
    absent "$PHONE_ROOT/pool/state/transaction-dir" || return 1
    absent "$HANDOFF/pending.json" || return 1
    for lock in "$RULE_APP/app.lock" "$RULE_APP/write.lock"; do
        if [ -e "$lock" ] || [ -L "$lock" ]; then
            regular "$lock" || return 1
            bb flock -n "$lock" true >/dev/null 2>&1 || return 1
        fi
    done
}

# --- legacy data plane ------------------------------------------------------

# Single-line normalisation so an entry captured before the stop compares equal
# to the same entry read afterwards.
squash() { bb tr -s ' \t' ' ' | bb sed -e 's/^ *//' -e 's/ *$//'; }

plane_owned_chain() {
    case $1 in
        PH_BG_NAT|PH_BG_OUT|PH_BG_PRE|PH_SVC_OUT|PH_SVC_PRE) return 0 ;;
    esac
    return 1
}

# Writes a table-tagged firewall snapshot: iptables-save output when the tool is
# usable, otherwise the same information as `*table ... COMMIT` blocks built from
# -S so the rest of the entry can parse one format.
firewall_snapshot() { # FILE 4|6
    fw_out=$1; fw_fam=$2
    fw_save=$FW4_SAVE; fw_cmd=$FW4
    if [ "$fw_fam" = 6 ]; then fw_save=$FW6_SAVE; fw_cmd=$FW6; fi
    : > "$fw_out" || return 1
    if [ -x "$fw_save" ] && bb timeout -k 1 5 "$fw_save" > "$fw_out" 2>/dev/null &&
       [ -s "$fw_out" ]; then
        return 0
    fi
    : > "$fw_out" || return 1
    for fw_tbl in nat mangle; do
        if [ "$fw_fam:$fw_tbl" = '6:nat' ]; then continue; fi
        printf '*%s\n' "$fw_tbl" >> "$fw_out" || return 1
        bb timeout -k 1 5 "$fw_cmd" -w 2 -t "$fw_tbl" -S >> "$fw_out" 2>/dev/null || return 1
        printf 'COMMIT\n' >> "$fw_out" || return 1
    done
}

# Captures ip rules or the legacy table routes for one family.
ip_snapshot() { # FILE 4|6 rule|route
    ip_out=$1; ip_fam=$2; ip_kind=$3
    [ -x "$IP_BIN" ] || return 1
    ip_flag=
    if [ "$ip_fam" = 6 ]; then ip_flag=-6; fi
    if [ "$ip_kind" = rule ]; then
        bb timeout -k 1 5 "$IP_BIN" $ip_flag rule show > "$ip_out" 2>/dev/null || return 1
    else
        bb timeout -k 1 5 "$IP_BIN" $ip_flag route show table "$PLANE_TABLE" > "$ip_out" 2>/dev/null || return 1
    fi
    [ -f "$ip_out" ]
}

# Prints "<table>|<entry>" for every capture-plane chain, rule and jump found in
# a firewall snapshot. Chain counters are normalised away; rule order is kept.
plane_entries() { # SNAPSHOT OUT
    pe_tbl=
    : > "$2" || return 1
    while IFS= read -r pe_line; do
        case $pe_line in
            '*'*) pe_tbl=${pe_line#\*}; continue ;;
            COMMIT*) pe_tbl=; continue ;;
        esac
        pe_line=$(printf '%s\n' "$pe_line" | squash)
        [ -n "$pe_line" ] || continue
        pe_chain=
        case $pe_line in
            :*) pe_chain=${pe_line#:}; pe_chain=${pe_chain%% *} ;;
            '-N '*) pe_chain=${pe_line#-N }; pe_chain=${pe_chain%% *} ;;
            '-A '*) pe_chain=${pe_line#-A }; pe_chain=${pe_chain%% *} ;;
            *) continue ;;
        esac
        [ -n "$pe_chain" ] || continue
        case $pe_line in
            :*|'-N '*)
                plane_owned_chain "$pe_chain" || continue
                [ -n "$pe_tbl" ] || pe_tbl=-
                printf '%s|: %s - [0:0]\n' "$pe_tbl" "$pe_chain" >> "$2" || return 1
                continue ;;
        esac
        if ! plane_owned_chain "$pe_chain"; then
            case " $pe_line " in
                *' -j PH_BG_'*|*' -j PH_SVC_'*) ;;
                *) continue ;;
            esac
        fi
        [ -n "$pe_tbl" ] || pe_tbl=-
        printf '%s|%s\n' "$pe_tbl" "$pe_line" >> "$2" || return 1
    done < "$1"
}

# Lines of a file, normalised and empty-line free.
plane_lines() { # FILE OUT
    : > "$2" || return 1
    while IFS= read -r pl_line; do
        pl_line=$(printf '%s\n' "$pl_line" | squash)
        [ -n "$pl_line" ] || continue
        printf '%s\n' "$pl_line" >> "$2" || return 1
    done < "$1"
}

# The policy routing the legacy capture depends on: rules that select the legacy
# table, plus everything in that table.
plane_rules() { # IPSHOW OUT
    : > "$2" || return 1
    while IFS= read -r pru_line; do
        pru_line=$(printf '%s\n' "$pru_line" | squash)
        [ -n "$pru_line" ] || continue
        case " $pru_line " in
            *" lookup $PLANE_TABLE "*) printf '%s\n' "$pru_line" >> "$2" || return 1 ;;
        esac
    done < "$1"
}

# Everything the backup recorded must still be present; new entries are fine.
plane_subset() { # NEED LIVE MISSING LABEL
    psu_rc=0
    while IFS= read -r psu_line; do
        [ -n "$psu_line" ] || continue
        if bb grep -Fqx -e "$psu_line" "$2" >/dev/null 2>&1; then continue; fi
        psu_rc=1
        printf '%s: %s\n' "$4" "$psu_line" >> "$3" 2>/dev/null || :
    done < "$1"
    return "$psu_rc"
}

plane_check_firewall() { # BACKUP-SNAPSHOT LIVE-SNAPSHOT MISSING LABEL
    pcf_need=$(bb mktemp "$STATE/.plane-need.XXXXXXXX") || return 1
    pcf_live=$(bb mktemp "$STATE/.plane-live.XXXXXXXX") || return 1
    if ! plane_entries "$1" "$pcf_need" || ! plane_entries "$2" "$pcf_live"; then
        bb rm -f -- "$pcf_need" "$pcf_live"; return 1
    fi
    pcf_rc=0
    plane_subset "$pcf_need" "$pcf_live" "$3" "$4" || pcf_rc=1
    bb rm -f -- "$pcf_need" "$pcf_live"
    return "$pcf_rc"
}

plane_check_lines() { # BACKUP LIVE MISSING LABEL FILTER
    pcl_need=$(bb mktemp "$STATE/.plane-need.XXXXXXXX") || return 1
    pcl_live=$(bb mktemp "$STATE/.plane-live.XXXXXXXX") || return 1
    if [ "$5" = rules ]; then
        if ! plane_rules "$1" "$pcl_need" || ! plane_rules "$2" "$pcl_live"; then
            bb rm -f -- "$pcl_need" "$pcl_live"; return 1
        fi
    else
        if ! plane_lines "$1" "$pcl_need" || ! plane_lines "$2" "$pcl_live"; then
            bb rm -f -- "$pcl_need" "$pcl_live"; return 1
        fi
    fi
    pcl_rc=0
    plane_subset "$pcl_need" "$pcl_live" "$3" "$4" || pcl_rc=1
    bb rm -f -- "$pcl_need" "$pcl_live"
    return "$pcl_rc"
}

# Order is part of the capture contract: the legacy planner writes its jumps in
# a meaningful sequence, so a rebuilt table whose jumps are reordered is not the
# captured plane even when every entry is present. Appends a missing-list entry
# (tagged with the table) when the live order differs.
plane_check_order() { # BACKUP LIVE MISSING LABEL TABLE
    pco_b=$(bb mktemp "$STATE/.plane-ob.XXXXXXXX") || return 1
    pco_l=$(bb mktemp "$STATE/.plane-ol.XXXXXXXX") || return 1
    pco_rc=0
    if plane_table_view "$1" "$5" "$pco_b" && plane_table_view "$2" "$5" "$pco_l"; then
        for pco_chain in OUTPUT PREROUTING; do
            pco_need=$(bb mktemp "$STATE/.plane-on.XXXXXXXX") || { pco_rc=1; break; }
            pco_now=$(bb mktemp "$STATE/.plane-oc.XXXXXXXX") || { bb rm -f -- "$pco_need"; pco_rc=1; break; }
            bb grep -e "^-A $pco_chain " "$pco_b" | bb sed -e "s/^-A $pco_chain //" > "$pco_need" || :
            bb grep -e "^-A $pco_chain " "$pco_l" | bb sed -e "s/^-A $pco_chain //" > "$pco_now" || :
            if [ -s "$pco_need" ]; then
                if [ ! -s "$pco_now" ] ||
                   ! bb awk 'FNR==NR{live[++m]=$0; next} {want[++n]=$0}
                       END{j=0; for(i=1;i<=n;i++){hit=0;
                            for(k=j+1;k<=m;k++) if(live[k]==want[i]){j=k;hit=1;break}
                            if(!hit) exit 1} exit 0}' "$pco_now" "$pco_need"; then
                    pco_rc=1
                    printf '%s: %s|jump order for %s\n' "$4" "$5" "$pco_chain" >> "$3"
                fi
            fi
            bb rm -f -- "$pco_need" "$pco_now"
        done
    else
        pco_rc=1
    fi
    bb rm -f -- "$pco_b" "$pco_l"
    return "$pco_rc"
}

# Compares the live capture plane with the evidence backup and refreshes the
# live snapshots kept as evidence. Returns non-zero on any missing entry.
dataplane_check() { # BACKUP-DIR
    dc_dir=$1
    regular "$dc_dir/firewall.txt" || return 1
    dc_missing=$dc_dir/dataplane-missing.txt
    : > "$dc_missing" || return 1
    bb chmod 600 "$dc_missing" || return 1
    dc_rc=0

    firewall_snapshot "$dc_dir/firewall-after.txt" 4 || return 1
    plane_check_firewall "$dc_dir/firewall.txt" "$dc_dir/firewall-after.txt" \
        "$dc_missing" firewall4 || dc_rc=1
    plane_check_order "$dc_dir/firewall.txt" "$dc_dir/firewall-after.txt" \
        "$dc_missing" firewall4 nat || dc_rc=1
    plane_check_order "$dc_dir/firewall.txt" "$dc_dir/firewall-after.txt" \
        "$dc_missing" firewall4 mangle || dc_rc=1

    if [ -s "$dc_dir/firewall6.txt" ]; then
        firewall_snapshot "$dc_dir/firewall6-after.txt" 6 || return 1
        plane_check_firewall "$dc_dir/firewall6.txt" "$dc_dir/firewall6-after.txt" \
            "$dc_missing" firewall6 || dc_rc=1
        plane_check_order "$dc_dir/firewall6.txt" "$dc_dir/firewall6-after.txt" \
            "$dc_missing" firewall6 mangle || dc_rc=1
    fi

    regular "$dc_dir/iprule.txt" || return 1
    ip_snapshot "$dc_dir/iprule-after.txt" 4 rule || return 1
    plane_check_lines "$dc_dir/iprule.txt" "$dc_dir/iprule-after.txt" \
        "$dc_missing" iprule4 rules || dc_rc=1

    if [ -s "$dc_dir/iprule6.txt" ]; then
        ip_snapshot "$dc_dir/iprule6-after.txt" 6 rule || return 1
        plane_check_lines "$dc_dir/iprule6.txt" "$dc_dir/iprule6-after.txt" \
            "$dc_missing" iprule6 rules || dc_rc=1
    fi

    dc_route=iproute$PLANE_TABLE.txt
    if regular "$dc_dir/$dc_route"; then
        ip_snapshot "$dc_dir/${dc_route%.txt}-after.txt" 4 route || return 1
        plane_check_lines "$dc_dir/$dc_route" "$dc_dir/${dc_route%.txt}-after.txt" \
            "$dc_missing" iproute4 lines || dc_rc=1
    fi
    dc_route6=iproute$PLANE_TABLE-6.txt
    if [ -s "$dc_dir/$dc_route6" ]; then
        ip_snapshot "$dc_dir/${dc_route6%.txt}-after.txt" 6 route || return 1
        plane_check_lines "$dc_dir/$dc_route6" "$dc_dir/${dc_route6%.txt}-after.txt" \
            "$dc_missing" iproute6 lines || dc_rc=1
    fi

    if [ "$dc_rc" = 0 ]; then bb rm -f -- "$dc_missing"; fi
    return "$dc_rc"
}

# The legacy runtime restarted on a generation the backup never captured, so the
# captured entries cannot be the expected plane: sample whatever the current
# generation installed and use that as the baseline. The old snapshot is never
# used to add entries in this case.
plane_rebaseline() { # OUT-DIR
    prb_out=$1
    if [ ! -d "$prb_out" ]; then
        bb mkdir -m 0700 -- "$prb_out" || return 1
    fi
    private_dir "$prb_out" || return 1
    firewall_snapshot "$prb_out/firewall.txt" 4 || return 1
    firewall_snapshot "$prb_out/firewall6.txt" 6 || note 'rollback: ipv6 firewall resample unavailable'
    ip_snapshot "$prb_out/iprule.txt" 4 rule || return 1
    ip_snapshot "$prb_out/iprule6.txt" 6 rule || note 'rollback: ipv6 rule resample unavailable'
    ip_snapshot "$prb_out/iproute$PLANE_TABLE.txt" 4 route || return 1
    ip_snapshot "$prb_out/iproute$PLANE_TABLE-6.txt" 6 route || note 'rollback: ipv6 route resample unavailable'
    for prb_f in "$prb_out"/*; do
        [ -f "$prb_f" ] || continue
        bb chmod 600 -- "$prb_f" || return 1
    done
    bb sync 2>/dev/null || true
}

# The capture entries of one table, in snapshot order.
plane_table_view() { # SNAPSHOT TABLE OUT
    ptv_all=$(bb mktemp "$STATE/.plane-all.XXXXXXXX") || return 1
    ptv_ok=no
    if plane_entries "$1" "$ptv_all"; then
        if bb sed -n "s/^$2|//p" "$ptv_all" > "$3"; then ptv_ok=yes; fi
    fi
    bb rm -f -- "$ptv_all"
    [ "$ptv_ok" = yes ]
}

# Rebuilds the capture chains and their jumps from the backup snapshot. Rule
# order inside a chain comes from the backup. The built-in jumps are inserted
# bottom-up per chain: every insert lands at position 1, so replaying the backup
# list in reverse is what leaves the final table in the recorded order.
plane_restore_table() { # SNAPSHOT TABLE TOOL RESTORE
    prt_src=$1; prt_tbl=$2; prt_tool=$3; prt_restore=$4
    prt_view=$(bb mktemp "$STATE/.plane-view.XXXXXXXX") || return 1
    prt_script=$(bb mktemp "$STATE/.plane-script.XXXXXXXX") || return 1
    prt_done=no
    if plane_table_view "$prt_src" "$prt_tbl" "$prt_view" && [ -s "$prt_view" ]; then
        prt_chains=$(bb awk '/^:/{print $2}' "$prt_view" | bb awk '!seen[$0]++')
        if {
            printf '*%s\n' "$prt_tbl"
            for prt_c in $prt_chains; do printf '%s\n' ":$prt_c - [0:0]"; done
            for prt_c in $prt_chains; do
                printf '%s\n' "-F $prt_c"
                bb grep -e "^-A $prt_c " "$prt_view" || :
            done
            for prt_b in OUTPUT PREROUTING; do
                bb grep -e "^-A $prt_b " "$prt_view" |
                bb awk '{a[NR]=$0} END {for (i=NR;i>=1;i--) print a[i]}' |
                while IFS= read -r prt_rule; do
                    prt_body=${prt_rule#-A }; prt_body=${prt_body#* }
                    if "$prt_tool" -w 2 -t "$prt_tbl" -C "$prt_b" $prt_body >/dev/null 2>&1; then
                        printf '%s\n' "-D $prt_b $prt_body"
                    fi
                    printf '%s\n' "-I $prt_b 1 $prt_body"
                done
            done
            printf 'COMMIT\n'
        } > "$prt_script"; then
            if "$prt_restore" -w 2 --noflush --test < "$prt_script" >/dev/null 2>&1; then
                if "$prt_restore" -w 2 --noflush < "$prt_script" >/dev/null 2>&1; then
                    prt_done=yes
                fi
            fi
        fi
    fi
    if [ "$prt_done" = no ]; then
        # Per-entry fallback; the caller re-checks and rolls back when this is
        # not enough to rebuild the plane.
        plane_restore_lines "$prt_view" "$prt_tbl" "$prt_tool" || :
    fi
    bb rm -f -- "$prt_view" "$prt_script"
    return 0
}

# Last-resort restore that works without iptables-restore: create the chain,
# then -C before -I/-A for every entry the plan carries. The built-in jumps are
# replayed bottom-up for the same reason the restore script does.
plane_restore_lines() { # VIEW TABLE TOOL
    prl_rc=0
    [ -s "$1" ] || return 1
    while IFS= read -r prl_line; do
        case $prl_line in
            ': '*)
                prl_c=${prl_line#: }; prl_c=${prl_c%% *}
                "$3" -w 2 -t "$2" -N "$prl_c" >/dev/null 2>&1 || :
                continue ;;
            '-A '*) ;;
            *) continue ;;
        esac
        prl_c=${prl_line#-A }; prl_c=${prl_c%% *}
        case $prl_c in OUTPUT|PREROUTING) continue ;; esac
        prl_body=${prl_line#-A }; prl_body=${prl_body#* }
        if "$3" -w 2 -t "$2" -C "$prl_c" $prl_body >/dev/null 2>&1; then continue; fi
        "$3" -w 2 -t "$2" -A "$prl_c" $prl_body >/dev/null 2>&1 || prl_rc=1
    done < "$1"
    for prl_b in OUTPUT PREROUTING; do
        if ! bb grep -e "^-A $prl_b " "$1" |
             bb awk '{a[NR]=$0} END {for (i=NR;i>=1;i--) print a[i]}' |
             while IFS= read -r prl_line; do
                 prl_body=${prl_line#-A }; prl_body=${prl_body#* }
                 if "$3" -w 2 -t "$2" -C "$prl_b" $prl_body >/dev/null 2>&1; then
                     "$3" -w 2 -t "$2" -D "$prl_b" $prl_body >/dev/null 2>&1 || :
                 fi
                 "$3" -w 2 -t "$2" -I "$prl_b" 1 $prl_body >/dev/null 2>&1 || exit 1
             done
        then prl_rc=1; fi
    done
    return "$prl_rc"
}

# Re-applies one missing ip rule. `ip rule show` renders a rule as
# `PRIO: selector`, which maps back to `ip rule add pref PRIO selector`; the
# kernel keeps the priority order, so no explicit ordering is needed.
plane_restore_rule() { # LINE FAM
    prr_line=$1; prr_fam=$2
    prr_flag=
    [ "$prr_fam" = 6 ] && prr_flag=-6
    prr_prio=${prr_line%%:*}
    case $prr_prio in ''|*[!0-9]*) return 1 ;; esac
    prr_rest=${prr_line#*: }
    [ -n "$prr_rest" ] && [ "$prr_rest" != "$prr_line" ] || return 1
    [ -x "$IP_BIN" ] || return 1
    "$IP_BIN" $prr_flag rule add pref "$prr_prio" $prr_rest >/dev/null 2>&1
}

# Re-applies one missing legacy-table route from its `ip route show` line.
# replace keeps an identical stale prefix from becoming a second route.
plane_restore_route() { # LINE FAM
    prr2_line=$1; prr2_fam=$2
    prr2_flag=
    [ "$prr2_fam" = 6 ] && prr2_flag=-6
    [ -n "$prr2_line" ] || return 1
    [ -x "$IP_BIN" ] || return 1
    "$IP_BIN" $prr2_flag route replace $prr2_line table "$PLANE_TABLE" >/dev/null 2>&1
}

# Rebuilds one family of the policy routing the comparison reported missing.
# Every attempt is written to the restore log beside the evidence so a plane
# that could not be rebuilt is explained in the backup directory.
plane_restore_ip() { # DIR LABEL FAM KIND FILE LOG
    pri_dir=$1; pri_lbl=$2; pri_fam=$3; pri_kind=$4; pri_file=$5; pri_log=$6
    [ -s "$pri_dir/$pri_file" ] || return 0
    bb grep -q -e "^$pri_lbl: " "$pri_dir/dataplane-missing.txt" || return 0
    pri_sel=$(bb mktemp "$STATE/.plane-miss.XXXXXXXX") || return 1
    bb sed -n "s/^$pri_lbl: //p" "$pri_dir/dataplane-missing.txt" > "$pri_sel" || :
    pri_rc=0
    while IFS= read -r pri_entry; do
        [ -n "$pri_entry" ] || continue
        pri_ok=1
        if [ "$pri_kind" = rule ]; then
            plane_restore_rule "$pri_entry" "$pri_fam" || pri_ok=0
        else
            plane_restore_route "$pri_entry" "$pri_fam" || pri_ok=0
        fi
        if [ "$pri_ok" = 1 ]; then
            printf 'restored %s: %s\n' "$pri_lbl" "$pri_entry" >> "$pri_log" 2>/dev/null || :
        else
            printf 'unrestorable %s: %s\n' "$pri_lbl" "$pri_entry" >> "$pri_log" 2>/dev/null || :
            pri_rc=1
        fi
    done < "$pri_sel"
    bb rm -f -- "$pri_sel"
    return "$pri_rc"
}

# Restores only the firewall families and tables, plus the policy routing, the
# comparison reported. The caller re-checks afterwards: a rebuild that cannot be
# proven is a rollback that is not confirmed.
plane_restore() { # BACKUP-DIR
    plr_dir=$1
    regular "$plr_dir/dataplane-missing.txt" || return 1
    plr_rc=0
    plr_log=$plr_dir/dataplane-restore.txt
    if ! : >> "$plr_log" 2>/dev/null; then plr_log=/dev/null; fi
    [ "$plr_log" = /dev/null ] || bb chmod 600 "$plr_log" 2>/dev/null || :
    for plr_sp in 'firewall4:4' 'firewall6:6'; do
        plr_lbl=${plr_sp%%:*}; plr_fam=${plr_sp#*:}
        plr_src=$plr_dir/firewall.txt
        plr_tool=$FW4; plr_restore=$FW4_RESTORE
        if [ "$plr_fam" = 6 ]; then
            plr_src=$plr_dir/firewall6.txt; plr_tool=$FW6; plr_restore=$FW6_RESTORE
        fi
        [ -s "$plr_src" ] || continue
        for plr_tbl in nat mangle; do
            if [ "$plr_fam:$plr_tbl" = '6:nat' ]; then continue; fi
            if ! bb grep -q -e "^$plr_lbl: $plr_tbl|" "$plr_dir/dataplane-missing.txt"; then
                continue
            fi
            printf 'restore %s %s\n' "$plr_lbl" "$plr_tbl" >> "$plr_log" 2>/dev/null || :
            plane_restore_table "$plr_src" "$plr_tbl" "$plr_tool" "$plr_restore" || plr_rc=1
        done
    done
    plane_restore_ip "$plr_dir" iprule4 4 rule iprule.txt "$plr_log" || plr_rc=1
    plane_restore_ip "$plr_dir" iprule6 6 rule iprule6.txt "$plr_log" || plr_rc=1
    plane_restore_ip "$plr_dir" iproute4 4 route "iproute$PLANE_TABLE.txt" "$plr_log" || plr_rc=1
    plane_restore_ip "$plr_dir" iproute6 6 route "iproute$PLANE_TABLE-6.txt" "$plr_log" || plr_rc=1
    return "$plr_rc"
}

# --- evidence backup --------------------------------------------------------

capture_backup() { # DIRECTORY
    cb_dir=$1
    if absent "$MIGRATION_BACKUP"; then bb mkdir -m 0700 -- "$MIGRATION_BACKUP" || return 1; fi
    private_dir "$MIGRATION_BACKUP" || return 1
    [ ! -e "$cb_dir" ] && [ ! -L "$cb_dir" ] || return 1
    bb mkdir -m 0700 -- "$cb_dir" || return 1
    private_dir "$cb_dir" || return 1
    regular "$CONFIG" || return 1
    bb cp -- "$CONFIG" "$cb_dir/base-config.json" || return 1
    # The legacy handoff owns the running generation; only copies are taken.
    regular "$ACTIVE" || return 1
    bb cp -- "$ACTIVE" "$cb_dir/active.json" || return 1
    cb_gen=$(active_generation) || return 1
    [ "$cb_gen" = "$HANDOFF/generations/${cb_gen##*/}" ] || return 1
    [ -d "$cb_gen" ] && [ ! -L "$cb_gen" ] || return 1
    for f in logical.json descriptor.json runtime.json process.json; do
        regular "$cb_gen/$f" || return 1
        bb cp -- "$cb_gen/$f" "$cb_dir/generation-$f" || return 1
    done
    printf '%s\n' "$cb_gen" > "$cb_dir/active-generation" || return 1
    for name in guardian watchdog xray; do
        cb_pid=$(proc_pid "$PHONE_ROOT/$name.pid" 2>/dev/null) || cb_pid=
        cb_start=
        [ -z "$cb_pid" ] || cb_start=$(proc_start "$cb_pid") || cb_start=
        [ -n "$cb_pid" ] || cb_pid=-
        [ -n "$cb_start" ] || cb_start=-
        printf '%s %s\n' "$cb_pid" "$cb_start" > "$cb_dir/pid-$name" || return 1
    done
    bb timeout -k 1 2 "$SS_BIN" -ltnp > "$cb_dir/listeners.txt" 2>/dev/null || return 1
    # The transparent data plane is captured before anything is stopped: these
    # files are both the evidence and the source used to rebuild a lost entry.
    firewall_snapshot "$cb_dir/firewall.txt" 4 || return 1
    firewall_snapshot "$cb_dir/firewall6.txt" 6 || note 'ipv6 firewall snapshot unavailable'
    ip_snapshot "$cb_dir/iprule.txt" 4 rule || return 1
    ip_snapshot "$cb_dir/iprule6.txt" 6 rule || note 'ipv6 rule snapshot unavailable'
    ip_snapshot "$cb_dir/iproute$PLANE_TABLE.txt" 4 route || return 1
    ip_snapshot "$cb_dir/iproute$PLANE_TABLE-6.txt" 6 route || note 'ipv6 route snapshot unavailable'
    cb_plane=$(bb mktemp "$STATE/.plane-capture.XXXXXXXX") || return 1
    if ! plane_entries "$cb_dir/firewall.txt" "$cb_plane"; then
        bb rm -f -- "$cb_plane"; return 1
    fi
    cb_n=$(bb wc -l < "$cb_plane" 2>/dev/null | bb tr -d ' ') || cb_n=0
    if [ "${cb_n:-0}" = 0 ]; then
        note 'captured firewall has no PH_BG_*/PH_SVC_* entries to preserve'
    fi
    bb rm -f -- "$cb_plane"
    for cb_f in "$cb_dir"/*; do
        [ -f "$cb_f" ] || continue
        bb chmod 600 "$cb_f" && bb chown 0:0 "$cb_f" || return 1
    done
    bb sync 2>/dev/null || true
    legacy_slot_listening "$cb_dir/listeners.txt"
}

archive_marker() { # TOKEN [DIR]
    am_tok=$1
    am_dir=${2:-}
    [ -n "$am_dir" ] || am_dir=$MIGRATION_BACKUP/$am_tok
    [ -d "$am_dir" ] || return 1
    bb mv -fT -- "$MIGRATION_MARKER" "$am_dir/migration.json" || return 1
    bb chmod 600 "$am_dir/migration.json" || return 1
    absent "$MIGRATION_MARKER"
}

# Backup directories without any proof file prove the run never stopped the
# legacy system or never reached a terminal phase, so they are residue of a
# crash before the marker was written. An archived marker, a committed proof or
# a rolled-back proof is evidence and must survive.
proof_present() { # PATH
    [ -e "$1" ] || [ -L "$1" ]
}

prune_orphans() {
    [ -d "$MIGRATION_BACKUP" ] || return 0
    for po_dir in "$MIGRATION_BACKUP"/*; do
        [ -d "$po_dir" ] && [ ! -L "$po_dir" ] || continue
        po_tok=${po_dir##*/}
        case $po_tok in ''|*[!0-9a-f]*) continue ;; esac
        [ "${#po_tok}" = 32 ] || continue
        if proof_present "$po_dir/migration.json" ||
           proof_present "$po_dir/migration.committed.json" ||
           proof_present "$po_dir/migration.rolled-back.json"; then
            continue
        fi
        bb rm -rf -- "$po_dir" || return 1
    done
}

# --- package runtime teardown ----------------------------------------------

guard_identity() {
    gi_pid=$(lock_field "$STATE/guard.lock.d" pid) || return 1
    gi_start=$(lock_field "$STATE/guard.lock.d" starttime) || return 1
    [ -d "/proc/$gi_pid" ] || return 1
    [ "$(proc_start "$gi_pid")" = "$gi_start" ] || return 1
    [ "$(proc_argv "$gi_pid" | bb sed -n '1p')" = "$ANDROID_SH" ] || return 1
    gi_cmd=$(bb tr '\000' ' ' < "/proc/$gi_pid/cmdline" 2>/dev/null) || return 1
    case $gi_cmd in *"$PACKAGE_DIR/platform/android/guard.sh"*) ;; *) return 1 ;; esac
    printf '%s:%s\n' "$gi_pid" "$gi_start"
}

guard_workers() { # SUPERVISOR PID
    for gw_d in /proc/[0-9]*; do
        gw_pid=${gw_d##*/}
        [ "$gw_pid" = "$1" ] && continue
        [ -r "$gw_d/cmdline" ] || continue
        gw_cmd=$(bb tr '\000' ' ' < "$gw_d/cmdline" 2>/dev/null) || continue
        case $gw_cmd in *"$PACKAGE_DIR/platform/android/guard.sh"*--worker*) ;; *) continue ;; esac
        gw_ppid=$(bb awk '{sub(/^.*\) /, ""); print $2}' "$gw_d/stat" 2>/dev/null) || continue
        [ "$gw_ppid" = "$1" ] || continue
        printf '%s\n' "$gw_pid"
    done
}

stop_guard() {
    sg_id=$(guard_identity 2>/dev/null) || sg_id=
    [ -n "$sg_id" ] || return 0
    sg_pid=${sg_id%%:*}; sg_start=${sg_id#*:}
    for gw_pid in $(guard_workers "$sg_pid"); do
        gw_start=$(proc_start "$gw_pid") || gw_start=
        [ -n "$gw_start" ] || continue
        stop_verified_pid "$gw_pid" "$gw_start" || return 1
    done
    stop_verified_pid "$sg_pid" "$sg_start"
}

# Records one package teardown step so a failed reclaim can be read afterwards.
# The package log directory is private (0700) and this file is forced to 0600;
# nothing here is printed into a caller's stdout.
rollback_record() {
    rr_file=$LOG_DIR/rollback.log
    note "$*"
    if printf '%s %s\n' "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$rr_file" 2>/dev/null; then
        bb chmod 600 "$rr_file" 2>/dev/null || :
    fi
    return 0
}

# Prints every live Xray whose argv is exactly `$XRAY_BIN run -config $CONFIG`
# and whose exec target is that same binary. A start that was killed between the
# spawn and the pidfile write leaves exactly this process behind.
# Only element-wise equality counts: the legacy generation run names
# handoff/generations/<id>/runtime.json, the health probe names
# state/probe-work/<run>/probe.json, and one extra argument makes a different
# argv. None of those can ever match, so no legacy or probe process is touched.
package_xray_strays() {
    for pxs_d in /proc/[0-9]*; do
        pxs_pid=${pxs_d##*/}
        case $pxs_pid in ''|*[!0-9]*) continue ;; esac
        [ -r "$pxs_d/cmdline" ] || continue
        pxs_argv=$(proc_argv "$pxs_pid" 2>/dev/null) || continue
        [ -n "$pxs_argv" ] || continue
        [ "$(printf '%s\n' "$pxs_argv" | bb sed -n '1p')" = "$XRAY_BIN" ] || continue
        [ "$(printf '%s\n' "$pxs_argv" | bb sed -n '2p')" = run ] || continue
        [ "$(printf '%s\n' "$pxs_argv" | bb sed -n '3p')" = -config ] || continue
        [ "$(printf '%s\n' "$pxs_argv" | bb sed -n '4p')" = "$CONFIG" ] || continue
        # Exactly four arguments; the comparison above is element-wise, never a
        # substring of a longer generation or probe command line.
        [ "$(printf '%s\n' "$pxs_argv" | bb wc -l)" = 4 ] || continue
        [ "$(bb readlink "$pxs_d/exe" 2>/dev/null)" = "$XRAY_BIN" ] || continue
        [ -n "$(proc_start "$pxs_pid")" ] || continue
        printf '%s\n' "$pxs_pid"
    done
}

# Stops every untracked instance of this package's Xray. A candidate whose start
# time cannot be read is left alone and fails the rollback instead: an identity
# that cannot be proven is never signalled.
reclaim_stray_xray() {
    rs_any=no
    for rs_pid in $(package_xray_strays); do
        rs_start=$(proc_start "$rs_pid") || rs_start=
        if [ -z "$rs_start" ]; then
            rollback_record "package: cannot prove the identity of the untracked Xray pid $rs_pid"
            return 1
        fi
        rs_any=yes
        rollback_record "package: stopping the untracked Xray pid $rs_pid"
        stop_verified_pid "$rs_pid" "$rs_start" ||
            { rollback_record "package: the untracked Xray pid $rs_pid did not stop"; return 1; }
    done
    [ "$rs_any" = no ] || rollback_record 'package: untracked Xray reclaimed'
    return 0
}

stop_package_runtime() {
    sp_id=$(xray_identity 2>/dev/null) || sp_id=
    if [ -n "$sp_id" ]; then
        stop_verified_pid "${sp_id%%:*}" "${sp_id#*:}" || return 1
    fi
    bb rm -f -- "$XRAY_PIDFILE" "$XRAY_STARTTIME_FILE" || return 1
    # A start killed between spawn and the pidfile write is invisible to
    # xray_identity above and would keep the slot ports.
    reclaim_stray_xray || return 1
    stop_guard || return 1
    absent "$XRAY_PIDFILE" && absent "$XRAY_STARTTIME_FILE" || return 1
    if [ -n "$(package_xray_strays)" ]; then
        rollback_record 'package: an untracked Xray survived the teardown'
        return 1
    fi
    if ! ports_released_owned "$(rollback_tolerated_pids)"; then
        rollback_record 'package: the slot ports are still bound by another process'
        return 1
    fi
    return 0
}

# --- legacy restore ---------------------------------------------------------

restore_base() { # DIRECTORY
    rb_dir=$1
    regular "$rb_dir/base-config.json" || return 1
    if bb cmp -s "$rb_dir/base-config.json" "$CONFIG"; then
        regular "$CONFIG" && [ "$(bb stat -c '%a:%u' "$CONFIG")" = '600:0' ] && return 0
    fi
    rb_tmp=$(bb mktemp "$STATE/.migration-base.XXXXXXXX") || return 1
    if ! bb cp -- "$rb_dir/base-config.json" "$rb_tmp" || ! bb chmod 600 "$rb_tmp" ||
       ! bb chown 0:0 "$rb_tmp" || ! bb mv -fT -- "$rb_tmp" "$CONFIG"; then
        bb rm -f -- "$rb_tmp"; return 1
    fi
    bb sync 2>/dev/null || true
    bb cmp -s "$rb_dir/base-config.json" "$CONFIG"
}

# Starts the legacy system again. Only the legacy control entry is a hard
# requirement: `control.sh start` failing means the legacy runtime did not come
# back. The legacy coordinator's own `ensure` is not a hard gate here — on this device
# it fails on its own bookkeeping (check reports unknown-chain-or-target /
# generation-mark-conflicts-with-firewall) while the legacy Xray it started is
# healthy, so its rc and output are kept as evidence in the backup directory and
# the caller is decided by verify_legacy alone.
start_legacy() { # DIRECTORY
    sl_dir=${1:-}
    if ! regular "$LEGACY_CONTROL"; then
        rollback_record "legacy: $LEGACY_CONTROL is missing; the legacy runtime cannot be started"
        return 1
    fi
    if [ ! -x "$LEGACY_CONTROL" ]; then
        rollback_record "legacy: $LEGACY_CONTROL is not executable; the legacy runtime cannot be started"
        return 1
    fi
    sl_log=/dev/null
    sl_ensure=/dev/null
    if [ -n "$sl_dir" ] && [ -d "$sl_dir" ] && [ ! -L "$sl_dir" ]; then
        # The legacy start output is evidence when the rollback fails; it stays
        # beside the backup and is never printed.
        sl_log=$sl_dir/rollback-control.log
        if ! : > "$sl_log" 2>/dev/null; then
            sl_log=/dev/null
        elif ! bb chmod 600 "$sl_log" 2>/dev/null; then
            sl_log=/dev/null
        fi
        # The coordinator's ensure output and rc are kept the same way: when the
        # rollback is later reported unconfirmed this file explains what the
        # legacy system said about itself.
        sl_ensure=$sl_dir/rollback-ensure.log
        if ! : > "$sl_ensure" 2>/dev/null; then
            sl_ensure=/dev/null
        elif ! bb chmod 600 "$sl_ensure" 2>/dev/null; then
            sl_ensure=/dev/null
        fi
    fi
    bb timeout -k 2 90 "$ANDROID_SH" "$LEGACY_CONTROL" start >>"$sl_log" 2>&1 || {
        rollback_record 'legacy: control.sh start failed; the legacy runtime did not come back'
        return 1
    }
    if regular "$LEGACY_RUNTIME"; then
        printf 'legacy: phone-handoff ensure\n' >> "$sl_log" 2>/dev/null || :
        sl_ensure_rc=0
        bb timeout -k 2 120 "$ANDROID_SH" "$LEGACY_RUNTIME" ensure >>"$sl_ensure" 2>&1 || sl_ensure_rc=$?
        # Recorded, never decisive: verify_legacy proves the supervisors, the
        # capture plane and the listeners, which is what a rollback needs.
        printf 'legacy: phone-handoff ensure rc=%s (informational; verify_legacy decides)\n' \
            "$sl_ensure_rc" >> "$sl_ensure" 2>/dev/null || :
        if [ "$sl_ensure_rc" != 0 ]; then
            rollback_record "legacy: phone-handoff ensure exited $sl_ensure_rc; verifying the legacy runtime anyway"
        fi
    fi
    return 0
}

# One legacy supervisor, identified by its script path and its shell. The pid
# recorded in the backup says what ran before the stop, not what must run now: a
# restart changes the pid, so the script is the identity. The interpreter is
# matched on its exec target, not on the argv[0] spelling, because the same
# script is started as `sh script` and as `busybox ash script`.
legacy_supervisor_running() { # SCRIPT
    lsu_script=$1
    regular "$lsu_script" || return 1
    for lsu_d in /proc/[0-9]*; do
        lsu_pid=${lsu_d##*/}
        case $lsu_pid in ''|*[!0-9]*) continue ;; esac
        [ -r "$lsu_d/cmdline" ] || continue
        lsu_argv=$(proc_argv "$lsu_pid" 2>/dev/null) || continue
        [ -n "$lsu_argv" ] || continue
        lsu_exe=$(bb readlink "$lsu_d/exe" 2>/dev/null) || continue
        case ${lsu_exe##*/} in
            sh|ash|dash|mksh|busybox) ;;
            *) continue ;;
        esac
        # Any argument equal to the script path, so a renamed copy cannot match.
        case " $(printf '%s\n' "$lsu_argv" | bb tr '\n' ' ') " in
            *" $lsu_script "*) ;;
            *) continue ;;
        esac
        [ -n "$(proc_start "$lsu_pid")" ] || continue
        return 0
    done
    return 1
}

# The normal legacy state is the guardian and the watchdog both running: the
# guardian restarts the runtime and the watchdog restarts the guardian. A restart
# that brings back only one of them leaves the legacy system unprotected.
verify_legacy_supervision() {
    legacy_supervisor_running "$PHONE_ROOT/guardian.sh" ||
        { note 'rollback: the legacy guardian is not running'; return 1; }
    legacy_supervisor_running "$PHONE_ROOT/watchdog.sh" ||
        { note 'rollback: the legacy watchdog is not running'; return 1; }
    return 0
}

# Every listener the recorded legacy Xray held before the migration must be back,
# owned by the restarted legacy Xray. The required set is derived from the
# capture by pid attribution: a port another process held at capture time (for
# example a foreign listener on a non-slot port) was never the legacy runtime's and is not required.
# Only when the capture recorded no owner is the conservative slot set used. The
# restarted runtime is accepted only when it carries the recorded generation (or
# the generation the legacy state itself now points at); a generation the backup
# never saw gets a fresh baseline instead of the old snapshot.
verify_legacy_once() { # DIRECTORY
    vl_dir=$1
    vl_probe=$(legacy_xray_probe 2>/dev/null) || vl_probe=
    [ -n "$vl_probe" ] || return 1
    vl_pid=${vl_probe%%:*}
    vl_rest=${vl_probe#*:}
    vl_gen=${vl_rest#*:}
    vl_rec=$(bb cat "$vl_dir/active-generation" 2>/dev/null) || vl_rec=
    vl_base=$vl_dir
    if [ -n "$vl_rec" ] && [ "$vl_gen" != "$vl_rec" ]; then
        vl_live=$(active_generation 2>/dev/null) || vl_live=
        if [ -z "$vl_live" ] || [ "$vl_gen" != "$vl_live" ]; then return 1; fi
        # The restarted runtime carries a generation the backup never captured.
        # Its own plane is the only truthful baseline: resample it once and never
        # replay entries the old generation needed.
        vl_base=$vl_dir/rebased-${vl_gen##*/}
        if [ ! -d "$vl_base" ]; then
            rollback_record "rollback: legacy generation $vl_gen differs from the backup; resampling the data plane as the baseline"
            plane_rebaseline "$vl_base" || return 1
        fi
    fi
    verify_legacy_supervision || return 1
    # The capture plane was recorded before the stop. A rollback that leaves a
    # PH_BG_*/PH_SVC_* jump, its order, the configured ip rule or a table route
    # missing is not a rollback: rebuild from the baseline and prove it, or
    # report unconfirmed with the remaining evidence.
    if ! dataplane_check "$vl_base"; then
        note 'rollback: the legacy data plane lost captured entries; rebuilding them from the baseline'
        plane_restore "$vl_base" || :
        if ! dataplane_check "$vl_base"; then
            rollback_record "rollback: the legacy data plane is still incomplete; see $vl_base/dataplane-missing.txt"
            return 1
        fi
    fi
    regular "$vl_dir/listeners.txt" || return 1
    vl_now=$STATE/.migration-listeners.$$
    if ! bb timeout -k 1 2 "$SS_BIN" -ltnp > "$vl_now" 2>/dev/null; then
        bb rm -f -- "$vl_now"; return 1
    fi
    vl_old=$(bb awk '$1 != "-" {print $1; exit}' "$vl_dir/pid-xray" 2>/dev/null) || vl_old=
    case $vl_old in ''|*[!0-9]*) vl_old= ;; esac
    vl_need=$STATE/.migration-need.$$
    : > "$vl_need" || { bb rm -f -- "$vl_now"; return 1; }
    if [ -n "$vl_old" ]; then
        bb awk -v pid="pid=$vl_old," '
            $1=="LISTEN" && index($0,pid) {n=split($4,x,":"); if (x[n] ~ /^[0-9]+$/) print x[n]}' \
            "$vl_dir/listeners.txt" | bb sort -u > "$vl_need" || :
    fi
    if [ ! -s "$vl_need" ]; then
        # Without a recorded owner the attribution is unknowable: keep the slot
        # ports as the conservative requirement.
        printf '%s\n' $SLOT_PORTS > "$vl_need" || :
    fi
    vl_rc=0
    while IFS= read -r vl_port; do
        [ -n "$vl_port" ] || continue
        case $vl_port in *[!0-9]*) continue ;; esac
        if ! bb awk -v want=":$vl_port" -v pid="pid=$vl_pid," '
                $1=="LISTEN" && index($0,pid) { n=split($4,x,":"); if (":" x[n]==want) f=1 }
                END {exit f?0:1}' "$vl_now"; then
            vl_rc=1; break
        fi
    done < "$vl_need"
    bb rm -f -- "$vl_now" "$vl_need"
    [ "$vl_rc" = 0 ] || note 'rollback: a legacy listener is missing'
    return "$vl_rc"
}

# The restarted legacy runtime binds its ports asynchronously, so the proof is
# retried for a bounded time before the rollback is called unconfirmed. Both the
# window and the interval are overridable for an isolated test root.
verify_legacy() { # DIRECTORY
    vl_total=${MIGRATION_VERIFY_TIMEOUT:-45}
    vl_interval=${MIGRATION_VERIFY_INTERVAL:-3}
    case $vl_total in ''|*[!0-9]*) vl_total=45 ;; esac
    case $vl_interval in ''|0|*[!0-9]*) vl_interval=3 ;; esac
    vl_spent=0
    while :; do
        if verify_legacy_once "$1"; then return 0; fi
        [ "$vl_spent" -lt "$vl_total" ] || break
        bb sleep "$vl_interval"
        vl_spent=$((vl_spent + vl_interval))
    done
    note 'rollback: the legacy system did not verify within the retry window'
    return 1
}

# Rolling back the 'prepared' phase: the legacy system was never stopped, so a
# rollback there is proof, not repair. The base config is restored if a crash
# already replaced it, the legacy system is verified in place, and the marker is
# archived beside its backup. Nothing is restarted unless the legacy system is
# actually unhealthy, and the captured backup is never deleted.
do_rollback_prepared() { # REASON TOKEN DIR CLEAR-PENDING
    drp_reason=$1; drp_token=$2; drp_dir=$3; drp_clear=$4
    note "rollback: $drp_reason"
    if ! bb cmp -s "$drp_dir/base-config.json" "$CONFIG"; then
        note 'rollback: the base config differs from the backup; restoring it'
        restore_base "$drp_dir" || {
            migration_marker_write rollback-unconfirmed "$drp_token" "$drp_dir" || :
            note "rollback-unconfirmed; evidence kept in $drp_dir"
            return 1
        }
    fi
    drp_ok=no
    if verify_legacy "$drp_dir"; then
        drp_ok=yes
    elif stop_package_runtime && start_legacy "$drp_dir" && verify_legacy "$drp_dir"; then
        drp_ok=yes
    fi
    if [ "$drp_ok" != yes ]; then
        migration_marker_write rollback-unconfirmed "$drp_token" "$drp_dir" || :
        note "rollback-unconfirmed; evidence kept in $drp_dir"
        return 1
    fi
    if [ "$drp_clear" = 1 ]; then
        bb rm -f -- "$STATE/pending.json" || return 1
    fi
    archive_marker "$drp_token" "$drp_dir" || return 1
    note 'rollback: the legacy system was never stopped; the prepared marker is archived'
}

do_rollback() { # REASON [CLEAR-PENDING]
    dr_reason=${1:-unknown}
    dr_clear=${2:-0}
    dr_token=$(migration_token 2>/dev/null) || dr_token=
    [ -n "$dr_token" ] || return 1
    dr_dir=$(migration_backup_dir 2>/dev/null) || dr_dir=
    [ -n "$dr_dir" ] || dr_dir=$MIGRATION_BACKUP/$dr_token
    dr_phase=$(migration_phase 2>/dev/null) || dr_phase=
    note "rollback: $dr_reason"
    # 'prepared' stopped nothing, so the package teardown/legacy restart sequence
    # below would be a needless outage. Retire the transaction in place instead.
    if [ "$dr_phase" = prepared ]; then
        if [ ! -d "$dr_dir" ] || [ -L "$dr_dir" ]; then
            note 'rollback: the prepared backup directory is missing'
            migration_marker_write rollback-unconfirmed "$dr_token" "$dr_dir" || :
            return 1
        fi
        do_rollback_prepared "$dr_reason" "$dr_token" "$dr_dir" "$dr_clear" || return 1
        return 0
    fi
    dr_ok=no
    # A rollback that is rerun on a device already back on the legacy system must
    # not tear anything down: nothing of this package is running and the legacy
    # runtime that owns the slot ports verifies. Calling the package teardown
    # first would inspect the very ports the legacy Xray legitimately holds.
    dr_id=$(xray_identity 2>/dev/null) || dr_id=
    dr_stray=$(package_xray_strays) || dr_stray=
    dr_probe=$(legacy_xray_probe 2>/dev/null) || dr_probe=
    if [ -z "$dr_id" ] && [ -z "$dr_stray" ] && [ -n "$dr_probe" ] &&
       [ -d "$dr_dir" ] && verify_legacy "$dr_dir"; then
        dr_ok=yes
    elif stop_package_runtime && restore_base "$dr_dir" && start_legacy "$dr_dir" && verify_legacy "$dr_dir"; then
        dr_ok=yes
    fi
    if [ "$dr_ok" = yes ]; then
        # Only a rollback that runs outside the core transaction may retire the
        # barrier it left behind; the core owns its own pending state.
        if [ "$dr_clear" = 1 ]; then
            bb rm -f -- "$STATE/pending.json" || return 1
        fi
        migration_marker_write rolled-back "$dr_token" "$dr_dir" || return 1
        rollback_proof "$dr_dir" || note 'rollback: could not store the rolled-back proof'
        note 'rollback: legacy system verified'
        return 0
    fi
    migration_marker_write rollback-unconfirmed "$dr_token" "$dr_dir" || :
    note "rollback-unconfirmed; evidence kept in $dr_dir"
    return 1
}

# Copy of the terminal rolled-back marker beside the evidence, so pruning keeps
# this directory even after the marker itself is archived elsewhere.
rollback_proof() { # DIRECTORY
    rp_dir=$1
    regular "$MIGRATION_MARKER" || return 1
    [ -d "$rp_dir" ] && [ ! -L "$rp_dir" ] || return 1
    rp_tmp=$(bb mktemp "$rp_dir/.rolled-back.XXXXXXXX") || return 1
    if ! bb cp -- "$MIGRATION_MARKER" "$rp_tmp" || ! bb chmod 600 "$rp_tmp" ||
       ! bb chown 0:0 "$rp_tmp" || ! bb mv -fT -- "$rp_tmp" "$rp_dir/migration.rolled-back.json"; then
        bb rm -f -- "$rp_tmp"; return 1
    fi
    bb sync 2>/dev/null || true
    regular "$rp_dir/migration.rolled-back.json"
}

# Every port this pid listens on, as a JSON array. The committed marker records
# it so a later prepare can prove that a left-over committed marker describes
# the runtime that is actually running.
slot_listeners() { # PID
    sl_file=$STATE/.migration-listen.$$
    if ! bb timeout -k 1 2 "$SS_BIN" -ltnp > "$sl_file" 2>/dev/null; then
        bb rm -f -- "$sl_file"; return 1
    fi
    sl_json=$(bb awk -v pid="pid=$1," '
        $1=="LISTEN" && index($0,pid) { n=split($4,x,":"); if (x[n] ~ /^[0-9]+$/) print x[n] }' \
        "$sl_file" | bb sort -un | "$JQ_BIN" -R . | "$JQ_BIN" -cs .) || {
        bb rm -f -- "$sl_file"; return 1
    }
    bb rm -f -- "$sl_file"
    [ -n "$sl_json" ] || return 1
    printf '%s\n' "$sl_json"
}

committed_document() { # TOKEN BACKUP IDENTITY LISTENERS
    cdd_boot=$(boot_id) || return 1
    "$JQ_BIN" -cn --arg t "$1" --arg b "$cdd_boot" --arg d "$2" --arg x "$3" --argjson l "$4" \
        '{schema:1,phase:"committed",token:$t,boot_id:$b,backup:$d,xray:$x,listeners:$l}'
}

# Publishes the committed proof into the backup directory first and only then
# the committed marker, so a failed marker removal always leaves provable state
# behind. Both files carry the same document.
commit_publish() { # TOKEN BACKUP IDENTITY LISTENERS
    cp_tok=$1; cp_dir=$2; cp_id=$3; cp_ports=$4
    cp_proof=$cp_dir/migration.committed.json
    cp_tmp=$(bb mktemp "$cp_dir/.committed.XXXXXXXX") || return 1
    if ! committed_document "$cp_tok" "$cp_dir" "$cp_id" "$cp_ports" > "$cp_tmp" ||
       ! bb chmod 600 "$cp_tmp" || ! bb chown 0:0 "$cp_tmp" ||
       ! bb mv -fT -- "$cp_tmp" "$cp_proof"; then
        bb rm -f -- "$cp_tmp"; return 1
    fi
    bb sync 2>/dev/null || true
    regular "$cp_proof" || return 1
    cp_mtmp=$(bb mktemp "$STATE/.migration.XXXXXXXX") || return 1
    if ! committed_document "$cp_tok" "$cp_dir" "$cp_id" "$cp_ports" > "$cp_mtmp" ||
       ! bb chmod 600 "$cp_mtmp" || ! bb chown 0:0 "$cp_mtmp" ||
       ! bb mv -fT -- "$cp_mtmp" "$MIGRATION_MARKER"; then
        bb rm -f -- "$cp_mtmp"; return 1
    fi
    bb sync 2>/dev/null || true
    [ "$(migration_phase 2>/dev/null)" = committed ]
}

# A committed marker whose unlink failed would otherwise block every later run.
# When it describes exactly the package runtime that is running now, the
# migration is already complete: archive the marker and let the caller continue.
converge_committed() { # BACKUP-DIR
    cvc_dir=$1
    cvc_id=$(xray_identity 2>/dev/null) || return 1
    cvc_rec=$(marker_field xray 2>/dev/null) || return 1
    [ "$cvc_id" = "$cvc_rec" ] || return 1
    cvc_want=$("$JQ_BIN" -c '.listeners | select(type=="array")' "$MIGRATION_MARKER" 2>/dev/null) || return 1
    cvc_now=$(slot_listeners "${cvc_id%%:*}") || return 1
    [ "$cvc_now" = "$cvc_want" ] || return 1
    listeners_ready "$cvc_id" || return 1
    cvc_tok=$(migration_token 2>/dev/null) || return 1
    archive_marker "$cvc_tok" "$cvc_dir"
}

do_commit() {
    dc_phase=$(migration_phase 2>/dev/null) || refuse 'commit: migration marker missing'
    dc_token=$(migration_token 2>/dev/null) || refuse 'commit: migration marker invalid'
    dc_dir=$(migration_backup_dir 2>/dev/null) || dc_dir=
    case $dc_phase in
        committed)
            # The committed proof and marker already exist; only the marker
            # unlink is outstanding. Retry it instead of re-proving the runtime.
            [ -n "$dc_dir" ] && regular "$dc_dir/migration.committed.json" ||
                refuse 'commit: committed proof missing; the marker is the only record left'
            migration_marker_remove "$dc_token" ||
                refuse "commit: marker removal failed; proof kept in $dc_dir/migration.committed.json; rerun 'migrate.sh commit' to retry"
            printf 'migration: committed\n'
            return 0 ;;
        verifying|config-replaced) ;;
        *) refuse "commit: phase $dc_phase" ;;
    esac
    dc_id=$(xray_identity 2>/dev/null) || refuse 'commit: package Xray not verified'
    listeners_ready "$dc_id" || refuse 'commit: package listeners not verified'
    [ -n "$dc_dir" ] && [ -d "$dc_dir" ] && [ ! -L "$dc_dir" ] ||
        refuse 'commit: backup directory missing'
    dc_ports=$(slot_listeners "${dc_id%%:*}") || refuse 'commit: listener capture failed'
    commit_publish "$dc_token" "$dc_dir" "$dc_id" "$dc_ports" ||
        refuse 'commit: could not publish the committed proof'
    migration_marker_remove "$dc_token" ||
        refuse "commit: marker removal failed; proof kept in $dc_dir/migration.committed.json; rerun 'migrate.sh commit' to retry"
    printf 'migration: committed\n'
}

# --- prepare ----------------------------------------------------------------

# Hard gate before anything of the legacy system is touched: the legacy Xray the
# legacy pidfile names must be the exact process of the generation the legacy
# coordinator points at (pidfile + start time + argv + exec target), and both
# legacy supervisors must have a live process behind their pidfile. A rollback
# restarts this very legacy system, so a prepare that cannot prove its identity
# must not stop anything: it would leave a stopped supervision and a runtime on
# the slot ports that the rollback cannot own.
prepare_legacy_gate() {
    plg_id=$(legacy_xray_identity 2>/dev/null) || plg_id=
    [ -n "$plg_id" ] || return 1
    for plg_name in guardian watchdog; do
        plg_pid=$(proc_pid "$PHONE_ROOT/$plg_name.pid" 2>/dev/null) || plg_pid=
        [ -n "$plg_pid" ] || return 1
        [ -d "/proc/$plg_pid" ] || return 1
        plg_start=$(proc_start "$plg_pid") || plg_start=
        [ -n "$plg_start" ] || return 1
    done
    return 0
}

stopped_ports_free() {
    spf_n=0
    while [ "$spf_n" -lt 5 ]; do
        ports_clear && return 0
        bb sleep 1; spf_n=$((spf_n+1))
    done
    return 1
}

# The legacy runtime must be gone and must not come back, no legacy writer may
# reappear, and every captured capture-plane entry must still be present.
# Missing firewall entries are rebuilt from the backup; anything still missing is
# a failure for the caller, which then rolls back.
post_stop_gate() { # BACKUP-DIR
    psg_dir=$1
    confirm_legacy_stopped || return 1
    rule_app_quiet || return 1
    if ! dataplane_check "$psg_dir"; then
        note 'legacy data plane lost captured entries; rebuilding them from the backup'
        plane_restore "$psg_dir" || :
        dataplane_check "$psg_dir" || return 1
    fi
    legacy_supervisors_absent || return 1
    if legacy_xray_running; then return 1; fi
    stopped_ports_free
}

# Any failure after the durable marker exists means the legacy system may already
# be partly stopped, so the only correct result is a verified rollback. A
# rollback whose data plane cannot be proven is recorded as unconfirmed and the
# evidence stays in the backup directory.
prepare_abort() { # REASON
    pa_reason=$1
    # Release the transaction record before restoring the legacy system, so a
    # concurrent apply is not refused for the whole rollback.
    apply_locks_release
    note "prepare: $pa_reason"
    pa_token=$(migration_token 2>/dev/null) || pa_token=
    pa_dir=$(migration_backup_dir 2>/dev/null) || pa_dir=
    if [ -n "$pa_dir" ] && [ -d "$pa_dir" ]; then
        if ! dataplane_check "$pa_dir"; then
            note 'prepare: the legacy data plane differs from the backup'
        fi
    fi
    if do_rollback "prepare-$pa_reason" 0; then
        if [ -z "$pa_dir" ] || [ ! -d "$pa_dir" ] || dataplane_check "$pa_dir"; then
            exit 3
        fi
        if [ -n "$pa_token" ]; then
            migration_marker_write rollback-unconfirmed "$pa_token" "$pa_dir" || :
        fi
        note 'rollback-unconfirmed: the legacy data plane was not restored'
        exit 1
    fi
    exit 1
}

do_prepare() {
    boot_registered && apply_allowed || refuse 'prepare: package disabled or not boot-registered'
    private_dir "$STATE" || refuse 'prepare: invalid package state'
    absent "$PHONE_ROOT/pool/state/transaction-dir" || refuse 'prepare: legacy transaction pending'
    if [ -e "$MIGRATION_MARKER" ] || [ -L "$MIGRATION_MARKER" ]; then
        [ "${MIGRATION_SWITCH:-0}" = 1 ] || refuse 'prepare: unfinished migration'
        dp_phase=$(migration_phase 2>/dev/null) || refuse 'prepare: migration marker invalid'
        dp_token=$(migration_token 2>/dev/null) || refuse 'prepare: migration marker invalid'
        dp_dir=$(migration_backup_dir 2>/dev/null) || dp_dir=
        case $dp_phase in
            prepared)
                # Nothing was stopped: the transaction is interrupted between
                # its durable marker and the pre-write gate. The same backup is
                # reused (a second capture would overwrite the evidence a
                # rollback depends on) and the legacy system is re-proven, so a
                # resumed run is identical to the one that never crashed.
                [ -n "$dp_dir" ] && [ -d "$dp_dir" ] && [ ! -L "$dp_dir" ] ||
                    refuse 'prepare: backup directory missing'
                regular "$dp_dir/base-config.json" || refuse 'prepare: backup incomplete'
                regular "$dp_dir/firewall.txt" || refuse 'prepare: evidence backup incomplete'
                if ! bb cmp -s "$dp_dir/base-config.json" "$CONFIG"; then
                    note 'resume: base config already replaced; restoring the legacy system'
                    lock_acquire "$STATE/apply.lock.d" "$STATE" || refuse 'resume: apply lock busy'
                    trap 'lock_release "$STATE/apply.lock.d"' 0
                    do_rollback resume-base-replaced 1 || exit 1
                    lock_release "$STATE/apply.lock.d"
                    trap - 0
                    exit 3
                fi
                aal_rc=0
                apply_locks_acquire || aal_rc=$?
                case $aal_rc in
                    0) ;;
                    75) busy 'prepare: apply busy' ;;
                    *) refuse 'prepare: apply lock unavailable' ;;
                esac
                trap 'apply_locks_release' 0
                if ! rule_app_quiet; then
                    apply_locks_release; trap - 0
                    refuse 'prepare: rule-app writer busy'
                fi
                if ! prepare_legacy_gate; then
                    apply_locks_release; trap - 0
                    refuse 'prepare: the legacy xray identity or a legacy supervisor does not match the recorded state'
                fi
                apply_locks_release
                trap - 0
                printf 'migration: prepared %s\n' "$dp_token"
                return 0 ;;
            stopping-old)
                [ -n "$dp_dir" ] && [ -d "$dp_dir" ] || refuse 'prepare: backup directory missing'
                regular "$dp_dir/base-config.json" || refuse 'prepare: backup incomplete'
                regular "$dp_dir/firewall.txt" || refuse 'prepare: evidence backup incomplete'
                if ! bb cmp -s "$dp_dir/base-config.json" "$CONFIG"; then
                    note 'resume: base config already replaced; restoring the legacy system'
                    # The crashed transaction's lock is stale residue here; the
                    # same lock guarantees no other apply is mid-flight.
                    lock_acquire "$STATE/apply.lock.d" "$STATE" || refuse 'resume: apply lock busy'
                    trap 'lock_release "$STATE/apply.lock.d"' 0
                    do_rollback resume-base-replaced 1 || exit 1
                    lock_release "$STATE/apply.lock.d"
                    trap - 0
                    exit 3
                fi
                # Nothing is stopped twice: the helpers tolerate an already
                # stopped runtime, and the gate proves the plane survived. The
                # transaction record is held here as well, so a second migration
                # entry cannot walk into a core that is already replacing the
                # configuration.
                aal_rc=0
                apply_locks_acquire || aal_rc=$?
                case $aal_rc in
                    0) ;;
                    75) busy 'prepare: apply busy' ;;
                    *) refuse 'prepare: apply lock unavailable' ;;
                esac
                trap 'apply_locks_release' 0
                rule_app_quiet || prepare_abort 'rule-app writer busy'
                stop_legacy_supervision || prepare_abort 'legacy supervisor stop unconfirmed'
                stop_legacy_runtime || prepare_abort 'legacy runtime stop unconfirmed'
                post_stop_gate "$dp_dir" || prepare_abort 'legacy data plane not intact'
                apply_locks_release
                trap - 0
                printf 'migration: resumed %s\n' "$dp_token"
                return 0 ;;
            config-replaced|verifying)
                note 'resume: interrupted after the config replacement; rolling back'
                lock_acquire "$STATE/apply.lock.d" "$STATE" || refuse 'resume: apply lock busy'
                trap 'lock_release "$STATE/apply.lock.d"' 0
                do_rollback "resume-$dp_phase" 1 || exit 1
                lock_release "$STATE/apply.lock.d"
                trap - 0
                exit 3 ;;
            committed)
                # A committed marker left behind by a failed unlink is proof of
                # a finished migration, not a reason to block this device
                # forever. Converge only when it describes the runtime that is
                # running now; anything else is a refusal.
                [ -n "$dp_dir" ] && [ -d "$dp_dir" ] && [ ! -L "$dp_dir" ] ||
                    refuse 'prepare: committed marker backup missing'
                if converge_committed "$dp_dir"; then
                    note "resume: archived the committed marker for $dp_token; the migration is complete"
                    printf 'migration: converged %s\n' "$dp_token"
                    return 0
                fi
                refuse 'prepare: committed marker does not match the running package runtime' ;;
            rolled-back|rollback-unconfirmed)
                archive_marker "$dp_token" "$dp_dir" || refuse 'prepare: could not archive the finished marker'
                note "archived the previous $dp_phase marker"
                ;;
            *)
                refuse 'prepare: unknown migration phase' ;;
        esac
    fi
    dp_token=$(new_token) || refuse 'prepare: token generation failed'
    dp_dir=$MIGRATION_BACKUP/$dp_token
    # A busy legacy writer is refused before any evidence is taken and before
    # anything is stopped, so a refused prepare cannot disturb the old system.
    rule_app_quiet || refuse 'prepare: rule-app writer busy'
    # The same record the core takes. A plain apply or guard inbox apply that is
    # already running keeps the lock, so this prepare refuses (75) instead of
    # recording a transaction underneath it. The record is held until the
    # durable marker exists, then released so the core can take it for the
    # configuration replacement.
    aal_rc=0
    apply_locks_acquire || aal_rc=$?
    case $aal_rc in
        0) ;;
        75) busy 'prepare: apply busy' ;;
        *) refuse 'prepare: apply lock unavailable' ;;
    esac
    trap 'apply_locks_release' 0
    # The marker is re-read under the lock: another prepare that started
    # between the first check and the lock acquisition is not overtaken.
    if [ -e "$MIGRATION_MARKER" ] || [ -L "$MIGRATION_MARKER" ]; then
        refuse 'prepare: migration already started'
    fi
    rule_app_quiet || refuse 'prepare: rule-app writer busy'
    prune_orphans || refuse 'prepare: could not prune residue backups'
    capture_backup "$dp_dir" || refuse 'prepare: evidence backup failed'
    # Nothing is ever stopped before the legacy system is proven to be the one a
    # rollback would restart. The identity gate runs after the evidence exists
    # (its pid-<name> files make a later diff readable) and before the marker, so
    # a refusal here leaves no durable migration state behind.
    if ! prepare_legacy_gate; then
        bb rm -rf -- "$dp_dir" 2>/dev/null || :
        bb rmdir -- "$MIGRATION_BACKUP" 2>/dev/null || :
        refuse 'prepare: the legacy xray identity or a legacy supervisor does not match the recorded state'
    fi
    printf '%s\n' "$dp_token" > "$dp_dir/token" && bb chmod 600 -- "$dp_dir/token" ||
        refuse 'prepare: cannot record the migration token'
    bb sync 2>/dev/null || true
    # 'prepared' is the end of this entry point. The legacy supervision, the
    # legacy Xray and its ports stay exactly as they are; stop-legacy runs from
    # the pre-write gate once the candidate is sampled, built and tested, which
    # is what keeps the offline window down to the listener hand-over.
    migration_marker_write prepared "$dp_token" "$dp_dir" || refuse 'prepare: marker write failed'
    apply_locks_release
    trap - 0
    printf 'migration: prepared %s\n' "$dp_token"
}

# --- stop-legacy -------------------------------------------------------------

# Called by the pre-write gate after the candidate is tested and immediately
# before the base config is replaced. 'prepared' is the only starting phase; an
# interrupted stop ('stopping-old') is accepted so a crash mid-stop resumes.
# The marker is advanced before anything is signalled, so a crash never looks
# like a clean prepare and the same backup is resumed instead of recaptured.
do_stop_legacy() {
    sl_phase=$(migration_phase 2>/dev/null) || refuse 'stop-legacy: migration marker missing'
    case $sl_phase in
        prepared|stopping-old) ;;
        *) refuse "stop-legacy: phase $sl_phase" ;;
    esac
    sl_token=$(migration_token 2>/dev/null) || refuse 'stop-legacy: migration marker invalid'
    sl_dir=$(migration_backup_dir 2>/dev/null) || sl_dir=
    [ -n "$sl_dir" ] && [ -d "$sl_dir" ] && [ ! -L "$sl_dir" ] ||
        refuse 'stop-legacy: backup directory missing'
    regular "$sl_dir/base-config.json" || refuse 'stop-legacy: backup incomplete'
    regular "$sl_dir/firewall.txt" || refuse 'stop-legacy: evidence backup incomplete'
    # A replaced base config means the core already passed the gate: stopping the
    # legacy system now would be a rollback decision, not a stop decision.
    bb cmp -s "$sl_dir/base-config.json" "$CONFIG" || refuse 'stop-legacy: base config already replaced'
    # The core owns the transaction record while it calls the gate; a standalone
    # run takes the same record so this step never races an apply (or a second
    # stop) and never releases one that is already in flight.
    sl_borrowed=no
    case $(lock_status "$APPLY_LOCK_DIR") in
        absent|stale)
            sl_rc=0
            apply_locks_acquire || sl_rc=$?
            case $sl_rc in
                0) sl_borrowed=yes; trap 'apply_locks_release' 0 ;;
                75) busy 'stop-legacy: apply busy' ;;
                *) refuse 'stop-legacy: apply lock unavailable' ;;
            esac ;;
        busy)
            sl_owner=$(lock_field "$APPLY_LOCK_DIR" pid 2>/dev/null) || sl_owner=
            [ -n "$sl_owner" ] && apply_lock_owner_is_ancestor "$sl_owner" ||
                busy 'stop-legacy: apply busy' ;;
        *) refuse 'stop-legacy: apply lock unavailable' ;;
    esac
    if [ "$sl_phase" = prepared ]; then
        # No legacy process has been touched yet: a busy writer is a plain
        # refusal, and the caller retires the prepared marker without an outage.
        rule_app_quiet || refuse 'stop-legacy: rule-app writer busy'
    else
        # The stop may already be half done; a busy writer cannot be left with a
        # stopped legacy system, so this is an abort that restores it.
        rule_app_quiet || prepare_abort 'rule-app writer busy'
    fi
    migration_marker_write stopping-old "$sl_token" "$sl_dir" ||
        prepare_abort 'stop-legacy marker write failed'
    stop_legacy_supervision || prepare_abort 'legacy supervisor stop unconfirmed'
    stop_legacy_runtime || prepare_abort 'legacy runtime stop unconfirmed'
    post_stop_gate "$sl_dir" || prepare_abort 'legacy data plane not intact'
    [ "$sl_borrowed" = no ] || { apply_locks_release; trap - 0; }
    printf 'migration: stopped %s\n' "$sl_token"
}

# --- full transition (optional component) -----------------------------------
# `migrate.sh run --device ID --inbox DIR` performs the whole legacy transition
# for one frozen inbox directory: prepare, core apply with the migration marker
# exported, then commit or rollback by the recorded phase. It is the only entry
# that needs the legacy system present; a fresh enterprise install never calls
# it.
run_migration() {
    rm_device= rm_inbox=
    while [ "$#" -gt 0 ]; do
        case $1 in
            --device) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$rm_device" ] || refuse 'usage: migrate.sh run --device ID --inbox DIR'; rm_device=$2; shift 2 ;;
            --inbox) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$rm_inbox" ] || refuse 'usage: migrate.sh run --device ID --inbox DIR'; rm_inbox=$2; shift 2 ;;
            *) refuse 'usage: migrate.sh run --device ID --inbox DIR' ;;
        esac
    done
    [ -n "$rm_device" ] && [ -n "$rm_inbox" ] || refuse 'usage: migrate.sh run --device ID --inbox DIR'
    valid_device "$rm_device" || refuse 'invalid device id'
    regular "$rm_inbox/devices.json" && regular "$rm_inbox/snapshot.json" && regular "$rm_inbox/rules.json" ||
        refuse 'inbox is incomplete'
    "$JQ_BIN" -es --arg id "$rm_device" --arg c "$CONFIG" --arg s "$STATE" \
        --arg d "$PACKAGE_DIR" --argjson p "$HEALTH_PORT" '
        select(length==1) | [.[0].devices[] | select(.id==$id)] | select(length==1) | .[0] |
        .platform=="android" and .paths.config==$c and .paths.state==$s and
        .paths.package==$d and .health_port==$p' "$rm_inbox/devices.json" >/dev/null 2>&1 ||
        refuse 'device entry does not match installed paths'
    MIGRATION_SWITCH=1; export MIGRATION_SWITCH
    mrc=0; do_prepare || mrc=$?
    case $mrc in
        0) ;;
        3) exit 3 ;;
        75) exit 75 ;;
        *) refuse 'prepare failed' ;;
    esac
    if absent "$MIGRATION_MARKER"; then
        refuse 'no migration marker after prepare'
    fi
    rm_token=$(migration_token 2>/dev/null) || refuse 'migration marker invalid'
    PLATFORM_MIGRATION_MARKER=$MIGRATION_MARKER
    PLATFORM_MIGRATION_TOKEN=$rm_token
    PLATFORM_ROLLBACK=$adapter/migrate.sh
    PLATFORM_PRE_WRITE_GATE=$PACKAGE_DIR/platform/android/pre-write-gate.sh
    PLATFORM_DIR=$PACKAGE_DIR/platform/android
    JQ=$JQ_BIN; XRAY=$XRAY_BIN
    export PLATFORM_MIGRATION_MARKER PLATFORM_MIGRATION_TOKEN PLATFORM_ROLLBACK \
        PLATFORM_PRE_WRITE_GATE PLATFORM_DIR JQ XRAY JQ_BIN XRAY_BIN
    export APPLY_SETTLE_SECONDS SAMPLE_PORT_WINDOW_START SAMPLE_PORT_WINDOW_END
    export HEALTH_TIMEOUT BUSYBOX_BIN
    rc=0
    "$ANDROID_SH" "$PACKAGE_DIR/core/apply.sh" --device "$rm_device" --inbox "$rm_inbox" \
        --state "$STATE" --base-config "$CONFIG" || rc=$?
    rm_phase=$(migration_phase 2>/dev/null) || rm_phase=
    if [ "$rc" = 0 ]; then
        case $rm_phase in
            config-replaced|verifying|committed)
                "$ANDROID_SH" "$adapter/migrate.sh" commit >/dev/null || refuse 'commit failed' ;;
            *)
                "$ANDROID_SH" "$adapter/migrate.sh" rollback "apply-no-change-${rm_phase:-none}" 1 >/dev/null 2>&1 || :
                refuse 'migration not applied' ;;
        esac
    else
        case $rm_phase in
            rolled-back|rollback-unconfirmed) ;;
            *)
                "$ANDROID_SH" "$adapter/migrate.sh" rollback "${rm_phase:-unknown}" 1 >/dev/null 2>&1 || : ;;
        esac
    fi
    exit "$rc"
}

case ${1:-} in
    prepare) [ "$#" -eq 1 ] || refuse 'usage: migrate.sh prepare'; do_prepare ;;
    stop-legacy) [ "$#" -eq 1 ] || refuse 'usage: migrate.sh stop-legacy'; do_stop_legacy ;;
    rollback) [ "$#" -le 3 ] || refuse 'usage: migrate.sh rollback [REASON] [CLEAR-PENDING]'; do_rollback "${2:-unknown}" "${3:-0}" ;;
    commit) [ "$#" -eq 1 ] || refuse 'usage: migrate.sh commit'; do_commit ;;
    run) shift; run_migration "$@" ;;
    status)
        [ "$#" -eq 1 ] || refuse 'usage: migrate.sh status'
        if [ -e "$MIGRATION_MARKER" ] || [ -L "$MIGRATION_MARKER" ]; then
            migration_phase || refuse 'status: invalid migration marker'
        else
            printf 'none\n'
        fi ;;
    *) printf '%s\n' 'Usage: migrate.sh prepare|stop-legacy|rollback [REASON]|commit|status|run --device ID --inbox DIR' >&2; exit 2 ;;
esac
exit 0
