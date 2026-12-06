#!/system/bin/sh
# Replace the installed code from a newer bundle.
#
#   bin/upgrade.sh --source DIR [--prefix DIR] [--dry-run]
#
# Only code is replaced: core/ schema/ platform/ bin/ lib/ VERSION. state/,
# inbox/ and config/android.conf belong to the operator and are never touched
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
#             3 rollback not confirmed (backup and manifests kept),
#             76 the transaction lock cannot be proven (nothing written).
set -eu
umask 077
# The forced descriptor verdict of contract/lock.sh is a test hook; a
# production entry point never accepts one from its environment.
unset PM_LOCK_FD_INHERIT
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/lock.sh"
# The kernel flock needs a shell that hands its descriptor to the flock child;
# Android's mksh does not, so the upgrade re-executes itself under the
# configured BusyBox shell before anything is parsed or written. An inherited
# lock descriptor (--locked handover) survives that exec.
# 76, not the generic 1: "the lock cannot be proven, nothing was changed".
if ! pm_lock_shell_init "$@"; then
    printf 'proxy-package: %s\n' \
        'flock cannot be proven: the running shell hides descriptors and no usable BUSYBOX_BIN shell was found' >&2
    exit 76
fi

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
conf_load "$prefix/config/android.conf"
conf_export
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH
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

# Only these relative paths move. Everything else in the bundle is either an
# operator file or a payload that install.sh owns.
replaced_rel() { # REL
    case $1 in
        contract/*|core/*|schema/*|platform/*|bin/*|lib/*|VERSION) return 0 ;;
    esac
    return 1
}

plan=$(bb mktemp "$STATE/.upgrade-plan.XXXXXXXX") || die 'cannot stage upgrade plan'
trap 'bb rm -f -- "$plan"' 0
# The lock re-exec re-stages the plan in the child; this copy only served the
# pre-lock dry-run and the parent's own validation.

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
        "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" \
        "$(bb sed -n '1p' "$source/VERSION" 2>/dev/null || printf unknown)"
    exit 0
fi

# One kernel flock covers the whole upgrade. The pre-lock pass only reads; the
# locked child re-runs every check and takes the identity CAS below.
if [ "$locked" = no ]; then
    [ -f "$STATE/apply.lock" ] && [ ! -L "$STATE/apply.lock" ] ||
        die 'transaction lock is missing (install the package first)'
    pm_lock_capability "$STATE" || {
        printf 'proxy-package: %s\n' 'flock cannot be proven on the state filesystem' >&2
        exit 76
    }
    upgrade_rc=0
    if [ -z "$prefix_arg" ]; then
        pm_lock_run "$STATE/apply.lock" "$ANDROID_SH" "$PKG_ROOT/bin/upgrade.sh" \
            --locked --source "$source" && upgrade_rc=0 || upgrade_rc=$?
    else
        pm_lock_run "$STATE/apply.lock" "$ANDROID_SH" "$PKG_ROOT/bin/upgrade.sh" \
            --locked --source "$source" --prefix "$prefix" && upgrade_rc=0 || upgrade_rc=$?
    fi
    case $upgrade_rc in
        0) exit 0 ;;
        75) die 'another install, upgrade, uninstall or apply is running' ;;
        76) printf 'proxy-package: %s\n' 'transaction lock unavailable (the transaction did not run)' >&2; exit 76 ;;
        *) exit "$upgrade_rc" ;;
    esac
fi
# --locked is only an internal handover: the inherited lock descriptor must be
# open, so a user cannot skip the flock by passing the flag.
pm_fd_is_open "$PM_LOCK_FD" || die 'internal lock handover missing; refusing to run unlocked'
_lk_path=$(stat -c '%d:%i' -- "$STATE/apply.lock" 2>/dev/null) || _lk_path=
_lk_fd=$(stat -L -c '%d:%i' -- "/proc/self/fd/$PM_LOCK_FD" 2>/dev/null) || _lk_fd=
[ -n "$_lk_path" ] && [ "$_lk_path" = "$_lk_fd" ] ||
    die 'inherited descriptor is not the transaction lock; refusing to run unlocked'
trap 'bb rm -f -- "$plan"' 0
# The inherited lock descriptor is state/apply.lock itself; holding it is the
# proof that no apply/guard/installer is running.

install_id=$(bb sed -n '1p' "$STATE/install-id" 2>/dev/null | bb tr -d '\r') || install_id=
case $install_id in ''|*[!0-9a-f]*) die 'state/install-id is missing or corrupt; refusing to upgrade' ;; esac
[ "${#install_id}" -eq 32 ] || die 'state/install-id is corrupt; refusing to upgrade'

# Identity CAS before anything is backed up or replaced: every planned path
# that exists must either be recorded as this installation's package object and
# still match, or (unrecorded) already be byte-identical to the new source.
while read -r _ic_sum _ic_mode _ic_rel; do
    _ic_dst=$PREFIX/$_ic_rel
    if [ ! -e "$_ic_dst" ] && [ ! -L "$_ic_dst" ]; then
        continue
    fi
    [ -e "$_ic_dst" ] || die "refusing to replace a dangling link: $_ic_dst"
    regular "$_ic_dst" || die "refusing to replace non-regular path: $_ic_dst"
    if manifest_entry "$INSTALLED_MANIFEST" "$_ic_dst" >/dev/null 2>&1; then
        manifest_is_ours "$INSTALLED_MANIFEST" "$_ic_dst" "$install_id" ||
            die "installed object no longer matches its record: $_ic_dst (refusing to overwrite)"
    else
        [ "$(sha256_of "$_ic_dst")" = "$_ic_sum" ] && [ "$(file_mode "$_ic_dst")" = "$_ic_mode" ] ||
            die "unrecorded path differs from the new bundle: $_ic_dst (refusing to overwrite)"
    fi
done < "$plan"

token=$(bb od -An -N16 -tx1 /dev/urandom | bb tr -d ' \n') || die 'cannot generate an upgrade token'
case $token in ''|*[!0-9a-f]*) die 'cannot generate an upgrade token' ;; esac
[ "${#token}" -eq 32 ] || die 'cannot generate an upgrade token'
backup=$STATE/upgrade-backup/$token
bb mkdir -m 0700 -p -- "$backup/tree" || die 'cannot create the backup directory'
before=$backup/manifest.before
after=$backup/manifest.after
journal=$STATE/upgrade.json
: > "$before" || die 'cannot write manifest.before'

write_journal() { # PHASE
    wj_tmp=$(bb mktemp "$STATE/.upgrade-json.XXXXXXXX") || return 1
    "$JQ_BIN" -nc --arg t "$token" --arg p "$1" --arg b "$backup" \
        '{token:$t,phase:$p,backup:$b}' > "$wj_tmp" 2>/dev/null &&
        bb chmod 0600 "$wj_tmp" && bb mv -fT -- "$wj_tmp" "$journal"
}

# Backup keeps content; modes ride in manifest.before. A file that is about to
# be created has no before entry and is removed again by a rollback.
while read -r sum mode rel; do
    if regular "$PREFIX/$rel"; then
        case $rel in
            */*) bb mkdir -p -- "$backup/tree/${rel%/*}" 2>/dev/null || die "cannot stage backup for $rel" ;;
        esac
        bb cp -p -- "$PREFIX/$rel" "$backup/tree/$rel" || die "cannot back up $rel"
        manifest_write_entry "$before" "$PREFIX/$rel" || die "cannot record $rel"
    fi
done < "$plan"
bb sort -o "$before" "$before" || die 'cannot sort manifest.before'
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
            rb_tmp=$(bb mktemp "$rb_dir/.upgrade.XXXXXXXX") || { rb_ok=0; continue; }
            if ! bb cp -- "$backup/tree/$rb_rel" "$rb_tmp" || ! chmod "$rmode" "$rb_tmp" ||
                ! bb chown 0:0 "$rb_tmp" || ! bb mv -fT -- "$rb_tmp" "$rt"; then
                bb rm -f -- "$rb_tmp"
                rb_ok=0
                continue
            fi
            [ "$(sha256_of "$rt")" = "$rsum" ] || rb_ok=0
        fi
    done < "$before"
    # Files that did not exist before this upgrade are removed again.
    while read -r psum pmode rel; do
        if ! bb grep -qF -- " $PREFIX/$rel" "$before" 2>/dev/null; then
            bb rm -f -- "$PREFIX/$rel" 2>/dev/null || rb_ok=0
        fi
    done < "$after_candidates" 2>/dev/null || :
    [ "$rb_ok" = 1 ] || return 1
    # A restore copies the bytes, so (st_dev, st_ino) changed. The installed
    # manifest must record the true identity of what is on disk now, or every
    # later identity check would refuse the restored file.
    _rb_tmp=$(bb mktemp "$STATE/.installed.rollback.XXXXXXXX") || return 1
    _rb_keep=0
    while read -r _rb_sum _rb_mode _rb_path _rb_iid _rb_owner _rb_ident || [ -n "$_rb_path" ]; do
        [ -n "$_rb_path" ] || continue
        if bb grep -qF -- " $_rb_path" "$before" 2>/dev/null && regular "$_rb_path"; then
            _rb_sum=$(sha256_of "$_rb_path") || { _rb_keep=1; continue; }
            _rb_mode=$(file_mode "$_rb_path") || { _rb_keep=1; continue; }
            _rb_ident=$(file_ident "$_rb_path") || { _rb_keep=1; continue; }
        fi
        printf '%s %s %s %s %s %s\n' "$_rb_sum" "$_rb_mode" "$_rb_path" \
            "${_rb_iid:-unknown}" "${_rb_owner:-package}" "${_rb_ident:-}" >> "$_rb_tmp" ||
            { _rb_keep=1; break; }
    done < "$INSTALLED_MANIFEST"
    if [ "$_rb_keep" = 0 ] && bb chmod 0600 "$_rb_tmp" && bb chown 0:0 "$_rb_tmp" &&
        bb mv -fT -- "$_rb_tmp" "$INSTALLED_MANIFEST"; then
        return 0
    fi
    bb rm -f -- "$_rb_tmp"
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
bb cp -- "$plan" "$after_candidates" || die 'cannot stage plan copy'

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

# Test hook (same convention as PM_FAIL_AT in core/apply-v11.sh): force the
# rollback path after replacement so tests can prove rollback restores only
# this transaction's objects and records their true identity.
if [ "${PM_UPGRADE_FAIL_AT:-}" = after-replace ]; then
    fail_upgrade 'injected failure after replacement (test hook)'
fi

# Prove the replaced set before recording success.
while read -r sum mode rel; do
    if ! regular "$PREFIX/$rel" || [ "$(sha256_of "$PREFIX/$rel")" != "$sum" ] ||
        [ "$(file_mode "$PREFIX/$rel")" != "$mode" ]; then
        fail_upgrade "post-replacement verification failed for $rel"
    fi
done < "$plan"

# Records the installed set: previous entries outside the replaced set stay,
# replaced entries are rewritten from the source manifest.
installed_tmp=$(bb mktemp "$STATE/.installed.XXXXXXXX") || fail_upgrade 'cannot stage installed manifest'
_up_iid=$(bb sed -n '1p' "$STATE/install-id" 2>/dev/null | bb tr -d '\r') || _up_iid=
case $_up_iid in ''|*[!0-9a-f]*) _up_iid=unknown ;; esac
while read -r osum omode opath oiid oowner oident || [ -n "$opath" ]; do
    [ -n "$opath" ] || continue
    orel=${opath#"$PREFIX"/}
    if [ "$orel" != "$opath" ] && replaced_rel "$orel"; then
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
bb sort -o "$installed_tmp" "$installed_tmp" || fail_upgrade 'cannot sort installed manifest'
bb chmod 0600 "$installed_tmp" && bb chown 0:0 "$installed_tmp" &&
    bb mv -fT -- "$installed_tmp" "$INSTALLED_MANIFEST" || fail_upgrade 'cannot publish installed manifest'

while read -r sum mode rel; do
    manifest_write_entry "$after" "$PREFIX/$rel" || fail_upgrade 'cannot write manifest.after'
done < "$plan"
bb sort -o "$after" "$after" || fail_upgrade 'cannot sort manifest.after'
write_journal complete || note 'journal update failed; upgrade itself is complete'

# The service.d hook is a rendered artifact, not code. A changed render is
# reported here; install.sh owns publishing it.
_hook_tmp=$(bb mktemp "$STATE/.hookrender.XXXXXXXX") || :
if [ -n "$_hook_tmp" ] && conf_render "$source/platform/android/service-hook.sh.in" "$_hook_tmp" 2>/dev/null; then
    if regular "$BOOT_HOOK" && ! bb cmp -s -- "$_hook_tmp" "$BOOT_HOOK"; then
        note "service.d hook template renders differently; run bin/install.sh to re-render"
    fi
fi
[ -z "$_hook_tmp" ] || bb rm -f -- "$_hook_tmp"

printf 'upgrade: replaced %s files, version %s -> %s\n' \
    "$planned" "$(bb sed -n '1p' "$backup/tree/VERSION" 2>/dev/null || printf unknown)" \
    "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)"
exit 0
