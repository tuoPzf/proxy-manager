#!/bin/sh
# Remove the installed package.
#
# A file is deleted only when its installed-manifest row proves all of:
#   * owner_class = package
#   * install_id   = this state directory's install-id
#   * sha256, mode and (st_dev, st_ino) equal the object on disk now
# Anything else is left in place and listed. adopted/operator objects are never
# deleted; an adopted Xray unit is restored to the state recorded at takeover
# and verified, never removed.
#
# The record itself is validated as a whole before anything is stopped or
# deleted: a row with a missing field (the old five-field form), an unknown
# owner class or an unreadable identity refuses the run and keeps both the
# record and every object. A unit is only stopped after the same identity proof
# (install id, owner, sha, mode, dev:ino); a mismatch leaves the service
# running and the record untouched. An is-active answer of "inactive" (rc 3) is
# a normal stop confirmation; any other non-zero status is a query failure and
# never counts as "down".
#
# The three units this package rendered are stopped and disabled before their
# files go away. A stop that cannot be confirmed keeps state/installed.manifest
# and exits non-zero: an uninstall that left a unit pointing at deleted code
# would be worse than no uninstall.
#
# The whole body runs under the same kernel flock (state/apply.lock) as
# install, upgrade, apply and guard; a lock that cannot be proven free refuses
# the run. The pending-transaction check is repeated inside the lock.
#
# Exit codes: 0 removed, 3 unit stop failed, 4 adopt restore unproven,
#             5 managed files were left in place, 6 unit identity mismatch
#             (service left running), 7 malformed installed record,
#             75 busy, 76 lock unavailable.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/lock.sh"

require_root
conf_load "$PKG_ROOT/config/package.conf"
conf_export
[ "$PREFIX" = "$PKG_ROOT" ] || die "run the installed uninstall.sh (found $PKG_ROOT, configuration names $PREFIX)"
private_dir "$STATE_DIR" || die "invalid private state directory: $STATE_DIR"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'

unit_file() { # UNIT -> path in SYSTEMD_UNIT_DIR
    printf '%s/%s\n' "$SYSTEMD_UNIT_DIR" "$1"
}

# Row lookup identical to lib/common.sh: prints "sha mode install_id owner ident".
row_for() { # PATH
    manifest_entry "$INSTALLED_MANIFEST" "$1"
}

row_owner() { # PATH
    _ro_ent=$(row_for "$1") || return 1
    printf '%s\n' "$_ro_ent" | awk '{print $4}'
}

# Stop and disable one unit and prove it is down. The unit must be a package
# object of *this* installation whose bytes, mode and inode are unchanged; a
# mismatch (2) leaves the service alone, a failed stop or an unreadable state
# query (1) reports failure.
stop_unit() { # UNIT
    _su_file=$(unit_file "$1")
    _su_ent=$(row_for "$_su_file" 2>/dev/null) || return 0
    _su_sum=${_su_ent%% *}; _su_rest=${_su_ent#* }
    _su_mode=${_su_rest%% *}; _su_rest=${_su_rest#* }
    _su_iid=${_su_rest%% *}; _su_rest=${_su_rest#* }
    _su_owner=${_su_rest%% *}
    _su_ident=${_su_rest#* }
    [ "$_su_owner" = package ] || return 0
    # A unit file that is already gone starts nothing; only an object that is
    # still present but no longer matches must refuse the stop.
    if [ ! -e "$_su_file" ] && [ ! -L "$_su_file" ]; then
        return 0
    fi
    if ! regular "$_su_file" ||
        [ "$_su_iid" != "$install_id" ] ||
        [ -z "$_su_ident" ] ||
        [ "$(sha256_of "$_su_file")" != "$_su_sum" ] ||
        [ "$(file_mode "$_su_file")" != "$_su_mode" ] ||
        [ "$(file_ident "$_su_file")" != "$_su_ident" ]; then
        note "identity mismatch; not stopping $1: $_su_file"
        return 2
    fi
    "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" disable --now "$1" >/dev/null 2>&1 || return 1
    # is-active: 0 = active (stop failed), 3 = not running (normal, including
    # "failed"/"unknown"), anything else = the query itself failed.
    _su_rc=0
    _su_state=$("$TIMEOUT_BIN" -k 5s 20s "$SYSTEMCTL_BIN" is-active "$1" 2>/dev/null) || _su_rc=$?
    _su_state=$(printf '%s' "$_su_state" | tr -d ' \r\n')
    case $_su_rc in
        0) return 1 ;;
        3)
            case $_su_state in
                inactive|failed|unknown|'') return 0 ;;
            esac
            return 1
            ;;
        *) return 1 ;;
    esac
}

uninstall_body() {
    # state/apply.lock is already held; that excludes apply, guard and one
    # another. Probing it again would only see our own descriptor.
    absent "$PENDING_STATE" || die 'a transaction is pending; settle it before uninstalling'
    install_id=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || install_id=
    case $install_id in ''|*[!0-9a-f]*) die 'state/install-id is missing or corrupt; refusing to delete anything' ;; esac
    [ "${#install_id}" -eq 32 ] || die 'state/install-id is corrupt; refusing to delete anything'

    # The record is validated as a unit *before* the first stop or unlink. A
    # row we cannot fully read is not "best effort": the whole run is refused.
    if ! manifest_validate "$INSTALLED_MANIFEST"; then
        note "state/installed.manifest is malformed (five fields, unknown owner or bad identity); refusing"
        exit 7
    fi

    # --- verify every package unit before touching any of them ---------------
    # A unit whose identity no longer matches is left running and the whole
    # uninstall is refused before the first stop or unlink.
    for _vu_unit in "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT" "$XRAY_UNIT"; do
        _vu_file=$(unit_file "$_vu_unit")
        _vu_ent=$(manifest_entry "$INSTALLED_MANIFEST" "$_vu_file" 2>/dev/null) || continue
        _vu_sum=${_vu_ent%% *}; _vu_rest=${_vu_ent#* }
        _vu_mode=${_vu_rest%% *}; _vu_rest=${_vu_rest#* }
        _vu_iid=${_vu_rest%% *}; _vu_rest=${_vu_rest#* }
        _vu_owner=${_vu_rest%% *}
        _vu_ident=${_vu_rest#* }
        [ "$_vu_owner" = package ] || continue
        # Only an object that still exists can be stopped; a missing file is
        # reported by the deletion pass, not as a stop conflict.
        [ -e "$_vu_file" ] || [ -L "$_vu_file" ] || continue
        if ! regular "$_vu_file" ||
            [ "$_vu_iid" != "$install_id" ] ||
            [ -z "$_vu_ident" ] ||
            [ "$(sha256_of "$_vu_file")" != "$_vu_sum" ] ||
            [ "$(file_mode "$_vu_file")" != "$_vu_mode" ] ||
            [ "$(file_ident "$_vu_file")" != "$_vu_ident" ]; then
            note "identity mismatch; not stopping $_vu_unit: $_vu_file"
            note "keeping $INSTALLED_MANIFEST"
            exit 6
        fi
    done

    # --- stop what this package runs before deleting any unit -----------------
    for unit in "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT"; do
        _st_rc=0
        stop_unit "$unit" || _st_rc=$?
        case $_st_rc in
            0) ;;
            2) note "cannot stop $unit: its identity no longer matches the record; keeping $INSTALLED_MANIFEST"
               exit 6 ;;
            *) note "cannot stop $unit; keeping $INSTALLED_MANIFEST"
               exit 3 ;;
        esac
    done
    _xray_unit_file=$(unit_file "$XRAY_UNIT")
    _xu_owner=$(row_owner "$_xray_unit_file" 2>/dev/null || :)
    case $_xu_owner in
        package)
            _st_rc=0
            stop_unit "$XRAY_UNIT" || _st_rc=$?
            case $_st_rc in
                0) ;;
                2) note "cannot stop $XRAY_UNIT: its identity no longer matches the record; keeping $INSTALLED_MANIFEST"
                   exit 6 ;;
                *) note "cannot stop $XRAY_UNIT; keeping $INSTALLED_MANIFEST"
                   exit 3 ;;
            esac
            ;;
        adopted)
            # --- an adopted Xray unit is restored, never deleted -------------
            _ar_rec=$(adopt_find_record "$_xray_unit_file" 2>/dev/null) || _ar_rec=
            if [ -z "$_ar_rec" ]; then
                note "unknown: no adopt record for $_xray_unit_file; keeping $INSTALLED_MANIFEST"
                exit 4
            fi
            if ! adopt_restore_unit "$_ar_rec"; then
                note "unknown: could not prove the adopted unit was restored; keeping $INSTALLED_MANIFEST"
                exit 4
            fi
            ;;
    esac

    # --- delete only objects whose full identity still matches ---------------
    removed=0
    kept=0
    mismatched=0
    while read -r sum mode path iid owner ident || [ -n "${path:-}" ]; do
        [ -n "${path:-}" ] || continue
        case ${owner:-} in
            adopted|operator)
                note "keeping ${owner} object: $path"
                kept=$((kept + 1))
                continue
                ;;
            package) ;;
            *)
                note "keeping ${owner:-unknown-owned} object: $path"
                kept=$((kept + 1))
                continue
                ;;
        esac
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            continue
        fi
        if regular "$path" &&
            [ "${iid:-}" = "$install_id" ] &&
            [ -n "${ident:-}" ] &&
            [ "$(sha256_of "$path")" = "$sum" ] &&
            [ "$(file_mode "$path")" = "$mode" ] &&
            [ "$(file_ident "$path")" = "$ident" ]; then
            rm -f -- "$path" || die "cannot remove $path"
            removed=$((removed + 1))
        else
            note "leaving modified or replaced file: $path"
            kept=$((kept + 1))
            mismatched=$((mismatched + 1))
        fi
    done < "$INSTALLED_MANIFEST"

    "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload >/dev/null 2>&1 || :
    "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" reset-failed "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT" >/dev/null 2>&1 || :

    # Empty directories are pruned deepest first; rmdir refuses a non-empty one.
    for dir in platform/"$PLATFORM"/units platform/"$PLATFORM" platform schema core lib bin docs config \
        share/xray share; do
        rmdir -- "$PREFIX/$dir" 2>/dev/null || :
    done
    # The Xray asset drop-in lives beside the operator's Xray unit, outside
    # PREFIX; its own directory is only removed when this uninstall left it empty.
    rmdir -- "$XRAY_ASSET_DROPIN_DIR" 2>/dev/null || :
    [ -z "${_ar_rec:-}" ] || rmdir -- "$XRAY_ADOPT_DROPIN_DIR" 2>/dev/null || :

    if [ "$mismatched" -gt 0 ]; then
        printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
        printf 'proxy-package: %s managed files were left in place (listed above); keeping %s\n' \
            "$mismatched" "$INSTALLED_MANIFEST"
        exit 5
    fi
    rm -f -- "$INSTALLED_MANIFEST" || die 'cannot remove the installation record'

    printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
    [ "$kept" = 0 ] || printf 'proxy-package: left %s objects in place (listed above)\n' "$kept"
    printf 'proxy-package: kept %s, %s and %s\n' "$STATE_DIR" "$INBOX_DIR" "$PREFIX/config/package.conf"
    return 0
}

pm_lock_capability "$STATE_DIR" || die 'flock cannot be proven on the state filesystem'
_uninstall_rc=0
pm_lock_run "$STATE_DIR/apply.lock" uninstall_body && _uninstall_rc=0 || _uninstall_rc=$?
case $_uninstall_rc in
    0) exit 0 ;;
    75) die 'another install, upgrade or uninstall is running' ;;
    76) die 'transaction lock unavailable' ;;
    *) exit "$_uninstall_rc" ;;
esac
