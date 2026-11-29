#!/bin/sh
# Install the package into the prefix named by its own configuration.
#
#   bin/install.sh --config FILE [--device ID] [--prefix DIR] [--update-units]
#                  [--with-binaries|--without-binaries] [--replace-binaries]
#
# The configuration declares every path and unit name the package uses; nothing
# is compiled in. Installation is inert: it verifies the bundle, publishes the
# code, installs the bundled xray/jq/curl/geo binaries (vendor/linux/<arch>/)
# unless --without-binaries is given, renders the units plus the Xray geo-asset
# drop-in (XRAY_LOCATION_ASSET) and runs daemon-reload. It never enables, starts
# or stops a unit; docs/INSTALL.md lists the two commands that follow.
#
# Exit codes: 0 installed (or already identical), 1 refused, nothing changed.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"
. "$PKG_ROOT/lib/json.sh"

usage() {
    printf '%s\n' 'usage: install.sh [--config FILE] [--device ID] [--prefix DIR] [--update-units] [--with-binaries|--without-binaries] [--replace-binaries]' >&2
    exit 2
}
conf_source=
device_arg=
prefix_arg=
update_units=no
with_binaries=yes
replace_binaries=no
binaries_set=
while [ "$#" -gt 0 ]; do
    case $1 in
        --config)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$conf_source" ] || usage
            conf_source=$2
            shift 2
            ;;
        --device)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$device_arg" ] || usage
            device_arg=$2
            shift 2
            ;;
        --prefix)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$prefix_arg" ] || usage
            prefix_arg=$2
            shift 2
            ;;
        --update-units)
            [ "$update_units" = no ] || usage
            update_units=yes
            shift
            ;;
        --with-binaries)
            [ -z "$binaries_set" ] || usage
            with_binaries=yes
            binaries_set=yes
            shift
            ;;
        --without-binaries)
            [ -z "$binaries_set" ] || usage
            with_binaries=no
            binaries_set=yes
            shift
            ;;
        --replace-binaries)
            [ "$replace_binaries" = no ] || usage
            replace_binaries=yes
            shift
            ;;
        *) usage ;;
    esac
done
[ "$replace_binaries" = no ] || [ "$with_binaries" = yes ] ||
    die '--replace-binaries only applies with bundled binaries (not --without-binaries)'
require_root
[ -z "$device_arg" ] || valid_device "$device_arg" || die "invalid device id: $device_arg"

# The installed configuration is authoritative on a re-run; a fresh bundle has
# only the example beside it.
if [ -z "$conf_source" ] && regular "$PKG_ROOT/config/package.conf"; then
    conf_source=$PKG_ROOT/config/package.conf
fi
[ -n "$conf_source" ] || die 'no configuration: pass --config FILE (start from config/package.conf.example)'
conf_load "$conf_source"
conf_export
[ -z "$prefix_arg" ] || [ "$(abs_dir "$prefix_arg")" = "$PREFIX" ] ||
    die "PREFIX in $conf_source ($PREFIX) does not match --prefix $prefix_arg"
case $PREFIX in
    /|/usr|/etc|/var|/opt|/root|/home) die "refusing to install into $PREFIX" ;;
esac
[ ! -L "$PREFIX" ] || die "PREFIX is a symlink: $PREFIX"
[ ! -e "$PREFIX" ] || { [ -d "$PREFIX" ] && [ "$(file_uid "$PREFIX")" = 0 ] || die "PREFIX is not a root directory: $PREFIX"; }

# The bundled binary directory is chosen once, before anything is trusted, so
# the schema cross-check below can use the package's own jq when the configured
# JQ_BIN is one this install is about to publish.
vendor_arch=
vendor_dir=
if [ "$with_binaries" = yes ]; then
    case $(uname -m) in
        x86_64 | amd64) vendor_arch=amd64 ;;
        aarch64 | arm64) vendor_arch=arm64 ;;
        *) die "no bundled binaries for architecture: $(uname -m) (use --without-binaries)" ;;
    esac
    vendor_dir=$PKG_ROOT/vendor/linux/$vendor_arch
    [ -d "$vendor_dir" ] && [ ! -L "$vendor_dir" ] || die "bundle has no vendor/linux/$vendor_arch directory"
fi

# --- trust the bundle before touching the system -----------------------------
manifest_verify "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
manifest_extra_check "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
schema=$PKG_ROOT/config/package.conf.schema.json
[ -f "$schema" ] || die 'missing config/package.conf.schema.json'
key_tmp=$(mktemp) || die 'cannot stage key list'
schema_tmp=$(mktemp) || { rm -f -- "$key_tmp"; die 'cannot stage schema list'; }
# json_required_keys runs $JQ_BIN. When JQ_BIN is the binary this install will
# publish, it may not exist yet: stage the package's own jq for this one check
# and restore the configured path afterwards. Without bundled binaries a usable
# jq must already be present.
if [ "$with_binaries" = no ] && ! have_bin "$JQ_BIN"; then
    rm -f -- "$key_tmp" "$schema_tmp"
    die "required executable not found: JQ_BIN=$JQ_BIN (install jq or use --with-binaries)"
fi
schema_jq=
saved_jq_bin=$JQ_BIN
if [ "$with_binaries" = yes ] && ! have_bin "$JQ_BIN"; then
    schema_jq=$(mktemp) || { rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot stage jq for the schema check'; }
    if ! cp "$vendor_dir/jq" "$schema_jq" || ! chmod 0755 "$schema_jq"; then
        rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"
        die 'cannot stage bundled jq for the schema check'
    fi
    JQ_BIN=$schema_jq
fi
conf_keys | sort > "$key_tmp" || { rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot write key list'; }
json_required_keys "$schema" | sort > "$schema_tmp" || { rm -f -- "$key_tmp" "$schema_tmp" "$schema_jq"; die 'cannot read schema'; }
JQ_BIN=$saved_jq_bin
[ -z "$schema_jq" ] || rm -f -- "$schema_jq"
if ! cmp -s "$key_tmp" "$schema_tmp"; then
    rm -f -- "$key_tmp" "$schema_tmp"
    die 'lib/paths.sh and config/package.conf.schema.json disagree on the key set'
fi
rm -f -- "$key_tmp" "$schema_tmp"

[ -d "$PKG_ROOT/platform/$PLATFORM" ] || die "missing platform adapter: platform/$PLATFORM"
# Tools this package never ships must exist now. The bundled xray/jq/curl are
# required only when the installer is not going to publish them itself.
for dep in SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN; do
    eval "dep_path=\$$dep"
    have_bin "$dep_path" || die "required executable not found: $dep=$dep_path"
done
if [ "$with_binaries" = no ]; then
    for dep in XRAY_BIN JQ_BIN CURL_BIN; do
        eval "dep_path=\$$dep"
        have_bin "$dep_path" || die "required executable not found: $dep=$dep_path (or install with --with-binaries)"
    done
fi
[ -d "$SYSTEMD_UNIT_DIR" ] && [ ! -L "$SYSTEMD_UNIT_DIR" ] || die "SYSTEMD_UNIT_DIR is not a directory: $SYSTEMD_UNIT_DIR"
[ -d "$LOGROTATE_DIR" ] && [ ! -L "$LOGROTATE_DIR" ] || die "LOGROTATE_DIR is not a directory: $LOGROTATE_DIR"
"$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" --version >/dev/null 2>&1 ||
    die "SYSTEMCTL_BIN is not a working systemctl: $SYSTEMCTL_BIN"

# --- create the private tree ------------------------------------------------
for dir in "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" "$PREFIX/docs" "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR"; do
    if [ ! -e "$dir" ]; then
        mkdir -p -m 0700 -- "$dir" || die "cannot create $dir"
    fi
    [ -d "$dir" ] && [ ! -L "$dir" ] || die "not a directory: $dir"
done
chmod 0755 -- "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" "$PREFIX/docs" 2>/dev/null || :
for dir in "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR"; do
    [ "$(file_mode "$dir")" = 700 ] || chmod 0700 -- "$dir" || die "cannot secure $dir"
    private_dir "$dir" || die "refusing non-private directory: $dir"
done

lock_acquire "$STATE_DIR/install.lock.d" "$STATE_DIR" || die 'another install or upgrade is running'
trap 'lock_release "$STATE_DIR/install.lock.d"' 0

if [ "$(lock_status "$STATE_DIR/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

# --- operator configuration -------------------------------------------------
conf_dst=$PREFIX/config/package.conf
if [ -e "$conf_dst" ] || [ -L "$conf_dst" ]; then
    regular "$conf_dst" || die "configuration path is not a regular file: $conf_dst"
    cmp -s -- "$conf_source" "$conf_dst" ||
        die "installed configuration differs: $conf_dst (edit that file instead of publishing a new one)"
    [ "$(file_mode "$conf_dst")" = 600 ] || chmod 0600 -- "$conf_dst" || die "cannot secure $conf_dst"
else
    publish_file "$conf_source" "$conf_dst" 600
fi

# --- payload ----------------------------------------------------------------
# Directories for the payload are derived from the manifest, so the installed
# layout is exactly the bundle's, and no directory is created for a file the
# manifest does not name.
while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    rel=${line##* }
    case $rel in vendor/*) continue ;; esac
    case $rel in */*) mkdir -p -- "$PREFIX/${rel%/*}" || die "cannot create $PREFIX/${rel%/*}" ;; esac
done < "$PKG_ROOT/MANIFEST.sha256"
find "$PREFIX" -path "$STATE_DIR" -prune -o -path "$INBOX_DIR" -prune -o \
    -path "$LOG_DIR" -prune -o -type d -print 2>/dev/null | while IFS= read -r code_dir; do
    case $code_dir in "$PREFIX"|"$STATE_DIR"*|"$INBOX_DIR"*|"$LOG_DIR"*) continue ;; esac
    chmod 0755 -- "$code_dir" 2>/dev/null || :
done

published=$(mktemp "$STATE_DIR/.installed.XXXXXXXX") || die 'cannot stage installation record'
trap 'if [ -n "$published" ]; then rm -f -- "$published"; fi; lock_release "$STATE_DIR/install.lock.d"' 0
while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    mode=${line#* }
    mode=${mode%% *}
    rel=${line##* }
    case $rel in vendor/*) continue ;; esac
    publish_file "$PKG_ROOT/$rel" "$PREFIX/$rel" "$mode"
    manifest_write_entry "$published" "$PREFIX/$rel" || die "cannot record $PREFIX/$rel"
done < "$PKG_ROOT/MANIFEST.sha256"
publish_file "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256" 644
manifest_write_entry "$published" "$PREFIX/MANIFEST.sha256" || die 'cannot record MANIFEST.sha256'

# --- bundled binaries -------------------------------------------------------
# vendor/linux/<arch>/ travels inside the package. Publish xray, jq, curl and
# the geo assets to the paths the configuration names. An existing file with
# identical bytes is accepted; a different one is refused unless the operator
# asks for it with --replace-binaries. Every published path is recorded in
# installed.manifest so uninstall and status can account for it.
install_vendor_binary() { # SRC DST MODE
    ivb_src=$1
    ivb_dst=$2
    ivb_mode=$3
    regular "$ivb_src" || die "bundled binary missing: $ivb_src"
    case $ivb_dst in /*) ;; *) die "binary destination is not absolute: $ivb_dst" ;; esac
    ivb_dir=${ivb_dst%/*}
    [ -n "$ivb_dir" ] || die "invalid binary destination: $ivb_dst"
    if [ ! -e "$ivb_dir" ]; then
        mkdir -p -m 0755 -- "$ivb_dir" || die "cannot create $ivb_dir"
    fi
    [ -d "$ivb_dir" ] && [ ! -L "$ivb_dir" ] || die "binary directory is not a plain directory: $ivb_dir"
    if [ -e "$ivb_dst" ] || [ -L "$ivb_dst" ]; then
        regular "$ivb_dst" || die "refusing to replace non-regular path: $ivb_dst"
        if [ "$(sha256_of "$ivb_dst")" = "$(sha256_of "$ivb_src")" ]; then
            [ "$(file_mode "$ivb_dst")" = "$ivb_mode" ] || chmod "$ivb_mode" -- "$ivb_dst" ||
                die "cannot set mode on $ivb_dst"
            manifest_write_entry "$published" "$ivb_dst" || die "cannot record $ivb_dst"
            return 0
        fi
        [ "$replace_binaries" = yes ] ||
            die "binary differs from the bundle: $ivb_dst (re-run with --replace-binaries)"
    fi
    ivb_tmp=$(mktemp "$ivb_dir/.vendor.XXXXXXXX") || die "cannot stage $ivb_dst"
    if ! cp -- "$ivb_src" "$ivb_tmp" || ! chmod "$ivb_mode" "$ivb_tmp" ||
        ! chown 0:0 "$ivb_tmp" || ! mv -fT -- "$ivb_tmp" "$ivb_dst"; then
        rm -f -- "$ivb_tmp"
        die "cannot install $ivb_dst"
    fi
    [ "$(sha256_of "$ivb_dst")" = "$(sha256_of "$ivb_src")" ] ||
        die "installed binary does not match its source: $ivb_dst"
    manifest_write_entry "$published" "$ivb_dst" || die "cannot record $ivb_dst"
}

if [ "$with_binaries" = yes ]; then
    install_vendor_binary "$vendor_dir/xray" "$XRAY_BIN" 755
    install_vendor_binary "$vendor_dir/jq" "$JQ_BIN" 755
    install_vendor_binary "$vendor_dir/curl" "$CURL_BIN" 755
    install_vendor_binary "$vendor_dir/geoip.dat" "$XRAY_ASSET_DIR/geoip.dat" 644
    install_vendor_binary "$vendor_dir/geosite.dat" "$XRAY_ASSET_DIR/geosite.dat" 644
    "$XRAY_BIN" version >/dev/null 2>&1 || die "installed xray failed its self-check: $XRAY_BIN version"
    "$JQ_BIN" --version >/dev/null 2>&1 || die "installed jq failed its self-check: $JQ_BIN --version"
fi

# --- device id --------------------------------------------------------------
if regular "$DEVICE_FILE"; then
    installed_device=$(sed -n '1p' "$DEVICE_FILE" | tr -d '\r') || die 'cannot read device id'
    valid_device "$installed_device" || die "invalid installed device id: $installed_device"
    [ -z "$device_arg" ] || [ "$device_arg" = "$installed_device" ] ||
        die "this installation belongs to device $installed_device"
    device=$installed_device
else
    [ -n "$device_arg" ] || die 'first install requires --device ID'
    device_tmp=$(mktemp "$STATE_DIR/.device.XXXXXXXX") || die 'cannot stage device id'
    if ! printf '%s\n' "$device_arg" > "$device_tmp" || ! chmod 0600 "$device_tmp" ||
        ! chown 0:0 "$device_tmp" || ! mv -fT -- "$device_tmp" "$DEVICE_FILE"; then
        rm -f -- "$device_tmp"
        die 'cannot write device id'
    fi
    device=$device_arg
fi

# --- rendered units and logrotate -------------------------------------------
unit_owned() { # PATH
    [ -f "$INSTALLED_MANIFEST" ] || return 1
    uo_sum=$(awk -v p="$1" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || uo_sum=
    [ -n "$uo_sum" ] && [ "$(sha256_of "$1")" = "$uo_sum" ]
}
install_rendered() { # SRC DST
    if render_differs "$1" "$2"; then
        if [ -e "$2" ] || [ -L "$2" ]; then
            [ "$update_units" = yes ] ||
                die "rendered $2 differs; re-run with --update-units to replace it"
            regular "$2" || die "refusing non-regular path: $2"
            unit_owned "$2" || die "refusing to replace an edited file: $2"
        fi
        publish_rendered "$1" "$2" 644 yes
    else
        publish_rendered "$1" "$2" 644 no
    fi
    manifest_write_entry "$published" "$2" || die "cannot record $2"
}
install_rendered "$PKG_ROOT/platform/$PLATFORM/units/guard.service.in" "$SYSTEMD_UNIT_DIR/$GUARD_UNIT"
install_rendered "$PKG_ROOT/platform/$PLATFORM/units/apply.service.in" "$SYSTEMD_UNIT_DIR/$APPLY_UNIT"
install_rendered "$PKG_ROOT/platform/$PLATFORM/units/apply.timer.in" "$SYSTEMD_UNIT_DIR/$TIMER_UNIT"
install_rendered "$PKG_ROOT/platform/$PLATFORM/logrotate.conf.in" "$LOGROTATE_FILE"

# --- Xray geo asset drop-in -------------------------------------------------
# Xray finds geoip.dat/geosite.dat through XRAY_LOCATION_ASSET. That belongs in a
# drop-in for the existing Xray unit, not in the unit itself: this package does
# not own xray.service. The drop-in is a rendered, recorded file, so a second run
# is idempotent, a differing file needs --update-units, and uninstall can delete
# exactly this file again.
install_asset_dropin() {
    iad_src=$PKG_ROOT/platform/$PLATFORM/units/xray-asset-dropin.conf.in
    iad_dst=$XRAY_ASSET_DROPIN
    regular "$iad_src" || die "missing drop-in template: $iad_src"
    [ -n "$XRAY_ASSET_DROPIN_DIR" ] && [ "$XRAY_ASSET_DROPIN_DIR" != "$iad_dst" ] ||
        die "invalid XRAY_ASSET_DROPIN: $iad_dst"
    if [ ! -e "$XRAY_ASSET_DROPIN_DIR" ]; then
        mkdir -p -m 0755 -- "$XRAY_ASSET_DROPIN_DIR" || die "cannot create $XRAY_ASSET_DROPIN_DIR"
    fi
    [ -d "$XRAY_ASSET_DROPIN_DIR" ] && [ ! -L "$XRAY_ASSET_DROPIN_DIR" ] ||
        die "drop-in directory is not a plain directory: $XRAY_ASSET_DROPIN_DIR"
    if render_differs "$iad_src" "$iad_dst"; then
        if [ -e "$iad_dst" ] || [ -L "$iad_dst" ]; then
            [ "$update_units" = yes ] ||
                die "rendered $iad_dst differs; re-run with --update-units to replace it"
            regular "$iad_dst" || die "refusing non-regular path: $iad_dst"
        fi
        publish_rendered "$iad_src" "$iad_dst" 644 yes
    else
        publish_rendered "$iad_src" "$iad_dst" 644 no
    fi
    manifest_write_entry "$published" "$iad_dst" || die "cannot record $iad_dst"
}
install_asset_dropin

# --- record and reload systemd ----------------------------------------------
sort -o "$published" "$published" || die 'cannot sort installation record'
if ! chmod 0600 "$published" || ! chown 0:0 "$published" ||
    ! mv -fT -- "$published" "$INSTALLED_MANIFEST"; then
    die 'cannot write installation record'
fi
published=
"$TIMEOUT_BIN" -k 5s 60s "$SYSTEMCTL_BIN" daemon-reload || die 'systemctl daemon-reload failed'

printf 'proxy-package: installed %s into %s\n' "$(sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" "$PREFIX"
printf 'proxy-package: device=%s units=%s %s %s\n' "$device" "$GUARD_UNIT" "$APPLY_UNIT" "$TIMER_UNIT"
printf '%s\n' 'proxy-package: no unit was enabled or started; next:'
printf '  %s enable --now %s\n' "$SYSTEMCTL_BIN" "$TIMER_UNIT"
printf '  %s enable --now %s\n' "$SYSTEMCTL_BIN" "$GUARD_UNIT"
