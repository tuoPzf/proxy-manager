#!/bin/sh
# Device-side commit step of the v1.1 publish protocol (design v6 1.2).
#
# The controller has already uploaded the four formal files and bundle.json.tmp
# into a private stage directory. This script verifies their hashes, commits the
# bundle with the mandated ordering, and removes the stage:
#
#   1. validate every identity value (no '/', no '..', no control characters,
#      attempt = lowercase UUIDv4)
#   2. refuse an attempt that already has a receipt (attempts are unique)
#   3. require the formal file set to be exactly the four unique members
#   4. verify each staged file's sha256 AND size against bundle.json.tmp, then
#      recompute bundle_digest from the staged bytes and compare with the
#      manifest (an independent check of the controller's arithmetic)
#   5. flush the staged files and the stage directory
#   6. promote bundle.json.tmp -> bundle.json inside the stage
#   7. mkdir <inbox>/bundle-<snapshot>-<attempt>/   (atomic; exists => fail)
#   8. mv each formal file into the bundle dir, verifying its sha256, flushing
#   9. mv bundle.json last (this is the commit), then flush the bundle dir and
#      the inbox
#  10. rm -rf the stage and flush the inbox again
#
# bundle.json is the commit marker: a bundle without it is ignored by the
# device. Missing markers are never errors here because this script only ever
# commits complete bundles.
#
# Outcomes: stdout PUBLISH-OK:<attempt> on success. Before the marker is moved a
# failure is stderr PUBLISH-ERROR:<token>; after it, a failed flush is
# PUBLISH-COMMITTED-UNKNOWN:<attempt> - the bundle exists and stays claimable, so
# it must never be reported as undelivered. Exit status is non-zero in both
# cases. Tokens are bounded.
set -u
umask 077
LC_ALL=C
export LC_ALL

usage() {
    printf '%s\n' 'usage: publish-device-v11.sh --inbox DIR --stage DIR --snapshot ID \' \
        '--attempt ID --device ID --engine VERSION --files "a b c d" --jq PATH' >&2
    exit 2
}
die() { printf 'PUBLISH-ERROR:%s\n' "$1" >&2; exit "${2:-1}"; }

# Flush one path (file or directory) and report the truth.
#
# ``sync PATH`` is standard; a platform that rejects path operands may only be
# handled with a global sync, and only when the *device's own* configuration
# says so . the mode comes from a fixed
# device configuration file, ``<state>/sync-mode`` (state is the sibling of the
# inbox). the location is fixed - no environment variable can
# redirect it, because the controller must never be able to choose the device's
# flush mode. A missing file means the documented default ``file``; any other
# content, a symlink or a non-regular object is fail-closed
# (PUBLISH-ERROR:sync-mode-invalid), never a silent downgrade.
sync_mode() {
    _sm_state=${inbox%/}/../state
    _sm_file=$_sm_state/sync-mode
    if [ ! -e "$_sm_file" ] && [ ! -L "$_sm_file" ]; then
        printf 'file\n'
        return 0
    fi
    [ -f "$_sm_file" ] && [ ! -L "$_sm_file" ] || return 1
    _sm_saved=$(sed -n '1p' "$_sm_file" 2>/dev/null) || return 1
    case $_sm_saved in
        file|global) printf '%s\n' "$_sm_saved"; return 0 ;;
    esac
    return 1
}

sync_path() { # PATH
    [ -n "${1:-}" ] || return 1
    _sp_mode=$(sync_mode) || return 1
    case $_sp_mode in
        global) sync >/dev/null 2>&1 ;;
        *) sync -- "$1" >/dev/null 2>&1 ;;
    esac
}

inbox= stage= snapshot= attempt= device= engine= files= jqbin=
while [ "$#" -ne 0 ]; do
    [ "$#" -ge 2 ] || usage
    case $1 in
        --inbox) inbox=$2 ;;
        --stage) stage=$2 ;;
        --snapshot) snapshot=$2 ;;
        --attempt) attempt=$2 ;;
        --device) device=$2 ;;
        --engine) engine=$2 ;;
        --files) files=$2 ;;
        --jq) jqbin=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$inbox" ] && [ -n "$stage" ] && [ -n "$snapshot" ] && [ -n "$attempt" ] &&
    [ -n "$device" ] && [ -n "$engine" ] && [ -n "$files" ] && [ -n "$jqbin" ] || usage

# The jq binary is the device's own configured absolute path (device entry
# ``paths.jq``), passed by the controller. It is never looked up in PATH: a bare
# name would silently pick up whatever the remote shell happens to find first,
# and on a stripped device that lookup is exactly what fails. The value must be
# an absolute path without '..' or shell metacharacters, and the file must be
# executable *before* any staged byte is touched - otherwise this is an explicit
# ``jq-missing``, never a fallback.
case $jqbin in /*) ;; *) die jq-missing ;; esac
case $jqbin in *..*) die jq-missing ;; esac
case $jqbin in *[!A-Za-z0-9._/@+,-]*) die jq-missing ;; esac
[ -x "$jqbin" ] || die jq-missing

# 1. identity values: strict alphabets only, so no path separator, no parent
#    traversal and no control character can ever reach a path.
snap_ver=${snapshot%-*}
snap_hash=${snapshot##*-}
case $snap_ver in v*) ;; *) die invalid-snapshot ;; esac
case ${snap_ver#v} in ''|*[!0-9]*) die invalid-snapshot ;; esac
[ "${#snap_hash}" -eq 12 ] || die invalid-snapshot
case $snap_hash in *[!0-9a-f]*) die invalid-snapshot ;; esac
# One attempt identifier format on every side : lowercase UUIDv4.
case $attempt in *[!0-9a-f-]*) die invalid-attempt ;; esac
[ "${#attempt}" -eq 36 ] || die invalid-attempt
printf '%s\n' "$attempt" |
    grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' ||
    die invalid-attempt
case $device in ''|*[!A-Za-z0-9_-]*) die invalid-device ;; esac
[ "${#device}" -le 64 ] || die invalid-device
case $device in [!A-Za-z0-9]*) die invalid-device ;; esac
[ "${#engine}" -le 64 ] || die invalid-input
case $engine in *[!A-Za-z0-9._+-]*) die invalid-input ;; esac

[ -d "$inbox" ] && [ ! -L "$inbox" ] || die invalid-inbox
case $inbox in */../*|*/..) die invalid-inbox ;; esac
[ -d "$stage" ] && [ ! -L "$stage" ] || die invalid-stage
case $stage in "$inbox"/.stage-*) ;; *) die invalid-stage ;; esac

# The device's own flush configuration must be valid before anything is
# written: an unreadable file or a value other than file|global is its own
# failure token (fail closed), never a silent fallback to the path form.
sync_mode >/dev/null 2>&1 || die sync-mode-invalid

# 2. attempt collision: an attempt id is used once. A receipt means the device
#    already owns that attempt; anything else is a redelivery of the same id and
#    is refused without touching the receipt .
receipt=$inbox/../state/receipts/$attempt.json
if [ -f "$receipt" ] || [ -L "$receipt" ]; then
    die attempt-collision
fi

target=$inbox/bundle-$snapshot-$attempt
[ ! -e "$target" ] && [ ! -L "$target" ] || die bundle-exists

# 3. the formal file set: exactly four unique canonical members.
set -- $files
[ "$#" -eq 4 ] || die invalid-manifest
have_snapshot=no have_devices=no have_rules=no have_run=no
for name in "$@"; do
    case $name in
        snapshot.json) [ "$have_snapshot" = no ] || die invalid-manifest; have_snapshot=yes ;;
        devices.json) [ "$have_devices" = no ] || die invalid-manifest; have_devices=yes ;;
        rules.json) [ "$have_rules" = no ] || die invalid-manifest; have_rules=yes ;;
        run.json) [ "$have_run" = no ] || die invalid-manifest; have_run=yes ;;
        *) die invalid-manifest ;;
    esac
done
[ "$have_snapshot$have_devices$have_rules$have_run" = yesyesyesyes ] || die invalid-manifest

# 4. verify staged files against bundle.json.tmp: name, sha256 AND size, so a
#    truncated upload cannot pass on a stale manifest.
#
# The bundle digest is then recomputed from the staged bytes independently of
# the controller : the four formal files in byte order as
# ``name NUL decimal(size) NUL content NUL`` followed by ``device=ID NUL`` and
# ``engine=VER NUL`` - exactly the stream of design v6 section 3, which
# contract/digest.sh implements for the device side.
tmpmanifest=$stage/bundle.json.tmp
[ -f "$tmpmanifest" ] && [ ! -L "$tmpmanifest" ] || die missing-manifest
n=$("$jqbin" -er '.files | length' "$tmpmanifest" 2>/dev/null) || die invalid-manifest
[ "$n" = 4 ] || die invalid-manifest
i=0
while [ "$i" -lt 4 ]; do
    name=$("$jqbin" -er ".files[$i].name" "$tmpmanifest" 2>/dev/null) || die invalid-manifest
    want=$("$jqbin" -er ".files[$i].sha256" "$tmpmanifest" 2>/dev/null) || die invalid-manifest
    want_size=$("$jqbin" -er ".files[$i].size" "$tmpmanifest" 2>/dev/null) || die invalid-manifest
    case $name in snapshot.json|devices.json|rules.json|run.json) ;; *) die invalid-manifest ;; esac
    case $want in ''|*[!0-9a-f]*) die invalid-manifest ;; esac
    [ "${#want}" -eq 64 ] || die invalid-manifest
    case $want_size in ''|*[!0-9]*) die invalid-manifest ;; esac
    [ -f "$stage/$name" ] && [ ! -L "$stage/$name" ] || die missing-file
    got=$(sha256sum -- "$stage/$name" | cut -d ' ' -f 1) || die hash-failed
    [ "$got" = "$want" ] || die hash-mismatch
    got_size=$(wc -c < "$stage/$name" | tr -d ' \t') || die size-failed
    case $got_size in ''|*[!0-9]*) die size-failed ;; esac
    [ "$got_size" -eq "$want_size" ] || die size-mismatch
    i=$((i + 1))
done
# The manifest must describe the same four unique names we were asked to move.
m_names=$("$jqbin" -cer '[.files[].name] | sort | unique' "$tmpmanifest" 2>/dev/null) ||
    die invalid-manifest
[ "$m_names" = '["devices.json","rules.json","run.json","snapshot.json"]' ] ||
    die invalid-manifest

# The declared digest must match the bundle identity fields.
d_declared=$("$jqbin" -er '.bundle_digest' "$tmpmanifest" 2>/dev/null) || die invalid-manifest
case $d_declared in sha256:*) ;; *) die invalid-manifest ;; esac
case ${d_declared#sha256:} in ''|*[!0-9a-f]*) die invalid-manifest ;; esac
[ "${#d_declared}" -eq 71 ] || die invalid-manifest
[ "$("$jqbin" -er '.device_id' "$tmpmanifest" 2>/dev/null)" = "$device" ] || die device-mismatch
[ "$("$jqbin" -er '.snapshot_id' "$tmpmanifest" 2>/dev/null)" = "$snapshot" ] || die snapshot-mismatch
[ "$("$jqbin" -er '.attempt_id' "$tmpmanifest" 2>/dev/null)" = "$attempt" ] ||
    die invalid-manifest

# Independent recomputation of the bundle digest over the staged bytes.
bundle_digest_local() { # DIR
    _bdl_dir=$1
    _bdl_stream=$stage/.digest-$$
    if ! {
        for _bdl_name in devices.json rules.json run.json snapshot.json; do
            _bdl_size=$(wc -c < "$_bdl_dir/$_bdl_name" | tr -d ' \t') || return 1
            printf '%s\000%s\000' "$_bdl_name" "$_bdl_size" || return 1
            cat -- "$_bdl_dir/$_bdl_name" || return 1
            printf '\000' || return 1
        done
        printf 'device=%s\000' "$device" || return 1
        printf 'engine=%s\000' "$engine" || return 1
    } > "$_bdl_stream" 2>/dev/null; then
        rm -f -- "$_bdl_stream"
        return 1
    fi
    _bdl_hex=$(sha256sum -- "$_bdl_stream" | cut -d ' ' -f 1) || {
        rm -f -- "$_bdl_stream"
        return 1
    }
    rm -f -- "$_bdl_stream"
    case $_bdl_hex in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_bdl_hex}" -eq 64 ] || return 1
    printf 'sha256:%s\n' "$_bdl_hex"
}

recomputed=$(bundle_digest_local "$stage") || die digest-failed
[ "$recomputed" = "$d_declared" ] || die digest-mismatch

# 5. flush the staging area before the commit rename.
for name in "$@"; do
    sync_path "$stage/$name" || die sync-failed
done
sync_path "$tmpmanifest" || die sync-failed
sync_path "$stage" || die sync-failed

# 6. promote the manifest inside the stage.
mv -f -- "$tmpmanifest" "$stage/bundle.json" || die commit-failed
sync_path "$stage/bundle.json" || die sync-failed

# 7. atomic placeholder; verify before touching its mode.
if ! mkdir -- "$target" 2>/dev/null; then
    die bundle-exists
fi
[ -d "$target" ] && [ ! -L "$target" ] || { die commit-failed; }
chmod 700 -- "$target" 2>/dev/null || :

# 8. move formal files one by one; verify each after the move and flush it.
for name in "$@"; do
    case $name in snapshot.json|devices.json|rules.json|run.json) ;; *) die invalid-manifest ;; esac
    [ -f "$stage/$name" ] && [ ! -L "$stage/$name" ] || { rm -rf -- "$target"; die missing-file; }
    want=$("$jqbin" -er --arg n "$name" '.files[] | select(.name==$n) | .sha256' \
        "$stage/bundle.json" 2>/dev/null) || { rm -rf -- "$target"; die invalid-manifest; }
    if ! mv -- "$stage/$name" "$target/$name" 2>/dev/null; then
        rm -rf -- "$target"; die move-failed
    fi
    [ -f "$target/$name" ] && [ ! -L "$target/$name" ] || { rm -rf -- "$target"; die move-failed; }
    got=$(sha256sum -- "$target/$name" | cut -d ' ' -f 1) || { rm -rf -- "$target"; die hash-failed; }
    if [ "$got" != "$want" ]; then
        rm -rf -- "$target"; die hash-mismatch
    fi
    sync_path "$target/$name" || { rm -rf -- "$target"; die sync-failed; }
done

# 9. bundle.json last: this is the commit.
if ! mv -- "$stage/bundle.json" "$target/bundle.json" 2>/dev/null; then
    rm -rf -- "$target"; die commit-failed
fi

# From this instant the bundle is complete and claimable: bundle.json is in
# place. A flush failure below can no longer mean "not published", so it is
# reported as COMMITTED-UNKNOWN - the device may still claim the marker, and the
# controller must not treat the attempt as undelivered .
committed_unknown() {
    printf 'PUBLISH-COMMITTED-UNKNOWN:%s\n' "$attempt" >&2
    exit 1
}
sync_path "$target/bundle.json" || committed_unknown
sync_path "$target" || committed_unknown
sync_path "$inbox" || committed_unknown

# 10. durable ordering done: only now drop the stage.
rm -rf -- "$stage" 2>/dev/null || :
sync_path "$inbox" || committed_unknown
printf 'PUBLISH-OK:%s\n' "$attempt"
exit 0
