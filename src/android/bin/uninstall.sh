#!/system/bin/sh
# Remove the installed package.
#
# A file is deleted only when its installed-manifest row proves all of:
#   * owner_class = package
#   * install_id   = this state directory's install-id
#   * sha256, mode and (st_dev, st_ino) equal the object on disk now
# Anything else is left in place and listed. adopted/operator objects are never
# deleted; an adopted base config stays exactly where the operator put it.
#
# The package Xray process is stopped (pid+starttime+argv identity) before its
# code goes away. A stop that cannot be confirmed keeps state/installed.manifest
# and exits non-zero: an uninstall that left a process running deleted code
# would be worse than no uninstall.
#
# state/, inbox/, logs/, the device id and config/android.conf belong to the
# operator and are kept.
#
# Exit codes: 0 removed, 3 stop failed, 5 managed files were left in place,
#             75 busy, 76 lock unavailable.
set -eu
umask 077
# The forced descriptor verdict of contract/lock.sh is a test hook; a
# production entry point never accepts one from its environment.
unset PM_LOCK_FD_INHERIT
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/lock.sh"
# Android's mksh hides descriptors from child processes; the kernel flock is
# taken by a flock child, so the uninstall re-executes itself under the
# configured BusyBox shell when that property is missing - before it reads or
# removes anything.
# 76 (documented in the header), not the generic 1: the lock cannot be proven
# and nothing has been changed.
if ! pm_lock_shell_init "$@"; then
    printf 'proxy-package: %s\n' \
        'flock cannot be proven: the running shell hides descriptors and no usable BUSYBOX_BIN shell was found' >&2
    exit 76
fi

require_root
conf_load "$PKG_ROOT/config/android.conf"
conf_export
[ "$PREFIX" = "$PKG_ROOT" ] || die "run the installed bin/uninstall.sh (found $PKG_ROOT, configuration names $PREFIX)"
private_dir "$STATE" || die "invalid private state directory: $STATE"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before uninstalling'
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH

row_owner() { # PATH
    _ro_ent=$(manifest_entry "$INSTALLED_MANIFEST" "$1") || return 1
    printf '%s\n' "$_ro_ent" | bb awk '{print $4}'
}

# Stop the package Xray through the same identity proof the hooks use. The stat
# record is written by platform_restart; a missing record means nothing of ours
# is running.
stop_xray() {
    export V11_PKG_ROOT=$PKG_ROOT
    export V11_STATE_DIR=$STATE
    export V11_XRAY_BIN=$XRAY_BIN
    export V11_BUSYBOX_BIN=$BUSYBOX_BIN
    export V11_SYSTEM_BIN=$SYSTEM_BIN
    export V11_JQ_BIN=$JQ_BIN
    export V11_SERVICE_STAT=$XRAY_SERVICE_STAT
    export JQ_BIN
    . "$XRAY_HOOKS"
    platform_stop "$STATE"
}

uninstall_body() {
    install_id=$(bb sed -n '1p' "$STATE/install-id" 2>/dev/null | bb tr -d '\r') || install_id=
    case $install_id in ''|*[!0-9a-f]*) die 'state/install-id is missing or corrupt; refusing to delete anything' ;; esac
    [ "${#install_id}" -eq 32 ] || die 'state/install-id is corrupt; refusing to delete anything'

    # --- stop what this package runs, before deleting any of its code --------
    stop_xray || {
        note 'cannot stop the package Xray; keeping state/installed.manifest'
        exit 3
    }

    # --- package data plane (only the plane this package recorded building) --
    if regular "$STATE/firewall-plane" && regular "$PREFIX/platform/android/firewall.sh"; then
        "$ANDROID_SH" "$PREFIX/platform/android/firewall.sh" remove >/dev/null 2>&1 ||
            note 'firewall.sh remove failed; package rules may remain'
    fi

    # --- delete only objects whose full identity still matches ---------------
    removed=0
    kept=0
    mismatched=0
    while read -r sum mode path iid owner ident || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        # The base config is device configuration the operator keeps (like
        # config/android.conf); it is never deleted by an uninstall.
        if [ "$path" = "$CONFIG" ]; then
            note "keeping base config: $path"
            kept=$((kept + 1))
            continue
        fi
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
            bb rm -f -- "$path" || die "cannot remove $path"
            removed=$((removed + 1))
        else
            note "leaving modified or replaced file: $path"
            kept=$((kept + 1))
            mismatched=$((mismatched + 1))
        fi
    done < "$INSTALLED_MANIFEST"

    # Empty directories are pruned deepest first; rmdir refuses a non-empty one.
    for dir in platform/android contract platform schema core lib bin docs config; do
        bb rmdir -- "$PREFIX/$dir" 2>/dev/null || :
    done

    if [ "$mismatched" -gt 0 ]; then
        printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
        printf 'proxy-package: %s managed files were left in place (listed above); keeping %s\n' \
            "$mismatched" "$INSTALLED_MANIFEST"
        exit 5
    fi
    bb rm -f -- "$INSTALLED_MANIFEST" || die 'cannot remove the installation record'

    printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
    [ "$kept" = 0 ] || printf 'proxy-package: left %s objects in place (listed above)\n' "$kept"
    printf 'proxy-package: kept %s, %s, %s, %s and %s\n' \
        "$STATE" "$INBOX" "$LOG_DIR" "$DEVICE_FILE" "$PREFIX/config/android.conf"
    return 0
}

pm_lock_capability "$STATE" || {
    printf 'proxy-package: %s\n' 'flock cannot be proven on the state filesystem' >&2
    exit 76
}
_uninstall_rc=0
pm_lock_run "$STATE/apply.lock" uninstall_body && _uninstall_rc=0 || _uninstall_rc=$?
case $_uninstall_rc in
    0) exit 0 ;;
    75) die 'another install, upgrade or uninstall is running' ;;
    76) printf 'proxy-package: %s\n' 'transaction lock unavailable (the transaction did not run)' >&2; exit 76 ;;
    *) exit "$_uninstall_rc" ;;
esac
