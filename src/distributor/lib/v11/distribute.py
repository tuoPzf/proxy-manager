#!/usr/bin/env python3
"""Formal distribution entry: publish one bundle to devices over v1.1.

This is the only publish path the controller and ``bin/pd-distribute`` use.
It wraps :mod:`lib.v11.publish` (stage -> upload -> commit -> receipt) and
translates the v1.1 outcome vocabulary onto the per-device receipt the
controller journals:

  * ``published``         - the device printed PUBLISH-OK and the marker is in
                            place; a later device receipt settles the attempt;
  * ``committed-unknown`` - the marker may be in place but the flush was not
                            proven. The delivery record is ``unknown`` with
                            error ``committed-unknown`` and the inflight
                            barrier keeps the device blocked until the attempt
                            is settled by a terminal receipt;
  * ``redelivery-blocked`` - an earlier attempt for this device is still
                            unresolved; nothing was sent;
  * ``device-busy``        - another process holds this device's publish lock;
  * any bounded ``PUBLISH-ERROR`` token - the commit provably did not begin.

The inflight barrier and the delivery records live under ``--publish-state``
(``<state>/publish``), not under the per-run receipt directory, so a barrier
survives a controller restart and blocks a re-delivery exactly as the stage-A
protocol requires. Receipts are written next to the run, one file per device.

Exit codes: 0 every enabled device was published, 1 at least one was not,
2 invalid inputs (nothing was sent).
"""
import sys as _sys
_sys.dont_write_bytecode = True

import argparse
import concurrent.futures
import json
import os
import re
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
LIB = HERE.parent
for _path in (str(LIB), str(HERE)):
    if _path not in sys.path:
        sys.path.insert(0, _path)
import config as config_module  # noqa: E402
import contract  # noqa: E402
import initctl  # noqa: E402
import receipt as receipt_module  # noqa: E402
import publish as v11publish  # noqa: E402  (lib/v11/publish.py)

USER_RE = re.compile(r'[A-Za-z0-9_][A-Za-z0-9._-]{0,63}\Z')
HOST_RE = re.compile(contract.HOST_RE + r'\Z')
ENGINE_RE = re.compile(r'[A-Za-z0-9._+-]{1,64}\Z')
PORT_RE = re.compile(r'[0-9]{1,5}\Z')
MAX_PROXY_LEN = 1024


class InputError(Exception):
    """Invalid operator input; the message is a bounded token."""


def _now():
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())


# --------------------------------------------------------------- validation
def _device_port(transport):
    value = transport.get('port', 22)
    if isinstance(value, bool) or not isinstance(value, (int, str)):
        raise InputError('invalid-transport')
    if isinstance(value, str) and not PORT_RE.fullmatch(value):
        raise InputError('invalid-transport')
    port = int(value)
    if not 1 <= port <= 65535:
        raise InputError('invalid-transport')
    return str(port)


def validate_device(device, methods):
    """Every value that reaches argv or a remote path is checked first."""
    if not isinstance(device, dict):
        raise InputError('invalid-device')
    ident = device.get('id')
    if not isinstance(ident, str):
        raise InputError('invalid-device')
    if not re.fullmatch(contract.DEVICE_ID_RE, ident):
        raise InputError('invalid-device')
    if device.get('platform') not in contract.PLATFORMS:
        raise InputError('invalid-device')
    paths = device.get('paths')
    if not isinstance(paths, dict):
        raise InputError('invalid-device')
    for name in ('config', 'state', 'package'):
        value = paths.get(name)
        if not isinstance(value, str) or not value:
            raise InputError('invalid-device')
    # The jq path that the remote commit will use: an absolute path the entry
    # must carry (no derivation from the package root). Checked here so a bad
    # entry stops before any device is contacted.
    device_jq(device)
    # Every path the entry hands to a remote command must be absolute and free
    # of traversal. This is a shape check only: a directory left behind by an
    # unrelated installation is not rejected by name, and the device-side
    # install record decides ownership when the commit runs.
    for name in ('config', 'state', 'package'):
        if initctl.package_root_problem(device['platform'], paths[name]):
            raise InputError('invalid-device')
    transport = device.get('transport')
    if not isinstance(transport, dict):
        raise InputError('invalid-transport')
    if transport.get('method') != 'ssh' or 'ssh' not in methods:
        raise InputError('invalid-transport')
    host = transport.get('host')
    if not isinstance(host, str) or not HOST_RE.fullmatch(host):
        raise InputError('invalid-transport')
    user = transport.get('user')
    if not isinstance(user, str) or not USER_RE.fullmatch(user):
        raise InputError('invalid-transport')
    key = transport.get('key')
    if not isinstance(key, str) or not key:
        raise InputError('invalid-transport')
    key = os.path.expanduser(key)
    if (not os.path.isabs(key) or not re.fullmatch(r'/[^\x00-\x1f]*', key) or
            '/../' in key + '/' or key.endswith('/')):
        raise InputError('invalid-transport')
    proxy = transport.get('proxy_command', '') or ''
    if (not isinstance(proxy, str) or len(proxy) > MAX_PROXY_LEN or
            any(ord(char) < 32 or ord(char) == 127 for char in proxy)):
        raise InputError('invalid-transport')
    _device_port(transport)


def device_paths(device):
    """(inbox, state) on the device, derived from its package root."""
    paths = device['paths']
    package = paths['package']
    inbox = paths.get('inbox')
    if not isinstance(inbox, str) or not inbox:
        if device['platform'] == 'windows':
            inbox = str(package).rstrip('\\/') + '\\inbox'
        else:
            inbox = str(package).rstrip('/') + '/inbox'
    return inbox, str(paths['state'])


#: The device entry must carry the jq the package was installed with. There is
#: no derivation from the package root: the installer and the distributor both
#: read the same configured value (`platform.<platform>.jq` when initctl wrote
#: the entry), and a missing `paths.jq` is refused here (fail closed) before any
#: device is contacted.
WINDOWS_ABS_RE = re.compile(r'^(?:[A-Za-z]:[\\/]|\\\\[^\\/\x00-\x1f]+[\\/][^\\/\x00-\x1f]+)')


def device_jq(device):
    """The absolute jq path the device-side commit must use.

    the remote commit never resolves jq through PATH. The path
    comes from the device entry (``paths.jq``, validated as an absolute path for
    the device platform). A missing, relative or malformed value is
    ``invalid-device`` here, and a path that does not exist on the device is
    ``jq-missing`` at publish time - both are explicit failures, never a silent
    fallback to a bare ``jq`` or to a guessed ``<package>/bin/jq``.
    """
    paths = device['paths']
    value = paths.get('jq')
    if not isinstance(value, str) or not value:
        raise InputError('invalid-device')
    if len(value) > 4096 or any(ord(char) < 32 or ord(char) == 127 for char in value):
        raise InputError('invalid-device')
    if device['platform'] == 'windows':
        if not WINDOWS_ABS_RE.match(value) or '..' in value.split('\\') + value.split('/'):
            raise InputError('invalid-device')
        return value
    if (not value.startswith('/') or '..' in value or
            value.endswith('/') or '//' in value[1:]):
        raise InputError('invalid-device')
    if not re.fullmatch(r'/[A-Za-z0-9._/@+,-]+(/[A-Za-z0-9._/@+,-]+)*', value):
        raise InputError('invalid-device')
    return value


def engine_version(config, override=None):
    if override:
        value = override
    else:
        candidate = Path(config.must('install.root')) / 'VERSION'
        try:
            value = candidate.read_text(encoding='utf-8').strip()
        except OSError:
            raise InputError('missing-engine-version')
    if not ENGINE_RE.fullmatch(value):
        raise InputError('invalid-engine-version')
    return value


def device_privilege(device):
    """``sudo``/``su`` when the publishing account needs elevation, else None."""
    transport = device.get('transport') or {}
    value = transport.get('privilege')
    if value in ('sudo', 'su'):
        return value
    if transport.get('sudo') is True:
        return 'sudo'
    return None


def adapter_for(config, device):
    root = config.must('install.root')
    if device['platform'] == 'windows':
        script = Path(root) / 'platform' / 'windows' / 'publish-device-v11.ps1'
        return v11publish.WindowsAdapter(script, device['paths']['package'])
    script = Path(root) / 'platform' / 'posix' / 'publish-device-v11.sh'
    return v11publish.PosixAdapter(
        script, jq_bin=device_jq(device), privilege=device_privilege(device),
        owner=(device.get('transport') or {}).get('user') or '')


def transport_for(config, device, ssh_bin='ssh', scp_bin='scp'):
    transport = device['transport']
    timeout = config.get('transport.ssh.command_timeout')
    if timeout is None:
        timeout = v11publish.SSH_COMMAND_TIMEOUT
    return v11publish.Transport(
        ssh_bin=ssh_bin, scp_bin=scp_bin,
        host=transport['host'], user=transport['user'],
        port=_device_port(transport), key=os.path.expanduser(transport['key']),
        proxy_command=transport.get('proxy_command') or '',
        connect_timeout=int(config.must('transport.ssh.connect_timeout')),
        known_hosts=str(config.must('transport.ssh.known_hosts')),
        strict=str(config.must('transport.ssh.strict_host_key')),
        command_timeout=timeout)


# ---------------------------------------------------------------- receipts
def _write_receipt(out_dir, device_id, snapshot_id, publish_status, apply_status,
                   error=None, comparison=None):
    retained = (comparison is not None and isinstance(comparison, dict)
                and comparison.get('decision') == 'keep')
    accepted = apply_status in contract.ACCEPTED_APPLY and not retained
    receipt = receipt_module.build(
        device_id, snapshot_id, publish_status, apply_status, error=error,
        published_at=_now() if publish_status == 'published' else None,
        applied_snapshot_id=snapshot_id if accepted else None)
    if comparison is not None:
        receipt['comparison'] = comparison
    receipt_module.save(out_dir, device_id, receipt)
    return receipt


def _translate(ctx, device_id, snapshot_id, record):
    """Map one v11 delivery record onto the controller receipt vocabulary.

    An accepted apply status is reported only when the device receipt behind it
    still validates against the deliverable this round published - re-read with
    the same ``receipt_settles`` check the settlement uses (schema, terminal
    result, attempt/device/snapshot/bundle_digest, comparison, keep stage,
    failure reason inside the device enumeration). A record whose digest or
    identity does not agree is reported as ``unknown``, so the controller keeps
    waiting instead of journaling a success it cannot prove.

    A verified keep (``comparison.decision == keep``) maps to
    ``apply_status=skipped`` with ``applied_snapshot_id=None``: the candidate was
    compared and rejected, never applied. Only a legacy dedupe skip without a
    comparison still names the published snapshot as already active.
    """
    status = record.get('publish_status')
    apply_status = record.get('apply_status') or 'unknown'
    comparison = record.get('comparison')
    if comparison is not None:
        if not v11publish.valid_comparison(comparison, apply_status):
            if status == 'published' and apply_status in contract.ACCEPTED_APPLY:
                return _write_receipt(ctx.out_dir, device_id, snapshot_id,
                                      'published', 'unknown',
                                      error='receipt-unverified')
            # Never carry an unverifiable comparison into a controller receipt.
            comparison = None
    if status == 'published':
        error = record.get('error') or None
        if apply_status in contract.ACCEPTED_APPLY:
            if error is not None or not _receipt_confirms(ctx, device_id, snapshot_id, record):
                return _write_receipt(ctx.out_dir, device_id, snapshot_id,
                                      'published', 'unknown',
                                      error='receipt-unverified')
        return _write_receipt(ctx.out_dir, device_id, snapshot_id, 'published',
                              apply_status, error=error, comparison=comparison)
    if status == v11publish.COMMITTED_UNKNOWN_TOKEN:
        return _write_receipt(ctx.out_dir, device_id, snapshot_id, 'unknown', 'unknown',
                              error=v11publish.COMMITTED_UNKNOWN_TOKEN)
    return _write_receipt(ctx.out_dir, device_id, snapshot_id, 'failed', 'unknown',
                          error=record.get('error') or 'publish-failed')


def _receipt_confirms(ctx, device_id, snapshot_id, record):
    """True when the device receipt still proves RECORD's applied outcome."""
    attempt = record.get('attempt')
    if not isinstance(attempt, str) or not v11publish.ATTEMPT_RE.match(attempt):
        return False
    expected = record.get('apply_status')
    comparison = record.get('comparison')
    if comparison is not None and not v11publish.valid_comparison(comparison, expected):
        return False
    pending = {
        'schema': 1,
        'device_id': device_id,
        'attempt': attempt,
        'snapshot_id': snapshot_id,
        'bundle_digest': record.get('bundle_digest'),
    }
    try:
        confirmed = v11publish.probe_receipt(
            ctx.transports[device_id], ctx.device_states[device_id], pending,
            adapter=ctx.adapters[device_id])
        return (confirmed is not None and confirmed.get('result') == expected
                and confirmed.get('comparison') == comparison)
    except Exception:
        return False


def publish_device(ctx, device):
    """Publish to one device; never raises for a device-side outcome."""
    inbox, state_dir = device_paths(device)
    adapter = ctx.adapters[device['id']]
    transport = ctx.transports[device['id']]
    attempt = ctx.attempts.get(device['id'])
    try:
        record = v11publish.publish_one(
            ctx.bundle, ctx.devices_path, device['id'], inbox, state_dir,
            ctx.publish_state, ctx.engine_version, adapter.publisher_script,
            transport, wait=ctx.wait_apply, attempt=attempt,
            settle_wait=ctx.settle_wait, adapter=adapter,
            relay_profiles=ctx.relay_profiles,
            poll_min=ctx.poll_min, poll_max=ctx.poll_max,
            poll_jitter=ctx.poll_jitter)
    except v11publish.PublishInFlight:
        return _write_receipt(ctx.out_dir, device['id'], ctx.snapshot_id, 'failed',
                              'unknown', error=v11publish.REDELIVERY_BLOCKED_TOKEN)
    except v11publish.PublishDeviceBusy:
        return _write_receipt(ctx.out_dir, device['id'], ctx.snapshot_id, 'failed',
                              'unknown', error=v11publish.DEVICE_BUSY_TOKEN)
    except v11publish.PublishCommittedUnknown:
        return _write_receipt(ctx.out_dir, device['id'], ctx.snapshot_id, 'unknown',
                              'unknown', error=v11publish.COMMITTED_UNKNOWN_TOKEN)
    except v11publish.PublishFailure as failure:
        return _write_receipt(ctx.out_dir, device['id'], ctx.snapshot_id, 'failed',
                              'unknown', error=failure.token)
    return _translate(ctx, device['id'], record['snapshot_id'], record)


def _record_terminated(ctx, device):
    return _write_receipt(ctx.out_dir, device['id'], ctx.snapshot_id, 'unknown',
                          'unknown', error=None)


# --------------------------------------------------------------- orchestration
class Context:
    def __init__(self, config, bundle, devices_path, out_dir, publish_state,
                 parallel, wait_apply, settle_wait, engine, only=None, attempt=None,
                 ssh_bin='ssh', scp_bin='scp', poll_min=None, poll_max=None,
                 poll_jitter=None):
        self.bundle = bundle
        self.devices_path = devices_path
        self.out_dir = out_dir
        self.publish_state = publish_state
        self.parallel = parallel
        self.wait_apply = wait_apply
        self.settle_wait = settle_wait
        self.engine_version = engine
        self.only = only
        self.attempt = attempt
        self.poll_min = poll_min
        self.poll_max = poll_max
        self.poll_jitter = poll_jitter
        self.snapshot_id = ''
        self.adapters = {}
        self.transports = {}
        self.device_states = {}
        self.attempts = {}
        self.relay_profiles = {}
        self._config = config
        self._ssh_bin = ssh_bin
        self._scp_bin = scp_bin

    def prepare(self):
        """Validate devices and build one transport/adapter per device."""
        try:
            self.relay_profiles = v11publish.normalize_relay_profiles(
                self._config.get('relay.profiles'))
        except v11publish.PublishFailure as failure:
            # Same bounded token as everything else: nothing has been sent.
            raise InputError(failure.token)
        document = v11publish.load_devices(self.devices_path)
        entries = document['devices']
        snapshot = json.loads((Path(self.bundle) / 'snapshot.json').read_text(
            encoding='utf-8'))
        snapshot_id = snapshot.get('snapshot_id')
        if not isinstance(snapshot_id, str) or not v11publish.SNAPSHOT_ID_RE.match(snapshot_id):
            raise InputError('invalid-snapshot')
        self.snapshot_id = snapshot_id
        methods = set(self._config.get('transport.methods') or [])
        selected = []
        seen = set()
        for device in entries:
            if not isinstance(device, dict):
                raise InputError('invalid-device')
            if device.get('enabled', True) is False:
                continue
            if self.only is not None and device.get('id') != self.only:
                continue
            validate_device(device, methods)
            ident = device['id']
            if ident in seen:
                raise InputError('duplicate-device')
            seen.add(ident)
            selected.append(device)
        if self.only is not None and not selected:
            raise InputError('unknown-device')
        for device in selected:
            ident = device['id']
            self.adapters[ident] = adapter_for(self._config, device)
            self.transports[ident] = transport_for(self._config, device,
                                                   self._ssh_bin, self._scp_bin)
            self.device_states[ident] = device_paths(device)[1]
            if self.attempt is not None:
                if not v11publish.ATTEMPT_RE.match(self.attempt):
                    raise InputError('invalid-attempt')
                self.attempts[ident] = self.attempt
        return selected


def distribute(config, bundle, devices_path, out_dir, publish_state, parallel,
               wait_apply, engine, only=None, attempt=None, settle_wait=0.0,
               ssh_bin='ssh', scp_bin='scp', poll_min=None, poll_max=None,
               poll_jitter=None):
    bundle = Path(bundle).resolve()
    out_dir = Path(out_dir).absolute()
    publish_state = Path(publish_state).absolute()
    if not bundle.is_dir():
        print('distribute: invalid bundle', file=sys.stderr)
        return contract.EXIT_CONFIG
    for name in v11publish.BUNDLE_FILES:
        path = bundle / name
        if path.is_symlink() or not path.is_file():
            print('distribute: invalid bundle', file=sys.stderr)
            return contract.EXIT_CONFIG
    if not out_dir.is_dir():
        print('distribute: missing receipt directory', file=sys.stderr)
        return contract.EXIT_CONFIG
    ctx = Context(config, bundle, devices_path, out_dir, publish_state, parallel,
                  wait_apply, settle_wait, engine, only=only, attempt=attempt,
                  ssh_bin=ssh_bin, scp_bin=scp_bin, poll_min=poll_min,
                  poll_max=poll_max, poll_jitter=poll_jitter)
    try:
        selected = ctx.prepare()
    except InputError as exc:
        print('distribute: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    except (v11publish.PublishFailure, OSError, ValueError):
        print('distribute: invalid-input', file=sys.stderr)
        return contract.EXIT_CONFIG
    if not selected:
        print('distribute: no enabled devices', file=sys.stderr)
        return contract.EXIT_OK
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, parallel)) as pool:
        futures = {pool.submit(publish_device, ctx, device): device
                   for device in selected}
        for future in concurrent.futures.as_completed(futures):
            try:
                results.append(future.result())
            except Exception:  # one device must not hide the others
                device = futures[future]
                try:
                    results.append(_record_terminated(ctx, device))
                except OSError:
                    results.append(None)
    ok = all(receipt is not None and
             isinstance(receipt.get('device_id'), str) and
             receipt_module.is_valid(receipt, ctx.snapshot_id,
                                      receipt['device_id'])
             for receipt in results)
    return contract.EXIT_OK if ok else contract.EXIT_FAILED


def main(argv=None):
    parser = argparse.ArgumentParser(
        description='Publish one built bundle to devices over the v1.1 protocol.')
    parser.add_argument('--config', default=os.environ.get('PD_CONFIG'))
    parser.add_argument('--bundle', required=True)
    parser.add_argument('--devices')
    parser.add_argument('--out', required=True, help='per-run receipt directory')
    parser.add_argument('--publish-state',
                        help='durable publish state (inflight barriers, delivery records); '
                             'defaults to <install.state>/publish')
    parser.add_argument('--device', help='publish only this device id')
    parser.add_argument('--attempt', help='fixed attempt id (single device only)')
    parser.add_argument('--parallel', type=int)
    parser.add_argument('--wait-apply', type=float)
    parser.add_argument('--settle-wait', type=float, default=0.0)
    parser.add_argument('--engine-version')
    parser.add_argument('--ssh', default=os.environ.get('V11_SSH_BIN', 'ssh'))
    parser.add_argument('--scp', default=os.environ.get('V11_SCP_BIN', 'scp'))
    args = parser.parse_args(argv)
    if not args.config:
        print('distribute: missing --config', file=sys.stderr)
        return contract.EXIT_CONFIG
    try:
        config = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('distribute: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    devices_path = args.devices or config.must('controller.devices_file')
    publish_state = args.publish_state or str(
        Path(config.must('install.state')) / 'publish')
    parallel = args.parallel if args.parallel is not None else int(config.get('controller.parallel'))
    wait_apply = (args.wait_apply if args.wait_apply is not None
                  else float(config.get('controller.wait_apply')))
    # Receipt-poll backoff and ssh command timeout are optional configuration:
    # an older document that lacks them keeps the shipped defaults.
    poll_min = config.get('controller.receipt_poll_min')
    poll_max = config.get('controller.receipt_poll_max')
    poll_jitter = config.get('controller.receipt_poll_jitter')
    if parallel < 1 or parallel > contract.CONTROLLER_PARALLEL_MAX or wait_apply < 0:
        print('distribute: arguments', file=sys.stderr)
        return contract.EXIT_CONFIG
    if args.attempt and not args.device:
        print('distribute: --attempt requires --device', file=sys.stderr)
        return contract.EXIT_CONFIG
    try:
        engine = engine_version(config, args.engine_version)
    except InputError as exc:
        print('distribute: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    os.umask(0o077)
    return distribute(config, args.bundle, str(devices_path), args.out,
                      publish_state, parallel, wait_apply, engine,
                      only=args.device, attempt=args.attempt,
                      settle_wait=args.settle_wait,
                      ssh_bin=args.ssh, scp_bin=args.scp,
                      poll_min=poll_min, poll_max=poll_max,
                      poll_jitter=poll_jitter)


if __name__ == '__main__':
    sys.exit(main())
