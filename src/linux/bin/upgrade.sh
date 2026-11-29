#!/bin/sh
# Replace the installed code from a newer bundle.
#
#   bin/upgrade.sh --source DIR [--prefix DIR] [--dry-run]
#
# Only code is replaced: core/ schema/ platform/ bin/ lib/ VERSION. state/,
# inbox/ and config/package.conf belong to the operator and are never touched
# here. The runtime is not restarted on purpose: a running guard keeps the code
# it already loaded, and the next apply/reload picks up the new code.
#
# The installed tree is copied to STATE_DIR/upgrade-backup/<token>/ with
# manifest.before and manifest.after, STATE_DIR/upgrade.json records the
# transaction as in-progress before the first file is replaced, and a failure
# replays manifest.before file by file. Only a tree that hashes back to
# manifest.before counts as a rollback.
#
# Exit codes: 0 upgraded, 1 refused (nothing written), 2 rolled back,
#             3 rollback not confirmed (backup and manifests kept).
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"

usage() {
    printf '%s\n' 'usage: upgrade.sh --source DIR [--prefix DIR] [--dry-run]' >&2
    exit 2
}
note() { printf 'upgrade: %s\n' "$*" >&2; }

prefix_arg=
source_arg=
dry=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --source)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$source_arg" ] || usage
            source_arg=$2
            shift 2
            ;;
        --prefix)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$prefix_arg" ] || usage
            prefix_arg=$2
            shift 2
            ;;
        --dry-run)
            [ "$dry" = no ] || usage
            dry=yes
            shift
            ;;
        *) usage ;;
    esac
done
require_root
prefix=$(abs_dir "${prefix_arg:-$PKG_ROOT}") || die "installed prefix not available: ${prefix_arg:-$PKG_ROOT}"
conf_load "$prefix/config/package.conf"
conf_export
[ "$PREFIX" = "$prefix" ] || die "PREFIX in the installed configuration is $PREFIX, not $prefix"

source=$(abs_dir "${source_arg:-$PKG_ROOT}") || die "source directory not available: ${source_arg:-$PKG_ROOT}"
case $source in
    "$PREFIX"|"$PREFIX"/*) die 'source must be a new bundle, not the installed tree' ;;
esac
manifest_verify "$source" "$source/MANIFEST.sha256"
manifest_extra_check "$source" "$source/MANIFEST.sha256"

private_dir "$STATE_DIR" || die "invalid private state directory: $STATE_DIR"
regular "$INSTALLED_MANIFEST" || die 'the package is not installed here (no state/installed.manifest)'
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before upgrading'
absent "$INBOX_DIR/.ready" || die 'the inbox holds a ready publication; let it be applied first'
absent "$INBOX_DIR/.attempted" || die 'an inbox attempt is in progress; wait for it to finish'

# Only these relative paths move. Everything else in the bundle is either an
# operator file or a payload that install.sh owns.
replaced_rel() { # REL
    case $1 in
        core/*|schema/*|platform/*|bin/*|lib/*|VERSION) return 0 ;;
    esac
    return 1
}

plan=$(mktemp "$STATE_DIR/.upgrade-plan.XXXXXXXX") || die 'cannot stage upgrade plan'
trap 'rm -f -- "$plan"' 0
while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    rel=${line##* }
    replaced_rel "$rel" || continue
    printf '%s\n' "$line" >> "$plan" || die 'cannot write upgrade plan'
done < "$source/MANIFEST.sha256"
[ -s "$plan" ] || die 'source bundle contains no upgradeable files'
planned=$(wc -l < "$plan")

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
        "$planned" "$changed" \
        "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" \
        "$(sed -n '1p' "$source/VERSION" 2>/dev/null || printf unknown)"
    exit 0
fi

lock_acquire "$STATE_DIR/install.lock.d" "$STATE_DIR" || die 'another install or upgrade is running'
trap 'rm -f -- "$plan"; lock_release "$STATE_DIR/install.lock.d"' 0
if [ "$(lock_status "$STATE_DIR/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
case $token in ''|*[!0-9a-f]*) die 'cannot generate an upgrade token' ;; esac
[ "${#token}" -eq 32 ] || die 'cannot generate an upgrade token'
backup=$STATE_DIR/upgrade-backup/$token
mkdir -m 0700 -p -- "$backup/tree" || die 'cannot create the backup directory'
before=$backup/manifest.before
after=$backup/manifest.after
journal=$STATE_DIR/upgrade.json
: > "$before" || die 'cannot write manifest.before'

write_journal() { # PHASE
    wj_tmp=$(mktemp "$STATE_DIR/.upgrade-json.XXXXXXXX") || return 1
    "$JQ_BIN" -nc --arg t "$token" --arg p "$1" --arg b "$backup" \
        '{token:$t,phase:$p,backup:$b}' > "$wj_tmp" 2>/dev/null &&
        chmod 0600 "$wj_tmp" && mv -fT -- "$wj_tmp" "$journal"
}

# Backup keeps content; modes ride in manifest.before. A file that is about to
# be created has no before entry and is removed again by a rollback.
while read -r sum mode rel; do
    if regular "$PREFIX/$rel"; then
        case $rel in
            */*) mkdir -p -- "$backup/tree/${rel%/*}" 2>/dev/null || die "cannot stage backup for $rel" ;;
        esac
        cp -p -- "$PREFIX/$rel" "$backup/tree/$rel" || die "cannot back up $rel"
        manifest_write_entry "$before" "$PREFIX/$rel" || die "cannot record $rel"
    fi
done < "$plan"
sort -o "$before" "$before" || die 'cannot sort manifest.before'
write_journal in-progress || die 'cannot publish the upgrade journal'

rollback() {
    rb_ok=1
    while read -r rsum rmode rel; do
        rt=$PREFIX/$rel
        if [ -f "$backup/tree/$rel" ]; then
            rb_dir=${rt%/*}
            rb_tmp=$(mktemp "$rb_dir/.upgrade.XXXXXXXX") || { rb_ok=0; continue; }
            if ! cp -- "$backup/tree/$rel" "$rb_tmp" || ! chmod "$rmode" "$rb_tmp" ||
                ! chown 0:0 "$rb_tmp" || ! mv -fT -- "$rb_tmp" "$rt"; then
                rm -f -- "$rb_tmp"
                rb_ok=0
                continue
            fi
            [ "$(sha256_of "$rt")" = "$rsum" ] || rb_ok=0
        fi
    done < "$before"
    # Files that did not exist before this upgrade are removed again.
    while read -r psum pmode rel; do
        if ! grep -qF -- " $PREFIX/$rel" "$before" 2>/dev/null; then
            rm -f -- "$PREFIX/$rel" 2>/dev/null || rb_ok=0
        fi
    done < "$after_candidates" 2>/dev/null || :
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

# manifest.before is restored from the tree copy only, so the "remove new
# files" pass uses the plan (every planned path) rather than manifest.after.
after_candidates=$backup/manifest.plan
cp -- "$plan" "$after_candidates" || die 'cannot stage plan copy'

while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    mode=${line#* }
    mode=${mode%% *}
    rel=${line##* }
    src=$source/$rel
    dst=$PREFIX/$rel
    dst_dir=${dst%/*}
    [ -d "$dst_dir" ] || mkdir -p -- "$dst_dir" || fail_upgrade "cannot create $dst_dir"
    tmp=$(mktemp "$dst_dir/.upgrade.XXXXXXXX") || fail_upgrade "cannot stage $rel"
    if ! cp -- "$src" "$tmp" || ! chmod "$mode" "$tmp" || ! chown 0:0 "$tmp" ||
        ! mv -fT -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        fail_upgrade "cannot replace $rel"
    fi
done < "$plan"

# Prove the replaced set before recording success.
while read -r sum mode rel; do
    if ! regular "$PREFIX/$rel" || [ "$(sha256_of "$PREFIX/$rel")" != "$sum" ] ||
        [ "$(file_mode "$PREFIX/$rel")" != "$mode" ]; then
        fail_upgrade "post-replacement verification failed for $rel"
    fi
done < "$plan"

# Records the installed set: previous entries outside the replaced set stay,
# replaced entries are rewritten from the source manifest.
installed_tmp=$(mktemp "$STATE_DIR/.installed.XXXXXXXX") || fail_upgrade 'cannot stage installed manifest'
while read -r osum omode opath || [ -n "$opath" ]; do
    [ -n "$opath" ] || continue
    orel=${opath#"$PREFIX"/}
    if [ "$orel" != "$opath" ] && replaced_rel "$orel"; then
        continue
    fi
    printf '%s %s %s\n' "$osum" "$omode" "$opath" >> "$installed_tmp" ||
        fail_upgrade 'cannot rewrite installed manifest'
done < "$INSTALLED_MANIFEST"
while read -r sum mode rel; do
    manifest_write_entry "$installed_tmp" "$PREFIX/$rel" ||
        fail_upgrade 'cannot record installed manifest'
done < "$plan"
sort -o "$installed_tmp" "$installed_tmp" || fail_upgrade 'cannot sort installed manifest'
chmod 0600 "$installed_tmp" && chown 0:0 "$installed_tmp" &&
    mv -fT -- "$installed_tmp" "$INSTALLED_MANIFEST" || fail_upgrade 'cannot publish installed manifest'

while read -r sum mode rel; do
    manifest_write_entry "$after" "$PREFIX/$rel" || fail_upgrade 'cannot write manifest.after'
done < "$plan"
sort -o "$after" "$after" || fail_upgrade 'cannot sort manifest.after'
write_journal complete || note 'journal update failed; upgrade itself is complete'

# Unit templates are derived artifacts, not code: a template that renders
# differently is reported, not replaced, because an edited unit may be the
# operator's own. install.sh --update-units is the explicit path.
render_check() { # SRC DST
    if render_differs "$1" "$2"; then
        note "unit template for $2 renders differently; run bin/install.sh --update-units"
    fi
}
render_check "$source/platform/$PLATFORM/units/guard.service.in" "$SYSTEMD_UNIT_DIR/$GUARD_UNIT"
render_check "$source/platform/$PLATFORM/units/apply.service.in" "$SYSTEMD_UNIT_DIR/$APPLY_UNIT"
render_check "$source/platform/$PLATFORM/units/apply.timer.in" "$SYSTEMD_UNIT_DIR/$TIMER_UNIT"
render_check "$source/platform/$PLATFORM/logrotate.conf.in" "$LOGROTATE_FILE"
render_check "$source/platform/$PLATFORM/units/xray-asset-dropin.conf.in" "$XRAY_ASSET_DROPIN"

printf 'upgrade: replaced %s files, version %s -> %s\n' \
    "$planned" "$(sed -n '1p' "$backup/tree/VERSION" 2>/dev/null || printf unknown)" \
    "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)"
exit 0
