#!/bin/sh
# State layout and atomic record helpers (design v6 section 2.1).
#
# state/
#   install-id                       random 32 hex, created once
#   installed                        {"gen":"...","at":"..."} after first commit
#   applied.json last-good.json active
#   generations/<gen>/{config.json(0400),meta.json}
#   pending.json claim.json
#   receipts/<attempt>.json receipt-latest.json attempts.log
#   barriers/<attempt> quarantine/<attempt>/ freeze attention diagnostics/
#   adopt/<ts>/ work-<attempt>/ apply.lock   (a locked file, not a directory)
#   sync-mode                        the device's flush mode: file|global
#
# ``apply.lock`` and ``sync-mode`` are install/init objects: ``pm_state_init``
# creates and verifies them (``pm_state_ensure_lock``), and no transaction ever
# creates the lock file - a frozen device must stay unwritten.
#
# Every record is written with tmp+rename in the same directory, so a reader can
# never observe a half-written file. Each write is flushed (file, then parent
# directory) and a failed flush is reported as a failed write: reporting "ok"
# for a record that may not survive a power cut is exactly the failure mode the
# audit forbids. Values are plain token strings; no shell value is ever
# evaluated as code.
#
# Path handling (v7 item 8): every controlled root is resolved component by
# component with lstat. A symlink anywhere on the path is refused, and the root
# itself must be owned by the caller (unless PM_ALLOW_NONROOT=1) before it is
# chmod-ed. Validation always happens before chmod.

# Flush one path (file or directory) and report the truth.
#
# ``sync FILE`` is coreutils and BusyBox both accept it, but a platform that
# does not may only be handled as a *global* sync, and only when that capability
# was established up front and recorded :
#
#   file     sync takes a path operand (default when nothing is configured)
#   global   the platform rejects path operands; use sync(1)
#
# Where the mode comes from: the
# *device* decides, from a fixed configuration file. It is always
# ``<state>/sync-mode`` - no environment variable and no caller argument can
# redirect it, so a controller can never inject or override the device's flush
# mode. Its first line must be exactly ``file`` or ``global``; a missing file
# means the documented default ``file``, and any other content is fail-closed:
# the write reports failure instead of silently downgrading to a whole-system
# sync.
pm_sync_config_file() { # [STATE]
    _pscf_state=${1:-${PM_STATE_ROOT:-}}
    [ -n "$_pscf_state" ] || return 1
    printf '%s/sync-mode\n' "$_pscf_state"
}

pm_sync_mode() { # [STATE] -> file|global, rc=1 when the configuration is invalid
    _psm_file=$(pm_sync_config_file "${1:-}") || { printf 'file\n'; return 0; }
    if [ ! -e "$_psm_file" ] && [ ! -L "$_psm_file" ]; then
        printf 'file\n'
        return 0
    fi
    [ -f "$_psm_file" ] && [ ! -L "$_psm_file" ] || return 1
    _psm_saved=$(sed -n '1p' "$_psm_file" 2>/dev/null) || return 1
    case $_psm_saved in
        file|global) printf '%s\n' "$_psm_saved"; return 0 ;;
    esac
    return 1
}

pm_state_sync_path() { # PATH
    [ -n "${1:-}" ] || return 1
    _pssp_mode=$(pm_sync_mode) || return 1
    case $_pssp_mode in
        global) sync >/dev/null 2>&1 ;;
        *) sync -- "$1" >/dev/null 2>&1 ;;
    esac
}

# Runtime probe breadcrumb (gray audit). ``PM_SYNC_PROBE_LOG``, when set to a
# non-empty absolute path, receives exactly one appended line per *decided*
# probe:
#
#   <UTC> root=<root the probe wrote under> mode=<file|global>
#
# It records where the probe actually staged its file, so the audit can compare
# the claim with the filesystem after the fact. The file belongs to the caller:
# this function never creates its directory, never truncates it, never changes
# its mode, and writes nothing but a timestamp, that root and the verdict - no
# URL, node key, config bytes or other value that could carry a credential.
# The append is one O_APPEND write, so concurrent probes interleave whole lines.
# A breadcrumb that cannot be written is a warning on stderr and nothing else:
# the probe's verdict must never depend on an audit trail. Unset (the default)
# is a no-op, so the probe behaves exactly as before.
pm_sync_probe_log() { # ROOT MODE
    _psl_log=${PM_SYNC_PROBE_LOG:-}
    [ -n "$_psl_log" ] || return 0
    _psl_root=${1:-}
    _psl_mode=${2:-}
    case $_psl_mode in
        file|global) ;;
        *) return 0 ;;
    esac
    case $_psl_log in
        /*) ;;
        *)
            printf 'pm_sync_probe: PM_SYNC_PROBE_LOG is not absolute, not logging\n' >&2
            return 0
            ;;
    esac
    # Append to an existing object only when it is a plain file: a symlink, a
    # fifo or a device is somebody else's object and appending may block or
    # follow the link out of the caller's directory.
    if [ -e "$_psl_log" ] || [ -L "$_psl_log" ]; then
        if [ -L "$_psl_log" ] || [ ! -f "$_psl_log" ]; then
            printf 'pm_sync_probe: probe log is not a regular file: %s\n' \
                "$_psl_log" >&2
            return 0
        fi
    fi
    _psl_now=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || _psl_now=
    if [ -z "$_psl_now" ]; then
        printf 'pm_sync_probe: no UTC time, not logging to %s\n' "$_psl_log" >&2
        return 0
    fi
    # The group's redirection hides the shell's own "cannot create" message
    # (dash, ash and mksh all report it before ``2>/dev/null`` could apply to a
    # bare command) while still reporting the failure afterwards.
    { printf '%s root=%s mode=%s\n' "$_psl_now" "$_psl_root" "$_psl_mode" \
        >> "$_psl_log"; } 2>/dev/null
    _psl_rc=$?
    if [ "$_psl_rc" -ne 0 ]; then
        printf 'pm_sync_probe: cannot append to probe log: %s\n' "$_psl_log" >&2
    fi
    return 0
}

# Install-time probe. Prints ``file`` or ``global`` and returns 0 when the
# platform's behaviour is decided, 1 when it cannot be (in which case the caller
# keeps the fail-closed default). A global sync is only ever selected when the
# path-operand form fails AND the platform's rejection looks like an option
# error AND the global form works; a real I/O failure decides nothing.
#
# The probe has to create a throwaway file, so it only ever writes into an
# explicit scratch directory: the first argument, else ``$PM_TMPROOT``, else
# ``$TMPDIR``. There is deliberately no fallback to the install root or the
# state directory: those belong to the operator, and a predictable probe name
# there could replace an existing object (gray audit). With no scratch
# directory at all the probe refuses instead of guessing.
#
# Inside that root a private ``mktemp -d`` subdirectory is used, so two probes
# (or two installs) never share a name, and the whole subdirectory is removed
# on every exit path - failed flush, failed global sync, or unproven verdict.
#
# Reading the staging location from outside is what ``PM_SYNC_PROBE_LOG`` is
# for (see ``pm_sync_probe_log``); it only observes a decided probe and can
# never change the verdict, fail the probe, or create anything else.
pm_sync_probe() { # [DIR]
    _psp_root=${1:-}
    if [ -z "$_psp_root" ]; then
        _psp_root=${PM_TMPROOT:-}
        [ -n "$_psp_root" ] || _psp_root=${TMPDIR:-}
    fi
    [ -n "$_psp_root" ] || return 1
    [ -d "$_psp_root" ] || return 1
    _psp_work=$(mktemp -d "${_psp_root%/}/.sync-probe.XXXXXXXX" 2>/dev/null) || return 1
    if [ -z "$_psp_work" ] || [ ! -d "$_psp_work" ]; then
        [ -z "$_psp_work" ] || rm -rf -- "$_psp_work" 2>/dev/null || :
        return 1
    fi
    _psp_file=$_psp_work/probe
    # The breadcrumb names the directory the file was really staged in: the
    # work directory's parent, with ``/`` for a root that has no parent part.
    _psp_log_root=${_psp_work%/*}
    [ -n "$_psp_log_root" ] || _psp_log_root=/
    if ! : > "$_psp_file" 2>/dev/null; then
        rm -rf -- "$_psp_work" 2>/dev/null || :
        return 1
    fi
    if sync -- "$_psp_file" >/dev/null 2>"$_psp_work/stderr"; then
        rm -rf -- "$_psp_work" 2>/dev/null || :
        pm_sync_probe_log "$_psp_log_root" file
        printf 'file\n'
        return 0
    fi
    _psp_err=$(cat -- "$_psp_work/stderr" 2>/dev/null) || _psp_err=
    _psp_msg=$(printf '%s\n' "$_psp_err" | tr 'A-Z' 'a-z')
    # Only a *usage* / *option* / *operand-count* rejection proves the platform
    # does not accept a path operand. I/O-class errors - "invalid argument",
    # "not supported", "input/output error", EACCES, EROFS - are real failures,
    # not a capability answer: treating them as "use global sync" would report
    # success for a record that never reached the medium. Requiring a
    # working global sync below keeps the fail-closed posture.
    case $_psp_msg in
        *usage*|*unrecognized*option*|*unknown*option*|*illegal*option*|\
        *invalid*option*|*extra*operand*|*too*many*arguments*|\
        *does*not*accept*operand*)
            if sync >/dev/null 2>&1; then
                rm -rf -- "$_psp_work" 2>/dev/null || :
                pm_sync_probe_log "$_psp_log_root" global
                printf 'global\n'
                return 0
            fi
            ;;
    esac
    rm -rf -- "$_psp_work" 2>/dev/null || :
    return 1
}

# Reject ``..`` and symlinks on every existing component of PATH.
pm_path_safe() { # PATH
    _pps=$1
    [ -n "$_pps" ] || return 1
    case $_pps in /*) ;; *) _pps=$PWD/$_pps ;; esac
    _pps_rest=${_pps#/}
    _pps_cur=
    while [ -n "$_pps_rest" ]; do
        _pps_comp=${_pps_rest%%/*}
        case $_pps_rest in */*) _pps_rest=${_pps_rest#*/} ;; *) _pps_rest= ;; esac
        case $_pps_comp in '') continue ;; esac
        [ "$_pps_comp" = .. ] && return 1
        [ "$_pps_comp" = . ] && continue
        _pps_cur=$_pps_cur/$_pps_comp
        [ -L "$_pps_cur" ] && return 1
        if [ ! -e "$_pps_cur" ]; then
            # The rest of the path does not exist yet: nothing left to inspect.
            return 0
        fi
        if [ ! -d "$_pps_cur" ]; then
            [ -z "$_pps_rest" ] && return 0
            return 1
        fi
    done
    return 0
}

# Resolve a controlled root without ever following a symlink that the caller
# put on the path . The *raw* path is walked component by
# component with lstat semantics (``pm_path_safe``); only then is it resolved
# with ``cd -P`` and the identity (dev:ino) compared with the raw object, so a
# path that resolves to a different directory than the one inspected is
# refused. Nothing is ever chmod-ed here: validation strictly precedes any
# permission change by the caller. Prints the resolved path.
pm_path_resolve() { # PATH
    _prr_raw=${1:-}
    [ -n "$_prr_raw" ] || return 1
    case $_prr_raw in *..*) return 1 ;; esac
    pm_path_safe "$_prr_raw" || return 1
    case $_prr_raw in /*) _prr_abs=$_prr_raw ;; *) _prr_abs=$PWD/$_prr_raw ;; esac
    [ -d "$_prr_abs" ] && [ ! -L "$_prr_abs" ] || return 1
    _prr_ident_raw=$(stat -c '%d:%i' -- "$_prr_abs" 2>/dev/null) || return 1
    _prr_res=$(CDPATH= cd -P -- "$_prr_abs" 2>/dev/null && pwd) || return 1
    [ -n "$_prr_res" ] || return 1
    _prr_ident_res=$(stat -c '%d:%i' -- "$_prr_res" 2>/dev/null) || return 1
    [ "$_prr_ident_raw" = "$_prr_ident_res" ] || return 1
    pm_path_safe "$_prr_res" || return 1
    printf '%s\n' "$_prr_res"
}

# Validate a controlled root, then - and only then - tighten its mode.
pm_path_secure() { # DIR [MODE]
    _psec=$1
    _psec_want=${2:-700}
    [ -n "$_psec" ] || return 1
    [ -d "$_psec" ] || return 1
    [ -L "$_psec" ] && return 1
    pm_path_safe "$_psec" || return 1
    _psec_uid=$(stat -c '%u' -- "$_psec" 2>/dev/null) || return 1
    if [ "${PM_ALLOW_NONROOT:-0}" != 1 ]; then
        [ "$_psec_uid" = "$(id -u)" ] || return 1
    fi
    _psec_mode=$(stat -c '%a' -- "$_psec" 2>/dev/null) || return 1
    case $_psec_mode in
        "$_psec_want"|0"$_psec_want") ;;
        *)
            chmod "$_psec_want" -- "$_psec" 2>/dev/null || return 1
            ;;
    esac
    _psec_mode=$(stat -c '%a' -- "$_psec" 2>/dev/null) || return 1
    case $_psec_mode in
        "$_psec_want"|0"$_psec_want") return 0 ;;
    esac
    return 1
}

pm_state_write_atomic() { # TARGET CONTENT_FILE
    _psa_target=$1
    _psa_src=$2
    [ -f "$_psa_src" ] && [ ! -L "$_psa_src" ] || return 1
    _psa_dir=${_psa_target%/*}
    [ -d "$_psa_dir" ] && [ ! -L "$_psa_dir" ] || return 1
    _psa_tmp=$_psa_dir/.tmp-${_psa_target##*/}-$$
    cat -- "$_psa_src" > "$_psa_tmp" || { rm -f -- "$_psa_tmp"; return 1; }
    pm_state_sync_path "$_psa_tmp" || { rm -f -- "$_psa_tmp"; return 1; }
    mv -f -- "$_psa_tmp" "$_psa_target" || { rm -f -- "$_psa_tmp"; return 1; }
    pm_state_sync_path "$_psa_dir" || return 1
    return 0
}

pm_state_write_text() { # TARGET VALUE
    _pst_target=$1
    _pst_dir=${_pst_target%/*}
    [ -d "$_pst_dir" ] && [ ! -L "$_pst_dir" ] || return 1
    _pst_tmp=$_pst_dir/.tmp-${_pst_target##*/}-$$
    printf '%s\n' "$2" > "$_pst_tmp" || { rm -f -- "$_pst_tmp"; return 1; }
    pm_state_sync_path "$_pst_tmp" || { rm -f -- "$_pst_tmp"; return 1; }
    mv -f -- "$_pst_tmp" "$_pst_target" || { rm -f -- "$_pst_tmp"; return 1; }
    pm_state_sync_path "$_pst_dir" || return 1
    return 0
}

# Never-overwrite create. Used for immutable records (receipts).
# Returns 0 created, 3 target already exists, 1 any other failure.
# Nothing that already exists is ever removed: losing a race must not delete
# the winner's record.
#
# A hard link is the only mechanism that both creates atomically and can never
# clobber a winner. Where hard links are unavailable the write fails closed
# : the ``set -C`` redirect is not a substitute - it writes into
# the target name itself, so a partial write would leave a half record at a name
# that must only ever hold a complete one.
pm_state_link_new() { # SRC TARGET
    _pln_src=$1
    _pln_target=$2
    [ -f "$_pln_src" ] && [ ! -L "$_pln_src" ] || return 1
    if [ -e "$_pln_target" ] || [ -L "$_pln_target" ]; then return 3; fi
    if ln -- "$_pln_src" "$_pln_target" 2>/dev/null; then
        # Verify the link really names our bytes; a filesystem that silently
        # copies (or a racing rename) is not a successful create.
        [ -f "$_pln_target" ] && [ ! -L "$_pln_target" ] || return 1
        _pln_a=$(stat -c '%d:%i' -- "$_pln_src" 2>/dev/null) || _pln_a=
        _pln_b=$(stat -c '%d:%i' -- "$_pln_target" 2>/dev/null) || _pln_b=
        [ -n "$_pln_a" ] && [ "$_pln_a" = "$_pln_b" ] && return 0
        return 1
    fi
    if [ -e "$_pln_target" ] || [ -L "$_pln_target" ]; then
        return 3
    fi
    return 1
}

pm_state_init() { # STATE
    _psi=$1
    [ -n "$_psi" ] || return 1
    pm_path_safe "$_psi" || return 1
    if [ -e "$_psi" ] || [ -L "$_psi" ]; then
        [ -L "$_psi" ] && return 1
        [ -d "$_psi" ] || return 1
    else
        mkdir -p -- "$_psi" 2>/dev/null || return 1
        pm_path_safe "$_psi" || return 1
    fi
    pm_path_secure "$_psi" 700 || return 1
    # The flush mode is read from this root from now on.
    PM_STATE_ROOT=$_psi
    export PM_STATE_ROOT
    for _psi_sub in receipts generations barriers quarantine adopt diagnostics; do
        if [ ! -d "$_psi/$_psi_sub" ]; then
            # Two concurrent callers may both see "absent"; EEXIST is success.
            mkdir -- "$_psi/$_psi_sub" 2>/dev/null || :
        fi
        [ -d "$_psi/$_psi_sub" ] && [ ! -L "$_psi/$_psi_sub" ] || return 1
    done
    pm_state_ensure_lock "$_psi" || return 1
    return 0
}

# Pre-create and verify the transaction lock file. This is the install/init
# step: ``pm_lock_run`` itself never creates the file,
# so a frozen or refused run cannot grow one. A pre-existing non-regular object
# at the path is refused, never repaired.
#
# an existing lock file is only chmod-ed when its mode is
# actually wrong. Re-chmod-ing it on every acquisition would be a write (ctime)
# inside the lock window for no reason.
pm_state_ensure_lock() { # STATE
    _psel=$1
    [ -n "$_psel" ] && [ -d "$_psel" ] && [ ! -L "$_psel" ] || return 1
    _psel_lock=$_psel/apply.lock
    if [ -e "$_psel_lock" ] || [ -L "$_psel_lock" ]; then
        [ -f "$_psel_lock" ] && [ ! -L "$_psel_lock" ] || return 1
        _psel_mode=$(stat -c '%a' -- "$_psel_lock" 2>/dev/null) || return 1
        case $_psel_mode in
            600|0600) ;;
            *) chmod 600 -- "$_psel_lock" 2>/dev/null || return 1 ;;
        esac
    else
        : > "$_psel_lock" 2>/dev/null || return 1
        chmod 600 -- "$_psel_lock" 2>/dev/null || return 1
    fi
    pm_state_sync_path "$_psel_lock" || return 1
    pm_state_sync_path "$_psel" || return 1
    return 0
}

pm_state_install_id() { # STATE [--create]
    _psid=$1
    if [ -f "$_psid/install-id" ] && [ ! -L "$_psid/install-id" ]; then
        cat -- "$_psid/install-id" 2>/dev/null
        return 0
    fi
    [ "${2:-}" = --create ] || return 1
    _psid_new=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || return 1
    case $_psid_new in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_psid_new}" -eq 32 ] || return 1
    pm_state_write_text "$_psid/install-id" "$_psid_new" || return 1
    printf '%s\n' "$_psid_new"
}

pm_state_active() { # STATE -> gen or empty
    _psav=$1/active
    [ -f "$_psav" ] && [ ! -L "$_psav" ] || return 0
    _psav_gen=$(cat -- "$_psav" 2>/dev/null) || return 0
    case $_psav_gen in ''|*[!0-9a-f]*) return 0 ;; esac
    [ "${#_psav_gen}" -eq 16 ] || return 0
    printf '%s\n' "$_psav_gen"
}

pm_state_set_active() { # STATE GEN
    case $2 in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#2}" -eq 16 ] || return 1
    pm_state_write_text "$1/active" "$2"
}

pm_state_clear_active() { # STATE
    [ -e "$1/active" ] || [ -L "$1/active" ] || return 0
    rm -f -- "$1/active" 2>/dev/null || return 1
    pm_state_sync_path "$1" || return 1
    return 0
}

pm_state_json_get() { # FILE FILTER -> value, empty on absence
    _psj_file=$1
    _psj_filter=$2
    [ -f "$_psj_file" ] && [ ! -L "$_psj_file" ] || return 1
    _psj_jq=$(pm_receipt_jq 2>/dev/null) || _psj_jq=${JQ_BIN:-${JQ:-jq}}
    _psj_val=$("$_psj_jq" -er "$_psj_filter" "$_psj_file" 2>/dev/null) || return 1
    printf '%s\n' "$_psj_val"
}

pm_state_file_ok() { # FILE
    [ -f "$1" ] && [ ! -L "$1" ]
}

pm_state_gen_dir() { # STATE GEN
    printf '%s/generations/%s\n' "$1" "$2"
}

pm_state_gen_exists() { # STATE GEN
    _psge=$(pm_state_gen_dir "$1" "$2")
    [ -d "$_psge" ] && [ ! -L "$_psge" ] &&
        [ -f "$_psge/config.json" ] && [ ! -L "$_psge/config.json" ] &&
        [ -f "$_psge/meta.json" ] && [ ! -L "$_psge/meta.json" ]
}

pm_state_snapshot_ok() { # SNAPSHOT_ID
    case $1 in v[0-9]*-*) ;; *) return 1 ;; esac
    _pss_hash=${1##*-}
    case $_pss_hash in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_pss_hash}" -eq 12 ] || return 1
    _pss_ver=${1%-*}
    case ${_pss_ver#v} in ''|*[!0-9]*) return 1 ;; esac
    return 0
}

# A generation is only usable when its meta is present, names the directory,
# and the recorded config hash still matches the config bytes. A mismatch is
# corruption, never a "close enough" generation.
pm_state_gen_meta_ok() { # STATE GEN [SNAPSHOT_ID]
    _sgm_state=$1
    _sgm_gen=$2
    _sgm_want_snapshot=${3:-}
    pm_state_gen_exists "$_sgm_state" "$_sgm_gen" || return 1
    _sgm_meta=$(pm_state_gen_meta "$_sgm_state" "$_sgm_gen")
    _sgm_cfg=$(pm_state_gen_config "$_sgm_state" "$_sgm_gen")
    _sgm_meta_gen=$(pm_state_json_get "$_sgm_meta" '.gen' 2>/dev/null) || return 1
    [ "$_sgm_meta_gen" = "$_sgm_gen" ] || return 1
    _sgm_meta_snap=$(pm_state_json_get "$_sgm_meta" '.snapshot_id' 2>/dev/null) || return 1
    pm_state_snapshot_ok "$_sgm_meta_snap" || return 1
    if [ -n "$_sgm_want_snapshot" ]; then
        [ "$_sgm_meta_snap" = "$_sgm_want_snapshot" ] || return 1
    fi
    _sgm_want=$(pm_state_json_get "$_sgm_meta" '.config_sha256' 2>/dev/null) || return 1
    case $_sgm_want in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_sgm_want}" -eq 64 ] || return 1
    _sgm_got=$(sha256sum -- "$_sgm_cfg" 2>/dev/null) || return 1
    _sgm_got=${_sgm_got%% *}
    [ "$_sgm_got" = "$_sgm_want" ] || return 1
    return 0
}

# pm_state_gen_create STATE GEN CONFIG_FILE META_FILE
# The generation directory name is created with mkdir (atomic; exists => fail),
# then both files are moved in and flushed. Under the transaction lock a
# half-built generation is never reachable: ``active`` only ever points at a
# generation whose creation already returned success.
pm_state_gen_create() {
    _psgc_state=$1
    _psgc_gen=$2
    _psgc_config=$3
    _psgc_meta=$4
    case $_psgc_gen in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_psgc_gen}" -eq 16 ] || return 1
    [ -f "$_psgc_config" ] && [ ! -L "$_psgc_config" ] || return 1
    [ -f "$_psgc_meta" ] && [ ! -L "$_psgc_meta" ] || return 1
    _psgc_root=$_psgc_state/generations
    [ -d "$_psgc_root" ] && [ ! -L "$_psgc_root" ] || return 1
    _psgc_final=$_psgc_root/$_psgc_gen
    if [ -e "$_psgc_final" ] || [ -L "$_psgc_final" ]; then
        return 1
    fi
    mkdir -- "$_psgc_final" 2>/dev/null || return 1
    chmod 700 -- "$_psgc_final" 2>/dev/null || { rm -rf -- "$_psgc_final"; return 1; }
    if ! cat -- "$_psgc_config" > "$_psgc_final/.config.tmp-$$" 2>/dev/null; then
        rm -rf -- "$_psgc_final"
        return 1
    fi
    chmod 400 -- "$_psgc_final/.config.tmp-$$" 2>/dev/null || { rm -rf -- "$_psgc_final"; return 1; }
    if ! cat -- "$_psgc_meta" > "$_psgc_final/.meta.tmp-$$" 2>/dev/null; then
        rm -rf -- "$_psgc_final"
        return 1
    fi
    chmod 600 -- "$_psgc_final/.meta.tmp-$$" 2>/dev/null || { rm -rf -- "$_psgc_final"; return 1; }
    mv -f -- "$_psgc_final/.config.tmp-$$" "$_psgc_final/config.json" 2>/dev/null ||
        { rm -rf -- "$_psgc_final"; return 1; }
    mv -f -- "$_psgc_final/.meta.tmp-$$" "$_psgc_final/meta.json" 2>/dev/null ||
        { rm -rf -- "$_psgc_final"; return 1; }
    if ! pm_state_sync_path "$_psgc_final/config.json" ||
       ! pm_state_sync_path "$_psgc_final/meta.json" ||
       ! pm_state_sync_path "$_psgc_final" ||
       ! pm_state_sync_path "$_psgc_root"; then
        rm -rf -- "$_psgc_final"
        return 1
    fi
    return 0
}

pm_state_gen_config() { # STATE GEN
    printf '%s/generations/%s/config.json\n' "$1" "$2"
}

pm_state_gen_meta() { # STATE GEN
    printf '%s/generations/%s/meta.json\n' "$1" "$2"
}

pm_state_installed_gen() { # STATE
    pm_state_json_get "$1/installed" '.gen'
}

pm_state_write_installed() { # STATE GEN
    case $2 in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#2}" -eq 16 ] || return 1
    _pswi_jq=${JQ_BIN:-${JQ:-jq}}
    _pswi_tmp=$1/.installed.tmp-$$
    _pswi_now=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
    "$_pswi_jq" -cn --arg gen "$2" --arg at "$_pswi_now" '{gen:$gen,at:$at}' \
        > "$_pswi_tmp" 2>/dev/null || { rm -f -- "$_pswi_tmp"; return 1; }
    pm_state_sync_path "$_pswi_tmp" || { rm -f -- "$_pswi_tmp"; return 1; }
    mv -f -- "$_pswi_tmp" "$1/installed" || { rm -f -- "$_pswi_tmp"; return 1; }
    pm_state_sync_path "$1" || return 1
    return 0
}

pm_state_applied_get() { # STATE KEY
    pm_state_json_get "$1/applied.json" ".$2"
}

pm_state_pending_get() { # STATE KEY
    pm_state_json_get "$1/pending.json" ".$2"
}

pm_state_claim_get() { # STATE KEY
    pm_state_json_get "$1/claim.json" ".$2"
}

# Schema/field check for applied.json. A file that fails this is corruption and
# must freeze the device; it is never "repaired" by rewriting the pointer.
# The attempt pattern is the canonical UUIDv4 form (receipt.sh: PM_ATTEMPT_RE).
pm_state_applied_ok() { # STATE
    _sao_file=$1/applied.json
    pm_state_file_ok "$_sao_file" || return 1
    _sao_jq=${JQ_BIN:-${JQ:-jq}}
    "$_sao_jq" -e '
        type=="object" and (.schema==1) and
        ((.gen|type)=="string" and (.gen|test("^[0-9a-f]{16}$"))) and
        ((.snapshot_id|type)=="string" and (.snapshot_id|test("^v[0-9]+-[0-9a-f]{12}$"))) and
        ((.version|type)=="number" and (.version>=0) and (.version<1000000000)) and
        ((.device_id|type)=="string" and (.device_id|test("^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$"))) and
        ((.attempt|type)=="string" and
         (.attempt|test("^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"))) and
        ((.bundle_digest|type)=="string" and (.bundle_digest|test("^sha256:[0-9a-f]{64}$"))) and
        ((.local_inputs_digest|type)=="string" and (.local_inputs_digest|test("^sha256:[0-9a-f]{64}$"))) and
        ([.result]|inside(["applied","applied-degraded"]))
    ' "$_sao_file" >/dev/null 2>&1
}

pm_state_installed_ok() { # STATE
    _sio_file=$1/installed
    pm_state_file_ok "$_sio_file" || return 1
    _sio_gen=$(pm_state_json_get "$_sio_file" '.gen' 2>/dev/null) || return 1
    case $_sio_gen in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_sio_gen}" -eq 16 ] || return 1
    return 0
}

# Sum of bytes+sizes used by wheels to decide attention capacity; not part of
# stage A decisions beyond reporting.
pm_state_dir_size() { # DIR
    du -sk -- "$1" 2>/dev/null | awk '{print $1 * 1024}'
}
