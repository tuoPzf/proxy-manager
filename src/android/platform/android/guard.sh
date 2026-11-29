#!/system/bin/sh
# Android health guard. Started from the rendered service.d hook as
#   guard.sh --supervise
# and, from inside that supervisor, as
#   guard.sh --worker
# It rebuilds the transparent data plane when it drifts, starts Xray when the
# gates allow it, consumes a ready inbox bundle, probes health and reloads once
# per failure. It never stops or signals sshd.
set -eu
umask 077
adapter=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -P -- "$adapter/../.." && pwd)
. "$root/lib/common.sh"
. "$root/lib/paths.sh"
. "$root/lib/lock.sh"
. "$root/lib/sshd.sh"
conf_load "$root/config/android.conf"
conf_export
[ "$adapter" = "$PACKAGE_DIR/platform/android" ] && [ "$(id -u)" = 0 ] || die 'run installed guard as root'
private_dir "$STATE" && private_dir "$LOG_DIR" || die 'invalid state or log directory'
alock="$STATE/apply.lock.d"
glock="$STATE/guard.lock.d"
ATTEMPTED_SINCE=$STATE/.attempted-since

# A claimed attempt whose receipt never arrived blocks the inbox forever unless
# it is retired. Retiring happens only after a quiet window from the configured
# ATTEMPTED_ORPHAN_SECONDS: no pending transaction, no migration marker, no live
# apply. The marker is archived as evidence and nothing else is touched.
orphan_settle() (
    os_now=$(bb date -u +%s) || exit 1
    os_since=
    if regular "$ATTEMPTED_SINCE"; then
        os_since=$(bb cat -- "$ATTEMPTED_SINCE" 2>/dev/null) || os_since=
        case $os_since in ''|*[!0-9]*) os_since= ;; esac
    fi
    if [ -z "$os_since" ]; then
        os_tmp=$(bb mktemp "$STATE/.attempted-since.XXXXXXXX") || exit 1
        if ! printf '%s\n' "$os_now" > "$os_tmp" || ! bb chmod 600 "$os_tmp" ||
           ! bb mv -fT -- "$os_tmp" "$ATTEMPTED_SINCE"; then
            bb rm -f -- "$os_tmp"; exit 1
        fi
        log 'inbox deferred: previous attempt unknown; orphan window started'
        exit 1
    fi
    os_wait=$ATTEMPTED_ORPHAN_SECONDS
    os_elapsed=$((os_now - os_since))
    [ "$os_elapsed" -ge "$os_wait" ] || exit 1
    absent "$PENDING_STATE" || exit 1
    ! migration_pending || exit 1
    case $(lock_status "$alock") in busy) exit 1 ;; esac
    os_at=$(bb date -u '+%Y-%m-%dT%H:%M:%SZ') || exit 1
    os_tag=$(bb date -u '+%Y%m%dT%H%M%SZ') || exit 1
    os_dest=$STATE/attempted-orphan-$os_tag.json
    if [ -e "$os_dest" ] || [ -L "$os_dest" ]; then
        os_dest=$STATE/attempted-orphan-$os_tag-$$.json
    fi
    os_tmp=$(bb mktemp "$STATE/.attempted-orphan.XXXXXXXX") || exit 1
    if ! "$JQ_BIN" -n --arg at "$os_at" --arg reason attempted-without-receipt \
        --arg source inbox/.attempted --argjson since "$os_since" --argjson waited "$os_elapsed" \
        '{schema:1,archived_at:$at,reason:$reason,source:$source,
          first_seen_epoch:$since,waited_seconds:$waited}' > "$os_tmp"; then
        bb rm -f -- "$os_tmp"; exit 1
    fi
    if ! bb chmod 600 "$os_tmp" || ! bb mv -nT -- "$os_tmp" "$os_dest" ||
       [ -e "$os_tmp" ] || [ -L "$os_tmp" ]; then
        bb rm -f -- "$os_tmp"; exit 1
    fi
    bb rm -f -- "$INBOX/.attempted" || exit 1
    bb rm -f -- "$ATTEMPTED_SINCE"
    log "inbox: orphan attempt archived as ${os_dest##*/}"
    exit 0
)

consume_inbox() (
    opl=$STATE/operation.lock.d
    [ ! -L "$opl" ] || exit 1
    lock_acquire "$opl" "$STATE" || exit 0
    trap 'lock_release "$opl"' 0
    trap 'exit 1' HUP INT TERM
    regular "$INBOX/.ready" || exit 0
    for input in snapshot.json devices.json rules.json; do
        regular "$INBOX/$input" || exit 0
    done
    regular "$DEVICE_FILE" || { log 'inbox deferred: invalid device id file'; exit 0; }
    IFS= read -r device < "$DEVICE_FILE" || exit 0
    valid_device "$device" || { log 'inbox deferred: invalid device id'; exit 0; }
    if ! absent "$INBOX/.attempted"; then
        regular "$INBOX/.attempted" || { log 'inbox deferred: previous attempt unknown'; exit 0; }
        previous=
        if regular "$RESULT_STATE"; then
            previous=$(bb cat -- "$RESULT_STATE" 2>/dev/null || true)
        fi
        case $previous in
            failed|applied|applied-degraded|skipped|disabled)
                bb rm -f -- "$INBOX/.attempted" || exit 1
                bb rm -f -- "$ATTEMPTED_SINCE" ;;
            *)
                orphan_settle || { log 'inbox deferred: previous attempt unknown'; exit 0; } ;;
        esac
    else
        bb rm -f -- "$ATTEMPTED_SINCE"
    fi
    absent "$PENDING_STATE" || { log 'inbox deferred: pending transaction'; exit 0; }
    boot_registered || { log 'inbox deferred: boot hook missing'; exit 0; }
    apply_allowed || { log 'inbox deferred: apply not allowed'; exit 0; }
    ! migration_pending || { log 'inbox deferred: migration pending'; exit 0; }
    # Invalidate any prior receipt before claiming.
    result_tmp=$(bb mktemp "$STATE/.result.XXXXXXXX") || exit 1
    if ! printf '%s\n' unknown > "$result_tmp" || ! bb mv -fT -- "$result_tmp" "$RESULT_STATE"; then
        bb rm -f -- "$result_tmp"; exit 1
    fi
    # Freeze the exact claimed input while publication is excluded.
    frozen=$(bb mktemp -d "$STATE/inbox-run.XXXXXXXX") || exit 1
    for input in snapshot.json devices.json rules.json; do
        bb cp -- "$INBOX/$input" "$frozen/$input" && bb chmod 600 "$frozen/$input" || exit 1
    done
    bb mv -- "$INBOX/.ready" "$INBOX/.attempted" || exit 1
    lock_release "$opl"
    rc=0
    "$ANDROID_SH" "$PACKAGE_DIR/bin/apply.sh" --device "$device" --inbox "$frozen" || rc=$?
    lock_acquire "$opl" "$STATE" || { log 'inbox: completion lock busy; attempt retained'; exit 1; }
    case $rc in
        0) bb rm -rf -- "$frozen"; bb rm -f -- "$INBOX/.attempted" || log 'inbox: could not remove completed attempt' ;;
        75)
            bb rm -rf -- "$frozen"
            if absent "$INBOX/.ready" && regular "$INBOX/.attempted"; then
                bb mv -- "$INBOX/.attempted" "$INBOX/.ready" || log 'inbox: could not restore busy attempt'
            else log 'inbox: busy attempt retained; newer marker or invalid attempt'; fi ;;
        1)
            if absent "$PENDING_STATE" && regular "$RESULT_STATE" &&
               [ "$(bb cat -- "$RESULT_STATE" 2>/dev/null || true)" = failed ]; then
                bb rm -rf -- "$frozen"
                bb rm -f -- "$INBOX/.attempted" || log 'inbox: could not remove failed attempt'
            else log 'inbox: apply outcome unknown; attempt retained'; fi ;;
        *) log "inbox: apply outcome unknown rc=$rc; attempt retained" ;;
    esac
)

case ${1:-} in
--supervise)
    [ ! -L "$glock" ] || exit 1
    lock_acquire "$glock" "$STATE" || exit 0
    trap 'lock_release "$glock"' 0
    trap 'exit 1' HUP INT TERM
    regular "$GUARD_LOG" || absent "$GUARD_LOG" || exit 1
    exec >>"$GUARD_LOG" 2>&1
    attempts=0
    while boot_registered; do
        rc=0; "$ANDROID_SH" "$adapter/guard.sh" --worker 4>&- || rc=$?
        boot_registered || break
        attempts=$((attempts+1)); log "worker exited rc=$rc; restart $attempts/4"
        sshd_ensure || log 'sshd: ensure failed after worker exit'
        if [ "$attempts" -ge 4 ]; then
            while boot_registered; do
                log 'worker restart budget exhausted'
                sshd_ensure || log 'sshd: ensure failed in stalled supervisor'
                bb sleep 300 4>&-
            done
            break
        fi
        bb sleep 30 4>&-
    done
    lock_release "$glock" ;;
--worker)
    starts=0; ticks=0; failed=no; old_wait=0; firewall_ready=no
    inbox_pid=
    xray_identity >/dev/null 2>&1 && starts=1
    log 'worker started; waiting for runtime gates'
    while boot_registered; do
        if [ -n "$inbox_pid" ] && ! kill -0 "$inbox_pid" 2>/dev/null; then
            wait "$inbox_pid" || log 'inbox consumer exited unexpectedly'
            inbox_pid=
        fi
        if [ -z "$inbox_pid" ] && regular "$INBOX/.ready"; then
            consume_inbox 8>&- &
            inbox_pid=$!
        fi
        if ! runtime_allowed; then
            log 'waiting: disabled, paused, migration or legacy transaction present'
            old_wait=0
            firewall_ready=no
        else
            if [ "$firewall_ready" != yes ]; then
                if "$ANDROID_SH" "$adapter/firewall.sh" ensure; then
                    firewall_ready=yes
                    log 'transparent data plane ready'
                else
                    log 'waiting: transparent data plane not ready; retry next tick'
                fi
            elif ! "$ANDROID_SH" "$adapter/firewall.sh" status >/dev/null 2>&1; then
                log 'transparent data plane drift; reapplying'
                fw_rc=0
                "$ANDROID_SH" "$adapter/firewall.sh" apply || fw_rc=$?
                case $fw_rc in
                    0) log 'transparent data plane reapplied' ;;
                    75) firewall_ready=no; log 'firewall reapply busy; retry next tick' ;;
                    *) firewall_ready=no; log 'firewall reapply failed; will retry' ;;
                esac
            fi
            if [ "$firewall_ready" = yes ] &&
               ! "$ANDROID_SH" "$adapter/firewall.sh" status >/dev/null 2>&1; then
                firewall_ready=no
                log 'transparent data plane drift-persistent; not starting Xray'
            fi
            if [ "$firewall_ready" = yes ]; then
                if xray_identity >/dev/null 2>&1 && [ "$starts" -gt 0 ]; then
                    old_wait=0
                    ticks=$((ticks+1))
                    if [ "$ticks" -ge 10 ]; then
                        ticks=0
                        if regular "$APPLIED_STATE"; then
                            rules=$(bb mktemp "$STATE/.guard-rules.XXXXXXXX") || exit 1
                            health=125
                            if "$JQ_BIN" -ce '.rules | objects' "$APPLIED_STATE" > "$rules"; then
                                health=0
                                "$ANDROID_SH" "$adapter/health.sh" "$CONFIG" "$rules" "$HEALTH_PORT" || health=$?
                            fi
                            if [ "$health" -eq 0 ] || [ "$health" -eq 2 ]; then
                                [ "$failed" = no ] || log 'health recovered'; failed=no
                            else
                                if [ "$failed" = no ]; then
                                    failed=yes; log 'health failed; one reload attempt'
                                    ( lock_acquire "$alock" "$STATE" || exit 1
                                      trap 'lock_release "$alock"' EXIT
                                      trap 'exit 1' HUP INT TERM
                                      "$ANDROID_SH" "$adapter/reload.sh" 8>&- ) || log 'reload failed or busy'
                                else log 'health remains failed; no repeated reload'; fi
                            fi
                            bb rm -f -- "$rules"
                        else log 'health skipped: no applied state'; fi
                    fi
                elif ! xray_conflicts_clear; then
                    old_wait=$((old_wait+30))
                    if [ "$old_wait" -ge 300 ]; then log 'foreign Xray still present after five minutes; continuing to wait'; else log "waiting for foreign Xray ($old_wait/300 seconds)"; fi
                elif ! ports_clear; then
                    log 'waiting: listener present or socket inspection failed'
                elif [ "$starts" -ge 4 ]; then
                    log 'Xray lifetime restart budget exhausted; only recording'
                else
                    ( lock_acquire "$alock" "$STATE" || exit 1
                      trap 'lock_release "$alock"' EXIT
                      trap 'exit 1' HUP INT TERM
                      runtime_allowed && xray_conflicts_clear && ports_clear || exit 1
                      "$ANDROID_SH" "$adapter/reload.sh" 8>&-
                    ) && { starts=$((starts+1)); log "Xray start attempt $starts/4"; } || log 'start deferred: gate or lock changed'
                fi
            fi
        fi
        sshd_ensure || log 'sshd: ensure failed'
        bb sleep "$GUARD_TICK"
    done
    log 'worker stopped' ;;
*) exit 2 ;;
esac
