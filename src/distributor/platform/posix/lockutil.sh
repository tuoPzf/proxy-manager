#!/system/bin/sh
# Shared lock ownership for the device-side package (guard/apply and the
# distributor's Android publisher).
#
# Source this after paths.env and common.sh. It deliberately defines the same
# public names as common.sh: in these three entry points this file's version is
# the live one, so exactly one definition set is in effect, while guard.sh,
# apply.sh, migration.sh and reload.sh keep using common.sh unchanged. The
# on-disk record is the same shape those scripts write (pid=/starttime=/
# boot_id=), so locks taken by them stay mutually readable.
#
# Differences from the common.sh copy, both required by these entry points:
#   * a lock directory with no owner record at all (the legacy bare
#     `mkdir state/install.lock.d`) is classified stale and reclaimed instead
#     of blocking until someone removes it by hand;
#   * release matches the recorded owner against this process instead of one
#     global LOCK_RECORD, so one process may hold the install lock and the
#     upgrade lock at the same time.
#
# lock_status PATH      prints absent | stale | busy. Only stale is reclaimable.
#                       A lock that cannot be classified is busy.
# lock_acquire PATH TMPPARENT
#                       atomically publishes PATH with this process as owner.
# lock_release PATH     drops PATH only when this process still owns it.

# The caller (publish-android.sh) exports BUSYBOX_BIN from the configuration;
# there is no built-in default.
LK_BUSYBOX=${BUSYBOX_BIN:?BUSYBOX_BIN must be set}
lk() { "$LK_BUSYBOX" "$@"; }
LK_BOOT_ID_FILE=/proc/sys/kernel/random/boot_id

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

# A lock is either a directory with pid/starttime/boot_id files or a single
# file with NAME=value lines; both are read here.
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

lock_status() { # PATH
    ls_path=$1
    if [ ! -e "$ls_path" ] && [ ! -L "$ls_path" ]; then printf 'absent\n'; return 0; fi
    if [ -L "$ls_path" ] || { [ ! -d "$ls_path" ] && [ ! -f "$ls_path" ]; }; then
        printf 'busy\n'; return 0
    fi
    ls_pid=$(lk_field "$ls_path" pid) || ls_pid=
    ls_start=$(lk_field "$ls_path" starttime) || ls_start=
    ls_boot=$(lk_field "$ls_path" boot_id) || ls_boot=
    ls_now=$(lk_boot_id) || ls_now=
    # A different boot id proves the recorded run cannot still hold the lock.
    if [ -n "$ls_boot" ] && [ -n "$ls_now" ] && [ "$ls_boot" != "$ls_now" ]; then
        printf 'stale\n'; return 0
    fi
    # No owner record: the legacy bare `mkdir` lock, or a run killed before it
    # wrote anything. Nothing can still own it, so it is residue.
    case $ls_pid in ''|*[!0-9]*) printf 'stale\n'; return 0 ;; esac
    [ "$ls_pid" -gt 1 ] || { printf 'stale\n'; return 0; }
    [ -d "/proc/$ls_pid" ] || { printf 'stale\n'; return 0; }
    # A live pid without a readable start time cannot be classified: keep it.
    case $ls_start in ''|*[!0-9]*) printf 'busy\n'; return 0 ;; esac
    ls_live=$(lk_proc_start "$ls_pid") || ls_live=
    [ -n "$ls_live" ] || { printf 'busy\n'; return 0; }
    [ "$ls_live" = "$ls_start" ] || { printf 'stale\n'; return 0; }
    printf 'busy\n'
}

# Removes an observed residue without deleting a lock that a different holder
# published between the inspection and the rename.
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
    # A different lock replaced the residue after inspection: restore it.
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
        # GNU/toybox no-clobber may report success without performing the rename.
        lk rm -f -- "$la_tmp"
        case $(lock_status "$la_path") in
            absent) ;;
            stale) lock_reclaim "$la_path" "$2" || break ;;
            *) break ;;
        esac
    done
    return 1
}

# Only the process that wrote the record may drop it. Releasing by identity
# (instead of a per-process global) keeps a second lock held by the same
# process intact.
lock_release() { # PATH
    lrl_path=$1
    [ -f "$lrl_path" ] && [ ! -L "$lrl_path" ] || return 0
    lrl_pid=$(lk_field "$lrl_path" pid) || return 0
    [ "$lrl_pid" = "$$" ] || return 0
    lrl_boot=$(lk_field "$lrl_path" boot_id 2>/dev/null) || lrl_boot=
    lrl_now=$(lk_boot_id) || lrl_now=
    if [ -z "$lrl_boot" ]; then lrl_boot=$lrl_now; fi
    [ "$lrl_boot" = "$lrl_now" ] || return 0
    lrl_start=$(lk_field "$lrl_path" starttime) || return 0
    lrl_self=$(lk_proc_start $$) || return 0
    [ "$lrl_start" = "$lrl_self" ] || return 0
    lk rm -f -- "$lrl_path"
}
