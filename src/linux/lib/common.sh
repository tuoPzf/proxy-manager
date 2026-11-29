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

require_root() {
    [ "$(id -u)" = 0 ] || die 'this entry point requires root'
}

have_bin() { # PATH
    [ -n "$1" ] && [ -f "$1" ] && [ ! -L "$1" ] && [ -x "$1" ]
}

file_mode() { stat -c '%a' -- "$1" 2>/dev/null; }
file_uid() { stat -c '%u' -- "$1" 2>/dev/null; }
sha256_of() { # PATH -> digest only
    s256=$(sha256sum < "$1" 2>/dev/null) || return 1
    printf '%s\n' "${s256%% *}"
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
