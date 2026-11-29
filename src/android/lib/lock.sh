#!/system/bin/sh
# The package's only locking implementation. Every entry point and every
# platform script sources this file; no other copy of the record format exists.
#
# A lock is one file at a fixed path holding an owner record:
#
#     pid=<pid>
#     starttime=<field 20 of /proc/<pid>/stat after comm>
#     boot_id=<kernel boot id>
#
# The record is published with one no-clobber rename, so a reader never sees a
# half-written owner. Classification:
#
#   absent  nothing holds it; acquire may publish.
#   stale   the recorded boot differs, the pid is gone, the recorded start time
#           no longer matches, or the record has no owner at all (a legacy bare
#           mkdir lock, or a run killed before it wrote anything).
#   busy    the recorded process is alive and identical; nobody may take it.
#
# A record that cannot be classified (unreadable /proc, malformed start time on
# a live pid) counts as busy and is never reaped automatically. Release matches
# the recorded owner against this process, so one process may hold several locks.

LK_BOOT_ID_FILE=/proc/sys/kernel/random/boot_id

lk() { "$BUSYBOX_BIN" "$@"; }

lk_boot_id() {
    [ -r "$LK_BOOT_ID_FILE" ] || return 1
    lb_id=$(lk sed -n '1{s/[^0-9a-fA-F-]//g;p;}' "$LK_BOOT_ID_FILE" 2>/dev/null) || return 1
    case $lb_id in ''|*[!0-9a-fA-F-]*) return 1 ;; esac
    printf '%s\n' "$lb_id"
}

lk_proc_start() { # PID
    lk awk '{sub(/^.*\) /, ""); if (NF>=20 && $1 !~ /^[ZXx]$/ && $20 ~ /^[0-9]+$/) print $20}' \
        "/proc/$1/stat" 2>/dev/null
}

lk_field() { # PATH NAME
    lf_path=$1
    lf_name=$2
    if [ -d "$lf_path" ] && [ ! -L "$lf_path" ]; then
        [ -f "$lf_path/$lf_name" ] && [ ! -L "$lf_path/$lf_name" ] || return 1
        lk cat -- "$lf_path/$lf_name" 2>/dev/null
        return 0
    fi
    [ -f "$lf_path" ] && [ ! -L "$lf_path" ] || return 1
    lf_value=$(lk sed -n "s/^$lf_name=//p" "$lf_path" 2>/dev/null | lk sed -n '1p')
    if [ -n "$lf_value" ]; then printf '%s\n' "$lf_value"; return 0; fi
    case $lf_name in
        pid) lf_value=$(lk awk 'NR==1 && NF==2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {print $1}' "$lf_path" 2>/dev/null) ;;
        starttime) lf_value=$(lk awk 'NR==1 && NF==2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {print $2}' "$lf_path" 2>/dev/null) ;;
        *) lf_value= ;;
    esac
    [ -n "$lf_value" ] || return 1
    printf '%s\n' "$lf_value"
}

lk_signature() { # PATH
    gs_path=$1
    if [ -d "$gs_path" ] && [ ! -L "$gs_path" ]; then
        gs_pid=$(lk_field "$gs_path" pid) || gs_pid=
        gs_start=$(lk_field "$gs_path" starttime) || gs_start=
        gs_boot=$(lk_field "$gs_path" boot_id) || gs_boot=
        printf 'dir:%s|%s|%s\n' "$gs_pid" "$gs_start" "$gs_boot"
    elif [ -f "$gs_path" ] && [ ! -L "$gs_path" ]; then
        lk cat -- "$gs_path" 2>/dev/null
    else
        return 1
    fi
}

lock_status() { # PATH -> absent | stale | busy
    ls_path=$1
    if [ ! -e "$ls_path" ] && [ ! -L "$ls_path" ]; then printf 'absent\n'; return 0; fi
    if [ -L "$ls_path" ] || { [ ! -d "$ls_path" ] && [ ! -f "$ls_path" ]; }; then
        printf 'busy\n'; return 0
    fi
    ls_pid=$(lk_field "$ls_path" pid) || ls_pid=
    ls_start=$(lk_field "$ls_path" starttime) || ls_start=
    ls_boot=$(lk_field "$ls_path" boot_id) || ls_boot=
    ls_now=$(lk_boot_id) || ls_now=
    if [ -n "$ls_boot" ] && [ -n "$ls_now" ] && [ "$ls_boot" != "$ls_now" ]; then
        printf 'stale\n'; return 0
    fi
    case $ls_pid in ''|*[!0-9]*) printf 'stale\n'; return 0 ;; esac
    [ "$ls_pid" -gt 1 ] || { printf 'stale\n'; return 0; }
    [ -d "/proc/$ls_pid" ] || { printf 'stale\n'; return 0; }
    case $ls_start in ''|*[!0-9]*) printf 'busy\n'; return 0 ;; esac
    ls_live=$(lk_proc_start "$ls_pid") || ls_live=
    [ -n "$ls_live" ] || { printf 'busy\n'; return 0; }
    [ "$ls_live" = "$ls_start" ] || { printf 'stale\n'; return 0; }
    printf 'busy\n'
}

lock_reclaim() { # PATH TMP-PARENT
    lr_path=$1
    lr_sig=$(lk_signature "$lr_path") || return 1
    lr_tmp=$(lk mktemp -d "$2/.lock-quarantine.XXXXXXXX") || return 1
    if ! lk mv -nT -- "$lr_path" "$lr_tmp/lock" 2>/dev/null || [ -e "$lr_path" ] || [ -L "$lr_path" ] ||
        { [ ! -e "$lr_tmp/lock" ] && [ ! -L "$lr_tmp/lock" ]; }; then
        lk rm -rf -- "$lr_tmp"; return 1
    fi
    lr_now=$(lk_signature "$lr_tmp/lock") || lr_now=-
    if [ "$lr_now" = "$lr_sig" ]; then lk rm -rf -- "$lr_tmp"; return 0; fi
    if lk mv -nT -- "$lr_tmp/lock" "$lr_path" 2>/dev/null &&
        { [ ! -e "$lr_tmp/lock" ] && [ ! -L "$lr_tmp/lock" ]; }; then
        lk rm -rf -- "$lr_tmp"
    fi
    return 1
}

lock_acquire() { # PATH TMP-PARENT
    la_path=$1
    la_start=$(lk_proc_start $$) || return 1
    case $la_start in ''|*[!0-9]*) return 1 ;; esac
    la_boot=$(lk_boot_id) || la_boot=
    la_record=$(printf 'pid=%s\nstarttime=%s\nboot_id=%s\n' "$$" "$la_start" "$la_boot")
    la_tries=0
    while [ "$la_tries" -lt 3 ]; do
        la_tries=$((la_tries+1))
        la_tmp=$(lk mktemp "$2/.lock.$$.XXXXXXXX") || return 1
        if ! lk chmod 600 "$la_tmp" || ! printf '%s\n' "$la_record" > "$la_tmp"; then
            lk rm -f -- "$la_tmp"; return 1
        fi
        if lk mv -nT -- "$la_tmp" "$la_path" 2>/dev/null &&
            [ ! -e "$la_tmp" ] && [ ! -L "$la_tmp" ] &&
            [ "$(lk cat -- "$la_path" 2>/dev/null || true)" = "$la_record" ]; then
            return 0
        fi
        lk rm -f -- "$la_tmp"
        case $(lock_status "$la_path") in
            absent) ;;
            stale) lock_reclaim "$la_path" "$2" || break ;;
            *) break ;;
        esac
    done
    return 1
}

lock_release() { # PATH
    lrl_path=$1
    [ -f "$lrl_path" ] && [ ! -L "$lrl_path" ] || return 0
    lrl_pid=$(lk_field "$lrl_path" pid) || return 0
    [ "$lrl_pid" = "$$" ] || return 0
    lrl_boot=$(lk_field "$lrl_path" boot_id 2>/dev/null) || lrl_boot=
    lrl_now=$(lk_boot_id) || lrl_now=
    [ -n "$lrl_boot" ] || lrl_boot=$lrl_now
    [ "$lrl_boot" = "$lrl_now" ] || return 0
    lrl_start=$(lk_field "$lrl_path" starttime) || return 0
    lrl_self=$(lk_proc_start $$) || return 0
    [ "$lrl_start" = "$lrl_self" ] || return 0
    lk rm -f -- "$lrl_path"
}
