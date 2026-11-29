#!/bin/sh
# Remove the installed package.
#
# Only files recorded in state/installed.manifest whose bytes and mode still
# match that record are deleted. state/, inbox/ and config/package.conf belong
# to the operator and are kept, so a reinstall resumes from the same device.
# A file the operator changed is left in place and reported, never deleted.
#
# The three units this package rendered are stopped and disabled before their
# files go away; an uninstall that left a unit pointing at deleted code would be
# worse than no uninstall. The Xray asset drop-in recorded by install.sh is
# deleted the same way, and only while its bytes still match the record. A
# repeated run is idempotent.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"

require_root
conf_load "$PKG_ROOT/config/package.conf"
conf_export
[ "$PREFIX" = "$PKG_ROOT" ] || die "run the installed uninstall.sh (found $PKG_ROOT, configuration names $PREFIX)"
private_dir "$STATE_DIR" || die "invalid private state directory: $STATE_DIR"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before uninstalling'

lock_acquire "$STATE_DIR/install.lock.d" "$STATE_DIR" || die 'another install or upgrade is running'
trap 'lock_release "$STATE_DIR/install.lock.d"' 0
if [ "$(lock_status "$STATE_DIR/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

recorded() { # ABSPATH
    [ -f "$INSTALLED_MANIFEST" ] || return 1
    awk -v p="$1" '$3==p {found=1} END {exit !found}' "$INSTALLED_MANIFEST" 2>/dev/null
}
unit_file() { # UNIT -> path in SYSTEMD_UNIT_DIR
    printf '%s/%s\n' "$SYSTEMD_UNIT_DIR" "$1"
}

# --- stop and disable the units this package owns ---------------------------
for unit in "$GUARD_UNIT" "$APPLY_UNIT"; do
    file=$(unit_file "$unit")
    recorded "$file" || continue
    [ -f "$file" ] || continue
    "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" disable --now "$unit" >/dev/null 2>&1 || :
done
file=$(unit_file "$TIMER_UNIT")
if recorded "$file" && [ -f "$file" ]; then
    "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" disable --now "$TIMER_UNIT" >/dev/null 2>&1 || :
fi

# --- delete only unmodified managed files -----------------------------------
removed=0
kept=0
while read -r sum mode path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        continue
    fi
    if regular "$path" && [ "$(sha256_of "$path")" = "$sum" ] && [ "$(file_mode "$path")" = "$mode" ]; then
        rm -f -- "$path" || die "cannot remove $path"
        removed=$((removed + 1))
    else
        note "leaving modified file: $path"
        kept=$((kept + 1))
    fi
done < "$INSTALLED_MANIFEST"

"$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload >/dev/null 2>&1 || :
"$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" reset-failed "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT" >/dev/null 2>&1 || :

# Empty directories are pruned deepest first; rmdir refuses a non-empty one.
for dir in platform/"$PLATFORM"/units platform/"$PLATFORM" platform schema core lib bin docs config; do
    rmdir -- "$PREFIX/$dir" 2>/dev/null || :
done
# The Xray asset drop-in lives beside the operator's Xray unit, outside PREFIX;
# its own directory is only removed when this uninstall left it empty.
rmdir -- "$XRAY_ASSET_DROPIN_DIR" 2>/dev/null || :

rm -f -- "$INSTALLED_MANIFEST" || die 'cannot remove the installation record'

printf 'proxy-package: removed %s managed files from %s\n' "$removed" "$PREFIX"
[ "$kept" = 0 ] || printf 'proxy-package: left %s modified files in place (listed above)\n' "$kept"
printf 'proxy-package: kept %s, %s and %s\n' "$STATE_DIR" "$INBOX_DIR" "$PREFIX/config/package.conf"
