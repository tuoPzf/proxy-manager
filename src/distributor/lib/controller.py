#!/usr/bin/env python3
"""Controller pipeline: gates, fetch, snapshot, distribute, journal.

One process per round. The journal is created before any gate runs and is
replaced atomically at every stage boundary, so a stop request or a stage
failure is always recorded with the stage that was actually running. Exit
codes come from ``contract.py``.
"""
import argparse
import datetime
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import contract  # noqa: E402
import config as config_module  # noqa: E402
import gates  # noqa: E402
import journal  # noqa: E402
import receipt as receipt_module  # noqa: E402
import state as state_module  # noqa: E402

SIGNAL = {'received': None}
CTX = {'run_id': None, 'mode': 'fetch', 'journal': None, 'stage': 'gates',
       'sid': None, 'manifest': None, 'final': False, 'temp_source': None,
       'source_failed': False, 'source_errors': []}


class StageFail(Exception):
    """A stage child could not be spawned, so the stage has no outcome."""


def _on_signal(signum, _frame):
    if SIGNAL['received'] is None:
        SIGNAL['received'] = signum


def _install_signals():
    for name in ('SIGTERM', 'SIGINT'):
        sig = getattr(signal, name, None)
        if sig is not None:
            signal.signal(sig, _on_signal)


def run_stage(cmd, capture, grace=contract.STOP_GRACE_S):
    """Run one long child, polling so a stop request is honoured promptly.

    Returns (rc, text); rc is None when a termination stopped the child, so the
    caller records an unknown outcome instead of a verdict it cannot support.
    """
    kwargs = {'stdin': subprocess.DEVNULL, 'start_new_session': True}
    if capture:
        kwargs.update(stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    else:
        kwargs.update(stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        proc = subprocess.Popen(cmd, **kwargs)
    except OSError:
        raise StageFail()
    while True:
        try:
            out, _ = proc.communicate(timeout=contract.POLL_INTERVAL_S)
        except subprocess.TimeoutExpired:
            if SIGNAL['received'] is None:
                continue
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass
            try:
                proc.communicate(timeout=grace)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except OSError:
                    pass
                proc.communicate()
            return None, ''
        return proc.returncode, ((out or b'').decode('utf-8', 'replace') if capture else '')


SNAPSHOT_CODE = re.compile(r'^distributor: ([a-z][a-z0-9-]{0,63})$')


def snapshot_code(text, default='internal-error'):
    """Last stable ``distributor: <code>`` marker inside the fixed set."""
    for line in reversed(text.splitlines()):
        line = line.strip()
        if not line:
            continue
        match = SNAPSHOT_CODE.match(line)
        if match and match.group(1) in contract.SNAPSHOT_ERRORS:
            return match.group(1)
        break
    return default


def source_id_whitelist(source_run, manifest_name):
    """Usable source ids from the manifest, or None when it is untrusted."""
    try:
        data = json.loads((source_run / manifest_name).read_text(encoding='utf-8'))
    except (OSError, ValueError, TypeError, RecursionError, MemoryError):
        return None
    if not isinstance(data, dict):
        return None
    schema = data.get('schema')
    if type(schema) is not int or schema != contract.SCHEMA_VERSION:
        return None
    ids = data.get('ids')
    if not isinstance(ids, list):
        return set()
    allowed = set()
    for ident in ids:
        if isinstance(ident, str) and re.fullmatch(r'[a-z][a-z0-9_-]{0,63}', ident):
            allowed.add(ident)
    return allowed


def collect_source_errors(source_run, allowed):
    errors = []
    for path in sorted((source_run / 'sources').glob('*.error.json')):
        ident = path.name[:-len('.error.json')]
        if allowed is None or ident not in allowed:
            ident = 'unknown'
        try:
            obj = json.loads(path.read_text(encoding='utf-8'))
        except (OSError, ValueError, TypeError, RecursionError, MemoryError):
            obj = None
        reason = obj.get('reason') if isinstance(obj, dict) else None
        if not isinstance(reason, str) or reason not in contract.SOURCE_REASONS:
            reason = 'unknown'
        errors.append({'id': ident, 'reason': reason})
    return errors


def new_run_id():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%SZ-') + uuid.uuid4().hex


def journal_device(data, snapshot_id, device_id):
    """Return (valid, row) for one device in the journal.

    The row carries only fixed fields and, when the receipt's comparison passes
    the bounded three-key check, the scores/decision. A keep receipt is a
    settled ``skipped`` outcome whose candidate was never applied; it never
    appears as an applied snapshot.
    """
    valid = receipt_module.is_valid(data, snapshot_id, device_id)
    row = {'device_id': device_id,
           'publish_status': data.get('publish_status', 'unknown'),
           'apply_status': data.get('apply_status', 'unknown'),
           'attempt_snapshot_id': data.get('attempt_snapshot_id'),
           'cleanup': 'unconfirmed' if data.get('cleanup') == 'unconfirmed' else None}
    comparison = receipt_module.trusted_comparison(data)
    if comparison is not None:
        row['comparison'] = comparison
    return valid, row


class Controller:
    def __init__(self, config, opts):
        self.config = config
        self.opts = opts
        self.mode = 'apply' if opts.apply else 'fetch'
        self.state = config.state_path(opts.state)
        self.lock_fd = None
        self.run_dir = None
        self.journal_path = None
        self.devices_file = config.controller_path('controller.devices_file')
        self.rules_file = config.controller_path('controller.rules_file')
        self.publish_state = None
        self.config_path = str(Path(config.source).resolve()) if config.source else ''

    # -- journal helpers -------------------------------------------------
    def commit(self, data):
        journal.replace(self.journal_path, data)
        CTX['final'] = True
        return data

    def terminate(self):
        stage = CTX['stage']
        devices = []
        if stage == 'distribution':
            for device in (CTX['manifest'] or {}).get('devices', []):
                if device.get('enabled', True):
                    devices.append({'device_id': device['id'], 'publish_status': 'unknown',
                                    'apply_status': 'unknown',
                                    'attempt_snapshot_id': CTX['sid'], 'cleanup': None})
        self.commit({'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': CTX['sid'],
                     'status': 'terminated', 'devices': devices, 'stage': stage,
                     'error': 'terminated'})
        if CTX['temp_source']:
            shutil.rmtree(CTX['temp_source'], ignore_errors=True)
        print('distributor: terminated by signal %d during %s' % (SIGNAL['received'], stage),
              file=sys.stderr)
        return contract.EXIT_TERMINATED

    def gate(self, error, code, status='failed', extra=None):
        data = {'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                'status': status, 'devices': [], 'stage': 'gates', 'error': error}
        if extra:
            data.update(extra)
        self.commit(data)
        for sub in ('work', 'bundles'):
            shutil.rmtree(self.run_dir / sub, ignore_errors=True)
        print('distributor: gate blocked (%s)' % error, file=sys.stderr)
        return code

    def stage_fail(self, stage):
        devices = []
        if stage == 'distribution':
            for device in (CTX['manifest'] or {}).get('devices', []):
                if device.get('enabled', True):
                    devices.append({'device_id': device['id'], 'publish_status': 'unknown',
                                    'apply_status': 'unknown',
                                    'attempt_snapshot_id': CTX['sid'], 'cleanup': None})
        data = {'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': CTX['sid'],
                'status': 'failed', 'devices': devices, 'stage': stage,
                'error': 'stage-failed', 'source_failures': CTX['source_failed'],
                'source_errors': list(CTX['source_errors'])}
        try:
            self.commit(data)
        except OSError:
            pass
        print('distributor: %s stage could not start' % stage, file=sys.stderr)
        return contract.EXIT_CONFIG

    # -- stages ----------------------------------------------------------
    def start(self):
        try:
            state_module.private_dir(self.state)
            state_module.private_dir(self.state / 'runs')
            CTX['run_id'] = new_run_id()
            self.run_dir = state_module.run_dir(self.state, CTX['run_id'])
            self.run_dir.mkdir(mode=0o700)
        except (OSError, ValueError):
            print('distributor: cannot create run directory; journal cannot be persisted',
                  file=sys.stderr)
            return None
        self.journal_path = self.run_dir / 'journal.json'
        CTX.update(mode=self.mode, journal=self.journal_path)
        journal.create(self.journal_path, {'run_id': CTX['run_id'], 'mode': self.mode,
                                           'snapshot_id': None, 'status': 'in_progress',
                                           'devices': [], 'stage': 'gates'})
        CTX['final'] = False
        return True

    def acquire(self):
        try:
            self.lock_fd = gates.controller_lock(self.state,
                                                 self.config.must('controller.lock_name'))
        except BlockingIOError:
            return self.gate('lock-busy', contract.EXIT_BUSY, 'busy')
        except (OSError, ValueError, gates.GateError):
            return self.gate('internal-error', contract.EXIT_CONFIG)
        try:
            valid = (gates.validate_document(self.config, 'devices', self.devices_file) and
                     gates.validate_document(self.config, 'rules', self.rules_file))
        except OSError:
            valid = False
        if not valid:
            return self.gate('invalid-configuration', contract.EXIT_CONFIG)
        return None

    def fetch(self):
        try:
            source_parent = state_module.private_dir(self.opts.sources_dir or self.state / 'sources-run')
            source_run = Path(tempfile.mkdtemp(prefix=str(self.config.get('sources.run_prefix')),
                                               dir=str(source_parent)))
            CTX['temp_source'] = str(source_run)
        except (OSError, ValueError):
            return self.gate('source-dir-failed', contract.EXIT_CONFIG)
        if SIGNAL['received'] is not None:
            return self.terminate()
        CTX['stage'] = 'sources'
        rc, _ = run_stage([sys.executable, '-B', str(HERE / 'sources.py'),
                           '--config', self.config_path,
                           '--output-dir', str(source_run)], False)
        if SIGNAL['received'] is not None:
            return self.terminate()
        manifest_name = str(self.config.get('sources.manifest'))
        source_errors = collect_source_errors(source_run, source_id_whitelist(source_run, manifest_name))
        source_failed = rc == 1 or bool(source_errors)
        CTX['source_failed'] = source_failed
        CTX['source_errors'] = source_errors
        if rc == 3:
            self.commit({'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                         'status': 'failed', 'devices': [], 'stage': 'sources',
                         'error': 'all-sources-failed', 'source_failures': True,
                         'source_errors': source_errors})
            return contract.EXIT_FAILED
        if rc not in (0, 1):
            self.commit({'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                         'status': 'failed', 'devices': [], 'stage': 'sources',
                         'error': 'source-stage-failed', 'source_failures': False,
                         'source_errors': []})
            return contract.EXIT_CONFIG
        if not self.opts.apply:
            self.commit({'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                         'status': 'degraded' if source_failed else 'success',
                         'devices': [], 'stage': 'complete', 'source_failures': source_failed,
                         'source_errors': source_errors})
            return contract.EXIT_FAILED if source_failed else contract.EXIT_OK
        return self.prepare(source_run, source_failed, source_errors)

    def prepare(self, source_run, source_failed, source_errors):
        CTX['stage'] = 'prepare'
        try:
            receipts = state_module.private_dir(self.state / 'receipts')
            receipt_dir = receipts / CTX['run_id']
            receipt_dir.mkdir(mode=0o700)
            # Durable v1.1 publish state (inflight barriers + delivery records).
            # It lives beside the runs, not inside one, so an unresolved
            # delivery keeps blocking a re-delivery across controller restarts.
            # private_dir returns the absolute path the publisher requires.
            self.publish_state = state_module.private_dir(self.state / 'publish')
            work = state_module.private_dir(self.run_dir / 'work')
            bundles = state_module.private_dir(self.run_dir / 'bundles')
            version = self.state / 'version'
            state_module.ensure_version_file(version)
            state_module.private_dir(version.parent)
        except (OSError, ValueError, TypeError):
            self.commit({'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                         'status': 'failed', 'devices': [], 'stage': 'prepare',
                         'error': 'internal-error', 'source_failures': source_failed,
                         'source_errors': source_errors})
            return contract.EXIT_CONFIG
        result = {'run_id': CTX['run_id'], 'mode': self.mode, 'snapshot_id': None,
                  'status': 'failed', 'devices': [], 'stage': 'snapshot',
                  'source_failures': source_failed, 'source_errors': source_errors}
        try:
            CTX['stage'] = 'snapshot'
            rc, snap_out = run_stage([sys.executable, '-B', str(HERE / 'snapshot.py'),
                                      '--config', self.config_path,
                                      '--devices', str(self.devices_file),
                                      '--rules', str(self.rules_file),
                                      '--sources', str(source_run / 'sources'),
                                      '--work', str(work), '--out', str(bundles),
                                      '--version-file', str(version)], True)
            if SIGNAL['received'] is not None:
                return self.terminate()
            if rc:
                result['error'] = snapshot_code(snap_out)
                return contract.EXIT_FAILED
            try:
                children = list(bundles.iterdir())
                if len(children) != 1 or not children[0].is_dir() or children[0].is_symlink():
                    raise ValueError('invalid-bundle')
                bundle = children[0]
                for kind in ('snapshot', 'devices', 'rules'):
                    path = bundle / (kind + '.json')
                    if path.is_symlink() or not path.is_file() or not gates.validate_document(
                            self.config, kind, path):
                        raise ValueError('invalid-bundle')
                snapshot = json.loads((bundle / 'snapshot.json').read_text(encoding='utf-8'))
                sid = snapshot.get('snapshot_id', '')
                if (not isinstance(sid, str) or not re.fullmatch(contract.SNAPSHOT_ID_RE, sid) or
                        bundle.name != 'v' + str(snapshot.get('version'))):
                    raise ValueError('invalid-snapshot-id')
                devices = json.loads(self.devices_file.read_text(encoding='utf-8'))
                if devices != json.loads((bundle / 'devices.json').read_text(encoding='utf-8')):
                    raise ValueError('device-manifest-changed')
            except (ValueError, OSError, TypeError, KeyError):
                result['error'] = 'internal-error'
                return contract.EXIT_CONFIG
            result.update(snapshot_id=sid, stage='distribution')
            CTX.update(stage='distribution', sid=sid, manifest=devices)
            if SIGNAL['received'] is not None:
                return self.terminate()
            rc = run_stage([sys.executable, '-B', str(HERE / 'v11' / 'distribute.py'),
                            '--config', self.config_path,
                            '--bundle', str(bundle), '--devices', str(self.devices_file),
                            '--out', str(receipt_dir),
                            '--publish-state', str(self.publish_state),
                            '--parallel', str(self.opts.parallel),
                            '--wait-apply', str(self.opts.wait_apply)], False, contract.DISTRIBUTION_GRACE_S)[0]
            if SIGNAL['received'] is not None:
                return self.terminate()
            ok = rc == 0
            cleanup_open = False
            for device in devices['devices']:
                if not device.get('enabled', True):
                    continue
                ident = device['id']
                try:
                    data = receipt_module.load(receipt_dir / (ident + '.json'))
                    valid, row = journal_device(data, sid, ident)
                    if row['cleanup']:
                        cleanup_open = True
                    if not valid:
                        ok = False
                    result['devices'].append(row)
                except (OSError, ValueError, TypeError):
                    ok = False
                    result['devices'].append({'device_id': ident, 'publish_status': 'unknown',
                                              'apply_status': 'unknown',
                                              'attempt_snapshot_id': sid, 'cleanup': None})
            if ok:
                result['status'] = 'degraded' if (source_failed or cleanup_open) else 'success'
            else:
                result['status'] = 'failed'
            result['stage'] = 'complete'
            return contract.EXIT_OK if ok else (contract.EXIT_CONFIG if rc == contract.EXIT_CONFIG
                                                else contract.EXIT_FAILED)
        finally:
            if not CTX['final'] and sys.exc_info()[0] is not StageFail:
                self.commit(result)

    def run(self):
        started = self.start()
        if started is None:
            return contract.EXIT_CONFIG
        try:
            if SIGNAL['received'] is not None:
                return self.terminate()
            blocked = self.acquire()
            if blocked is not None:
                return blocked
            if SIGNAL['received'] is not None:
                return self.terminate()
            code = self.fetch()
            return code
        finally:
            gates.release_lock(self.lock_fd)
            self.lock_fd = None
            if CTX['temp_source']:
                shutil.rmtree(CTX['temp_source'], ignore_errors=True)
                CTX['temp_source'] = None


def run(config, opts):
    controller = Controller(config, opts)
    try:
        return controller.run()
    except StageFail:
        return controller.stage_fail(CTX['stage']) if controller.journal_path else contract.EXIT_CONFIG
    except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError):
        print('distributor: configuration or gate error', file=sys.stderr)
        if controller.journal_path and not CTX['final']:
            try:
                journal.replace(controller.journal_path, {
                    'run_id': CTX['run_id'], 'mode': controller.mode,
                    'snapshot_id': CTX['sid'], 'status': 'failed', 'devices': [],
                    'stage': CTX['stage'], 'error': 'internal-error'})
            except (OSError, journal.JournalError):
                pass
        return contract.EXIT_CONFIG


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description='Fetch and validate by default; --apply builds and distributes a snapshot.')
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--dry-run', action='store_true',
                        help='explicitly select the default fetch-and-validate mode')
    parser.add_argument('--parallel', type=int)
    parser.add_argument('--wait-apply', type=int)
    parser.add_argument('--sources-dir', help='private parent for the fresh sources-run directory')
    parser.add_argument('--state', help='state root; also the lock root')
    parser.add_argument('--config', help='configuration file')
    args = parser.parse_args(argv)
    if args.apply and args.dry_run:
        parser.error('--apply and --dry-run are mutually exclusive')
    return args


def main(argv=None):
    opts = parse_args(argv)
    try:
        config = config_module.load(opts.config)
    except config_module.ConfigError as exc:
        print('distributor: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    if opts.parallel is None:
        opts.parallel = int(config.get('controller.parallel'))
    if opts.wait_apply is None:
        opts.wait_apply = int(config.get('controller.wait_apply'))
    if not 1 <= opts.parallel <= contract.CONTROLLER_PARALLEL_MAX:
        print('distributor: --parallel must be 1..3', file=sys.stderr)
        return contract.EXIT_CONFIG
    if opts.wait_apply < 0:
        print('distributor: --wait-apply must be non-negative', file=sys.stderr)
        return contract.EXIT_CONFIG
    os.umask(0o077)
    _install_signals()
    return run(config, opts)


if __name__ == '__main__':
    sys.exit(main())
