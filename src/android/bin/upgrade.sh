#!/system/bin/sh
# Replace the installed code from a newer bundle.
#
#   upgrade.sh --source DIR [--prefix DIR] [--dry-run]
#
# Only code is replaced: core/ schema/ platform/ bin/ lib/ VERSION. state/,
# inbox/, logs/, the device id and config/android.conf belong to the operator
# and are never touched here. The runtime is not restarted on purpose: a running
# guard keeps the code it already loaded, and the next apply/reload picks up the
# new code.
#
# The installed tree is copied to STATE/upgrade-backup/<token>/ with
# manifest.before and manifest.after, STATE/upgrade.json records the transaction
# as in-progress before the first file is replaced, and a failure replays
# manifest.before file by file. Only a tree that hashes back to manifest.before
# counts as a rollback.
#
# Exit codes: 0 upgraded, 1 refused (nothing written), 2 rolled back,
#             3 rollback not confirmed (backup and manifests kept).
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"
. "$PKG_ROOT/lib/json.sh"

usage() { printf '%s\n' 'usage: upgrade.sh --source DIR [--prefix DIR] [--dry-run]' >&2; exit 2; }
note() { printf 'upgrade: %s\n' "$*" >&2; }

prefix_arg=
source_arg=
dry=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --source) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$source_arg" ] || usage; source_arg=$2; shift 2 ;;
        --prefix) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$prefix_arg" ] || usage; prefix_arg=$2; shift 2 ;;
        --dry-run) [ "$dry" = no ] || usage; dry=yes; shift ;;
        *) usage ;;
    esac
done
require_root
prefix=$(abs_dir "${prefix_arg:-$PKG_ROOT}") || die "installed prefix not available: ${prefix_arg:-$PKG_ROOT}"
conf_load "$prefix/config/android.conf"
conf_export
[ "$PREFIX" = "$prefix" ] || die "PREFIX in the installed configuration is $PREFIX, not $prefix"

source=$(abs_dir "${source_arg:-$PKG_ROOT}") || die "source directory not available: ${source_arg:-$PKG_ROOT}"
case $source in
    "$PREFIX"|"$PREFIX"/*) die 'source must be a new bundle, not the installed tree' ;;
esac
manifest_verify "$source" "$source/MANIFEST.sha256"
manifest_extra_check "$source" "$source/MANIFEST.sha256"

private_dir "$STATE" || die "invalid private state directory: $STATE"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before upgrading'
absent "$INBOX/.ready" || die 'the inbox holds a ready publication; let it be applied first'
absent "$INBOX/.attempted" || die 'an inbox attempt is in progress; wait for it to finish'

replaced_rel() { # REL
    case $1 in
        core/*|schema/*|platform/*|bin/*|lib/*|VERSION) return 0 ;;
    esac
    return 1
}

plan=$(bb mktemp "$STATE/.upgrade-plan.XXXXXXXX") || die 'cannot stage upgrade plan'
trap 'bb rm -f -- "$plan"' 0
while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    rel=${line##* }
    replaced_rel "$rel" || continue
    printf '%s\n' "$line" >> "$plan" || die 'cannot write upgrade plan'
done < "$source/MANIFEST.sha256"
[ -s "$plan" ] || die 'source bundle contains no upgradeable files'
planned=$(bb wc -l < "$plan")

if [ "$dry" = yes ]; then
    changed=0
    while read -r sum mode rel; do
        if regular "$PREFIX/$rel" && [ "$(sha256_of "$PREFIX/$rel")" = "$sum" ] &&
            [ "$(file_mode "$PREFIX/$rel")" = "$mode" ]; then
            continue
        fi
        printf 'would replace %s\n' "$rel"
        changed=$((changed + 1))
    done < "$plan"
    printf 'upgrade: %s planned, %s differ, version %s -> %s\n' \
        "$planned" "$changed" "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" \
        "$(bb sed -n '1p' "$source/VERSION" 2>/dev/null || printf unknown)"
    exit 0
fi

lock_acquire "$STATE/install.lock.d" "$STATE" || die 'another install or upgrade is running'
trap 'bb rm -f -- "$plan"; lock_release "$STATE/install.lock.d"' 0
if [ "$(lock_status "$STATE/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

token=$(bb tr -d '-' < /proc/sys/kernel/random/uuid 2>/dev/null) || die 'cannot generate an upgrade token'
case $token in ''|*[!0-9a-f]*) die 'cannot generate an upgrade token' ;; esac
[ "${#token}" = 32 ] || die 'cannot generate an upgrade token'
backup=$STATE/upgrade-backup/$token
bb mkdir -m 0700 -p -- "$backup/tree" || die 'cannot create the backup directory'
private_dir "$backup" || die 'invalid private backup directory'
before=$backup/manifest.before
after=$backup/manifest.after
journal=$STATE/upgrade.json
: > "$before" || die 'cannot write manifest.before'

write_journal() { # STATUS
    wj_tmp=$(bb mktemp "$STATE/.upgrade-json.XXXXXXXX") || return 1
    "$JQ_BIN" -nc --arg t "$token" --arg p "$1" --arg b "$backup" \
        '{schema:1,token:$t,status:$p,backup:$b}' > "$wj_tmp" 2>/dev/null &&
        bb chmod 0600 "$wj_tmp" && bb mv -fT -- "$wj_tmp" "$journal"
}

# Backup keeps content; modes ride in manifest.before.
while read -r sum mode rel; do
    if regular "$PREFIX/$rel"; then
        case $rel in */*) bb mkdir -p -- "$backup/tree/${rel%/*}" 2>/dev/null || die "cannot stage backup for $rel" ;; esac
        bb cp -p -- "$PREFIX/$rel" "$backup/tree/$rel" || die "cannot back up $rel"
        manifest_write_entry "$before" "$PREFIX/$rel" || die "cannot record $rel"
    fi
done < "$plan"
bb sort -o "$before" "$before" || die 'cannot sort manifest.before'
write_journal in-progress || die 'cannot publish the upgrade journal'
bb sync 2>/dev/null || true

rollback() {
    rb_ok=1
    while read -r rsum rmode rel; do
        rt=$PREFIX/$rel
        if [ -f "$backup/tree/$rel" ]; then
            rb_dir=${rt%/*}
            rb_tmp=$(bb mktemp "$rb_dir/.upgrade.XXXXXXXX") || { rb_ok=0; continue; }
            if ! bb cp -- "$backup/tree/$rel" "$rb_tmp" || ! bb chmod "$rmode" "$rb_tmp" ||
                ! bb chown 0:0 "$rb_tmp" || ! bb mv -fT -- "$rb_tmp" "$rt"; then
                bb rm -f -- "$rb_tmp"; rb_ok=0; continue
            fi
            [ "$(sha256_of "$rt")" = "$rsum" ] || rb_ok=0
        fi
    done < "$before"
    while read -r psum pmode rel; do
        if ! bb grep -qF -- " $PREFIX/$rel" "$before" 2>/dev/null; then
            bb rm -f -- "$PREFIX/$rel" 2>/dev/null || rb_ok=0
        fi
    done < "$plan"
    [ "$rb_ok" = 1 ]
}

fail_upgrade() { # REASON
    note "failed: $1; rolling back"
    if rollback; then
        write_journal rolled-back || :
        exit 2
    fi
    write_journal rollback-unconfirmed || :
    exit 3
}

while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    mode=${line#* }
    mode=${mode%% *}
    rel=${line##* }
    src=$source/$rel
    dst=$PREFIX/$rel
    dst_dir=${dst%/*}
    [ -d "$dst_dir" ] || bb mkdir -p -- "$dst_dir" || fail_upgrade "cannot create $dst_dir"
    tmp=$(bb mktemp "$dst_dir/.upgrade.XXXXXXXX") || fail_upgrade "cannot stage $rel"
    if ! bb cp -- "$src" "$tmp" || ! bb chmod "$mode" "$tmp" || ! bb chown 0:0 "$tmp" ||
        ! bb mv -fT -- "$tmp" "$dst"; then
        bb rm -f -- "$tmp"
        fail_upgrade "cannot replace $rel"
    fi
done < "$plan"

while read -r sum mode rel; do
    if ! regular "$PREFIX/$rel" || [ "$(sha256_of "$PREFIX/$rel")" != "$sum" ] ||
        [ "$(file_mode "$PREFIX/$rel")" != "$mode" ]; then
        fail_upgrade "post-replacement verification failed for $rel"
    fi
done < "$plan"

# The bundle manifest and the installation record describe the installed set.
manifest_tmp=$(bb mktemp "$STATE/.manifest.XXXXXXXX") || fail_upgrade 'cannot stage manifest'
bb cp -- "$source/MANIFEST.sha256" "$manifest_tmp" || fail_upgrade 'cannot copy manifest'
bb chmod 0644 "$manifest_tmp" && bb chown 0:0 "$manifest_tmp" &&
    bb mv -fT -- "$manifest_tmp" "$PREFIX/MANIFEST.sha256" || fail_upgrade 'cannot publish manifest'

installed_tmp=$(bb mktemp "$STATE/.installed.XXXXXXXX") || fail_upgrade 'cannot stage installed manifest'
while read -r osum omode opath || [ -n "$opath" ]; do
    [ -n "$opath" ] || continue
    orel=${opath#"$PREFIX"/}
    if [ "$orel" != "$opath" ] && replaced_rel "$orel"; then
        continue
    fi
    if [ "$opath" = "$PREFIX/MANIFEST.sha256" ] || [ "$opath" = "$BOOT_HOOK" ]; then
        continue
    fi
    printf '%s %s %s\n' "$osum" "$omode" "$opath" >> "$installed_tmp" ||
        fail_upgrade 'cannot rewrite installed manifest'
done < "$INSTALLED_MANIFEST"
while read -r sum mode rel; do
    manifest_write_entry "$installed_tmp" "$PREFIX/$rel" ||
        fail_upgrade 'cannot record installed manifest'
done < "$plan"
manifest_write_entry "$installed_tmp" "$PREFIX/MANIFEST.sha256" ||
    fail_upgrade 'cannot record the manifest'
bb sort -o "$installed_tmp" "$installed_tmp" || fail_upgrade 'cannot sort installed manifest'

# Refresh the rendered service.d hook. It is a derived artifact: the new bytes
# replace the old only while the old file still matches the previous record.
refresh_hook() {
    rh_src=$source/platform/android/service-hook.sh.in
    regular "$rh_src" || return 0
    rh_tmp=$(bb mktemp "$STATE/.hook.XXXXXXXX") || return 1
    if ! conf_render "$rh_src" "$rh_tmp"; then bb rm -f -- "$rh_tmp"; return 1; fi
    bb chmod 0755 "$rh_tmp" || { bb rm -f -- "$rh_tmp"; return 1; }
    if [ -e "$BOOT_HOOK" ] || [ -L "$BOOT_HOOK" ]; then
        if ! regular "$BOOT_HOOK"; then bb rm -f -- "$rh_tmp"; note "service.d path is not a regular file: $BOOT_HOOK"; return 0; fi
        if bb cmp -s -- "$rh_tmp" "$BOOT_HOOK"; then bb rm -f -- "$rh_tmp"; return 0; fi
        rh_prev=$(bb awk -v p="$BOOT_HOOK" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || rh_prev=
        if [ -z "$rh_prev" ] || [ "$(sha256_of "$BOOT_HOOK")" != "$rh_prev" ]; then
            bb rm -f -- "$rh_tmp"
            note "service.d hook was edited; not replaced: $BOOT_HOOK"
            return 0
        fi
    fi
    bb chown 0:0 "$rh_tmp" && bb mv -fT -- "$rh_tmp" "$BOOT_HOOK" ||
        { bb rm -f -- "$rh_tmp"; return 1; }
    return 0
}
refresh_hook || note 'could not refresh the service.d hook; re-run bin/install.sh'
# Record the hook's current bytes (either the refreshed one or the unchanged
# one) so a later run can still prove ownership.
if regular "$BOOT_HOOK"; then
    manifest_write_entry "$installed_tmp" "$BOOT_HOOK" || fail_upgrade 'cannot record the service hook'
fi

bb chmod 0600 "$installed_tmp" && bb chown 0:0 "$installed_tmp" &&
    bb mv -fT -- "$installed_tmp" "$INSTALLED_MANIFEST" || fail_upgrade 'cannot publish installed manifest'

while read -r sum mode rel; do
    manifest_write_entry "$after" "$PREFIX/$rel" || fail_upgrade 'cannot write manifest.after'
done < "$plan"
bb sort -o "$after" "$after" || fail_upgrade 'cannot sort manifest.after'
write_journal complete || note 'journal update failed; upgrade itself is complete'
bb sync 2>/dev/null || true

printf 'upgrade: replaced %s files, version %s -> %s\n' \
    "$planned" "$(bb sed -n '1p' "$backup/tree/VERSION" 2>/dev/null || printf unknown)" \
    "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)"
exit 0
