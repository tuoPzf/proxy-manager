#!/system/bin/sh
# Shared helpers for the Android package entry points (bin/*.sh and
# platform/android/*.sh). Sourced only, never executed. It contains functions
# only: every path, port and limit comes from lib/paths.sh.
#
# v1.1 stage B: the old runtime gates (durable pending marker, old transaction
# directory, pause markers) are gone. The transaction engine decides what may
# run; this file only holds file/identity helpers shared by install, uninstall,
# upgrade and the platform hooks.

umask 077

bb() { "$BUSYBOX_BIN" "$@"; }
die() { printf 'proxy-package: %s\n' "$*" >&2; exit "${DIE_STATUS:-1}"; }
note() { printf 'proxy-package: %s\n' "$*" >&2; }
log() { printf '%s proxy-package: %s\n' "$(bb date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }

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
# kept and resolved against the link target, so "/x/alias/data/adb" with
# alias -> / resolves to /data/adb and not to /. A dangling link is followed
# too (its target string is read, the missing tail is kept). Returns non-zero -
# never the input - when a link target cannot be read, the hop budget is
# exhausted, or a component cannot be inspected (a permission-denied parent or
# a non-directory in the middle); the callers treat that as a refusal. Used to
# compare a requested install root or gray prefix with the roots already in
# play; nothing here creates a path.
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
            if [ -n "${BUSYBOX_BIN:-}" ] && [ -x "${BUSYBOX_BIN:-}" ]; then
                _rp_tgt=$("$BUSYBOX_BIN" readlink -- "$_rp_next" 2>/dev/null) || return 1
            else
                _rp_tgt=$(readlink -- "$_rp_next" 2>/dev/null) || return 1
            fi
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

file_mode() { bb stat -c '%a' -- "$1" 2>/dev/null; }
file_uid() { bb stat -c '%u' -- "$1" 2>/dev/null; }
file_gid() { bb stat -c '%g' -- "$1" 2>/dev/null; }
file_mode_uid() { bb stat -c '%a:%u' -- "$1" 2>/dev/null; }
file_ident() { bb stat -c '%d:%i' -- "$1" 2>/dev/null; }
sha256_of() { # PATH -> digest only
    s256=$(bb sha256sum < "$1" 2>/dev/null) || return 1
    printf '%s\n' "${s256%% *}"
}

regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
absent() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
private_dir() { [ -d "$1" ] && [ ! -L "$1" ] && [ "$(file_mode_uid "$1")" = '700:0' ]; }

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

valid_port() { # VALUE
    valid_uint "$1" 1 65535
}

valid_abs() { case $1 in /*) return 0 ;; *) return 1 ;; esac; }

# Copies SRC to DST at MODE, root owned, and never replaces different content.
publish_file() { # SRC DST MODE
    pf_src=$1
    pf_dst=$2
    pf_mode=$3
    pf_dir=${pf_dst%/*}
    [ -d "$pf_dir" ] && [ ! -L "$pf_dir" ] || die "missing directory: $pf_dir"
    if [ -e "$pf_dst" ] || [ -L "$pf_dst" ]; then
        regular "$pf_dst" || die "refusing to replace non-regular path: $pf_dst"
        bb cmp -s -- "$pf_src" "$pf_dst" ||
            die "refusing to replace different content: $pf_dst (use upgrade.sh)"
        [ "$(file_mode "$pf_dst")" = "$pf_mode" ] || bb chmod "$pf_mode" -- "$pf_dst" ||
            die "cannot set mode on $pf_dst"
        return 0
    fi
    pf_tmp=$(bb mktemp "$pf_dir/.publish.XXXXXXXX") || die "cannot stage $pf_dst"
    if ! bb cp -- "$pf_src" "$pf_tmp" || ! bb chmod "$pf_mode" "$pf_tmp" ||
        ! bb chown 0:0 "$pf_tmp" || ! bb mv -fT -- "$pf_tmp" "$pf_dst"; then
        bb rm -f -- "$pf_tmp"
        die "cannot publish $pf_dst"
    fi
    [ "$(sha256_of "$pf_dst")" = "$(sha256_of "$pf_src")" ] ||
        die "published file does not match its source: $pf_dst"
}

# Manifest entries are "sha256 mode relative-path", one per line.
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

manifest_extra_check() { # ROOT MANIFEST
    mec_root=$1
    mec_man=$2
    mec_list=$(bb mktemp) || die 'cannot stage manifest list'
    bb awk '{ if ($1 !~ /^#/) { sub(/^[^ ]+ [^ ]+ /, ""); print } }' "$mec_man" > "$mec_list" ||
        { bb rm -f -- "$mec_list"; die 'cannot read manifest'; }
    mec_bad=0
    for mec_dir in bin lib core contract schema platform docs config; do
        [ -d "$mec_root/$mec_dir" ] || continue
        while IFS= read -r mec_file; do
            mec_rel=${mec_file#"$mec_root"/}
            case $mec_rel in
                config/android.conf) continue ;;
            esac
            bb grep -Fqx -- "$mec_rel" "$mec_list" || {
                printf 'proxy-package: file not in manifest: %s\n' "$mec_rel" >&2
                mec_bad=1
            }
        done <<EOF
$(bb find "$mec_root/$mec_dir" \( -type f -o -type l \) -print 2>/dev/null)
EOF
    done
    bb rm -f -- "$mec_list"
    [ "$mec_bad" = 0 ] || die 'payload contains files the manifest does not list'
}

manifest_write_entry() { # OUT PATH -- "sha mode path" (upgrade backups)
    mwe_sum=$(sha256_of "$2") || return 1
    mwe_mode=$(file_mode "$2") || return 1
    printf '%s %s %s\n' "$mwe_sum" "$mwe_mode" "$2" >> "$1"
}

# Validate an installed record as a whole. Every row must be exactly the six
# documented fields (sha256 mode path install_id owner_class dev:ino) with a
# well-formed value in each. A record with a missing field (the old five-field
# form), an extra field, an unknown owner class or a malformed identity is
# refused as a unit: upgrade/uninstall must never rewrite or delete using a
# record it cannot read completely.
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

# One installed-manifest row: "sha mode path install_id owner_class dev:ino".
# Prints "sha mode install_id owner_class dev:ino" (path omitted) for PATH.
manifest_entry() { # MANIFEST PATH
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    _me_ent=$(bb awk -v p="$2" '$3==p {print $1" "$2" "$4" "$5" "$6; exit}' "$1" 2>/dev/null) || return 1
    [ -n "$_me_ent" ] || return 1
    printf '%s\n' "$_me_ent"
}

# True when the manifest row for PATH names this install id and the object on
# disk is still the same bytes, mode and inode. Sets MANIFEST_OWNER.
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

manifest_is_ours() { # MANIFEST PATH INSTALL_ID
    manifest_record_matches "$1" "$2" "$3" || return 1
    [ "$MANIFEST_OWNER" = package ]
}

# Copy an operator object aside before adopting it. Prints the backup path.
adopt_backup() { # SOURCE NAME
    _ab_ts=$(bb date -u +%Y%m%dT%H%M%SZ) || return 1
    _ab_dir=$(bb mktemp -d "$ADOPT_DIR/$_ab_ts.XXXXXXXX") || return 1
    bb chmod 700 -- "$_ab_dir" || return 1
    _ab_dst=$_ab_dir/$2
    bb cp -p -- "$1" "$_ab_dst" || return 1
    [ "$(sha256_of "$_ab_dst")" = "$(sha256_of "$1")" ] || return 1
    printf '%s\n' "$_ab_dst"
}

# --- process identity -------------------------------------------------------

proc_pid() { # PIDFILE
    regular "$1" || return 1
    p=$(bb cat -- "$1") || return 1
    case $p in ''|0*|*[!0-9]*) return 1 ;; esac
    [ "${#p}" -le 9 ] && [ "$p" -gt 1 ] || return 1
    printf '%s\n' "$p"
}

proc_start() { # PID
    bb awk '{sub(/^.*\) /, ""); if (NF>=20 && $1 !~ /^[ZXx]$/ && $20 ~ /^[0-9]+$/) print $20}' \
        "/proc/$1/stat" 2>/dev/null
}

boot_id() {
    [ -r /proc/sys/kernel/random/boot_id ] || return 1
    bi_boot=$(bb sed -n '1{s/[^0-9a-fA-F-]//g;p;}' /proc/sys/kernel/random/boot_id 2>/dev/null) || return 1
    case $bi_boot in ''|*[!0-9a-fA-F-]*) return 1 ;; esac
    printf '%s\n' "$bi_boot"
}
