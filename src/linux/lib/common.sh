#!/bin/sh
# Shared helpers for the Linux package entry points (bin/*.sh, platform/linux/*.sh).
# This file is sourced, never executed. It defines functions only: no package
# path, unit name, port or binary is written here. Those come from
# config/package.conf through lib/paths.sh.

umask 077

die() { printf 'proxy-package: %s\n' "$*" >&2; exit "${DIE_STATUS:-1}"; }
note() { printf 'proxy-package: %s\n' "$*" >&2; }

abs_dir() { # DIR -> absolute physical path
    (CDPATH= cd -P -- "$1" 2>/dev/null && pwd)
}

# Classify one path component without writing anything and without running any
# external command: 0 when it exists, 1 when it is provably absent (the
# still-to-be-created tail below the install root), 2 when that cannot be
# decided. The object itself is tested with the shell builtins [ -e ] / [ -L ];
# [ -L ] because a dangling link exists as a link. When both are false the
# verdict comes from the parent chain alone: every ancestor that exists must be
# a searchable directory ([ -d ] and [ -x ]), walked up to and including the
# root. If they all are, the kernel would have found the name, so the name is
# absent; a permission-denied parent, a component that is not a directory, or a
# relative path is undeterminable and fails closed. No ls, no stderr parsing: a
# path whose *name* contains "No such file" cannot influence the verdict.
# The absolute-path test comes first, before any existence test: a relative
# path is refused as undeterminable even when the process happens to have a
# file, a directory or a link of that name in its working directory. Only an
# absolute path can be classified, so the verdict never depends on the caller's
# cwd.
pm_path_state() { # PATH -> 0 exists | 1 absent | 2 undeterminable
    case $1 in
        /*) ;;
        *) return 2 ;;
    esac
    if [ -e "$1" ] || [ -L "$1" ]; then
        return 0
    fi
    _rp_dir=${1%/*}
    [ -n "$_rp_dir" ] || _rp_dir=/
    while :; do
        if [ -e "$_rp_dir" ] || [ -L "$_rp_dir" ]; then
            [ -d "$_rp_dir" ] && [ -x "$_rp_dir" ] || return 2
        fi
        [ "$_rp_dir" = / ] && break
        _rp_dir=${_rp_dir%/*}
        [ -n "$_rp_dir" ] || _rp_dir=/
    done
    return 1
}

# Resolve an absolute path to its canonical form without writing anything: walk
# the components left to right, collapse "//", "." and "..", and follow every
# symlink component. A link is replaced *in place*: the components after it are
# kept and resolved against the link target, so "/x/alias/opt" with alias -> /
# resolves to /opt and not to /. A dangling link is followed too (its target
# string is read, the missing tail is kept). Returns non-zero - never the input -
# when a link target cannot be read, the hop budget is exhausted, or a
# component cannot be inspected (a permission-denied parent or a non-directory
# in the middle); the callers treat that as a refusal. Used to canonicalize a
# path before it is compared or inspected; nothing here creates a path.
pm_resolve_path() { # ABS_PATH -> RESOLVED | non-zero
    case $1 in /*) ;; *) return 1 ;; esac
    _rp_out=
    _rp_rest=$1
    _rp_hops=0
    while [ -n "$_rp_rest" ]; do
        _rp_rest=${_rp_rest#/}
        case $_rp_rest in
            '') break ;;
            */*) _rp_comp=${_rp_rest%%/*}; _rp_rest=${_rp_rest#*/} ;;
            *) _rp_comp=$_rp_rest; _rp_rest= ;;
        esac
        case $_rp_comp in
            ''|.) continue ;;
            '..')
                # "/a/.." is "/" and ".." at the root stays at the root.
                _rp_out=${_rp_out%/*}
                continue
                ;;
        esac
        _rp_next=$_rp_out/$_rp_comp
        if [ -L "$_rp_next" ]; then
            _rp_hops=$((_rp_hops + 1))
            [ "$_rp_hops" -le 40 ] || return 1
            _rp_tgt=$(readlink -- "$_rp_next" 2>/dev/null) || return 1
            [ -n "$_rp_tgt" ] || return 1
            case $_rp_tgt in
                /*) ;;
                *) _rp_tgt=$_rp_out/$_rp_tgt ;;
            esac
            # Restart from the root with the target's components followed by
            # the components that came after the link.
            _rp_out=
            if [ -n "$_rp_rest" ]; then
                _rp_rest=$_rp_tgt/$_rp_rest
            else
                _rp_rest=$_rp_tgt
            fi
            continue
        fi
        # Real component or absent tail: keep it. Anything that exists but
        # cannot be inspected is refused instead of being assumed absent.
        if pm_path_state "$_rp_next"; then
            _rp_state=0
        else
            _rp_state=$?
        fi
        [ "$_rp_state" -le 1 ] || return 1
        _rp_out=$_rp_next
    done
    [ -n "$_rp_out" ] || _rp_out=/
    printf '%s\n' "$_rp_out"
    return 0
}

require_root() {
    [ "$(id -u)" = 0 ] || die 'this entry point requires root'
}

have_bin() { # PATH -- file published by this package; links are refused
    [ -n "$1" ] && [ -f "$1" ] && [ ! -L "$1" ] && [ -x "$1" ]
}

have_tool() { # PATH -- executable supplied by the system, symlinks allowed
    [ -n "$1" ] && [ -f "$1" ] && [ -x "$1" ]
}

file_mode() { stat -c '%a' -- "$1" 2>/dev/null; }
file_uid() { stat -c '%u' -- "$1" 2>/dev/null; }
file_ident() { stat -c '%d:%i' -- "$1" 2>/dev/null; }
sha256_of() { # PATH -> digest only
    s256=$(sha256sum < "$1" 2>/dev/null) || return 1
    printf '%s\n' "${s256%% *}"
}

# One installed-manifest row: "sha mode path install_id owner_class dev:ino".
# Prints "sha mode install_id owner_class dev:ino" (path omitted) for PATH.
manifest_entry() { # MANIFEST PATH
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    _me_ent=$(awk -v p="$2" '$3==p {print $1" "$2" "$4" "$5" "$6; exit}' "$1" 2>/dev/null) || return 1
    [ -n "$_me_ent" ] || return 1
    printf '%s\n' "$_me_ent"
}

# True when the manifest row for PATH names this install id and the object on
# disk is still the same bytes, mode and inode. Sets MANIFEST_OWNER to the
# recorded owner class.
manifest_record_matches() { # MANIFEST PATH INSTALL_ID
    _mio_m=$1 _mio_p=$2 _mio_iid=$3
    MANIFEST_OWNER=
    _mio_ent=$(manifest_entry "$_mio_m" "$_mio_p") || return 1
    _mio_sha=${_mio_ent%% *}; _mio_rest=${_mio_ent#* }
    _mio_mode=${_mio_rest%% *}; _mio_rest=${_mio_rest#* }
    _mio_id=${_mio_rest%% *}; _mio_rest=${_mio_rest#* }
    _mio_owner=${_mio_rest%% *}
    _mio_ident=${_mio_rest#* }
    [ "$_mio_id" = "$_mio_iid" ] || return 1
    regular "$_mio_p" || return 1
    [ "$(sha256_of "$_mio_p")" = "$_mio_sha" ] || return 1
    [ "$(file_mode "$_mio_p")" = "$_mio_mode" ] || return 1
    [ -n "$_mio_ident" ] || return 1
    [ "$(file_ident "$_mio_p")" = "$_mio_ident" ] || return 1
    MANIFEST_OWNER=$_mio_owner
    return 0
}

# True only when the row is a package object of this install and unchanged.
manifest_is_ours() { # MANIFEST PATH INSTALL_ID
    manifest_record_matches "$1" "$2" "$3" || return 1
    [ "$MANIFEST_OWNER" = package ]
}

# Validate an installed record as a whole. Every row must be exactly the six
# documented fields (sha256 mode path install_id owner_class dev:ino) with a
# well-formed value in each. A record with a missing field (the old five-field
# form), an extra field, an unknown owner class or a malformed identity is
# refused as a unit: uninstall must never stop a service or delete an object
# using a record it cannot read completely.
manifest_validate() { # FILE
    _mvl_file=$1
    [ -f "$_mvl_file" ] && [ ! -L "$_mvl_file" ] || return 1
    _mvl_ok=1
    _mvl_rows=0
    while IFS=' ' read -r _mvl_sum _mvl_mode _mvl_path _mvl_iid _mvl_owner _mvl_ident \
        || [ -n "${_mvl_sum:-}" ]; do
        [ -n "${_mvl_sum:-}${_mvl_mode:-}${_mvl_path:-}" ] || continue
        _mvl_rows=$((_mvl_rows + 1))
        case $_mvl_sum in ''|*[!0-9a-f]*) _mvl_ok=0; continue ;; esac
        [ "${#_mvl_sum}" -eq 64 ] || { _mvl_ok=0; continue; }
        case $_mvl_mode in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
            *) _mvl_ok=0; continue ;;
        esac
        case $_mvl_path in /*) ;; *) _mvl_ok=0; continue ;; esac
        case $_mvl_path in *..*) _mvl_ok=0; continue ;; esac
        case ${_mvl_iid:-} in
            unknown) ;;
            '')
                _mvl_ok=0; continue ;;
            *)
                case $_mvl_iid in *[!0-9a-f]*) _mvl_ok=0; continue ;; esac
                [ "${#_mvl_iid}" -eq 32 ] || { _mvl_ok=0; continue; }
                ;;
        esac
        case ${_mvl_owner:-} in
            package|adopted|operator) ;;
            *) _mvl_ok=0; continue ;;
        esac
        # A missing field leaves the identity empty; an extra field leaves it
        # with a space in it (read puts the remainder in the last variable).
        case ${_mvl_ident:-} in
            ''|:*|*:|*[!0-9:]*) _mvl_ok=0; continue ;;
        esac
    done < "$_mvl_file"
    [ "$_mvl_ok" = 1 ] && [ "$_mvl_rows" -gt 0 ]
}

regular() { # PATH
    [ -f "$1" ] && [ ! -L "$1" ]
}

absent() { # PATH
    [ ! -e "$1" ] && [ ! -L "$1" ]
}

private_dir() { # PATH
    [ -d "$1" ] && [ ! -L "$1" ] &&
        [ "$(file_mode "$1")" = 700 ] && [ "$(file_uid "$1")" = "$(id -u)" ]
}

valid_device() { # ID
    case $1 in
        ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;;
    esac
    [ "${#1}" -le 64 ]
}

valid_uint() { # VALUE MIN MAX
    case $1 in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 10 ] || return 1
    [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

valid_abs() { # VALUE
    case $1 in /*) return 0 ;; *) return 1 ;; esac
}

valid_unit_name() { # NAME
    case $1 in
        ''|[!A-Za-z0-9]*|*[!A-Za-z0-9@:_.-]*) return 1 ;;
    esac
    case $1 in *.service|*.timer|*.target|*.socket|*.path) return 0 ;; esac
    return 1
}

valid_unit_prefix() { # PREFIX
    case $1 in ''|[!a-z]*|*[!a-z0-9-]*) return 1 ;; esac
    [ "${#1}" -le 32 ]
}

# Copy SRC to DST at MODE (root owned) without ever overwriting different
# content. An identical existing file is accepted as installed.
publish_file() { # SRC DST MODE
    pf_src=$1
    pf_dst=$2
    pf_mode=$3
    if [ -e "$pf_dst" ] || [ -L "$pf_dst" ]; then
        regular "$pf_dst" || die "refusing to replace non-regular path: $pf_dst"
        cmp -s -- "$pf_src" "$pf_dst" ||
            die "refusing to replace different content: $pf_dst (use bin/upgrade.sh)"
        if [ "$(file_mode "$pf_dst")" != "$pf_mode" ]; then
            chmod "$pf_mode" -- "$pf_dst" || die "cannot set mode on $pf_dst"
        fi
        return 0
    fi
    pf_dir=${pf_dst%/*}
    [ -d "$pf_dir" ] && [ ! -L "$pf_dir" ] || die "missing directory: $pf_dir"
    pf_tmp=$(mktemp "$pf_dir/.publish.XXXXXXXX") || die "cannot stage $pf_dst"
    if ! cp -- "$pf_src" "$pf_tmp" || ! chmod "$pf_mode" "$pf_tmp" ||
        ! chown 0:0 "$pf_tmp" || ! mv -fT -- "$pf_tmp" "$pf_dst"; then
        rm -f -- "$pf_tmp"
        die "cannot publish $pf_dst"
    fi
    [ "$(sha256_of "$pf_dst")" = "$(sha256_of "$pf_src")" ] ||
        die "published file does not match its source: $pf_dst"
}

# Prove the objects captured by install.sh's adopt_capture_unit have not
# changed since the capture (CAS). The comparison covers the unit bytes, mode,
# owner, group, ACL and inode, plus the *complete* drop-in set (a drop-in that
# appeared or disappeared is a change too). SKIP_DROPIN_NAME is our own target
# when it is checked after we replaced it.
adopt_unit_unchanged() { # REC [SKIP_DROPIN_NAME]
    _auu_rec=$1
    _auu_skip=${2:-}
    _auu_unit=$(sed -n '1p' "$_auu_rec/unit.path" 2>/dev/null) || return 1
    [ -n "$_auu_unit" ] || return 1
    [ "$(sha256_of "$_auu_unit")" = "$(sed -n '1p' "$_auu_rec/unit.sha")" ] || return 1
    [ "$(file_mode "$_auu_unit")" = "$(sed -n '1p' "$_auu_rec/unit.mode")" ] || return 1
    [ "$(file_ident "$_auu_unit")" = "$(sed -n '1p' "$_auu_rec/unit.ident")" ] || return 1
    _auu_uid=$(sed -n '1p' "$_auu_rec/unit.uid" 2>/dev/null) || return 1
    [ -n "$_auu_uid" ] || return 1
    [ "$(file_uid "$_auu_unit")" = "$_auu_uid" ] || return 1
    _auu_gid=$(sed -n '1p' "$_auu_rec/unit.gid" 2>/dev/null) || return 1
    [ -n "$_auu_gid" ] || return 1
    [ "$(stat -c '%g' -- "$_auu_unit" 2>/dev/null)" = "$_auu_gid" ] || return 1
    _auu_acl=$(sed -n '1p' "$_auu_rec/unit.acl" 2>/dev/null) || return 1
    if [ -n "$_auu_acl" ] && [ "$_auu_acl" != acl=unavailable ]; then
        command -v getfacl >/dev/null 2>&1 || return 1
        getfacl -p -- "$_auu_unit" 2>/dev/null | cmp -s - "$_auu_rec/unit.acl" || return 1
    fi
    # The drop-in directory's *set* of files must be exactly what was captured
    # (minus the one name the caller explicitly skips).
    _auu_cur=$(mktemp "${TMPDIR:-/tmp}/.auu-cur.XXXXXXXX") || return 1
    _auu_want=$(mktemp "${TMPDIR:-/tmp}/.auu-want.XXXXXXXX") ||
        { rm -f -- "$_auu_cur"; return 1; }
    if [ -d "$XRAY_ADOPT_DROPIN_DIR" ] && [ ! -L "$XRAY_ADOPT_DROPIN_DIR" ]; then
        for _auu_f in "$XRAY_ADOPT_DROPIN_DIR"/*.conf; do
            [ -f "$_auu_f" ] && [ ! -L "$_auu_f" ] || continue
            _auu_n=${_auu_f##*/}
            [ -n "$_auu_skip" ] && [ "$_auu_n" = "$_auu_skip" ] && continue
            # Our own package drop-ins (takeover + geo assets) are not
            # operator files: they are package objects, not part of the
            # captured set and must never look like an operator change.
            [ "$_auu_n" = "${XRAY_ADOPT_DROPIN##*/}" ] && continue
            [ "$_auu_n" = "${XRAY_ASSET_DROPIN##*/}" ] && continue
            printf '%s\n' "$_auu_n" >> "$_auu_cur" || :
        done
    fi
    awk -v skip="$_auu_skip" -v a="${XRAY_ADOPT_DROPIN##*/}" \
        -v b="${XRAY_ASSET_DROPIN##*/}" \
        'NF>0 && $1!=skip && $1!=a && $1!=b {print $1}' \
        "$_auu_rec/dropins.list" > "$_auu_want" 2>/dev/null || :
    sort -o "$_auu_cur" "$_auu_cur" 2>/dev/null || :
    sort -o "$_auu_want" "$_auu_want" 2>/dev/null || :
    if ! cmp -s -- "$_auu_cur" "$_auu_want"; then
        rm -f -- "$_auu_cur" "$_auu_want"
        return 1
    fi
    rm -f -- "$_auu_cur" "$_auu_want"
    while read -r _auu_n _auu_sha _auu_mode _auu_ident || [ -n "$_auu_n" ]; do
        [ -n "$_auu_n" ] || continue
        [ -n "$_auu_skip" ] && [ "$_auu_n" = "$_auu_skip" ] && continue
        _auu_f=$XRAY_ADOPT_DROPIN_DIR/$_auu_n
        [ -f "$_auu_f" ] && [ ! -L "$_auu_f" ] || return 1
        [ "$(sha256_of "$_auu_f")" = "$_auu_sha" ] || return 1
        [ "$(file_mode "$_auu_f")" = "$_auu_mode" ] || return 1
        [ "$(file_ident "$_auu_f")" = "$_auu_ident" ] || return 1
    done < "$_auu_rec/dropins.list"
    return 0
}

# Newest adopt record whose unit.path names UNIT_PATH.
adopt_find_record() { # UNIT_PATH -> prints record dir or nothing
    _afr_unit=$1
    _afr_found=
    for _afr_d in "$ADOPT_DIR"/*; do
        [ -d "$_afr_d" ] && [ ! -L "$_afr_d" ] || continue
        [ -f "$_afr_d/unit.path" ] || continue
        [ "$(sed -n '1p' "$_afr_d/unit.path" 2>/dev/null)" = "$_afr_unit" ] || continue
        _afr_found=$_afr_d
    done
    [ -n "$_afr_found" ] || return 1
    printf '%s\n' "$_afr_found"
}

# Undo a takeover: put back our target drop-in (or remove it), restore the
# recorded service state, then verify unit, drop-ins and state. Returns 0 only
# when every step could be proven; the record is kept either way.
adopt_restore_unit() { # REC
    _aru_rec=$1
    _aru_ok=1
    _aru_unit=$(sed -n '1p' "$_aru_rec/unit.path" 2>/dev/null) || _aru_unit=
    [ -n "$_aru_unit" ] || {
        note "unknown: adopt record has no unit path: $_aru_rec"
        return 1
    }
    if [ -f "$_aru_rec/ours.sha" ] && { [ -e "$XRAY_ADOPT_DROPIN" ] || [ -L "$XRAY_ADOPT_DROPIN" ]; }; then
        if [ "$(sha256_of "$XRAY_ADOPT_DROPIN" 2>/dev/null)" = "$(sed -n '1p' "$_aru_rec/ours.sha")" ]; then
            if [ -f "$_aru_rec/dropins/${XRAY_ADOPT_DROPIN##*/}" ]; then
                cp -p -- "$_aru_rec/dropins/${XRAY_ADOPT_DROPIN##*/}" "$XRAY_ADOPT_DROPIN" ||
                    _aru_ok=0
            else
                rm -f -- "$XRAY_ADOPT_DROPIN" || _aru_ok=0
            fi
        else
            note "unknown: adopt drop-in changed since install: $XRAY_ADOPT_DROPIN"
            _aru_ok=0
        fi
    elif { [ -e "$XRAY_ADOPT_DROPIN" ] || [ -L "$XRAY_ADOPT_DROPIN" ]; } &&
        [ ! -f "$_aru_rec/ours.sha" ]; then
        note "unknown: unrecorded adopt drop-in present: $XRAY_ADOPT_DROPIN"
        _aru_ok=0
    fi
    pm_run_hook "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload >/dev/null 2>&1 || :
    _aru_act=$(sed -n '1p' "$_aru_rec/active" 2>/dev/null) || _aru_act=unknown
    case $_aru_act in
        active)
            pm_run_hook "$TIMEOUT_BIN" -k 10s 90s "$SYSTEMCTL_BIN" restart "$XRAY_UNIT" >/dev/null 2>&1 ||
                _aru_ok=0
            ;;
        inactive)
            pm_run_hook "$TIMEOUT_BIN" -k 10s 90s "$SYSTEMCTL_BIN" stop "$XRAY_UNIT" >/dev/null 2>&1 ||
                _aru_ok=0
            ;;
        *) note "unknown: recorded active state was unreadable; left the service as it is" ;;
    esac
    # Our own drop-in is only "expected" when the capture already had a file
    # with that name (then it was restored and must match); a file we created
    # is skipped, because it is precisely what this restore removes.
    _aru_skip=
    if [ -f "$_aru_rec/dropins.list" ] &&
        ! awk -v n="${XRAY_ADOPT_DROPIN##*/}" '$1==n {found=1} END{exit !found}' \
            "$_aru_rec/dropins.list"; then
        _aru_skip=${XRAY_ADOPT_DROPIN##*/}
    fi
    adopt_unit_unchanged "$_aru_rec" "$_aru_skip" || {
        note "unknown: adopted unit objects changed; evidence kept in $_aru_rec"
        _aru_ok=0
    }
    _aru_rc=0
    if pm_run_hook "$TIMEOUT_BIN" -k 5s 20s "$SYSTEMCTL_BIN" is-active --quiet "$XRAY_UNIT"; then
        _aru_now=active
    else
        _aru_rc=$?
        case $_aru_rc in
            3) _aru_now=inactive ;;
            *)
                _aru_now=unknown
                note "unknown: is-active query failed (rc=$_aru_rc); service state unproven"
                _aru_ok=0
                ;;
        esac
    fi
    case $_aru_act in
        active|inactive) [ "$_aru_now" = "$_aru_act" ] || {
            note "unknown: service is $_aru_now, record says $_aru_act"
            _aru_ok=0
        } ;;
    esac
    _aru_en=$(pm_run_hook "$TIMEOUT_BIN" -k 5s 20s "$SYSTEMCTL_BIN" is-enabled "$XRAY_UNIT" 2>/dev/null) || _aru_en=
    _aru_en_rec=$(sed -n '1p' "$_aru_rec/enabled" 2>/dev/null) || _aru_en_rec=unknown
    if [ "$_aru_en_rec" != unknown ] && [ "$_aru_en" != "$_aru_en_rec" ]; then
        note "unknown: service enabled state is ${_aru_en:-empty}, record says $_aru_en_rec"
        _aru_ok=0
    fi
    [ "$_aru_ok" = 1 ] || note "unknown: adopt restore not fully proven; evidence kept in $_aru_rec"
    [ "$_aru_ok" = 1 ]
}

# Render DST from template SRC at MODE, replacing an existing rendered file only
# when REPLACE is yes and the current bytes are not the operator's own edit.
# Used for systemd units and the logrotate fragment, which are derived artifacts.
publish_rendered() { # SRC DST MODE REPLACE
    pr_src=$1
    pr_dst=$2
    pr_mode=$3
    pr_replace=$4
    pr_dir=${pr_dst%/*}
    [ -d "$pr_dir" ] && [ ! -L "$pr_dir" ] || die "missing directory: $pr_dir"
    pr_tmp=$(mktemp "$pr_dir/.render.XXXXXXXX") || die "cannot stage $pr_dst"
    if ! conf_render "$pr_src" "$pr_tmp"; then
        rm -f -- "$pr_tmp"
        die "cannot render $pr_src"
    fi
    if [ -e "$pr_dst" ] || [ -L "$pr_dst" ]; then
        regular "$pr_dst" || { rm -f -- "$pr_tmp"; die "refusing non-regular path: $pr_dst"; }
        if cmp -s -- "$pr_tmp" "$pr_dst"; then
            rm -f -- "$pr_tmp"
            [ "$(file_mode "$pr_dst")" = "$pr_mode" ] || chmod "$pr_mode" -- "$pr_dst"
            return 0
        fi
        [ "$pr_replace" = yes ] || { rm -f -- "$pr_tmp"; die "rendered $pr_dst differs; remove it or re-run install.sh --update-units"; }
    fi
    if ! chmod "$pr_mode" "$pr_tmp" || ! chown 0:0 "$pr_tmp" ||
        ! mv -fT -- "$pr_tmp" "$pr_dst"; then
        rm -f -- "$pr_tmp"
        die "cannot publish $pr_dst"
    fi
}

# Read one field from a state file holding NAME=value lines.
state_field() { # FILE NAME
    sf_val=$(sed -n "s/^$2=//p" "$1" 2>/dev/null | sed -n '1p') || sf_val=
    [ -n "$sf_val" ] || return 1
    printf '%s\n' "$sf_val"
}

# Verifies every "sha256 mode path" line of MANIFEST against a source tree.
# A missing file, a modified file or a wrong mode is a refusal: the bundle is
# never partially trusted.
manifest_verify() { # ROOT MANIFEST
    mvf_root=$1
    mvf_man=$2
    regular "$mvf_man" || die "missing manifest: $mvf_man"
    mvf_count=0
    while IFS= read -r mvf_line || [ -n "$mvf_line" ]; do
        case $mvf_line in ''|'#'*) continue ;; esac
        mvf_sum=${mvf_line%% *}
        mvf_rest=${mvf_line#* }
        mvf_mode=${mvf_rest%% *}
        mvf_rel=${mvf_rest#* }
        case $mvf_sum in [0-9a-f]*) ;; *) die "malformed manifest digest: $mvf_line" ;; esac
        [ "${#mvf_sum}" -eq 64 ] || die "malformed manifest digest: $mvf_rel"
        case $mvf_mode in
            [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) ;;
            *) die "malformed manifest mode: $mvf_rel" ;;
        esac
        case $mvf_rel in
            ''|/*|*' '*) die "malformed manifest path: $mvf_rel" ;;
            *..*) die "malformed manifest path: $mvf_rel" ;;
        esac
        regular "$mvf_root/$mvf_rel" || die "manifest entry missing or not regular: $mvf_rel"
        [ "$(sha256_of "$mvf_root/$mvf_rel")" = "$mvf_sum" ] || die "checksum mismatch: $mvf_rel"
        [ "$(file_mode "$mvf_root/$mvf_rel")" = "$mvf_mode" ] ||
            die "mode mismatch: $mvf_rel (expected $mvf_mode)"
        mvf_count=$((mvf_count + 1))
    done < "$mvf_man"
    [ "$mvf_count" -gt 0 ] || die "empty manifest: $mvf_man"
}

# Refuses a payload containing a file the manifest does not list. Only the
# manifest itself and config/package.conf are expected exceptions.
manifest_extra_check() { # ROOT MANIFEST
    mec_root=$1
    mec_man=$2
    mec_list=$(mktemp) || die 'cannot stage manifest list'
    awk '{ if ($1 !~ /^#/) { sub(/^[^ ]+ [^ ]+ /, ""); print } }' "$mec_man" > "$mec_list" ||
        { rm -f -- "$mec_list"; die 'cannot read manifest'; }
    mec_bad=0
    for mec_dir in bin lib core schema platform docs config; do
        [ -d "$mec_root/$mec_dir" ] || continue
        while IFS= read -r mec_file; do
            mec_rel=${mec_file#"$mec_root"/}
            [ "$mec_rel" = config/package.conf ] && continue
            grep -Fqx -- "$mec_rel" "$mec_list" || {
                printf 'proxy-package: file not in manifest: %s\n' "$mec_rel" >&2
                mec_bad=1
            }
        done <<EOF
$(find "$mec_root/$mec_dir" \( -type f -o -type l \) -print 2>/dev/null)
EOF
    done
    rm -f -- "$mec_list"
    [ "$mec_bad" = 0 ] || die 'payload contains files the manifest does not list'
}

# True when rendering SRC would not reproduce DST exactly.
render_differs() { # SRC DST
    rd_tmp=$(mktemp) || return 1
    if ! conf_render "$1" "$rd_tmp"; then
        rm -f -- "$rd_tmp"
        return 1
    fi
    if [ -f "$2" ] && [ ! -L "$2" ] && cmp -s -- "$rd_tmp" "$2"; then
        rm -f -- "$rd_tmp"
        return 1
    fi
    rm -f -- "$rd_tmp"
    return 0
}

# Appends "sha256 mode path" for PATH to the manifest file OUT.
manifest_write_entry() { # OUT PATH
    mwe_sum=$(sha256_of "$2") || return 1
    mwe_mode=$(file_mode "$2") || return 1
    printf '%s %s %s\n' "$mwe_sum" "$mwe_mode" "$2" >> "$1"
}
