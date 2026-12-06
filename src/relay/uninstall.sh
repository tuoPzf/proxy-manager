#!/bin/sh
# Remove a relay installation, but only the objects the installer registered.
#
#   sh uninstall.sh [--purge-logs]
#
# install.sh writes /var/lib/proxy-relay/managed.list on success. Every line is
#
#   kind <TAB> mode <TAB> sha256 <TAB> absolute path
#
# and names one object that install created (or took ownership of): the binary,
# the config template, VERSION, status.sh, the rendered config, the unit, the
# firewall file and the log file. This script stops and disables the service,
# then walks that list and deletes an object only when its type, mode and
# sha256 still match the record. Anything that does not match, and anything
# that is not in the list, is kept and printed; directories are only ever
# removed with rmdir, so a non-empty directory stays and its entries are
# listed. There is no recursive delete in this file.
#
# The log directory is a shared place: install.sh only manages its own log
# file. Logs are therefore kept unless --purge-logs is given, and even then
# only the log entries recorded in managed.list are removed.
#
# The service user and group are not discovered by name. install.sh writes
# /var/lib/proxy-relay/accounts with one
# "type:name:state:install-id=HEX32[:uid=N]:gid=N" line per account it met;
# `created` means that installation made the account, `reused` means it already
# existed (or was re-created from outside), `deleted` means a previous run of
# this script already removed it. An account is removed here only when all four
# hold: the record says `created`, the record's install-id equals the id in
# /var/lib/proxy-relay/install-id, and the live uid:gid still equals the
# recorded uid:gid. That combination is what tells an account this package made
# from one that was deleted and later re-created under the same name with a new
# uid - the latter is kept and reported, never deleted, even though the name and
# the old `created` record match. After a successful removal the record is
# rewritten as `deleted` (keeping uid/gid for audit), so the next uninstall
# cannot inherit the old `created` claim. Without a readable record, or without
# a readable installation identity, there is no proof of ownership and the
# accounts are kept as well.
#
# The stop is a gate, not a courtesy. If `systemctl stop` fails, the script
# reads `systemctl show -p ActiveState -p SubState` and judges the pair:
# `is-active --quiet` is not used, because its exit status 3 covers inactive,
# activating, deactivating and a query that was never answered alike. Only
# ActiveState inactive/failed with a SubState outside start*/stop*/reload*/
# auto-restart lets the run continue; anything else, including a failed query,
# aborts before anything is deleted. A failing `disable`, or a failing
# `daemon-reload` (checked once before the first deletion), also aborts with
# the installation untouched.
#
# Exit codes:
#   0  every registered object was handled; unmanaged files/directories may
#      remain and are listed
#   1  refused or aborted; nothing was deleted by the aborting step
#   2  usage error
#   3  finished, but some registered objects were kept (changed on disk, not
#      removable, outside the managed roots) or the nftables table / final
#      daemon-reload / user removal failed; every case is named on stderr
set -eu
umask 022

UNIT=/etc/systemd/system/proxy-relay.service
ETC_DIR=/etc/proxy-relay
OPT_DIR=/opt/proxy-relay
LOG_DIR=/var/log/proxy-relay
STATE_DIR=/var/lib/proxy-relay
MANAGED=$STATE_DIR/managed.list
ACCOUNTS=$STATE_DIR/accounts
INSTALL_ID=$STATE_DIR/install-id
USER_NAME=proxy-relay
GROUP_NAME=proxy-relay
UNIT_NAME=proxy-relay.service

purge_logs=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --purge-logs) purge_logs=yes; shift ;;
        -h|--help) printf '%s\n' 'usage: sh uninstall.sh [--purge-logs]'; exit 0 ;;
        *) printf '%s\n' "uninstall: unknown argument: $1" >&2; exit 2 ;;
    esac
done

say() { printf '%s\n' "$*" 2>/dev/null || :; }
note() { printf '%s\n' "uninstall: $*" >&2 2>/dev/null || :; }
stop_here() { printf '%s\n' "uninstall: $*" >&2 2>/dev/null || :; exit 1; }

[ "$(id -u)" -eq 0 ] || stop_here 'run as root'

if [ ! -e "$OPT_DIR" ] && [ ! -e "$ETC_DIR" ] && [ ! -e "$UNIT" ] &&
    [ ! -e "$MANAGED" ] && [ ! -L "$MANAGED" ] && [ ! -L "$OPT_DIR" ] &&
    [ ! -L "$ETC_DIR" ] && [ ! -L "$UNIT" ]; then
    say 'uninstall: proxy-relay is not installed (nothing to remove)'
    exit 0
fi

for tool in systemctl sha256sum stat awk find sort rmdir rm mktemp; do
    command -v "$tool" >/dev/null 2>&1 || stop_here "missing required tool: $tool"
done

# ---- the managed inventory -------------------------------------------------
# Read before the stop: a run that cannot verify ownership changes nothing at
# all, not even the service state.
if [ -L "$MANAGED" ]; then
    stop_here "$MANAGED is a symbolic link; refusing to read an unverified inventory"
fi
if [ ! -f "$MANAGED" ]; then
    stop_here "no managed inventory at $MANAGED; nothing was removed (only registered objects are deleted; see docs/INSTALL.md section 8)"
fi

# ---- account ownership record ----------------------------------------------
# A missing record is not an error: it means the accounts were never proven to
# belong to this installation, and they will be kept. A symlink is refused so
# the record cannot point at a file outside the state directory.
if [ -L "$ACCOUNTS" ]; then
    stop_here "$ACCOUNTS is a symbolic link; refusing to read an unverified account record"
fi

tab=$(printf '\t')

# ---- stop gate -------------------------------------------------------------
# A failed stop is only acceptable when a second, independent query proves the
# unit is neither running nor on its way anywhere. `systemctl is-active
# --quiet` cannot show that: exit status 3 covers "inactive", "activating",
# "deactivating" and a query that was never answered. The state is read as two
# properties instead, and only inactive/failed with a non-transitional SubState
# passes.
unit_state_pair() { # prints "ActiveState<TAB>SubState"; non-zero on a bad query
    usp_active=
    usp_sub=
    usp_out=$(systemctl show -p ActiveState -p SubState "$UNIT_NAME" 2>/dev/null) || return 1
    while IFS= read -r usp_line; do
        case $usp_line in
            ActiveState=*) usp_active=${usp_line#ActiveState=} ;;
            SubState=*) usp_sub=${usp_line#SubState=} ;;
        esac
    done <<EOF
$usp_out
EOF
    [ -n "$usp_active" ] || return 1
    [ -n "$usp_sub" ] || return 1
    printf '%s\t%s\n' "$usp_active" "$usp_sub"
}

if ! systemctl stop "$UNIT_NAME" >/dev/null 2>&1; then
    unit_pair=$(unit_state_pair) ||
        stop_here "cannot determine whether proxy-relay.service is active (the systemctl state query failed); nothing was removed"
    unit_active=${unit_pair%%"$tab"*}
    unit_sub=${unit_pair#*"$tab"}
    case $unit_active in
        inactive|failed) ;;
        *)
            stop_here "proxy-relay.service is still active after a failed stop (ActiveState=$unit_active SubState=$unit_sub); nothing was removed"
            ;;
    esac
    case $unit_sub in
        start*|stop*|reload*|auto-restart)
            stop_here "proxy-relay.service is still transitioning (ActiveState=$unit_active SubState=$unit_sub); nothing was removed"
            ;;
    esac
    note "systemctl stop reported a failure, but the unit is $unit_active/$unit_sub; continuing"
fi

# ---- disable ---------------------------------------------------------------
unit_known=no
if [ -e "$UNIT" ] || [ -L "$UNIT" ]; then unit_known=yes; fi
load_state=$(systemctl show -p LoadState --value "$UNIT_NAME" 2>/dev/null) || load_state=
if [ "$load_state" = loaded ]; then unit_known=yes; fi
if [ "$unit_known" = yes ]; then
    if ! systemctl disable "$UNIT_NAME" >/dev/null 2>&1; then
        stop_here 'systemctl disable failed; nothing was removed'
    fi
else
    note 'no loaded unit to disable'
fi

# ---- systemd is healthy before the first deletion --------------------------
if ! systemctl daemon-reload >/dev/null 2>&1; then
    stop_here 'systemctl daemon-reload failed; nothing was removed'
fi

removed=0
kept=0
problems=0

# Read one record line as a whole. The state alone cannot distinguish an
# account this installation made from one that was deleted and then re-created
# under the same name: the uid/gid and the install-id are the identity that
# makes the difference, so they are parsed here and judged by the caller.
account_lookup() { # TYPE NAME -> ac_found, ac_state, ac_id, ac_uid, ac_gid
    ac_found=no
    ac_state=
    ac_id=
    ac_uid=
    ac_gid=
    [ -f "$ACCOUNTS" ] || return 0
    while IFS= read -r ar_line || [ -n "${ar_line:-}" ]; do
        case $ar_line in
            ''|'#'*) continue ;;
            *:*:*) ;;
            *) continue ;;
        esac
        ar_rest=${ar_line#*:}
        ar_type=${ar_line%%:*}
        ar_name=${ar_rest%%:*}
        ar_rest=${ar_rest#*:}
        [ "$ar_type" = "$1" ] && [ "$ar_name" = "$2" ] || continue
        ac_found=yes
        ac_state=${ar_rest%%:*}
        ar_rest=${ar_rest#*:}
        while [ -n "$ar_rest" ]; do
            ar_field=${ar_rest%%:*}
            case $ar_field in
                install-id=*) ac_id=${ar_field#install-id=} ;;
                uid=*) ac_uid=${ar_field#uid=} ;;
                gid=*) ac_gid=${ar_field#gid=} ;;
            esac
            case $ar_rest in
                *:*) ar_rest=${ar_rest#*:} ;;
                *) ar_rest= ;;
            esac
        done
        return 0
    done <"$ACCOUNTS"
    return 0
}

# The installation identity the record must name. Missing, unreadable or
# malformed means the record cannot be tied to this installation, and then
# nothing is removed.
install_id=
if [ -f "$INSTALL_ID" ] && [ ! -L "$INSTALL_ID" ]; then
    while IFS= read -r iid_line || [ -n "${iid_line:-}" ]; do
        install_id=$iid_line
        break
    done <"$INSTALL_ID"
fi
case ${install_id:-} in
    *[!0-9a-f]*|'') install_id= ;;
esac
if [ "${#install_id}" -ne 32 ]; then
    install_id=
fi

path_allowed() { # PATH  - only the fixed roots this package installs into
    case $1 in
        "$OPT_DIR"/*|"$ETC_DIR"/*|"$LOG_DIR"/*) return 0 ;;
        "$UNIT") return 0 ;;
    esac
    return 1
}

keep_one() { # PATH REASON
    kept=$((kept + 1))
    printf '%s\n' "uninstall: keeping $1 ($2)" >&2 2>/dev/null || :
}

malformed() { # LINE REASON
    printf '%s\n' "uninstall: ignoring malformed inventory line ($2): $1" >&2 2>/dev/null || :
    problems=1
}

remove_entry() { # KIND MODE SHA PATH
    re_kind=$1
    re_mode=$2
    re_sha=$3
    re_path=$4

    if ! path_allowed "$re_path"; then
        keep_one "$re_path" 'outside the managed roots'
        problems=1
        return 0
    fi
    if [ -L "$re_path" ]; then
        keep_one "$re_path" 'symbolic link'
        problems=1
        return 0
    fi
    if [ ! -e "$re_path" ]; then
        note "already absent: $re_path"
        return 0
    fi
    if [ ! -f "$re_path" ]; then
        keep_one "$re_path" 'not a regular file'
        problems=1
        return 0
    fi
    case $re_kind in
        file) ;;
        log)
            if [ "$purge_logs" != yes ]; then
                note "keeping log $re_path (--purge-logs not given)"
                return 0
            fi
            ;;
        *)
            keep_one "$re_path" "unknown kind '$re_kind'"
            problems=1
            return 0
            ;;
    esac
    re_actual_mode=$(stat -c '%a' -- "$re_path" 2>/dev/null) || re_actual_mode=
    if [ "$re_actual_mode" != "$re_mode" ]; then
        keep_one "$re_path" "mode ${re_actual_mode:-unknown}, recorded $re_mode"
        problems=1
        return 0
    fi
    re_actual_sha=$(sha256sum -- "$re_path" 2>/dev/null | awk '{print $1}') || re_actual_sha=
    if [ "$re_actual_sha" != "$re_sha" ]; then
        keep_one "$re_path" "content changed (sha256 ${re_actual_sha:-unreadable}, recorded $re_sha)"
        problems=1
        return 0
    fi
    if rm -f -- "$re_path" && [ ! -e "$re_path" ] && [ ! -L "$re_path" ]; then
        removed=$((removed + 1))
        say "removed $re_path"
    else
        keep_one "$re_path" 'could not be removed'
        problems=1
    fi
    return 0
}

while IFS= read -r line || [ -n "${line:-}" ]; do
    case $line in
        ''|'#'*) continue ;;
    esac
    case $line in
        *"$tab"*) ;;
        *) malformed "$line" 'no tab-separated fields'; continue ;;
    esac
    rest=$line
    m_kind=${rest%%"$tab"*}
    rest=${rest#*"$tab"}
    m_mode=${rest%%"$tab"*}
    rest=${rest#*"$tab"}
    m_sha=${rest%%"$tab"*}
    rest=${rest#*"$tab"}
    m_path=$rest
    case $m_path in
        *"$tab"*) malformed "$line" 'more than four fields'; continue ;;
        /*) ;;
        *) malformed "$line" 'path is not absolute'; continue ;;
    esac
    case $m_mode in
        ''|*[!0-7]*) malformed "$line" 'mode is not octal'; continue ;;
    esac
    case $m_sha in
        ''|*[!0-9a-f]*) malformed "$line" 'sha256 is not lower-case hex'; continue ;;
    esac
    [ "${#m_sha}" -eq 64 ] || { malformed "$line" 'sha256 is not 64 characters'; continue; }
    remove_entry "$m_kind" "$m_mode" "$m_sha" "$m_path"
done <"$MANAGED"

# ---- directories: rmdir only ----------------------------------------------
list_entries() { # DIR
    le_dir=$1
    note "  entries in $le_dir:"
    le_found=no
    while IFS= read -r le_entry; do
        [ -n "$le_entry" ] || continue
        le_found=yes
        note "  $le_entry"
    done <<EOF
$(find "$le_dir" -mindepth 1 -maxdepth 1 -print 2>/dev/null | LC_ALL=C sort)
EOF
    if [ "$le_found" = no ]; then
        note '  (none)'
    fi
    return 0
}

remove_dir_if_empty() { # DIR
    rd_dir=$1
    if [ -L "$rd_dir" ]; then
        note "keeping $rd_dir (symbolic link)"
        return 0
    fi
    if [ ! -e "$rd_dir" ]; then
        return 0
    fi
    if [ ! -d "$rd_dir" ]; then
        note "keeping $rd_dir (not a directory)"
        return 0
    fi
    if rmdir -- "$rd_dir" 2>/dev/null; then
        say "removed directory $rd_dir"
        return 0
    fi
    note "keeping $rd_dir (not empty)"
    list_entries "$rd_dir"
    return 0
}

remove_dir_if_empty "$OPT_DIR"
remove_dir_if_empty "$ETC_DIR"

if [ "$purge_logs" = yes ]; then
    remove_dir_if_empty "$LOG_DIR"
elif [ -d "$LOG_DIR" ]; then
    note "keeping $LOG_DIR (logs are only removed with --purge-logs)"
    list_entries "$LOG_DIR"
fi

# ---- nftables table --------------------------------------------------------
if command -v nft >/dev/null 2>&1; then
    if nft list table inet proxy_relay >/dev/null 2>&1; then
        if nft delete table inet proxy_relay >/dev/null 2>&1 &&
            ! nft list table inet proxy_relay >/dev/null 2>&1; then
            say 'removed nftables table inet proxy_relay'
        else
            note 'could not remove the nftables table inet proxy_relay'
            problems=1
        fi
    fi
else
    note 'nft is not installed; table inet proxy_relay (if present) was not touched'
fi

# ---- systemd after the unit is gone ----------------------------------------
if ! systemctl daemon-reload >/dev/null 2>&1; then
    note 'systemctl daemon-reload failed after the unit was removed; run it manually'
    problems=1
fi
systemctl reset-failed "$UNIT_NAME" >/dev/null 2>&1 || :

# ---- user and group, only with --purge-logs, only if we made them ----------
# install.sh's account record is the only proof of ownership, and it only
# proves anything together with the identity it stores: the same install-id as
# $INSTALL_ID and the same uid:gid the account has right now. A name match alone
# is not evidence - after a `--purge-logs` uninstall removes the account, the
# name can be taken again by something else, and the leftover record must not
# turn that account into one this package may delete.
accounts_rewrite() { # NEW_USER_LINE NEW_GROUP_LINE  - replaces matching record lines
    aw_tmp=$(mktemp "$STATE_DIR/.accounts.XXXXXX") || return 1
    {
        while IFS= read -r aw_line || [ -n "${aw_line:-}" ]; do
            aw_rest=${aw_line#*:}
            aw_type=${aw_line%%:*}
            aw_name=${aw_rest%%:*}
            if [ -n "$1" ] && [ "$aw_type" = user ] && [ "$aw_name" = "$USER_NAME" ]; then
                printf '%s\n' "$1"
            elif [ -n "$2" ] && [ "$aw_type" = group ] && [ "$aw_name" = "$GROUP_NAME" ]; then
                printf '%s\n' "$2"
            else
                printf '%s\n' "$aw_line"
            fi
        done <"$ACCOUNTS"
    } >"$aw_tmp" || { rm -f -- "$aw_tmp"; return 1; }
    chmod 0644 "$aw_tmp" || { rm -f -- "$aw_tmp"; return 1; }
    chown 0:0 "$aw_tmp" || { rm -f -- "$aw_tmp"; return 1; }
    mv -f -- "$aw_tmp" "$ACCOUNTS" || { rm -f -- "$aw_tmp"; return 1; }
    return 0
}

if [ "$purge_logs" = yes ]; then
    if command -v getent >/dev/null 2>&1; then
        acct_changed=no
        new_user_line=
        new_group_line=
        # Snapshot the group before the user is removed: userdel also removes
        # the user's private group (login.defs USERGROUPS_ENAB) when that group
        # has no other members and carries the user's name. The removal is then
        # still ours and must be recorded, even though the second look below
        # finds no group left to run groupdel on.
        pre_group_gid=
        if getent group "$GROUP_NAME" >/dev/null 2>&1; then
            pre_group_gid=$(getent group "$GROUP_NAME" | awk -F: '{ print $3 }') || pre_group_gid=
        fi
        if getent passwd "$USER_NAME" >/dev/null 2>&1; then
            cur_uid=$(getent passwd "$USER_NAME" | awk -F: '{ print $3 }') || cur_uid=
            cur_gid=$(getent passwd "$USER_NAME" | awk -F: '{ print $4 }') || cur_gid=
            account_lookup user "$USER_NAME"
            case $ac_state in
                created)
                    if [ -z "$install_id" ]; then
                        note "keeping user $USER_NAME (no readable installation identity at $INSTALL_ID; the record cannot be tied to this installation)"
                    elif [ "$ac_id" != "$install_id" ]; then
                        note "keeping user $USER_NAME (the record was written by install-id ${ac_id:-?}, not by this installation)"
                    elif [ "$ac_uid" != "$cur_uid" ] || [ "$ac_gid" != "$cur_gid" ]; then
                        note "keeping user $USER_NAME (live uid:gid $cur_uid:$cur_gid differs from the recorded ${ac_uid:-?}:${ac_gid:-?}; the account was re-created outside this installation)"
                    elif userdel "$USER_NAME" 2>/dev/null; then
                        say "removed user $USER_NAME (created by this installation)"
                        new_user_line="user:$USER_NAME:deleted:install-id=$install_id:uid=$cur_uid:gid=$cur_gid"
                        acct_changed=yes
                    else
                        note "could not remove user $USER_NAME"
                        problems=1
                    fi
                    ;;
                reused)
                    note "keeping user $USER_NAME (it existed before the installation; recorded as reused)"
                    ;;
                deleted)
                    note "keeping user $USER_NAME (the record says this installation already removed it; the account was created outside the installation)"
                    ;;
                *)
                    note "keeping user $USER_NAME (no ownership record for it in $ACCOUNTS)"
                    ;;
            esac
        fi
        if getent group "$GROUP_NAME" >/dev/null 2>&1; then
            cur_grp_gid=$(getent group "$GROUP_NAME" | awk -F: '{ print $3 }') || cur_grp_gid=
            account_lookup group "$GROUP_NAME"
            case $ac_state in
                created)
                    if [ -z "$install_id" ]; then
                        note "keeping group $GROUP_NAME (no readable installation identity at $INSTALL_ID; the record cannot be tied to this installation)"
                    elif [ "$ac_id" != "$install_id" ]; then
                        note "keeping group $GROUP_NAME (the record was written by install-id ${ac_id:-?}, not by this installation)"
                    elif [ "$ac_gid" != "$cur_grp_gid" ]; then
                        note "keeping group $GROUP_NAME (live gid $cur_grp_gid differs from the recorded ${ac_gid:-?}; the group was re-created outside this installation)"
                    elif groupdel "$GROUP_NAME" 2>/dev/null; then
                        say "removed group $GROUP_NAME (created by this installation)"
                        new_group_line="group:$GROUP_NAME:deleted:install-id=$install_id:gid=$cur_grp_gid"
                        acct_changed=yes
                    else
                        note "could not remove group $GROUP_NAME"
                        problems=1
                    fi
                    ;;
                reused)
                    note "keeping group $GROUP_NAME (it existed before the installation; recorded as reused)"
                    ;;
                deleted)
                    note "keeping group $GROUP_NAME (the record says this installation already removed it; the group was created outside the installation)"
                    ;;
                *)
                    note "keeping group $GROUP_NAME (no ownership record for it in $ACCOUNTS)"
                    ;;
            esac
        elif [ -n "$pre_group_gid" ]; then
            # The group was there before the user was removed and is gone now:
            # userdel took the private group with it. Record that removal under
            # the same proof the groupdel path would have required.
            account_lookup group "$GROUP_NAME"
            if [ "$ac_state" = created ] && [ -n "$install_id" ] &&
                [ "$ac_id" = "$install_id" ] && [ "$ac_gid" = "$pre_group_gid" ]; then
                note "group $GROUP_NAME was removed together with user $USER_NAME (created by this installation)"
                new_group_line="group:$GROUP_NAME:deleted:install-id=$install_id:gid=$pre_group_gid"
                acct_changed=yes
            else
                note "group $GROUP_NAME disappeared together with user $USER_NAME; the record was left unchanged"
            fi
        fi
        # A removed account must not stay recorded as `created`: the next
        # install would read that claim and hand it to whatever holds the name
        # by then. The uid/gid are kept in the `deleted` line for audit.
        if [ "$acct_changed" = yes ]; then
            if accounts_rewrite "$new_user_line" "$new_group_line"; then
                note "recorded the removal in $ACCOUNTS"
            else
                note "could not rewrite $ACCOUNTS; it still describes the removed account"
                problems=1
            fi
        fi
    else
        note 'getent is not available; the service user and group were not removed'
        problems=1
    fi
else
    if command -v getent >/dev/null 2>&1 &&
        { getent passwd "$USER_NAME" >/dev/null 2>&1 ||
            getent group "$GROUP_NAME" >/dev/null 2>&1; }; then
        note "keeping the service user/group ($USER_NAME) because --purge-logs was not given"
    fi
fi

# ---- report ----------------------------------------------------------------
say "uninstall: removed $removed registered object(s); $kept registered object(s) kept"
if [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ]; then
    note "keeping $STATE_DIR (transaction backups and the managed inventory; may contain old keys)"
fi
if [ "$problems" -ne 0 ]; then
    note 'finished with objects that were kept or could not be removed (exit 3)'
    exit 3
fi
exit 0
