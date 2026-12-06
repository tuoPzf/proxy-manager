#!/bin/sh
# Install the package into the prefix named by its own configuration (v1.1
# stage B).
#
#   bin/install.sh --config FILE [--device ID] [--prefix DIR] [--update-units]
#                  [--with-binaries|--without-binaries] [--replace-binaries]
#                  [--adopt-service] [--adopt-base]
#
# The configuration declares every path and unit name the package uses. Install
# publishes the code, the v1.1 contract (contract/) and engine
# (core/apply-v11.sh), the bundled Xray/jq/curl/geo payload (unless
# --without-binaries), the base config, the three package units, the logrotate
# fragment and the Xray geo-asset drop-in. It then re-runs daemon-reload.
#
# Bundled binaries are package objects: with --with-binaries (the default) the
# vended xray/jq/curl are published under $PREFIX/bin and the geo data under
# $PREFIX/share/xray, and the *installed* configuration is rendered to name
# those paths. A host that already owns /usr/bin/jq, /usr/bin/curl or an Xray
# asset directory therefore cannot block a first install, and nothing outside
# $PREFIX is written. The runtime and the rendered units take these absolute
# paths from the configuration, never from PATH.
#
# --without-binaries is the old behaviour: the configured (system) paths are
# used and each of XRAY_BIN/JQ_BIN/CURL_BIN must already exist and be
# executable. --replace-binaries keeps its old meaning: write the destinations
# named in the configuration, which is the only way to target a path outside
# $PREFIX; that write still requires this installation's identity record, so a
# first install can never adopt or overwrite a foreign system file.
#
# Every write happens inside one transaction: one kernel flock
# (state/apply.lock) covers the whole body, and every directory creation,
# permission change, replaced file and started service is recorded in a
# journal. A failure rolls the journal back in reverse order, so a refused or
# interrupted install leaves the host as it found it. The only objects created
# before the lock is taken are the state root and its (empty) lock file, which
# the kernel lock itself needs; they are journalled too and removed again when
# the lock could not be taken.
#
# Existing objects are only replaced after an identity CAS (install id, owner
# class, sha256, mode and dev:ino, all from state/installed.manifest) that is
# re-proven immediately before the replacement. A byte-identical file that this
# installation does not record is *not* adopted: the operator has to remove it
# (or adopt the service/base config explicitly), so no unowned object can slip
# into the package.
#
# v1.1 device initialisation:
#   state/install-id          random 32-hex, created once
#   state/installed.manifest  "sha256 mode path install_id owner_class dev:ino" per file
#   state/params              platform params byte string (platform=linux\0)
#   state/sync-mode           file|global, from a real `sync <file>` probe
#   BASE_CONFIG               generated from core/base-config.jq + xray -test
#                             when missing; an existing file is kept (adopt with
#                             --adopt-base)
#   Xray unit                 created + `enable --now` when missing; an existing
#                             unit is only upgraded when our manifest records its
#                             identity, otherwise refused unless --adopt-service
#                             (which captures the unit, ACLs, state and drop-in
#                             set, installs a drop-in takeover and restores all
#                             of it if the takeover cannot be completed)
#
# This installer never enables or starts the package's own guard/apply units;
# only a freshly created Xray unit is started, because a base config exists and
# the service would otherwise come up pointing nowhere.
#
# Test hooks (same convention as apply-v11's PM_FAIL_AT; convenience only):
#   PM_INSTALL_FAIL_AT=after-payload|before-manifest|after-start|before-replace|
#                     before-publish|adopt-capture-change
#
# Exit codes: 0 installed (or already identical), 1 refused, nothing changed.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/contract/state.sh"
. "$PKG_ROOT/contract/lock.sh"

# Install-root ownership and path safety, with no knowledge of any historical
# layout. A missing root is created; an existing one must be a plain, root-owned
# directory. When it already holds entries it is accepted only when this
# installation's record describes this exact root (a reinstall/upgrade), or when
# every entry is a name this installer itself creates or adopts: the package
# tree of an interrupted install, the operator's config/base files, and the
# configured STATE_DIR / INBOX_DIR / LOG_DIR. Anything else means the path
# belongs to something else and is refused before the first write. The
# per-object identity checks in preflight() remain the authority for recorded
# objects.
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

usage() {
    printf '%s\n' 'usage: install.sh [--config FILE] [--device ID] [--prefix DIR] [--update-units] [--with-binaries|--without-binaries] [--replace-binaries] [--adopt-service] [--adopt-base]' >&2
    exit 2
}
conf_source=
conf_default=
device_arg=
prefix_arg=
update_units=no
with_binaries=yes
replace_binaries=no
binaries_set=
adopt_service=no
adopt_base=no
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
        --update-units) [ "$update_units" = no ] || usage; update_units=yes; shift ;;
        --with-binaries) [ -z "$binaries_set" ] || usage; with_binaries=yes; binaries_set=yes; shift ;;
        --without-binaries) [ -z "$binaries_set" ] || usage; with_binaries=no; binaries_set=yes; shift ;;
        --replace-binaries) [ "$replace_binaries" = no ] || usage; replace_binaries=yes; shift ;;
        --adopt-service) [ "$adopt_service" = no ] || usage; adopt_service=yes; shift ;;
        --adopt-base) [ "$adopt_base" = no ] || usage; adopt_base=yes; shift ;;
        *) usage ;;
    esac
done
[ "$replace_binaries" = no ] || [ "$with_binaries" = yes ] ||
    die '--replace-binaries only applies with bundled binaries (not --without-binaries)'
require_root
[ -z "$device_arg" ] || valid_device "$device_arg" || die "invalid device id: $device_arg"

if [ -z "$conf_source" ] && regular "$PKG_ROOT/config/package.conf"; then
    conf_source=$PKG_ROOT/config/package.conf
fi
conf_example=$PKG_ROOT/config/package.conf.example
if [ -z "$conf_source" ]; then
    # No --config: the shipped example is the default. conf_load only accepts a
    # root-owned 0600/0400 file, so stage a private copy of it; the installed
    # PREFIX/config/package.conf is that same byte content.
    regular "$conf_example" ||
        die 'no configuration: pass --config FILE (start from config/package.conf.example)'
    conf_default=$(mktemp "${TMPDIR:-/tmp}/proxy-package-conf.XXXXXXXX") ||
        die 'cannot stage the default configuration'
    if ! cp -- "$conf_example" "$conf_default" || ! chmod 0600 -- "$conf_default"; then
        rm -f -- "$conf_default"
        conf_default=
        die 'cannot stage the default configuration'
    fi
    conf_source=$conf_default
fi
cleanup_default_conf() {
    [ -z "$conf_default" ] || rm -f -- "$conf_default"
    conf_default=
}
trap 'cleanup_default_conf' EXIT
trap 'cleanup_default_conf; exit 130' HUP INT TERM
conf_load "$conf_source"
conf_export
# Bundled destinations are package-owned: BIN_DIR and BUNDLE_ASSET_DIR are
# derived from PREFIX (lib/paths.sh), so a default install never writes a
# system path and a pre-existing /usr/bin/jq or /usr/bin/curl is irrelevant.
# --replace-binaries is the explicit opt-in to the paths named in the
# configuration (the old behaviour), which then still requires the identity
# record of this installation.
if [ "$with_binaries" = yes ] && [ "$replace_binaries" = no ]; then
    XRAY_BIN=$BIN_DIR/xray
    JQ_BIN=$BIN_DIR/jq
    CURL_BIN=$BIN_DIR/curl
    XRAY_ASSET_DIR=$BUNDLE_ASSET_DIR
    export XRAY_BIN JQ_BIN CURL_BIN XRAY_ASSET_DIR
fi
prefix_target_ok "$PREFIX"
[ -z "$prefix_arg" ] || [ "$(abs_dir "$prefix_arg")" = "$PREFIX" ] ||
    die "PREFIX in $conf_source ($PREFIX) does not match --prefix $prefix_arg"
case $PREFIX in
    /|/usr|/etc|/var|/opt|/root|/home) die "refusing to install into $PREFIX" ;;
esac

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

# --- bundled binary directory (chosen before JQ_BIN is trusted) --------------
vendor_arch= vendor_dir=
if [ "$with_binaries" = yes ]; then
    case $(uname -m) in
        x86_64 | amd64) vendor_arch=amd64 ;;
        aarch64 | arm64) vendor_arch=arm64 ;;
        *) die "no bundled binaries for architecture: $(uname -m) (use --without-binaries)" ;;
    esac
    vendor_dir=$PKG_ROOT/vendor/linux/$vendor_arch
    [ -d "$vendor_dir" ] && [ ! -L "$vendor_dir" ] || die "bundle has no vendor/linux/$vendor_arch directory"
fi

# --- config key set must match the schema -----------------------------------
schema=$PKG_ROOT/config/package.conf.schema.json
[ -f "$schema" ] || die 'missing config/package.conf.schema.json'
key_tmp=$(mktemp) || die 'cannot stage key list'
schema_tmp=$(mktemp) || { rm -f -- "$key_tmp"; die 'cannot stage schema list'; }
if [ "$with_binaries" = no ] && ! have_tool "$JQ_BIN"; then
    rm -f -- "$key_tmp" "$schema_tmp"
    die "required executable not found: JQ_BIN=$JQ_BIN (install jq or use --with-binaries)"
fi
schema_jq= saved_jq_bin=$JQ_BIN
if [ "$with_binaries" = yes ] && ! have_tool "$JQ_BIN"; then
    schema_jq=$(mktemp) || { rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot stage jq for the schema check'; }
    if ! cp "$vendor_dir/jq" "$schema_jq" || ! chmod 0755 "$schema_jq"; then
        rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"
        die 'cannot stage bundled jq for the schema check'
    fi
    JQ_BIN=$schema_jq
fi
conf_keys | LC_ALL=C sort > "$key_tmp" || { rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot write key list'; }
"$JQ_BIN" -er '.required | sort[]' "$schema" 2>/dev/null | LC_ALL=C sort > "$schema_tmp" ||
    { rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot read schema required keys'; }
JQ_BIN=$saved_jq_bin
[ -z "$schema_jq" ] || rm -f -- "$schema_jq"
if ! cmp -s "$key_tmp" "$schema_tmp"; then
    rm -f -- "$key_tmp" "$schema_tmp"
    die 'lib/paths.sh and config/package.conf.schema.json disagree on the key set'
fi
rm -f -- "$key_tmp" "$schema_tmp"

[ -d "$PKG_ROOT/platform/$PLATFORM" ] || die "missing platform adapter: platform/$PLATFORM"
for dep in SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN; do
    eval "dep_path=\$$dep"
    have_tool "$dep_path" || die "required executable not found: $dep=$dep_path"
done
if [ "$with_binaries" = no ]; then
    for dep in XRAY_BIN JQ_BIN CURL_BIN; do
        eval "dep_path=\$$dep"
        case $dep_path in
            "$BIN_DIR"/*)
                die "$dep=$dep_path is inside the package binary directory; --without-binaries uses system tools (install with --with-binaries for the bundled copies)" ;;
        esac
        have_tool "$dep_path" || die "required executable not found: $dep=$dep_path (or install with --with-binaries)"
    done
fi
[ -d "$SYSTEMD_UNIT_DIR" ] && [ ! -L "$SYSTEMD_UNIT_DIR" ] || die "SYSTEMD_UNIT_DIR is not a directory: $SYSTEMD_UNIT_DIR"
[ -d "$LOGROTATE_DIR" ] && [ ! -L "$LOGROTATE_DIR" ] || die "LOGROTATE_DIR is not a directory: $LOGROTATE_DIR"
"$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" --version >/dev/null 2>&1 ||
    die "SYSTEMCTL_BIN is not a working systemctl: $SYSTEMCTL_BIN"

# --- read-only preflight ----------------------------------------------------
# Every conflict and identity decision is taken before the first write. A
# refusal here leaves the host exactly as it was.
pre_iid=
pre_load_iid() {
    pre_iid=
    if regular "$STATE_DIR/install-id"; then
        pre_iid=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || pre_iid=
        case $pre_iid in ''|*[!0-9a-f]*) pre_iid= ;; esac
        if [ "${#pre_iid}" -ne 32 ]; then pre_iid=; fi
    fi
}
pre_load_iid

# An existing rendered object may only be replaced when this installation's
# record proves it. A byte-identical object that the record does not prove is
# refused as well: taking it over silently would be an unreviewed adoption.
pre_rendered_ok() { # SRC DST MODE
    _pr_src=$1 _pr_dst=$2 _pr_mode=$3
    absent "$_pr_dst" && return 0
    regular "$_pr_dst" || die "refusing non-regular path: $_pr_dst"
    render_differs "$_pr_src" "$_pr_dst" || {
        [ -n "$pre_iid" ] && manifest_is_ours "$INSTALLED_MANIFEST" "$_pr_dst" "$pre_iid" ||
            die "refusing to take over an identical file this installation does not record: $_pr_dst"
        return 0
    }
    [ "$update_units" = yes ] ||
        die "rendered $_pr_dst differs; re-run with --update-units to replace it"
    [ -n "$pre_iid" ] && manifest_is_ours "$INSTALLED_MANIFEST" "$_pr_dst" "$pre_iid" ||
        die "refusing --update-units: $_pr_dst is not a package object of this installation"
}

# Payload targets must either be absent or proven (by the installed record) to
# be this installation's own unchanged package object with identical bytes;
# different content is an operator edit and is never overwritten here.
pre_payload_ok() { # SRC DST
    _pp_src=$1 _pp_dst=$2
    absent "$_pp_dst" && return 0
    regular "$_pp_dst" || die "refusing to replace non-regular path: $_pp_dst"
    cmp -s -- "$_pp_src" "$_pp_dst" ||
        die "refusing to replace different content: $_pp_dst (use bin/upgrade.sh)"
    [ -n "$pre_iid" ] && manifest_is_ours "$INSTALLED_MANIFEST" "$_pp_dst" "$pre_iid" ||
        die "refusing to adopt an identical file this installation does not record: $_pp_dst (remove it or reinstall from a clean prefix)"
}

pre_binary_ok() { # SRC DST
    _pb_src=$1 _pb_dst=$2
    absent "$_pb_dst" && return 0
    regular "$_pb_dst" || die "refusing to replace non-regular path: $_pb_dst"
    if [ "$(sha256_of "$_pb_dst")" = "$(sha256_of "$_pb_src")" ]; then
        [ -n "$pre_iid" ] && manifest_is_ours "$INSTALLED_MANIFEST" "$_pb_dst" "$pre_iid" ||
            die "refusing to adopt an identical binary this installation does not record: $_pb_dst (remove it first)"
        return 0
    fi
    [ "$replace_binaries" = yes ] ||
        die "binary differs from the bundle: $_pb_dst (re-run with --replace-binaries)"
    [ -n "$pre_iid" ] && manifest_is_ours "$INSTALLED_MANIFEST" "$_pb_dst" "$pre_iid" ||
        die "refusing --replace-binaries: $_pb_dst is not an unchanged package object of this installation"
}

# The installed configuration is the operator's own file with only the bundled
# destinations rewritten: XRAY_BIN/JQ_BIN/CURL_BIN point into $PREFIX/bin and
# XRAY_ASSET_DIR into $PREFIX/share/xray. Every other byte (comments, ports,
# unit names, operator values) is preserved. --without-binaries and
# --replace-binaries publish the file unchanged.
conf_render_bundled() { # SRC DST
    if [ "$with_binaries" = yes ] && [ "$replace_binaries" = no ]; then
        sed -e "s|^XRAY_BIN=.*|XRAY_BIN=$XRAY_BIN|" \
            -e "s|^JQ_BIN=.*|JQ_BIN=$JQ_BIN|" \
            -e "s|^CURL_BIN=.*|CURL_BIN=$CURL_BIN|" \
            -e "s|^XRAY_ASSET_DIR=.*|XRAY_ASSET_DIR=$XRAY_ASSET_DIR|" \
            -- "$1" > "$2" || return 1
    else
        cp -- "$1" "$2" || return 1
    fi
    regular "$2"
}

preflight() {
    # A record that cannot be read completely must never drive a takeover.
    if [ -e "$INSTALLED_MANIFEST" ] || [ -L "$INSTALLED_MANIFEST" ]; then
        regular "$INSTALLED_MANIFEST" || die "installation record is not a regular file: $INSTALLED_MANIFEST"
        manifest_validate "$INSTALLED_MANIFEST" ||
            die "state/installed.manifest is malformed (five fields, unknown owner or bad identity); refusing"
    fi
    # operator configuration
    if [ -e "$PREFIX/config/package.conf" ] || [ -L "$PREFIX/config/package.conf" ]; then
        regular "$PREFIX/config/package.conf" ||
            die "configuration path is not a regular file: $PREFIX/config/package.conf"
        _pf_conf=$(mktemp "${TMPDIR:-/tmp}/.conf-render.XXXXXXXX") ||
            die 'cannot stage the rendered configuration'
        if ! conf_render_bundled "$conf_source" "$_pf_conf"; then
            rm -f -- "$_pf_conf"
            die 'cannot render the configuration for bundled binaries'
        fi
        if ! cmp -s -- "$_pf_conf" "$PREFIX/config/package.conf"; then
            # Migration from a system-path installation: the installed file is
            # exactly the source the operator published, so the only difference
            # is the bundled destinations this version renders. The locked body
            # replaces it (journalled, with a backup) instead of refusing.
            if ! cmp -s -- "$conf_source" "$PREFIX/config/package.conf"; then
                rm -f -- "$_pf_conf"
                die "installed configuration differs: $PREFIX/config/package.conf (edit that file instead of publishing a new one)"
            fi
        fi
        rm -f -- "$_pf_conf"
    fi
    # State objects we may rewrite must be plain files, never links/directories.
    for _pf_obj in "$INSTALLED_MANIFEST" "$DEVICE_FILE" "$PARAMS_FILE" \
        "$SYNC_MODE_FILE" "$XRAY_TARGET_ENV" "$XRAY_SERVICE_STAT"; do
        if [ -e "$_pf_obj" ] || [ -L "$_pf_obj" ]; then
            regular "$_pf_obj" || die "state object is not a regular file: $_pf_obj"
        fi
    done

    # device id
    if regular "$DEVICE_FILE"; then
        _pf_dev=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || die 'cannot read device id'
        valid_device "$_pf_dev" || die "invalid installed device id: $_pf_dev"
        [ -z "$device_arg" ] || [ "$device_arg" = "$_pf_dev" ] ||
            die "this installation belongs to device $_pf_dev"
    else
        [ -n "$device_arg" ] || die 'first install requires --device ID'
    fi

    # base config
    if [ -e "$BASE_CONFIG" ] || [ -L "$BASE_CONFIG" ]; then
        regular "$BASE_CONFIG" || die "base config is not a regular file: $BASE_CONFIG"
        # Before the first write the bundled Xray may not be published yet, so a
        # bundled install validates with the vended binary (already proven by
        # the bundle manifest); --without-binaries uses the configured one.
        _pf_xray=$XRAY_BIN
        [ "$with_binaries" = no ] || _pf_xray=$vendor_dir/xray
        "$_pf_xray" run -test -format=json -config "$BASE_CONFIG" >/dev/null 2>&1 ||
            die "existing base config fails xray run -test: $BASE_CONFIG"
    fi

    # Xray unit and the adopt drop-in
    _pf_unit=$SYSTEMD_UNIT_DIR/$XRAY_UNIT
    pre_unit=create
    if [ -e "$_pf_unit" ] || [ -L "$_pf_unit" ]; then
        regular "$_pf_unit" || die "Xray unit path is not a regular file: $_pf_unit"
        if [ -n "$pre_iid" ] && manifest_record_matches "$INSTALLED_MANIFEST" "$_pf_unit" "$pre_iid"; then
            case $MANIFEST_OWNER in
                package) pre_unit=ours ;;
                adopted) pre_unit=adopted_ours ;;
                *) pre_unit=adopt ;;
            esac
        elif [ "$adopt_service" = yes ]; then
            pre_unit=adopt
        else
            die "refusing to take over an existing Xray unit: $_pf_unit (re-run with --adopt-service)"
        fi
    fi
    if [ -e "$XRAY_ADOPT_DROPIN" ] || [ -L "$XRAY_ADOPT_DROPIN" ]; then
        regular "$XRAY_ADOPT_DROPIN" || die "refusing non-regular adopt drop-in: $XRAY_ADOPT_DROPIN"
        if ! { [ -n "$pre_iid" ] && manifest_record_matches "$INSTALLED_MANIFEST" "$XRAY_ADOPT_DROPIN" "$pre_iid"; }; then
            die "refusing to overwrite a drop-in this package does not own: $XRAY_ADOPT_DROPIN"
        fi
    fi

    # package units, timer, logrotate and the geo-asset drop-in
    pre_rendered_ok "$PKG_ROOT/platform/$PLATFORM/units/guard.service.in" \
        "$SYSTEMD_UNIT_DIR/$GUARD_UNIT" 644
    pre_rendered_ok "$PKG_ROOT/platform/$PLATFORM/units/apply.service.in" \
        "$SYSTEMD_UNIT_DIR/$APPLY_UNIT" 644
    pre_rendered_ok "$PKG_ROOT/platform/$PLATFORM/units/apply.timer.in" \
        "$SYSTEMD_UNIT_DIR/$TIMER_UNIT" 644
    pre_rendered_ok "$PKG_ROOT/platform/$PLATFORM/logrotate.conf.in" \
        "$LOGROTATE_FILE" 644
    pre_rendered_ok "$PKG_ROOT/platform/$PLATFORM/units/xray-asset-dropin.conf.in" \
        "$XRAY_ASSET_DROPIN" 644
    if [ -e "$XRAY_ASSET_DROPIN_DIR" ] || [ -L "$XRAY_ASSET_DROPIN_DIR" ]; then
        [ -d "$XRAY_ASSET_DROPIN_DIR" ] && [ ! -L "$XRAY_ASSET_DROPIN_DIR" ] ||
            die "drop-in directory is not a plain directory: $XRAY_ASSET_DROPIN_DIR"
    fi
    if [ -e "$XRAY_ADOPT_DROPIN_DIR" ] || [ -L "$XRAY_ADOPT_DROPIN_DIR" ]; then
        [ -d "$XRAY_ADOPT_DROPIN_DIR" ] && [ ! -L "$XRAY_ADOPT_DROPIN_DIR" ] ||
            die "adopt drop-in directory is not a plain directory: $XRAY_ADOPT_DROPIN_DIR"
    fi

    # payload targets
    while IFS= read -r _pf_line || [ -n "$_pf_line" ]; do
        case $_pf_line in ''|'#'*) continue ;; esac
        _pf_rel=${_pf_line##* }
        case $_pf_rel in vendor/*|MANIFEST.sha256) continue ;; esac
        # No component of the destination may be a symlink (pm_path_safe is
        # read-only); otherwise a publish could escape PREFIX.
        pm_path_safe "$PREFIX/$_pf_rel" || die "unsafe payload path: $PREFIX/$_pf_rel"
        pre_payload_ok "$PKG_ROOT/$_pf_rel" "$PREFIX/$_pf_rel"
    done < "$PKG_ROOT/MANIFEST.sha256"
    pre_payload_ok "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256"

    # bundled binaries
    if [ "$with_binaries" = yes ]; then
        pre_binary_ok "$vendor_dir/xray" "$XRAY_BIN"
        pre_binary_ok "$vendor_dir/jq" "$JQ_BIN"
        pre_binary_ok "$vendor_dir/curl" "$CURL_BIN"
        pre_binary_ok "$vendor_dir/geoip.dat" "$XRAY_ASSET_DIR/geoip.dat"
        pre_binary_ok "$vendor_dir/geosite.dat" "$XRAY_ASSET_DIR/geosite.dat"
    fi

    # sync capability must be *proven* before anything is written.
    pre_sync=$(pm_sync_probe "${TMPDIR:-/tmp}" 2>/dev/null) || pre_sync=
    case $pre_sync in
        file|global) ;;
        *)
            # Keep the diagnostic: neither the path form nor a whole-system
            # sync could be proven, so no flush claim is possible.
            _pf_diag=$(mktemp "${TMPDIR:-/tmp}/.sync-diag.XXXXXXXX" 2>/dev/null) || _pf_diag=
            _pf_msg=
            if [ -n "$_pf_diag" ]; then
                _pf_msg=$(sync -- "$_pf_diag" 2>&1) || :
                rm -f -- "$_pf_diag" 2>/dev/null || :
            fi
            die "cannot prove sync capability (sync FILE: ${_pf_msg:-unavailable}; refusing to install)"
            ;;
    esac
}

# ------------------------------------------------------------------ journal
# TXN_LOG holds one record per completed change, newest last. Rollback replays
# it in reverse:
#   D <dir>                      directory created here        -> rmdir
#   F <path>                     file created here             -> rm
#   C <path> <oldmode>           mode changed here             -> chmod back
#   P <id> <path> <oldmode>      file replaced here            -> restore bk.<id>
#   S <unit> created             unit enabled/started here     -> disable --now
#   A <record>                   unit takeover applied here    -> adopt_restore_unit
TXN_DIR=
TXN_LOG=
TXN_SEQ=0
TXN_COMMITTED=no

txn_init() {
    TXN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/.pm-install-txn.XXXXXXXX") || die 'cannot stage the install transaction'
    chmod 700 -- "$TXN_DIR" || die "cannot secure $TXN_DIR"
    TXN_LOG=$TXN_DIR/journal
    : > "$TXN_LOG" || die 'cannot open the install journal'
}
txn_log() { printf '%s\n' "$*" >> "$TXN_LOG" || die 'cannot write the install journal'; }

# mkdir -p with a journal entry for every component actually created. The path
# must be absolute; components are walked so a failure cannot leave untracked
# parents behind.
txn_mkdir_abs() { # ABS_DIR MODE
    _tma_abs=$1 _tma_mode=$2
    case $_tma_abs in /*) ;; *) die "not an absolute directory: $_tma_abs" ;; esac
    _tma_cur=
    _tma_rest=${_tma_abs#/}
    while [ -n "$_tma_rest" ]; do
        _tma_c=${_tma_rest%%/*}
        case $_tma_rest in */*) _tma_rest=${_tma_rest#*/} ;; *) _tma_rest= ;; esac
        [ -n "$_tma_c" ] || continue
        _tma_cur=$_tma_cur/$_tma_c
        if [ ! -e "$_tma_cur" ] && [ ! -L "$_tma_cur" ]; then
            mkdir -- "$_tma_cur" || die "cannot create $_tma_cur"
            txn_log "D $_tma_cur"
            chmod "$_tma_mode" -- "$_tma_cur" || die "cannot set mode on $_tma_cur"
        fi
        [ -d "$_tma_cur" ] && [ ! -L "$_tma_cur" ] || die "not a directory: $_tma_cur"
    done
}

txn_chmod() { # PATH MODE
    [ -e "$1" ] || return 0
    [ -L "$1" ] && die "refusing to chmod a symlink: $1"
    _txc_cur=$(file_mode "$1") || die "cannot stat $1"
    [ "$_txc_cur" = "$2" ] && return 0
    txn_log "C $1 $_txc_cur"
    chmod "$2" -- "$1" || die "cannot set mode on $1"
}

txn_backup() { # PATH -> sets TXN_BK_ID
    TXN_SEQ=$((TXN_SEQ + 1))
    TXN_BK_ID=$TXN_SEQ
    cp -p -- "$1" "$TXN_DIR/bk.$TXN_BK_ID" || die "cannot back up $1"
    [ "$(sha256_of "$TXN_DIR/bk.$TXN_BK_ID")" = "$(sha256_of "$1")" ] ||
        die "backup of $1 does not match"
}

# Publish a file that must not exist yet (journal F), or verify that an
# existing identical file is recorded as this installation's object (no silent
# adoption). Never replaces different content.
txn_publish_file() { # SRC DST MODE
    _tpf_src=$1 _tpf_dst=$2 _tpf_mode=$3
    # Fault injection: create the destination with the bundle bytes right
    # before publish, so the re-check sees an identical but unrecorded object.
    if [ "${PM_INSTALL_FAIL_AT:-}" = before-publish ] && absent "$_tpf_dst"; then
        # Whatever this hook creates is still ours to undo: journal it exactly
        # like a normal create before the re-check below refuses it.
        if cp -- "$_tpf_src" "$_tpf_dst" 2>/dev/null; then
            txn_log "F $_tpf_dst"
        fi
    fi
    if [ -e "$_tpf_dst" ] || [ -L "$_tpf_dst" ]; then
        regular "$_tpf_dst" || die "refusing to replace non-regular path: $_tpf_dst"
        cmp -s -- "$_tpf_src" "$_tpf_dst" ||
            die "refusing to replace different content: $_tpf_dst (use bin/upgrade.sh)"
        manifest_is_ours "$INSTALLED_MANIFEST" "$_tpf_dst" "$install_id" ||
            die "refusing to adopt an identical file this installation does not record: $_tpf_dst"
        txn_chmod "$_tpf_dst" "$_tpf_mode"
        return 0
    fi
    txn_log "F $_tpf_dst"
    publish_file "$_tpf_src" "$_tpf_dst" "$_tpf_mode"
}

# Replace an existing file whose identity this installation already proved,
# re-proving it immediately before the bytes are swapped in.
txn_replace_file() { # SRC DST MODE
    _trf_src=$1 _trf_dst=$2 _trf_mode=$3
    regular "$_trf_dst" || die "refusing to replace non-regular path: $_trf_dst"
    if [ "${PM_INSTALL_FAIL_AT:-}" = before-replace ]; then
        printf '\n# injected edit\n' >> "$_trf_dst" 2>/dev/null || :
    fi
    manifest_is_ours "$INSTALLED_MANIFEST" "$_trf_dst" "$install_id" ||
        die "identity changed since preflight: $_trf_dst (refusing to overwrite)"
    _trf_oldmode=$(file_mode "$_trf_dst") || die "cannot stat $_trf_dst"
    txn_backup "$_trf_dst"
    txn_log "P $TXN_BK_ID $_trf_dst $_trf_oldmode"
    _trf_tmp=$(mktemp "${_trf_dst%/*}/.install.XXXXXXXX") || die "cannot stage $_trf_dst"
    if ! cp -- "$_trf_src" "$_trf_tmp" || ! chmod "$_trf_mode" "$_trf_tmp" ||
        ! chown 0:0 "$_trf_tmp" || ! mv -fT -- "$_trf_tmp" "$_trf_dst"; then
        rm -f -- "$_trf_tmp"
        die "cannot replace $_trf_dst"
    fi
    [ "$(sha256_of "$_trf_dst")" = "$(sha256_of "$_trf_src")" ] ||
        die "replaced file does not match its source: $_trf_dst"
}

# Replace the operator's configuration during a migration. The configuration is
# operator data and is never a manifest row, so the identity CAS of
# txn_replace_file cannot apply; the caller re-proves instead that the installed
# bytes are exactly the source it was given. The previous bytes are still
# backed up and journalled, so a failed install restores them.
txn_replace_conf() { # SRC DST
    _trc_src=$1 _trc_dst=$2
    regular "$_trc_dst" || die "refusing to replace non-regular path: $_trc_dst"
    cmp -s -- "$conf_source" "$_trc_dst" ||
        die "configuration changed since preflight: $_trc_dst (refusing to overwrite)"
    _trc_oldmode=$(file_mode "$_trc_dst") || die "cannot stat $_trc_dst"
    txn_backup "$_trc_dst"
    txn_log "P $TXN_BK_ID $_trc_dst $_trc_oldmode"
    _trc_tmp=$(mktemp "${_trc_dst%/*}/.install.XXXXXXXX") || die "cannot stage $_trc_dst"
    if ! cp -- "$_trc_src" "$_trc_tmp" || ! chmod 600 "$_trc_tmp" ||
        ! chown 0:0 "$_trc_tmp" || ! mv -fT -- "$_trc_tmp" "$_trc_dst"; then
        rm -f -- "$_trc_tmp"
        die "cannot replace $_trc_dst"
    fi
    [ "$(sha256_of "$_trc_dst")" = "$(sha256_of "$_trc_src")" ] ||
        die "replaced configuration does not match its source: $_trc_dst"
}

# Render TEMPLATE and publish it at DST: create when absent, keep an identical
# recorded object (mode tightened), replace a differing one only with
# --update-units and only when the record still proves ownership.
txn_publish_rendered() { # TEMPLATE DST MODE
    _tpr_src=$1 _tpr_dst=$2 _tpr_mode=$3
    TXN_SEQ=$((TXN_SEQ + 1))
    _tpr_render=$TXN_DIR/render.$TXN_SEQ
    conf_render "$_tpr_src" "$_tpr_render" || die "cannot render $_tpr_src"
    if [ -e "$_tpr_dst" ] || [ -L "$_tpr_dst" ]; then
        regular "$_tpr_dst" || { rm -f -- "$_tpr_render"; die "refusing non-regular path: $_tpr_dst"; }
        if cmp -s -- "$_tpr_render" "$_tpr_dst"; then
            manifest_is_ours "$INSTALLED_MANIFEST" "$_tpr_dst" "$install_id" ||
                { rm -f -- "$_tpr_render"; die "refusing to adopt an identical file this installation does not record: $_tpr_dst"; }
            rm -f -- "$_tpr_render"
            txn_chmod "$_tpr_dst" "$_tpr_mode"
            return 0
        fi
        [ "$update_units" = yes ] || {
            rm -f -- "$_tpr_render"
            die "rendered $_tpr_dst differs; re-run with --update-units to replace it"
        }
        manifest_is_ours "$INSTALLED_MANIFEST" "$_tpr_dst" "$install_id" || {
            rm -f -- "$_tpr_render"
            die "refusing --update-units: $_tpr_dst is not a package object of this installation"
        }
        txn_replace_file "$_tpr_render" "$_tpr_dst" "$_tpr_mode"
        rm -f -- "$_tpr_render"
        return 0
    fi
    txn_log "F $_tpr_dst"
    _tpr_tmp=$(mktemp "${_tpr_dst%/*}/.install.XXXXXXXX") || { rm -f -- "$_tpr_render"; die "cannot stage $_tpr_dst"; }
    if ! cp -- "$_tpr_render" "$_tpr_tmp" || ! chmod "$_tpr_mode" "$_tpr_tmp" ||
        ! chown 0:0 "$_tpr_tmp" || ! mv -fT -- "$_tpr_tmp" "$_tpr_dst"; then
        rm -f -- "$_tpr_tmp" "$_tpr_render"
        die "cannot publish $_tpr_dst"
    fi
    [ "$(sha256_of "$_tpr_dst")" = "$(sha256_of "$_tpr_render")" ] ||
        { rm -f -- "$_tpr_render"; die "published render does not match: $_tpr_dst"; }
    rm -f -- "$_tpr_render"
}

# Publish SRC as a state object at DST (create or replace, journalled). SRC is
# a file the caller staged, so this never runs in a pipeline subshell: the
# journal and its backup sequence stay in one shell.
txn_write_from_file() { # SRC DST MODE
    _twf_src=$1 _twf_dst=$2 _twf_mode=$3
    regular "$_twf_src" || die "missing source for $_twf_dst"
    _twf_dir=${_twf_dst%/*}
    [ -d "$_twf_dir" ] && [ ! -L "$_twf_dir" ] || die "missing directory: $_twf_dir"
    _twf_tmp=$(mktemp "$_twf_dir/.install.XXXXXXXX") || die "cannot stage $_twf_dst"
    if ! cp -- "$_twf_src" "$_twf_tmp" || ! chmod "$_twf_mode" "$_twf_tmp" || ! chown 0:0 "$_twf_tmp"; then
        rm -f -- "$_twf_tmp"
        die "cannot write $_twf_dst"
    fi
    sync >/dev/null 2>&1 || :
    if [ -e "$_twf_dst" ] || [ -L "$_twf_dst" ]; then
        regular "$_twf_dst" || { rm -f -- "$_twf_tmp"; die "state object is not a regular file: $_twf_dst"; }
        _twf_oldmode=$(file_mode "$_twf_dst") || { rm -f -- "$_twf_tmp"; die "cannot stat $_twf_dst"; }
        txn_backup "$_twf_dst"
        txn_log "P $TXN_BK_ID $_twf_dst $_twf_oldmode"
    else
        txn_log "F $_twf_dst"
    fi
    mv -fT -- "$_twf_tmp" "$_twf_dst" || { rm -f -- "$_twf_tmp"; die "cannot publish $_twf_dst"; }
    sync >/dev/null 2>&1 || :
}

# New bundled binary: created when absent; an existing one may only be kept
# (identical) or replaced with --replace-binaries, and in both cases the record
# must prove it is this installation's unchanged object.
txn_install_binary() { # SRC DST MODE
    _tib_src=$1 _tib_dst=$2 _tib_mode=$3
    [ -n "$_tib_dst" ] || die 'invalid binary destination'
    regular "$_tib_src" || die "bundled binary missing: $_tib_src"
    txn_mkdir_abs "${_tib_dst%/*}" 0755
    if [ -e "$_tib_dst" ] || [ -L "$_tib_dst" ]; then
        regular "$_tib_dst" || die "refusing to replace non-regular path: $_tib_dst"
        if [ "$(sha256_of "$_tib_dst")" = "$(sha256_of "$_tib_src")" ]; then
            manifest_is_ours "$INSTALLED_MANIFEST" "$_tib_dst" "$install_id" ||
                die "refusing to adopt an identical binary this installation does not record: $_tib_dst"
            txn_chmod "$_tib_dst" "$_tib_mode"
            mani_write "$_tib_dst" package
            return 0
        fi
        [ "$replace_binaries" = yes ] ||
            die "binary differs from the bundle: $_tib_dst (re-run with --replace-binaries)"
        manifest_is_ours "$INSTALLED_MANIFEST" "$_tib_dst" "$install_id" ||
            die "refusing --replace-binaries: $_tib_dst is not an unchanged package object of this installation"
        txn_replace_file "$_tib_src" "$_tib_dst" "$_tib_mode"
        mani_write "$_tib_dst" package
        return 0
    fi
    txn_log "F $_tib_dst"
    _tib_tmp=$(mktemp "${_tib_dst%/*}/.vendor.XXXXXXXX") || die "cannot stage $_tib_dst"
    if ! cp -- "$_tib_src" "$_tib_tmp" || ! chmod "$_tib_mode" "$_tib_tmp" ||
        ! chown 0:0 "$_tib_tmp" || ! mv -fT -- "$_tib_tmp" "$_tib_dst"; then
        rm -f -- "$_tib_tmp"
        die "cannot install $_tib_dst"
    fi
    [ "$(sha256_of "$_tib_dst")" = "$(sha256_of "$_tib_src")" ] ||
        die "installed binary does not match its source: $_tib_dst"
    mani_write "$_tib_dst" package
}

# A restore copies the bytes, so (st_dev, st_ino) changes. Rows of files that
# rollback restored must carry the true identity of the bytes now on disk, or
# every later identity check would refuse them.
txn_refresh_manifest() { # RESTORED_LIST
    [ -s "$1" ] || return 0
    [ -f "$INSTALLED_MANIFEST" ] && [ ! -L "$INSTALLED_MANIFEST" ] || return 0
    _trm_tmp=$(mktemp "$STATE_DIR/.manifest.XXXXXXXX") || return 1
    while read -r _trm_sum _trm_mode _trm_path _trm_iid _trm_owner _trm_ident || [ -n "${_trm_path:-}" ]; do
        [ -n "${_trm_path:-}" ] || continue
        if grep -Fxq -- "$_trm_path" "$1" && regular "$_trm_path"; then
            _trm_sum=$(sha256_of "$_trm_path") || { rm -f -- "$_trm_tmp"; return 1; }
            _trm_mode=$(file_mode "$_trm_path") || { rm -f -- "$_trm_tmp"; return 1; }
            _trm_ident=$(file_ident "$_trm_path") || { rm -f -- "$_trm_tmp"; return 1; }
        fi
        printf '%s %s %s %s %s %s\n' "$_trm_sum" "$_trm_mode" "$_trm_path" \
            "${_trm_iid:-unknown}" "${_trm_owner:-package}" "${_trm_ident:-}" >> "$_trm_tmp" ||
            { rm -f -- "$_trm_tmp"; return 1; }
    done < "$INSTALLED_MANIFEST"
    if chmod 0600 "$_trm_tmp" && chown 0:0 "$_trm_tmp" && mv -fT -- "$_trm_tmp" "$INSTALLED_MANIFEST"; then
        return 0
    fi
    rm -f -- "$_trm_tmp"
    return 1
}

txn_rollback() {
    [ -n "${TXN_DIR:-}" ] && [ -f "${TXN_LOG:-}" ] || return 0
    _trb_ok=1
    _trb_restored=$TXN_DIR/restored
    : > "$_trb_restored" || return 1
    sed -n '1!G;h;$p' "$TXN_LOG" > "$TXN_DIR/reverse" 2>/dev/null ||
        cp -- "$TXN_LOG" "$TXN_DIR/reverse" || return 1
    while IFS= read -r _trb_line || [ -n "$_trb_line" ]; do
        [ -n "$_trb_line" ] || continue
        _trb_kind=${_trb_line%% *}
        _trb_rest=${_trb_line#* }
        case $_trb_kind in
            D)
                rmdir -- "$_trb_rest" 2>/dev/null || {
                    [ ! -e "$_trb_rest" ] && [ ! -L "$_trb_rest" ] || _trb_ok=0
                } ;;
            F)
                rm -f -- "$_trb_rest" 2>/dev/null || {
                    [ ! -e "$_trb_rest" ] && [ ! -L "$_trb_rest" ] || _trb_ok=0
                } ;;
            C)
                _trb_path=${_trb_rest% *}
                _trb_mode=${_trb_rest##* }
                chmod "$_trb_mode" -- "$_trb_path" 2>/dev/null || {
                    [ ! -e "$_trb_path" ] || _trb_ok=0
                } ;;
            P)
                _trb_id=${_trb_rest%% *}
                _trb_tail=${_trb_rest#* }
                _trb_path=${_trb_tail% *}
                _trb_mode=${_trb_tail##* }
                if [ -f "$TXN_DIR/bk.$_trb_id" ] &&
                    cp -p -f -- "$TXN_DIR/bk.$_trb_id" "$_trb_path" 2>/dev/null &&
                    chmod "$_trb_mode" -- "$_trb_path" 2>/dev/null; then
                    printf '%s\n' "$_trb_path" >> "$_trb_restored" || :
                else
                    _trb_ok=0
                fi ;;
            S)
                _trb_unit=${_trb_rest%% *}
                pm_run_hook "$TIMEOUT_BIN" -k 10s 90s "$SYSTEMCTL_BIN" \
                    disable --now "$_trb_unit" >/dev/null 2>&1 || :
                ;;
            A)
                adopt_restore_unit "$_trb_rest" >/dev/null 2>&1 || _trb_ok=0
                ;;
            *) _trb_ok=0 ;;
        esac
    done < "$TXN_DIR/reverse"
    pm_run_hook "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload >/dev/null 2>&1 || :
    txn_refresh_manifest "$_trb_restored" || _trb_ok=0
    [ "$_trb_ok" = 1 ]
}

txn_finish() { # EXIT_STATUS
    _tf_rc=${1:-0}
    trap - EXIT HUP INT TERM
    if [ "${TXN_COMMITTED:-no}" != yes ]; then
        if txn_rollback; then
            [ "$_tf_rc" = 0 ] || note 'install aborted; every published object was rolled back'
        else
            note "install aborted; rollback could not be proven complete (journal kept: $TXN_DIR)"
            exit "$_tf_rc"
        fi
    fi
    rm -rf -- "$TXN_DIR" 2>/dev/null || :
    exit "$_tf_rc"
}

# --- capture an operator's Xray unit (record is restore source + CAS base) ---
adopt_backup() { # SOURCE KIND -> prints backup path
    _ab_ts=$(date -u +%Y%m%dT%H%M%SZ)
    _ab_dir=$(mktemp -d "$ADOPT_DIR/$_ab_ts.XXXXXXXX") || die 'cannot create adopt backup'
    chmod 700 -- "$_ab_dir" || die "cannot secure adopt backup: $_ab_dir"
    _ab_dst=$_ab_dir/$2
    cp -p -- "$1" "$_ab_dst" || die "cannot back up $1"
    [ "$(sha256_of "$_ab_dst")" = "$(sha256_of "$1")" ] || die "adopt backup does not match $1"
    printf '%s\n' "$_ab_dst"
}

# Record everything the takeover of an operator's unit touches: the unit bytes,
# mode, owner, group, ACL, its enabled/active state, and every effective drop-in
# (bytes, mode, inode). The record is the CAS baseline and the restore source.
# An active state that cannot be read (query failure or a state we could not
# reproduce) refuses the takeover instead of guessing.
adopt_capture_unit() { # UNIT_PATH -> prints record dir
    _acu_unit=$1
    _acu_rec=$(mktemp -d "$ADOPT_DIR/unit.XXXXXXXX") || die 'cannot create adopt record'
    chmod 700 -- "$_acu_rec" || die 'cannot secure adopt record'
    cp -p -- "$_acu_unit" "$_acu_rec/unit.orig" || die 'cannot copy adopted unit'
    printf '%s\n' "$_acu_unit" > "$_acu_rec/unit.path" || die 'cannot record adopted unit path'
    sha256_of "$_acu_unit" > "$_acu_rec/unit.sha" || die 'cannot hash adopted unit'
    file_mode "$_acu_unit" > "$_acu_rec/unit.mode" || die 'cannot stat adopted unit'
    file_ident "$_acu_unit" > "$_acu_rec/unit.ident" || die 'cannot identify adopted unit'
    file_uid "$_acu_unit" > "$_acu_rec/unit.uid" || die 'cannot record adopted unit owner'
    stat -c '%g' -- "$_acu_unit" > "$_acu_rec/unit.gid" 2>/dev/null ||
        die 'cannot record adopted unit group'
    if command -v getfacl >/dev/null 2>&1 && getfacl -p -- "$_acu_unit" > "$_acu_rec/unit.acl" 2>/dev/null; then
        :
    else
        printf 'acl=unavailable\n' > "$_acu_rec/unit.acl"
    fi
    _acu_en=$(pm_run_hook "$TIMEOUT_BIN" -k 5s 20s "$SYSTEMCTL_BIN" is-enabled "$XRAY_UNIT" 2>/dev/null) || _acu_en=
    case $_acu_en in ''|*[!A-Za-z0-9._-]*) _acu_en=unknown ;; esac
    printf '%s\n' "${_acu_en:-unknown}" > "$_acu_rec/enabled" || die 'cannot record enabled state'
    # inactive is a *normal* answer (rc 3); any other non-zero status is a
    # query failure, and the takeover is refused when the state is unknown.
    _acu_rc=0
    _acu_act=$(pm_run_hook "$TIMEOUT_BIN" -k 5s 20s "$SYSTEMCTL_BIN" is-active "$XRAY_UNIT" 2>/dev/null) || _acu_rc=$?
    _acu_act=$(printf '%s' "$_acu_act" | tr -d ' \r\n')
    case $_acu_act in
        active) [ "$_acu_rc" = 0 ] || _acu_act=unknown ;;
        inactive) [ "$_acu_rc" = 3 ] || _acu_act=unknown ;;
        *) _acu_act=unknown ;;
    esac
    case $_acu_act in
        active|inactive) ;;
        *)
            note "unknown: cannot determine the state of $XRAY_UNIT (is-active rc=$_acu_rc); refusing to take it over"
            die "refusing to take over $XRAY_UNIT while its service state is unknown"
            ;;
    esac
    printf '%s\n' "$_acu_act" > "$_acu_rec/active" || die 'cannot record active state'
    mkdir -m 0700 -- "$_acu_rec/dropins" || die 'cannot create adopt drop-in record'
    : > "$_acu_rec/dropins.list" || die 'cannot record adopt drop-ins'
    if [ -d "$XRAY_ADOPT_DROPIN_DIR" ] && [ ! -L "$XRAY_ADOPT_DROPIN_DIR" ]; then
        for _acu_d in "$XRAY_ADOPT_DROPIN_DIR"/*.conf; do
            [ -f "$_acu_d" ] && [ ! -L "$_acu_d" ] || continue
            _acu_n=${_acu_d##*/}
            cp -p -- "$_acu_d" "$_acu_rec/dropins/$_acu_n" || die "cannot back up drop-in $_acu_n"
            printf '%s %s %s %s\n' "$_acu_n" "$(sha256_of "$_acu_d")" \
                "$(file_mode "$_acu_d")" "$(file_ident "$_acu_d")" >> "$_acu_rec/dropins.list" ||
                die 'cannot record adopt drop-in'
        done
    fi
    printf '%s\n' "$_acu_rec"
}

install_vendor_selfcheck() {
    [ "$with_binaries" = yes ] || return 0
    "$XRAY_BIN" version >/dev/null 2>&1 || die "installed xray failed its self-check: $XRAY_BIN version"
    "$JQ_BIN" --version >/dev/null 2>&1 || die "installed jq failed its self-check: $JQ_BIN --version"
}

# Installed-manifest rows are "sha256 mode path install_id owner_class dev:ino".
# Paths never contain spaces (the configuration charset forbids them). The
# (st_dev, st_ino) identity makes deletion/overwrite safe against a file that
# was re-created with the same bytes since it was recorded.
NEXT_MANIFEST=
mani_write() { # PATH OWNER_CLASS
    mani_try "$1" "$2" || die "cannot record installation entry for $1"
}
mani_try() { # PATH OWNER_CLASS -> 0/1 (no exit)
    [ -n "$NEXT_MANIFEST" ] || return 1
    _mw_sum=$(sha256_of "$1") || return 1
    _mw_mode=$(file_mode "$1") || return 1
    _mw_ident=$(file_ident "$1") || return 1
    printf '%s %s %s %s %s %s\n' "$_mw_sum" "$_mw_mode" "$1" "$install_id" "$2" "$_mw_ident" \
        >> "$NEXT_MANIFEST" || return 1
}

# The whole install body runs under the one kernel transaction lock
# (state/apply.lock), so an install never races a live apply or guard tick.
install_body() {
    # Re-run the read-only preflight under the lock: a concurrent connect must
    # see the same identities we do. Any refusal here rolls back the bootstrap
    # objects the caller journalled.
    pre_load_iid
    preflight
    [ "$(file_ident "$STATE_DIR")" = "$state_ident" ] ||
        die 'state directory was replaced while waiting for the transaction lock'

    # --- directories and state root (all inside the journal) ---------------
    txn_mkdir_abs "$PREFIX" 0755
    txn_chmod "$PREFIX" 0755
    for _ib_dir in bin lib config docs contract core schema platform; do
        txn_mkdir_abs "$PREFIX/$_ib_dir" 0755
        txn_chmod "$PREFIX/$_ib_dir" 0755
    done
    for _ib_dir in "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR"; do
        txn_mkdir_abs "$_ib_dir" 0700
        txn_chmod "$_ib_dir" 0700
        private_dir "$_ib_dir" || die "refusing non-private directory: $_ib_dir"
    done
    for _ib_sub in receipts generations barriers quarantine adopt diagnostics; do
        txn_mkdir_abs "$STATE_DIR/$_ib_sub" 0700
        txn_chmod "$STATE_DIR/$_ib_sub" 0700
    done

    # The flush mode is proven by the preflight and written now, inside the
    # lock, before any state object is flushed (pm_state_sync_path reads it).
    case ${pre_sync:-} in
        file|global) ;;
        *) die 'sync capability was not proven; refusing to install' ;;
    esac
    if [ ! -e "$SYNC_MODE_FILE" ] || [ -L "$SYNC_MODE_FILE" ] ||
        [ "$(sed -n '1p' "$SYNC_MODE_FILE" 2>/dev/null)" != "$pre_sync" ]; then
        printf '%s\n' "$pre_sync" > "$TXN_DIR/sync-mode" || die 'cannot stage sync-mode'
        txn_write_from_file "$TXN_DIR/sync-mode" "$SYNC_MODE_FILE" 0600
    fi
    pm_state_init "$STATE_DIR" || die 'cannot initialise state directory'

    if [ -e "$INSTALLED_MANIFEST" ] && [ -L "$INSTALLED_MANIFEST" ]; then
        die "installation record is a symlink: $INSTALLED_MANIFEST"
    fi

    # --- state identity and flush mode -------------------------------------
    if regular "$STATE_DIR/install-id"; then
        install_id=$(sed -n '1p' "$STATE_DIR/install-id" 2>/dev/null | tr -d '\r') || die 'cannot read state/install-id'
        case $install_id in ''|*[!0-9a-f]*) die 'corrupt state/install-id' ;; esac
        [ "${#install_id}" -eq 32 ] || die 'corrupt state/install-id'
    else
        install_id=$(od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n') || die 'cannot generate install id'
        case $install_id in ''|*[!0-9a-f]*) die 'cannot generate install id' ;; esac
        [ "${#install_id}" -eq 32 ] || die 'cannot generate install id'
        printf '%s\n' "$install_id" > "$TXN_DIR/install-id" || die 'cannot stage install id'
        txn_write_from_file "$TXN_DIR/install-id" "$STATE_DIR/install-id" 0600
    fi

    if ! regular "$PARAMS_FILE"; then
        printf 'platform=linux\000' > "$TXN_DIR/params" || die 'cannot stage params'
        txn_write_from_file "$TXN_DIR/params" "$PARAMS_FILE" 0600
    fi
    txn_chmod "$PARAMS_FILE" 0600

    # --- operator configuration --------------------------------------------
    # The published file names the bundled destinations when this is a bundled
    # install; with --without-binaries / --replace-binaries it is the source
    # byte for byte. An installed file identical to its source but not to the
    # render (a system-path installation being migrated in place) is replaced
    # under the journal: the backup restores it if the install fails.
    conf_dst=$PREFIX/config/package.conf
    _ib_conf=$TXN_DIR/package.conf
    conf_render_bundled "$conf_source" "$_ib_conf" ||
        die 'cannot render the configuration for bundled binaries'
    if [ -e "$conf_dst" ] || [ -L "$conf_dst" ]; then
        regular "$conf_dst" || die "configuration path is not a regular file: $conf_dst"
        if cmp -s -- "$_ib_conf" "$conf_dst"; then
            txn_chmod "$conf_dst" 0600
        else
            cmp -s -- "$conf_source" "$conf_dst" ||
                die "installed configuration differs: $conf_dst (edit that file instead of publishing a new one)"
            txn_replace_conf "$_ib_conf" "$conf_dst"
            note "configuration now names the bundled binaries: $conf_dst"
        fi
    else
        txn_log "F $conf_dst"
        publish_file "$_ib_conf" "$conf_dst" 600
    fi

    # --- payload ------------------------------------------------------------
    NEXT_MANIFEST=$TXN_DIR/installed.new
    : > "$NEXT_MANIFEST" || die 'cannot stage installation record'
    while IFS= read -r line || [ -n "$line" ]; do
        case $line in ''|'#'*) continue ;; esac
        mode=${line#* }; mode=${mode%% *}
        rel=${line##* }
        case $rel in vendor/*|MANIFEST.sha256) continue ;; esac
        case $rel in
            */*)
                _ib_cur=$PREFIX
                _ib_rest=${rel%/*}
                while [ -n "$_ib_rest" ]; do
                    _ib_c=${_ib_rest%%/*}
                    case $_ib_rest in */*) _ib_rest=${_ib_rest#*/} ;; *) _ib_rest= ;; esac
                    _ib_cur=$_ib_cur/$_ib_c
                    txn_mkdir_abs "$_ib_cur" 0755
                    txn_chmod "$_ib_cur" 0755
                done
                ;;
        esac
        txn_publish_file "$PKG_ROOT/$rel" "$PREFIX/$rel" "$mode"
        mani_write "$PREFIX/$rel" package
    done < "$PKG_ROOT/MANIFEST.sha256"
    txn_publish_file "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256" 644
    mani_write "$PREFIX/MANIFEST.sha256" package

    # --- bundled binaries ---------------------------------------------------
    if [ "$with_binaries" = yes ]; then
        txn_install_binary "$vendor_dir/xray" "$XRAY_BIN" 755
        txn_install_binary "$vendor_dir/jq" "$JQ_BIN" 755
        txn_install_binary "$vendor_dir/curl" "$CURL_BIN" 755
        txn_install_binary "$vendor_dir/geoip.dat" "$XRAY_ASSET_DIR/geoip.dat" 644
        txn_install_binary "$vendor_dir/geosite.dat" "$XRAY_ASSET_DIR/geosite.dat" 644
        install_vendor_selfcheck
    fi
    [ "${PM_INSTALL_FAIL_AT:-}" = after-payload ] &&
        die 'injected failure after payload (test hook)'

    # --- device id ----------------------------------------------------------
    if regular "$DEVICE_FILE"; then
        installed_device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || die 'cannot read device id'
        valid_device "$installed_device" || die "invalid installed device id: $installed_device"
        [ -z "$device_arg" ] || [ "$device_arg" = "$installed_device" ] ||
            die "this installation belongs to device $installed_device"
        device=$installed_device
    else
        [ -n "$device_arg" ] || die 'first install requires --device ID'
        printf '%s\n' "$device_arg" > "$TXN_DIR/device-id" || die 'cannot stage device id'
        txn_write_from_file "$TXN_DIR/device-id" "$DEVICE_FILE" 0600
        device=$device_arg
    fi

    # --- base config --------------------------------------------------------
    if [ ! -e "$BASE_CONFIG" ] && [ ! -L "$BASE_CONFIG" ]; then
        _ib_base_tmp=$TXN_DIR/base.json
        "$JQ_BIN" -n -f "$PKG_ROOT/core/base-config.jq" > "$_ib_base_tmp" 2>/dev/null ||
            die 'cannot render core/base-config.jq'
        "$XRAY_BIN" run -test -format=json -config "$_ib_base_tmp" >/dev/null 2>&1 ||
            die 'generated base config fails xray run -test'
        txn_mkdir_abs "${BASE_CONFIG%/*}" 0700
        txn_write_from_file "$_ib_base_tmp" "$BASE_CONFIG" 0600
        mani_write "$BASE_CONFIG" package
    else
        regular "$BASE_CONFIG" || die "base config is not a regular file: $BASE_CONFIG"
        "$XRAY_BIN" run -test -format=json -config "$BASE_CONFIG" >/dev/null 2>&1 ||
            die "existing base config fails xray run -test: $BASE_CONFIG"
        if manifest_record_matches "$INSTALLED_MANIFEST" "$BASE_CONFIG" "$install_id"; then
            case $MANIFEST_OWNER in
                adopted)
                    mani_write "$BASE_CONFIG" adopted ;;
                operator)
                    if [ "$adopt_base" = yes ]; then
                        adopt_backup "$BASE_CONFIG" base.json >/dev/null
                        mani_write "$BASE_CONFIG" adopted
                    else
                        mani_write "$BASE_CONFIG" operator
                    fi ;;
                *)
                    mani_write "$BASE_CONFIG" package ;;
            esac
        elif [ "$adopt_base" = yes ]; then
            adopt_backup "$BASE_CONFIG" base.json >/dev/null
            mani_write "$BASE_CONFIG" adopted
        else
            mani_write "$BASE_CONFIG" operator
        fi
    fi

    # --- Xray unit: create, upgrade, or adopt -------------------------------
    unit_path=$SYSTEMD_UNIT_DIR/$XRAY_UNIT
    unit_tmpl=$PKG_ROOT/platform/$PLATFORM/units/xray.service.in
    adopt_tmpl=$PKG_ROOT/platform/$PLATFORM/units/xray-adopt-dropin.conf.in
    regular "$unit_tmpl" && regular "$adopt_tmpl" || die 'missing Xray unit templates'

    # The unit reads PM_XRAY_CONFIG from this EnvironmentFile. On first install
    # it points at the base config; platform_restart repoints it per generation.
    if [ ! -e "$XRAY_TARGET_ENV" ] || [ -L "$XRAY_TARGET_ENV" ] ||
        { [ -f "$XRAY_TARGET_ENV" ] &&
          ! grep -q '^PM_XRAY_CONFIG=' "$XRAY_TARGET_ENV" 2>/dev/null; }; then
        printf 'PM_XRAY_CONFIG=%s\n' "$BASE_CONFIG" > "$TXN_DIR/xray-target" ||
            die 'cannot stage xray target env'
        txn_write_from_file "$TXN_DIR/xray-target" "$XRAY_TARGET_ENV" 0600
    fi

    created_unit=no
    adopt_rec=
    case $pre_unit in
        create)
            txn_publish_rendered "$unit_tmpl" "$unit_path" 644
            mani_write "$unit_path" package
            created_unit=yes
            ;;
        ours)
            txn_publish_rendered "$unit_tmpl" "$unit_path" 644
            mani_write "$unit_path" package
            ;;
        adopted_ours)
            # A takeover this package already recorded: refresh the drop-in and
            # keep the original record (recapturing would overwrite the
            # operator's baseline with our own drop-in).
            txn_mkdir_abs "$XRAY_ADOPT_DROPIN_DIR" 0755
            txn_publish_rendered "$adopt_tmpl" "$XRAY_ADOPT_DROPIN" 644
            _ao_rec=$(adopt_find_record "$unit_path" 2>/dev/null) || _ao_rec=
            [ -n "$_ao_rec" ] ||
                die "adopted unit has no takeover record; refusing: $unit_path"
            sha256_of "$XRAY_ADOPT_DROPIN" > "$_ao_rec/ours.sha" ||
                die 'cannot record adopt drop-in identity'
            mani_write "$XRAY_ADOPT_DROPIN" package
            mani_write "$unit_path" adopted
            txn_log "A $_ao_rec"
            ;;
        adopt)
            # Capture the operator's unit, its ACL/state and every drop-in, prove
            # nothing changed, then override it with our drop-in - the operator's
            # unit file itself is never modified.
            adopt_rec=$(adopt_capture_unit "$unit_path") || die 'cannot record adopted Xray unit'
            if [ "${PM_INSTALL_FAIL_AT:-}" = adopt-capture-change ]; then
                mkdir -p -m 0755 -- "$XRAY_ADOPT_DROPIN_DIR" 2>/dev/null || :
                : > "$XRAY_ADOPT_DROPIN_DIR/99-injected.conf" 2>/dev/null || :
            fi
            adopt_unit_unchanged "$adopt_rec" || {
                note "unknown: adopted unit objects changed during capture: $adopt_rec"
                die 'adopted Xray unit changed during takeover'
            }
            txn_mkdir_abs "$XRAY_ADOPT_DROPIN_DIR" 0755
            txn_publish_rendered "$adopt_tmpl" "$XRAY_ADOPT_DROPIN" 644
            sha256_of "$XRAY_ADOPT_DROPIN" > "$adopt_rec/ours.sha" ||
                die 'cannot record adopt drop-in identity'
            if ! adopt_unit_unchanged "$adopt_rec" "${XRAY_ADOPT_DROPIN##*/}"; then
                note "unknown: adopted unit or drop-ins changed during takeover: $adopt_rec"
                adopt_restore_unit "$adopt_rec" >/dev/null 2>&1 ||
                    note "unknown: adopt rollback not fully proven; evidence kept in $adopt_rec"
                die 'cannot complete the Xray unit takeover; original state restored or evidence kept'
            fi
            mani_write "$XRAY_ADOPT_DROPIN" package
            mani_write "$unit_path" adopted
            # From here on any failure restores the drop-in and service state.
            txn_log "A $adopt_rec"
            ;;
        *) die "internal error: unknown preflight unit state $pre_unit" ;;
    esac

    # --- package units and logrotate ---------------------------------------
    txn_publish_rendered "$PKG_ROOT/platform/$PLATFORM/units/guard.service.in" \
        "$SYSTEMD_UNIT_DIR/$GUARD_UNIT" 644
    mani_write "$SYSTEMD_UNIT_DIR/$GUARD_UNIT" package
    txn_publish_rendered "$PKG_ROOT/platform/$PLATFORM/units/apply.service.in" \
        "$SYSTEMD_UNIT_DIR/$APPLY_UNIT" 644
    mani_write "$SYSTEMD_UNIT_DIR/$APPLY_UNIT" package
    txn_publish_rendered "$PKG_ROOT/platform/$PLATFORM/units/apply.timer.in" \
        "$SYSTEMD_UNIT_DIR/$TIMER_UNIT" 644
    mani_write "$SYSTEMD_UNIT_DIR/$TIMER_UNIT" package
    txn_publish_rendered "$PKG_ROOT/platform/$PLATFORM/logrotate.conf.in" \
        "$LOGROTATE_FILE" 644
    mani_write "$LOGROTATE_FILE" package

    # --- Xray geo asset drop-in --------------------------------------------
    iad_src=$PKG_ROOT/platform/$PLATFORM/units/xray-asset-dropin.conf.in
    regular "$iad_src" || die "missing drop-in template: $iad_src"
    [ -n "$XRAY_ASSET_DROPIN_DIR" ] && [ "$XRAY_ASSET_DROPIN_DIR" != "$XRAY_ASSET_DROPIN" ] ||
        die "invalid XRAY_ASSET_DROPIN: $XRAY_ASSET_DROPIN"
    txn_mkdir_abs "$XRAY_ASSET_DROPIN_DIR" 0755
    txn_publish_rendered "$iad_src" "$XRAY_ASSET_DROPIN" 644
    mani_write "$XRAY_ASSET_DROPIN" package

    # --- publish the record and reload systemd ------------------------------
    [ "${PM_INSTALL_FAIL_AT:-}" = before-manifest ] &&
        die 'injected failure before the installation record (test hook)'
    sort -o "$NEXT_MANIFEST" "$NEXT_MANIFEST" || die 'cannot sort installation record'
    txn_write_from_file "$NEXT_MANIFEST" "$INSTALLED_MANIFEST" 0600
    pm_run_hook "$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload || die 'systemctl daemon-reload failed'

    # A freshly created unit is started now that a base config exists; an
    # adopted unit is restarted only to pick up the drop-in. pm_run_hook closes
    # the transaction lock descriptor for systemctl and anything it spawns, so a
    # resident service can never inherit the lock.
    if [ "$created_unit" = yes ]; then
        txn_log "S $XRAY_UNIT created"
        pm_run_hook "$TIMEOUT_BIN" -k 10s 90s "$SYSTEMCTL_BIN" enable --now "$XRAY_UNIT" ||
            die "cannot enable/start $XRAY_UNIT"
    elif [ "$pre_unit" = adopt ] || [ "$pre_unit" = adopted_ours ]; then
        if pm_run_hook "$TIMEOUT_BIN" -k 5s 10s "$SYSTEMCTL_BIN" is-active --quiet "$XRAY_UNIT"; then
            pm_run_hook "$TIMEOUT_BIN" -k 10s 90s "$SYSTEMCTL_BIN" restart "$XRAY_UNIT" ||
                die "cannot restart adopted $XRAY_UNIT; the transaction is rolled back"
        fi
    fi

    [ "${PM_INSTALL_FAIL_AT:-}" = after-start ] &&
        die 'injected failure after service start (test hook)'

    TXN_COMMITTED=yes
    printf 'proxy-package: installed %s into %s\n' \
        "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" "$PREFIX"
    printf 'proxy-package: device=%s units=%s %s %s\n' "$device" "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT"
    printf '%s\n' 'proxy-package: package units were not enabled; next:'
    printf '  %s enable --now %s\n' "$SYSTEMCTL_BIN" "$TIMER_UNIT"
    printf '  %s enable --now %s\n' "$SYSTEMCTL_BIN" "$GUARD_UNIT"
    printf '%s\n' 'proxy-package: next: bin/apply.sh (apply a published bundle); bin/status.sh (health)'
}

# ------------------------------------------------------------------ lock
# One kernel flock, state/apply.lock, serialises install, upgrade, uninstall,
# apply and guard. The state root and its lock file are the only objects that
# must exist before the lock (a file is required to lock); both are journalled,
# so a lock that cannot be taken leaves no directory behind on a fresh host.
txn_init
trap 'rc=$?; cleanup_default_conf; txn_finish "$rc"' EXIT
trap 'cleanup_default_conf; exit 130' HUP INT TERM

preflight

txn_mkdir_abs "$STATE_DIR" 0700
txn_chmod "$STATE_DIR" 0700
if [ -L "$STATE_DIR/apply.lock" ] || { [ -e "$STATE_DIR/apply.lock" ] && [ ! -f "$STATE_DIR/apply.lock" ]; }; then
    die 'transaction lock is not a regular file; refusing to use it'
fi
if [ ! -e "$STATE_DIR/apply.lock" ]; then
    # Exclusive create: two installers racing here must not both claim (and,
    # on a busy lock, both journalled-remove) the same file.
    if ( set -C; : > "$STATE_DIR/apply.lock" ) 2>/dev/null; then
        txn_log "F $STATE_DIR/apply.lock"
        chmod 0600 -- "$STATE_DIR/apply.lock" || die 'cannot secure the transaction lock'
    fi
fi
pm_state_ensure_lock "$STATE_DIR" || die 'cannot verify the transaction lock'
state_ident=$(file_ident "$STATE_DIR") || die 'cannot identify the state directory'
pm_lock_capability "$STATE_DIR" || die 'flock cannot be proven on the state filesystem'
install_rc=0
pm_lock_run "$STATE_DIR/apply.lock" install_body && install_rc=0 || install_rc=$?
case $install_rc in
    0) exit 0 ;;
    75) die 'another install, upgrade, uninstall or apply is running' ;;
    76) die 'transaction lock unavailable' ;;
    *) exit "$install_rc" ;;
esac
