#!/system/bin/sh
# Install the Android package into the prefix named by its own configuration.
#
#   install.sh --config FILE [--device ID] [--skeleton]
#
# The configuration declares every path, port, mark and limit the package uses;
# nothing is compiled in. Installation is inert: it verifies the bundle,
# publishes the code, writes the device id and renders the service.d hook. It
# never starts the guard or Xray; docs/INSTALL.md lists the two commands that
# follow.
#
# Exit codes: 0 installed (or already identical), 1 refused, nothing changed.
set -eu
umask 077
PKG_ROOT=$(CDPATH= cd -P -- "$(dirname -- "$0")/.." && pwd) || exit 1
. "$PKG_ROOT/lib/common.sh"
. "$PKG_ROOT/lib/paths.sh"
. "$PKG_ROOT/lib/lock.sh"
. "$PKG_ROOT/lib/json.sh"

usage() { printf '%s\n' 'usage: install.sh --config FILE [--device ID] [--skeleton]' >&2; exit 2; }
conf_source=
device_arg=
skeleton=no
while [ "$#" -gt 0 ]; do
    case $1 in
        --config)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$conf_source" ] || usage
            conf_source=$2; shift 2 ;;
        --device)
            [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$device_arg" ] || usage
            device_arg=$2; shift 2 ;;
        --skeleton)
            [ "$skeleton" = no ] || usage
            skeleton=yes; shift ;;
        *) usage ;;
    esac
done
require_root
[ -z "$device_arg" ] || valid_device "$device_arg" || die "invalid device id: $device_arg"

# The installed configuration is authoritative on a re-run; a fresh bundle has
# only the example beside it.
if [ -z "$conf_source" ] && regular "$PKG_ROOT/config/android.conf"; then
    conf_source=$PKG_ROOT/config/android.conf
fi
[ -n "$conf_source" ] || die 'no configuration: pass --config FILE (start from config/android.conf.example)'
conf_load "$conf_source"
conf_export
case $PREFIX in
    /|/data|/data/adb) die "refusing to install into $PREFIX" ;;
esac
[ ! -L "$PREFIX" ] || die "PREFIX is a symlink: $PREFIX"
[ ! -e "$PREFIX" ] || { [ -d "$PREFIX" ] && [ ! -L "$PREFIX" ] && [ "$(file_uid "$PREFIX")" = 0 ] ||
    die "PREFIX is not a root directory: $PREFIX"; }

# --- trust the bundle before touching the system -----------------------------
manifest_verify "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
manifest_extra_check "$PKG_ROOT" "$PKG_ROOT/MANIFEST.sha256"
schema=$PKG_ROOT/config/android.conf.schema.json
regular "$schema" || die 'missing config/android.conf.schema.json'
key_tmp=$(bb mktemp) || die 'cannot stage key list'
schema_tmp=$(bb mktemp) || { bb rm -f -- "$key_tmp"; die 'cannot stage schema list'; }
conf_keys | bb sort > "$key_tmp" || { bb rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot write key list'; }
json_required_keys "$schema" | bb sort > "$schema_tmp" ||
    { bb rm -f -- "$key_tmp" "$schema_tmp"; die 'cannot read schema'; }
if ! bb cmp -s "$key_tmp" "$schema_tmp"; then
    bb rm -f -- "$key_tmp" "$schema_tmp"
    die 'lib/paths.sh and config/android.conf.schema.json disagree on the key set'
fi
bb rm -f -- "$key_tmp" "$schema_tmp"

[ -d "$PKG_ROOT/platform/android" ] || die 'missing platform adapter: platform/android'
for dep in BUSYBOX_BIN JQ_BIN XRAY_BIN; do
    eval "dep_path=\$$dep"
    have_bin "$dep_path" || die "required executable not found: $dep=$dep_path"
done
for tool in sh ss curl iptables ip6tables ip sysctl; do
    have_bin "$SYSTEM_BIN/$tool" || die "required system tool not found: $SYSTEM_BIN/$tool"
done
[ -d "$SERVICE_D_DIR" ] && [ ! -L "$SERVICE_D_DIR" ] ||
    bb mkdir -m 0700 -- "$SERVICE_D_DIR" || die "cannot create SERVICE_D_DIR: $SERVICE_D_DIR"

applets='tr awk cat chgrp chmod chown cmp cp cut dirname find flock grep head id mkdir mktemp mv realpath rm sed sha256sum sleep sort stat tail wc'
available=$(bb --list) || die 'cannot enumerate BusyBox applets'
for f in $applets; do printf '%s\n' "$available" | bb grep -qx "$f" || die "BusyBox applet missing: $f"; done

# --- private tree -----------------------------------------------------------
if absent "$PHONE_ROOT"; then bb mkdir -m 0700 -- "$PHONE_ROOT" || die "cannot create $PHONE_ROOT"; fi
[ -d "$PHONE_ROOT" ] && [ ! -L "$PHONE_ROOT" ] || die "PHONE_ROOT is not a directory: $PHONE_ROOT"
for d in "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" "$PREFIX/docs" \
    "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR"; do
    if absent "$d"; then bb mkdir -m 0700 -- "$d" || die "cannot create $d"; fi
    [ -d "$d" ] && [ ! -L "$d" ] || die "not a directory: $d"
done
for d in "$PREFIX" "$PREFIX/bin" "$PREFIX/lib" "$PREFIX/config" "$PREFIX/docs"; do
    bb chmod 0755 -- "$d" 2>/dev/null || :
done
for d in "$STATE_DIR" "$INBOX_DIR" "$LOG_DIR"; do
    [ "$(file_mode "$d")" = 700 ] || bb chmod 0700 -- "$d" || die "cannot secure $d"
    private_dir "$d" || die "refusing non-private directory: $d"
done

lock_acquire "$STATE/install.lock.d" "$STATE" || die 'another install or upgrade is running'
stage=
cap_dir=
trap '[ -z "$stage" ] || bb rm -f -- "$stage"; [ -z "$cap_dir" ] || bb rm -rf -- "$cap_dir"; lock_release "$STATE/install.lock.d"' 0
trap 'exit 1' HUP INT TERM
if [ "$(lock_status "$STATE/apply.lock.d")" = busy ]; then
    die 'an apply transaction is running; retry after it finishes'
fi

# --- capability self-test ---------------------------------------------------
# An applet can exist and still reject the option the package depends on.
cap_bad=
capability_check() {
    cap_bad=
    cap_dir=$(bb mktemp -d "$PHONE_ROOT/.pkg-probe.XXXXXXXX" 2>/dev/null) || {
        cap_dir=; cap_bad=' mktemp-d'; return 0
    }
    [ -d "$cap_dir" ] && [ ! -L "$cap_dir" ] || { cap_bad="$cap_bad mktemp-d"; return 0; }
    case $(bb stat -c '%a' "$cap_dir" 2>/dev/null) in
        ''|*[!0-7]*) cap_bad="$cap_bad stat-c" ;;
    esac
    printf '1\n' > "$cap_dir/mv-src" 2>/dev/null || cap_bad="$cap_bad mv-nT"
    printf '2\n' > "$cap_dir/mv-dst" 2>/dev/null || cap_bad="$cap_bad mv-nT"
    if bb mv -nT -- "$cap_dir/mv-src" "$cap_dir/mv-dst" 2>/dev/null &&
        regular "$cap_dir/mv-src" && [ "$(bb cat -- "$cap_dir/mv-dst" 2>/dev/null)" = 2 ]; then :; else
        cap_bad="$cap_bad mv-nT"
    fi
    if bb mv -fT -- "$cap_dir/mv-src" "$cap_dir/mv-dst" 2>/dev/null &&
        absent "$cap_dir/mv-src" && [ "$(bb cat -- "$cap_dir/mv-dst" 2>/dev/null)" = 1 ]; then :; else
        cap_bad="$cap_bad mv-fT"
    fi
    : > "$cap_dir/lock-file" || cap_bad="$cap_bad flock"
    if bb flock -n "$cap_dir/lock-file" true 2>/dev/null; then :; else cap_bad="$cap_bad flock"; fi
    case $(bb setsid "$ANDROID_SH" -c 'printf ok' 2>/dev/null) in
        ok) ;;
        *) cap_bad="$cap_bad setsid" ;;
    esac
    if bb timeout -k 1 1 "$ANDROID_SH" -c ':' 2>/dev/null; then :; else cap_bad="$cap_bad timeout-k"; fi
    return 0
}
capability_check
if [ -n "$cap_bad" ]; then
    printf 'proxy-package: tool capability check failed:%s\n' "$cap_bad" >&2
    die 'refusing to install: required BusyBox capabilities are unavailable'
fi
[ -z "$cap_dir" ] || bb rm -rf -- "$cap_dir"
cap_dir=

# --- service.d hook preflight ----------------------------------------------
# The hook path is outside PREFIX. Prove now that it can be written or already
# matches, before the payload is touched; render_hook publishes it at the end.
hook_preflight() {
    [ -e "$BOOT_HOOK" ] || [ -L "$BOOT_HOOK" ] || return 0
    regular "$BOOT_HOOK" || die "service.d path is not a regular file: $BOOT_HOOK"
    hp_tmp=$(bb mktemp "$STATE/.hookcheck.XXXXXXXX") || die 'cannot stage the service hook check'
    if ! conf_render "$PKG_ROOT/platform/android/service-hook.sh.in" "$hp_tmp"; then
        bb rm -f -- "$hp_tmp"; die 'cannot render platform/android/service-hook.sh.in'
    fi
    if bb cmp -s -- "$hp_tmp" "$BOOT_HOOK"; then
        bb rm -f -- "$hp_tmp"; return 0
    fi
    hp_prev=
    if regular "$INSTALLED_MANIFEST"; then
        hp_prev=$(bb awk -v p="$BOOT_HOOK" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || hp_prev=
    fi
    if [ -z "$hp_prev" ] || [ "$(sha256_of "$BOOT_HOOK")" != "$hp_prev" ]; then
        bb rm -f -- "$hp_tmp"
        die "refusing to replace an unmanaged service.d hook: $BOOT_HOOK"
    fi
    bb rm -f -- "$hp_tmp"
}
hook_preflight

# --- operator configuration -------------------------------------------------
conf_dst=$PREFIX/config/android.conf
if [ -e "$conf_dst" ] || [ -L "$conf_dst" ]; then
    regular "$conf_dst" || die "configuration path is not a regular file: $conf_dst"
    bb cmp -s -- "$conf_source" "$conf_dst" ||
        die "installed configuration differs: $conf_dst (edit that file instead of publishing a new one)"
    [ "$(file_mode "$conf_dst")" = 600 ] || bb chmod 0600 -- "$conf_dst" || die "cannot secure $conf_dst"
else
    publish_file "$conf_source" "$conf_dst" 600
fi

# --- payload ----------------------------------------------------------------
published=$(bb mktemp "$STATE/.installed.XXXXXXXX") || die 'cannot stage installation record'
trap '[ -z "$stage" ] || bb rm -f -- "$stage"; [ -z "$cap_dir" ] || bb rm -rf -- "$cap_dir"; [ -z "$published" ] || bb rm -f -- "$published"; lock_release "$STATE/install.lock.d"' 0
while IFS= read -r line || [ -n "$line" ]; do
    case $line in ''|'#'*) continue ;; esac
    mode=${line#* }
    mode=${mode%% *}
    rel=${line##* }
    case $rel in */*) bb mkdir -p -- "$PREFIX/${rel%/*}" || die "cannot create $PREFIX/${rel%/*}" ;; esac
    publish_file "$PKG_ROOT/$rel" "$PREFIX/$rel" "$mode"
    manifest_write_entry "$published" "$PREFIX/$rel" || die "cannot record $PREFIX/$rel"
done < "$PKG_ROOT/MANIFEST.sha256"
publish_file "$PKG_ROOT/MANIFEST.sha256" "$PREFIX/MANIFEST.sha256" 644
manifest_write_entry "$published" "$PREFIX/MANIFEST.sha256" || die 'cannot record MANIFEST.sha256'

# --- device id --------------------------------------------------------------
if regular "$DEVICE_FILE"; then
    installed_device=$(bb sed -n '1p' "$DEVICE_FILE" | bb tr -d '\r') || die 'cannot read device id'
    valid_device "$installed_device" || die "invalid installed device id: $installed_device"
    [ -z "$device_arg" ] || [ "$device_arg" = "$installed_device" ] ||
        die "this installation belongs to device $installed_device"
    device=$installed_device
else
    [ -n "$device_arg" ] || die 'first install requires --device ID'
    stage=$(bb mktemp "$STATE/.device.XXXXXXXX") || die 'cannot stage device id'
    if ! printf '%s\n' "$device_arg" > "$stage" || ! bb chmod 0600 "$stage" ||
        ! bb chown 0:0 "$stage" || ! bb mv -fT -- "$stage" "$DEVICE_FILE"; then
        bb rm -f -- "$stage"; stage=
        die 'cannot write device id'
    fi
    stage=
    device=$device_arg
fi

# --- rendered service.d hook ------------------------------------------------
# The hook is a derived artifact: an identical file is accepted, and a changed
# one is replaced only while its current bytes still match the previous
# installation record. A foreign file is never overwritten.
render_hook() {
    rh_src=$PKG_ROOT/platform/android/service-hook.sh.in
    regular "$rh_src" || die 'missing platform/android/service-hook.sh.in'
    stage=$(bb mktemp "$STATE/.hook.XXXXXXXX") || die 'cannot stage the service hook'
    conf_render "$rh_src" "$stage" || { bb rm -f -- "$stage"; stage=; die 'cannot render the service hook'; }
    bb chmod 0755 "$stage" || { bb rm -f -- "$stage"; stage=; die 'cannot set hook mode'; }
    if [ -e "$BOOT_HOOK" ] || [ -L "$BOOT_HOOK" ]; then
        regular "$BOOT_HOOK" || { bb rm -f -- "$stage"; stage=; die "service.d path is not a regular file: $BOOT_HOOK"; }
        if bb cmp -s -- "$stage" "$BOOT_HOOK"; then
            bb rm -f -- "$stage"; stage=
            [ "$(file_mode "$BOOT_HOOK")" = 755 ] || bb chmod 0755 -- "$BOOT_HOOK"
            # An identical hook is still ours: refresh its entry so a reinstall
            # keeps the file in installed.manifest and uninstall can remove it.
            manifest_write_entry "$published" "$BOOT_HOOK" || die 'cannot record the service hook'
            return 0
        fi
        prev=
        if regular "$INSTALLED_MANIFEST"; then
            prev=$(bb awk -v p="$BOOT_HOOK" '$3==p {print $1; exit}' "$INSTALLED_MANIFEST" 2>/dev/null) || prev=
        fi
        [ -n "$prev" ] && [ "$(sha256_of "$BOOT_HOOK")" = "$prev" ] ||
            { bb rm -f -- "$stage"; stage=; die "refusing to replace an unmanaged hook: $BOOT_HOOK"; }
    fi
    bb chown 0:0 "$stage" || { bb rm -f -- "$stage"; stage=; die 'cannot chown the service hook'; }
    bb mv -fT -- "$stage" "$BOOT_HOOK" || { bb rm -f -- "$stage"; stage=; die 'cannot publish the service hook'; }
    stage=
    regular "$BOOT_HOOK" && [ "$(file_mode "$BOOT_HOOK")" = 755 ] || die 'published service hook has the wrong mode'
    manifest_write_entry "$published" "$BOOT_HOOK" || die 'cannot record the service hook'
}
render_hook

# --- ownership marker and record -------------------------------------------
if absent "$STATE/package-owned"; then
    stage=$(bb mktemp "$STATE/.marker.XXXXXXXX") || die 'cannot stage ownership marker'
    printf '%s\n' 'package-owned' > "$stage" && bb chmod 0600 "$stage" &&
        bb mv -fT -- "$stage" "$STATE/package-owned" || { bb rm -f -- "$stage"; stage=; die 'cannot publish marker'; }
    stage=
else
    regular "$STATE/package-owned" || die 'invalid ownership marker'
fi
bb sort -o "$published" "$published" || die 'cannot sort installation record'
if ! bb chmod 0600 "$published" || ! bb chown 0:0 "$published" ||
    ! bb mv -fT -- "$published" "$INSTALLED_MANIFEST"; then
    die 'cannot write installation record'
fi
published=
bb sync 2>/dev/null || true

# --- post conditions --------------------------------------------------------
if [ "$skeleton" = yes ] && absent "$CONFIG"; then
    if regular "$PHONE_ROOT/pool/state/handoff/active.json"; then
        printf '%s\n' "proxy-package: legacy generation present; --skeleton skipped, run $PREFIX/platform/android/seed-base.sh to copy it" >&2
    elif ! "$ANDROID_SH" "$PREFIX/platform/android/seed-base.sh" --skeleton; then
        die 'skeleton base config was not generated'
    fi
fi
printf 'proxy-package: installed %s into %s\n' "$(bb sed -n '1p' "$PREFIX/VERSION" 2>/dev/null || printf unknown)" "$PREFIX"
if absent "$CONFIG"; then base=missing; else base=present; fi
printf 'proxy-package: device=%s base=%s\n' "$device" "$base"
printf '%s\n' 'proxy-package: no service started; the hook runs at next boot (late_start)'
if [ -x "$SSHD_BIN" ]; then
    printf '%s\n' 'proxy-package: phone sshd binary present; the guard starts it if it is not already listening'
fi
if [ "$base" = missing ]; then
    if regular "$PHONE_ROOT/pool/state/handoff/active.json"; then
        printf '%s\n' "proxy-package: base config missing; run $PREFIX/platform/android/seed-base.sh to copy it from the legacy generation" >&2
    else
        printf '%s\n' "proxy-package: no legacy system on this machine; run $PREFIX/platform/android/seed-base.sh --skeleton (or install with --skeleton)" >&2
    fi
fi
printf '%s\n' "proxy-package: start now with: $ANDROID_SH $BOOT_HOOK"
printf '%s\n' 'proxy-package: or reboot; service.d starts the guard in late_start'
