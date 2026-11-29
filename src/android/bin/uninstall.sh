#!/system/bin/sh
# Remove the installed package.
#
# Only files recorded in state/installed.manifest whose bytes still match that
# record are deleted. state/, inbox/, logs/, the device id and
# config/android.conf belong to the operator and are kept, so a reinstall
# resumes from the same device. A file the operator changed is left in place and
# reported, never deleted. The phone sshd is never signalled or stopped.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"

require_root
conf_load "$PKG_ROOT/config/android.conf"
conf_export
[ "$PREFIX" = "$PKG_ROOT" ] || die "run the installed bin/uninstall.sh (found $PKG_ROOT, configuration names $PREFIX)"
private_dir "$STATE" || die "invalid private state directory: $STATE"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before uninstalling'

lock_acquire "$STATE/install.lock.d" "$STATE" || die 'another install or upgrade is running'
trap 'lock_release "$STATE/install.lock.d"' 0
if [ "$(lock_status "$STATE/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

recorded() { # ABSPATH
    [ -f "$INSTALLED_MANIFEST" ] || return 1
    bb awk -v p="$1" '$3==p {found=1} END {exit !found}' "$INSTALLED_MANIFEST" 2>/dev/null
}
recorded_hash() { # ABSPATH
    bb awk -v p="$1" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null
}

# --- service.d hook ---------------------------------------------------------
# The hook lives outside the package. It is removed only while it still holds
# the bytes the installation recorded; an edited or foreign hook is left alone.
hook_kept=no
if [ -e "$BOOT_HOOK" ] || [ -L "$BOOT_HOOK" ]; then
    hook_sum=$(recorded_hash "$BOOT_HOOK") || hook_sum=
    if regular "$BOOT_HOOK" && [ -n "$hook_sum" ] && [ "$(sha256_of "$BOOT_HOOK")" = "$hook_sum" ]; then
        bb rm -f -- "$BOOT_HOOK" || die 'failed to remove the service.d hook'
    else
        [ -n "$hook_sum" ] || note "leaving unrecorded service.d hook: $BOOT_HOOK"
        [ -z "$hook_sum" ] || note "leaving edited service.d hook: $BOOT_HOOK"
        hook_kept=yes
    fi
fi

# --- transparent data plane -------------------------------------------------
# firewall.sh detaches only the plane this package recorded building; nothing
# else is touched. A failure is reported and never blocks the rest.
fw_rc=0
if regular "$PACKAGE_DIR/platform/android/firewall.sh"; then
    "$ANDROID_SH" "$PACKAGE_DIR/platform/android/firewall.sh" remove >/dev/null 2>&1 || fw_rc=$?
else
    fw_rc=missing
fi

# --- managed files ----------------------------------------------------------
removed=0
kept=0
while read -r sum mode path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    [ "$path" = "$BOOT_HOOK" ] && continue
    case $path in
        "$STATE"/*|"$INBOX"/*|"$LOG_DIR"/*|"$DEVICE_FILE"|"$PREFIX/config/android.conf") continue ;;
    esac
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        continue
    fi
    if regular "$path" && [ "$(sha256_of "$path")" = "$sum" ] && [ "$(file_mode "$path")" = "$mode" ]; then
        bb rm -f -- "$path" || die "cannot remove $path"
        removed=$((removed + 1))
    else
        note "leaving modified file: $path"
        kept=$((kept + 1))
    fi
done < "$INSTALLED_MANIFEST"

# Empty directories are pruned deepest first; rmdir refuses a non-empty one.
for dir in platform/android/legacy platform/android platform schema core lib bin docs config; do
    bb rmdir -- "$PREFIX/$dir" 2>/dev/null || :
done
bb rm -f -- "$INSTALLED_MANIFEST" || die 'cannot remove the installation record'

case $fw_rc in
    0) printf '%s\n' 'proxy-package: package data plane removed' ;;
    missing) printf '%s\n' 'proxy-package: firewall.sh absent; package data plane not removed' >&2 ;;
    *) printf 'proxy-package: firewall.sh remove failed (rc=%s); package rules may remain\n' "$fw_rc" >&2 ;;
esac
printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
[ "$kept" = 0 ] || printf 'proxy-package: left %s modified files in place (listed above)\n' "$kept"
[ "$hook_kept" = no ] || printf '%s\n' 'proxy-package: left the service.d hook in place'
printf 'proxy-package: kept %s, %s, %s and %s\n' "$STATE" "$INBOX" "$LOG_DIR" "$DEVICE_FILE"
printf '%s\n' 'proxy-package: phone sshd was not touched; stop it with the phone ssh tooling if needed'
