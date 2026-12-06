#!/bin/sh
# Byte-stream digest contract (design v6 section 3).
#
# This file is sourced by apply-v11.sh and the POSIX publishers. It uses only
# tools BusyBox provides (sha256sum, wc, cut, sort, printf, awk) plus the jq that
# ships in the package; it never calls Python or a host-specific helper.
#
# Formulas (exact bytes):
#
#   bundle_stream = for name in sorted(UTF-8 names, byte order):
#                     name || 0x00 || decimal(size) || 0x00 || content || 0x00
#                   || "device=" || device_id  || 0x00
#                   || "engine=" || engine_ver || 0x00
#   bundle_digest_raw32 = sha256(bundle_stream)
#   bundle_digest       = "sha256:" || hex(bundle_digest_raw32)
#
#   local_inputs_digest = "sha256:" || hex(sha256(
#       bundle_digest_raw32 || 0x00 ||
#       sha256(base_bytes)  || 0x00 ||
#       platform_params_bytes || 0x00 ||
#       engine_version      || 0x00 ))
#
#   gen = sha256(bundle_digest_raw32 || base_sha256_hex ||
#                platform_params_bytes || engine_version)[:16]
#
# Sorting is byte order (LC_ALL=C). Sizes are decimal with no leading zeros.
# bundle_digest_raw32 is the raw 32 bytes, never hex.
#
# Every stream is materialised in a file under PM_TMPROOT before hashing: a
# short read (ENOSPC, EIO, a truncated source) then fails the digest instead of
# being masked by the exit status of the last member of a pipeline. Temporary
# files live only under the caller-provided root (PM_TMPROOT / V11_TMPDIR /
# TMPDIR); no other directory is ever created.

# Fixed formal bundle members. bundle.json is the commit marker and is never
# hashed (that would be circular).
PM_BUNDLE_FILES='snapshot.json devices.json rules.json run.json'

# Keys that must be present in a platform params file. Override with
# PM_REQUIRED_PARAM_KEYS='' when a platform legitimately has no fixed set.
PM_REQUIRED_PARAM_KEYS=${PM_REQUIRED_PARAM_KEYS-platform port}

pm_digest_usage() {
    printf '%s\n' 'usage: digest.sh --selftest | bundle_digest_raw32 DIR DEVICE ENGINE' \
        '       | bundle_digest DIR DEVICE ENGINE' \
        '       | local_inputs_digest RAW32_FILE BASE_FILE PARAMS_FILE ENGINE' \
        '       | params_check PARAMS_FILE' >&2
}

pm_digest_tmpdir() {
    _dtd_root=${PM_TMPROOT:-${V11_TMPDIR:-${TMPDIR:-/tmp}}}
    case $_dtd_root in ''|*..*) return 1 ;; esac
    [ -d "$_dtd_root" ] || mkdir -p -- "$_dtd_root" 2>/dev/null || return 1
    [ -d "$_dtd_root" ] && [ ! -L "$_dtd_root" ] || return 1
    printf '%s\n' "$_dtd_root"
}

pm_digest_tmpfile() { # TAG
    _dtf_root=$(pm_digest_tmpdir) || return 1
    printf '%s\n' "$_dtf_root/.v11-digest-$1-$$"
}

# hex -> raw bytes on stdout. Always emits exactly three octal digits per byte
# so printf cannot run the escapes together.
pm_digest_hex_to_raw() {
    _drh=$1
    case $_drh in ''|*[!0-9a-fA-F]*) return 1 ;; esac
    [ "${#_drh}" -eq 64 ] || return 1
    _drout=
    while [ -n "$_drh" ]; do
        _drpair=${_drh%"${_drh#??}"}
        _drh=${_drh#??}
        _drhi=${_drpair%?}
        _drlo=${_drpair#?}
        case $_drhi in
            0) _dra=0 ;; 1) _dra=1 ;; 2) _dra=2 ;; 3) _dra=3 ;;
            4) _dra=4 ;; 5) _dra=5 ;; 6) _dra=6 ;; 7) _dra=7 ;;
            8) _dra=8 ;; 9) _dra=9 ;; a|A) _dra=10 ;; b|B) _dra=11 ;;
            c|C) _dra=12 ;; d|D) _dra=13 ;; e|E) _dra=14 ;; f|F) _dra=15 ;;
            *) return 1 ;;
        esac
        case $_drlo in
            0) _drb=0 ;; 1) _drb=1 ;; 2) _drb=2 ;; 3) _drb=3 ;;
            4) _drb=4 ;; 5) _drb=5 ;; 6) _drb=6 ;; 7) _drb=7 ;;
            8) _drb=8 ;; 9) _drb=9 ;; a|A) _drb=10 ;; b|B) _drb=11 ;;
            c|C) _drb=12 ;; d|D) _drb=13 ;; e|E) _drb=14 ;; f|F) _drb=15 ;;
            *) return 1 ;;
        esac
        _drout="$_drout\\$(printf '%03o' $((_dra * 16 + _drb)))"
    done
    printf "$_drout"
}

# sha256 hex (lowercase) of a file, or of stdin when FILE is '-'.
pm_digest_sha256_hex() {
    if [ "${1:--}" = - ]; then
        _dsh=$(sha256sum) || return 1
    else
        [ -f "$1" ] && [ ! -L "$1" ] || return 1
        _dsh=$(sha256sum -- "$1" 2>/dev/null) || return 1
    fi
    _dsh=${_dsh%% *}
    case $_dsh in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_dsh}" -eq 64 ] || return 1
    printf '%s\n' "$_dsh"
}

# Raw bytes on stdin -> lowercase hex on stdout.
pm_digest_raw_hex() {
    od -An -v -tx1 | tr -d '[:space:]'
}

pm_digest_size() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    _dsz=$(wc -c < "$1" 2>/dev/null | tr -d ' \t') || return 1
    case $_dsz in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_dsz"
}

# Emit the bundle_stream for DIR over the given names (argv), sorted in byte
# order. Each name must be a regular non-symlink file directly under DIR.
pm_digest_bundle_stream() {
    _dbs_dir=$1
    shift
    [ -d "$_dbs_dir" ] || return 1
    [ "$#" -gt 0 ] || return 1
    _dbs_names=$(printf '%s\n' "$@" | LC_ALL=C sort) || return 1
    _dbs_oldifs=$IFS
    IFS='
'
    for _dbs_name in $_dbs_names; do
        IFS=$_dbs_oldifs
        case $_dbs_name in ''|*/*|.|..) return 1 ;; esac
        _dbs_file=$_dbs_dir/$_dbs_name
        # Reject a directory or symlink for either the file or its parent.
        [ -f "$_dbs_file" ] && [ ! -L "$_dbs_file" ] || return 1
        _dbs_size=$(pm_digest_size "$_dbs_file") || return 1
        printf '%s\000%s\000' "$_dbs_name" "$_dbs_size" || return 1
        cat -- "$_dbs_file" || return 1
        printf '\000' || return 1
        IFS='
'
    done
    IFS=$_dbs_oldifs
}

# bundle_digest_raw32 DIR DEVICE ENGINE [NAME...]
# Without NAME arguments the four formal members are used.
pm_digest_bundle_raw32() {
    _dbr_dir=$1
    _dbr_device=$2
    _dbr_engine=$3
    shift 3
    if [ "$#" -eq 0 ]; then
        # shellcheck disable=SC2086
        set -- $PM_BUNDLE_FILES
    fi
    _dbr_stream=$(pm_digest_tmpfile bundle) || return 1
    rm -f -- "$_dbr_stream" 2>/dev/null || :
    if ! ( pm_digest_bundle_stream "$_dbr_dir" "$@" &&
           printf 'device=%s\000' "$_dbr_device" &&
           printf 'engine=%s\000' "$_dbr_engine" ) > "$_dbr_stream" 2>/dev/null; then
        rm -f -- "$_dbr_stream"
        return 1
    fi
    [ "$(pm_digest_size "$_dbr_stream")" -gt 0 ] || { rm -f -- "$_dbr_stream"; return 1; }
    _dbr_hex=$(pm_digest_sha256_hex "$_dbr_stream") || { rm -f -- "$_dbr_stream"; return 1; }
    rm -f -- "$_dbr_stream" 2>/dev/null || :
    pm_digest_hex_to_raw "$_dbr_hex"
}

pm_digest_bundle() {
    _dbd_dir=$1
    _dbd_device=$2
    _dbd_engine=$3
    _dbd_hex=$(pm_digest_bundle_raw32 "$_dbd_dir" "$_dbd_device" "$_dbd_engine" | pm_digest_raw_hex) || return 1
    case $_dbd_hex in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#_dbd_hex}" -eq 64 ] || return 1
    printf 'sha256:%s\n' "$_dbd_hex"
}

# local_inputs_digest RAW32_FILE BASE_FILE PARAMS_FILE ENGINE
# PARAMS_FILE holds platform_params_bytes (k=v\0 entries); it may be empty.
pm_digest_local_inputs() {
    _dli_raw=$1
    _dli_base=$2
    _dli_params=$3
    _dli_engine=$4
    [ -f "$_dli_raw" ] && [ ! -L "$_dli_raw" ] || return 1
    [ "$(pm_digest_size "$_dli_raw")" = 32 ] || return 1
    [ -f "$_dli_base" ] && [ ! -L "$_dli_base" ] || return 1
    [ -f "$_dli_params" ] && [ ! -L "$_dli_params" ] || return 1
    _dli_basehex=$(pm_digest_sha256_hex "$_dli_base") || return 1
    _dli_stream=$(pm_digest_tmpfile local) || return 1
    rm -f -- "$_dli_stream" 2>/dev/null || :
    if ! ( cat -- "$_dli_raw" &&
           printf '\000' &&
           pm_digest_hex_to_raw "$_dli_basehex" &&
           printf '\000' &&
           cat -- "$_dli_params" &&
           printf '\000' &&
           printf '%s' "$_dli_engine" &&
           printf '\000' ) > "$_dli_stream" 2>/dev/null; then
        rm -f -- "$_dli_stream"
        return 1
    fi
    _dli_hex=$(pm_digest_sha256_hex "$_dli_stream") || { rm -f -- "$_dli_stream"; return 1; }
    rm -f -- "$_dli_stream" 2>/dev/null || :
    printf 'sha256:%s\n' "$_dli_hex"
}

# gen = first 16 hex chars of
#   sha256(bundle_digest_raw32 || base_sha256_hex || params || engine)
pm_digest_generation() {
    _dg_raw=$1
    _dg_base=$2
    _dg_params=$3
    _dg_engine=$4
    [ -f "$_dg_raw" ] && [ ! -L "$_dg_raw" ] || return 1
    [ "$(pm_digest_size "$_dg_raw")" = 32 ] || return 1
    [ -f "$_dg_base" ] && [ ! -L "$_dg_base" ] || return 1
    [ -f "$_dg_params" ] && [ ! -L "$_dg_params" ] || return 1
    _dg_basehex=$(pm_digest_sha256_hex "$_dg_base") || return 1
    _dg_stream=$(pm_digest_tmpfile gen) || return 1
    rm -f -- "$_dg_stream" 2>/dev/null || :
    if ! ( cat -- "$_dg_raw" &&
           printf '%s' "$_dg_basehex" &&
           cat -- "$_dg_params" &&
           printf '%s' "$_dg_engine" ) > "$_dg_stream" 2>/dev/null; then
        rm -f -- "$_dg_stream"
        return 1
    fi
    _dg_hex=$(pm_digest_sha256_hex "$_dg_stream") || { rm -f -- "$_dg_stream"; return 1; }
    rm -f -- "$_dg_stream" 2>/dev/null || :
    printf '%s\n' "$(printf '%s' "$_dg_hex" | cut -c 1-16)"
}

# platform_params_bytes: KEY=VALUE lines on stdin -> sorted k=v\0 stream.
# Only keys that influence the generated run configuration belong here.
pm_digest_params_stream() {
    _dps=$(LC_ALL=C sort) || return 1
    _dps_oldifs=$IFS
    IFS='
'
    for _dps_line in $_dps; do
        IFS=$_dps_oldifs
        case $_dps_line in ''|*=*) ;; *) return 1 ;; esac
        [ -n "$_dps_line" ] || continue
        printf '%s\000' "$_dps_line" || return 1
        IFS='
'
    done
    IFS=$_dps_oldifs
}

# Validate a platform params file . The canonical byte string is
# one ``key=value`` entry per NUL, each entry terminated by its NUL:
#
#     key1=value1 0x00 key2=value2 0x00
#
# It is checked at the byte level, not line by line:
#
#   * the string must end with exactly one NUL: a missing terminator means the
#     write was truncated, and a second trailing NUL is a stray empty entry
#   * no leading NUL and no empty entry (two NULs in a row)
#   * no embedded newline (0x0a) or any other control byte inside an entry
#   * keys are ``[a-z][a-z0-9_]*``, unique, and in byte order
#   * values are non-empty
#   * every key in PM_REQUIRED_PARAM_KEYS is present
#
# On success nothing is printed and rc is 0; otherwise a token is printed and
# rc is 1.
pm_digest_params_check() { # FILE
    _dpc_file=$1
    [ -n "$_dpc_file" ] || return 1
    [ -f "$_dpc_file" ] && [ ! -L "$_dpc_file" ] || return 1
    _dpc_hex=$(od -An -v -tx1 -- "$_dpc_file" 2>/dev/null) || return 1
    _dpc_res=$(printf '%s\n' "$_dpc_hex" | LC_ALL=C awk -v req="$PM_REQUIRED_PARAM_KEYS" '
        BEGIN { H = "0123456789abcdef" }
        { for (i = 1; i <= NF; i++) b[++n] = $i }
        END {
            if (n == 0) {
                # An empty params file has no entries at all; only the
                # required-key check can reject it.
                if (req == "") { print "ok" } else { print "missing-all" }
                exit
            }
            if (b[1] == "00") { print "empty-entry"; exit }
            if (b[n] != "00") { print "no-terminator"; exit }
            if (n >= 2 && b[n - 1] == "00") { print "trailing-nul"; exit }
            start = 1
            cnt = 0
            for (i = 1; i <= n; i++) {
                if (b[i] != "00") continue
                if (i == start) { print "empty-entry"; exit }
                entry = ""
                for (j = start; j < i; j++) {
                    h = b[j]
                    if (h !~ /^[0-9a-f][0-9a-f]$/) { print "byte"; exit }
                    # 0x20..0x7e only: excludes newline (0x0a) and every other
                    # control byte as well as DEL (0x7f).
                    if (h < "20" || h == "7f") { print "control-byte"; exit }
                    hi = index(H, substr(h, 1, 1)) - 1
                    lo = index(H, substr(h, 2, 1)) - 1
                    entry = entry sprintf("%c", hi * 16 + lo)
                }
                eq = index(entry, "=")
                if (eq < 2) { print "shape"; exit }
                key = substr(entry, 1, eq - 1)
                val = substr(entry, eq + 1)
                if (key !~ /^[a-z][a-z0-9_]*$/) { print "key"; exit }
                if (val == "") { print "empty-value"; exit }
                if (key in seen) { print "duplicate"; exit }
                if (cnt > 0 && key <= last) { print "order"; exit }
                seen[key] = 1
                have[key] = 1
                last = key
                cnt++
                start = i + 1
            }
            if (start != n + 1) { print "shape"; exit }
            c = split(req, want, " ")
            for (i = 1; i <= c; i++) {
                if (want[i] != "" && !(want[i] in have)) {
                    print "missing:" want[i]
                    exit
                }
            }
            print "ok"
        }
    ' 2>/dev/null)
    [ -n "$_dpc_res" ] || return 1
    [ "$_dpc_res" = ok ] || { printf '%s\n' "$_dpc_res"; return 1; }
    return 0
}

# ---------------------------------------------------------------- selftest
# Fixed vectors with the expected hex written out. Tests compare the computed
# value against BOTH the constant and an independent implementation.
pm_digest_selftest() {
    _dst_tmp=$(pm_digest_tmpdir) || return 1
    _dst_root=$(mktemp -d "$_dst_tmp/v11-digest.XXXXXX") || return 1
    _dst_fail=0
    _dst_check() { # NAME EXPECTED COMPUTED
        if [ "$2" = "$3" ]; then
            printf 'vector=%s expected=%s computed=%s ok\n' "$1" "$2" "$3"
        else
            printf 'vector=%s expected=%s computed=%s FAIL\n' "$1" "$2" "$3"
            _dst_fail=1
        fi
    }

    # v1: empty file (zero bytes) + device/engine.
    mkdir -p "$_dst_root/v1" || return 1
    : > "$_dst_root/v1/a.json"
    _dst_out=$(
        pm_digest_bundle_raw32 "$_dst_root/v1" devA eng1 a.json | pm_digest_raw_hex
    )
    _dst_check empty-file "$PM_VEC_EMPTY" "$_dst_out"

    # v2: non-ASCII name; must sort before the ASCII name by byte order.
    mkdir -p "$_dst_root/v2" || return 1
    printf 'x' > "$_dst_root/v2/z.json"
    printf 'y' > "$_dst_root/v2/naïve.json"
    _dst_out=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 z.json naïve.json | pm_digest_raw_hex)
    _dst_check non-ascii-name "$PM_VEC_NONASCII" "$_dst_out"

    # v3: content containing 0x00 (NUL is data, not a separator).
    mkdir -p "$_dst_root/v3" || return 1
    printf 'a\000b\000c' > "$_dst_root/v3/n.json"
    _dst_out=$(pm_digest_bundle_raw32 "$_dst_root/v3" devA eng1 n.json | pm_digest_raw_hex)
    _dst_check nul-content "$PM_VEC_NUL" "$_dst_out"

    # v4: argument order must not matter (sort is by bytes).
    _dst_out=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 z.json naïve.json | pm_digest_raw_hex)
    _dst_b_out=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 naïve.json z.json | pm_digest_raw_hex)
    _dst_check order-independent "$_dst_out" "$_dst_b_out"

    # v5: device and engine change the digest.
    _dst_a=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 z.json naïve.json | pm_digest_raw_hex)
    _dst_b=$(pm_digest_bundle_raw32 "$_dst_root/v2" devB eng1 z.json naïve.json | pm_digest_raw_hex)
    _dst_c=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng2 z.json naïve.json | pm_digest_raw_hex)
    _dst_d=$(pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 z.json naïve.json | pm_digest_raw_hex)
    if [ "$_dst_a" = "$_dst_d" ] && [ "$_dst_a" != "$_dst_b" ] && [ "$_dst_a" != "$_dst_c" ]; then
        _dst_check identity-stable "$_dst_a" "$_dst_d"
    else
        _dst_check identity-stable y n
    fi

    # v6: local_inputs_digest vector (base + params + engine fixed).
    mkdir -p "$_dst_root/v6" || return 1
    printf 'base-config-body\n' > "$_dst_root/v6/base.json"
    printf 'inbound=1\000port=1080\000platform=linux\000' > "$_dst_root/v6/params"
    pm_digest_bundle_raw32 "$_dst_root/v2" devA eng1 z.json naïve.json > "$_dst_root/v6/raw"
    _dst_out=$(pm_digest_local_inputs "$_dst_root/v6/raw" "$_dst_root/v6/base.json" \
        "$_dst_root/v6/params" eng1)
    _dst_check local-inputs "$PM_VEC_LOCAL" "$_dst_out"

    # v7: params change the local inputs digest.
    printf 'inbound=1\000port=1081\000platform=linux\000' > "$_dst_root/v6/params2"
    _dst_out=$(pm_digest_local_inputs "$_dst_root/v6/raw" "$_dst_root/v6/base.json" \
        "$_dst_root/v6/params2" eng1)
    _dst_check params-change "$PM_VEC_LOCAL_PARAMS" "$_dst_out"

    # v8: generation vector.
    _dst_out=$(pm_digest_generation "$_dst_root/v6/raw" "$_dst_root/v6/base.json" \
        "$_dst_root/v6/params" eng1)
    _dst_check generation "$PM_VEC_GEN" "$_dst_out"

    # v9: params validation (order, duplicate, missing, shape).
    printf 'inbound=1\000platform=linux\000port=1080\000' > "$_dst_root/v6/params_sorted"
    if pm_digest_params_check "$_dst_root/v6/params_sorted" >/dev/null 2>&1; then
        _dst_check params-sorted-single ok ok
    else
        _dst_check params-sorted-single ok bad
    fi
    if pm_digest_params_check "$_dst_root/v6/params" >/dev/null 2>&1; then
        _dst_check params-unsorted bad ok
    else
        _dst_check params-unsorted bad bad
    fi
    printf 'platform=linux\000port=1080\000port=1081\000' > "$_dst_root/v6/dup"
    if pm_digest_params_check "$_dst_root/v6/dup" >/dev/null 2>&1; then
        _dst_check params-duplicate bad ok
    else
        _dst_check params-duplicate bad bad
    fi
    printf 'platform=linux\000' > "$_dst_root/v6/missing"
    if pm_digest_params_check "$_dst_root/v6/missing" >/dev/null 2>&1; then
        _dst_check params-missing bad ok
    else
        _dst_check params-missing bad bad
    fi

    # the byte-level form. One NUL terminates each entry, so a
    # second trailing NUL (stray empty entry), a missing terminator, a leading
    # NUL, an embedded newline and an empty value are all malformed.
    printf 'platform=linux\000port=1080\000\000' > "$_dst_root/v6/tail"
    if pm_digest_params_check "$_dst_root/v6/tail" >/dev/null 2>&1; then
        _dst_check params-trailing-nul bad ok
    else
        _dst_check params-trailing-nul bad bad
    fi
    printf 'platform=linux\000port=1080' > "$_dst_root/v6/noterm"
    if pm_digest_params_check "$_dst_root/v6/noterm" >/dev/null 2>&1; then
        _dst_check params-no-terminator bad ok
    else
        _dst_check params-no-terminator bad bad
    fi
    printf '\000platform=linux\000port=1080\000' > "$_dst_root/v6/lead"
    if pm_digest_params_check "$_dst_root/v6/lead" >/dev/null 2>&1; then
        _dst_check params-leading-nul bad ok
    else
        _dst_check params-leading-nul bad bad
    fi
    printf 'platform=li\nnux\000port=1080\000' > "$_dst_root/v6/nl"
    if pm_digest_params_check "$_dst_root/v6/nl" >/dev/null 2>&1; then
        _dst_check params-newline bad ok
    else
        _dst_check params-newline bad bad
    fi
    printf 'platform=\000port=1080\000' > "$_dst_root/v6/emptyval"
    if pm_digest_params_check "$_dst_root/v6/emptyval" >/dev/null 2>&1; then
        _dst_check params-empty-value bad ok
    else
        _dst_check params-empty-value bad bad
    fi

    rm -rf -- "$_dst_root"
    return $_dst_fail
}

# Expected hex for the selftest vectors. Regenerate ONLY by an independent
# implementation (see src/common/tests/run_tests.py, which recomputes them).
PM_VEC_EMPTY=bf27a33aad8df6643e8d61c1f4e005525537778350e52c4cd94fe891b8616f95
PM_VEC_NONASCII=9833eedec685da9069ea822149b6cdf8fa5652185074f532c180c894bcd586ad
PM_VEC_NUL=010f1f8d7ea6c7ed55f9ccb9f8ab738cd8f0c4c561a6600371f5013144389dba
PM_VEC_LOCAL=sha256:e7250bf328dce6cbfe545c8a78cdbdb239e07f50876d045b5dd0cbd01bc5444f
PM_VEC_LOCAL_PARAMS=sha256:46ff87d8ec10eba6892498400cb908cad0b70c693e9905655b17d591798a0348
PM_VEC_GEN=cee7f03b55deb4a3

if [ "${0##*/}" = digest.sh ]; then
    case ${1:-} in
        --selftest) shift; pm_digest_selftest; exit $? ;;
        params_check) shift; pm_digest_params_check "${1:-}"; exit $? ;;
        -h|--help|'') pm_digest_usage; exit 2 ;;
    esac
    pm_digest_usage
    exit 2
fi
