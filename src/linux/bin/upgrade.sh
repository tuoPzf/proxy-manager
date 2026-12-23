#!/bin/sh
# Replace the installed package files from a newer bundle.
#
#   bin/upgrade.sh --source DIR [--prefix DIR] [--dry-run]
#
# Run this entry point from the NEW bundle: it replaces the package payload
# this bundle ships - VERSION, MANIFEST.sha256, bin/ lib/ core/ contract/
# schema/ platform/ docs/ tests/ licenses/ and the two config templates - and
# removes package files from the old installation that this bundle no longer
# ships (for example 1.1.1's core/check-pools.sh, platform/linux/health.sh and
# platform/linux/reload.sh). state/, inbox/, config/package.conf and the
# published binaries under $PREFIX/{bin,share} belong to the operator or to
# the installer and are never touched here. The runtime is not restarted on
# purpose: a running guard keeps the code it already loaded, and the next
# apply/reload picks up the new code.
#
# The installed tree is copied to STATE_DIR/upgrade-backup/<token>/ with
# manifest.before, manifest.after and the pre-upgrade installed record
# (installed.before). STATE_DIR/upgrade.json records the transaction as
# in-progress before the first file is replaced, and a failure replays
# manifest.before file by file - including an obsolete file that was deleted -
# and restores the installed record. Only a tree that hashes back to
# manifest.before counts as a rollback.
#
# Every overwrite AND every obsolete-file deletion is an identity CAS: a path
# that already exists must be recorded as this installation's unchanged
# package object (install id, owner, sha256, mode and dev:ino), and that proof
# is repeated immediately before the bytes are swapped in or the file is
# removed. A byte-identical file that the record does not prove is refused as
# well - an unreviewed copy is never adopted or deleted. A changed obsolete
# file is kept and reported, never removed. The installed record itself is
# validated as a whole first; a malformed (five-field) record refuses the
# upgrade instead of being rewritten. The pending-transaction check runs
# inside the transaction lock.
#
# Exit codes: 0 upgraded, 1 refused (nothing written), 2 rolled back,
#             3 rollback not confirmed (backup and manifests kept).
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/lock.sh"

usage() {
    printf '%s\n' 'usage: upgrade.sh --source DIR [--prefix DIR] [--dry-run]' >&2
    exit 2
}
note() { printf 'upgrade: %s\n' "$*" >&2; }

prefix_arg=
source_arg=
dry=no
locked=no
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
        --locked) [ "$locked" = no ] || usage; locked=yes; shift ;;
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

# Package payload paths this upgrade replaces or cleans. config/package.conf is
# operator data and deliberately not included; only the shipped example and
# schema are package payload. Bundled binaries published by install.sh under
# $PREFIX/bin (xray/jq/curl) and $PREFIX/share/xray are not in a bundle
# manifest, so they are neither planned nor dropped from the installed record.
replaced_rel() { # REL
    case $1 in
        VERSION|MANIFEST.sha256|bin/*|lib/*|core/*|contract/*|schema/*|platform/*|docs/*|tests/*|licenses/*)
            return 0 ;;
        config/package.conf.example|config/package.conf.schema.json) return 0 ;;
    esac
    return 1
}

# The plan is staged inside the transaction lock (and in TMPDIR for --dry-run,
# which must not write state at all).
build_plan() { # OUT
    : > "$1" || die 'cannot write upgrade plan'
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in ''|'#'*) continue ;; esac
        rel=${line##* }
        [ "$rel" != MANIFEST.sha256 ] || continue
        replaced_rel "$rel" || continue
        printf '%s\n' "$line" >> "$1" || die 'cannot write upgrade plan'
    done < "$source/MANIFEST.sha256"
    # The installed PREFIX/MANIFEST.sha256 is package metadata too. The bundle
    # manifest never lists itself, so it is planned explicitly.
    _bp_man=$(sha256_of "$source/MANIFEST.sha256") || die 'cannot hash the source manifest'
    printf '%s 644 MANIFEST.sha256\n' "$_bp_man" >> "$1" ||
        die 'cannot write upgrade plan'
    [ -s "$1" ] || die 'source bundle contains no upgradeable files'
}

if [ "$dry" = yes ]; then
    plan=$(mktemp "${TMPDIR:-/tmp}/.upgrade-plan.XXXXXXXX") || die 'cannot stage upgrade plan'
    trap 'rm -f -- "$plan"' 0
    trap 'exit 130' HUP INT TERM
    build_plan "$plan"
    planned=$(wc -l < "$plan")
    changed=0
    while read -r sum mode rel; do
        if regular "$PREFIX/$rel" && [ "$(sha256_of "$PREFIX/$rel")" = "$sum" ] &&
            [ "$(file_mode "$PREFIX/$rel")" = "$mode" ]; then
            continue
        fi
        printf 'would replace %s\n' "$rel"
        changed=$((changed + 1))
    done < "$plan"
    removed=0
    _dr_iid=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || _dr_iid=
    case $_dr_iid in ''|*[!0-9a-f]*) _dr_iid= ;; esac
    if [ "${#_dr_iid}" -eq 32 ] && manifest_validate "$INSTALLED_MANIFEST" &&
        regular "$PREFIX/MANIFEST.sha256" &&
        manifest_is_ours "$INSTALLED_MANIFEST" "$PREFIX/MANIFEST.sha256" "$_dr_iid"; then
        while IFS=' ' read -r _dr_sum _dr_mode _dr_path _dr_row_iid _dr_owner _dr_ident \
            || [ -n "${_dr_sum:-}" ]; do
            [ -n "${_dr_sum:-}" ] || continue
            _dr_rel=${_dr_path#"$PREFIX"/}
            [ "$_dr_rel" != "$_dr_path" ] || continue
            replaced_rel "$_dr_rel" || continue
            awk -v r="$_dr_rel" '$3==r{f=1} END{exit !f}' "$plan" && continue
            awk -v r="$_dr_rel" 'NF>=3 && $3==r{f=1} END{exit !f}' "$PREFIX/MANIFEST.sha256" || continue
            [ "$_dr_owner" = package ] && [ "$_dr_row_iid" = "$_dr_iid" ] || continue
            if regular "$_dr_path" &&
                manifest_is_ours "$INSTALLED_MANIFEST" "$_dr_path" "$_dr_iid"; then
                printf 'would remove %s\n' "$_dr_rel"
                removed=$((removed + 1))
            fi
        done < "$INSTALLED_MANIFEST"
    fi
    printf 'upgrade: %s planned, %s differ, %s obsolete, version %s -> %s\n' \
        "$planned" "$changed" "$removed" \
        "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" \
        "$(sed -n '1p' "$source/VERSION" 2>/dev/null || printf unknown)"
    exit 0
fi

# One kernel flock covers the whole upgrade. The pre-lock pass only reads; the
# locked child re-runs every check, refuses a pending transaction and a
# malformed record, then takes the identity CAS below.
if [ "$locked" = no ]; then
    [ -f "$STATE_DIR/apply.lock" ] && [ ! -L "$STATE_DIR/apply.lock" ] ||
        die 'transaction lock is missing (install the package first)'
    pm_lock_capability "$STATE_DIR" || die 'flock cannot be proven on the state filesystem'
    upgrade_rc=0
    if [ -z "$prefix_arg" ]; then
        pm_lock_run "$STATE_DIR/apply.lock" sh "$PKG_ROOT/bin/upgrade.sh" \
            --locked --source "$source" && upgrade_rc=0 || upgrade_rc=$?
    else
        pm_lock_run "$STATE_DIR/apply.lock" sh "$PKG_ROOT/bin/upgrade.sh" \
            --locked --source "$source" --prefix "$prefix" && upgrade_rc=0 || upgrade_rc=$?
    fi
    case $upgrade_rc in
        0) exit 0 ;;
        75) die 'another install, upgrade, uninstall or apply is running' ;;
        76) die 'transaction lock unavailable' ;;
        *) exit "$upgrade_rc" ;;
    esac
fi
# --locked is only an internal handoff: the inherited lock descriptor must be
# open, so a user cannot skip the flock by passing the flag.
pm_fd_is_open "$PM_LOCK_FD" || die 'internal lock handoff missing; refusing to run unlocked'
_lk_path=$(stat -c '%d:%i' -- "$STATE_DIR/apply.lock" 2>/dev/null) || _lk_path=
_lk_fd=$(stat -L -c '%d:%i' -- "/proc/self/fd/$PM_LOCK_FD" 2>/dev/null) || _lk_fd=
[ -n "$_lk_path" ] && [ "$_lk_path" = "$_lk_fd" ] ||
    die 'inherited descriptor is not the transaction lock; refusing to run unlocked'

# Under the lock: a pending transaction and an unreadable record both stop the
# upgrade before anything is staged or overwritten.
absent "$PENDING_STATE" || die 'a transaction is pending; settle it before upgrading'
manifest_validate "$INSTALLED_MANIFEST" ||
    die 'state/installed.manifest is malformed (five fields, unknown owner or bad identity); refusing to upgrade'

plan=$(mktemp "$STATE_DIR/.upgrade-plan.XXXXXXXX") || die 'cannot stage upgrade plan'
trap 'rm -f -- "$plan"' 0
trap 'exit 130' HUP INT TERM
build_plan "$plan"
planned=$(wc -l < "$plan")

install_id=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || install_id=
case $install_id in ''|*[!0-9a-f]*) die 'state/install-id is missing or corrupt; refusing to upgrade' ;; esac
[ "${#install_id}" -eq 32 ] || die 'state/install-id is corrupt; refusing to upgrade'

# Identity CAS before anything is backed up or replaced: every planned path
# that exists must be recorded as this installation's package object and still
# match it. An unrecorded path is never overwritten, even when identical.
while read -r _ic_sum _ic_mode _ic_rel; do
    _ic_dst=$PREFIX/$_ic_rel
    if [ ! -e "$_ic_dst" ] && [ ! -L "$_ic_dst" ]; then
        continue
    fi
    [ -e "$_ic_dst" ] || die "refusing to replace a dangling link: $_ic_dst"
    regular "$_ic_dst" || die "refusing to replace non-regular path: $_ic_dst"
    manifest_entry "$INSTALLED_MANIFEST" "$_ic_dst" >/dev/null 2>&1 ||
        die "refusing to overwrite an unrecorded path: $_ic_dst"
    manifest_is_ours "$INSTALLED_MANIFEST" "$_ic_dst" "$install_id" ||
        die "installed object no longer matches its record: $_ic_dst (refusing to overwrite)"
done < "$plan"

token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || die 'cannot generate an upgrade token'
case $token in ''|*[!0-9a-f]*) die 'cannot generate an upgrade token' ;; esac
[ "${#token}" -eq 32 ] || die 'cannot generate an upgrade token'
backup=$STATE_DIR/upgrade-backup/$token
mkdir -m 0700 -p -- "$backup/tree" || die 'cannot create the backup directory'
before=$backup/manifest.before
after=$backup/manifest.after
installed_before=$backup/installed.before
journal=$STATE_DIR/upgrade.json
: > "$before" || die 'cannot write manifest.before'
plan_rels=$backup/manifest.plan.rels
awk '{print $3}' "$plan" > "$plan_rels" || die 'cannot stage plan path list'
obsolete=$backup/obsolete.plan
drop_rels=$backup/drop.rels
old_bundle_rels=$backup/old-bundle.rels
: > "$obsolete" || die 'cannot stage obsolete list'
: > "$drop_rels" || die 'cannot stage obsolete list'
: > "$old_bundle_rels" || die 'cannot stage old bundle list'
# Obsolete candidates must have been payload of the OLD bundle: the installed
# PREFIX/MANIFEST.sha256 is that bundle's file list. Published binaries under
# $PREFIX/bin (xray/jq/curl) and rendered artifacts are recorded in
# installed.manifest but are not in it, so they can never be mistaken for an
# obsolete payload just because they share a directory prefix.
if regular "$PREFIX/MANIFEST.sha256" &&
    manifest_is_ours "$INSTALLED_MANIFEST" "$PREFIX/MANIFEST.sha256" "$install_id"; then
    awk 'NF>=3 {print $3}' "$PREFIX/MANIFEST.sha256" > "$old_bundle_rels" ||
        die 'cannot stage old bundle list'
else
    note 'old PREFIX/MANIFEST.sha256 is missing or not provably ours; no obsolete payload will be removed'
fi
cp -- "$INSTALLED_MANIFEST" "$installed_before" || die 'cannot back up the installed manifest'
chmod 0600 "$installed_before" && chown 0:0 "$installed_before" ||
    die 'cannot secure the installed manifest backup'

write_journal() { # PHASE
    wj_tmp=$(mktemp "$STATE_DIR/.upgrade-json.XXXXXXXX") || return 1
    "$JQ_BIN" -nc --arg t "$token" --arg p "$1" --arg b "$backup" \
        '{token:$t,phase:$p,backup:$b}' > "$wj_tmp" 2>/dev/null &&
        chmod 0600 "$wj_tmp" && mv -fT -- "$wj_tmp" "$journal"
}

# Package files the old installation records and the new bundle no longer
# ships are removed only when the record proves this install owns the exact
# bytes on disk (same install id, owner=package, sha256, mode and dev:ino).
# Anything else is kept, reported, and keeps its installed-manifest row.
while IFS=' ' read -r _ob_sum _ob_mode _ob_path _ob_iid _ob_owner _ob_ident \
    || [ -n "${_ob_sum:-}" ]; do
    [ -n "${_ob_sum:-}" ] || continue
    _ob_rel=${_ob_path#"$PREFIX"/}
    [ "$_ob_rel" != "$_ob_path" ] || continue
    replaced_rel "$_ob_rel" || continue
    grep -Fqx -- "$_ob_rel" "$plan_rels" && continue
    grep -Fqx -- "$_ob_rel" "$old_bundle_rels" || continue
    if [ "$_ob_owner" = package ] && [ "$_ob_iid" = "$install_id" ]; then
        if [ ! -e "$_ob_path" ] && [ ! -L "$_ob_path" ]; then
            printf '%s\n' "$_ob_rel" >> "$drop_rels" || die 'cannot stage obsolete list'
        elif regular "$_ob_path" &&
            manifest_is_ours "$INSTALLED_MANIFEST" "$_ob_path" "$install_id"; then
            printf '%s\n' "$_ob_path" >> "$obsolete" || die 'cannot stage obsolete list'
            printf '%s\n' "$_ob_rel" >> "$drop_rels" || die 'cannot stage obsolete list'
        else
            note "kept changed obsolete file: $_ob_rel"
        fi
    else
        note "kept obsolete file with unknown identity: $_ob_rel"
    fi
done < "$INSTALLED_MANIFEST"

# Backup keeps content; modes ride in manifest.before. A file that is about to
# be created has no before entry and is removed again by a rollback. Obsolete
# files are backed up too so a rollback can restore them byte for byte.
while read -r sum mode rel; do
    if regular "$PREFIX/$rel"; then
        case $rel in
            */*) mkdir -p -- "$backup/tree/${rel%/*}" 2>/dev/null || die "cannot stage backup for $rel" ;;
        esac
        cp -p -- "$PREFIX/$rel" "$backup/tree/$rel" || die "cannot back up $rel"
        manifest_write_entry "$before" "$PREFIX/$rel" || die "cannot record $rel"
    fi
done < "$plan"
while IFS= read -r _ob_path || [ -n "$_ob_path" ]; do
    [ -n "$_ob_path" ] || continue
    _ob_rel=${_ob_path#"$PREFIX"/}
    case $_ob_rel in
        */*) mkdir -p -- "$backup/tree/${_ob_rel%/*}" 2>/dev/null || die "cannot stage backup for $_ob_rel" ;;
    esac
    cp -p -- "$_ob_path" "$backup/tree/$_ob_rel" || die "cannot back up $_ob_rel"
    manifest_write_entry "$before" "$_ob_path" || die "cannot record $_ob_rel"
done < "$obsolete"
sort -o "$before" "$before" || die 'cannot sort manifest.before'
write_journal in-progress || die 'cannot publish the upgrade journal'

rollback() {
    rb_ok=1
    while read -r rsum rmode rel; do
        # manifest.before records absolute paths; the backup tree keeps the
        # path relative to PREFIX.
        rt=$rel
        rb_rel=${rel#"$PREFIX"/}
        if [ -f "$backup/tree/$rb_rel" ]; then
            rb_dir=${rt%/*}
            rb_tmp=$(mktemp "$rb_dir/.upgrade.XXXXXXXX") || { rb_ok=0; continue; }
            if ! cp -- "$backup/tree/$rb_rel" "$rb_tmp" || ! chmod "$rmode" "$rb_tmp" ||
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
    [ "$rb_ok" = 1 ] || return 1
    # The pre-upgrade record is the source of truth: a row for a file this run
    # replaced or restored gets the true identity of what is on disk now; rows
    # for untouched objects (the bundled binaries, adopted/operator objects and
    # a changed obsolete file that was kept) are copied verbatim.
    [ -f "$installed_before" ] || return 1
    _rb_tmp=$(mktemp "$STATE_DIR/.installed.rollback.XXXXXXXX") || return 1
    _rb_keep=0
    while read -r _rb_sum _rb_mode _rb_path _rb_iid _rb_owner _rb_ident || [ -n "${_rb_path:-}" ]; do
        [ -n "${_rb_path:-}" ] || continue
        if grep -qF -- " $_rb_path" "$before" 2>/dev/null && regular "$_rb_path"; then
            _rb_sum=$(sha256_of "$_rb_path") || { _rb_keep=1; continue; }
            _rb_mode=$(file_mode "$_rb_path") || { _rb_keep=1; continue; }
            _rb_ident=$(file_ident "$_rb_path") || { _rb_keep=1; continue; }
        fi
        printf '%s %s %s %s %s %s\n' "$_rb_sum" "$_rb_mode" "$_rb_path" \
            "${_rb_iid:-unknown}" "${_rb_owner:-package}" "${_rb_ident:-}" >> "$_rb_tmp" ||
            { _rb_keep=1; break; }
    done < "$installed_before"
    if [ "$_rb_keep" = 0 ] && chmod 0600 "$_rb_tmp" && chown 0:0 "$_rb_tmp" &&
        mv -fT -- "$_rb_tmp" "$INSTALLED_MANIFEST"; then
        return 0
    fi
    rm -f -- "$_rb_tmp"
    return 1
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
    # Re-prove the target immediately before the swap: the pre-CAS read and this
    # write must not be separated by an operator or another writer.
    if [ -e "$dst" ] || [ -L "$dst" ]; then
        regular "$dst" || fail_upgrade "refusing to replace non-regular path: $dst"
        manifest_entry "$INSTALLED_MANIFEST" "$dst" >/dev/null 2>&1 ||
            fail_upgrade "refusing to overwrite an unrecorded path: $dst"
        manifest_is_ours "$INSTALLED_MANIFEST" "$dst" "$install_id" ||
            fail_upgrade "identity changed since the upgrade check: $dst"
    fi
    tmp=$(mktemp "$dst_dir/.upgrade.XXXXXXXX") || fail_upgrade "cannot stage $rel"
    if ! cp -- "$src" "$tmp" || ! chmod "$mode" "$tmp" || ! chown 0:0 "$tmp" ||
        ! mv -fT -- "$tmp" "$dst"; then
        rm -f -- "$tmp"
        fail_upgrade "cannot replace $rel"
    fi
done < "$plan"

# Remove only the obsolete package files whose identity CAS still holds at
# the moment of removal. A failure rolls back the replacements and restores
# every deleted file from the backup tree.
while IFS= read -r _ob_path || [ -n "$_ob_path" ]; do
    [ -n "$_ob_path" ] || continue
    manifest_is_ours "$INSTALLED_MANIFEST" "$_ob_path" "$install_id" ||
        fail_upgrade "identity changed since the upgrade check: $_ob_path"
    rm -f -- "$_ob_path" || fail_upgrade "cannot remove obsolete payload: $_ob_path"
    note "removed obsolete payload ${_ob_path#"$PREFIX"/}"
done < "$obsolete"

# Prove the replaced set before recording success.
while read -r sum mode rel; do
    if ! regular "$PREFIX/$rel" || [ "$(sha256_of "$PREFIX/$rel")" != "$sum" ] ||
        [ "$(file_mode "$PREFIX/$rel")" != "$mode" ]; then
        fail_upgrade "post-replacement verification failed for $rel"
    fi
done < "$plan"

# Records the installed set: previous entries outside the replaced/deleted
# sets stay verbatim (bundled binaries, adopted objects, and a changed
# obsolete file that was kept), replaced entries are rewritten from the
# source manifest and rows for the deleted obsolete files are dropped.
installed_tmp=$(mktemp "$STATE_DIR/.installed.XXXXXXXX") || fail_upgrade 'cannot stage installed manifest'
_up_iid=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || _up_iid=
case $_up_iid in ''|*[!0-9a-f]*) _up_iid=unknown ;; esac
while read -r osum omode opath oiid oowner oident || [ -n "${opath:-}" ]; do
    [ -n "${opath:-}" ] || continue
    orel=${opath#"$PREFIX"/}
    if [ "$orel" != "$opath" ] &&
        { grep -Fqx -- "$orel" "$plan_rels" || grep -Fqx -- "$orel" "$drop_rels"; }; then
        continue
    fi
    printf '%s %s %s %s %s %s\n' "$osum" "$omode" "$opath" "${oiid:-$_up_iid}" "${oowner:-package}" "${oident:-}" >> "$installed_tmp" ||
        fail_upgrade 'cannot rewrite installed manifest'
done < "$INSTALLED_MANIFEST"
while read -r sum mode rel; do
    isum=$(sha256_of "$PREFIX/$rel") || fail_upgrade "cannot hash $rel"
    imode=$(file_mode "$PREFIX/$rel") || fail_upgrade "cannot stat $rel"
    iident=$(file_ident "$PREFIX/$rel") || fail_upgrade "cannot identify $rel"
    printf '%s %s %s %s %s %s\n' "$isum" "$imode" "$PREFIX/$rel" "$_up_iid" package "$iident" >> "$installed_tmp" ||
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
render_check "$source/platform/$PLATFORM/units/xray.service.in" "$SYSTEMD_UNIT_DIR/$XRAY_UNIT"
render_check "$source/platform/$PLATFORM/units/xray-adopt-dropin.conf.in" "$XRAY_ADOPT_DROPIN"
render_check "$source/platform/$PLATFORM/logrotate.conf.in" "$LOGROTATE_FILE"

printf 'upgrade: replaced %s files, version %s -> %s\n' \
    "$planned" "$(sed -n '1p' "$backup/tree/VERSION" 2>/dev/null || printf unknown)" \
    "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)"
exit 0
