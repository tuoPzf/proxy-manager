"""Runtime and installation state: private directories, run ids, the version
counter, receipts and the installed-file record.

Every path used here is passed in; this module has no default location of its
own. ``status_main`` is the implementation behind ``bin/pd-status``.
"""
import argparse
import datetime
import json
import os
import stat
import sys
import uuid
from pathlib import Path

import contract
import journal

INSTALLED_RELATIVE = Path('state') / 'installed.json'


def private_dir(path):
    """Create (if needed) and verify a 0700, owner-only, non-symlink directory."""
    path = Path(os.path.abspath(str(path)))
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or
            stat.S_IMODE(info.st_mode) != 0o700 or path.resolve() != path):
        raise ValueError('unsafe-private-directory')
    return path


def new_run_id():
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ-')
    return stamp + uuid.uuid4().hex


def run_dir(state, run_id):
    return Path(state) / 'runs' / run_id


def receipts_dir(state, run_id):
    return Path(state) / 'receipts' / run_id


def ensure_run_dirs(state, run_id):
    root = private_dir(state)
    private_dir(root / 'runs')
    target = run_dir(root, run_id)
    target.mkdir(mode=0o700)
    return target


def ensure_version_file(path):
    """Create the version counter at 0 if absent; verify an existing one.

    The file is created with ``O_EXCL`` so a racing writer cannot truncate a
    counter that already advanced.
    """
    path = Path(path)
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    except FileExistsError:
        info = path.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                stat.S_IMODE(info.st_mode) != 0o600):
            raise ValueError('unsafe-version-file')
        return False
    with os.fdopen(fd, 'w', encoding='utf-8') as stream:
        stream.write('0\n')
        stream.flush()
        os.fsync(stream.fileno())
    return True


def read_version(path):
    try:
        raw = Path(path).read_text(encoding='utf-8').strip()
    except OSError:
        return None
    return int(raw) if raw.isdigit() else None


def installed_path(root):
    return Path(root) / INSTALLED_RELATIVE


def write_installed(root, data):
    path = installed_path(root)
    path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    tmp = path.with_name(path.name + '.tmp')
    payload = json.dumps(data, indent=2, sort_keys=True) + '\n'
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
    with os.fdopen(fd, 'w', encoding='utf-8') as stream:
        stream.write(payload)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(tmp, path)
    return path


def read_installed(root):
    try:
        return json.loads(installed_path(root).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return None


def hash_file(path):
    import hashlib
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


class InstallRecordError(ValueError):
    """The explicit list of committed files cannot be recorded."""


def _recorded_relpath(rel):
    """Normalise one committed file path and reject anything outside the root."""
    if not isinstance(rel, str) or not rel.strip():
        raise InstallRecordError('empty-install-path')
    if os.path.isabs(rel):
        raise InstallRecordError('absolute-install-path: %s' % rel)
    parts = Path(rel).parts
    if '..' in parts:
        raise InstallRecordError('install-path-escapes-root: %s' % rel)
    return str(Path(rel))


def build_install_record(root, meta, files, unit_paths):
    """Describe an installation from the explicit list of files it committed.

    ``files`` holds the paths, relative to ``root``, that this installation
    wrote itself: the package files plus the generated ones. ``unit_paths``
    holds the rendered unit files.

    The installation root is never scanned. The root may legitimately contain
    files that belong to the operator, and a scan would record them as managed
    and let ``uninstall.sh`` delete them.
    """
    root = Path(root)
    record = dict(meta)
    record['files'] = {}
    record['units'] = {}
    for item in files:
        rel = _recorded_relpath(item)
        if rel in record['files']:
            raise InstallRecordError('duplicate-install-path: %s' % rel)
        path = root / rel
        if path.is_symlink() or not path.is_file():
            raise InstallRecordError('missing-install-file: %s' % rel)
        record['files'][rel] = hash_file(path)
    for path in unit_paths:
        path = str(Path(path))
        if not os.path.isabs(path):
            raise InstallRecordError('relative-unit-path: %s' % path)
        if path in record['units']:
            raise InstallRecordError('duplicate-unit-path: %s' % path)
        if not os.path.isfile(path) or os.path.islink(path):
            raise InstallRecordError('missing-unit-file: %s' % path)
        record['units'][path] = hash_file(path)
    if not record['files']:
        raise InstallRecordError('no-install-files')
    return record


def _read_receipts(state, run_id):
    directory = receipts_dir(state, run_id)
    rows = []
    try:
        entries = sorted(directory.iterdir())
    except OSError:
        return rows
    for entry in entries:
        if entry.suffix != '.json' or entry.is_symlink():
            continue
        try:
            rows.append(json.loads(entry.read_text(encoding='utf-8')))
        except (OSError, ValueError):
            rows.append({'device_id': entry.stem, 'error': 'unreadable-receipt'})
    return rows


def status(config, state, limit=5, as_json=False):
    state = Path(state)
    runs_root = state / 'runs'
    run_ids = []
    try:
        run_ids = sorted((p.name for p in runs_root.iterdir() if p.is_dir()), reverse=True)
    except OSError:
        pass
    selected = run_ids[:limit]
    report = {
        'install_root': str(config.get('install.root')),
        'state': str(state),
        'version': read_version(state / 'version'),
        'installed': read_installed(config.get('install.root')) is not None,
        'runs': [],
    }
    for run_id in selected:
        entry = {'run_id': run_id}
        try:
            entry['journal'] = journal.read(run_dir(state, run_id) / 'journal.json')
        except journal.JournalError:
            entry['journal'] = None
        entry['receipts'] = _read_receipts(state, run_id)
        report['runs'].append(entry)
    if as_json:
        print(json.dumps(report, indent=2, sort_keys=True))
        return 0
    print('install root : %s' % report['install_root'])
    print('state        : %s' % report['state'])
    print('version      : %s' % ('-' if report['version'] is None else report['version']))
    print('runs kept    : %d (showing %d)' % (len(run_ids), len(selected)))
    for entry in report['runs']:
        doc = entry['journal'] or {}
        print('')
        print('run %s' % entry['run_id'])
        print('  status   : %s' % doc.get('status', 'unknown'))
        print('  stage    : %s' % doc.get('stage', '-'))
        print('  snapshot : %s' % (doc.get('snapshot_id') or '-'))
        if doc.get('error'):
            print('  error    : %s' % doc['error'])
        for receipt in entry['receipts']:
            print('  device %-16s publish=%s apply=%s%s' % (
                receipt.get('device_id', '?'),
                receipt.get('publish_status', '?'),
                receipt.get('apply_status', '?'),
                '' if not receipt.get('error') else ' error=%s' % receipt['error']))
    return 0


def status_main(argv=None):
    parser = argparse.ArgumentParser(description='Report distributor state and recent runs.')
    parser.add_argument('--config', required=True)
    parser.add_argument('--state', help='override the configured state directory')
    parser.add_argument('--limit', type=int, default=5)
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args(argv)
    import config as config_module  # local import keeps module import order explicit
    try:
        cfg = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('pd-status: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    return status(cfg, cfg.state_path(args.state), args.limit, args.json)


if __name__ == '__main__':
    sys.exit(status_main())
