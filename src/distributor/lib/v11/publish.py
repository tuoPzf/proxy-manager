#!/usr/bin/env python3
"""v1.1 publish protocol (design v6 section 1.2), controller side.

Responsibilities that belong to the controller:
  * generate the attempt id (UUIDv4);
  * assemble the per-device bundle (devices.json reduced to this device);
  * compute the byte-stream bundle_digest of the four formal files;
  * create the private remote stage, upload files + bundle.json.tmp;
  * run the device-side commit script (mkdir placeholder, per-file mv,
    bundle.json last, sync);
  * record one delivery record per device and observe the device receipt,
    matching on attempt id.

The device re-verifies the whole bundle on claim; this side never substitutes
for that check. Transport is the system OpenSSH client; tests substitute fake
wrappers through --ssh/--scp that log argv and execute locally.

Failure protocol: a bounded token is written to the delivery record, never
free-form remote text.
"""
import argparse
import base64
import contextlib
import datetime
import errno
import fcntl
import hashlib
import json
import os
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

BUNDLE_FILES = ('snapshot.json', 'devices.json', 'rules.json', 'run.json')
DEVICE_ID_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')
SNAPSHOT_ID_RE = re.compile(r'v[0-9]+-[0-9a-f]{12}\Z')
SHA256_RE = re.compile(r'[0-9a-f]{64}\Z')
BUNDLE_DIGEST_RE = re.compile(r'sha256:[0-9a-f]{64}\Z')
GEN_RE = re.compile(r'[0-9a-f]{16}\Z')
STAGE_RE = re.compile(r'[a-z-]{1,32}\Z')
AT_RE = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\Z')
ERROR_RE = re.compile(r'[a-z][a-z0-9-]{0,63}\Z')
# Relay (second hop) vocabulary. The device entry only ever names a profile in
# the controller inventory; the published bundle carries the resolved
# parameters, so a device never looks anything up and no profile name is
# written to disk.
RELAY_POOL_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_-]{0,63}\Z')
RELAY_PROFILE_RE = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z')
RELAY_HOST_RE = re.compile(r'[A-Za-z0-9:][A-Za-z0-9.:_\[\]-]{0,252}\Z')
RELAY_PROTOCOLS = ('shadowsocks',)
RELAY_NETWORKS = ('tcp',)
# The relay server template is Shadowsocks-2022 with a 32-byte key. Only the
# method the server actually speaks is accepted; a client method that the
# server cannot decode would publish a chain that never connects.
RELAY_METHODS = ('2022-blake3-aes-256-gcm',)
RELAY_PASSWORD_RE = re.compile(r'[A-Za-z0-9+/]{43}=\Z')
RELAY_ENTRY_KEYS = frozenset(('enabled', 'profile'))
# Terminal results a receipt may carry (contract/receipt.sh vocabulary).
TERMINAL_RESULTS = frozenset(('applied', 'applied-degraded', 'skipped', 'failed',
                              'disabled'))
# Error tokens a *failed* receipt may carry. This is a
# verbatim mirror of the device contract's ``PM_RECEIPT_ERRORS`` in
# contract/receipt.sh - the device is authoritative, so the set is neither
# widened with controller-side tokens nor narrowed. A token that is well formed
# but outside this set is not a terminal receipt and never settles an attempt.
RECEIPT_ERRORS = frozenset((
    'conflict', 'invalid-bundle', 'version-regression', 'unknown', 'pre-commit',
    'rolled-back', 'rollback-unconfirmed', 'restart-refused',
    'attempt-collision', 'invalid-input', 'invalid-state', 'pending-unresolved',
    'measure-failed',
))
INFLIGHT_STATES = frozenset(('committing', 'committed-unknown',
                             'published-awaiting-receipt'))
# One attempt format on every side: lowercase UUIDv4.
ATTEMPT_RE = re.compile(
    r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\Z')
PUBLISH_ERROR_TOKENS = frozenset((
    'invalid-input', 'publish-failed', 'attempt-collision', 'bundle-exists',
    'hash-mismatch', 'hash-failed', 'missing-file', 'missing-manifest',
    'invalid-manifest', 'device-mismatch', 'snapshot-mismatch', 'move-failed',
    'commit-failed', 'invalid-inbox', 'invalid-stage', 'receipt-unreadable',
    'jq-missing', 'invalid-snapshot', 'invalid-attempt', 'invalid-device',
    'sync-failed', 'size-failed', 'size-mismatch', 'digest-failed',
    'digest-mismatch', 'sync-mode-invalid',
))
COMMITTED_UNKNOWN_TOKEN = 'committed-unknown'
REDELIVERY_BLOCKED_TOKEN = 'redelivery-blocked'
DEVICE_BUSY_TOKEN = 'device-busy'
INFLIGHT_DIRNAME = '_inflight'
# Receipt polling defaults (controller side). The old fixed 0.1 s probe is
# gone: waiting for a receipt is a bounded exponential backoff with jitter, so
# a device that is slow to apply is polled ~1/s at most instead of 10/s, and a
# quiet device does not turn a whole night of activity into a busy loop.
# ``controller.receipt_poll_min`` / ``receipt_poll_max`` / ``receipt_poll_jitter``
# override these; an older configuration without those keys keeps these values.
RECEIPT_POLL_MIN = 1.0
RECEIPT_POLL_MAX = 8.0
RECEIPT_POLL_JITTER = 0.25
# Every ssh/scp call has a hard wall-clock limit. A timeout is a *failed probe*
# for this round, never a delivery outcome: the commit is treated exactly like
# a dropped connection (committed-unknown, barrier and stage kept).
SSH_COMMAND_TIMEOUT = 120.0
SSH_TIMEOUT_RETURNCODE = 124


def _log(message):
    """One bounded line per backoff/timeout event, for after-the-fact reading."""
    print('publish: %s' % message, file=sys.stderr)


def _command_timeout(value):
    """Normalize the ssh/scp wall-clock limit; absent or invalid -> default."""
    try:
        seconds = float(SSH_COMMAND_TIMEOUT if value is None else value)
    except (TypeError, ValueError):
        return float(SSH_COMMAND_TIMEOUT)
    if seconds != seconds or seconds <= 0:
        return float(SSH_COMMAND_TIMEOUT)
    return seconds


class PublishFailure(Exception):
    def __init__(self, token):
        super().__init__(token)
        self.token = token


class PublishCommittedUnknown(PublishFailure):
    """The commit marker is in place but a flush failed: published, unproven.

    The bundle is claimable, so the attempt must not be reported as
    undelivered.
    """

    def __init__(self, attempt):
        super().__init__(COMMITTED_UNKNOWN_TOKEN)
        self.attempt = attempt


class PublishInFlight(PublishFailure):
    """A previous delivery to this device is still unresolved.

    Once a commit has *started* the outcome is unknown
    until the device receipt is observed. Until that happens this device may not
    be given a new attempt id - a re-delivery would either duplicate work or
    silently lose the first attempt. The pending record is on disk, so a
    restarted process hits the same barrier.

    A delivery that the device accepted (PUBLISH-OK) also keeps
    its barrier in state ``published-awaiting-receipt`` until the terminal
    receipt is read. Publication is not the same event as application, and a
    new attempt must not overtake an applied-but-unreported one.
    """

    def __init__(self, attempt, evidence=None):
        super().__init__(REDELIVERY_BLOCKED_TOKEN)
        self.attempt = attempt
        self.evidence = evidence


class PublishDeviceBusy(PublishFailure):
    """Another process is publishing to this same device right now.

    One device, one in-flight publisher. The lock is a kernel
    ``flock`` held over check -> persist -> commit -> settle, so a crashed
    process releases it instead of leaving a stale exclusive file behind.
    """

    def __init__(self, device_id):
        super().__init__(DEVICE_BUSY_TOKEN)
        self.device_id = device_id


def _now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def bundle_stream(files, device_id, engine_version):
    """Exact byte stream of design v6 section 3."""
    if isinstance(files, dict):
        names = list(files.keys())
    else:
        names = [name for name, _ in files]
    mapping = files if isinstance(files, dict) else dict(files)
    stream = bytearray()
    for name in sorted(names, key=lambda item: item.encode('utf-8')):
        content = mapping[name]
        stream += name.encode('utf-8') + b'\x00'
        stream += str(len(content)).encode('ascii') + b'\x00'
        stream += content + b'\x00'
    stream += b'device=' + device_id.encode('utf-8') + b'\x00'
    stream += b'engine=' + engine_version.encode('utf-8') + b'\x00'
    return bytes(stream)


def bundle_digest_raw32(files, device_id, engine_version):
    return hashlib.sha256(bundle_stream(files, device_id, engine_version)).digest()


def bundle_digest(files, device_id, engine_version):
    return 'sha256:' + bundle_digest_raw32(files, device_id, engine_version).hex()


def normalize_relay_profile(name, value):
    """One private ``relay.profiles`` entry, reduced to the six wire fields.

    Unknown keys are dropped rather than forwarded, so a stray field in the
    private configuration can never reach a device. Any malformed value is
    ``invalid-relay``: an enabled pool must never be published half-specified.
    """
    if not isinstance(name, str) or not RELAY_PROFILE_RE.match(name):
        raise PublishFailure('invalid-relay')
    if not isinstance(value, dict):
        raise PublishFailure('invalid-relay')
    host = value.get('host')
    port = value.get('port')
    protocol = value.get('protocol')
    method = value.get('method')
    password = value.get('password')
    network = value.get('network')
    if not (isinstance(host, str) and RELAY_HOST_RE.match(host) and not host.startswith('-')):
        raise PublishFailure('invalid-relay')
    if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= 65535:
        raise PublishFailure('invalid-relay')
    if protocol not in RELAY_PROTOCOLS:
        raise PublishFailure('invalid-relay')
    if not isinstance(method, str) or method not in RELAY_METHODS:
        raise PublishFailure('invalid-relay')
    if not isinstance(password, str) or not RELAY_PASSWORD_RE.match(password):
        raise PublishFailure('invalid-relay')
    try:
        decoded = base64.b64decode(password, validate=True)
    except (ValueError, TypeError):
        raise PublishFailure('invalid-relay')
    if len(decoded) != 32:
        raise PublishFailure('invalid-relay')
    if network not in RELAY_NETWORKS:
        raise PublishFailure('invalid-relay')
    return {'host': host, 'port': port, 'protocol': protocol,
            'method': method, 'password': password, 'network': network}


def normalize_relay_profiles(mapping):
    """The private profile table as ``{name: params}``; absent means empty."""
    if mapping is None:
        return {}
    if not isinstance(mapping, dict):
        raise PublishFailure('invalid-relay')
    return {name: normalize_relay_profile(name, value)
            for name, value in mapping.items()}


def _rules_pool_names(document):
    """Every pool name a relay entry is allowed to name."""
    if not isinstance(document, dict):
        raise PublishFailure('invalid-input')
    names = set()
    default_pool = document.get('default_pool')
    if isinstance(default_pool, dict) and isinstance(default_pool.get('name'), str):
        names.add(default_pool['name'])
    pools = document.get('pools')
    if pools is not None and not isinstance(pools, list):
        raise PublishFailure('invalid-input')
    for pool in pools or ():
        if not isinstance(pool, dict) or not isinstance(pool.get('name'), str):
            raise PublishFailure('invalid-input')
        names.add(pool['name'])
    return names


def resolve_pool_relays(device_entry, rules_document, profiles):
    """Replace every enabled pool's profile reference with full parameters.

    Disabled pools and the reference itself are dropped: a device bundle only
    ever carries the resolved parameters of the pools this device enabled, and
    a device that enabled none keeps no ``pool_relays`` key at all (so the
    closed configuration is byte-identical to one that never had the field).
    """
    relays = device_entry.get('pool_relays')
    if relays is None:
        return device_entry
    if not isinstance(relays, dict):
        raise PublishFailure('invalid-relay')
    if not relays:
        resolved = {}
    else:
        pool_names = _rules_pool_names(rules_document)
        resolved = {}
        for pool, spec in relays.items():
            if not isinstance(pool, str) or not RELAY_POOL_RE.match(pool):
                raise PublishFailure('invalid-relay-pool')
            if pool not in pool_names:
                raise PublishFailure('invalid-relay-pool')
            if not isinstance(spec, dict) or set(spec) - RELAY_ENTRY_KEYS:
                raise PublishFailure('invalid-relay')
            enabled = spec.get('enabled')
            if not isinstance(enabled, bool):
                raise PublishFailure('invalid-relay')
            if not enabled:
                continue
            profile = spec.get('profile')
            if not isinstance(profile, str) or not profile:
                raise PublishFailure('invalid-relay')
            if profile not in profiles:
                raise PublishFailure('relay-profile-missing')
            resolved[pool] = {'enabled': True,
                              'relay': dict(profiles[profile])}
    entry = dict(device_entry)
    if resolved:
        entry['pool_relays'] = resolved
    else:
        entry.pop('pool_relays', None)
    return entry


def load_devices(path):
    try:
        document = json.loads(Path(path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        raise PublishFailure('invalid-input')
    if not isinstance(document, dict) or not isinstance(document.get('devices'), list):
        raise PublishFailure('invalid-input')
    return document


def select_device(document, device_id):
    for entry in document['devices']:
        if isinstance(entry, dict) and entry.get('id') == device_id:
            if entry.get('enabled', True) is False:
                raise PublishFailure('invalid-input')
            return entry
    raise PublishFailure('invalid-input')


def build_device_bundle(source, device_entry, engine_version, attempt, dest,
                        relay_profiles=None):
    """Write the per-device bundle into *dest* and return its manifest dict."""
    source = Path(source)
    dest = Path(dest)
    contents = {}
    for name in BUNDLE_FILES:
        if name == 'devices.json':
            continue
        path = source / name
        if not path.is_file() or path.is_symlink():
            raise PublishFailure('invalid-input')
        contents[name] = path.read_bytes()
    try:
        rules_document = json.loads(contents['rules.json'].decode('utf-8'))
    except (UnicodeDecodeError, ValueError):
        raise PublishFailure('invalid-input')
    entry = resolve_pool_relays(device_entry, rules_document,
                                normalize_relay_profiles(relay_profiles))
    contents['devices.json'] = (
        json.dumps({'schema_version': 1, 'devices': [entry]},
                   separators=(',', ':'), sort_keys=True) + '\n').encode('utf-8')
    device_id = device_entry['id']
    snapshot = json.loads(contents['snapshot.json'].decode('utf-8'))
    snapshot_id = snapshot.get('snapshot_id')
    if not isinstance(snapshot_id, str) or not SNAPSHOT_ID_RE.match(snapshot_id):
        raise PublishFailure('invalid-snapshot')
    manifest_files = []
    for name in sorted(contents, key=lambda item: item.encode('utf-8')):
        data = contents[name]
        manifest_files.append({'name': name,
                               'sha256': hashlib.sha256(data).hexdigest(),
                               'size': len(data)})
    digest = bundle_digest(contents, device_id, engine_version)
    manifest = {
        'schema': 1,
        'attempt_id': attempt,
        'snapshot_id': snapshot_id,
        'device_id': device_id,
        'bundle_digest': digest,
        'files': manifest_files,
        'created_at': _now(),
    }
    dest.mkdir(parents=True, exist_ok=True)
    for name, data in contents.items():
        (dest / name).write_bytes(data)
        os.chmod(dest / name, 0o600)
    (dest / 'bundle.json').write_text(
        json.dumps(manifest, separators=(',', ':'), sort_keys=True) + '\n',
        encoding='utf-8')
    os.chmod(dest / 'bundle.json', 0o600)
    return manifest


def find_publish_error(text):
    """The last explicit PUBLISH-ERROR:<token> the device emitted, or None.

    Only a token the device actually printed counts. An empty output, a broken
    pipe or a non-zero transport status is *not* evidence of a pre-commit
    failure; the caller must treat that as committed-unknown instead.
    """
    for match in reversed(list(re.finditer(r'PUBLISH-ERROR:([a-z][a-z0-9-]{0,47})', text or ''))):
        if match.group(1) in PUBLISH_ERROR_TOKENS:
            return match.group(1)
    return None


# ------------------------------------------------------------------ inflight
# The flush mode belongs to the *device*. The controller never
# reads ``<state>/sync-mode`` (that path only exists on the device), never
# passes a mode and never consults its own environment for one: the device-side
# commit script reads its fixed ``<state>/sync-mode`` and fails closed on an
# invalid value. ``sync-mode-invalid`` can therefore only ever come from the
# device, as a bounded PUBLISH-ERROR token.

def inflight_dir(out_dir):
    return Path(out_dir) / INFLIGHT_DIRNAME


def inflight_path(out_dir, device_id):
    return inflight_dir(out_dir) / (device_id + '.json')


def read_inflight(out_dir, device_id):
    """The unresolved delivery for DEVICE, or None when there is none.

    Only a genuinely absent path means "no barrier". Any
    other object at that name - a directory, a symlink (dangling or not), a
    FIFO, an unreadable file, bad JSON, a non-dict or a record without a usable
    attempt id - is returned as ``unreadable`` and the caller refuses a new
    attempt. Treating such an object as "no delivery" would silently drop the
    only evidence that a commit may have started.
    """
    path = inflight_path(out_dir, device_id)
    if not os.path.lexists(str(path)):
        return None
    evidence = str(path)
    if os.path.islink(str(path)) or not path.is_file():
        return {'attempt': '', 'status': 'unreadable', 'evidence': evidence}
    try:
        raw = path.read_bytes()
    except OSError:
        return {'attempt': '', 'status': 'unreadable', 'evidence': evidence}
    try:
        data = json.loads(raw.decode('utf-8'))
    except (UnicodeDecodeError, ValueError):
        return {'attempt': '', 'status': 'unreadable', 'evidence': evidence}
    if not isinstance(data, dict):
        return {'attempt': '', 'status': 'unreadable', 'evidence': evidence}
    attempt = data.get('attempt')
    if not isinstance(attempt, str) or not ATTEMPT_RE.match(attempt):
        return {'attempt': '', 'status': 'unreadable', 'evidence': evidence}
    if data.get('status') not in INFLIGHT_STATES:
        return {'attempt': attempt, 'status': 'unreadable', 'evidence': evidence}
    return data


def _fsync_dir(path):
    """Flush a directory entry. Errors propagate: a rename that may not survive
    a power cut must never be reported as a durable barrier."""
    descriptor = os.open(str(path), os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def _ensure_dir_chain_durable(path):
    """Ensure *path* exists and make every step of the chain provably durable.

    ``mkdir(parents=True)`` alone leaves the new directory
    entries in the page cache, and a barrier whose directory entry is not
    provably on disk is not a barrier. The guarantee must be
    *idempotent and full chain*, because the directories may already exist -
    created by an earlier plain mkdir, or left behind by a failed attempt whose
    fsync never ran - so "the directory is there" says nothing about durability.

    The chain is walked from the filesystem root ``/`` down to *path*,
    level by level. For *every* level the directory is created when missing and
    both the level itself and its parent are flushed - the parent's directory
    entry lives in the parent's own filesystem, so a crossing to another
    filesystem (a mount point) is *not* a reason to skip it: the mount root's
    parent entry must be flushed too. Any mkdir/fsync error propagates: the
    caller must never start a commit on a chain that is not provably durable.
    """
    target = Path(os.path.abspath(str(path)))
    chain = [target]
    probe = target
    while probe.parent != probe:
        probe = probe.parent
        chain.append(probe)
    chain.reverse()  # ['/', ..., target]
    for folder in chain:
        if not os.path.lexists(str(folder)):
            os.mkdir(str(folder), 0o700)
        # Flush the level's own contents/metadata ...
        _fsync_dir(folder)
        # ... and its entry in the parent directory, which belongs to the
        # parent's filesystem - even at a mount crossing it is not skipped.
        if folder.parent != folder:
            _fsync_dir(folder.parent)


def write_inflight(out_dir, device_id, record):
    """Persist the pending delivery durably (temp write + fsync + rename +
    parent-directory fsync). Any failure raises: a barrier that is not provably
    on disk is not a barrier."""
    folder = inflight_dir(out_dir)
    if os.path.islink(str(folder)) or (os.path.lexists(str(folder)) and
                                       not folder.is_dir()):
        raise PublishFailure('inflight-unusable')
    target = inflight_path(out_dir, device_id)
    tmp = folder / ('.tmp-' + device_id + '-' + str(os.getpid()))
    fresh = not os.path.lexists(str(target))
    try:
        # The directory chain is made durable *before* the record exists: if any
        # flush fails there is no inflight record at all, so nothing blocks a
        # retry and the commit is never started. The chain is
        # flushed even when it already exists - device_lock no longer creates it
        # and a residual directory proves nothing about durability.
        _ensure_dir_chain_durable(folder)
        payload = json.dumps(record, separators=(',', ':'), sort_keys=True) + '\n'
        with open(str(tmp), 'w', encoding='utf-8') as stream:
            stream.write(payload)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(str(tmp), str(target))
        _fsync_dir(folder)
    except OSError:
        # Nothing half-written may survive as a barrier. Only a record this call
        # created is dropped; an existing one is evidence of an earlier attempt
        # and is never removed here.
        try:
            if os.path.lexists(str(tmp)):
                os.unlink(str(tmp))
            if fresh and os.path.lexists(str(target)):
                os.unlink(str(target))
        except OSError:
            pass
        raise PublishFailure('inflight-write-failed')


def clear_inflight(out_dir, device_id):
    """Remove the barrier only after a terminal receipt has been recorded.

    Cleanup failures are tolerated (the next run retries): the barrier is either
    absent or still there as evidence. Durability of *writing* the barrier is
    what is strictly enforced (write_inflight).
    """
    path = inflight_path(out_dir, device_id)
    try:
        path.unlink()
    except OSError:
        return
    try:
        _fsync_dir(path.parent)
    except OSError:
        return


@contextlib.contextmanager
def device_lock(out_dir, device_id):
    """Cross-process exclusive lock for one device's whole publish cycle.

    The lock is a *file* under ``<out>/_inflight`` held with ``flock`` for the
    entire check -> persist inflight -> commit -> settle sequence, so two
    controller processes cannot interleave two attempts for the same device.
    The kernel releases the lock when the holder exits, so a crash leaves no
    stale lock; the file itself is a harmless init object and is never removed
    (unlinking it would break the exclusion for a concurrent opener).

    The lock does *not* create the directory it lives in. A
    plain ``mkdir(parents=True)`` here would leave ``_inflight`` and its parents
    unflushed - "the directory exists" is not "the barrier survives a power
    cut". The caller makes the chain durable first
    (``_ensure_dir_chain_durable``) and the lock file is then created inside a
    directory that is provably on disk; a missing directory is
    ``inflight-unusable``, never silently conjured.
    """
    folder = inflight_dir(out_dir)
    if os.path.islink(str(folder)) or not folder.is_dir():
        raise PublishFailure('inflight-unusable')
    lock_path = folder / (device_id + '.lock')
    flags = os.O_RDWR | os.O_CREAT
    if hasattr(os, 'O_NOFOLLOW'):
        flags |= os.O_NOFOLLOW
    try:
        descriptor = os.open(str(lock_path), flags, 0o600)
    except OSError:
        raise PublishFailure('inflight-unusable')
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno in (errno.EACCES, errno.EAGAIN, errno.EWOULDBLOCK):
                raise PublishDeviceBusy(device_id)
            raise PublishFailure('inflight-unusable')
        try:
            yield
        finally:
            try:
                fcntl.flock(descriptor, fcntl.LOCK_UN)
            except OSError:
                pass
    finally:
        os.close(descriptor)


def receipt_settles(pending, receipt):
    """True only when RECEIPT is a valid, terminal, matching proof of PENDING.

    A receipt settles an attempt only if its schema is valid,
    its result is in the terminal set, and its attempt/device/snapshot/
    bundle_digest agree with the inflight record that is being cleared. A
    missing field, a free-form result, a digest mismatch or a receipt for a
    different bundle never settles anything: the barrier stays.

    One precise exception is a terminal ``failed``/``invalid-bundle`` receipt
    from a device that could not recompute the published digest: the device
    binds the attempt to the manifest's ``declared_bundle_digest`` (matched
    against PENDING) and records no generation, inputs digest or comparison.
    Legacy receipts that carry only a null or a different ``bundle_digest``
    without that declared evidence still never settle.
    """
    if not isinstance(receipt, dict) or not isinstance(pending, dict):
        return False
    attempt = pending.get('attempt')
    device = pending.get('device_id')
    snapshot = pending.get('snapshot_id')
    digest = pending.get('bundle_digest')
    if not (isinstance(attempt, str) and ATTEMPT_RE.match(attempt)):
        return False
    if not (isinstance(device, str) and DEVICE_ID_RE.match(device)):
        return False
    if not (isinstance(snapshot, str) and SNAPSHOT_ID_RE.match(snapshot)):
        return False
    if not (isinstance(digest, str) and BUNDLE_DIGEST_RE.match(digest)):
        return False
    if receipt.get('schema') != 1:
        return False
    if receipt.get('attempt') != attempt:
        return False
    if receipt.get('device_id') != device:
        return False
    if receipt.get('snapshot_id') != snapshot:
        return False
    result = receipt.get('result')
    if result not in TERMINAL_RESULTS:
        return False
    comparison = receipt.get('comparison')
    if 'comparison' in receipt and not valid_comparison(comparison, result):
        return False
    error = receipt.get('error')
    if result == 'failed':
        if not (isinstance(error, str) and ERROR_RE.match(error)):
            return False
        # A *format-valid* reason outside the contract's
        # bounded enumeration is not a receipt the device could have written
        # legally (contract/receipt.sh PM_RECEIPT_ERRORS). Clearing the barrier
        # on it would drop the only evidence of an unresolved attempt, so the
        # string must be a member - not merely look like a token.
        if error not in RECEIPT_ERRORS:
            return False
    elif error is not None:
        return False
    stage = receipt.get('stage')
    if stage is not None and not (isinstance(stage, str) and STAGE_RE.match(stage)):
        return False
    gen = receipt.get('gen')
    if gen is not None and not (isinstance(gen, str) and GEN_RE.match(gen)):
        return False
    if result == 'skipped':
        if comparison is not None:
            # A keep verdict is a settled outcome only when the device kept a
            # real active generation and recorded the comparison stage. The
            # candidate was never applied, so a missing gen or another stage
            # is not a finished keep (a first install has no current gen).
            if not gen or stage != 'score-not-higher':
                return False
        elif stage == 'score-not-higher':
            # A new-style score-not-higher skip without the bounded scores is
            # a scoreless pseudo-success; only the historic dedupe skip (no
            # comparison, any other/absent stage) stays acceptable.
            return False
    local = receipt.get('local_inputs_digest')
    if local is not None and not (isinstance(local, str) and
                                  BUNDLE_DIGEST_RE.match(local)):
        return False
    at = receipt.get('at')
    if not (isinstance(at, str) and AT_RE.match(at)):
        return False
    raw_digest = receipt.get('bundle_digest')
    if raw_digest is not None and not (isinstance(raw_digest, str) and
                                       BUNDLE_DIGEST_RE.match(raw_digest)):
        return False
    declared = receipt.get('declared_bundle_digest')
    if declared is not None:
        if not (isinstance(declared, str) and BUNDLE_DIGEST_RE.match(declared)):
            return False
        if not (result == 'failed' and error == 'invalid-bundle'):
            return False
        # A declared manifest digest is identity evidence only when it is
        # exactly the digest this attempt was published with; a different
        # declared value never settles, even if a recomputed digest matches.
        if declared != digest:
            return False
    if raw_digest != digest:
        # A device that rejects a bundle on verification can never expose a
        # recomputed digest equal to the published one. Settle that failure
        # only when the device also returned the manifest's declared digest,
        # it matches PENDING exactly, and the receipt is a bare pre-generation
        # failure: no generation, inputs digest, comparison or later stage.
        if not (result == 'failed' and error == 'invalid-bundle' and
                declared == digest and gen is None and local is None and
                'comparison' not in receipt and
                stage in ('work', 'verify')):
            return False
    return True


def valid_comparison(value, result):
    """Only bounded scores and a closed decision vocabulary may enter the journal.

    The shape mirrors the device contract exactly: three keys, finite scores in
    [0, 100], and a decision that is ``apply`` only when the candidate is
    strictly higher. A result is consistent when a win was applied, a keep was
    skipped, or the attempt failed (before or after the comparison).
    """
    if not isinstance(value, dict) or set(value) != {'candidate', 'current', 'decision'}:
        return False
    for key in ('candidate', 'current'):
        number = value[key]
        if type(number) not in (int, float) or not 0 <= number <= 100:
            return False
    wins = value['candidate'] > value['current']
    if value['decision'] != ('apply' if wins else 'keep'):
        return False
    if result == 'failed':
        return True
    if wins:
        return result in ('applied', 'applied-degraded')
    return result == 'skipped'


def poll_settings(poll_min=None, poll_max=None, poll_jitter=None):
    """Resolve the receipt-poll backoff bounds, tolerating absent config keys.

    A missing or malformed value falls back to the shipped default instead of
    failing: an installation whose configuration predates these keys keeps
    working exactly like the packaged example.
    """
    def number(value, fallback):
        try:
            resolved = float(fallback if value is None else value)
        except (TypeError, ValueError):
            return float(fallback)
        if resolved != resolved or resolved < 0:  # NaN or negative
            return float(fallback)
        return resolved

    low = number(poll_min, RECEIPT_POLL_MIN)
    high = number(poll_max, RECEIPT_POLL_MAX)
    if high < low:
        high = low
    jitter = min(number(poll_jitter, RECEIPT_POLL_JITTER), 1.0)
    return low, high, jitter


def poll_delay(index, poll_min=None, poll_max=None, poll_jitter=None, rand=None):
    """Seconds to wait before probe number ``index`` (0 -> the first gap).

    1s, 2s, 4s, 8s, then 8s with the defaults. The base delay is capped at
    ``poll_max``; jitter only adds up to ``poll_jitter`` of that base, so the
    returned value is always within ``[base, base * (1 + jitter)]`` and the
    hard upper bound is ``poll_max * (1 + poll_jitter)``.
    """
    low, high, jitter = poll_settings(poll_min, poll_max, poll_jitter)
    if low <= 0:
        return 0.0
    step = min(int(index), 32) if int(index) > 0 else 0
    base = min(high, low * (2 ** step))
    draw = rand() if rand is not None else random.random()
    draw = min(max(float(draw), 0.0), 1.0)
    return min(high * (1.0 + jitter), base * (1.0 + jitter * draw))


def _poll_pause(index, deadline, pending, poll_min, poll_max, poll_jitter, rand):
    """Sleep one backoff step, never past DEADLINE, and record the decision."""
    now = time.monotonic()
    delay = poll_delay(index, poll_min, poll_max, poll_jitter, rand)
    pause = min(delay, max(deadline - now, 0.0))
    _log('receipt-poll-backoff attempt=%s probes=%d delay=%.2fs'
         % (pending.get('attempt'), index + 1, pause))
    if pause > 0:
        time.sleep(pause)


def probe_receipt(transport, state_dir, pending, adapter=None):
    """One read of the device receipt; None unless it settles PENDING.

    A transport timeout is a failed probe like any other: the caller keeps
    polling (or keeps the barrier) and never concludes anything about the
    commit from a read that did not complete.
    """
    reader = adapter or _POSIX_READER
    attempt = pending.get('attempt')
    path = reader.join(state_dir, 'receipts/' + attempt + '.json')
    result = transport.ssh(reader.read_command(path))
    if getattr(result, 'timed_out', False):
        _log('receipt-poll-timeout attempt=%s' % attempt)
        return None
    if result.returncode != 0:
        return None
    try:
        receipt = json.loads((result.stdout or b'').decode('utf-8'))
    except ValueError:
        return None
    return receipt if receipt_settles(pending, receipt) else None


def settle_inflight(transport, out_dir, state_dir, device_id, pending, wait=0.0,
                    adapter=None, poll_min=None, poll_max=None, poll_jitter=None,
                    rand=None):
    """Observe the pending attempt; settle it only on a terminal receipt.

    Returns the receipt when the attempt is settled (the record is cleared and
    a delivery record written), or None when it is still unresolved - in which
    case the caller keeps the barrier and refuses a new attempt.
    """
    attempt = pending.get('attempt')
    snapshot = pending.get('snapshot_id')
    if (not isinstance(attempt, str) or not ATTEMPT_RE.match(attempt) or
            not isinstance(snapshot, str)):
        return None
    deadline = time.monotonic() + max(wait, 0.0)
    index = 0
    while True:
        receipt = probe_receipt(transport, state_dir, pending, adapter)
        if receipt is not None:
            break
        # One read is always attempted, even with a zero wait: a settlement pass
        # must never skip the probe just because its budget is spent.
        if time.monotonic() >= deadline:
            return None
        _poll_pause(index, deadline, pending, poll_min, poll_max, poll_jitter, rand)
        index += 1
    settle_with_receipt(out_dir, device_id, pending, receipt)
    return receipt


def settle_with_receipt(out_dir, device_id, pending, receipt):
    """Persist the settlement of PENDING, then drop the barrier.

    The two steps have a fixed order and one precondition -
    RECEIPT already passed ``receipt_settles`` for PENDING. The delivery record
    (including the applied snapshot and the bundle digest that was settled) is
    written first, the barrier second; a cleared barrier is therefore always
    backed by a durable record, and a failed unlink leaves the barrier as
    evidence for the next run instead of losing the settlement.
    """
    record = delivery_record(device_id, pending.get('snapshot_id'),
                             pending.get('attempt'), 'published',
                             receipt.get('result') or 'unknown',
                             result=receipt.get('result'),
                             error=receipt.get('error') or None,
                             bundle_digest=pending.get('bundle_digest'),
                             comparison=receipt.get('comparison'))
    save_record(out_dir, record)
    clear_inflight(out_dir, device_id)
    return record


class TransportResult:
    """One completed (or timed-out) transport call.

    A timeout has no return status of its own; it is reported as a failed call
    (``returncode`` 124, ``timed_out`` true) so every caller handles it the way
    it handles any other failed probe: a receipt read yields nothing, a commit
    that timed out stays ``committed-unknown``.
    """

    __slots__ = ('returncode', 'stdout', 'stderr', 'timed_out')

    def __init__(self, returncode, stdout=b'', stderr=b'', timed_out=False):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr
        self.timed_out = timed_out


class Transport:
    """Thin wrapper over ssh/scp argv so tests can substitute wrappers."""

    def __init__(self, ssh_bin='ssh', scp_bin='scp', host='', user='', port='22',
                 key='', proxy_command='', connect_timeout=15, known_hosts='',
                 strict='accept-new', env=None, command_timeout=SSH_COMMAND_TIMEOUT):
        self.ssh_bin = ssh_bin
        self.scp_bin = scp_bin
        self.host = host
        self.user = user
        self.port = str(port)
        self.key = key
        self.proxy_command = proxy_command
        self.connect_timeout = str(connect_timeout)
        self.known_hosts = known_hosts
        self.strict = strict
        self.env = dict(env or os.environ)
        self.command_timeout = _command_timeout(command_timeout)
        self.calls = []

    def _base(self, program):
        argv = [program, '-p' if program == self.ssh_bin else '-P', self.port]
        if self.key:
            argv += ['-i', self.key]
        argv += ['-o', 'BatchMode=yes',
                 '-o', 'ConnectTimeout=%s' % self.connect_timeout,
                 '-o', 'StrictHostKeyChecking=%s' % self.strict]
        if self.known_hosts:
            argv += ['-o', 'UserKnownHostsFile=%s' % self.known_hosts]
        if self.proxy_command:
            argv += ['-o', 'ProxyCommand=%s' % self.proxy_command]
        return argv

    def _run(self, program, argv):
        self.calls.append(argv)
        try:
            return subprocess.run(argv, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env=self.env, timeout=self.command_timeout)
        except subprocess.TimeoutExpired:
            _log('ssh-timeout program=%s host=%s seconds=%.1f'
                 % (Path(str(program)).name, self.host, self.command_timeout))
            return TransportResult(SSH_TIMEOUT_RETURNCODE, timed_out=True)

    def ssh(self, command):
        argv = self._base(self.ssh_bin) + ['%s@%s' % (self.user, self.host), command]
        return self._run(self.ssh_bin, argv)

    def scp(self, local, remote):
        argv = self._base(self.scp_bin) + [str(local),
                                           '%s@%s:%s' % (self.user, self.host, remote)]
        return self._run(self.scp_bin, argv)


def remote_path(base, name):
    base = base.rstrip('/')
    return base + '/' + name


# ------------------------------------------------------------------ adapters
# The commit step is the one part that is not shared by the platforms: a POSIX
# device runs a shell script over ssh, a Windows device runs a PowerShell
# script through ``powershell -EncodedCommand``. Everything above it (stage
# creation, upload set, outcome tokens, inflight barrier) is identical, so the
# adapter owns exactly the path shape and the three remote commands.
#
# The formal upload set is the same on every platform: the four bundle files,
# the draft manifest as ``bundle.json.tmp`` and the commit script itself. The
# script is uploaded *into the stage* so it shares the stage's lifetime, and
# the stage is private (0700 on POSIX, an Administrators/SYSTEM-only DACL is
# the operator's responsibility on Windows because scp writes as the login
# user).


def _win_quote(value):
    """Single-quote a PowerShell literal (never interpolated)."""
    return "'" + str(value).replace("'", "''") + "'"


def _powershell_remote(script):
    """``powershell -EncodedCommand`` form of SCRIPT (UTF-16LE base64)."""
    encoded = base64.b64encode(script.encode('utf-16-le')).decode('ascii')
    return ('powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass '
            '-EncodedCommand ' + encoded)


class PosixAdapter:
    """POSIX device: ``sh <stage>/.publish.sh`` over ssh.

    ``privilege`` mirrors the device entry (``sudo`` or ``su``). When the
    publishing account cannot write the package tree itself, the stage is
    created with the privilege, handed to the login account so ``scp`` can fill
    it, and the commit -- which creates the root-owned bundle directory -- runs
    with the privilege. Without it every command runs as the login account,
    exactly as before.

    The device-side commit no longer resolves jq through the
    remote PATH. The jq binary is the *configured* absolute path of the device
    (``paths.jq`` in the device entry: the jq the package installed), passed
    explicitly to the commit script. There is no ``command -v jq`` on the
    device and no ``JQ_BIN=jq`` on the command line: a bare name is refused
    here (``jq-missing``) and the path is proven executable on the device
    before the stage is even created.
    """

    name = 'posix'

    #: Absolute POSIX path: one leading '/', no control characters, no '..',
    #: no doubled separator and no character that a shell would reinterpret.
    JQ_PATH_RE = re.compile(r'/[A-Za-z0-9._/@+,-]+(?:/[A-Za-z0-9._/@+,-]+)*\Z')

    def __init__(self, publisher_script, jq_bin=None, privilege=None, owner=None):
        self.publisher_script = str(publisher_script) if publisher_script else ''
        # Never a PATH lookup: an absent or relative value stays absent and is
        # refused as ``jq-missing`` instead of silently becoming ``jq``.
        self.jq_bin = str(jq_bin) if jq_bin else ''
        self.privilege = privilege if privilege in ('sudo', 'su') else None
        self.owner = owner or ''

    def jq_path(self):
        """The validated absolute jq path of this device, or ``jq-missing``."""
        value = self.jq_bin
        if not value or len(value) > 4096 or '..' in value:
            raise PublishFailure('jq-missing')
        if any(ord(char) < 32 or ord(char) == 127 for char in value):
            raise PublishFailure('jq-missing')
        if not self.JQ_PATH_RE.match(value):
            raise PublishFailure('jq-missing')
        return value

    def jq_probe_command(self):
        """One remote read-only probe: is the configured jq executable?"""
        return self._wrap('test -x %s' % shlex.quote(self.jq_path()))

    def _wrap(self, command):
        if self.privilege == 'sudo':
            return 'sudo -n sh -c %s' % shlex.quote(command)
        if self.privilege == 'su':
            return 'su -c %s' % shlex.quote(command)
        return command

    def join(self, base, name):
        return remote_path(base, name)

    def stage_path(self, inbox, attempt):
        return remote_path(inbox, '.stage-' + attempt)

    def create_stage_command(self, stage):
        command = 'umask 077; mkdir -m 700 -- %s' % shlex.quote(stage)
        if self.privilege is not None and self.owner:
            # scp runs as the login account, so it must own the stage; the
            # commit still runs with the privilege and can read it.
            command += ' && chown %s -- %s' % (shlex.quote(self.owner),
                                               shlex.quote(stage))
        return self._wrap(command)

    def upload_plan(self, stage, build_dir, names):
        plan = [(Path(build_dir) / name, remote_path(stage, name)) for name in names]
        plan.append((Path(build_dir) / 'bundle.json', remote_path(stage, 'bundle.json.tmp')))
        plan.append((Path(self.publisher_script), remote_path(stage, '.publish.sh')))
        return plan

    def commit_command(self, stage, inbox, manifest, engine_version, names):
        return self._wrap('sh %s --inbox %s --stage %s --snapshot %s '
                          '--attempt %s --device %s --engine %s --files %s --jq %s' % (
                              shlex.quote(remote_path(stage, '.publish.sh')),
                              shlex.quote(inbox), shlex.quote(stage),
                              shlex.quote(manifest['snapshot_id']),
                              shlex.quote(manifest['attempt_id']),
                              shlex.quote(manifest['device_id']),
                              shlex.quote(engine_version),
                              shlex.quote(' '.join(names)),
                              shlex.quote(self.jq_path())))

    def cleanup_command(self, stage):
        return self._wrap('rm -rf -- %s' % shlex.quote(stage))

    def read_command(self, path):
        return self._wrap('cat -- %s' % shlex.quote(path))


class WindowsAdapter:
    """Windows device: ``powershell -EncodedCommand`` over ssh, scp for files.

    The stage and the inbox live below the device package root; ``scp`` remote
    paths use forward slashes (``C:/ProgramData/...``), the remote command
    itself keeps the native separators.
    """

    name = 'windows'

    def __init__(self, publisher_script, root):
        if not root:
            raise PublishFailure('invalid-input')
        self.publisher_script = str(publisher_script)
        self.root = str(root).rstrip('\\/')

    def join(self, base, name):
        return str(base).rstrip('\\/') + '\\' + name

    def stage_path(self, inbox, attempt):
        return self.join(inbox, '.stage-' + attempt)

    @staticmethod
    def _scp_path(path):
        return str(path).replace('\\', '/')

    def create_stage_command(self, stage):
        script = ("$ErrorActionPreference='Stop'; "
                  "if ([IO.Directory]::Exists(%s)) { [Console]::Error.WriteLine('PUBLISH-ERROR:invalid-stage'); exit 1 }; "
                  "$null=[IO.Directory]::CreateDirectory(%s); exit 0"
                  % (_win_quote(stage), _win_quote(stage)))
        return _powershell_remote(script)

    def upload_plan(self, stage, build_dir, names):
        plan = [(Path(build_dir) / name,
                 self._scp_path(self.join(stage, name))) for name in names]
        plan.append((Path(build_dir) / 'bundle.json',
                     self._scp_path(self.join(stage, 'bundle.json.tmp'))))
        plan.append((Path(self.publisher_script),
                     self._scp_path(self.join(stage, '.publish.ps1'))))
        return plan

    def commit_command(self, stage, inbox, manifest, engine_version, names):
        script = ("$ErrorActionPreference='Stop'; "
                  "& %s -Inbox %s -Stage %s -Snapshot %s -Attempt %s -Device %s "
                  "-Engine %s -Files %s; exit $LASTEXITCODE" % (
                      _win_quote(self.join(stage, '.publish.ps1')),
                      _win_quote(inbox), _win_quote(stage),
                      _win_quote(manifest['snapshot_id']),
                      _win_quote(manifest['attempt_id']),
                      _win_quote(manifest['device_id']),
                      _win_quote(engine_version),
                      _win_quote(' '.join(names))))
        return _powershell_remote(script)

    def cleanup_command(self, stage):
        return _powershell_remote(
            "Remove-Item -LiteralPath %s -Recurse -Force -ErrorAction SilentlyContinue; exit 0"
            % _win_quote(stage))

    def read_command(self, path):
        return _powershell_remote('[IO.File]::ReadAllText(%s)' % _win_quote(path))


_POSIX_READER = PosixAdapter(None)


def adapter_for(root, platform, publisher_script=None, package_root=None,
                jq_bin=None):
    """The commit adapter for one device, with its script under ROOT."""
    root = Path(root)
    if platform == 'windows':
        script = publisher_script or str(root / 'platform' / 'windows' /
                                         'publish-device-v11.ps1')
        return WindowsAdapter(script, package_root)
    script = publisher_script or str(root / 'platform' / 'posix' /
                                     'publish-device-v11.sh')
    return PosixAdapter(script, jq_bin=jq_bin)


def publish_bundle(transport, build_dir, inbox, state_dir, publisher_script,
                   manifest, files=BUNDLE_FILES,
                   out_dir=None, engine_version=None, adapter=None):
    """Upload and commit one already-built bundle. Returns the attempt id.

    When OUT_DIR is given, the pending delivery is persisted there *before* the
    commit command is sent and cleared only once a
    terminal receipt has been read: after PUBLISH-OK the
    record stays as ``published-awaiting-receipt`` so a new attempt can never
    overtake an accepted-but-unapplied bundle.

    ENGINE_VERSION is an explicit argument. It is never taken
    from ``os.environ``, so two devices published by the same process can never
    share one engine value.

    The private stage is removed only on explicit proof that
    the remote commit never began (a failure before the command was sent, or a
    bounded PUBLISH-ERROR instead of a commit). Once the command was sent the
    stage stays, even when the transport itself raises.

    The device's jq is the configured absolute path of the
    device entry. It is proven executable with one read-only remote probe before
    the stage exists, and handed to the commit script as ``--jq``; a missing or
    relative value is ``jq-missing`` and no remote state is created.
    """
    attempt = manifest['attempt_id']
    # The formal set is exactly four unique members: never upload a subset,
    # a duplicate, or an extra name.
    names = tuple(files)
    if len(names) != len(set(names)) or set(names) != set(BUNDLE_FILES):
        raise PublishFailure('invalid-manifest')
    if not isinstance(engine_version, str) or not engine_version:
        raise PublishFailure('invalid-input')
    # The controller does not read the device's state directory
    # and does not decide the flush mode. The device reads its own fixed
    # <state>/sync-mode and fails closed; a controller-side environment value
    # has no path into that decision.
    # The default adapter exists for direct library/CLI use without a device
    # entry: the jq path then comes from the caller's environment as an absolute
    # path (never a bare name). Everything that publishes from an inventory
    # passes an adapter built from the device entry's ``paths.jq``.
    adapter = adapter or PosixAdapter(publisher_script,
                                      jq_bin=os.environ.get('V11_REMOTE_JQ'))

    # The device's jq must exist and be executable *before* a
    # stage is created, so a device without its configured jq fails as an
    # explicit ``jq-missing`` and leaves no private stage behind. The probe is
    # read-only and uses the same absolute path the commit will use.
    probe = getattr(adapter, 'jq_probe_command', None)
    if probe is not None:
        try:
            probed = transport.ssh(probe())
        except Exception:
            raise PublishFailure('jq-missing')
        if probed.returncode != 0:
            raise PublishFailure('jq-missing')
    stage = adapter.stage_path(inbox, attempt)
    # 1. private stage (0700); exists => fail.
    create = adapter.create_stage_command(stage)
    result = transport.ssh(create)
    if result.returncode != 0:
        raise PublishFailure('publish-failed')
    inflight = None
    commit_started = False
    # Set only when the device *itself* proved the commit never began by
    # printing a bounded PUBLISH-ERROR token instead of committing.
    commit_absent = False
    if out_dir is not None:
        inflight = {
            'schema': 1,
            'device_id': manifest['device_id'],
            'attempt': attempt,
            'snapshot_id': manifest['snapshot_id'],
            'bundle_digest': manifest['bundle_digest'],
            'status': 'committing',
            'evidence': stage,
            'state_dir': state_dir,
            'recorded_at': _now(),
        }
    try:
        # 2. upload the four files, the draft manifest and the commit script.
        uploads = adapter.upload_plan(stage, build_dir, names)
        for local, remote in uploads:
            if transport.scp(local, remote).returncode != 0:
                raise PublishFailure('publish-failed')
        # 3. device-side commit. The flush mode is *not* passed: the device
        #    reads its own configuration file, so a controller-side environment
        #    value can never override the device's decision.
        command = adapter.commit_command(stage, inbox, manifest, engine_version, names)
        # The pending delivery is durable *before* the commit
        # starts. Every later call for this device settles or observes it first.
        if inflight is not None:
            write_inflight(out_dir, manifest['device_id'], inflight)
        commit_started = True
        result = transport.ssh(command)
        if getattr(result, 'timed_out', False):
            # A command that was established but never answered is *not* an
            # outcome: the marker may or may not be in place, so this keeps
            # falling through to committed-unknown below.
            _log('commit-timeout attempt=%s seconds=%.1f'
                 % (attempt, getattr(transport, 'command_timeout',
                                     SSH_COMMAND_TIMEOUT)))
        out = (result.stdout or b'').decode('utf-8', 'replace')
        err = (result.stderr or b'').decode('utf-8', 'replace')
        combined = out + err
        # Success is the only positive proof of delivery - and it is *not* the
        # end of the attempt. The barrier stays until the
        # device's terminal receipt is read, so a new attempt cannot overtake
        # an accepted but not yet applied bundle.
        if ('PUBLISH-OK:' + attempt) in out:
            if inflight is not None:
                inflight['status'] = 'published-awaiting-receipt'
                inflight['recorded_at'] = _now()
                write_inflight(out_dir, manifest['device_id'], inflight)
            return attempt
        # The device explicitly says the marker is in place but unproven.
        if re.search(r'PUBLISH-COMMITTED-UNKNOWN:(\S+)', combined):
            if inflight is not None:
                inflight['status'] = COMMITTED_UNKNOWN_TOKEN
                inflight['recorded_at'] = _now()
                write_inflight(out_dir, manifest['device_id'], inflight)
            raise PublishCommittedUnknown(attempt)
        # An explicit pre-commit token (hash/set/identity validation, a failed
        # move before the marker) is a definite, safe failure.
        token = find_publish_error(combined)
        if token is not None:
            commit_absent = True
            if out_dir is not None:
                clear_inflight(out_dir, manifest['device_id'])
            raise PublishFailure(token)
        # Empty output, a dropped connection, a timeout, or a non-zero status
        # with no token: the remote commit was *started* and its outcome is
        # unknown. The marker may already be in place, so this is never a
        # delivery failure - report committed-unknown, keep the stage and the
        # pending record as evidence and keep observing this attempt.
        if inflight is not None:
            inflight['status'] = COMMITTED_UNKNOWN_TOKEN
            inflight['recorded_at'] = _now()
            write_inflight(out_dir, manifest['device_id'], inflight)
        raise PublishCommittedUnknown(attempt)
    except PublishCommittedUnknown:
        raise
    except Exception:
        # The stage is deleted only on explicit proof that the
        # remote commit never began - either the failure happened before the
        # commit command was sent, or the device printed a bounded
        # PUBLISH-ERROR token instead of committing. A transport exception, an
        # empty output or a dropped connection *after* the commit started may
        # have left bundle.json in place, so the stage and the barrier stay as
        # evidence and this attempt keeps blocking new ones.
        if commit_absent or not commit_started:
            if not commit_started and out_dir is not None:
                clear_inflight(out_dir, manifest['device_id'])
            try:
                transport.ssh(adapter.cleanup_command(stage))
            except Exception:
                # A removal that fails leaves the private stage behind; that is
                # harmless and must not mask the original failure.
                pass
            raise
        if inflight is not None:
            inflight['status'] = COMMITTED_UNKNOWN_TOKEN
            inflight['recorded_at'] = _now()
            try:
                write_inflight(out_dir, manifest['device_id'], inflight)
            except PublishFailure:
                # The barrier already on disk (status ``committing``) blocks a
                # new attempt just the same; keep it rather than lose evidence.
                pass
        raise PublishCommittedUnknown(attempt)


def observe_receipt(transport, state_dir, pending, deadline, adapter=None,
                    poll_min=None, poll_max=None, poll_jitter=None, rand=None):
    """Poll the device receipt until one *settles* PENDING, or the deadline.

    This is the same validation the durable settlement uses -
    ``probe_receipt`` accepts a receipt only when ``receipt_settles`` holds
    (schema 1, terminal result, matching attempt/device/snapshot/bundle_digest,
    and a ``failed`` reason inside the device contract's enumeration). A file
    that merely *looks* like a receipt - wrong digest, a non-terminal or
    free-form result, a missing field - is not a result at all: polling
    continues and the caller keeps the barrier, exactly as it does for a
    receipt that has not been written yet.

    The gap between probes starts at ``poll_min`` and doubles up to
    ``poll_max``, with bounded jitter; the total budget (``deadline``) is
    unchanged and a settling receipt stops the loop immediately.
    """
    index = 0
    while True:
        if time.monotonic() >= deadline:
            return None
        receipt = probe_receipt(transport, state_dir, pending, adapter)
        if receipt is not None:
            return receipt
        _poll_pause(index, deadline, pending, poll_min, poll_max, poll_jitter, rand)
        index += 1


def delivery_record(device_id, snapshot_id, attempt, publish_status,
                    apply_status='unknown', result=None, error=None,
                    bundle_digest=None, comparison=None):
    record = {
        'schema': 1,
        'device_id': device_id,
        'snapshot_id': snapshot_id,
        'attempt': attempt,
        'bundle_digest': bundle_digest,
        'publish_status': publish_status,
        'apply_status': apply_status,
        'result': result,
        'error': error,
        'recorded_at': _now(),
    }
    if comparison is not None:
        record['comparison'] = comparison
    return record


def save_record(out_dir, record):
    out = Path(out_dir)
    out.mkdir(parents=True, exist_ok=True)
    target = out / (record['device_id'] + '.json')
    tmp = out / ('.tmp-' + record['device_id'] + '-' + str(os.getpid()))
    tmp.write_text(json.dumps(record, separators=(',', ':'), sort_keys=True) + '\n',
                   encoding='utf-8')
    os.replace(tmp, target)


def publish_one(source, devices_path, device_id, inbox, state_dir, out_dir,
                engine_version, publisher_script, transport, wait=0.0,
                attempt=None, work=None, settle_wait=0.0, adapter=None,
                relay_profiles=None, poll_min=None, poll_max=None,
                poll_jitter=None):
    """Build + publish + observe one device. Returns the delivery record.

    An unresolved delivery for this device is settled by
    observation first. If it cannot be settled, no new attempt id is generated
    and nothing is sent - ``PublishInFlight`` is raised (token
    ``redelivery-blocked``). The record lives under OUT_DIR, so this holds
    across a process restart as well.

    The whole check -> persist -> commit -> settle sequence
    runs under one per-device kernel lock, so two controller processes can
    never mint two attempts for the same device. A concurrent publisher gets
    ``device-busy`` and touches nothing.

    The output chain - ``out_dir`` and ``out_dir/_inflight`` -
    is created and flushed *before* the lock is taken, because the lock may no
    longer create its own directory. On the very first publish the two levels
    would otherwise exist only in the page cache when the inflight barrier is
    written, so a power cut could lose the barrier itself.

    ``out_dir`` must be an absolute path. A relative path would be
    resolved against whatever cwd the process happens to have, so the durable
    chain and the barrier could land somewhere unrelated to the caller's intent.
    It is refused before anything is created or sent (token ``out-not-absolute``).
    """
    if not os.path.isabs(str(out_dir)):
        raise PublishFailure('out-not-absolute')
    try:
        _ensure_dir_chain_durable(Path(out_dir))
        _ensure_dir_chain_durable(inflight_dir(out_dir))
    except OSError:
        # No attempt exists yet, so there is no record to settle: the publish
        # fails before the lock and before any transport call.
        raise PublishFailure('inflight-write-failed')
    with device_lock(out_dir, device_id):
        pending = read_inflight(out_dir, device_id)
        if pending is not None:
            if pending.get('status') == 'unreadable':
                raise PublishInFlight('', pending.get('evidence'))
            if settle_inflight(transport, out_dir, state_dir, device_id, pending,
                               wait=settle_wait, adapter=adapter,
                               poll_min=poll_min, poll_max=poll_max,
                               poll_jitter=poll_jitter) is None:
                raise PublishInFlight(str(pending.get('attempt') or ''),
                                      pending.get('evidence'))
        document = load_devices(devices_path)
        entry = select_device(document, device_id)
        if attempt is None:
            attempt = str(uuid.uuid4())
        if not ATTEMPT_RE.match(attempt):
            raise PublishFailure('invalid-attempt')
        owns_work = work is None
        work = work or tempfile.mkdtemp(prefix='v11-publish-',
                                        dir=os.environ.get('V11_TMPDIR') or None)
        build_dir = Path(work) / 'bundle'
        try:
            manifest = build_device_bundle(source, entry, engine_version, attempt,
                                           build_dir,
                                           relay_profiles=relay_profiles)
            publish_status = 'published'
            publish_error = None
            try:
                publish_bundle(transport, build_dir, inbox, state_dir,
                               publisher_script, manifest, out_dir=out_dir,
                               engine_version=engine_version, adapter=adapter)
            except PublishCommittedUnknown:
                # Not a delivery failure: the marker exists, so keep observing.
                publish_status = COMMITTED_UNKNOWN_TOKEN
                publish_error = COMMITTED_UNKNOWN_TOKEN
            except PublishFailure as failure:
                record = delivery_record(device_id, manifest['snapshot_id'], attempt,
                                         'failed', 'unknown', error=failure.token,
                                         bundle_digest=manifest['bundle_digest'])
                save_record(out_dir, record)
                return record
            receipt = None
            if wait > 0:
                # The first-round observation uses the same
                # validated receipt check as the durable settlement, with the
                # bundle digest of the manifest this attempt actually published.
                pending = {
                    'schema': 1,
                    'device_id': device_id,
                    'attempt': attempt,
                    'snapshot_id': manifest['snapshot_id'],
                    'bundle_digest': manifest['bundle_digest'],
                    'status': 'published-awaiting-receipt',
                    'state_dir': str(state_dir),
                }
                receipt = observe_receipt(transport, state_dir, pending,
                                          time.monotonic() + wait, adapter=adapter,
                                          poll_min=poll_min, poll_max=poll_max,
                                          poll_jitter=poll_jitter)
                if receipt is not None:
                    # Settle durably *before* reporting the result: the record
                    # and the barrier change together, so a later round sees
                    # either both or the barrier (never a claim without proof).
                    settle_with_receipt(out_dir, device_id, pending, receipt)
            if receipt is None:
                record = delivery_record(device_id, manifest['snapshot_id'], attempt,
                                         publish_status, 'unknown',
                                         error=publish_error,
                                         bundle_digest=manifest['bundle_digest'])
            else:
                record = delivery_record(device_id, manifest['snapshot_id'], attempt,
                                         publish_status, receipt.get('result') or 'unknown',
                                         result=receipt.get('result'),
                                         comparison=receipt.get('comparison'),
                                         error=receipt.get('error') or publish_error,
                                         bundle_digest=manifest['bundle_digest'])
            save_record(out_dir, record)
            return record
        finally:
            if owns_work:
                shutil.rmtree(str(work), ignore_errors=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Publish one v1.1 bundle to one device.')
    parser.add_argument('--bundle', required=True)
    parser.add_argument('--devices', required=True)
    parser.add_argument('--device', required=True)
    parser.add_argument('--inbox', required=True)
    parser.add_argument('--state', required=True)
    parser.add_argument('--out', required=True)
    parser.add_argument('--engine-version', required=True)
    parser.add_argument('--publisher-script', required=True)
    parser.add_argument('--attempt')
    parser.add_argument('--wait', type=float, default=0.0)
    parser.add_argument('--settle-wait', type=float, default=0.0)
    parser.add_argument('--host', default='localhost')
    parser.add_argument('--user', default='root')
    parser.add_argument('--port', default='22')
    parser.add_argument('--key', default='')
    parser.add_argument('--package-root', default='',
                        help='device package root (required for --platform windows)')
    parser.add_argument('--jq', default=os.environ.get('V11_REMOTE_JQ', ''),
                        help='absolute jq path on the device (POSIX; never a PATH name)')
    parser.add_argument('--privilege', choices=('none', 'sudo', 'su'), default='none',
                        help='elevate the remote commit (POSIX only)')
    parser.add_argument('--platform', choices=('posix', 'windows'), default='posix')
    parser.add_argument('--ssh', default=os.environ.get('V11_SSH_BIN', 'ssh'))
    parser.add_argument('--scp', default=os.environ.get('V11_SCP_BIN', 'scp'))
    args = parser.parse_args(argv)
    os.umask(0o077)
    if not os.path.isabs(args.out):
        # Refuse a relative --out at startup, before anything exists.
        print('publish: out-not-absolute', file=sys.stderr)
        return 1
    transport = Transport(ssh_bin=args.ssh, scp_bin=args.scp, host=args.host,
                          user=args.user, port=args.port, key=args.key)
    if args.platform == 'windows':
        if not args.package_root:
            print('publish: invalid-input (--package-root is required for windows)',
                  file=sys.stderr)
            return 1
        adapter = WindowsAdapter(args.publisher_script, args.package_root)
    else:
        adapter = PosixAdapter(args.publisher_script, jq_bin=args.jq,
                               privilege=None if args.privilege == 'none' else args.privilege,
                               owner=args.user)
    try:
        record = publish_one(args.bundle, args.devices, args.device, args.inbox,
                             args.state, args.out, args.engine_version,
                             args.publisher_script, transport, wait=args.wait,
                             attempt=args.attempt,
                             settle_wait=args.settle_wait, adapter=adapter)
    except PublishInFlight as blocked:
        print('publish: %s attempt=%s' % (blocked.token, blocked.attempt or '-'),
              file=sys.stderr)
        return 3
    except PublishDeviceBusy as busy:
        print('publish: %s device=%s' % (busy.token, busy.device_id),
              file=sys.stderr)
        return 4
    except PublishFailure as failure:
        print('publish: %s' % failure.token, file=sys.stderr)
        return 1
    print(json.dumps(record, sort_keys=True))
    return 0


if __name__ == '__main__':
    sys.exit(main())
