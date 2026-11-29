#!/bin/sh
# Remove a managed installation.
#
# The record is authoritative and is the only source of paths: only files
# listed in <root>/state/installed.json whose current hash still matches the
# recorded hash are deleted. A file that is not in the record is never removed,
# whatever it is and wherever it sits under the root. Files modified after the
# installation are kept and reported, and the state tree (backups,
# installed.json) is always kept.
#
# A missing, unreadable or inconsistent record is a refusal: without a record
# there is no way to tell a managed file from operator data.
set -eu
umask 022
export PYTHONDONTWRITEBYTECODE=1

here=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd)
PY=$(command -v python3 || true)
if [ -z "$PY" ]; then
    echo 'python3 is required' >&2
    exit 1
fi

root= dry=0 force=0
while [ "$#" -gt 0 ]; do
    case $1 in
        --root) root=$2; shift 2 ;;
        --dry-run) dry=1; shift ;;
        --force) force=1; shift ;;
        -h|--help) echo "Usage: $0 [--root DIR] [--dry-run] [--force]"; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$root" ]; then
    root=$("$PY" "$here/lib/config.py" --defaults --key install.root)
fi

installed=$root/state/installed.json
if [ ! -f "$installed" ]; then
    echo "refusing to uninstall: no installation record at $installed" >&2
    exit 1
fi

# Validate the record before anything is read from it. A damaged record must
# stop the uninstall instead of silently removing nothing (or, worse, a
# partially parsed file list).
"$PY" - "$installed" "$root" <<'PY'
import json, os, sys
record_path, requested_root = sys.argv[1:3]

def fail(message):
    print('refusing to uninstall: %s' % message, file=sys.stderr)
    print('the installation record %s is missing, unreadable or damaged' % record_path, file=sys.stderr)
    print('inspect it, or remove the installation by hand, before retrying', file=sys.stderr)
    raise SystemExit(1)

try:
    with open(record_path, encoding='utf-8') as stream:
        doc = json.load(stream)
except OSError as exc:
    fail('cannot read the record: %s' % exc)
except ValueError as exc:
    fail('the record is not valid JSON: %s' % exc)

if not isinstance(doc, dict):
    fail('the record is not a JSON object')

record_root = doc.get('install_root')
files = doc.get('files')
units = doc.get('units')
if not isinstance(record_root, str) or not os.path.isabs(record_root):
    fail('install_root is not an absolute path')
if not isinstance(files, dict) or not files:
    fail('the record lists no managed files')
if not isinstance(units, dict):
    fail('units is not a JSON object')
if os.path.normpath(os.path.abspath(record_root)) != os.path.normpath(os.path.abspath(requested_root)):
    fail('the record belongs to %s, not to %s' % (record_root, requested_root))

def digest_ok(value):
    if not isinstance(value, str) or len(value) != 64:
        return False
    return all(char in '0123456789abcdef' for char in value)

for rel, expected in files.items():
    if not isinstance(rel, str) or not rel.strip():
        fail('the record contains an empty file path')
    if os.path.isabs(rel):
        fail('the record contains an absolute file path: %s' % rel)
    parts = rel.split('/')
    if '..' in parts or '\\' in rel:
        fail('the record contains a path outside the installation root: %s' % rel)
    if not digest_ok(expected):
        fail('the record contains an invalid hash for %s' % rel)

for path, expected in units.items():
    if not isinstance(path, str) or not os.path.isabs(path):
        fail('the record contains a non-absolute unit path: %s' % path)
    if not digest_ok(expected):
        fail('the record contains an invalid hash for %s' % path)
PY

timer_active=$("$PY" - "$installed" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
print('\n'.join(doc.get('units', {})))
PY
)

default_units=$("$PY" "$here/lib/config.py" --defaults --key install.units)

if [ "$force" -eq 0 ] && command -v systemctl >/dev/null 2>&1; then
    for unit in $timer_active; do
        # Only units in the system unit directory are visible to systemd; a
        # staging or test directory cannot be active there.
        [ "$(dirname "$unit")" = "$default_units" ] || continue
        if systemctl is-active --quiet "$(basename "$unit")" 2>/dev/null; then
            echo "unit is active: $(basename "$unit") (stop it first, or pass --force)" >&2
            exit 1
        fi
    done
fi

if [ "$dry" -eq 1 ]; then
    "$PY" - "$installed" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
for rel in sorted(doc.get('files', {})):
    print('would remove %s' % rel)
for path in sorted(doc.get('units', {})):
    print('would remove %s' % path)
PY
    echo "dry run: installation root $root"
    exit 0
fi

status=0
"$PY" - "$installed" <<'PY' || status=$?
import hashlib, json, os, sys
record_path = sys.argv[1]
doc = json.load(open(record_path))
root = os.path.normpath(os.path.abspath(doc['install_root']))
root_real = os.path.realpath(root)

def hash_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()

def inside_root(path):
    real = os.path.realpath(path)
    return real == root_real or real.startswith(root_real + os.sep)

removed = skipped = 0
deleted = []
for rel, expected in sorted(doc.get('files', {}).items()):
    path = os.path.join(root, rel)
    # Defence in depth: the record was validated by the shell, and every path
    # is checked again here before it is touched.
    if not inside_root(os.path.dirname(path)):
        print('kept file outside the installation root: %s' % rel, file=sys.stderr)
        skipped += 1
        continue
    if not os.path.lexists(path):
        continue
    if os.path.islink(path) or not os.path.isfile(path):
        skipped += 1
        continue
    try:
        actual = hash_file(path)
    except OSError:
        skipped += 1
        continue
    if actual != expected:
        print('kept modified file: %s' % rel, file=sys.stderr)
        skipped += 1
        continue
    os.unlink(path)
    removed += 1
    deleted.append(path)

for path, expected in sorted(doc.get('units', {}).items()):
    if not os.path.lexists(path):
        continue
    if os.path.islink(path) or not os.path.isfile(path):
        skipped += 1
        continue
    try:
        actual = hash_file(path)
    except OSError:
        skipped += 1
        continue
    if actual != expected:
        print('kept modified unit: %s' % path, file=sys.stderr)
        skipped += 1
        continue
    os.unlink(path)
    removed += 1
    deleted.append(path)

# Only directories that became empty because of these deletions are removed,
# and the state tree (backups, installed.json) stays. Nothing else in the root
# is touched: files that are not in the record are never deleted.
state_dir = os.path.join(root, 'state')
for path in deleted:
    parent = os.path.dirname(path)
    while parent and parent != root and inside_root(parent) and parent != state_dir:
        if parent.startswith(state_dir + os.sep):
            break
        try:
            os.rmdir(parent)
        except OSError:
            break
        parent = os.path.dirname(parent)
print('removed %d files, skipped %d' % (removed, skipped), file=sys.stderr)
if skipped:
    raise SystemExit(2)
PY

if command -v systemctl >/dev/null 2>&1; then
    for unit in $timer_active; do
        [ "$(dirname "$unit")" = "$default_units" ] || continue
        systemctl daemon-reload || true
        break
    done
fi

echo "installation removed from $root"
echo "kept: $root/state (installed.json and backups)"
[ "$status" -eq 0 ] || echo 'warning: some files were kept because they changed after installation' >&2
exit "$status"
