#!/bin/sh
# Upgrade an existing installation in place.
#
# Before any file is replaced the current installation (files, rendered units
# and installed.json) is copied to <root>/state/backups/<version>-<timestamp>.
# If the new version cannot be installed and the backup is restored completely
# the exit code is 2; if the restore itself is incomplete the exit code is 3
# and the backup path is printed for manual recovery. Exit 1 means nothing was
# changed.
set -eu
umask 022
export PYTHONDONTWRITEBYTECODE=1

here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
new_version=$(cat "$here/VERSION")
PY=$(command -v python3 || true)
if [ -z "$PY" ]; then
    echo 'python3 is required' >&2
    exit 1
fi

root= dry=0
while [ "$#" -gt 0 ]; do
    case $1 in
        --root) root=$2; shift 2 ;;
        --dry-run) dry=1; shift ;;
        -h|--help) echo "Usage: $0 [--root DIR] [--dry-run]"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$root" ]; then
    root=$("$PY" "$here/lib/config.py" --defaults --key install.root)
fi

installed=$root/state/installed.json
[ -f "$installed" ] || { echo "no installation record at $installed" >&2; exit 1; }

meta() {
    "$PY" - "$installed" "$1" <<'PY'
import json, sys
path, key = sys.argv[1], sys.argv[2]
try:
    doc = json.load(open(path))
except (OSError, ValueError):
    sys.exit(1)
value = doc.get(key)
print('' if value is None else value)
PY
}

config=$(meta config)
state=$(meta state)
python_bin=$(meta python)
units=$(meta units_dir)
old_version=$(meta version)
default_units=$("$PY" "$here/lib/config.py" --defaults --key install.units)
service_name=$("$PY" "$here/lib/config.py" --config "$config" --get units.service)
timer_name=$("$PY" "$here/lib/config.py" --config "$config" --get units.timer)

[ -n "$config" ] && [ -n "$state" ] && [ -n "$python_bin" ] && [ -n "$units" ] ||
    { echo 'installation record is incomplete' >&2; exit 1; }
[ -x "$python_bin" ] || { echo "python interpreter is not executable: $python_bin" >&2; exit 1; }

"$PY" "$here/lib/config.py" --config "$config" --schema "$here/config/config.schema.json" --validate
( cd "$here" && sha256sum -c MANIFEST.sha256 >/dev/null ) ||
    { echo 'package manifest verification failed' >&2; exit 1; }

if [ "$dry" -eq 1 ]; then
    echo "dry run: would upgrade $old_version -> $new_version at $root"
    exit 0
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
backup=$root/state/backups/"$old_version-$stamp"
mkdir -p "$backup/files"
cp "$installed" "$backup/installed.json"

# The upgrade commits exactly these paths; the rollback removes only the ones
# the previous installation did not record (files it created), never a file that
# was already in the root.
new_files=$(while read -r _hash rel; do printf '%s\n' "$rel"; done < "$here/MANIFEST.sha256")
new_files="$new_files
lib/generated/shell.env
lib/generated/contract.ps1"
new_units="$units/$service_name
$units/$timer_name"

"$PY" - "$installed" "$backup/files" "$units" <<'PY'
import json, os, shutil, sys
record_path, files_dir, units = sys.argv[1:4]
doc = json.load(open(record_path))
for rel in doc.get('files', {}):
    src = os.path.join(doc['install_root'], rel)
    if os.path.isfile(src):
        dst = os.path.join(files_dir, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)
for path in doc.get('units', {}):
    if os.path.isfile(path):
        dst = os.path.join(files_dir, 'units', os.path.basename(path))
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(path, dst)
with open(os.path.join(os.path.dirname(files_dir), 'BACKUP-OK'), 'w') as stream:
    stream.write('complete\n')
PY

if [ ! -f "$backup/BACKUP-OK" ]; then
    echo "backup did not complete: $backup" >&2
    exit 1
fi
echo "backup: $backup"

rollback() {
    status=0
    "$PY" - "$installed" "$backup/files" "$new_files" <<'PY' || status=1
import json, os, shutil, sys
record_path, files_dir, new_blob = sys.argv[1:4]
doc = json.load(open(record_path))
root = doc['install_root']
old = set(doc.get('files', {}))
for rel in sorted(old):
    src = os.path.join(files_dir, rel)
    dst = os.path.join(root, rel)
    if not os.path.isfile(src):
        raise SystemExit(1)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)
for rel in [line for line in new_blob.splitlines() if line.strip()]:
    if rel in old:
        continue
    path = os.path.join(root, rel)
    if os.path.lexists(path):
        os.unlink(path)
PY
    "$PY" - "$installed" "$backup" "$new_units" <<'PY' || status=1
import json, os, shutil, sys
record_path, backup, units_blob = sys.argv[1:4]
doc = json.load(open(os.path.join(backup, 'installed.json')))
old_units = set(doc.get('units', {}))
for path in old_units:
    src = os.path.join(backup, 'files', 'units', os.path.basename(path))
    if not os.path.isfile(src):
        raise SystemExit(1)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    shutil.copy2(src, path)
for path in [line for line in units_blob.splitlines() if line.strip()]:
    if path in old_units:
        continue
    if os.path.lexists(path):
        os.unlink(path)
shutil.copy2(os.path.join(backup, 'installed.json'), record_path)
PY
    if command -v systemctl >/dev/null 2>&1 && [ "$units" = "$default_units" ]; then
        systemctl daemon-reload || true
    fi
    return "$status"
}

install_file() {
    src=$1
    rel=${src#"$here"/}
    # Same rule as install.sh: the packaged vendor binaries (curl/jq/xray) are
    # executables, so an upgrade must not strip their mode. Hashing a file says
    # nothing about whether it can still be run.
    case $rel in
        bin/*|*.sh) mode=0755 ;;
        vendor/*/xray*|vendor/*/jq*|vendor/*/curl*) mode=0755 ;;
        vendor/xray*|vendor/jq|vendor/curl) mode=0755 ;;
        *) mode=0644 ;;
    esac
    dest=$root/$rel
    mkdir -p "$(dirname "$dest")"
    install -m "$mode" "$src" "$dest"
}

render_unit() {
    template=$1
    target=$2
    on_boot=$("$PY" "$here/lib/config.py" --config "$config" --get schedule.on_boot)
    period=$("$PY" "$here/lib/config.py" --config "$config" --get schedule.period)
    random_delay=$("$PY" "$here/lib/config.py" --config "$config" --get schedule.random_delay)
    timeout_start=$("$PY" "$here/lib/config.py" --config "$config" --get schedule.timeout_start)
    timeout_stop=$("$PY" "$here/lib/config.py" --config "$config" --get schedule.timeout_stop)
    sed -e "s|@INSTALL_ROOT@|$root|g" -e "s|@PYTHON@|$python_bin|g" \
        -e "s|@CONFIG@|$config|g" -e "s|@STATE@|$state|g" \
        -e "s|@ON_BOOT@|$on_boot|g" -e "s|@PERIOD@|$period|g" \
        -e "s|@RANDOM_DELAY@|$random_delay|g" \
        -e "s|@TIMEOUT_START@|$timeout_start|g" -e "s|@TIMEOUT_STOP@|$timeout_stop|g" \
        -e "s|@SERVICE@|$service_name|g" "$template" > "$target.tmp"
    mv "$target.tmp" "$target"
}

if ! (
    # A failing command inside this subshell is not fatal on its own, because
    # errexit is ignored in a subshell tested by ``if``; every step that can
    # fail on its own exits explicitly instead.
    while read -r _hash rel; do
        install_file "$here/$rel" || exit 1
    done < "$here/MANIFEST.sha256"
    "$python_bin" "$root/lib/generate.py" --config "$config" --root "$root" >/dev/null || exit 1
    "$python_bin" "$root/lib/generate.py" --config "$config" --root "$root" --check >/dev/null || exit 1
    mkdir -p "$units" || exit 1
    render_unit "$here/systemd/proxy-distributor.service.in" "$units/$service_name" || exit 1
    render_unit "$here/systemd/proxy-distributor.timer.in" "$units/$timer_name" || exit 1
    chmod 0644 "$units/$service_name" "$units/$timer_name" || exit 1
    "$python_bin" - "$root" "$new_version" "$config" "$state" "$python_bin" "$units" \
        "$new_files" "$new_units" <<'PY' || exit 1
import datetime, os, sys
root, version, config, state, python_bin, units, files_blob, units_blob = sys.argv[1:9]
sys.path.insert(0, os.path.join(root, 'lib'))
import state as state_module
meta = {
    'package': 'proxy-distributor',
    'version': version,
    'installed_at': datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'install_root': root,
    'config': config,
    'state': state,
    'units_dir': units,
    'python': python_bin,
}
files = [line for line in files_blob.splitlines() if line.strip()]
unit_paths = [line for line in units_blob.splitlines() if line.strip()]
record = state_module.build_install_record(root, meta, files, unit_paths)
state_module.write_installed(root, record)
PY
); then
    echo 'upgrade failed; restoring the previous installation' >&2
    if rollback; then
        echo "rolled back to $old_version; backup kept at $backup" >&2
        exit 2
    fi
    echo "ROLLBACK INCOMPLETE: restore manually from $backup" >&2
    exit 3
fi

if command -v systemctl >/dev/null 2>&1 && [ "$units" = "$default_units" ]; then
    systemctl daemon-reload
fi
echo "upgraded proxy-distributor $old_version -> $new_version"
echo "enablement and active state were not changed"
