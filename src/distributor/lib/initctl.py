#!/usr/bin/env python3
"""Install-time initialization and the maintenance commands.

This module is the single implementation behind ``install.sh`` stage C,
``bin/add-device`` and ``bin/set-subscription``. It owns the four operator
inputs that make an installation usable without hand-written JSON:

  * one subscription URL (a file or stdin, never a bare argument);
  * zero or more ``--device`` specs;
  * an optional rules document (the packaged default otherwise);
  * the host layout (install root, state, config, units, interpreter).

Everything it writes is created atomically, owner-only (0600 files, 0700
directories) and validated with the same ``core/validate.sh`` the controller
uses, so a document that would fail at run time fails here first.
"""
import sys as _sys
_sys.dont_write_bytecode = True

import argparse
import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import config as config_module  # noqa: E402

DEVICE_ID_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')
HOST_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\Z')
USER_RE = re.compile(r'[A-Za-z_][A-Za-z0-9_.@-]{0,63}\Z')
PLATFORMS = ('linux', 'android', 'windows')
PRIVILEGES = ('sudo', 'su', 'admin')
HEALTH_PORTS = {'linux': 10810, 'android': 49082, 'windows': 10810}

#: A package root is validated by its own shape alone, never by a directory
#: name: POSIX roots start at ``/``, Windows roots are a drive or UNC path; the
#: value is bounded, free of control bytes and free of ``..`` traversal. Whether
#: a directory already exists at that path is not decided here - the device-side
#: install record (``state/installed.manifest``) proves ownership at run time, so
#: any pre-existing tree, including one left by an unrelated installation, is
#: ignored unless the path itself is malformed.
WINDOWS_ROOT_RE = re.compile(
    r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/\x00-\x1f]+[\\/][^\\/\x00-\x1f]+)')


def package_root_problem(platform, value):
    """Return a stable token when VALUE is not a well-formed absolute root.

    ``None`` means the path is acceptable. This is layout-independent: it does
    not enumerate or reject any historical directory.
    """
    if not isinstance(value, str) or not value:
        return 'empty'
    if len(value) > 4096 or any(ord(char) < 32 or ord(char) == 127 for char in value):
        return 'control'
    if platform == 'windows':
        if not WINDOWS_ROOT_RE.match(value):
            return 'relative'
        if '..' in value.split('\\') + value.split('/'):
            return 'traversal'
        return None
    if not value.startswith('/') or value == '/' or '//' in value[1:]:
        return 'relative'
    if '..' in value.split('/'):
        return 'traversal'
    return None


class InitError(Exception):
    """A user-facing initialization error carrying one stable token."""


# ---------------------------------------------------------------- file helpers
def _fsync_dir(path):
    fd = os.open(str(path), os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write_private(path, data, mode=0o600):
    """Atomically write DATA (bytes or str) to PATH with MODE in its directory."""
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if isinstance(data, str):
        data = data.encode('utf-8')
    fd, tmp = tempfile.mkstemp(prefix='.' + path.name + '.', dir=str(path.parent))
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, path)
        _fsync_dir(path.parent)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def read_private(path, limit=1 << 16):
    path = Path(path)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or path.is_symlink():
        raise InitError('invalid-file')
    with open(path, 'rb') as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise InitError('file-too-large')
    return data


# ------------------------------------------------------------- subscription
def normalize_subscription(raw):
    """Return one https URL plus newline; reject anything else.

    A URL is accepted only as file content or stdin, never on the command line,
    and it is never echoed back by this function.
    """
    if isinstance(raw, bytes):
        try:
            raw = raw.decode('utf-8')
        except UnicodeDecodeError:
            raise InitError('invalid-subscription')
    text = raw.strip()
    if not text:
        raise InitError('empty-subscription')
    if '\n' in text or '\r' in text or '\t' in text:
        raise InitError('invalid-subscription')
    if any(ord(char) < 33 or ord(char) == 127 for char in text):
        raise InitError('invalid-subscription')
    parsed = urlsplit(text)
    try:
        host = parsed.hostname
        port = parsed.port
    except ValueError:
        raise InitError('invalid-subscription')
    if (parsed.scheme != 'https' or not host or parsed.fragment or
            parsed.username is not None or parsed.password is not None or
            (port is not None and not 1 <= port <= 65535)):
        raise InitError('invalid-subscription')
    host = host.rstrip('.').lower()
    if host == 'localhost' or host.endswith(('.localhost', '.local', '.internal')):
        raise InitError('invalid-subscription')
    return text + '\n'


def read_subscription(path=None, stdin=False):
    if stdin:
        raw = sys.stdin.buffer.read(65537)
        if len(raw) > 65536:
            raise InitError('file-too-large')
    elif path:
        raw = read_private(path)
    else:
        raise InitError('missing-subscription')
    return normalize_subscription(raw)


# ------------------------------------------------------------------ devices
def _split_spec(spec):
    fields = {}
    for item in spec.split(','):
        if not item:
            continue
        if '=' not in item:
            raise InitError('invalid-device-spec')
        key, value = item.split('=', 1)
        key = key.strip()
        if not key or key in fields:
            raise InitError('invalid-device-spec')
        fields[key] = value.strip()
    return fields


def _package_roots(config):
    return {
        'linux': str(config.get('platform.linux.package_root') or ''),
        'android': str(config.get('platform.android.package_root') or ''),
        'windows': str(config.get('platform.windows.package_root') or ''),
    }


def _device_paths(platform, ident, package_root, platform_jq=''):
    if platform == 'linux':
        paths = {'config': '/usr/local/etc/xray/config.json',
                 'state': package_root.rstrip('/') + '/state',
                 'package': package_root}
        apply = '%s/apply.sh --device %s' % (package_root.rstrip('/'), ident)
    elif platform == 'android':
        paths = {'config': package_root.rstrip('/') + '/state/base-config.json',
                 'state': package_root.rstrip('/') + '/state',
                 'package': package_root}
        apply = '%s/apply.sh --device %s' % (package_root.rstrip('/'), ident)
    else:
        sep = '\\'
        base = package_root.rstrip('\\/')
        paths = {'config': base + sep + 'config' + sep + 'config.json',
                 'state': base + sep + 'state',
                 'package': package_root}
        apply = ('powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass '
                 '-File %s%sapply.ps1 -DeviceId %s' % (base, sep, ident))
    # The jq the device-side publish commit runs: the configured absolute path
    # of this platform (`platform.<p>.jq` is the JQ_BIN the platform package was
    # installed with), never a name resolved through the remote PATH and never a
    # guess derived from the package root. The entry always carries it.
    jq = str(platform_jq or '')
    if not jq:
        raise InitError('missing-platform-jq')
    if platform == 'windows':
        if not re.match(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/\x00-\x1f]+[\\/][^\\/\x00-\x1f]+)', jq):
            raise InitError('missing-platform-jq')
    elif not jq.startswith('/'):
        raise InitError('missing-platform-jq')
    paths['jq'] = jq
    return paths, apply


def parse_device(spec, config):
    fields = _split_spec(spec)
    allowed = {'id', 'platform', 'host', 'port', 'user', 'key',
               'sudo', 'su', 'admin', 'enabled', 'health_port', 'proxy_command'}
    unknown = set(fields) - allowed
    if unknown:
        raise InitError('unknown-device-field: %s' % ','.join(sorted(unknown)))
    ident = fields.get('id', '')
    if not DEVICE_ID_RE.fullmatch(ident):
        raise InitError('invalid-device-id')
    platform = fields.get('platform', '')
    if platform not in PLATFORMS:
        raise InitError('invalid-device-platform')
    host = fields.get('host', '')
    if not HOST_RE.fullmatch(host):
        raise InitError('invalid-device-host')
    port_raw = fields.get('port', '22')
    if not re.fullmatch(r'[0-9]{1,5}', port_raw):
        raise InitError('invalid-device-port')
    port = int(port_raw)
    if not 1 <= port <= 65535:
        raise InitError('invalid-device-port')
    user = fields.get('user', '')
    if not USER_RE.fullmatch(user):
        raise InitError('invalid-device-user')
    key = fields.get('key', '')
    if not key:
        raise InitError('invalid-device-key')
    key = os.path.abspath(os.path.expanduser(key))
    if not key.startswith('/') or '/../' in key + '/' or key.endswith('/'):
        raise InitError('invalid-device-key')

    chosen = [name for name in PRIVILEGES
              if fields.get(name, '').lower() in ('yes', 'true', '1')]
    if len(chosen) != 1:
        raise InitError('invalid-device-privilege')
    privilege = chosen[0]

    enabled_raw = fields.get('enabled', 'yes').lower()
    if enabled_raw not in ('yes', 'no', 'true', 'false', '1', '0'):
        raise InitError('invalid-device-enabled')
    enabled = enabled_raw in ('yes', 'true', '1')

    roots = _package_roots(config)
    root = roots[platform]
    if not root:
        raise InitError('missing-package-root')
    if package_root_problem(platform, root):
        raise InitError('invalid-package-root')
    paths, apply = _device_paths(platform, ident, root,
                                 str(config.get('platform.%s.jq' % platform) or ''))

    health_port = HEALTH_PORTS[platform]
    if 'health_port' in fields:
        if not re.fullmatch(r'[0-9]{1,5}', fields['health_port']):
            raise InitError('invalid-device-health-port')
        health_port = int(fields['health_port'])
        if not 1 <= health_port <= 65535:
            raise InitError('invalid-device-health-port')

    transport = {
        'method': 'ssh',
        'host': host,
        'port': port,
        'user': user,
        'key': key,
        'privilege': privilege,
        'sudo': privilege == 'sudo',
    }
    proxy = fields.get('proxy_command', '')
    if proxy:
        if any(ord(char) < 32 or ord(char) == 127 for char in proxy):
            raise InitError('invalid-device-proxy')
        transport['proxy_command'] = proxy
    return {
        'id': ident,
        'platform': platform,
        'enabled': enabled,
        'transport': transport,
        'commands': {'apply': apply},
        'paths': paths,
        'health_port': health_port,
    }


def build_device_document(specs, config):
    devices = []
    seen = set()
    for spec in specs:
        entry = parse_device(spec, config)
        if entry['id'] in seen:
            raise InitError('duplicate-device-id: %s' % entry['id'])
        seen.add(entry['id'])
        devices.append(entry)
    return {'schema_version': 1, 'devices': devices}


# -------------------------------------------------------------- validation
def validate_document(validate_sh, kind, path):
    import subprocess
    env = dict(os.environ)
    env.setdefault('JQ', 'jq')
    try:
        result = subprocess.run(['sh', str(validate_sh), kind, str(path)],
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, env=env)
    except OSError:
        return False
    return result.returncode == 0


def _validate_or_fail(validate_sh, kind, data, label):
    """Write DATA to a temp file next to validate_sh's sibling schema and check."""
    fd, tmp = tempfile.mkstemp(prefix='.init-%s-' % kind)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            if isinstance(data, (dict, list)):
                json.dump(data, stream, indent=2, sort_keys=True)
                stream.write('\n')
            else:
                stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if not validate_document(validate_sh, kind, tmp):
            raise InitError('invalid-%s' % label)
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


# ------------------------------------------------------------- config build
def build_config(example, schema, root, state, config_path, units, python_bin, out):
    document = config_module.read_document(example)
    # Every configured device root must be an absolute path of the expected
    # shape. The check is layout-independent: a directory that happens to exist
    # at that path is not this installer's concern, and nothing is migrated or
    # overwritten on the strength of a name.
    for platform_name in PLATFORMS:
        value = ((document.get('platform') or {}).get(platform_name) or {}).get('package_root')
        if value and package_root_problem(platform_name, value):
            raise InitError('invalid-package-root')
    document['install'].update(root=root, state=state, config=config_path, units=units)
    document['python'] = python_bin
    document['sources']['private_dir'] = state.rstrip('/') + '/sources'
    document['transport']['ssh']['known_hosts'] = state.rstrip('/') + '/known_hosts'
    document['controller']['devices_file'] = state.rstrip('/') + '/devices.json'
    document['controller']['rules_file'] = state.rstrip('/') + '/rules.json'
    try:
        config_module.validate_against(document, config_module.load_schema(schema))
    except config_module.ConfigError as exc:
        raise InitError('invalid-config: %s' % exc)
    write_private(out, json.dumps(document, indent=2) + '\n', 0o600)
    return document


# ---------------------------------------------------------------- init state
def _require_absent(path):
    if os.path.lexists(str(path)):
        raise InitError('state-exists')


def _device_specs(device_args, device_file):
    specs = list(device_args or [])
    if device_file:
        text = read_private(device_file).decode('utf-8')
        for line in text.splitlines():
            line = line.strip()
            if line:
                specs.append(line)
    return specs


def init_state(config_path, subscription, device_args, device_file, rules_file,
               default_rules, validate_sh, dry_run=False):
    cfg = config_module.load(config_path)
    state = Path(cfg.must('install.state'))
    sources_dir = Path(cfg.must('sources.private_dir'))
    devices_file = Path(cfg.must('controller.devices_file'))
    rules_file_path = Path(cfg.must('controller.rules_file'))
    known_hosts = Path(cfg.must('transport.ssh.known_hosts'))

    _require_absent(state)
    # Every output must stay under the state tree this run creates.
    for target in (sources_dir, devices_file, rules_file_path, known_hosts):
        if state not in target.parents and target != state:
            raise InitError('path-outside-state')

    if rules_file:
        rules_text = read_private(rules_file).decode('utf-8')
    else:
        rules_text = read_private(default_rules).decode('utf-8')
    try:
        rules_doc = json.loads(rules_text)
    except ValueError:
        raise InitError('invalid-rules')
    _validate_or_fail(validate_sh, 'rules', rules_doc, 'rules')

    device_doc = build_device_document(_device_specs(device_args, device_file), cfg)
    _validate_or_fail(validate_sh, 'devices', device_doc, 'devices')

    plan = {'state': str(state), 'sources': str(sources_dir),
            'devices': str(devices_file), 'rules': str(rules_file_path),
            'device_count': len(device_doc['devices'])}
    if dry_run:
        return plan

    state.mkdir(mode=0o700, parents=True)
    os.chmod(state, 0o700)
    try:
        sources_dir.mkdir(mode=0o700)
        os.chmod(sources_dir, 0o700)
        write_private(sources_dir / 'default.url', subscription, 0o600)
        sources_doc = {'schema': 1,
                       'sources': {'default': {'url_file': str(sources_dir / 'default.url'),
                                               'enabled': True}}}
        write_private(sources_dir / 'sources.json',
                      json.dumps(sources_doc, indent=2, sort_keys=True) + '\n', 0o600)
        write_private(devices_file, json.dumps(device_doc, indent=2, sort_keys=True) + '\n', 0o600)
        write_private(rules_file_path, json.dumps(rules_doc, indent=2, sort_keys=True) + '\n', 0o600)
        if not os.path.lexists(str(known_hosts)):
            write_private(known_hosts, b'', 0o600)
    except BaseException:
        # The state directory did not exist before this call, so removing the
        # tree we just created leaves the host as it was.
        import shutil
        shutil.rmtree(str(state), ignore_errors=True)
        raise
    return plan


# ---------------------------------------------------------- maintenance ops
def _load_and_validate_devices(cfg, document, validate_sh):
    _validate_or_fail(validate_sh, 'devices', document, 'devices')
    write_private(Path(cfg.must('controller.devices_file')),
                  json.dumps(document, indent=2, sort_keys=True) + '\n', 0o600)


def add_devices(config_path, specs, validate_sh):
    cfg = config_module.load(config_path)
    if not specs:
        raise InitError('missing-device')
    path = Path(cfg.must('controller.devices_file'))
    try:
        document = json.loads(read_private(path).decode('utf-8'))
    except (OSError, ValueError):
        raise InitError('invalid-devices-file')
    if (not isinstance(document, dict) or document.get('schema_version') != 1 or
            not isinstance(document.get('devices'), list)):
        raise InitError('invalid-devices-file')
    existing = {entry.get('id') for entry in document['devices'] if isinstance(entry, dict)}
    added = []
    for spec in specs:
        entry = parse_device(spec, cfg)
        if entry['id'] in existing:
            raise InitError('duplicate-device-id: %s' % entry['id'])
        existing.add(entry['id'])
        document['devices'].append(entry)
        added.append(entry['id'])
    _load_and_validate_devices(cfg, document, validate_sh)
    return added


def set_subscription(config_path, subscription):
    cfg = config_module.load(config_path)
    sources_dir = Path(cfg.must('sources.private_dir'))
    if not sources_dir.is_dir() or sources_dir.is_symlink():
        raise InitError('missing-sources-directory')
    info = sources_dir.lstat()
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise InitError('unsafe-sources-directory')
    write_private(sources_dir / 'default.url', subscription, 0o600)
    sources_json = sources_dir / 'sources.json'
    if not sources_json.is_file():
        sources_doc = {'schema': 1,
                       'sources': {'default': {'url_file': str(sources_dir / 'default.url'),
                                               'enabled': True}}}
        write_private(sources_json,
                      json.dumps(sources_doc, indent=2, sort_keys=True) + '\n', 0o600)
    return str(sources_dir)


# ---------------------------------------------------------------- CLI entry
def _validate_sh_from_config(config_path):
    cfg = config_module.load(config_path)
    return cfg.engine_path('engine.validate')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)

    p = sub.add_parser('build-config')
    p.add_argument('--example', required=True)
    p.add_argument('--schema', required=True)
    p.add_argument('--root', required=True)
    p.add_argument('--state', required=True)
    p.add_argument('--config', required=True)
    p.add_argument('--units', required=True)
    p.add_argument('--python', required=True)
    p.add_argument('--out', required=True)

    p = sub.add_parser('read-subscription')
    p.add_argument('--file')
    p.add_argument('--stdin', action='store_true')
    p.add_argument('--out', required=True)

    p = sub.add_parser('init-state')
    p.add_argument('--config', required=True)
    p.add_argument('--subscription-file', required=True)
    p.add_argument('--device', action='append', default=[])
    p.add_argument('--device-file')
    p.add_argument('--rules-file')
    p.add_argument('--default-rules', required=True)
    p.add_argument('--validate-sh', required=True)
    p.add_argument('--dry-run', action='store_true')

    p = sub.add_parser('add-device')
    p.add_argument('--config', required=True)
    p.add_argument('--device', action='append', default=[])
    p.add_argument('--device-file')
    p.add_argument('--validate-sh')

    p = sub.add_parser('set-subscription')
    p.add_argument('--config', required=True)
    p.add_argument('--file')
    p.add_argument('--stdin', action='store_true')

    args = parser.parse_args(argv)
    try:
        if args.command == 'build-config':
            build_config(args.example, args.schema, args.root, args.state,
                         args.config, args.units, args.python, args.out)
            print('config: written %s' % args.out)
            return 0
        if args.command == 'read-subscription':
            url = read_subscription(args.file, args.stdin)
            write_private(args.out, url, 0o600)
            print('subscription: accepted')
            return 0
        if args.command == 'init-state':
            result = init_state(args.config, read_subscription(args.subscription_file),
                                args.device, args.device_file, args.rules_file,
                                args.default_rules, args.validate_sh, args.dry_run)
            if args.dry_run:
                print('plan: state=%s devices=%d' % (result['state'],
                                                     result['device_count']))
            else:
                print('state: %s' % result['state'])
            return 0
        if args.command == 'add-device':
            validate_sh = args.validate_sh or _validate_sh_from_config(args.config)
            specs = _device_specs(args.device, args.device_file)
            added = add_devices(args.config, specs, validate_sh)
            print('added: %s' % ' '.join(added))
            return 0
        if args.command == 'set-subscription':
            url = read_subscription(args.file, args.stdin)
            set_subscription(args.config, url)
            print('subscription: updated')
            return 0
    except InitError as exc:
        print('init: %s' % exc, file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print('init: internal-error: %s' % exc, file=sys.stderr)
        return 1
    return 2


if __name__ == '__main__':
    sys.exit(main())
