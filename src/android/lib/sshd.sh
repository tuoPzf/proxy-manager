#!/system/bin/sh
# Phone sshd supervision, split out of lib/common.sh.
#
# SSH is an operations channel and nothing more: the guard makes sure the
# configured port has a listener. The port comes from the configuration
# (SSHD_PORT) and then from the Port line of sshd_config; when neither yields a
# number the port is unknown and nothing is started, because a guessed port is a
# listener the operator did not ask for. The guard never takes over a listener,
# never adopts or reclaims a daemon and never signals sshd or any listening
# owner: no signal is sent at all. A foreign listener on the port is left alone
# and a daemon that is alive but still binding is only reported. The ssh tree is
# not written to; a missing binary is a normal machine.
#
# Nothing here waits. A spawn forks the daemon and returns at once, so no tick
# carries a wait, a deadline or a second clock; readiness is what the next tick
# observes. A failed check is a log line, never a data-plane gate: when the
# kernel socket table proves nothing the answer is unknown, and an unknown answer
# never starts a daemon.

# The configured port: SSHD_PORT from config/android.conf first, then the Port
# line of SSHD_CONFIG. When neither source yields a usable number the answer is
# "unknown" -- never a guess, and a fixed port is not a compiled-in default. The
# caller must treat "unknown" as "no port to supervise" and start nothing. Only
# the number is ever printed; the file itself is never echoed or copied.
sshd_port() {
    case ${SSHD_PORT:-} in
        '') ;;
        *)
            if valid_port "$SSHD_PORT"; then
                printf '%s\n' "$SSHD_PORT"
                return 0
            fi
            ;;
    esac
    sp_port=
    if regular "$SSHD_CONFIG"; then
        sp_port=$(bb awk '
            /^[ \t]*Port[ \t=]/ {
                line = $0
                sub(/#.*/, "", line)
                sub(/\r$/, "", line)
                sub(/^[ \t]*Port[ \t=]*/, "", line)
                sub(/[ \t]+$/, "", line)
                if (line ~ /^[0-9]+$/ && line + 0 > 0 && line + 0 <= 65535) {
                    print line
                    exit
                }
            }' "$SSHD_CONFIG" 2>/dev/null) || sp_port=
    fi
    if valid_port "$sp_port"; then
        printf '%s\n' "$sp_port"
        return 0
    fi
    printf 'unknown\n'
}

# Is anybody listening on PORT: prints yes, no or unknown, from /proc/net/tcp
# and /proc/net/tcp6 directly. Each table is judged on its own; "no" is only
# printed when both tables were read, both parsed and neither held a match.
# Says nothing about who owns the socket: only the port and LISTEN are matched.
sshd_proc_listen() { # PORT
    case $1 in ''|*[!0-9]*) printf 'unknown\n'; return 0 ;; esac
    [ "$1" -gt 0 ] && [ "$1" -lt 65536 ] || { printf 'unknown\n'; return 0; }
    spp_hex=$(bb awk -v p="$1" 'BEGIN { printf "%04X\n", p + 0 }') ||
        { printf 'unknown\n'; return 0; }
    case $spp_hex in
        [0-9A-F][0-9A-F][0-9A-F][0-9A-F]) ;;
        *) printf 'unknown\n'; return 0 ;;
    esac
    spp_hit=0 spp_miss=0 spp_bad=0
    for spp_tab in /proc/net/tcp /proc/net/tcp6; do
        if [ ! -r "$spp_tab" ]; then spp_bad=1; continue; fi
        spp_one=$(bb awk -v want="$spp_hex" '
            /^[ \t]*sl[ \t]+local_address/ { hdr = 1 }
            NF >= 4 && $2 ~ /^[0-9A-Fa-f]+:[0-9A-Fa-f]+$/ {
                rows++
                if ($4 == "0A") {
                    n = split($2, f, ":")
                    if (toupper(f[n]) == want) found = 1
                }
            }
            END {
                if (found) print "hit"
                else if (rows > 0 || hdr) print "miss"
                else print "invalid"
            }' "$spp_tab" 2>/dev/null) || spp_one=invalid
        case $spp_one in
            hit) spp_hit=1 ;;
            miss) spp_miss=$((spp_miss + 1)) ;;
            *) spp_bad=1 ;;
        esac
    done
    if [ "$spp_hit" -eq 1 ]; then
        printf 'yes\n'
    elif [ "$spp_bad" -eq 0 ] && [ "$spp_miss" -eq 2 ]; then
        printf 'no\n'
    else
        printf 'unknown\n'
    fi
}

sshd_port_listening() { # PORT
    spl_ans=$(sshd_proc_listen "$1")
    case $spl_ans in
        yes) printf 'yes\n' ;;
        no) printf 'no\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

# One argument per line: /proc/<pid>/cmdline is NUL separated and must never be
# read as text. A process that exits mid-scan is simply not ours.
sshd_cmdline() {
    [ -r "/proc/$1/cmdline" ] || return 1
    { bb tr '\000' '\n' < "/proc/$1/cmdline"; } 2>/dev/null
}

# Cheap prefilter: kernel comm of the resolved sshd binary, read with a builtin
# so a full scan stays affordable inside a tick.
sshd_pid_candidate() { # PID
    if [ -z "${SSHD_COMM:-}" ]; then
        spc_real=$(bb readlink -f "$SSHD_BIN" 2>/dev/null) || spc_real=
        [ -n "$spc_real" ] || spc_real=$SSHD_BIN
        SSHD_COMM=${spc_real##*/}
    fi
    spc_comm=
    { IFS= read -r spc_comm < "/proc/$1/comm"; } 2>/dev/null || return 1
    [ -n "$spc_comm" ] || return 1
    [ "$spc_comm" = "$SSHD_COMM" ]
}

# Identity of a package sshd: the sshd binary as argv[0] or as the executable,
# plus the exact `-f <sshd_config>` pair.
sshd_cmd_matches() { # PID
    scm_args=$(sshd_cmdline "$1") || return 1
    [ -n "$scm_args" ] || return 1
    scm_arg0= scm_seen=no scm_dashf=no scm_cfg=no
    while IFS= read -r scm_arg; do
        if [ "$scm_seen" = no ]; then scm_arg0=$scm_arg; scm_seen=yes; fi
        if [ "$scm_arg" = "-f" ]; then scm_dashf=yes; fi
        if [ "$scm_arg" = "$SSHD_CONFIG" ]; then scm_cfg=yes; fi
    done <<EOF
$scm_args
EOF
    if [ "$scm_arg0" != "$SSHD_BIN" ]; then
        if [ "$(bb readlink "/proc/$1/exe" 2>/dev/null)" != "$SSHD_BIN" ]; then
            return 1
        fi
    fi
    [ "$scm_dashf" = yes ] && [ "$scm_cfg" = yes ]
}

# Any live package sshd found by identity, not by the pidfile.
sshd_find_pid() {
    for sf_dir in /proc/[0-9]*; do
        sf_pid=${sf_dir##*/}
        [ "$sf_pid" != "$$" ] || continue
        [ -r "$sf_dir/cmdline" ] || continue
        sshd_pid_candidate "$sf_pid" || continue
        sshd_cmd_matches "$sf_pid" || continue
        printf '%s\n' "$sf_pid"
        return 0
    done
    return 1
}

# True only when a live package sshd and a listener on the configured port are
# both proven.
sshd_healthy() { # [PORT]
    sh_port=${1:-}
    [ -n "$sh_port" ] || sh_port=$(sshd_port)
    sh_pid=$(proc_pid "$SSHD_PIDFILE" 2>/dev/null) || sh_pid=
    if [ -n "$sh_pid" ]; then
        sh_start=$(bb cat -- "$SSHD_STARTTIME" 2>/dev/null) || sh_start=
        case $sh_start in ''|*[!0-9]*) sh_start= ;; esac
        if [ -z "$sh_start" ] || [ "$(proc_start "$sh_pid")" != "$sh_start" ] ||
           ! sshd_cmd_matches "$sh_pid"; then
            sh_pid=
        fi
    fi
    [ -n "$sh_pid" ] || sh_pid=$(sshd_find_pid) || return 1
    [ "$(sshd_port_listening "$sh_port")" = yes ]
}

sshd_record() { # PID
    srd_start=$(proc_start "$1") || return 1
    case $srd_start in ''|*[!0-9]*) return 1 ;; esac
    private_dir "$STATE" || return 1
    srd_tmp=$(bb mktemp "$STATE/.sshd.XXXXXXXX") || return 1
    if ! printf '%s\n' "$srd_start" > "$srd_tmp" || ! bb chmod 600 "$srd_tmp" ||
       ! bb mv -fT -- "$srd_tmp" "$SSHD_STARTTIME"; then
        bb rm -f -- "$srd_tmp"; return 1
    fi
    srd_tmp=$(bb mktemp "$STATE/.sshd.XXXXXXXX") || return 1
    if ! printf '%s\n' "$1" > "$srd_tmp" || ! bb chmod 600 "$srd_tmp" ||
       ! bb mv -fT -- "$srd_tmp" "$SSHD_PIDFILE"; then
        bb rm -f -- "$srd_tmp"; return 1
    fi
    return 0
}

# Publishes "an attempt happened now" atomically, before the fork, so a tick
# that dies between spawn and bind still leaves the cooldown behind.
sshd_retry_stamp() {
    srs_now=$(bb date +%s 2>/dev/null) || return 1
    case $srs_now in ''|*[!0-9]*) return 1 ;; esac
    srs_tmp=$(bb mktemp "$STATE/.sshd.XXXXXXXX") || return 1
    if ! printf '%s\n' "$srs_now" > "$srs_tmp" || ! bb chmod 600 "$srs_tmp" ||
       ! bb mv -fT -- "$srs_tmp" "$SSHD_RETRY_FILE"; then
        bb rm -f -- "$srs_tmp"; return 1
    fi
    [ "$(bb cat -- "$SSHD_RETRY_FILE" 2>/dev/null)" = "$srs_now" ]
}

# Cooldown gate on the last attempt, from config (SSHD_RETRY_SECONDS).
sshd_retry_ready() {
    regular "$SSHD_RETRY_FILE" || return 0
    sr_last=$(bb cat -- "$SSHD_RETRY_FILE" 2>/dev/null) || return 0
    case $sr_last in ''|*[!0-9]*) return 0 ;; esac
    sr_now=$(bb date +%s 2>/dev/null) || return 0
    case $sr_now in ''|*[!0-9]*) return 0 ;; esac
    sr_window=$SSHD_RETRY_SECONDS
    [ "$sr_window" -gt 0 ] || return 0
    if [ "$sr_now" -lt "$sr_last" ]; then
        sshd_retry_stamp && log 'sshd=retry-clock-rollback'
        return 0
    fi
    [ $((sr_now - sr_last)) -ge "$sr_window" ]
}

# Make sure the configured port has a listener. One rule, always rc 0:
#   absent / port-unknown / listening / check-failed / pending /
#   retry-write-failed / spawned.
# With no port from either source there is nothing to supervise, so the guard
# logs it once and starts nothing: a daemon started without a proven port would
# be a guess. The lock only prevents a second spawn between the worker tick and
# the supervisor fallback; a busy lock is a no-op until the next tick.
sshd_ensure() {
    if [ ! -f "$SSHD_BIN" ] || [ ! -x "$SSHD_BIN" ]; then
        if [ "${SSHD_ABSENT_LOGGED:-no}" != yes ]; then
            SSHD_ABSENT_LOGGED=yes
            log 'sshd=absent'
        fi
        return 0
    fi
    SSHD_ABSENT_LOGGED=no
    se_port=$(sshd_port)
    if [ "$se_port" = unknown ]; then
        if [ "${SSHD_PORT_UNKNOWN_LOGGED:-no}" != yes ]; then
            SSHD_PORT_UNKNOWN_LOGGED=yes
            log 'sshd=port-unknown'
        fi
        return 0
    fi
    SSHD_PORT_UNKNOWN_LOGGED=no
    se_state=$(sshd_port_listening "$se_port")
    if [ "$se_state" = yes ]; then
        if [ "${SSHD_LISTENING_LOGGED:-no}" != yes ]; then
            SSHD_LISTENING_LOGGED=yes
            log "sshd=listening port=$se_port (owner-unverified)"
        fi
        return 0
    fi
    if [ "$se_state" = unknown ]; then
        if [ "${SSHD_CHECK_FAILED_LOGGED:-no}" != yes ]; then
            SSHD_CHECK_FAILED_LOGGED=yes
            log 'sshd=check-failed'
        fi
        return 0
    fi
    SSHD_LISTENING_LOGGED=no
    SSHD_CHECK_FAILED_LOGGED=no
    se_lock=$STATE/sshd.lock.d
    [ ! -L "$se_lock" ] || return 0
    if ! lock_acquire "$se_lock" "$STATE"; then
        case $(lock_status "$se_lock") in
            busy|stale) log 'sshd=busy' ;;
            *) log 'sshd=ensure-lock-failed' ;;
        esac
        return 0
    fi
    sshd_ensure_locked
    lock_release "$se_lock"
    return 0
}

sshd_ensure_locked() {
    sel_port=$(sshd_port)
    if [ "$sel_port" = unknown ]; then
        log 'sshd=port-unknown'
        return 0
    fi
    case $(sshd_port_listening "$sel_port") in
        yes) return 0 ;;
        unknown)
            log 'sshd=check-failed'
            return 0 ;;
    esac
    if sel_pid=$(sshd_find_pid); then
        if [ "${SSHD_PENDING_SEEN:-}" != "$sel_pid" ]; then
            SSHD_PENDING_SEEN=$sel_pid
            log "sshd=pending pid=$sel_pid port=$sel_port (not listening)"
        fi
        return 0
    fi
    SSHD_PENDING_SEEN=
    sshd_retry_ready || return 0
    if ! sshd_retry_stamp; then
        log 'sshd=retry-write-failed'
        return 0
    fi
    env LD_LIBRARY_PATH="$SSHD_LIB" "$BUSYBOX_BIN" setsid "$SSHD_BIN" -f "$SSHD_CONFIG" \
        </dev/null >>"$GUARD_LOG" 2>&1 8>&- 9>&- &
    sel_child=$!
    sshd_record "$sel_child" 2>/dev/null || true
    log "sshd=spawned port=$sel_port"
    return 0
}
