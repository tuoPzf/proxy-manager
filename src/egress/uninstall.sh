#!/bin/sh
# Remove an egress installation.
#
#   sh uninstall.sh [--purge-logs] [--force]
#
# Ownership is proven by the list install.sh writes:
#
#   /var/lib/proxy-egress/managed.list
#
# one tab-separated line per managed object: kind, mode, sha256 (files only,
# "-" otherwise) and absolute path. Four kinds are understood:
#
#   file     mode, sha256, path — binaries, the renderer, the template, VERSION,
#            the unit. A file is only removed while its content still matches
#            the recorded digest (and its mode, when recorded).
#   dir      mode, "-", path — rmdir'ed only when empty.
#   log      mode, "-", path — only removed with --purge-logs.
#   dynamic  mode, OWNER, path, renderer, rule, profile, port, agent, controller
#            config, template, log — a file the runtime rewrites on every start
#            (`/etc/proxy-egress/config.json`). A fixed digest cannot describe
#            it: rotating the relay key and restarting changes the bytes. Its
#            ownership is proven instead by asking the recorded renderer
#            (`render.sh --check`, rule `render-config-v1`) whether the file
#            still equals a fresh render of the recorded inputs. That check runs
#            before anything is stopped or removed, while the renderer, the
#            template and the controller config are all still in place. A
#            `dynamic` file that no longer matches (operator edit, wrong
#            mode/owner, symlink) is KEPT and reported — it does not refuse the
#            uninstall the way a changed `file` row does. --force still removes
#            it, like any other listed object.
#
# Only objects named in that list are considered. Anything else is reported and
# left alone: this host may carry a hand-made installation that shares the same
# fixed paths, and a recursive delete would destroy it.
#
# Directories are never removed recursively. Files are unlinked one by one,
# then each directory is rmdir'ed only if it is empty; a directory that still
# contains unknown files is kept and every such entry is listed.
#
# The transaction backups under /var/lib/proxy-egress/backups are always kept:
# they hold earlier rendered configs (and therefore earlier relay keys) and are
# the only rollback record. The error log is kept unless --purge-logs is given,
# and even then only a log path that the managed list records is removed: an
# error.log that existed before the install is not in the list (install.sh only
# records a log it created, or one taken over with --manage-existing-log), so
# it survives. The log directory itself is never removed recursively.
#
# --force downgrades a *content mismatch* (a listed path whose digest, mode or
# type changed) to a forced removal of that listed regular file, and removes a
# `dynamic` file that could not be proven to be the render product. It never
# follows a symlink, never removes special files, never removes an unlisted
# path and still never deletes a directory recursively. A missing managed list
# is not overridable: without it there is no record of ownership at all.
#
# Exit codes:
#   0  every listed object that could be removed was removed (unknown files
#      left in a managed directory and a log kept without --purge-logs are
#      reported; the backups are always kept)
#   1  refused before changing anything: no usable managed list, or a `file`
#      row whose content/mode/type changed without --force
#   2  usage error
#   4  a stop/disable/reload/removal step failed, or a `dynamic` file could not
#      be proven to be the render product and was left in place; the remaining
#      objects are listed
set -eu
umask 022

UNIT_PATH=/etc/systemd/system/proxy-egress.service
UNIT=proxy-egress.service
MANAGED=/var/lib/proxy-egress/managed.list
BACKUP_ROOT=/var/lib/proxy-egress/backups

purge_logs=no
force=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --purge-logs) purge_logs=yes; shift ;;
        --force) force=yes; shift ;;
        -h|--help) printf '%s\n' 'usage: sh uninstall.sh [--purge-logs] [--force]'; exit 0 ;;
        *) printf '%s\n' "uninstall: unknown argument: $1" >&2; exit 2 ;;
    esac
done

[ "$(id -u)" -eq 0 ] || { printf '%s\n' 'uninstall: run as root' >&2; exit 1; }

say() { printf '%s\n' "$*" 2>/dev/null || :; }
note() { printf '%s\n' "uninstall: $*" >&2 2>/dev/null || :; }
rc=0

# ---- ownership record ------------------------------------------------------
list_ok=no
if [ -f "$MANAGED" ] && [ ! -L "$MANAGED" ]; then
    if awk -F '\t' '
            BEGIN { bad = 0 }
            NF == 4 && $1 != "dynamic" {
                if ($1 != "file" && $1 != "dir" && $1 != "log") bad = 1
                if ($2 !~ /^(-|[0-7]{3,4})$/) bad = 1
                if ($3 !~ /^(-|[0-9a-f]{64})$/) bad = 1
                if (substr($4, 1, 1) != "/") bad = 1
                next
            }
            NF == 12 && $1 == "dynamic" {
                if ($2 !~ /^[0-7]{3,4}$/) bad = 1
                if ($3 !~ /^[0-9]+:[0-9]+$/) bad = 1
                if (substr($4, 1, 1) != "/") bad = 1
                if (substr($5, 1, 1) != "/") bad = 1
                if ($6 != "render-config-v1") bad = 1
                if ($7 !~ /^[A-Za-z0-9._-]+$/) bad = 1
                if ($8 !~ /^[0-9]+$/) bad = 1
                if ($9 !~ /^[A-Za-z0-9._-]+:[0-9]+$/) bad = 1
                # The controller config path is operator-supplied; install.sh
                # embeds it verbatim in the unit, so it is only required to be
                # a non-empty field here. The other inputs are package paths.
                if ($10 == "") bad = 1
                if (substr($11, 1, 1) != "/") bad = 1
                if (substr($12, 1, 1) != "/") bad = 1
                next
            }
            { bad = 1 }
            END { exit bad ? 1 : 0 }
        ' "$MANAGED"; then
        list_ok=yes
    else
        note "$MANAGED is malformed; refusing to guess what this installation owns"
    fi
fi

if [ "$list_ok" = no ]; then
    if [ ! -e "$UNIT_PATH" ] && [ ! -e /etc/proxy-egress ] && [ ! -e /opt/proxy-egress ]; then
        say 'uninstall: proxy-egress is not installed (nothing to remove)'
        exit 0
    fi
    note "no valid managed list at $MANAGED; refusing to remove anything"
    note 'the fixed paths may belong to a hand-made installation or to another package;'
    note 'inspect them manually. --force does not override a missing ownership record.'
    exit 1
fi

listed() { # PATH -> 0 when the path appears in the managed list
    awk -F '\t' -v p="$1" '$4 == p { found = 1 } END { exit !found }' "$MANAGED"
}

# ---- pre-change verification ----------------------------------------------
# Refuse before touching anything when a listed `file` no longer matches, unless
# --force. This is what keeps a hand-made install (or a locally edited binary or
# template) from being deleted by accident.
#
# `dynamic` rows are different: the runtime rewrites them, so they cannot be
# pinned by digest and a rotated relay key is not a mismatch. They are verified
# here — before the service is stopped, while the installed renderer, template
# and controller config are all present — with the renderer's read-only
# `--check`: the file must still be byte-identical to a fresh render of the
# recorded inputs, with the recorded mode and owner. A file that fails is not a
# refusal; it is remembered and left in place by the removal step.
#
# Verified objects are carried as "SHA<TAB>PATH" lines; rejected ones as
# "REASON<TAB>PATH". The removal step only has to notice that the bytes did not
# change in between, so it never needs the renderer again.
dyn_ok=
dyn_bad=
dyn_ok_add() { dyn_ok=$(printf '%s%s\t%s\n' "$dyn_ok" "$1" "$2"); }
dyn_bad_add() { dyn_bad=$(printf '%s%s\t%s\n' "$dyn_bad" "$1" "$2"); }
dyn_ok_sha() { printf '%s\n' "$dyn_ok" | awk -F '\t' -v p="$1" '$2 == p { print $1; exit }'; }
dyn_bad_why() { printf '%s\n' "$dyn_bad" | awk -F '\t' -v p="$1" '$2 == p { print $1; exit }'; }

# The dynamic verdict, printed on stdout as the reason when it fails. Rule
# render-config-v1: mode and owner as recorded, then /bin/sh RENDERER --check
# PATH with the recorded parameters in the environment.
dynamic_reason() { # MODE OWNER PATH RENDERER RULE PROFILE PORT AGENT CTL TEMPLATE LOG
    dr_mode=$1
    dr_owner=$2
    dr_path=$3
    dr_renderer=$4
    dr_rule=$5
    dr_profile=$6
    dr_port=$7
    dr_agent=$8
    dr_ctl=$9
    dr_template=${10}
    dr_log=${11}

    if [ "$dr_rule" != render-config-v1 ]; then
        printf 'its check rule %s is unknown\n' "$dr_rule"
        return 0
    fi
    if [ -L "$dr_path" ]; then
        printf '%s\n' 'it is a symbolic link'
        return 0
    fi
    if [ ! -f "$dr_path" ]; then
        printf '%s\n' 'it is not a regular file'
        return 0
    fi
    dr_have_mode=$(stat -c '%a' -- "$dr_path" 2>/dev/null) || dr_have_mode=
    if [ "$dr_have_mode" != "$dr_mode" ]; then
        printf 'its mode is %s, not %s\n' "${dr_have_mode:-unknown}" "$dr_mode"
        return 0
    fi
    dr_have_owner=$(stat -c '%u:%g' -- "$dr_path" 2>/dev/null) || dr_have_owner=
    if [ "$dr_have_owner" != "$dr_owner" ]; then
        printf 'its owner is %s, not %s\n' "${dr_have_owner:-unknown}" "$dr_owner"
        return 0
    fi
    if [ -L "$dr_renderer" ] || [ ! -f "$dr_renderer" ]; then
        printf 'the recorded renderer %s is missing\n' "$dr_renderer"
        return 0
    fi
    if ! PROXY_EGRESS_TEMPLATE=$dr_template \
        PROXY_MANAGER_CONFIG=$dr_ctl \
        PROXY_EGRESS_PROFILE=$dr_profile \
        PROXY_EGRESS_PORT=$dr_port \
        PROXY_EGRESS_AGENT=$dr_agent \
        PROXY_EGRESS_LOG=$dr_log \
        /bin/sh "$dr_renderer" --check "$dr_path" >/dev/null 2>&1; then
        printf '%s\n' 'its content is not a fresh render of the recorded inputs'
        return 0
    fi
    return 1
}

mismatches=
while IFS=$(printf '\t') read -r kind mode col3 path f5 f6 f7 f8 f9 f10 f11 f12; do
    [ -n "$kind" ] || continue
    case $kind in
        file)
            if [ -L "$path" ] || [ ! -f "$path" ]; then
                mismatches="$mismatches
  $path (missing or not a regular file)"
                continue
            fi
            actual=$(sha256sum -- "$path" 2>/dev/null | cut -d' ' -f1) || actual=
            if [ "$actual" != "$col3" ]; then
                mismatches="$mismatches
  $path (content does not match the managed digest)"
                continue
            fi
            if [ "$mode" != - ] &&
                [ "$(stat -c '%a' -- "$path" 2>/dev/null)" != "$mode" ]; then
                mismatches="$mismatches
  $path (mode does not match $mode)"
            fi
            ;;
        dynamic)
            if [ ! -e "$path" ] && [ ! -L "$path" ]; then
                continue
            fi
            if [ "$force" = yes ]; then
                continue
            fi
            if why=$(dynamic_reason "$mode" "$col3" "$path" "$f5" "$f6" \
                "$f7" "$f8" "$f9" "$f10" "$f11" "$f12"); then
                dyn_bad_add "$why" "$path"
            else
                sha=$(sha256sum -- "$path" 2>/dev/null | cut -d' ' -f1) || sha=
                if [ -n "$sha" ]; then
                    dyn_ok_add "$sha" "$path"
                else
                    dyn_bad_add 'cannot hash the file' "$path"
                fi
            fi
            ;;
        dir)
            if [ -L "$path" ]; then
                mismatches="$mismatches
  $path (symbolic link)"
            elif [ -e "$path" ] && [ ! -d "$path" ]; then
                mismatches="$mismatches
  $path (not a directory)"
            fi
            ;;
        log)
            if [ -L "$path" ]; then
                mismatches="$mismatches
  $path (symbolic link)"
            elif [ -e "$path" ] && [ ! -f "$path" ]; then
                mismatches="$mismatches
  $path (not a regular file)"
            fi
            ;;
    esac
done <"$MANAGED"

if [ -n "$mismatches" ]; then
    if [ "$force" = no ]; then
        note 'refusing to uninstall: these managed paths no longer match the record:'
        printf '%s\n' "$mismatches" >&2
        note 'nothing was removed. Use --force to remove only the listed objects anyway.'
        exit 1
    fi
    note 'forced removal: these listed paths no longer match the record:'
    printf '%s\n' "$mismatches" >&2
fi

if [ "$force" = yes ]; then
    note 'forced removal: only these listed objects will be considered:'
    while IFS=$(printf '\t') read -r kind mode col3 path f5 f6 f7 f8 f9 f10 f11 f12; do
        [ -n "$kind" ] || continue
        note "  $kind $path"
    done <"$MANAGED"
fi

# ---- stop and disable ------------------------------------------------------
if listed "$UNIT_PATH" && { [ -e "$UNIT_PATH" ] || [ -L "$UNIT_PATH" ]; }; then
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl stop "$UNIT" >/dev/null 2>&1; then
            st_rc=0
            st_state=$(systemctl is-active "$UNIT" 2>/dev/null) || st_rc=$?
            if [ "$st_rc" -eq 0 ]; then
                note "systemctl stop $UNIT failed and the unit is still active; nothing removed"
                exit 4
            elif [ "$st_rc" -ne 3 ]; then
                note "systemctl stop $UNIT failed and is-active could not be read (exit $st_rc); nothing removed"
                exit 4
            fi
            note "systemctl stop $UNIT returned non-zero but the unit is inactive"
        fi
        if ! systemctl disable "$UNIT" >/dev/null 2>&1; then
            note "systemctl disable $UNIT failed; the unit may still be enabled; nothing removed"
            exit 4
        fi
    else
        note 'systemctl is unavailable; cannot stop or disable the unit; nothing removed'
        exit 4
    fi
fi

# ---- remove files one by one ----------------------------------------------
while IFS=$(printf '\t') read -r kind mode col3 path f5 f6 f7 f8 f9 f10 f11 f12; do
    case $kind in
        file) ;;
        dynamic) ;;
        *) continue ;;
    esac
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        continue
    fi
    if [ -L "$path" ]; then
        note "kept $path: it is a symbolic link; refusing to remove through it"
        rc=4
        continue
    fi
    if [ ! -f "$path" ]; then
        note "kept $path: it is not a regular file"
        rc=4
        continue
    fi
    if [ "$kind" = dynamic ]; then
        # The runtime owns these bytes, so the recorded mode and the renderer's
        # verdict replace the digest. A file the verifier rejected (operator
        # edit, wrong mode/owner) is left in place and reported; the rest of the
        # package is still removed. --force removes it like any listed object.
        if [ "$force" = no ]; then
            why=$(dyn_bad_why "$path")
            if [ -n "$why" ]; then
                note "kept $path: $why (it may be an operator edit; leaving it in place)"
                rc=4
                continue
            fi
            want=$(dyn_ok_sha "$path")
            if [ -z "$want" ]; then
                note "kept $path: no verified render product was recorded"
                rc=4
                continue
            fi
            actual=$(sha256sum -- "$path" 2>/dev/null | cut -d' ' -f1) || actual=
            if [ "$actual" != "$want" ]; then
                note "kept $path: content changed after verification"
                rc=4
                continue
            fi
        fi
    elif [ "$force" = no ]; then
        actual=$(sha256sum -- "$path" 2>/dev/null | cut -d' ' -f1) || actual=
        if [ "$actual" != "$col3" ]; then
            note "kept $path: content changed after verification"
            rc=4
            continue
        fi
    fi
    if ! rm -f -- "$path" 2>/dev/null; then
        note "could not remove $path"
        rc=4
        continue
    fi
    if [ -e "$path" ] || [ -L "$path" ]; then
        note "could not remove $path (still present)"
        rc=4
    fi
done <"$MANAGED"

# The unit is systemd state as well: reload after its file is gone.
if listed "$UNIT_PATH" &&
    { [ ! -e "$UNIT_PATH" ] && [ ! -L "$UNIT_PATH" ]; }; then
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl daemon-reload >/dev/null 2>&1; then
            note 'systemctl daemon-reload failed after removing the unit'
            rc=4
        fi
        systemctl reset-failed "$UNIT" >/dev/null 2>&1 || :
    fi
fi

# ---- purge the managed log (never a recursive delete) ---------------------
# Only a `log` line in the managed list is eligible. install.sh writes that line
# only for a log it created or one explicitly taken over, so a hand-made
# error.log is not here and survives --purge-logs.
if [ "$purge_logs" = yes ]; then
    while IFS=$(printf '\t') read -r kind mode col3 path f5 f6 f7 f8 f9 f10 f11 f12; do
        [ "$kind" = log ] || continue
        [ -e "$path" ] || [ -L "$path" ] || continue
        if [ -L "$path" ] || [ ! -f "$path" ]; then
            note "kept $path: not a regular file"
            rc=4
            continue
        fi
        if ! rm -f -- "$path" 2>/dev/null; then
            note "could not remove $path"
            rc=4
        fi
    done <"$MANAGED"
fi

# ---- remove managed directories only when empty ---------------------------
while IFS=$(printf '\t') read -r kind mode col3 path f5 f6 f7 f8 f9 f10 f11 f12; do
    [ "$kind" = dir ] || continue
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        continue
    fi
    if [ -L "$path" ]; then
        note "kept $path: it is a symbolic link"
        rc=4
        continue
    fi
    if [ ! -d "$path" ]; then
        note "kept $path: it is not a directory"
        rc=4
        continue
    fi
    if [ "$path" = /var/log/proxy-egress ] && [ "$purge_logs" = no ]; then
        note "kept $path (use --purge-logs to remove the log)"
        continue
    fi
    if rmdir -- "$path" 2>/dev/null; then
        continue
    fi
    # Non-empty: keep it and name every entry that is not ours. A failed
    # listing is not reported as a clean result.
    note "kept $path: directory is not empty; contents:"
    if ! ul_entries=$(find "$path" -mindepth 1 -maxdepth 1 -print 2>/dev/null); then
        note "  unknown (query failed: cannot list $path)"
        rc=4
        continue
    fi
    if [ -n "$ul_entries" ]; then
        printf '%s\n' "$ul_entries" | while IFS= read -r entry; do
            note "  $entry"
        done
    fi
done <"$MANAGED"

# ---- report ---------------------------------------------------------------
say 'uninstall: left in place:'
if [ -d "$BACKUP_ROOT" ]; then
    say "  $BACKUP_ROOT (transaction backups: rendered configs, keys and the managed list, 0700 root:root)"
fi
say "  $MANAGED (ownership record, kept for the next inspection)"
for leftover in "$UNIT_PATH" /etc/proxy-egress /opt/proxy-egress /var/log/proxy-egress; do
    if [ -e "$leftover" ] || [ -L "$leftover" ]; then
        say "  $leftover"
    fi
done

if [ "$rc" -eq 0 ]; then
    if [ "$purge_logs" = yes ]; then
        say 'uninstall: removed the listed program, config, unit and every listed log path'
    else
        say 'uninstall: removed the listed program, config and unit; logs kept'
    fi
else
    note 'one or more steps failed; see the messages above'
fi
exit "$rc"
