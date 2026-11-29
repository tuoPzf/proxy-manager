#!/bin/sh
# The package's only locking implementation. apply, guard, install, upgrade and
# uninstall all source this file; no other copy of the record format exists in
# the package.
#
# A lock is one file at a fixed path holding an owner record:
#
#     pid=<pid>
#     starttime=<field 22 of /proc/<pid>/stat>
#     boot_id=<kernel boot id>
#
# The record is published with a single no-clobber rename, so a reader never
# sees a half-written owner. Classification:
#
#   absent  nothing holds it; acquire may publish.
#   stale   the recorded boot differs, the pid is gone, or the recorded start
#           time no longer matches that pid. It is residue and may be reclaimed.
#   busy    the recorded process is alive and identical; nobody may take it.
#
# A record that cannot be classified (unreadable /proc, malformed start time on
# a live pid) counts as busy and is never reaped automatically.

LOCK_BOOT_ID_FILE=/proc/sys/kernel/random/boot_id

lock_boot_id() {
    [ -r "$LOCK_BOOT_ID_FILE" ] || return 1
    lb_id=$(sed -n '1{s/[^0-9a-fA-F-]//g;p;}' "$LOCK_BOOT_ID_FILE" 2>/dev/null) || return 1
    case $lb_id in ''|*[!0-9a-fA-F-]*) return 1 ;; esac
    printf '%s\n' "$lb_id"
}

lock_proc_start() { # PID -> start time field
    [ -r "/proc/$1/stat" ] || return 1
    sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | awk '{print $20}'
}

# Reads one field from a lock written as NAME=value lines, or from a legacy
# directory holding pid/starttime/boot_id files.
lock_field() { # PATH NAME
    lf_path=$1
    lf_name=$2
    if [ -d "$lf_path" ] && [ ! -L "$lf_path" ]; then
        [ -f "$lf_path/$lf_name" ] && [ ! -L "$lf_path/$lf_name" ] || return 1
        cat -- "$lf_path/$lf_name" 2>/dev/null
        return 0
    fi
    [ -f "$lf_path" ] && [ ! -L "$lf_path" ] || return 1
    lf_value=$(sed -n "s/^$lf_name=//p" "$lf_path" 2>/dev/null | sed -n '1p')
    if [ -n "$lf_value" ]; then
        printf '%s\n' "$lf_value"
        return 0
    fi
    case $lf_name in
        pid) lf_value=$(awk 'NR==1 && NF==2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {print $1}' "$lf_path" 2>/dev/null) ;;
        starttime) lf_value=$(awk 'NR==1 && NF==2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {print $2}' "$lf_path" 2>/dev/null) ;;
        *) lf_value= ;;
    esac
    [ -n "$lf_value" ] || return 1
    printf '%s\n' "$lf_value"
}

lock_signature() { # PATH
    lsg_path=$1
    if [ -d "$lsg_path" ] && [ ! -L "$lsg_path" ]; then
        lsg_pid=$(lock_field "$lsg_path" pid) || lsg_pid=
        lsg_start=$(lock_field "$lsg_path" starttime) || lsg_start=
        lsg_boot=$(lock_field "$lsg_path" boot_id) || lsg_boot=
        printf 'dir:%s|%s|%s\n' "$lsg_pid" "$lsg_start" "$lsg_boot"
    elif [ -f "$lsg_path" ] && [ ! -L "$lsg_path" ]; then
        cat -- "$lsg_path" 2>/dev/null
    else
        return 1
    fi
}

lock_status() { # PATH -> absent | stale | busy
    ls_path=$1
    if [ ! -e "$ls_path" ] && [ ! -L "$ls_path" ]; then
        printf 'absent\n'
        return 0
    fi
    if [ -L "$ls_path" ] || { [ ! -d "$ls_path" ] && [ ! -f "$ls_path" ]; }; then
        printf 'busy\n'
        return 0
    fi
    ls_pid=$(lock_field "$ls_path" pid) || ls_pid=
    ls_start=$(lock_field "$ls_path" starttime) || ls_start=
    ls_boot=$(lock_field "$ls_path" boot_id) || ls_boot=
    ls_now=$(lock_boot_id) || ls_now=
    if [ -n "$ls_boot" ] && [ -n "$ls_now" ] && [ "$ls_boot" != "$ls_now" ]; then
        printf 'stale\n'
        return 0
    fi
    case $ls_pid in ''|*[!0-9]*) printf 'stale\n'; return 0 ;; esac
    [ "$ls_pid" -gt 1 ] || { printf 'stale\n'; return 0; }
    [ -d "/proc/$ls_pid" ] || { printf 'stale\n'; return 0; }
    case $ls_start in ''|*[!0-9]*) printf 'busy\n'; return 0 ;; esac
    ls_live=$(lock_proc_start "$ls_pid") || ls_live=
    [ -n "$ls_live" ] || { printf 'busy\n'; return 0; }
    [ "$ls_live" = "$ls_start" ] || { printf 'stale\n'; return 0; }
    printf 'busy\n'
}

# Removes an observed residue without deleting a lock that a different holder
# published between the inspection and the rename. PATH must be on the same
# filesystem as TMP-PARENT.
lock_reclaim() { # PATH TMP-PARENT
    lr_path=$1
    lr_sig=$(lock_signature "$lr_path") || return 1
    lr_tmp=$(mktemp -d "$2/.lock-quarantine.XXXXXXXX") || return 1
    if ! mv -nT -- "$lr_path" "$lr_tmp/lock" 2>/dev/null || [ -e "$lr_path" ] || [ -L "$lr_path" ] ||
        { [ ! -e "$lr_tmp/lock" ] && [ ! -L "$lr_tmp/lock" ]; }; then
        rm -rf -- "$lr_tmp"
        return 1
    fi
    lr_now=$(lock_signature "$lr_tmp/lock") || lr_now=-
    if [ "$lr_now" = "$lr_sig" ]; then
        rm -rf -- "$lr_tmp"
        return 0
    fi
    # A different lock replaced the residue after inspection: put it back.
    if mv -nT -- "$lr_tmp/lock" "$lr_path" 2>/dev/null &&
        { [ ! -e "$lr_tmp/lock" ] && [ ! -L "$lr_tmp/lock" ]; }; then
        rm -rf -- "$lr_tmp"
    fi
    return 1
}

# Publishes PATH with this process as owner. Returns 0 when held, 1 otherwise
# (busy, or the record could not be written). TMP-PARENT must be a private
# directory beside PATH.
lock_acquire() { # PATH TMP-PARENT
    la_path=$1
    la_parent=$2
    la_start=$(lock_proc_start $$) || return 1
    case $la_start in ''|*[!0-9]*) return 1 ;; esac
    la_boot=$(lock_boot_id) || la_boot=
    la_record=$(printf 'pid=%s\nstarttime=%s\nboot_id=%s\n' "$$" "$la_start" "$la_boot")
    la_tries=0
    while [ "$la_tries" -lt 3 ]; do
        la_tries=$((la_tries + 1))
        la_tmp=$(mktemp "$la_parent/.lock.$$.XXXXXXXX") || return 1
        if ! chmod 600 "$la_tmp" || ! printf '%s\n' "$la_record" > "$la_tmp"; then
            rm -f -- "$la_tmp"
            return 1
        fi
        if mv -nT -- "$la_tmp" "$la_path" 2>/dev/null &&
            [ ! -e "$la_tmp" ] && [ ! -L "$la_tmp" ] &&
            [ "$(cat -- "$la_path" 2>/dev/null || true)" = "$la_record" ]; then
            return 0
        fi
        # GNU no-clobber may report success without performing the rename.
        rm -f -- "$la_tmp"
        case $(lock_status "$la_path") in
            absent) ;;
            stale) lock_reclaim "$la_path" "$la_parent" || break ;;
            *) break ;;
        esac
    done
    return 1
}

# Drops PATH only when this exact process wrote it (pid, start time and boot
# all match). Identity-based release lets one process hold several locks.
lock_release() { # PATH
    lrl_path=$1
    [ -f "$lrl_path" ] && [ ! -L "$lrl_path" ] || return 0
    lrl_pid=$(lock_field "$lrl_path" pid) || return 0
    [ "$lrl_pid" = "$$" ] || return 0
    lrl_boot=$(lock_field "$lrl_path" boot_id) || lrl_boot=
    lrl_now=$(lock_boot_id) || lrl_now=
    [ -n "$lrl_boot" ] || lrl_boot=$lrl_now
    [ "$lrl_boot" = "$lrl_now" ] || return 0
    lrl_start=$(lock_field "$lrl_path" starttime) || return 0
    lrl_self=$(lock_proc_start $$) || return 0
    [ "$lrl_start" = "$lrl_self" ] || return 0
    rm -f -- "$lrl_path"
}
