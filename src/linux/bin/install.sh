#!/bin/sh
# Install the package into the prefix named by its own configuration.
#
#   bin/install.sh --config FILE [--device ID] [--prefix DIR] [--update-units]
#
# The configuration declares every path and unit name the package uses; nothing
# is compiled in. Installation is inert: it verifies the bundle, publishes the
# code, renders the units and runs daemon-reload. It never enables, starts or
# stops a unit; docs/INSTALL.md lists the two commands that follow.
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
    printf '%s\n' 'usage: install.sh [--config FILE] [--device ID] [--prefix DIR] [--update-units]' >&2
    exit 2
}
conf_source=
device_arg=
prefix_arg=
update_units=no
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
        *) usage ;;
    esac
done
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

# --- trust the bundle before touching the system -----------------------------
manifest_verify "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
manifest_extra_check "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
schema=$PKG_ROOT/config/package.conf.schema.json
[ -f "$schema" ] || die 'missing config/package.conf.schema.json'
key_tmp=$(mktemp) || die 'cannot stage key list'
schema_tmp=$(mktemp) || { rm -f -- "$key_tmp"; die 'cannot stage schema list'; }
conf_keys | sort > "$key_tmp" || { rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot write key list'; }
json_required_keys "$schema" | sort > "$schema_tmp" ||
    { rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot read schema'; }
if ! cmp -s "$key_tmp" "$schema_tmp"; then
    rm -f -- "$key_tmp" "$schema_tmp"
    die 'lib/paths.sh and config/package.conf.schema.json disagree on the key set'
fi
rm -f -- "$key_tmp" "$schema_tmp"

[ -d "$PKG_ROOT/platform/$PLATFORM" ] || die "missing platform adapter: platform/$PLATFORM"
for dep in XRAY_BIN JQ_BIN CURL_BIN SS_BIN TIMEOUT_BIN FLOCK_BIN SYSTEMCTL_BIN; do
    eval "dep_path=\$$dep"
    have_bin "$dep_path" || die "required executable not found: $dep=$dep_path"
done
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
    publish_file "$PKG_ROOT/$rel" "$PREFIX/$rel" "$mode"
    manifest_write_entry "$published" "$PREFIX/$rel" || die "cannot record $PREFIX/$rel"
done < "$PKG_ROOT/MANIFEST.sha256"
publish_file "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256" 644
manifest_write_entry "$published" "$PREFIX/MANIFEST.sha256" || die 'cannot record MANIFEST.sha256'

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
