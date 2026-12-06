#!/system/bin/sh
# Install the Android package into the prefix named by its own configuration
# (v1.1 stage B).
#
#   bin/install.sh --config FILE [--device ID] [--prefix DIR]
#                  [--with-binaries|--without-binaries] [--replace-binaries]
#                  [--adopt-base] [--no-base] [--gray]
#
# --gray installs the package into --prefix and nothing else: it publishes the
# payload and a rebased configuration, creates the state identity, generates the
# base config and proves it with `xray run -test`, records the installation
# manifest, and stops there. It writes no service.d hook, never touches the
# firewall and starts no process - the tree is not wired into boot. The rebased
# configuration carries the gray paths, so the installed bin/uninstall.sh cleans
# exactly that tree. SERVICE_D_DIR/HOOK_NAME and the firewall baseline are not
# used in gray mode.
#
# A gray tree is a throwaway copy beside the live installation, so --gray is
# resolved and refused *before the first write*: the target must not be the
# live PREFIX/STATE_DIR/INBOX_DIR/LOG_DIR (nor a parent or child of any of
# them, which also covers PREFIX/bin), an existing target must already carry
# the state/gray marker this installer writes, and --gray cannot be combined
# with --no-base (a copy that never proved a base config is not usable).
#
# The configuration declares every path, port, mark and limit the package uses;
# nothing is compiled in. Installation publishes the code, the v1.1 contract
# (contract/) and engine (core/apply-v11.sh), the bundled arm64 Xray/jq/geo
# binaries (unless --without-binaries), the base config and the service.d hook.
# It never starts Xray or the guard: the hook starts the guard at the next boot.
#
# v1.1 device initialisation:
#   state/install-id          random 32-hex, created once
#   state/installed.manifest  "sha mode path install_id owner_class dev:ino"
#   state/params              platform params byte string
#   state/sync-mode           file|global, from a real `sync <file>` probe
#   BASE_CONFIG               generated from core/base-config.jq + `xray -test`
#                             when missing (--no-base skips generation); an
#                             existing file is kept, or adopted with --adopt-base
#
# Exit codes: 0 installed (or already identical), 1 refused, 76 the transaction
# lock cannot be proven on this device. The capability proof is taken before the
# first write, so a 76 from that proof leaves the package tree, the state
# directory and the payload untouched. A lock file that turns unusable after the
# proof still answers 76 and the transaction does not run, but the state
# directory pre-created up to that point can remain: that residue is reported by
# the message, not hidden.
set -eu
umask 077
# The forced descriptor verdict of contract/lock.sh is a test hook; a
# production entry point never accepts one from its environment.
unset PM_LOCK_FD_INHERIT
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/state.sh"
. "$PKG_ROOT/contract/lock.sh"
# The transaction lock is a kernel flock on a descriptor this shell opens and
# hands to the flock child. Android's mksh marks every descriptor it opens
# FD_CLOEXEC, so the child would get EBADF and the capability could never be
# proven; BusyBox ash passes them through unchanged. Re-execute this script
# under that shell when - and only when - the running one is proven to hide
# descriptors. Nothing has been parsed or written yet, so the arguments are
# still intact and the entry point simply starts over.
# 76, not the generic 1: this is the contract's "lock unavailable, nothing was
# changed" answer, and a caller must be able to tell it apart from a refusal.
if ! pm_lock_shell_init "$@"; then
    printf 'proxy-package: %s\n' \
        'flock cannot be proven: the running shell hides descriptors and no usable BUSYBOX_BIN shell was found' >&2
    exit 76
fi

# Install-root ownership and path safety, with no knowledge of any historical
# layout. A missing root is created; an existing one must be a plain, root-owned
# directory. When it already holds entries it is accepted only when this
# installation's record describes this exact root (a reinstall/upgrade), or when
# every entry is a name this installer itself creates or adopts: the package
# tree of an interrupted install, the operator's config/base files, and the
# configured STATE_DIR / INBOX_DIR / LOG_DIR. Anything else means the path
# belongs to something else and is refused before the first write. The
# per-object identity checks in the preflight block remain the authority for
# recorded objects.
prefix_target_ok() { # PREFIX
    _pto=$1
    if [ ! -e "$_pto" ] && [ ! -L "$_pto" ]; then
        return 0
    fi
    [ -d "$_pto" ] && [ ! -L "$_pto" ] ||
        die "install root is not a plain directory: $_pto"
    [ "$(file_uid "$_pto")" = 0 ] ||
        die "install root is not owned by root: $_pto"
    # This installation's record only vouches for a root it actually describes:
    # at least one recorded object must live below this exact PREFIX.
    if regular "$INSTALLED_MANIFEST"; then
        while IFS=' ' read -r _pto_sha _pto_mode _pto_path _pto_tail; do
            case $_pto_path in
                "$_pto"/*) return 0 ;;
            esac
        done < "$INSTALLED_MANIFEST"
    fi
    # Top-level names this installer itself creates or adopts on a first
    # run (a retry after a failed install, or the operator's config/base
    # files). A name outside this set means the directory is not ours.
    _pto_names=' config state inbox logs bin share lib core contract platform schema licenses docs VERSION MANIFEST.sha256 device-id '
    for _pto_var in STATE_DIR INBOX_DIR LOG_DIR; do
        eval "_pto_dir=\$$_pto_var"
        case $_pto_dir in
            "$_pto"/*)
                _pto_rel=${_pto_dir#"$_pto"/}
                _pto_names="$_pto_names${_pto_rel%%/*} "
                ;;
        esac
    done
    for _pto_entry in "$_pto"/* "$_pto"/.[!.]*; do
        [ -e "$_pto_entry" ] || [ -L "$_pto_entry" ] || continue
        _pto_name=${_pto_entry##*/}
        case $_pto_names in
            *" $_pto_name "*) continue ;;
        esac
        die "install root already holds something this installation does not own: $_pto_entry"
    done
    return 0
}

# Reads KEY's value from FILE for a pre-write check only: no sourcing, no
# evaluation, no external command, no write. conf_load stays the authority; the
# gray-install preflight uses this to compare roots before any file is staged.
conf_peek() { # FILE KEY -> value (empty when absent or unreadable)
    _cpk_file=$1
    _cpk_key=$2
    [ -f "$_cpk_file" ] || return 0
    _cpk_cr=$(printf '\r')
    _cpk_val=
    _cpk_found=no
    while IFS= read -r _cpk_raw || [ -n "$_cpk_raw" ]; do
        case $_cpk_raw in
            *"$_cpk_cr") _cpk_raw=${_cpk_raw%"$_cpk_cr"} ;;
        esac
        case $_cpk_raw in
            "$_cpk_key"=*)
                _cpk_val=${_cpk_raw#"$_cpk_key"=}
                _cpk_found=yes
                break
                ;;
        esac
    done < "$_cpk_file"
    [ "$_cpk_found" = yes ] || return 0
    case $_cpk_val in
        \"*\") _cpk_val=${_cpk_val#\"}; _cpk_val=${_cpk_val%\"} ;;
    esac
    printf '%s\n' "$_cpk_val"
}

# conf_rebase rewrites the path keys of a configuration into a gray tree. Every
# other line (comments, values, unknown-but-valid layout) is copied verbatim, so
# the published gray configuration stays readable and conf_load still accepts
# it: the installed uninstall.sh then resolves exactly the gray paths.
conf_rebase() { # SRC DST
    _crb_src=$1
    _crb_dst=$2
    [ -f "$_crb_src" ] && [ ! -L "$_crb_src" ] || return 1
    while IFS= read -r _crb_line || [ -n "$_crb_line" ]; do
        case $_crb_line in
            ''|'#'*) printf '%s\n' "$_crb_line"; continue ;;
            *=*) ;;
            *) printf '%s\n' "$_crb_line"; continue ;;
        esac
        _crb_key=${_crb_line%%=*}
        case $_crb_key in
            PHONE_ROOT) _crb_val=$PHONE_ROOT ;;
            PREFIX) _crb_val=$PREFIX ;;
            STATE_DIR) _crb_val=$STATE_DIR ;;
            INBOX_DIR) _crb_val=$INBOX_DIR ;;
            LOG_DIR) _crb_val=$LOG_DIR ;;
            XRAY_BIN) _crb_val=$XRAY_BIN ;;
            JQ_BIN) _crb_val=$JQ_BIN ;;
            *) printf '%s\n' "$_crb_line"; continue ;;
        esac
        printf '%s=%s\n' "$_crb_key" "$_crb_val"
    done < "$_crb_src" > "$_crb_dst" || return 1
    return 0
}

# Two paths collide when they are equal or one contains the other. Used only
# for the gray isolation check: a gray tree that is a parent of a live root
# would be "installed into" *over* the live tree just as badly as one inside it.
path_overlaps() { # A B
    case $1 in "$2"|"$2"/*) return 0 ;; esac
    case $2 in "$1"|"$1"/*) return 0 ;; esac
    return 1
}

# Refuses a gray --prefix that shares a path with any live root it is given.
# Read-only: pm_resolve_path inspects components and creates nothing.
gray_isolated() { # LIVE_ROOT...
    for _gi_root in "$@"; do
        [ -n "$_gi_root" ] || continue
        _gi_res=$(pm_resolve_path "$_gi_root") ||
            die "gray-isolation: cannot resolve the live path $_gi_root; refusing to guess"
        if path_overlaps "$gray_prefix" "$_gi_res"; then
            die "gray-isolation: --prefix $gray_prefix overlaps the live installation at $_gi_res; choose a directory that is neither inside nor above it"
        fi
    done
    return 0
}

usage() {
    printf '%s\n' 'usage: install.sh [--config FILE] [--device ID] [--prefix DIR] [--with-binaries|--without-binaries] [--replace-binaries] [--adopt-base] [--no-base] [--gray]' >&2
    exit 2
}
conf_source=
conf_default=
gray_conf=
device_arg=
prefix_arg=
with_binaries=yes
replace_binaries=no
binaries_set=
adopt_base=no
no_base=no
gray=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --config)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$conf_source" ] || usage
            conf_source=$2; shift 2 ;;
        --device)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$device_arg" ] || usage
            device_arg=$2; shift 2 ;;
        --prefix)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$prefix_arg" ] || usage
            prefix_arg=$2; shift 2 ;;
        --with-binaries) [ -z "$binaries_set" ] || usage; with_binaries=yes; binaries_set=yes; shift ;;
        --without-binaries) [ -z "$binaries_set" ] || usage; with_binaries=no; binaries_set=yes; shift ;;
        --replace-binaries) [ "$replace_binaries" = no ] || usage; replace_binaries=yes; shift ;;
        --adopt-base) [ "$adopt_base" = no ] || usage; adopt_base=yes; shift ;;
        --no-base) [ "$no_base" = no ] || usage; no_base=yes; shift ;;
        --gray) [ "$gray" = no ] || usage; gray=yes; shift ;;
        *) usage ;;
    esac
done
[ "$replace_binaries" = no ] || [ "$with_binaries" = yes ] ||
    die '--replace-binaries only applies with bundled binaries (not --without-binaries)'
[ "$gray" = no ] || [ -n "$prefix_arg" ] ||
    die '--gray installs into the directory given by --prefix'
require_root
[ -z "$device_arg" ] || valid_device "$device_arg" || die "invalid device id: $device_arg"

if [ -z "$conf_source" ] && regular "$PKG_ROOT/config/android.conf"; then
    conf_source=$PKG_ROOT/config/android.conf
fi
conf_example=$PKG_ROOT/config/android.conf.example
conf_precheck=$conf_source
[ -n "$conf_precheck" ] || conf_precheck=$conf_example

# --- gray isolation (read-only, before the first write) ----------------------
# A gray install publishes files, creates state and proves a base config, so it
# must live beside the running installation and never on top of it. This runs
# before the default configuration is staged: a refused request has written
# nothing at all. The values are re-checked against the parsed configuration
# below, once conf_load has made them authoritative.
gray_prefix=
if [ "$gray" = yes ]; then
    [ "$no_base" = no ] ||
        die '--gray cannot be combined with --no-base: a copy without a proven base config has no use'
    gray_prefix=$(pm_resolve_path "$prefix_arg") ||
        die "cannot resolve --prefix: $prefix_arg"
    case $gray_prefix in
        ''|/) die "refusing to install into $gray_prefix" ;;
        /data|/data/adb) die "refusing to install into $gray_prefix" ;;
    esac
    gray_isolated \
        "$(conf_peek "$conf_precheck" PREFIX)" \
        "$(conf_peek "$conf_precheck" STATE_DIR)" \
        "$(conf_peek "$conf_precheck" INBOX_DIR)" \
        "$(conf_peek "$conf_precheck" LOG_DIR)"
    if regular "$PKG_ROOT/config/android.conf"; then
        # install.sh is running from an installed tree: that tree is live too.
        gray_isolated "$PKG_ROOT"
    fi
    if [ -e "$gray_prefix" ] || [ -L "$gray_prefix" ]; then
        [ -d "$gray_prefix" ] && [ ! -L "$gray_prefix" ] ||
            die "gray-isolation: --prefix $gray_prefix exists and is not a plain directory"
        regular "$gray_prefix/state/gray" ||
            die "gray-isolation: $gray_prefix exists but carries no gray marker (state/gray); install into a new directory"
    fi
fi

if [ -z "$conf_source" ]; then
    # No --config: the shipped example is the default. conf_load only accepts a
    # root-owned 0600/0400 file, so stage a private copy of it; the installed
    # PREFIX/config/android.conf is that same byte content.
    regular "$conf_example" ||
        die 'no configuration: pass --config FILE (start from config/android.conf.example)'
    conf_default=$(mktemp "${TMPDIR:-${PHONE_ROOT:-/data/local/tmp}}/android-conf.XXXXXXXX") ||
        die 'cannot stage the default configuration'
    if ! cp -- "$conf_example" "$conf_default" || ! chmod 0600 -- "$conf_default" ||
        ! chown 0:0 "$conf_default" 2>/dev/null; then
        rm -f -- "$conf_default" 2>/dev/null || :
        conf_default=
        die 'cannot stage the default configuration'
    fi
    conf_source=$conf_default
fi
cleanup_default_conf() {
    [ -z "$conf_default" ] || rm -f -- "$conf_default" 2>/dev/null || :
    conf_default=
    [ -z "$gray_conf" ] || rm -f -- "$gray_conf" 2>/dev/null || :
    gray_conf=
}
trap 'cleanup_default_conf' EXIT
trap 'cleanup_default_conf; exit 130' HUP INT TERM
conf_load "$conf_source"
conf_export

# The parsed configuration is now authoritative, so the isolation check runs
# again with the values that will actually be rebound below.
if [ "$gray" = yes ]; then
    gray_isolated "$PREFIX" "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR" "$PKG_ROOT"
fi

# A gray install places the package under the caller's --prefix and nothing
# else: no service.d hook, no firewall rule, no Xray. The configured
# PREFIX/STATE_DIR/INBOX_DIR/LOG_DIR are therefore rebound below the requested
# directory (PHONE_ROOT becomes its parent so the documented "paths live below
# PHONE_ROOT" invariant still holds), and a rebased copy of the configuration
# is what gets published - otherwise the installed bin/uninstall.sh would read
# the original roots and refuse (or delete the wrong tree).
if [ "$gray" = yes ]; then
    # Already resolved by the isolation preflight; a path that resolves
    # differently now is a changed filesystem, not the tree that was checked.
    gray_now=$(pm_resolve_path "$prefix_arg") ||
        die "cannot resolve --prefix: $prefix_arg"
    [ "$gray_now" = "$gray_prefix" ] ||
        die "gray-isolation: --prefix resolves to $gray_now, not the $gray_prefix that was checked"
    case $gray_prefix in
        ''|/) die "refusing to install into $gray_prefix" ;;
        /data|/data/adb) die "refusing to install into $gray_prefix" ;;
    esac
    PREFIX=$gray_prefix
    case $PREFIX in
        */*) PHONE_ROOT=${PREFIX%/*} ;;
        *) PHONE_ROOT=/ ;;
    esac
    [ -n "$PHONE_ROOT" ] || PHONE_ROOT=/
    STATE_DIR=$PREFIX/state
    INBOX_DIR=$PREFIX/inbox
    LOG_DIR=$PREFIX/logs
    if [ "$with_binaries" = yes ]; then
        # Bundled binaries belong to the gray tree; the configured device paths
        # are never written by a gray install.
        XRAY_BIN=$PREFIX/bin/xray
        JQ_BIN=$PREFIX/bin/jq
    fi
    conf_derive
    conf_export
    if ! gray_conf=$(mktemp "${TMPDIR:-$PHONE_ROOT}/android-gray-conf.XXXXXXXX"); then
        die 'cannot stage the gray configuration'
    fi
    conf_rebase "$conf_source" "$gray_conf" || die 'cannot write the gray configuration'
    chmod 0600 -- "$gray_conf" || die 'cannot secure the gray configuration'
    chown 0:0 "$gray_conf" 2>/dev/null || :
    conf_source=$gray_conf
fi

prefix_target_ok "$PREFIX"
[ "$gray" = yes ] || [ -z "$prefix_arg" ] ||
    [ "$(abs_dir "$prefix_arg")" = "$PREFIX" ] ||
    die "PREFIX in $conf_source ($PREFIX) does not match --prefix $prefix_arg"
case $PREFIX in
    /|/data|/data/adb) die "refusing to install into $PREFIX" ;;
esac
# The kernel flock contract resolves busybox and the shell applets from PATH.
PATH=${BUSYBOX_BIN%/*}:$SYSTEM_BIN:$PATH
export PATH
have_tool "$BUSYBOX_BIN" || die "required executable not found: BUSYBOX_BIN=$BUSYBOX_BIN"
have_tool "$SYSTEM_BIN/sh" || die "required executable not found: $SYSTEM_BIN/sh"
# The contract and hooks use these applets by name; "busybox exists" is not
# the same claim as "every applet this package calls exists".
_bb_applets=$(bb --list 2>/dev/null) || die 'cannot enumerate BusyBox applets'
for _bb_app in tr awk cat chmod chown cmp cp cut date dirname find grep id \
    mkdir mktemp mv od rm sed sha256sum sleep sort stat tail tr wc; do
    printf '%s\n' "$_bb_applets" | bb grep -qx "$_bb_app" ||
        die "BusyBox applet missing: $_bb_app"
done

# --- trust the bundle before touching the system -----------------------------
manifest_verify "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
manifest_extra_check "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
[ -d "$PKG_ROOT/contract" ] || die 'bundle has no contract/ directory'
for lib in digest.sh lock.sh receipt.sh state.sh; do
    regular "$PKG_ROOT/contract/$lib" || die "bundle has no contract/$lib"
done
regular "$PKG_ROOT/core/apply-v11.sh" || die 'bundle has no core/apply-v11.sh'
regular "$PKG_ROOT/core/build.jq" || die 'bundle has no core/build.jq'
regular "$PKG_ROOT/core/base-config.jq" || die 'bundle has no core/base-config.jq'
regular "$PKG_ROOT/platform/android/v11-hooks.sh" || die 'bundle has no platform/android/v11-hooks.sh'

vendor_dir=
if [ "$with_binaries" = yes ]; then
    vendor_dir=$PKG_ROOT/vendor/android/arm64
    [ -d "$vendor_dir" ] && [ ! -L "$vendor_dir" ] || die 'bundle has no vendor/android/arm64 directory'
fi

# --- config key set must match the schema -----------------------------------
schema=$PKG_ROOT/config/android.conf.schema.json
[ -f "$schema" ] || die 'missing config/android.conf.schema.json'
key_tmp=$(bb mktemp) || die 'cannot stage key list'
schema_tmp=$(bb mktemp) || { bb rm -f -- "$key_tmp"; die 'cannot stage schema list'; }
schema_jq= saved_jq_bin=$JQ_BIN
if ! have_tool "$JQ_BIN"; then
    if [ "$with_binaries" != yes ]; then
        bb rm -f -- "$key_tmp" "$schema_tmp"
        die "required executable not found: JQ_BIN=$JQ_BIN (install jq or use --with-binaries)"
    fi
    schema_jq=$(bb mktemp) || { bb rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot stage jq for the schema check'; }
    if ! bb cp -- "$vendor_dir/jq" "$schema_jq" || ! bb chmod 0755 "$schema_jq"; then
        bb rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"
        die 'cannot stage bundled jq for the schema check'
    fi
    JQ_BIN=$schema_jq
fi
conf_keys | bb sort > "$key_tmp" || { bb rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot write key list'; }
"$JQ_BIN" -er '.required | sort[]' "$schema" 2>/dev/null | bb sort > "$schema_tmp" ||
    { bb rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot read schema required keys'; }
JQ_BIN=$saved_jq_bin
[ -z "$schema_jq" ] || bb rm -f -- "$schema_jq"
if ! bb cmp -s "$key_tmp" "$schema_tmp"; then
    bb rm -f -- "$key_tmp" "$schema_tmp"
    die 'lib/paths.sh and config/android.conf.schema.json disagree on the key set'
fi
bb rm -f -- "$key_tmp" "$schema_tmp"

if [ "$with_binaries" = no ]; then
    for dep in XRAY_BIN JQ_BIN; do
        eval "dep_path=\$$dep"
        have_tool "$dep_path" || die "required executable not found: $dep=$dep_path (or install with --with-binaries)"
    done
fi

# --- read-only preflight -----------------------------------------------------
pre_iid=
pre_load_iid() {
    pre_iid=
    if regular "$STATE/install-id"; then
        pre_iid=$(bb sed -n '1p' "$STATE/install-id" 2>/dev/null | bb tr -d '\r') || pre_iid=
        case $pre_iid in ''|*[!0-9a-f]*) pre_iid= ;; esac
        if [ "${#pre_iid}" -ne 32 ]; then pre_iid=; fi
    fi
}
pre_load_iid

pre_payload_ok() { # SRC DST
    _pp_src=$1 _pp_dst=$2
    absent "$_pp_dst" && return 0
    regular "$_pp_dst" || die "refusing to replace non-regular path: $_pp_dst"
    bb cmp -s -- "$_pp_src" "$_pp_dst" ||
        die "refusing to replace different content: $_pp_dst (use upgrade.sh)"
}

pre_binary_ok() { # SRC DST
    _pb_src=$1 _pb_dst=$2
    absent "$_pb_dst" && return 0
    regular "$_pb_dst" || die "refusing to replace non-regular path: $_pb_dst"
    [ "$(sha256_of "$_pb_dst")" = "$(sha256_of "$_pb_src")" ] && return 0
    [ "$replace_binaries" = yes ] ||
        die "binary differs from the bundle: $_pb_dst (re-run with --replace-binaries)"
}

pre_hook_ok() {
    absent "$BOOT_HOOK" && return 0
    regular "$BOOT_HOOK" || die "service.d path is not a regular file: $BOOT_HOOK"
    _ph_tmp=$(bb mktemp "$PHONE_ROOT/.hookcheck.XXXXXXXX") || die 'cannot stage the service hook check'
    if ! conf_render "$PKG_ROOT/platform/android/service-hook.sh.in" "$_ph_tmp"; then
        bb rm -f -- "$_ph_tmp"; die 'cannot render platform/android/service-hook.sh.in'
    fi
    if bb cmp -s -- "$_ph_tmp" "$BOOT_HOOK"; then
        bb rm -f -- "$_ph_tmp"; return 0
    fi
    _ph_prev=
    if regular "$INSTALLED_MANIFEST"; then
        _ph_prev=$(bb awk -v p="$BOOT_HOOK" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || _ph_prev=
    fi
    if [ -z "$_ph_prev" ] || [ "$(sha256_of "$BOOT_HOOK")" != "$_ph_prev" ]; then
        bb rm -f -- "$_ph_tmp"
        die "refusing to replace an unmanaged service.d hook: $BOOT_HOOK"
    fi
    bb rm -f -- "$_ph_tmp"
}

preflight() {
    if [ -e "$PREFIX/config/android.conf" ] || [ -L "$PREFIX/config/android.conf" ]; then
        regular "$PREFIX/config/android.conf" ||
            die "configuration path is not a regular file: $PREFIX/config/android.conf"
        bb cmp -s -- "$conf_source" "$PREFIX/config/android.conf" ||
            die "installed configuration differs: $PREFIX/config/android.conf (edit that file instead)"
    fi
    for _pf_obj in "$INSTALLED_MANIFEST" "$DEVICE_FILE" "$PARAMS_FILE" \
        "$SYNC_MODE_FILE" "$XRAY_SERVICE_STAT"; do
        if [ -e "$_pf_obj" ] || [ -L "$_pf_obj" ]; then
            regular "$_pf_obj" || die "state object is not a regular file: $_pf_obj"
        fi
    done
    if regular "$DEVICE_FILE"; then
        _pf_dev=$(bb sed -n '1p' "$DEVICE_FILE" | bb tr -d '\r') || die 'cannot read device id'
        valid_device "$_pf_dev" || die "invalid installed device id: $_pf_dev"
        [ -z "$device_arg" ] || [ "$device_arg" = "$_pf_dev" ] ||
            die "this installation belongs to device $_pf_dev"
    else
        [ -n "$device_arg" ] || die 'first install requires --device ID'
    fi
    if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
        regular "$CONFIG" || die "base config is not a regular file: $CONFIG"
        # Before the first publish, a bundled Xray may be the only one present.
        _pf_xray=$XRAY_BIN
        have_tool "$_pf_xray" || {
            [ "$with_binaries" = yes ] && _pf_xray=$vendor_dir/xray || :
        }
        have_tool "$_pf_xray" || die "no Xray binary available to test $CONFIG"
        XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR; export XRAY_LOCATION_ASSET
        "$_pf_xray" run -test -format=json -config "$CONFIG" >/dev/null 2>&1 ||
            die "existing base config fails xray run -test: $CONFIG"
    fi
    while IFS= read -r _pf_line || [ -n "$_pf_line" ]; do
        case $_pf_line in ''|'#'*) continue ;; esac
        _pf_rel=${_pf_line##* }
        case $_pf_rel in vendor/*|MANIFEST.sha256) continue ;; esac
        pm_path_safe "$PREFIX/$_pf_rel" || die "unsafe payload path: $PREFIX/$_pf_rel"
        pre_payload_ok "$PKG_ROOT/$_pf_rel" "$PREFIX/$_pf_rel"
    done < "$PKG_ROOT/MANIFEST.sha256"
    pre_payload_ok "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256"
    if [ "$with_binaries" = yes ]; then
        pre_binary_ok "$vendor_dir/xray" "$XRAY_BIN"
        pre_binary_ok "$vendor_dir/jq" "$JQ_BIN"
        pre_binary_ok "$vendor_dir/geoip.dat" "$XRAY_ASSET_DIR/geoip.dat"
        pre_binary_ok "$vendor_dir/geosite.dat" "$XRAY_ASSET_DIR/geosite.dat"
    fi
    # A gray install never writes the boot hook, so the hook preflight (and the
    # unmanaged-hook refusal that guards a real service.d path) does not apply.
    [ "$gray" = yes ] || pre_hook_ok
    # The flush probe writes one throwaway file, so it is given a private
    # scratch directory this installer creates and removes again - never
    # PHONE_ROOT itself, whose entries belong to the operator (gray audit).
    # A real installation stages under its own state root: it is created here
    # (still empty - no record exists yet) so the proof never depends on the
    # caller's TMPDIR. A gray tree must not write into its state at all, so it
    # uses the caller-provided TMPDIR (or PM_TMPROOT) instead.
    _ps_scratch=
    if [ "$gray" = yes ]; then
        _ps_base=${PM_TMPROOT:-${TMPDIR:-}}
    else
        if [ ! -d "$STATE" ]; then
            bb mkdir -p -m 0700 -- "$STATE" || die "cannot create $STATE"
        fi
        [ -d "$STATE" ] && [ ! -L "$STATE" ] || die "not a directory: $STATE"
        _ps_base=$STATE
    fi
    [ -n "$_ps_base" ] && [ -d "$_ps_base" ] ||
        die 'cannot prove sync capability (no private scratch directory for the sync probe; set TMPDIR)'
    _ps_scratch=$(bb mktemp -d "${_ps_base%/}/.tmp-sync.XXXXXXXX") ||
        die 'cannot create a private directory for the sync probe'
    pre_sync=$(pm_sync_probe "$_ps_scratch" 2>/dev/null) || pre_sync=
    bb rm -rf -- "$_ps_scratch" 2>/dev/null || :
    _ps_scratch=
    case $pre_sync in
        file|global) ;;
        *) die 'cannot prove sync capability (sync FILE and global sync both failed; refusing to install)' ;;
    esac
}

# --- transaction lock capability (proved before the first write) -------------
# "flock exists" and "flock excludes a second holder on this filesystem" are
# different claims, and the transaction lock is only usable with the second. The
# proof is taken here, while the only things written so far are the caller's own
# private staging files (removed on exit): a device that cannot pass it is
# refused with 76 before the package tree, the state directory or the payload
# exist. The probe creates and removes one private file in the probed directory
# and never touches state/apply.lock.
#
# The probed directory is STATE when it already exists, otherwise its nearest
# existing ancestor - the filesystem mkdir would create STATE on, since mkdir
# never crosses a mount. A lock file that turns unusable after this proof (it
# disappeared, was replaced, or descriptor 9 was handed in) still answers 76 and
# the transaction does not run; only the pre-created state directory can remain.
lock_probe_dir() { # DIR -> an existing directory on DIR's filesystem
    _lpd=${1:-}
    while [ -n "$_lpd" ] && [ "$_lpd" != / ]; do
        if [ -d "$_lpd" ] && [ ! -L "$_lpd" ]; then printf '%s\n' "$_lpd"; return 0; fi
        _lpd=${_lpd%/*}
    done
    printf '/\n'
}
if pm_fd_is_open "$PM_LOCK_FD"; then
    printf 'proxy-package: %s\n' \
        "descriptor $PM_LOCK_FD is already open; refusing to use it as the transaction lock" >&2
    exit 76
fi
if ! pm_lock_capability "$(lock_probe_dir "$STATE")"; then
    printf 'proxy-package: %s\n' 'flock cannot be proven on the state filesystem' >&2
    exit 76
fi

[ -d "$PHONE_ROOT" ] || bb mkdir -m 0700 -- "$PHONE_ROOT" || die "cannot create $PHONE_ROOT"
preflight

# --- private tree -----------------------------------------------------------
for dir in "$PHONE_ROOT" "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" \
    "$PREFIX/docs" "$PREFIX/contract" "$PREFIX/core" "$PREFIX/schema" "$PREFIX/platform" \
    "$STATE" "$INBOX" "$LOG_DIR"; do
    if [ ! -e "$dir" ]; then
        bb mkdir -p -m 0700 -- "$dir" || die "cannot create $dir"
    fi
    [ -d "$dir" ] && [ ! -L "$dir" ] || die "not a directory: $dir"
done
# SERVICE_D_DIR belongs to the phone's boot hook layout; a gray install must
# not create (or touch) it.
if [ "$gray" = no ]; then
    if [ ! -e "$SERVICE_D_DIR" ]; then
        bb mkdir -p -m 0700 -- "$SERVICE_D_DIR" || die "cannot create $SERVICE_D_DIR"
    fi
    [ -d "$SERVICE_D_DIR" ] && [ ! -L "$SERVICE_D_DIR" ] || die "not a directory: $SERVICE_D_DIR"
fi
for dir in "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" "$PREFIX/docs" \
    "$PREFIX/contract" "$PREFIX/core" "$PREFIX/schema" "$PREFIX/platform"; do
    bb chmod 0755 -- "$dir" 2>/dev/null || :
done
for dir in "$STATE" "$INBOX" "$LOG_DIR"; do
    [ "$(file_mode "$dir")" = 700 ] || bb chmod 0700 -- "$dir" || die "cannot secure $dir"
    private_dir "$dir" || die "refusing non-private directory: $dir"
done

# The flush mode is proven before pm_state_init writes anything.
if [ ! -e "$SYNC_MODE_FILE" ] || [ -L "$SYNC_MODE_FILE" ] ||
    [ "$(bb sed -n '1p' "$SYNC_MODE_FILE" 2>/dev/null)" != "$pre_sync" ]; then
    _sm_tmp=$(bb mktemp "$STATE/.sync-mode.XXXXXXXX") || die 'cannot stage sync-mode'
    printf '%s\n' "$pre_sync" > "$_sm_tmp" || { bb rm -f -- "$_sm_tmp"; die 'cannot write sync-mode'; }
    bb chmod 600 -- "$_sm_tmp" && bb chown 0:0 "$_sm_tmp" ||
        { bb rm -f -- "$_sm_tmp"; die 'cannot secure sync-mode'; }
    sync >/dev/null 2>&1 || :
    bb mv -fT -- "$_sm_tmp" "$SYNC_MODE_FILE" || { bb rm -f -- "$_sm_tmp"; die 'cannot publish sync-mode'; }
    sync >/dev/null 2>&1 || :
fi
pm_state_init "$STATE" || die 'cannot initialise state directory'
# The gray marker is what a later --gray install checks before adopting an
# existing directory. It is state, and uninstall keeps state, so a gray tree
# stays recognisable after its payload is removed.
if [ "$gray" = yes ] && ! regular "$STATE/gray"; then
    _gm_tmp=$(bb mktemp "$STATE/.gray.XXXXXXXX") || die 'cannot stage the gray marker'
    if ! printf 'schema=1\n' > "$_gm_tmp" || ! bb chmod 600 -- "$_gm_tmp" ||
        ! bb chown 0:0 "$_gm_tmp" || ! bb mv -fT -- "$_gm_tmp" "$STATE/gray"; then
        bb rm -f -- "$_gm_tmp"
        die 'cannot write the gray marker'
    fi
fi
if [ -L "$STATE/apply.lock" ] || { [ -e "$STATE/apply.lock" ] && [ ! -f "$STATE/apply.lock" ]; }; then
    die 'transaction lock is not a regular file; refusing to use it'
fi

# ------------------------------------------------------------------ helpers
NEXT_MANIFEST=
mani_write() { # PATH OWNER_CLASS
    _mw_sum=$(sha256_of "$1") || die "cannot hash $1"
    _mw_mode=$(file_mode "$1") || die "cannot stat $1"
    _mw_ident=$(file_ident "$1") || die "cannot identify $1"
    printf '%s %s %s %s %s %s\n' "$_mw_sum" "$_mw_mode" "$1" "$install_id" "$2" "$_mw_ident" >> "$NEXT_MANIFEST"
}

install_vendor_binary() { # SRC DST MODE
    ivb_src=$1 ivb_dst=$2 ivb_mode=$3
    regular "$ivb_src" || die "bundled binary missing: $ivb_src"
    case $ivb_dst in /*) ;; *) die "binary destination is not absolute: $ivb_dst" ;; esac
    ivb_dir=${ivb_dst%/*}
    [ -n "$ivb_dir" ] || die "invalid binary destination: $ivb_dst"
    [ -e "$ivb_dir" ] || bb mkdir -p -m 0755 -- "$ivb_dir" || die "cannot create $ivb_dir"
    [ -d "$ivb_dir" ] && [ ! -L "$ivb_dir" ] || die "binary directory is not a plain directory: $ivb_dir"
    if [ -e "$ivb_dst" ] || [ -L "$ivb_dst" ]; then
        regular "$ivb_dst" || die "refusing to replace non-regular path: $ivb_dst"
        if [ "$(sha256_of "$ivb_dst")" = "$(sha256_of "$ivb_src")" ]; then
            [ "$(file_mode "$ivb_dst")" = "$ivb_mode" ] || bb chmod "$ivb_mode" -- "$ivb_dst" ||
                die "cannot set mode on $ivb_dst"
            mani_write "$ivb_dst" package
            return 0
        fi
        [ "$replace_binaries" = yes ] ||
            die "binary differs from the bundle: $ivb_dst (re-run with --replace-binaries)"
    fi
    ivb_tmp=$(bb mktemp "$ivb_dir/.vendor.XXXXXXXX") || die "cannot stage $ivb_dst"
    if ! bb cp -- "$ivb_src" "$ivb_tmp" || ! bb chmod "$ivb_mode" "$ivb_tmp" ||
        ! bb chown 0:0 "$ivb_tmp" || ! bb mv -fT -- "$ivb_tmp" "$ivb_dst"; then
        bb rm -f -- "$ivb_tmp"; die "cannot install $ivb_dst"
    fi
    [ "$(sha256_of "$ivb_dst")" = "$(sha256_of "$ivb_src")" ] ||
        die "installed binary does not match its source: $ivb_dst"
    mani_write "$ivb_dst" package
}

install_body() {
    pre_load_iid
    preflight
    # Holding state/apply.lock already excludes every other transaction.
    NEXT_MANIFEST=$STATE/.installed.new
    : > "$NEXT_MANIFEST" || die 'cannot stage installation record'

    # --- operator configuration --------------------------------------------
    conf_dst=$PREFIX/config/android.conf
    if [ -e "$conf_dst" ] || [ -L "$conf_dst" ]; then
        regular "$conf_dst" || die "configuration path is not a regular file: $conf_dst"
        bb cmp -s -- "$conf_source" "$conf_dst" ||
            die "installed configuration differs: $conf_dst (edit that file instead)"
        [ "$(file_mode "$conf_dst")" = 600 ] || bb chmod 0600 -- "$conf_dst" || die "cannot secure $conf_dst"
    else
        publish_file "$conf_source" "$conf_dst" 600
    fi

    # --- state identity and params -----------------------------------------
    install_id=$(pm_state_install_id "$STATE" --create) || die 'cannot create state/install-id'
    case $install_id in ''|*[!0-9a-f]*) die 'corrupt state/install-id' ;; esac
    [ "${#install_id}" -eq 32 ] || die 'corrupt state/install-id'

    if ! regular "$PARAMS_FILE"; then
        printf 'health_port=%s\000http_port=%s\000log_dir=%s\000platform=android\000socks_port=%s\000tproxy_port=%s\000' \
            "$HEALTH_PORT" "$HTTP_PORT" "$LOG_DIR" "$SOCKS_PORT" "$TPROXY_PORT" > "$PARAMS_FILE" ||
            die 'cannot write params file'
    fi
    bb chmod 600 -- "$PARAMS_FILE" || die 'cannot secure params file'

    # --- payload ------------------------------------------------------------
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in ''|'#'*) continue ;; esac
        rel=${line##* }
        case $rel in vendor/*|MANIFEST.sha256) continue ;; esac
        case $rel in */*) bb mkdir -p -- "$PREFIX/${rel%/*}" || die "cannot create $PREFIX/${rel%/*}" ;; esac
    done < "$PKG_ROOT/MANIFEST.sha256"
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in ''|'#'*) continue ;; esac
        mode=${line#* }; mode=${mode%% *}
        rel=${line##* }
        case $rel in vendor/*|MANIFEST.sha256) continue ;; esac
        publish_file "$PKG_ROOT/$rel" "$PREFIX/$rel" "$mode"
        mani_write "$PREFIX/$rel" package
    done < "$PKG_ROOT/MANIFEST.sha256"
    publish_file "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256" 644
    mani_write "$PREFIX/MANIFEST.sha256" package

    # --- bundled binaries ---------------------------------------------------
    if [ "$with_binaries" = yes ]; then
        install_vendor_binary "$vendor_dir/xray" "$XRAY_BIN" 755
        install_vendor_binary "$vendor_dir/jq" "$JQ_BIN" 755
        install_vendor_binary "$vendor_dir/geoip.dat" "$XRAY_ASSET_DIR/geoip.dat" 644
        install_vendor_binary "$vendor_dir/geosite.dat" "$XRAY_ASSET_DIR/geosite.dat" 644
        have_tool "$XRAY_BIN" || die "installed xray is not executable: $XRAY_BIN"
        "$XRAY_BIN" version >/dev/null 2>&1 || die "installed xray failed its self-check: $XRAY_BIN version"
        "$JQ_BIN" --version >/dev/null 2>&1 || die "installed jq failed its self-check: $JQ_BIN --version"
    fi

    # --- device id ----------------------------------------------------------
    if regular "$DEVICE_FILE"; then
        installed_device=$(bb sed -n '1p' "$DEVICE_FILE" | bb tr -d '\r') || die 'cannot read device id'
        valid_device "$installed_device" || die "invalid installed device id: $installed_device"
        [ -z "$device_arg" ] || [ "$device_arg" = "$installed_device" ] ||
            die "this installation belongs to device $installed_device"
        device=$installed_device
    else
        [ -n "$device_arg" ] || die 'first install requires --device ID'
        device_tmp=$(bb mktemp "$STATE/.device.XXXXXXXX") || die 'cannot stage device id'
        if ! printf '%s\n' "$device_arg" > "$device_tmp" || ! bb chmod 0600 "$device_tmp" ||
            ! bb chown 0:0 "$device_tmp" || ! bb mv -fT -- "$device_tmp" "$DEVICE_FILE"; then
            bb rm -f -- "$device_tmp"; die 'cannot write device id'
        fi
        device=$device_arg
    fi

    # --- base config --------------------------------------------------------
    if [ ! -e "$CONFIG" ] && [ ! -L "$CONFIG" ]; then
        if [ "$no_base" = yes ]; then
            note "base config not generated (--no-base): $CONFIG"
        else
            base_tmp=$(bb mktemp "$STATE/.base.XXXXXXXX") || die 'cannot stage base config'
            if ! "$JQ_BIN" -n --arg log "$LOG_DIR" \
                    --argjson socks "$SOCKS_PORT" --argjson http "$HTTP_PORT" \
                    --argjson health "$HEALTH_PORT" --argjson tproxy "$TPROXY_PORT" \
                    -f "$PKG_ROOT/core/base-config.jq" > "$base_tmp" 2>/dev/null; then
                bb rm -f -- "$base_tmp"; die 'cannot render core/base-config.jq'
            fi
            XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR; export XRAY_LOCATION_ASSET
            "$XRAY_BIN" run -test -format=json -config "$base_tmp" >/dev/null 2>&1 || {
                bb rm -f -- "$base_tmp"; die 'generated base config fails xray run -test'
            }
            bb chmod 600 -- "$base_tmp" || { bb rm -f -- "$base_tmp"; die 'cannot secure base config'; }
            bb chown 0:0 "$base_tmp" || { bb rm -f -- "$base_tmp"; die 'cannot own base config'; }
            bb mv -fT -- "$base_tmp" "$CONFIG" || { bb rm -f -- "$base_tmp"; die 'cannot publish base config'; }
            mani_write "$CONFIG" package
        fi
    else
        regular "$CONFIG" || die "base config is not a regular file: $CONFIG"
        XRAY_LOCATION_ASSET=$XRAY_ASSET_DIR; export XRAY_LOCATION_ASSET
        "$XRAY_BIN" run -test -format=json -config "$CONFIG" >/dev/null 2>&1 ||
            die "existing base config fails xray run -test: $CONFIG"
        if manifest_record_matches "$INSTALLED_MANIFEST" "$CONFIG" "$install_id"; then
            case $MANIFEST_OWNER in
                adopted) mani_write "$CONFIG" adopted ;;
                operator)
                    if [ "$adopt_base" = yes ]; then
                        adopt_backup "$CONFIG" base.json >/dev/null || die 'cannot back up base config'
                        mani_write "$CONFIG" adopted
                    else
                        mani_write "$CONFIG" operator
                    fi ;;
                *) mani_write "$CONFIG" package ;;
            esac
        elif [ "$adopt_base" = yes ]; then
            adopt_backup "$CONFIG" base.json >/dev/null || die 'cannot back up base config'
            mani_write "$CONFIG" adopted
        else
            mani_write "$CONFIG" operator
        fi
    fi

    # --- firewall baseline (before the package may own the plane) -----------
    # A real install records what the device's rules look like *now*; the
    # transaction refuses to take the plane over when they no longer match
    # (platform/android/v11-hooks.sh -> firewall-baseline.sh --check). A gray
    # install never reads or changes kernel rules, so it records nothing.
    if [ "$gray" = no ]; then
        if regular "$STATE/firewall-plane"; then
            note 'the package already owns a firewall plane; keeping the recorded baseline'
        else
            base_tool=$PKG_ROOT/platform/android/firewall-baseline.sh
            regular "$base_tool" || die 'bundle has no platform/android/firewall-baseline.sh'
            if ! "$ANDROID_SH" "$base_tool" --config "$conf_dst" \
                    capture "$STATE/firewall-baseline.json" >/dev/null 2>&1; then
                die 'cannot record the firewall baseline (iptables/ip/sysctl or jq unavailable); fix that and run bin/install.sh again'
            fi
            bb chmod 600 -- "$STATE/firewall-baseline.json" || die 'cannot secure the firewall baseline'
            note "recorded the firewall baseline: $STATE/firewall-baseline.json"
        fi
    fi

    # --- rendered service.d hook -------------------------------------------
    # The hook is a derived artifact: identical bytes are accepted, a changed
    # one is replaced only while its current bytes still match its record.
    # A gray install writes no hook at all: it is not wired into boot.
    if [ "$gray" = no ]; then
        hook_src=$PKG_ROOT/platform/android/service-hook.sh.in
        regular "$hook_src" || die 'missing platform/android/service-hook.sh.in'
        hook_tmp=$(bb mktemp "$STATE/.hook.XXXXXXXX") || die 'cannot stage the service hook'
        conf_render "$hook_src" "$hook_tmp" || { bb rm -f -- "$hook_tmp"; die 'cannot render the service hook'; }
        bb chmod 0755 -- "$hook_tmp" || { bb rm -f -- "$hook_tmp"; die 'cannot set hook mode'; }
        if [ -e "$BOOT_HOOK" ] || [ -L "$BOOT_HOOK" ]; then
            regular "$BOOT_HOOK" || { bb rm -f -- "$hook_tmp"; die "service.d path is not a regular file: $BOOT_HOOK"; }
            if ! bb cmp -s -- "$hook_tmp" "$BOOT_HOOK"; then
                prev=
                if regular "$INSTALLED_MANIFEST"; then
                    prev=$(bb awk -v p="$BOOT_HOOK" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || prev=
                fi
                [ -n "$prev" ] && [ "$(sha256_of "$BOOT_HOOK")" = "$prev" ] ||
                    { bb rm -f -- "$hook_tmp"; die "refusing to replace an unmanaged hook: $BOOT_HOOK"; }
                bb chown 0:0 "$hook_tmp" || { bb rm -f -- "$hook_tmp"; die 'cannot chown the service hook'; }
                bb mv -fT -- "$hook_tmp" "$BOOT_HOOK" || { bb rm -f -- "$hook_tmp"; die 'cannot publish the service hook'; }
            else
                bb rm -f -- "$hook_tmp"
                [ "$(file_mode "$BOOT_HOOK")" = 755 ] || bb chmod 0755 -- "$BOOT_HOOK" ||
                    die 'cannot set hook mode'
            fi
        else
            bb chown 0:0 "$hook_tmp" || { bb rm -f -- "$hook_tmp"; die 'cannot chown the service hook'; }
            bb mv -fT -- "$hook_tmp" "$BOOT_HOOK" || { bb rm -f -- "$hook_tmp"; die 'cannot publish the service hook'; }
        fi
        regular "$BOOT_HOOK" && [ "$(file_mode "$BOOT_HOOK")" = 755 ] ||
            die 'published service hook has the wrong mode'
        mani_write "$BOOT_HOOK" package
    fi

    # --- publish the record -------------------------------------------------
    bb sort -o "$NEXT_MANIFEST" "$NEXT_MANIFEST" || die 'cannot sort installation record'
    if ! bb chmod 0600 "$NEXT_MANIFEST" || ! bb chown 0:0 "$NEXT_MANIFEST" ||
        ! bb mv -fT -- "$NEXT_MANIFEST" "$INSTALLED_MANIFEST"; then
        die 'cannot write installation record'
    fi
    NEXT_MANIFEST=
    bb sync 2>/dev/null || true

    if [ -e "$CONFIG" ]; then base=present; else base=missing; fi
    if [ "$gray" = yes ]; then
        # The gray result is deliberately a different, machine-readable line:
        # a gray tree is a package on disk, not an installed service.
        printf 'proxy-package: gray install: prefix=%s base=%s\n' "$PREFIX" "$base"
        printf 'proxy-package: gray result: hooks=none firewall=untouched xray-test=%s service=not-started\n' \
            "$([ "$base" = present ] && printf pass || printf skipped)"
        printf 'proxy-package: gray mode is not wired into boot; %s\n' \
            'run it explicitly or remove it with bin/uninstall.sh'
        return 0
    fi
    printf 'proxy-package: installed %s into %s\n' \
        "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" "$PREFIX"
    printf 'proxy-package: device=%s base=%s\n' "$device" "$base"
    printf '%s\n' 'proxy-package: no service started; the service.d hook starts the guard at next boot'
    [ "$base" = present ] || [ "$no_base" = yes ] ||
        printf '%s\n' "proxy-package: base config missing; run bin/install.sh again without --no-base"
    printf 'proxy-package: start now with: %s %s\n' "$ANDROID_SH" "$BOOT_HOOK"
    printf '%s\n' 'proxy-package: next: bin/apply.sh (apply a published bundle); bin/status.sh (health)'
}

install_rc=0
pm_lock_run "$STATE/apply.lock" install_body && install_rc=0 || install_rc=$?
case $install_rc in
    0) exit 0 ;;
    75) die 'another install, upgrade, uninstall or apply is running' ;;
    76) printf 'proxy-package: %s\n' 'transaction lock unavailable (the transaction did not run)' >&2; exit 76 ;;
    *) exit "$install_rc" ;;
esac
