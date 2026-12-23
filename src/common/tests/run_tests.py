#!/usr/bin/env python3
"""Stage-A test driver for the v1.1 contract core.

Every test runs in its own sandbox under /tmp/opencode/v11-a-tests/<name>
(set V11_TEST_BASE to move it) and
prints one PASS/FAIL line per assertion. No device, service, or system path is
touched: the transport, platform hooks and "service" are local fakes.

Run:  python3 -B src/common/tests/run_tests.py [--only SUBSTRING]
"""
import argparse
import hashlib
import json
import os
import shlex
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
COMMON = HERE.parent
APPLY = COMMON / 'core' / 'apply-v11.sh'
HOOKS = HERE / 'fake_hooks.sh'
FAKE_SSH = HERE / 'fake_ssh.sh'
FAKE_SCP = HERE / 'fake_scp.sh'
DISTRIBUTOR = COMMON.parent / 'distributor'
PUBLISHER = DISTRIBUTOR / 'platform' / 'posix' / 'publish-device-v11.sh'
# The device-side commit takes an absolute jq path (device entry paths.jq), never
# a name resolved through PATH; the fake transport executes it locally.
DEVICE_JQ = shutil.which('jq') or '/usr/bin/jq'
LIBV11 = DISTRIBUTOR / 'lib' / 'v11'
BASE = Path(os.environ.get('V11_TEST_BASE', '/tmp/opencode/v11-a-tests'))

sys.path.insert(0, str(LIBV11))
import publish  # noqa: E402

# The remote commit takes an absolute jq path, never a PATH name: point it at
# the host jq the fake transport will execute locally.
os.environ['V11_REMOTE_JQ'] = shutil.which('jq') or '/usr/bin/jq'
os.environ['V11_ENGINE_VERSION'] = 'eng1'

PASS = 0
FAIL = 0
FAILURES = []
SUITE = ''


def att(seed):
    """A valid lowercase UUIDv4 attempt id derived deterministically from seed.

    The contract accepts exactly one attempt format , so every
    fixture must use it; a label like 'aaaa-1' is now refused at every layer.
    """
    digest = hashlib.sha256(str(seed).encode()).hexdigest()
    return '%s-%s-4%s-%s%s-%s' % (
        digest[0:8], digest[8:12], digest[13:16],
        '89ab'[int(digest[16], 16) % 4], digest[17:20], digest[20:32])


class Case:
    def __init__(self, name):
        self.name = name
        self.root = BASE / name
        if self.root.exists():
            shutil.rmtree(self.root)
        for sub in ('inbox', 'state', 'out'):
            (self.root / sub).mkdir(parents=True)
        (self.root / 'base.json').write_text('{"schema_version":1,"listen":"127.0.0.1"}\n')
        (self.root / 'params').write_bytes(
            b'platform=linux\x00port=1080\x00')
        self.device = 'dev1'

    # -- assertions -----------------------------------------------------
    def check(self, label, condition, detail=''):
        global PASS, FAIL
        full = '%s/%s' % (SUITE, label)
        if condition:
            PASS += 1
            print('PASS %s' % full)
        else:
            FAIL += 1
            FAILURES.append(full)
            print('FAIL %s  %s' % (full, detail))

    # -- fixtures -------------------------------------------------------
    def source(self, version=2, snap_hash=None, rules=None, name='src',
               nodes=None):
        src = self.root / name
        src.mkdir(exist_ok=True)
        snap_hash = snap_hash or ('%012x' % version)
        if nodes is None:
            # One candidate node whose address follows the version: a new
            # version is a different joint path (the device measures and
            # compares it against the active generation), while a redelivery
            # of the same snapshot keeps the identical paths.
            nodes = [{
                'tag': 'n1', 'source_id': 's1', 'digest': '0' * 64,
                'retained': True,
                'outbound': {
                    'tag': 'n1', 'protocol': 'vless',
                    'settings': {'vnext': [{
                        'address': '192.0.2.%d' % version, 'port': 443,
                        'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                   'encryption': 'none'}]}]},
                    'streamSettings': {'network': 'tcp'}}}]
        snapshot = {
            'schema_version': 1,
            'snapshot_id': 'v%d-%s' % (version, snap_hash),
            'version': version,
            'content_hash': snap_hash,
            'generated_at': '2026-11-30T00:00:00Z',
            'nodes': nodes,
        }
        (src / 'snapshot.json').write_text(json.dumps(snapshot, separators=(',', ':')) + '\n')
        if rules is None:
            rules = json.dumps({
                'schema_version': 1,
                'default_pool': {'name': 'auto', 'take': 1},
                'pools': [],
            }, separators=(',', ':')).encode()
        (src / 'rules.json').write_bytes(rules + b'\n')
        (src / 'run.json').write_text(json.dumps(
            {'version': version, 'total_nodes': len(nodes), 'batches': 0,
             'selected_nodes': len(nodes)},
            separators=(',', ':')) + '\n')
        return src

    def inventory(self, device=None, name='devices.json'):
        device = device or self.device
        entry = {
            'id': device, 'platform': 'linux', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'localhost'},
            'commands': {'apply': 'apply'},
            'paths': {'config': str(self.root / 'x/config.json'),
                      'state': str(self.root / 'state'),
                      'package': str(self.root / 'x')},
            'health_port': 1080,
        }
        path = self.root / name
        path.write_text(json.dumps({'schema_version': 1, 'devices': [entry]},
                                   separators=(',', ':')) + '\n')
        return path

    def publish(self, src, attempt, wait=0, device=None):
        transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                      host='localhost', user='root', port='22',
                                      env=dict(os.environ))
        return publish.publish_one(str(src), str(self.inventory(device)),
                                   device or self.device, str(self.root / 'inbox'),
                                   str(self.root / 'state'), str(self.root / 'out'),
                                   'eng1', str(PUBLISHER), transport,
                                   wait=wait, attempt=attempt)

    def publish_auto(self, src, wait=0, device=None):
        """Like publish() but lets the controller generate the attempt id."""
        transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                      host='localhost', user='root', port='22',
                                      env=dict(os.environ))
        return publish.publish_one(str(src), str(self.inventory(device)),
                                   device or self.device, str(self.root / 'inbox'),
                                   str(self.root / 'state'), str(self.root / 'out'),
                                   'eng1', str(PUBLISHER), transport,
                                   wait=wait, attempt=None)

    def publish_at(self, src, attempt, inbox, state, out=None, wait=0):
        transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                      host='localhost', user='root', port='22',
                                      env=dict(os.environ))
        return publish.publish_one(str(src), str(self.inventory()), self.device,
                                   str(inbox), str(state),
                                   str(out if out is not None else self.root / 'out'),
                                   'eng1', str(PUBLISHER), transport,
                                   wait=wait, attempt=attempt)

    # -- execution ------------------------------------------------------
    def apply(self, extra=None, mode=None, timeout=60, state=None, inbox=None,
              base=None, params=None, hooks=None):
        env = dict(os.environ)
        env.pop('PM_FAIL_AT', None)
        for key in ('FAKE_RESTART', 'FAKE_VERIFY', 'FAKE_STOP',
                    'FAKE_MATERIALIZE', 'FAKE_FAIL_ATTEMPT', 'FAKE_MATERIALIZE_LOG'):
            env.pop(key, None)
        if extra:
            env.update({k: str(v) for k, v in extra.items()})
        cmd = ['sh', str(APPLY),
               '--state', str(state or self.root / 'state'),
               '--inbox', str(inbox or self.root / 'inbox'), '--device', self.device,
               '--platform', 'linux', '--engine-version', 'eng1',
               '--base', str(base or self.root / 'base.json'),
               '--params', str(params or self.root / 'params'),
               '--hooks', str(hooks or HOOKS)]
        if mode:
            cmd.append(mode)
        result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                env=env, timeout=timeout)
        return result

    def apply_env(self, extra, timeout=60, hooks=None):
        """Same as apply() but with a raw environment (no PM_FAIL_AT scrubbing)."""
        env = dict(os.environ)
        env.update({k: str(v) for k, v in extra.items()})
        cmd = ['sh', str(APPLY), '--state', str(self.root / 'state'),
               '--inbox', str(self.root / 'inbox'), '--device', self.device,
               '--platform', 'linux', '--engine-version', 'eng1',
               '--base', str(self.root / 'base.json'),
               '--params', str(self.root / 'params'),
               '--hooks', str(hooks or HOOKS)]
        return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=env, timeout=timeout)

    def apply_popen(self, extra=None):
        """Start one apply without waiting (for real-overlap tests)."""
        env = dict(os.environ)
        env.pop('PM_FAIL_AT', None)
        if extra:
            env.update({k: str(v) for k, v in extra.items()})
        cmd = ['sh', str(APPLY), '--state', str(self.root / 'state'),
               '--inbox', str(self.root / 'inbox'), '--device', self.device,
               '--platform', 'linux', '--engine-version', 'eng1',
               '--base', str(self.root / 'base.json'),
               '--params', str(self.root / 'params'), '--hooks', str(HOOKS)]
        return subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, env=env)

    def reader(self, command, env=None, timeout=30):
        e = dict(os.environ)
        if env:
            e.update(env)
        return subprocess.run(['sh', '-c', command], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=e, timeout=timeout)

    # -- state accessors ------------------------------------------------
    def state_json(self, name):
        path = self.root / 'state' / name
        if not path.exists():
            return None
        try:
            return json.loads(path.read_text())
        except ValueError:
            return None

    def state_text(self, name):
        path = self.root / 'state' / name
        return path.read_text().strip() if path.exists() else None

    def exists(self, rel):
        return (self.root / rel).exists()

    def receipts(self):
        folder = self.root / 'state' / 'receipts'
        return sorted(p.name for p in folder.glob('*.json')) if folder.exists() else []

    def receipt(self, attempt):
        path = self.root / 'state' / 'receipts' / (attempt + '.json')
        return json.loads(path.read_text()) if path.exists() else None

    # -- state manipulation ---------------------------------------------
    def write_json(self, rel, obj):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(obj, separators=(',', ':')) + '\n')

    def make_generation(self, gen, attempt='old', snapshot='v1-000000000001'):
        folder = self.root / 'state' / 'generations' / gen
        folder.mkdir(parents=True, exist_ok=True)
        (folder / 'config.json').write_text('{"gen":"%s"}\n' % gen)
        os.chmod(folder / 'config.json', 0o400)
        config_sha = hashlib.sha256((folder / 'config.json').read_bytes()).hexdigest()
        (folder / 'meta.json').write_text(json.dumps(
            {'schema': 1, 'gen': gen, 'attempt': attempt, 'device_id': 'dev1',
             'snapshot_id': snapshot, 'config_sha256': config_sha,
             'bundle_digest': 'sha256:' + 'a' * 64,
             'local_inputs_digest': 'sha256:' + 'b' * 64},
            separators=(',', ':')) + '\n')
        return folder


def sandbox(name):
    return Case(name)


def claimed_fixture(case, attempt, version=1, gen='0123456789abcdef',
                    local=None, device=None):
    """A *provable* leftover claimed bundle.

    a cleanup may only rely on evidence that proves all six
    identity fields. This builds the real bundle bytes (so the bundle digest can
    be recomputed), a claim record carrying attempt/device/snapshot/gen/bundle/
    local, and returns (manifest, local_digest).
    """
    src = case.source(version=version)
    (case.root / 'state').mkdir(exist_ok=True)
    entry = publish.select_device(
        publish.load_devices(str(case.inventory(device))), device or case.device)
    dest = case.root / 'inbox' / ('claimed-' + attempt)
    manifest = publish.build_device_bundle(src, entry, 'eng1', attempt, dest)
    local = local or ('sha256:' + 'b' * 64)
    case.write_json('state/claim.json', {
        'schema': 1,
        'attempt': attempt,
        'snapshot_id': manifest['snapshot_id'],
        'dir': str(case.root / 'inbox' /
                   ('bundle-%s-%s' % (manifest['snapshot_id'], attempt))),
        'device_id': device or case.device,
        'gen': gen,
        'bundle_digest': manifest['bundle_digest'],
        'local_inputs_digest': local,
        'pid': 1,
        'boot_id': '00000000-0000-0000-0000-000000000000',
        'at': '2026-11-30T00:00:00Z',
    })
    return manifest, local


def pending_fixture(case, attempt, stage, gen_old, gen_new, version=2, local=None):
    """A real interrupted transaction scene: pending + claim + claimed bundle.

    a pending record is always preceded by its claim record
    and its claimed directory, and recovery cross-checks all three. Writing
    only pending.json (as the earlier fixtures did) describes a scene a real
    transaction cannot produce; recovery must freeze on it, so the fixtures now
    build the whole scene.
    """
    manifest, local = claimed_fixture(case, attempt, version=version, gen=gen_new,
                                      local=local)
    case.write_json('state/pending.json', {
        'schema': 1, 'attempt': attempt, 'stage': stage, 'device_id': case.device,
        'snapshot_id': manifest['snapshot_id'], 'version': version,
        'gen_old': gen_old or None, 'gen_new': gen_new,
        'bundle_digest': manifest['bundle_digest'],
        'local_inputs_digest': local})
    return manifest, local


def tree_snapshot(root):
    """Every path under ROOT with its kind, mode and content hash.

    Used to prove "strictly zero writes": the frozen path must leave the tree
    byte-for-byte identical, not merely "no record we happen to know about".
    """
    root = Path(root)
    entries = {}
    for path in sorted(root.rglob('*')):
        rel = str(path.relative_to(root))
        info = path.lstat()
        if path.is_symlink():
            entries[rel] = ('link', os.readlink(str(path)))
        elif path.is_dir():
            entries[rel] = ('dir', info.st_mode & 0o777)
        elif path.is_file():
            entries[rel] = ('file', info.st_mode & 0o777,
                            hashlib.sha256(path.read_bytes()).hexdigest())
        else:
            entries[rel] = ('special', info.st_mode & 0o777)
    return entries


def kick_fifo(path):
    """Release a FIFO gate without blocking: a gate whose holder already died
    has no reader, and a plain open(..., 'w') would hang the suite forever."""
    try:
        descriptor = os.open(str(path), os.O_WRONLY | os.O_NONBLOCK)
    except OSError:
        return False
    try:
        os.write(descriptor, b'go\n')
    finally:
        os.close(descriptor)
    return True


def wait_for(path, timeout=15.0):
    """Poll until *path* exists. File-based synchronisation, never a fixed sleep."""
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if path.exists():
            return True
        time.sleep(0.01)
    return False


def mount_tmpfs(case, name, size='4m'):
    path = case.root / name
    path.mkdir(exist_ok=True)
    done = subprocess.run(['mount', '-t', 'tmpfs', '-o', 'size=' + size, 'tmpfs', str(path)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if done.returncode != 0:
        raise RuntimeError('tmpfs mount failed: %s' % done.stderr.decode().strip())
    return path


def umount(path):
    subprocess.run(['umount', str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def bind_ro(source, target):
    """Bind *source* over *target* and remount it read-only, checking every
    step: a silently writable mount would make a write-failure test pass for the
    wrong reason."""
    made = subprocess.run(['mount', '--bind', str(source), str(target)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if made.returncode != 0:
        raise RuntimeError('bind mount failed: %s' % made.stderr.decode())
    remount = subprocess.run(['mount', '-o', 'remount,ro,bind', str(target)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if remount.returncode != 0:
        umount(target)
        raise RuntimeError('remount ro failed: %s' % remount.stderr.decode())
    probe = target / '.write-probe-ro'
    try:
        probe.write_text('x')
        writable = True
    except OSError:
        writable = False
    if writable:
        probe.unlink()
        umount(target)
        raise RuntimeError('remount reported ok but %s is writable' % target)


def shell_quote(text):
    return shlex.quote(text)


RESTART_HOOKS = '''#!/bin/sh
# Test-only sibling of fake_hooks.sh: a platform_restart that records every
# call and can refuse the first N of them *before* touching a generation.
#
#   FAKE_RESTART_LOG        file: one generation directory per restart call
#   FAKE_RESTART_COUNT      file: how many calls have happened so far
#   FAKE_RESTART_FAILS      refuse (return FAKE_RESTART_FAIL_RC) the first N
#   FAKE_RESTART_FAIL_RC    exit code of a refused call (1 or 3), default 1
#
# A refusal deliberately leaves the generation untouched (no .running, no
# .pid), exactly like the shipped hook refusing on the data-plane gate: the
# test can then prove the engine did not restart the old generation either.
. "%(hooks)s"

platform_restart() { # GEN_DIR
    printf '%%s\\n' "$1" >> "$FAKE_RESTART_LOG"
    _rr_n=0
    if [ -f "$FAKE_RESTART_COUNT" ]; then
        _rr_n=$(sed -n 1p "$FAKE_RESTART_COUNT" 2>/dev/null) || _rr_n=0
    fi
    case $_rr_n in ''|*[!0-9]*) _rr_n=0 ;; esac
    _rr_n=$((_rr_n + 1))
    printf '%%s\\n' "$_rr_n" > "$FAKE_RESTART_COUNT"
    if [ "$_rr_n" -le "${FAKE_RESTART_FAILS:-0}" ]; then
        return "${FAKE_RESTART_FAIL_RC:-1}"
    fi
    [ -d "$1" ] || return 1
    : > "$1/.running" 2>/dev/null || return 1
    printf '%%s\\n' "$$" > "$1/.pid" 2>/dev/null || return 1
    return 0
}
'''


def restart_hooks(case):
    """Write (once per sandbox) the restart-recording hooks wrapper."""
    path = case.root / 'hooks-restart.sh'
    if not path.exists():
        path.write_text(RESTART_HOOKS % {'hooks': str(HOOKS)})
    return path


RESTART_CRASH_HOOKS = '''#!/bin/sh
# Test-only crash injection at the three windows of the switch. Hooks are
# sourced into the apply shell, so kill -9 $$ kills that process itself.
#
#   FAKE_CRASH_MODE   before-stop | after-stop | after-start
#   FAKE_OLD_DIR      the generation that was running before the attempt
#   FAKE_RESTART_LOG  file: one generation directory per restart call
. "%(hooks)s"

platform_restart() { # GEN_DIR
    printf '%%s\\n' "$1" >> "$FAKE_RESTART_LOG"
    case ${FAKE_CRASH_MODE:-} in
        before-stop)
            # The gate refuses after the pointer moved; nothing was signalled.
            kill -9 $$ ;;
        after-stop)
            # The old process is gone and the new one was never started.
            rm -f -- "$FAKE_OLD_DIR/.running" "$FAKE_OLD_DIR/.pid"
            kill -9 $$ ;;
        after-start)
            # The old process is gone and the new generation is running.
            rm -f -- "$FAKE_OLD_DIR/.running" "$FAKE_OLD_DIR/.pid"
            : > "$1/.running" 2>/dev/null || :
            printf '%%s\\n' "$$" > "$1/.pid" 2>/dev/null || :
            kill -9 $$ ;;
    esac
    return 1
}
'''


def restart_crash_hooks(case):
    """Write (once per sandbox) the crash-at-a-window hooks wrapper."""
    path = case.root / 'hooks-crash.sh'
    if not path.exists():
        path.write_text(RESTART_CRASH_HOOKS % {'hooks': str(HOOKS)})
    return path


# ------------------------------------------------------------------ digest
def test_digest(case):
    global SUITE
    SUITE = 'digest'
    out = case.reader('sh %s --selftest' % str(COMMON / 'contract' / 'digest.sh'))
    text = out.stdout.decode()
    case.check('selftest-exit', out.returncode == 0, text + out.stderr.decode())
    case.check('selftest-all-ok', 'FAIL' not in text and text.count('ok') >= 8, text)
    expected = {}
    for line in text.splitlines():
        if line.startswith('vector='):
            parts = dict(item.split('=', 1) for item in line.split() if '=' in item)
            expected[parts['vector']] = parts['expected']

    def stream(files, device, engine):
        data = bytearray()
        for name in sorted(files, key=lambda item: item.encode('utf-8')):
            body = files[name]
            data += name.encode() + b'\x00' + str(len(body)).encode() + b'\x00' + body + b'\x00'
        data += b'device=' + device.encode() + b'\x00' + b'engine=' + engine.encode() + b'\x00'
        return bytes(data)

    def local_inputs(raw, base, params, engine):
        return 'sha256:' + hashlib.sha256(
            raw + b'\x00' + hashlib.sha256(base).digest() + b'\x00' + params +
            b'\x00' + engine.encode() + b'\x00').hexdigest()

    def generation(raw, base, params, engine):
        return hashlib.sha256(raw + hashlib.sha256(base).hexdigest().encode() +
                              params + engine.encode()).hexdigest()[:16]

    v2 = {'z.json': b'x', 'naïve.json': b'y'}
    v2raw = hashlib.sha256(stream(v2, 'devA', 'eng1')).digest()
    base = b'base-config-body\n'
    params = b'inbound=1\x00port=1080\x00platform=linux\x00'
    params2 = b'inbound=1\x00port=1081\x00platform=linux\x00'
    case.check('empty', expected.get('empty-file') == hashlib.sha256(
        stream({'a.json': b''}, 'devA', 'eng1')).hexdigest())
    case.check('nonascii', expected.get('non-ascii-name') == hashlib.sha256(
        stream(v2, 'devA', 'eng1')).hexdigest())
    case.check('nul', expected.get('nul-content') == hashlib.sha256(
        stream({'n.json': b'a\x00b\x00c'}, 'devA', 'eng1')).hexdigest())
    case.check('local', expected.get('local-inputs') ==
               local_inputs(v2raw, base, params, 'eng1'))
    case.check('params', expected.get('params-change') ==
               local_inputs(v2raw, base, params2, 'eng1'))
    case.check('generation', expected.get('generation') ==
               generation(v2raw, base, params, 'eng1'))
    # device and engine change the digest
    case.check('device-change', hashlib.sha256(stream(v2, 'devA', 'eng1')).digest() !=
               hashlib.sha256(stream(v2, 'devB', 'eng1')).digest())
    case.check('engine-change', hashlib.sha256(stream(v2, 'devA', 'eng1')).digest() !=
               hashlib.sha256(stream(v2, 'devA', 'eng2')).digest())


# -------------------------------------------------------------------- lock
def test_lock(case):
    """One exclusive kernel flock; no stale lock, no reclaim path.
    One reserved descriptor carries it, and a capability distinction keeps
    "flock exists" apart from "flock really excludes"."""
    global SUITE
    SUITE = 'lock'
    lib = COMMON / 'contract' / 'lock.sh'
    state = case.root / 'state'
    state.mkdir(parents=True, exist_ok=True)
    lock = state / 'apply.lock'
    # The lock file is an install/init object (pm_state_ensure_lock); the
    # transaction never creates it, so a frozen run cannot grow one.
    lock.write_text('')

    def run(body, env=None, timeout=30):
        return case.reader('. %s; L=%s; %s' % (lib, shell_quote(str(lock)), body),
                           env=env, timeout=timeout)

    # A missing lock file is refused (76), never created by the transaction.
    missing = case.root / 'state' / 'absent.lock'
    out = run('pm_lock_run %s true; echo rc=$?' % shell_quote(str(missing)))
    case.check('missing-lock-76', out.stdout.strip().endswith(b'rc=76'),
               out.stdout.decode() + out.stderr.decode())
    case.check('missing-lock-not-created', not missing.exists())

    # A command runs under the lock and the lock is a regular file afterwards.
    out = run('pm_lock_run "$L" sh -c "echo entered"; echo rc=$?')
    words = out.stdout.decode().split()
    case.check('run-ok', 'entered' in words and 'rc=0' in words,
               out.stdout.decode() + out.stderr.decode())
    case.check('lock-is-file', lock.is_file() and not lock.is_symlink())

    # A live holder excludes a second process. The holder blocks in a shell
    # builtin (read) so the lock-holding process itself has no child that keeps
    # the descriptor - killing it is a faithful release test below.
    def start_holder(tag):
        fifo = case.root / ('holder-%s.fifo' % tag)
        os.mkfifo(fifo)
        mark = case.root / ('holder-%s.mark' % tag)
        script = ('. %s; L=%s; MARK=%s; FIFO=%s; '
                  'hold() { : > "$MARK"; read x < "$FIFO"; }; '
                  'pm_lock_run "$L" hold' %
                  (lib, shell_quote(str(lock)), shell_quote(str(mark)),
                   shell_quote(str(fifo))))
        proc = subprocess.Popen(['sh', '-c', script])
        return proc, fifo, mark

    proc, fifo, mark = start_holder('busy')
    case.check('holder-acquired', wait_for(mark))
    second = case.root / 'second-ran'
    out = run('pm_lock_run "$L" sh -c "touch %s"; echo rc=$?' % shell_quote(str(second)))
    case.check('busy-75', out.stdout.strip().endswith(b'rc=75'),
               out.stdout.decode() + out.stderr.decode())
    case.check('busy-command-skipped', not second.exists())
    kick_fifo(fifo)
    proc.wait(timeout=15)
    case.check('holder-exit-ok', proc.returncode == 0, 'rc=%s' % proc.returncode)
    out = run('pm_lock_run "$L" true; echo rc=$?')
    case.check('acquire-after-release', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode())

    # SIGKILL of the holder releases immediately (kernel semantics).
    proc, fifo, mark = start_holder('kill')
    case.check('kill-holder-acquired', wait_for(mark))
    proc.kill()
    proc.wait(timeout=15)
    killed = case.root / 'after-kill-ran'
    out = run('pm_lock_run "$L" sh -c "touch %s"; echo rc=$?' % shell_quote(str(killed)))
    case.check('acquire-after-kill', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode() + out.stderr.decode())
    case.check('after-kill-command-ran', killed.exists())

    # The caller's own descriptor 9 is never clobbered: an inherited
    # descriptor makes the call refuse, it does not silently take it over.
    out = run('exec 9>/dev/null; pm_lock_run "$L" true; echo rc=$?')
    case.check('caller-fd9-refused', out.stdout.strip().endswith(b'rc=76'),
               out.stdout.decode() + out.stderr.decode())

    # Capability is *proven*, not assumed.
    out = run('pm_lock_capability "$(dirname "$L")"; echo rc=$?')
    case.check('capability-real', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode() + out.stderr.decode())

    fake_none = case.root / 'fake-none'
    fake_none.mkdir()
    out = case.reader('. %s; PATH=%s; pm_lock_capability %s; echo rc=$?'
                      % (lib, shell_quote(str(fake_none)), shell_quote(str(state))))
    case.check('capability-no-flock', out.stdout.strip().endswith(b'rc=76'),
               out.stdout.decode() + out.stderr.decode())

    def fake_impl(name, body):
        folder = case.root / name
        folder.mkdir(exist_ok=True)
        (folder / 'flock').write_text('#!/bin/sh\n' + body)
        os.chmod(folder / 'flock', 0o755)
        body_call = ('. %s; PM_LOCK_FORCE_IMPL=flock; PATH=%s; '
                     'pm_lock_capability %s; echo rc=$?; '
                     'pm_lock_run "$L" true; echo run=$?' %
                     (lib, shell_quote(str(folder)), shell_quote(str(state))))
        return case.reader(body_call)

    out = fake_impl('fake-reject', 'echo "flock: invalid argument" >&2\nexit 1\n')
    case.check('capability-arg-rejected', out.stdout.decode().count('rc=76') == 1 and
               out.stdout.decode().count('run=76') == 1, out.stdout.decode())
    out = fake_impl('fake-io', 'echo "flock: Input/output error" >&2\nexit 1\n')
    case.check('capability-io-error', out.stdout.decode().count('rc=76') == 1,
               out.stdout.decode())
    out = fake_impl('fake-always', 'exit 0\n')
    case.check('capability-no-exclusion', out.stdout.decode().count('rc=76') == 1,
               out.stdout.decode())
    # A real contention answer on the transaction call is 75 (proven) - the
    # busy case above already proves it with the real implementation.

    # Deleting the lock file while it is held does not disturb the holder (the
    # lock lives on the open inode), but a *new* caller is now refused: the
    # init-time object is gone, and silently locking a fresh inode would let two
    # transactions run at once. the lock file is an
    # install/init object, never created by a transaction.
    proc, fifo, mark = start_holder('unlink')
    case.check('unlink-holder-acquired', wait_for(mark))
    lock.unlink()
    fresh = case.root / 'fresh-ran'
    out = run('pm_lock_run "$L" sh -c "touch %s"; echo rc=$?' % shell_quote(str(fresh)))
    case.check('new-refused-after-unlink', out.stdout.strip().endswith(b'rc=76'),
               out.stdout.decode() + out.stderr.decode())
    case.check('new-command-not-run', not fresh.exists())
    case.check('holder-unaffected-by-unlink', proc.poll() is None)
    kick_fifo(fifo)
    proc.wait(timeout=15)
    case.check('holder-exit-after-unlink-ok', proc.returncode == 0,
               'rc=%s' % proc.returncode)
    # The init step re-creates and verifies the object.
    out = run('. %s; pm_state_ensure_lock "$(dirname "$L")"; echo rc=$?'
              % (COMMON / 'contract' / 'state.sh'))
    case.check('ensure-lock-recreates', out.stdout.strip().endswith(b'rc=0') and
               lock.is_file(), out.stdout.decode())
    out = run('pm_lock_run "$L" true; echo rc=$?')
    case.check('lock-works-after-ensure', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode())

    # No working flock anywhere: fail closed, never run the transaction.
    nomark = case.root / 'no-flock-ran'
    done = subprocess.run(
        ['/bin/sh', '-c', '. %s; pm_lock_run %s sh -c "touch %s"; echo rc=$?' %
         (lib, shell_quote(str(lock)), shell_quote(str(nomark)))],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={'PATH': ''}, timeout=30)
    case.check('flock-unavailable-76', done.stdout.strip().endswith(b'rc=76'),
               done.stdout.decode() + done.stderr.decode())
    case.check('flock-unavailable-command-skipped', not nomark.exists())

    # A leftover directory at the lock path is refused, never used as a lock.
    d = state / 'dirlock'
    d.mkdir()
    out = case.reader('. %s; pm_lock_run %s true; echo rc=$?' %
                      (lib, shell_quote(str(d))))
    case.check('dir-lock-refused', out.stdout.strip().endswith(b'rc=76'),
               out.stdout.decode())


# ----------------------------------------------------------------- receipt
def test_receipt(case):
    global SUITE
    SUITE = 'receipt'
    folder = case.root / 'state' / 'receipts'
    folder.mkdir(parents=True, exist_ok=True)
    common = '. %s; . %s; . %s; STATE=%s; ' % (
        COMMON / 'contract' / 'state.sh', COMMON / 'contract' / 'digest.sh',
        COMMON / 'contract' / 'receipt.sh', case.root / 'state')
    digest = 'sha256:' + 'a' * 64
    a1, a2, a3, a4 = (att('receipt-1'), att('receipt-2'), att('receipt-3'),
                      att('receipt-4'))
    write = ('pm_receipt_write "$STATE" %s v1-aaaaaaaaaaaa dev1 %s "%s" '
             '0123456789abcdef %s "" verified; echo rc=$?')
    out = case.reader(common + (write % (a1, 'applied', '', digest)))
    case.check('write-ok', out.stdout.strip() == b'rc=0', out.stderr.decode())
    case.check('atomic-file', (folder / (a1 + '.json')).exists())
    case.check('validate', case.reader(common + 'pm_receipt_validate '
               '"$STATE/receipts/%s.json"; echo rc=$?' % a1).stdout.strip() == b'rc=0')
    case.check('bad-result',
               case.reader(common + (write % (a2, 'bogus', '', digest)))
               .stdout.strip() == b'rc=2')
    case.check('failed-needs-error',
               case.reader(common + (write % (a3, 'failed', '', digest)))
               .stdout.strip() == b'rc=2')
    case.check('failed-with-error',
               case.reader(common + (write % (a4, 'failed', 'conflict', digest)))
               .stdout.strip() == b'rc=0')
    case.check('two-files', len(list(folder.glob('*.json'))) == 2)
    # Attempts are lowercase UUIDv4 only ; anything else is
    # refused before a record is built.
    for label, bad in (('uppercase', a2.upper()), ('nil', '00000000-0000-0000-0000-000000000000'),
                       ('version1', '2f8c1d40-5f2b-1c7a-9e52-0d1f4b6a8c31'),
                       ('label', 'aaaa-1'), ('short', a2[:35])):
        done = case.reader(common + (write % (bad, 'applied', '', digest)))
        case.check('attempt-refused-%s' % label,
                   done.stdout.strip() == b'rc=2' and
                   not (folder / (bad + '.json')).exists(),
                   done.stdout.decode() + done.stderr.decode())
    # rebuild the index from receipts
    (case.root / 'state' / 'attempts.log').write_text('garbage\n')
    rebuild = '. %s; STATE=%s; pm_receipt_rebuild_log "$STATE"; echo rc=$?' % (
        COMMON / 'contract' / 'receipt.sh', case.root / 'state')
    case.check('rebuild', case.reader(rebuild).stdout.strip().endswith(b'rc=0'))
    log = (case.root / 'state' / 'attempts.log').read_text()
    case.check('rebuild-content', 'garbage' not in log and a1 in log and a4 in log)
    case.check('barrier',
               case.reader(common + 'pm_receipt_barrier "$STATE" %s failed conflict; '
                           'pm_receipt_barrier "$STATE" %s failed conflict; echo rc=$?'
                           % (a4, a4))
               .stdout.strip() == b'rc=0')
    case.check('barrier-idempotent',
               len(list((case.root / 'state' / 'barriers').glob(a4))) == 1)

    # declared_bundle_digest is written only on failed/invalid-bundle and is
    # validated exactly like bundle/local digests.
    declared = 'sha256:' + 'c' * 64
    a5 = att('receipt-declared')
    dwrite = ('pm_receipt_write "$STATE" %s v1-bbbbbbbbbbbb dev1 %s "%s" '
              '"" "" "" verify %s; echo rc=$?')
    out = case.reader(common + (dwrite % (a5, 'failed', 'invalid-bundle', declared)))
    case.check('declared-write', out.stdout.strip() == b'rc=0',
               out.stdout.decode() + out.stderr.decode())
    case.check('declared-validate', case.reader(
        common + 'pm_receipt_validate "$STATE/receipts/%s.json"; echo rc=$?' % a5)
        .stdout.strip() == b'rc=0')
    stored = json.loads((folder / (a5 + '.json')).read_text())
    case.check('declared-field', stored.get('declared_bundle_digest') == declared,
               str(stored))
    for label, result, err, bad in (
            ('declared-success', 'applied', '', declared),
            ('declared-other-error', 'failed', 'conflict', declared),
            ('declared-malformed', 'failed', 'invalid-bundle', 'sha256:nope')):
        a6 = att('receipt-declared-bad-' + label)
        out = case.reader(common + (dwrite % (a6, result, err, bad)))
        case.check(label + '/refused', out.stdout.strip() == b'rc=2' and
                   not (folder / (a6 + '.json')).exists(),
                   out.stdout.decode() + out.stderr.decode())


# ------------------------------------------------------------------- state
def test_state(case):
    global SUITE
    SUITE = 'state'
    libs = '; '.join('. %s' % (COMMON / 'contract' / l)
                     for l in ('digest.sh', 'lock.sh', 'receipt.sh', 'state.sh'))
    base = libs + '; STATE=%s; ' % (case.root / 'state')
    case.reader(base + 'pm_state_init "$STATE"; echo rc=$?')
    case.check('state-0700', os.stat(case.root / 'state').st_mode & 0o777 == 0o700)
    gen = '0123456789abcdef'
    (case.root / 'cfg').write_text('{"x":1}\n')
    (case.root / 'meta').write_text('{"gen":"%s"}\n' % gen)
    out = case.reader(base + 'pm_state_gen_create "$STATE" %s %s %s; echo rc=$?'
                      % (gen, case.root / 'cfg', case.root / 'meta'))
    case.check('gen-create', out.stdout.strip() == b'rc=0', out.stderr.decode())
    config = case.root / 'state' / 'generations' / gen / 'config.json'
    case.check('gen-config-0400', config.exists() and
               (os.stat(config).st_mode & 0o777) == 0o400)
    case.check('gen-meta', (case.root / 'state' / 'generations' / gen / 'meta.json').exists())
    out = case.reader(base + 'pm_state_set_active "$STATE" %s; pm_state_active "$STATE"' % gen)
    case.check('active-roundtrip', out.stdout.strip() == gen.encode())
    out = case.reader(base + 'pm_state_write_installed "$STATE" %s; pm_state_installed_gen "$STATE"' % gen)
    case.check('installed-roundtrip', out.stdout.strip() == gen.encode())
    out = case.reader(base + 'pm_state_clear_active "$STATE"; pm_state_active "$STATE"; echo done')
    case.check('active-clear', out.stdout.strip() == b'done')


# ------------------------------------------------------------------- apply
def first_install(case):
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    result = case.apply()
    case.check('exit-0', result.returncode == 0, result.stderr.decode())
    applied = case.state_json('applied.json')
    case.check('applied', applied and applied['result'] == 'applied')
    case.check('installed', case.state_json('installed') is not None)
    case.check('active-set', case.state_text('active') == applied['gen'])
    case.check('generation-exists', (case.root / 'state' / 'generations' /
                                     applied['gen'] / 'config.json').exists())
    case.check('receipt', case.receipt('aaaaaaaa-0000-4000-8000-000000000001') is not None)
    case.check('pending-gone', not case.exists('state/pending.json'))
    case.check('claim-gone', not case.exists('state/claim.json'))
    case.check('inbox-empty', not any((case.root / 'inbox').iterdir()))


def upgrade(case):
    first = case.source(version=2)
    case.publish(first, 'aaaaaaaa-0000-4000-8000-000000000001')
    case.apply()
    old_gen = case.state_text('active')
    nxt = case.source(version=3, snap_hash='%012x' % 3, name='src3')
    case.publish(nxt, 'bbbbbbbb-0000-4000-8000-000000000002')
    result = case.apply()
    case.check('upgrade-exit', result.returncode == 0, result.stderr.decode())
    applied = case.state_json('applied.json')
    case.check('version-3', applied['version'] == 3)
    case.check('gen-changed', applied['gen'] != old_gen)
    case.check('installed-kept-first-gen', case.state_json('installed')['gen'] == old_gen)
    case.check('last-good-equals-applied',
               case.state_json('last-good.json') == applied)


def skip_redelivery(case):
    src = case.source(version=3, snap_hash='%012x' % 3, name='src3')
    case.publish(src, 'ffffffff-0000-4000-8000-000000000009')
    result = case.apply()
    case.check('skip-exit', result.returncode == 0, result.stderr.decode())
    case.check('skip-result', b'skipped' in result.stdout)
    case.check('skip-receipt',
               case.receipt('ffffffff-0000-4000-8000-000000000009')['result'] == 'skipped')


def installed_backfill(case):
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    case.apply()
    (case.root / 'state' / 'installed').unlink()
    result = case.apply(mode='--reconcile-only')
    case.check('reconcile-exit', result.returncode == 0, result.stderr.decode())
    case.check('installed-backfilled', case.state_json('installed') is not None)


def test_first_install(case):
    global SUITE
    SUITE = 'install'
    first_install(case)
    upgrade(case)
    skip_redelivery(case)
    installed_backfill(case)


# ------------------------------------------------------------------ dedupe
def test_dedupe(case):
    global SUITE
    SUITE = 'dedupe'
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    case.apply()
    before = case.state_text('active')
    # same snapshot id, different bytes -> conflict
    tampered = case.source(version=2, snap_hash='%012x' % 2, name='src2b',
                           rules=b'{"schema_version":1,"x":1}')
    case.publish(tampered, 'cccccccc-0000-4000-8000-000000000003')
    result = case.apply()
    case.check('conflict-exit', result.returncode == 1, result.stdout.decode())
    case.check('conflict-receipt', case.receipt(
        'cccccccc-0000-4000-8000-000000000003')['error'] == 'conflict')
    case.check('conflict-barrier', case.exists(
        'state/barriers/cccccccc-0000-4000-8000-000000000003'))
    case.check('conflict-quarantine', case.exists(
        'state/quarantine/cccccccc-0000-4000-8000-000000000003'))
    case.check('active-unchanged', case.state_text('active') == before)
    # lower version -> version-regression
    low = case.source(version=1, snap_hash='%012x' % 1, name='src1')
    case.publish(low, 'dddddddd-0000-4000-8000-000000000004')
    result = case.apply()
    case.check('regression-exit', result.returncode == 1)
    case.check('regression-token', case.receipt(
        'dddddddd-0000-4000-8000-000000000004')['error'] == 'version-regression')
    # same version, different snapshot id -> conflict
    other = case.source(version=2, snap_hash='ffffffffffff', name='src2c')
    case.publish(other, 'eeeeeeee-0000-4000-8000-000000000005')
    result = case.apply()
    case.check('same-version-conflict', result.returncode == 1)
    case.check('same-version-token', case.receipt(
        'eeeeeeee-0000-4000-8000-000000000005')['error'] == 'conflict')
    # Attempt ids are unique: redelivering one that already has a receipt is
    # refused and the receipt is left untouched .
    rec = case.publish(tampered, 'cccccccc-0000-4000-8000-000000000003')
    case.check('redeliver-refused', rec['publish_status'] == 'failed' and
               rec['error'] == 'attempt-collision', str(rec))
    case.check('redeliver-receipt-kept', case.receipt(
        'cccccccc-0000-4000-8000-000000000003')['error'] == 'conflict')
    # A barrier blocks the attempt it names only; a fresh attempt proceeds.
    blocked = 'abababab-0000-4000-8000-00000000000a'
    (case.root / 'state' / 'barriers' / blocked).write_text('attempt=%s\n' % blocked)
    case.publish(tampered, blocked)
    r = case.apply()
    case.check('barrier-exit-0', r.returncode == 0, r.stdout.decode())
    case.check('barrier-message', b'barrier' in r.stdout, r.stdout.decode())
    case.check('barrier-no-receipt', case.receipt(blocked) is None)


# --------------------------------------------------------------- reconcile A
def _reconcile_case(label, setup, expect_frozen, expect=None):
    c = sandbox('reconcile-a-' + label)
    setup(c)
    result = c.apply(mode='--reconcile-only')
    if expect_frozen:
        c.check(label + '-exit-10', result.returncode == 10,
                'rc=%d %s' % (result.returncode, result.stderr.decode()))
        c.check(label + '-freeze-file', c.exists('state/freeze'))
    else:
        c.check(label + '-exit-0', result.returncode == 0,
                'rc=%d %s' % (result.returncode, result.stderr.decode()))
    if expect:
        expect(c)
    return c


def test_reconcile_a(case):
    global SUITE
    SUITE = 'reconcile-a'

    def freeze_existing(c):
        (c.root / 'state' / 'freeze').write_text('manual\n')
    _reconcile_case('freeze', freeze_existing, True)

    def active_missing_installed(c):
        c.write_json('state/installed', {'gen': '0123456789abcdef', 'at': '2026-11-30T00:00:00Z'})
    _reconcile_case('active-missing-installed', active_missing_installed, True)

    def active_missing_applied(c):
        c.write_json('state/applied.json', {
            'schema': 1, 'device_id': 'dev1', 'snapshot_id': 'v1-000000000001',
            'version': 1, 'gen': '0123456789abcdef', 'attempt': att('applied-fixture'),
            'bundle_digest': 'sha256:' + 'a' * 64,
            'local_inputs_digest': 'sha256:' + 'b' * 64, 'result': 'applied',
            'at': '2026-11-30T00:00:00Z'})
    _reconcile_case('active-missing-applied', active_missing_applied, True)

    def dangling(c):
        (c.root / 'state' / 'active').write_text('ffffffffffffffff\n')
    _reconcile_case('dangling', dangling, True)

    def pending_corrupt(c):
        # A valid attempt id with a corrupt stage field: the record can still be
        # named, so it gets its failed/unknown receipt before the freeze.
        c.write_json('state/pending.json', {
            'schema': 1, 'attempt': att('corrupt-pending'), 'stage': 'prepared',
            'device_id': 'dev1', 'snapshot_id': 'v2-000000000002', 'version': 2,
            'gen_old': None, 'gen_new': 'nothex', 'bundle_digest': 'sha256:' + 'a' * 64,
            'local_inputs_digest': 'sha256:' + 'b' * 64})
    def pending_corrupt_expect(c):
        c.check('pending-corrupt-receipt',
                c.receipt(att('corrupt-pending'))['error'] == 'unknown')
    _reconcile_case('pending-corrupt', pending_corrupt, True, pending_corrupt_expect)

    def pending_invalid_attempt(c):
        # An id that is not a UUIDv4 cannot key a receipt: freeze, write none.
        c.write_json('state/pending.json', {
            'schema': 1, 'attempt': 'abcd-not-a-uuid', 'stage': 'prepared',
            'device_id': 'dev1', 'snapshot_id': 'v2-000000000002', 'version': 2,
            'gen_new': '2222222222222222', 'bundle_digest': 'sha256:' + 'a' * 64,
            'local_inputs_digest': 'sha256:' + 'b' * 64})
    def pending_invalid_expect(c):
        c.check('pending-invalid-no-receipt', c.receipts() == [], str(c.receipts()))
        c.check('pending-invalid-attention',
                'pending-invalid-attempt:abcd-not-a-uuid' in
                (c.root / 'state' / 'attention').read_text())
    _reconcile_case('pending-invalid-attempt', pending_invalid_attempt, True,
                    pending_invalid_expect)

    def multiple_claimed(c):
        for label in ('one', 'two'):
            (c.root / 'inbox' / ('claimed-' + att(label))).mkdir()
        c.write_json('state/claim.json', {'schema': 1, 'attempt': att('one')})
    c = sandbox('reconcile-a-multiple-claimed')
    multiple_claimed(c)
    # A fresh, claimable bundle must not be picked while two claims exist.
    ready = c.source(version=2)
    c.publish(ready, 'dddddddd-0000-4000-8000-00000000000d')
    r = c.apply(mode='--reconcile-only')
    case.check('multiple-claimed-blocked', r.returncode == 10,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    case.check('multiple-claimed-quarantined',
               c.exists('state/quarantine/' + att('one')) and
               c.exists('state/quarantine/' + att('two')))
    case.check('multiple-claimed-receipts',
               c.receipt(att('one')) is not None and c.receipt(att('two')) is not None)
    # The same round must not go on to claim anything.
    case.check('multiple-claimed-no-new-claim',
               not any(c.root.glob('inbox/claimed-*')) and any(c.root.glob('inbox/bundle-*')))
    r = c.apply()
    case.check('multiple-claimed-recovers', r.returncode == 0, r.stderr.decode())
    case.check('multiple-claimed-applied', c.state_json('applied.json') is not None)

    def log_mismatch(c):
        initial = sandbox('reconcile-a-log-seed')
        src = initial.source(version=2)
        initial.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
        initial.apply()
        shutil.copytree(initial.root / 'state', c.root / 'state', dirs_exist_ok=True)
        (c.root / 'state' / 'attempts.log').write_text('bogus\n')
        (c.root / 'inbox').mkdir(exist_ok=True)
    def log_expect(c):
        log = (c.root / 'state' / 'attempts.log').read_text()
        c.check('log-rebuilt', 'bogus' not in log and
                'aaaaaaaa-0000-4000-8000-000000000001' in log)
    _reconcile_case('log-mismatch', log_mismatch, False, log_expect)


# --------------------------------------------------------------- reconcile B
def test_reconcile_b(case):
    global SUITE
    SUITE = 'reconcile-b'
    gen_old = '1111111111111111'
    gen_new = '2222222222222222'
    p1, p2, p3, p4, p5, p6, p7, p8 = (att('p1'), att('p2'), att('p3'), att('p4'),
                                      att('p5'), att('p6'), att('p7'), att('p8'))

    # pending prepared, active == gen_old -> pre-commit cleanup
    c = sandbox('reconcile-b-prepared-old')
    c.make_generation(gen_old)
    (c.root / 'state' / 'active').write_text(gen_old + '\n')
    pending_fixture(c, p1, 'prepared', gen_old, gen_new)
    r = c.apply(mode='--reconcile-only')
    case.check('prepared-old-exit', r.returncode == 0, r.stderr.decode())
    case.check('prepared-old-precommit', c.receipt(p1)['error'] == 'pre-commit')
    case.check('prepared-old-pending-gone', not c.exists('state/pending.json'))
    case.check('prepared-old-gen-new-gone',
               not c.exists('state/generations/' + gen_new))
    case.check('prepared-old-active-kept', c.state_text('active') == gen_old)

    # pending prepared, active == gen_new -> recover to applied
    c = sandbox('reconcile-b-prepared-new')
    c.make_generation(gen_old)
    c.make_generation(gen_new, attempt='new', snapshot='v2-000000000002')
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    pending_fixture(c, p2, 'prepared', gen_old, gen_new)
    r = c.apply(mode='--reconcile-only')
    case.check('prepared-new-exit', r.returncode == 0, r.stderr.decode())
    case.check('prepared-new-applied', (c.state_json('applied.json') or {}).get('result') == 'applied')
    case.check('prepared-new-receipt', c.receipt(p2)['result'] == 'applied')

    # pending switched, verify ok -> applied
    c = sandbox('reconcile-b-switched-ok')
    c.make_generation(gen_old)
    c.make_generation(gen_new, attempt='new', snapshot='v2-000000000002')
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    pending_fixture(c, p3, 'switched', gen_old, gen_new)
    r = c.apply(mode='--reconcile-only')
    case.check('switched-ok-exit', r.returncode == 0, r.stderr.decode())
    case.check('switched-ok-applied', c.receipt(p3)['result'] == 'applied')

    # pending switched, verify fails, old present -> rolled-back
    c = sandbox('reconcile-b-switched-rollback')
    c.make_generation(gen_old, attempt='old')
    c.make_generation(gen_new, attempt='failme')
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    pending_fixture(c, p4, 'switched', gen_old, gen_new)
    r = c.apply(mode='--reconcile-only', extra={'FAKE_VERIFY': 'attempt',
                                                'FAKE_FAIL_ATTEMPT': 'failme'})
    case.check('rolledback-exit', r.returncode == 0, r.stderr.decode())
    case.check('rolledback-receipt', c.receipt(p4)['error'] == 'rolled-back')
    case.check('rolledback-active', c.state_text('active') == gen_old)
    case.check('rolledback-gen-new-gone', not c.exists('state/generations/' + gen_new))

    # pending switched, verify fails, no old, stop ok -> pre-commit
    c = sandbox('reconcile-b-first-precommit')
    c.make_generation(gen_new, attempt='failme')
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    pending_fixture(c, p5, 'switched', '', gen_new)
    r = c.apply(mode='--reconcile-only', extra={'FAKE_VERIFY': 'attempt',
                                                'FAKE_FAIL_ATTEMPT': 'failme'})
    case.check('first-precommit-exit', r.returncode == 0, r.stderr.decode())
    case.check('first-precommit-receipt', c.receipt(p5)['error'] == 'pre-commit')
    case.check('first-precommit-active-cleared', c.state_text('active') is None)
    case.check('first-precommit-gen-gone', not c.exists('state/generations/' + gen_new))

    # claimed + full claim record + matching receipt -> cleaned, receipt kept.
    # all six identity fields must be provable; the directory
    # bytes are re-digested, so a hand-written "close enough" claim no longer
    # authorises a cleanup.
    c = sandbox('reconcile-b-claimed-receipt')
    manifest, local = claimed_fixture(c, p6, version=1)
    c.reader('. %s; . %s; . %s; STATE=%s; '
             'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s %s dev1 '
             'applied "" 0123456789abcdef %s %s verified'
             % (COMMON / 'contract' / 'state.sh', COMMON / 'contract' / 'digest.sh',
                COMMON / 'contract' / 'receipt.sh', c.root / 'state', p6,
                shell_quote(manifest['snapshot_id']),
                shell_quote(manifest['bundle_digest']), shell_quote(local)))
    r = c.apply(mode='--reconcile-only')
    case.check('claimed-receipt-exit', r.returncode == 0, r.stderr.decode())
    case.check('claimed-receipt-cleaned', not c.exists('inbox/claimed-' + p6))
    case.check('claimed-receipt-kept', c.receipt(p6)['result'] == 'applied')

    # claimed without pending/receipt -> quarantine + failed/unknown
    c = sandbox('reconcile-b-orphan')
    (c.root / 'inbox' / ('claimed-' + p7)).mkdir()
    r = c.apply(mode='--reconcile-only')
    case.check('orphan-exit', r.returncode == 0, r.stderr.decode())
    case.check('orphan-receipt', c.receipt(p7)['error'] == 'unknown')
    case.check('orphan-quarantine', c.exists('state/quarantine/' + p7))

    # claim without a bundle -> claim removed
    c = sandbox('reconcile-b-claim-only')
    c.write_json('state/claim.json', {'schema': 1, 'attempt': p8})
    r = c.apply(mode='--reconcile-only')
    case.check('claim-only-exit', r.returncode == 0, r.stderr.decode())
    case.check('claim-only-removed', not c.exists('state/claim.json'))


# ------------------------------------------------------- run-generation fail
def test_runtime_failures(case):
    global SUITE
    SUITE = 'runtime'
    # verify fails with an old generation -> rolled-back
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    case.apply()
    old_gen = case.state_text('active')
    nxt = case.source(version=3, snap_hash='%012x' % 3, name='src3')
    case.publish(nxt, 'bbbbbbbb-0000-4000-8000-000000000002')
    r = case.apply(extra={'FAKE_VERIFY': 'attempt',
                          'FAKE_FAIL_ATTEMPT': 'bbbbbbbb-0000-4000-8000-000000000002'})
    case.check('rollback-exit', r.returncode == 1, r.stdout.decode())
    case.check('rollback-receipt', case.receipt(
        'bbbbbbbb-0000-4000-8000-000000000002')['error'] == 'rolled-back')
    case.check('rollback-active', case.state_text('active') == old_gen)
    case.check('rollback-applied-kept', case.state_json('applied.json')['version'] == 2)

    # listener ownership failure is a verify failure too
    nxt = case.source(version=4, snap_hash='%012x' % 4, name='src4')
    case.publish(nxt, 'cccccccc-0000-4000-8000-000000000003')
    r = case.apply(extra={'FAKE_VERIFY': 'ownership',
                          'FAKE_FAIL_ATTEMPT': 'cccccccc-0000-4000-8000-000000000003'})
    case.check('ownership-exit', r.returncode == 1)
    case.check('ownership-rolledback', case.receipt(
        'cccccccc-0000-4000-8000-000000000003')['error'] == 'rolled-back')
    case.check('ownership-active-restored', case.state_text('active') == old_gen)

    # first install, verify fails, stop ok -> pre-commit, active cleared
    c = sandbox('runtime-first-precommit')
    src = c.source(version=2)
    c.publish(src, 'dddddddd-0000-4000-8000-000000000004')
    r = c.apply(extra={'FAKE_VERIFY': 'fail'})
    case.check('first-fail-exit', r.returncode == 1, r.stdout.decode())
    case.check('first-fail-receipt', c.receipt(
        'dddddddd-0000-4000-8000-000000000004')['error'] == 'pre-commit')
    case.check('first-fail-active-cleared', c.state_text('active') is None)
    case.check('first-fail-installed-absent', c.state_json('installed') is None)

    # first install, verify fails, stop unconfirmed -> freeze + unknown
    c = sandbox('runtime-first-unknown')
    src = c.source(version=2)
    c.publish(src, 'eeeeeeee-0000-4000-8000-000000000005')
    r = c.apply(extra={'FAKE_VERIFY': 'fail', 'FAKE_STOP': 'unconfirmed'})
    case.check('first-unknown-exit', r.returncode == 1, r.stdout.decode())
    case.check('first-unknown-receipt', c.receipt(
        'eeeeeeee-0000-4000-8000-000000000005')['error'] == 'unknown')
    case.check('first-unknown-freeze', c.exists('state/freeze'))
    case.check('first-unknown-gen-kept', c.state_text('active') is not None)



# ------------------------------------------------------------------- ENOSPC
def test_enospc(case):
    global SUITE
    SUITE = 'enospc'
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    r = case.apply(extra={'PM_FAIL_AT': 'activate:write'})
    case.check('write-exit-78', r.returncode == 78, r.stdout.decode())
    case.check('no-switch-active', case.state_text('active') is None)
    case.check('no-applied', case.state_json('applied.json') is None)
    case.check('pending-kept', case.exists('state/pending.json'))

    # generation write failure must not activate either
    c = sandbox('enospc-generation')
    src = c.source(version=2)
    c.publish(src, 'bbbbbbbb-0000-4000-8000-000000000002')
    r = c.apply(extra={'PM_FAIL_AT': 'generation:write'})
    case.check('generation-write-exit', r.returncode == 78, r.stdout.decode())
    case.check('generation-no-active', c.state_text('active') is None)
    case.check('generation-no-applied', c.state_json('applied.json') is None)


# --------------------------------------------------------- crash / recovery
def test_crash_recovery(case):
    global SUITE
    SUITE = 'crash'
    # crash just before activating
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    r = case.apply(extra={'PM_FAIL_AT': 'activate'})
    case.check('crash-signal', r.returncode < 0, 'rc=%d' % r.returncode)
    case.check('crash-lock-left', case.exists('state/apply.lock'))
    case.check('crash-pending-left', case.exists('state/pending.json'))
    # next run reclaims the stale lock and settles the pending transaction.
    r = case.apply()
    case.check('recovery-exit', r.returncode == 0, r.stderr.decode())
    case.check('recovery-receipt', case.receipt(
        'aaaaaaaa-0000-4000-8000-000000000001')['error'] == 'pre-commit')
    case.check('recovery-no-active', case.state_text('active') is None)
    case.check('recovery-lock-free',
               case.reader('. %s; pm_lock_run %s true; echo rc=$?' %
                           (COMMON / 'contract' / 'lock.sh',
                            shell_quote(str(case.root / 'state' / 'apply.lock'))))
               .stdout.strip().endswith(b'rc=0'))
    # idempotent: a second reconcile does not add receipts or move anything.
    before = case.receipts()
    r = case.apply(mode='--reconcile-only')
    case.check('recovery-idempotent', r.returncode == 0 and case.receipts() == before)

    # crash after activation, before verification -> recovered to applied
    c = sandbox('crash-verify')
    src = c.source(version=2)
    c.publish(src, 'bbbbbbbb-0000-4000-8000-000000000002')
    r = c.apply(extra={'PM_FAIL_AT': 'verify-run'})
    case.check('verify-crash', r.returncode < 0)
    r = c.apply()
    case.check('verify-recovery-exit', r.returncode == 0, r.stderr.decode())
    case.check('verify-recovery-applied', (c.state_json('applied.json') or {}).get('result') == 'applied')
    case.check('verify-recovery-receipt', c.receipt(
        'bbbbbbbb-0000-4000-8000-000000000002')['result'] == 'applied')

    # crash after applied write, before receipt -> receipt reconciled
    c = sandbox('crash-commit')
    src = c.source(version=2)
    c.publish(src, 'cccccccc-0000-4000-8000-000000000003')
    r = c.apply(extra={'PM_FAIL_AT': 'receipt'})
    case.check('commit-crash', r.returncode < 0)
    case.check('commit-applied-written', c.state_json('applied.json') is not None)
    r = c.apply()
    case.check('commit-recovery-exit', r.returncode == 0, r.stderr.decode())
    case.check('commit-recovery-receipt', c.receipt(
        'cccccccc-0000-4000-8000-000000000003')['result'] in ('applied', 'applied-degraded'))


# ----------------------------------------------------------------- publisher
def test_publisher(case):
    global SUITE
    SUITE = 'publisher'
    src = case.source(version=2)
    attempt = 'aaaaaaaa-0000-4000-8000-000000000001'
    record = case.publish(src, attempt, wait=3)
    case.check('published', record['publish_status'] == 'published', str(record))
    target = case.root / 'inbox' / ('bundle-v2-000000000002-' + attempt)
    case.check('bundle-dir', target.is_dir())
    case.check('bundle-json-last', (target / 'bundle.json').is_file())
    case.check('four-files', all((target / n).is_file() for n in publish.BUNDLE_FILES))
    case.check('stage-removed', not any(case.root.glob('inbox/.stage-*')))
    # apply picks it up; observation then matches the attempt
    case.apply()
    rec = case.publish(src, 'bbbbbbbb-0000-4000-8000-000000000002', wait=0)
    case.check('redeliver-published', rec['publish_status'] == 'published')
    r = case.apply()
    case.check('redeliver-skipped', b'skipped' in r.stdout)
    observed_attempt = 'cccccccc-0000-4000-8000-000000000003'
    case.publish(src, observed_attempt, wait=0)
    case.apply()
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22',
                                  env=dict(os.environ))
    # The applied bundle has been claimed, so the digest comes from the device
    # receipt itself: the observation must validate against exactly that digest.
    receipt_seen = json.loads((case.root / 'state' / 'receipts' /
                               (observed_attempt + '.json')).read_text())
    pending_seen = {'schema': 1, 'device_id': 'dev1', 'attempt': observed_attempt,
                    'snapshot_id': 'v2-000000000002',
                    'bundle_digest': receipt_seen['bundle_digest']}
    seen = publish.observe_receipt(transport, str(case.root / 'state'), pending_seen,
                                   time.monotonic() + 3)
    case.check('observe-apply-status', seen and seen.get('result') == 'skipped', str(seen))

    # uncommitted directory: no bundle.json => ignored
    c = sandbox('publisher-uncommitted')
    uncommitted = c.root / 'inbox' / 'bundle-v2-000000000002-deadbeef'
    uncommitted.mkdir()
    (uncommitted / 'snapshot.json').write_text('{}')
    r = c.apply()
    case.check('uncommitted-idle', b'idle' in r.stdout and r.returncode == 0)
    case.check('uncommitted-attention',
               'uncommitted:bundle-v2-000000000002-deadbeef' in
               (c.root / 'state' / 'attention').read_text())

    # tampered after publish: device re-verification rejects on claim
    c = sandbox('publisher-tamper')
    src = c.source(version=2)
    tamper_attempt = 'dddddddd-0000-4000-8000-000000000004'
    tamper_record = c.publish(src, tamper_attempt)
    target = c.root / 'inbox' / ('bundle-v2-000000000002-' + tamper_attempt)
    tamper_manifest = json.loads((target / 'bundle.json').read_text())
    (target / 'rules.json').write_text('{"schema_version":1,"tampered":true}\n')
    r = c.apply()
    tamper_receipt = c.receipt(tamper_attempt)
    case.check('tamper-exit', r.returncode == 1, r.stdout.decode())
    case.check('tamper-receipt', tamper_receipt['error'] == 'invalid-bundle',
               str(tamper_receipt))
    case.check('tamper-quarantine', c.exists(
        'state/quarantine/dddddddd-0000-4000-8000-000000000004'))
    case.check('tamper-digest-null', tamper_receipt.get('bundle_digest') is None,
               str(tamper_receipt))
    case.check('tamper-declared-digest',
               tamper_receipt.get('declared_bundle_digest') ==
               tamper_manifest['bundle_digest'] == tamper_record['bundle_digest'],
               str(tamper_receipt))
    case.check('tamper-settles', publish.receipt_settles({
        'schema': 1, 'device_id': 'dev1', 'attempt': tamper_attempt,
        'snapshot_id': tamper_manifest['snapshot_id'],
        'bundle_digest': tamper_manifest['bundle_digest']}, tamper_receipt))

    # engine mismatch: the device recomputes with its own version, so the
    # receipt carries a different recomputed digest but also the manifest's
    # declared digest which still binds the attempt.
    c = sandbox('publisher-engine-mismatch')
    src = c.source(version=2)
    mismatch_attempt = 'd0000000-0000-4000-8000-000000000004'
    mismatch_record = c.publish(src, mismatch_attempt)
    cmd = ['sh', str(APPLY),
           '--state', str(c.root / 'state'), '--inbox', str(c.root / 'inbox'),
           '--device', c.device, '--platform', 'linux', '--engine-version', 'eng2',
           '--base', str(c.root / 'base.json'), '--params', str(c.root / 'params'),
           '--hooks', str(HOOKS)]
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       env=dict(os.environ), timeout=60)
    mismatch_receipt = c.receipt(mismatch_attempt)
    case.check('mismatch-exit', r.returncode == 1, r.stdout.decode())
    case.check('mismatch-receipt', mismatch_receipt.get('error') == 'invalid-bundle',
               str(mismatch_receipt))
    case.check('mismatch-recomputed-digest',
               isinstance(mismatch_receipt.get('bundle_digest'), str) and
               mismatch_receipt['bundle_digest'] !=
               mismatch_receipt.get('declared_bundle_digest'),
               str(mismatch_receipt))
    case.check('mismatch-declared-digest',
               mismatch_receipt.get('declared_bundle_digest') ==
               mismatch_record['bundle_digest'], str(mismatch_receipt))
    case.check('mismatch-settles', publish.receipt_settles({
        'schema': 1, 'device_id': 'dev1', 'attempt': mismatch_attempt,
        'snapshot_id': 'v2-000000000002',
        'bundle_digest': mismatch_record['bundle_digest']}, mismatch_receipt))

    # attempt collision: same attempt for a different snapshot is refused
    c = sandbox('publisher-collision')
    src = c.source(version=2)
    c.publish(src, 'eeeeeeee-0000-4000-8000-000000000005')
    c.apply()
    other = c.source(version=3, snap_hash='%012x' % 3, name='src3')
    rec = c.publish(other, 'eeeeeeee-0000-4000-8000-000000000005')
    case.check('collision-refused',
               rec['publish_status'] == 'failed' and rec['error'] == 'attempt-collision',
               str(rec))
    case.check('collision-no-target',
               not c.exists('inbox/bundle-v3-000000000003-eeeeeeee-0000-4000-8000-000000000005'))


# ------------------------------------------------------ concurrency and guard
def test_concurrency(case):
    global SUITE
    SUITE = 'concurrency'
    # two publishers, different attempts, same snapshot -> one applied, one
    # skipped. a new attempt for a device waits until the
    # previous attempt's terminal receipt exists, so the two are serialised.
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    r1 = case.apply()
    case.publish(src, 'bbbbbbbb-0000-4000-8000-000000000002')
    r2 = case.apply()
    case.check('two-runs-ok', r1.returncode == 0 and r2.returncode == 0)
    results = sorted([case.receipt('aaaaaaaa-0000-4000-8000-000000000001')['result'],
                      case.receipt('bbbbbbbb-0000-4000-8000-000000000002')['result']])
    case.check('one-applied-one-skipped', results == ['applied', 'skipped'], str(results))

    # claim race: a live flock holder makes a second apply and a guard exit 75
    c = sandbox('concurrency-lock')
    src = c.source(version=2)
    c.publish(src, 'cccccccc-0000-4000-8000-000000000003')
    init = c.apply(mode='--reconcile-only')
    case.check('lock-init', init.returncode == 0, init.stderr.decode())
    case.check('lock-file-init', c.exists('state/apply.lock'))
    fifo = c.root / 'cl.fifo'
    os.mkfifo(fifo)
    mark = c.root / 'cl.mark'
    holder = ('. %s; L=%s; MARK=%s; FIFO=%s; '
              'hold() { : > "$MARK"; read x < "$FIFO"; }; pm_lock_run "$L" hold' %
              (COMMON / 'contract' / 'lock.sh',
               shell_quote(str(c.root / 'state' / 'apply.lock')),
               shell_quote(str(mark)), shell_quote(str(fifo))))
    proc = subprocess.Popen(['sh', '-c', holder])
    case.check('lock-holder-up', wait_for(mark))
    r = c.apply()
    case.check('apply-busy-exit-75', r.returncode == 75, r.stdout.decode())
    rg = c.apply(mode='--guard')
    case.check('guard-busy-exit-75', rg.returncode == 75, rg.stdout.decode())
    case.check('busy-apply-no-write', not c.exists('state/applied.json'))
    kick_fifo(fifo)
    proc.wait(timeout=15)
    # guard with a free lock is read-only and succeeds
    r = c.apply(mode='--guard')
    case.check('guard-ok', r.returncode == 0, r.stderr.decode())
    case.check('guard-no-writes', not c.exists('state/applied.json'))
    # now apply succeeds after the holder is gone
    r = c.apply()
    case.check('apply-after-lock', r.returncode == 0, r.stderr.decode())


def test_steps(case):
    global SUITE
    SUITE = 'steps'
    r = case.reader('sh %s --steps' % str(APPLY))
    steps = r.stdout.decode().split()
    for required in ('lock', 'reconcile', 'claim', 'verify', 'dedupe',
                     'generation', 'pending', 'activate', 'restart',
                     'verify-run', 'commit', 'receipt', 'installed', 'cleanup'):
        case.check('step-' + required, required in steps)


def test_measure(case):
    """Stage E: pools come from this device's own measurement, not run.json.

    The engine runs platform_measure on the verified WORK copy after dedupe and
    before the generation, exports the resulting file as V11_MEASUREMENTS to
    platform_materialize, and treats a failed measurement as a pre-switch
    failure (failed/measure-failed + barrier, nothing switched).
    """
    global SUITE
    SUITE = 'measure'
    # Success: the ranking is produced from WORK and handed to materialize.
    c = sandbox('measure-ok')
    attempt = att('measure-ok')
    src = c.source(version=2)
    c.publish(src, attempt)
    mlog = c.root / 'measure.log'
    matlog = c.root / 'materialize.log'
    r = c.apply(extra={'FAKE_MEASURE_LOG': mlog, 'FAKE_MATERIALIZE_LOG': matlog})
    case.check('ok-exit', r.returncode == 0, r.stderr.decode())
    case.check('ok-receipt', (c.receipt(attempt) or {}).get('result') == 'applied',
               str(c.receipt(attempt)))
    measure = dict(line.split('=', 1) for line in mlog.read_text().splitlines() if '=' in line)
    case.check('measure-work-is-comparison-copy',
               '/.inputs-' in measure.get('work', '') and
               measure.get('work', '').endswith('/compare'), str(measure))
    case.check('measure-out-is-attempt-scoped',
               measure.get('out', '').endswith('/state/measurements-%s.json' % attempt),
               str(measure))
    case.check('measure-published-kept', measure.get('published') == 'yes',
               str(measure))
    materialize = dict(line.split('=', 1)
                       for line in matlog.read_text().splitlines() if '=' in line)
    case.check('materialize-got-measurements',
               materialize.get('measurements') == measure.get('out'),
               '%s vs %s' % (materialize.get('measurements'), measure.get('out')))
    case.check('materialize-measurements-present',
               materialize.get('measurements-present') == 'yes', str(materialize))
    case.check('measurement-cleared-after-commit',
               not (c.root / 'state' / ('measurements-%s.json' % attempt)).exists())

    # A skip is decided by snapshot/rules/device/inputs only: an identical
    # bundle is skipped even when the measurement hook would fail.
    same = att('measure-skip')
    c.publish(src, same)
    r = c.apply(extra={'FAKE_MEASURE': 'fail'})
    case.check('skip-ignores-measurement',
               r.returncode == 0 and b'apply-v11: skipped' in r.stdout,
               r.stdout.decode() + r.stderr.decode())

    # Failure: nothing is switched, the previous generation keeps running.
    f = sandbox('measure-fail')
    src = f.source(version=2)
    f.publish(src, att('measure-fail-old'))
    r = f.apply()
    case.check('fail-baseline-applied', r.returncode == 0, r.stderr.decode())
    before = f.state_json('applied.json')
    gens_before = sorted(p.name for p in (f.root / 'state' / 'generations').iterdir())
    new_attempt = att('measure-fail-new')
    src = f.source(version=3)
    f.publish(src, new_attempt)
    r = f.apply(extra={'FAKE_MEASURE': 'fail'})
    case.check('fail-exit', r.returncode == 1,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    receipt = f.receipt(new_attempt) or {}
    case.check('fail-receipt', receipt.get('result') == 'failed' and
               receipt.get('error') == 'measure-failed', str(receipt))
    case.check('fail-receipt-has-no-generation', receipt.get('gen') is None, str(receipt))
    case.check('fail-barrier', (f.root / 'state' / 'barriers' / new_attempt).is_file())
    case.check('fail-no-switch', f.state_json('applied.json') == before,
               str(f.state_json('applied.json')))
    case.check('fail-no-generation',
               sorted(p.name for p in (f.root / 'state' / 'generations').iterdir()) ==
               gens_before)
    case.check('fail-measurement-cleared',
               not (f.root / 'state' / ('measurements-%s.json' % new_attempt)).exists())


def test_edges(case):
    global SUITE
    SUITE = 'edges'

    # claim + bundle, no claimed -> the claim is dropped and the bundle stays.
    c = sandbox('edges-claim-bundle')
    src = c.source(version=2)
    c.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    c.write_json('state/claim.json', {'schema': 1, 'attempt': 'aaaaaaaa-0000-4000-8000-000000000001'})
    r = c.apply(mode='--reconcile-only')
    c.check('claim-bundle-exit', r.returncode == 0, r.stderr.decode())
    c.check('claim-bundle-claim-dropped', not c.exists('state/claim.json'))
    c.check('claim-bundle-kept', any(c.root.glob('inbox/bundle-*')))
    r = c.apply()
    c.check('claim-bundle-applies', r.returncode == 0 and c.state_json('applied.json') is not None)

    # quarantining is idempotent: a second reconcile does not duplicate evidence.
    c = sandbox('edges-quarantine-idempotent')
    orphan = att('orphan')
    (c.root / 'inbox' / ('claimed-' + orphan)).mkdir()
    c.apply(mode='--reconcile-only')
    first = sorted(p.name for p in (c.root / 'state' / 'quarantine').iterdir())
    c.apply(mode='--reconcile-only')
    second = sorted(p.name for p in (c.root / 'state' / 'quarantine').iterdir())
    c.check('quarantine-idempotent', first == second and first == [orphan], str(second))
    c.check('quarantine-single-receipt', len(c.receipts()) == 1)

    # repeated attempt at the device: the publisher refuses it outright and the
    # original receipt stays byte-identical .
    c = sandbox('edges-repeated-attempt')
    src = c.source(version=2)
    attempt = 'dddddddd-0000-4000-8000-000000000004'
    c.publish(src, attempt)
    c.apply()
    original = (c.root / 'state' / 'receipts' / (attempt + '.json')).read_bytes()
    rec = c.publish(src, attempt)
    c.check('repeat-publish-refused', rec['publish_status'] == 'failed' and
            rec['error'] == 'attempt-collision', str(rec))
    c.check('repeat-receipt-untouched',
            (c.root / 'state' / 'receipts' / (attempt + '.json')).read_bytes() == original)
    r = c.apply()
    c.check('repeat-apply-idle', b'idle' in r.stdout and r.returncode == 0, r.stdout.decode())
    c.check('repeat-receipt-still-applied', c.receipt(attempt)['result'] == 'applied')

    # two applies racing: the lock serialises them; at least one applies.
    c = sandbox('edges-race')
    src = c.source(version=2)
    c.publish(src, 'eeeeeeee-0000-4000-8000-000000000005')
    init = c.apply(mode='--reconcile-only')
    c.check('race-init', init.returncode == 0, init.stderr.decode())
    procs = [subprocess.Popen(['sh', str(APPLY), '--state', str(c.root / 'state'),
                               '--inbox', str(c.root / 'inbox'), '--device', 'dev1',
                               '--platform', 'linux', '--engine-version', 'eng1',
                               '--base', str(c.root / 'base.json'),
                               '--params', str(c.root / 'params'),
                               '--hooks', str(HOOKS)],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(os.environ)) for _ in range(2)]
    codes = [p.wait(timeout=60) for p in procs]
    c.check('race-codes', all(code in (0, 75) for code in codes), str(codes))
    c.check('race-applied-once', c.state_json('applied.json') is not None and
            c.state_json('applied.json')['attempt'] == 'eeeeeeee-0000-4000-8000-000000000005')

    # stage-B interface only: the adopt directory exists, no ownership logic ran.
    c = sandbox('edges-adopt-placeholder')
    c.apply(mode='--reconcile-only')
    c.check('adopt-directory', c.exists('state/adopt'))


def test_same_generation(case):
    global SUITE
    SUITE = 'same-gen'
    src = case.source(version=2)
    case.publish(src, 'aaaaaaaa-0000-4000-8000-000000000001')
    case.apply()
    applied = case.state_json('applied.json')
    gen = applied['gen']
    # redelivery of the identical bundle whose run-generation proof fails:
    # dedupe falls through to the same-round comparison, where the identical
    # active path ties the candidate and the running generation is kept.
    case.publish(src, 'bbbbbbbb-0000-4000-8000-000000000002')
    r = case.apply(extra={'FAKE_VERIFY': 'fail'})
    case.check('same-gen-exit', r.returncode == 0, r.stdout.decode())
    rj = case.receipt('bbbbbbbb-0000-4000-8000-000000000002') or {}
    case.check('same-gen-keep', rj.get('result') == 'skipped' and
               rj.get('error') is None and rj.get('stage') == 'score-not-higher' and
               rj.get('gen') == gen and
               (rj.get('comparison') or {}).get('decision') == 'keep',
               str(rj))
    case.check('same-gen-no-freeze', not case.exists('state/freeze'))
    case.check('same-gen-active-kept', case.state_text('active') == gen)
    case.check('same-gen-applied-kept', case.state_json('applied.json')['gen'] == gen)
    # the next healthy redelivery is skipped again.
    case.publish(src, 'cccccccc-0000-4000-8000-000000000003')
    r = case.apply()
    case.check('same-gen-recovered-skip', b'skipped' in r.stdout, r.stdout.decode())


# ======================================================= recovery
def test_same_gen_recovery(case):
    """gen_old == gen_new never deletes the generation active names."""
    global SUITE
    SUITE = 'same-gen-recovery'

    def fabricated(name, pending_attempt):
        c = sandbox(name)
        src = c.source(version=2)
        c.publish(src, 'a0000000-0000-4000-8000-000000000001')
        c.apply()
        applied = c.state_json('applied.json')
        gen = applied['gen']
        # the scene is pending + claim + claimed bundle, all
        # six identity fields provable. The bundle built from the same source
        # re-digests to the applied digest.
        manifest, _local = pending_fixture(c, pending_attempt, 'prepared', gen, gen,
                                           version=2)
        case.check('fabricated-%s-same-bundle' % pending_attempt[-1],
                   manifest['bundle_digest'] == applied['bundle_digest'],
                   manifest['bundle_digest'] + ' != ' + applied['bundle_digest'])
        return c, gen, applied

    # (a) the proof fails: the active generation survives and is not stopped.
    c, gen, applied = fabricated('same-gen-recovery-fail', 'a0000000-0000-4000-8000-000000000002')
    r = c.apply(mode='--reconcile-only', extra={'FAKE_VERIFY': 'fail',
                                                'FAKE_STOP': 'unconfirmed'})
    case.check('fail-exit', r.returncode == 0, r.stderr.decode())
    case.check('fail-generation-survives', c.exists('state/generations/' + gen))
    case.check('fail-active-kept', c.state_text('active') == gen)
    case.check('fail-applied-untouched',
               c.state_json('applied.json')['attempt'] == applied['attempt'])
    case.check('fail-receipt-unknown', c.receipt(
        'a0000000-0000-4000-8000-000000000002')['error'] == 'unknown')
    case.check('fail-service-not-stopped',
               c.exists('state/generations/%s/.running' % gen))
    case.check('fail-pending-cleared', not c.exists('state/pending.json'))

    # (b) the proof passes: the transaction commits onto the same generation.
    c, gen, applied = fabricated('same-gen-recovery-ok', 'a0000000-0000-4000-8000-000000000003')
    r = c.apply(mode='--reconcile-only')
    case.check('ok-exit', r.returncode == 0, r.stderr.decode())
    case.check('ok-generation-kept', c.exists('state/generations/' + gen))
    case.check('ok-active-kept', c.state_text('active') == gen)
    case.check('ok-committed', (c.state_json('applied.json') or {}).get('attempt') ==
               'a0000000-0000-4000-8000-000000000003')
    case.check('ok-receipt-applied', (c.receipt(
        'a0000000-0000-4000-8000-000000000003') or {}).get('result') == 'applied')
    case.check('ok-pending-cleared', not c.exists('state/pending.json'))


# (lock reclaim/eperm tests removed: the flock lock has no reclaim path)


def test_commit_point(case):
    """after applied.json nothing rolls back nor downgrades a receipt."""
    global SUITE
    SUITE = 'commit-point'
    src = case.source(version=2)
    case.publish(src, 'b0000000-0000-4000-8000-000000000001')
    case.apply()
    nxt = case.source(version=3, snap_hash='%012x' % 3, name='src3')
    attempt = 'b0000000-0000-4000-8000-000000000002'
    case.publish(nxt, attempt)
    r = case.apply(extra={'PM_FAIL_AT': 'receipt'})
    case.check('crash-after-commit', r.returncode < 0, 'rc=%d' % r.returncode)
    applied = case.state_json('applied.json') or {}
    case.check('committed', applied.get('attempt') == attempt and
               applied.get('result') == 'applied', str(applied))
    gen = applied.get('gen')
    case.check('pending-left', case.exists('state/pending.json'))
    # Recovery that cannot re-prove the run must freeze, not roll back.
    r = case.apply(extra={'FAKE_RESTART': 'fail', 'FAKE_VERIFY': 'fail'})
    case.check('freeze-exit', r.returncode == 10, r.stdout.decode() + r.stderr.decode())
    case.check('applied-still-applied',
               (case.state_json('applied.json') or {}).get('result') == 'applied')
    case.check('active-still-committed', case.state_text('active') == gen)
    receipt = case.receipt(attempt)
    case.check('no-failed-receipt', receipt is None or receipt['result'] != 'failed',
               str(receipt))
    case.check('freeze-written', case.exists('state/freeze'))
    case.check('evidence-kept', case.exists('state/pending.json'))
    # Operator unfreezes; the committed transaction then settles.
    (case.root / 'state' / 'freeze').unlink()
    r = case.apply()
    case.check('settles', r.returncode == 0, r.stdout.decode() + r.stderr.decode())
    case.check('success-receipt', (case.receipt(attempt) or {}).get('result') == 'applied')
    case.check('pending-cleared', not case.exists('state/pending.json'))


def test_restart_refused(case):
    """platform_restart exit 3 = refused before the running generation was touched.

    Settling that as a rollback was the amplifier behind the phone's
    restart-failed -> rollback-unconfirmed -> freeze chain: the old generation
    had never been signalled, and restarting it only met the same refusing gate.
    The attempt must instead settle as failed/restart-refused ("not switched"):
    pointer back to the old generation, nothing restarted, nothing frozen, and
    the barrier keeps the same attempt from being applied twice. A restart that
    failed after the old process was signalled (exit 1) keeps the old rollback
    path.
    """
    global SUITE
    SUITE = 'restart-refused'

    # (a) live switch: exit 3 settles "not switched".
    c = sandbox('restart-refused-live')
    base = att('rr-base')
    c.publish(c.source(version=2), base)
    r = c.apply()
    case.check('base-applied', r.returncode == 0 and b'applied' in r.stdout,
               r.stdout.decode() + r.stderr.decode())
    old = c.state_text('active')
    applied_before = c.state_json('applied.json')
    case.check('base-active', bool(old), str(old))
    running_before = (c.root / 'state' / 'generations' / old / '.running').read_bytes()
    pid_before = (c.root / 'state' / 'generations' / old / '.pid').read_bytes()

    nxt = att('rr-next')
    src3 = c.source(version=3, snap_hash='%012x' % 3, name='src3')
    c.publish(src3, nxt)
    bundle = next((c.root / 'inbox').glob('bundle-*'))
    saved = c.root / 'saved-bundle'
    shutil.copytree(bundle, saved)
    log = c.root / 'restart.log'
    count = c.root / 'restart.count'
    refuse = {'FAKE_RESTART_LOG': log, 'FAKE_RESTART_COUNT': count,
              'FAKE_RESTART_FAILS': 99, 'FAKE_RESTART_FAIL_RC': 3}

    r = c.apply(hooks=restart_hooks(c), extra=refuse)
    case.check('refused-exit', r.returncode == 1,
               r.stdout.decode() + r.stderr.decode())
    case.check('refused-report', b'failed:restart-refused' in r.stderr,
               r.stdout.decode() + r.stderr.decode())
    case.check('refused-no-freeze', not c.exists('state/freeze'))
    case.check('refused-active-old', c.state_text('active') == old,
               '%s != %s' % (c.state_text('active'), old))
    case.check('refused-applied-kept', c.state_json('applied.json') == applied_before,
               str(c.state_json('applied.json')))
    receipt = c.receipt(nxt) or {}
    case.check('refused-receipt', receipt.get('result') == 'failed' and
               receipt.get('error') == 'restart-refused', str(receipt))
    new = receipt.get('gen')
    case.check('refused-receipt-gen', bool(new) and new != old, str(new))
    case.check('refused-barrier', (c.root / 'state' / 'barriers' / nxt).is_file())
    case.check('refused-pending-cleared', not c.exists('state/pending.json'))
    case.check('refused-claim-cleared', not c.exists('state/claim.json'))
    case.check('refused-gen-removed',
               not c.exists('state/generations/' + str(new)))
    reason = c.root / 'state' / 'quarantine' / nxt / 'reason'
    case.check('refused-quarantined',
               reason.is_file() and 'reason=restart-refused' in reason.read_text(),
               reason.read_text() if reason.is_file() else 'missing')
    calls = log.read_text().split()
    case.check('refused-one-call', len(calls) == 1, str(calls))
    case.check('refused-call-new-only',
               calls == [str(c.root / 'state' / 'generations' / str(new))], str(calls))
    case.check('refused-old-not-restarted',
               (c.root / 'state' / 'generations' / old / '.running').read_bytes() ==
               running_before and
               (c.root / 'state' / 'generations' / old / '.pid').read_bytes() == pid_before)

    # The same attempt redelivered is terminated by its own record (receipt +
    # barrier): it is neither claimed nor executed again, and the old
    # generation is not restarted a second time either.
    shutil.copytree(saved, c.root / 'inbox' / bundle.name)
    again = c.apply(hooks=restart_hooks(c), extra=refuse)
    case.check('reapply-not-executed', again.returncode == 0 and
               (b'idle' in again.stdout or b'barrier' in again.stdout),
               again.stdout.decode() + again.stderr.decode())
    case.check('reapply-attempt-owned',
               ('attempt-collision-skipped:' + nxt) in
               (c.root / 'state' / 'attention').read_text(),
               (c.root / 'state' / 'attention').read_text())
    case.check('reapply-bundle-kept', (c.root / 'inbox' / bundle.name).is_dir())
    case.check('reapply-no-restart', len(log.read_text().split()) == 1,
               log.read_text())
    case.check('reapply-active-old', c.state_text('active') == old)
    case.check('reapply-no-freeze', not c.exists('state/freeze'))
    case.check('reapply-no-new-pending', not c.exists('state/pending.json'))
    case.check('reapply-receipt-kept',
               (c.receipt(nxt) or {}).get('error') == 'restart-refused')

    # (b) exit 1 (the old process was already signalled) keeps the rollback.
    c = sandbox('restart-failed-rollback')
    c.publish(c.source(version=2), att('rf-base'))
    r = c.apply()
    case.check('rf-base-applied', r.returncode == 0, r.stderr.decode())
    old = c.state_text('active')
    nxt = att('rf-next')
    c.publish(c.source(version=3, snap_hash='%012x' % 3), nxt)
    log = c.root / 'restart.log'
    count = c.root / 'restart.count'
    touched = {'FAKE_RESTART_LOG': log, 'FAKE_RESTART_COUNT': count,
               'FAKE_RESTART_FAILS': 1, 'FAKE_RESTART_FAIL_RC': 1}
    r = c.apply(hooks=restart_hooks(c), extra=touched)
    case.check('touched-exit', r.returncode == 1,
               r.stdout.decode() + r.stderr.decode())
    case.check('touched-rolled-back', b'failed:rolled-back' in r.stderr,
               r.stdout.decode() + r.stderr.decode())
    case.check('touched-no-freeze', not c.exists('state/freeze'))
    case.check('touched-active-old', c.state_text('active') == old)
    case.check('touched-receipt',
               (c.receipt(nxt) or {}).get('error') == 'rolled-back',
               str(c.receipt(nxt)))
    calls = log.read_text().split()
    case.check('touched-two-restarts', len(calls) == 2, str(calls))
    case.check('touched-old-restarted',
               len(calls) == 2 and calls[1] ==
               str(c.root / 'state' / 'generations' / old), str(calls))
    case.check('touched-old-running',
               c.exists('state/generations/%s/.running' % old))

    # (c) the crash window between `active` and restart settles the same way:
    # recovery meets the refusing hook again and must not roll back into it.
    c = sandbox('restart-refused-crash')
    c.publish(c.source(version=2), att('rc-base'))
    r = c.apply()
    case.check('crash-base-applied', r.returncode == 0, r.stderr.decode())
    old = c.state_text('active')
    nxt = att('rc-next')
    c.publish(c.source(version=3, snap_hash='%012x' % 3), nxt)
    crashed = c.apply_env({'PM_FAIL_AT': 'restart'})
    case.check('crash-died', crashed.returncode < 0, 'rc=%d' % crashed.returncode)
    case.check('crash-pending-left', c.exists('state/pending.json'))
    case.check('crash-pointer-moved', c.state_text('active') != old,
               str(c.state_text('active')))
    log = c.root / 'restart.log'
    count = c.root / 'restart.count'
    refuse = {'FAKE_RESTART_LOG': log, 'FAKE_RESTART_COUNT': count,
              'FAKE_RESTART_FAILS': 99, 'FAKE_RESTART_FAIL_RC': 3}
    r = c.apply(mode='--reconcile-only', hooks=restart_hooks(c), extra=refuse)
    # Recovery cannot prove the crashed run never crossed the stop boundary, so
    # it keeps every object and freezes instead of settling.
    case.check('crash-reconcile', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('crash-freeze-file', c.exists('state/freeze'))
    case.check('crash-freeze-reason',
               'restart-refused-unproven' in (c.state_text('freeze') or ''),
               str(c.state_text('freeze')))
    case.check('crash-active-kept', c.state_text('active') != old,
               str(c.state_text('active')))
    case.check('crash-no-receipt', c.receipt(nxt) is None, str(c.receipt(nxt)))
    case.check('crash-pending-kept', c.exists('state/pending.json'))
    calls = log.read_text().split() if log.exists() else []
    # The only restart the recovery may attempt is the pending generation; the
    # committed old generation must never be restarted again.
    case.check('crash-no-old-restart',
               all(('/generations/' + old) not in c for c in calls), str(calls))
    case.check('crash-at-most-one-call', len(calls) <= 1, str(calls))


def test_restart_refused_recovery(case):
    """Recovery must never read exit 3 as "the crash touched nothing".

    Exit 3 only proves that the *recovery* call signalled nothing. Three crash
    windows leave the same on-disk stage (pending=prepared, active=gen_new) but
    very different process scenes:
      before-stop   old still running, new never started -> provable; settle
      after-stop    old stopped, new never started       -> unprovable; freeze
      after-start   new running, old stopped             -> unprovable; freeze
    A freeze keeps the new generation, the records and the pointer untouched; a
    settlement is failed/restart-refused with receipt+barrier and the new
    generation dropped.
    """
    global SUITE
    SUITE = 'restart-refused-recovery'

    def crash_scene(name, mode):
        c = sandbox('rrr-' + name)
        c.publish(c.source(version=2), att(name + '-base'))
        r = c.apply()
        case.check(name + '-base-applied', r.returncode == 0, r.stderr.decode())
        old = c.state_text('active')
        nxt = att(name + '-next')
        c.publish(c.source(version=3, snap_hash='%012x' % 3, name='src3'), nxt)
        log = c.root / ('crash-%s.log' % name)
        crashed = c.apply(hooks=restart_crash_hooks(c), extra={
            'FAKE_CRASH_MODE': mode,
            'FAKE_OLD_DIR': str(c.root / 'state' / 'generations' / old),
            'FAKE_RESTART_LOG': str(log)})
        case.check(name + '-crashed', crashed.returncode < 0,
                   'rc=%d %s' % (crashed.returncode, crashed.stderr.decode()))
        case.check(name + '-scene-pending', c.exists('state/pending.json'))
        case.check(name + '-pointer-moved', c.state_text('active') != old,
                   '%s == %s' % (c.state_text('active'), old))
        return c, old, nxt, c.state_text('active')

    def reconcile(c, log, count):
        return c.apply(mode='--reconcile-only', hooks=restart_hooks(c), extra={
            'FAKE_RESTART_LOG': str(log), 'FAKE_RESTART_COUNT': str(count),
            'FAKE_RESTART_FAILS': 99, 'FAKE_RESTART_FAIL_RC': 3})

    # (a) crash before the old process was signalled: the old generation still
    # answers platform_verify and the new one never answers - provable, so the
    # recovery settles lightly exactly like the live refusal.
    c, old, nxt, new = crash_scene('before-stop', 'before-stop')
    log = c.root / 'rec-before.log'
    r = reconcile(c, log, c.root / 'rec-before.count')
    # Even the window where the old process still answers is not proof: the
    # records recovery would read were written by the crashed run itself, so
    # every recovery of a refused restart keeps the scene and freezes.
    case.check('before-frozen', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('before-freeze-file', c.exists('state/freeze'))
    case.check('before-freeze-reason',
               'restart-refused-unproven' in (c.state_text('freeze') or ''),
               str(c.state_text('freeze')))
    case.check('before-active-kept', c.state_text('active') == new,
               str(c.state_text('active')))
    case.check('before-no-receipt', c.receipt(nxt) is None, str(c.receipt(nxt)))
    barrier = c.root / 'state' / 'barriers' / nxt
    case.check('before-no-barrier', not barrier.exists())
    case.check('before-pending-kept', c.exists('state/pending.json'))
    case.check('before-new-kept',
               bool(new) and c.exists('state/generations/' + str(new)))
    case.check('before-old-untouched',
               c.exists('state/generations/%s/.running' % old))
    calls = log.read_text().split() if log.exists() else []
    case.check('before-no-old-restart',
               all(('/generations/' + old) not in c for c in calls), str(calls))
    case.check('before-at-most-one-call', len(calls) <= 1, str(calls))

    # (b) crash after the old process was stopped, before the new one started:
    # nothing answers platform_verify, so "did not cross the stop boundary" is
    # not provable. The scene must be kept and frozen, never settled.
    c, old, nxt, new = crash_scene('after-stop', 'after-stop')
    log = c.root / 'rec-stop.log'
    r = reconcile(c, log, c.root / 'rec-stop.count')
    case.check('stop-frozen', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('stop-freeze-file', c.exists('state/freeze'))
    case.check('stop-freeze-reason',
               'restart-refused-unproven' in (c.state_text('freeze') or ''),
               str(c.state_text('freeze')))
    case.check('stop-scene-kept', c.exists('state/pending.json') and
               c.exists('state/claim.json'))
    case.check('stop-no-receipt', c.receipt(nxt) is None, str(c.receipt(nxt)))
    case.check('stop-no-barrier',
               not (c.root / 'state' / 'barriers' / nxt).exists())
    case.check('stop-active-kept', c.state_text('active') == new,
               '%s != %s' % (c.state_text('active'), new))
    case.check('stop-new-generation-kept',
               bool(new) and c.exists('state/generations/' + str(new)))
    case.check('stop-old-not-revived',
               not c.exists('state/generations/%s/.running' % old))

    # (c) crash after the new generation was started: the new one answers
    # platform_verify. Deleting it here would delete the running generation.
    c, old, nxt, new = crash_scene('after-start', 'after-start')
    log = c.root / 'rec-start.log'
    r = reconcile(c, log, c.root / 'rec-start.count')
    case.check('start-frozen', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('start-freeze-file', c.exists('state/freeze'))
    case.check('start-scene-kept', c.exists('state/pending.json'))
    case.check('start-no-receipt', c.receipt(nxt) is None)
    case.check('start-active-kept', c.state_text('active') == new,
               '%s != %s' % (c.state_text('active'), new))
    case.check('start-new-generation-kept', bool(new) and
               c.exists('state/generations/%s/.running' % str(new)))


def test_restart_refused_barrier_recovery(case):
    """A crash between the durable receipt and its barrier is completed later.

    The terminal state of a refused attempt is the pair receipt+barrier. The
    receipt is written first, so a crash in that window leaves a receipt that
    proves the outcome but no barrier. Recovery must confirm/write the barrier
    before it cleans up; a barrier that cannot be written keeps the whole
    transaction (no pointer move, no generation drop, no "settled" claim).
    """
    global SUITE
    SUITE = 'restart-refused-barrier'

    def crash_after_receipt(name):
        c = sandbox('rrb-' + name)
        c.publish(c.source(version=2), att(name + '-base'))
        r = c.apply()
        case.check(name + '-base-applied', r.returncode == 0, r.stderr.decode())
        old = c.state_text('active')
        nxt = att(name + '-next')
        c.publish(c.source(version=3, snap_hash='%012x' % 3, name='src3'), nxt)
        crashed = c.apply(hooks=restart_hooks(c), extra={
            'FAKE_RESTART_LOG': str(c.root / 'rrb.log'),
            'FAKE_RESTART_COUNT': str(c.root / 'rrb.count'),
            'FAKE_RESTART_FAILS': 99, 'FAKE_RESTART_FAIL_RC': 3,
            'PM_FAIL_AT': 'restart-refused-barrier'})
        case.check(name + '-crashed', crashed.returncode < 0,
                   'rc=%d %s' % (crashed.returncode, crashed.stderr.decode()))
        case.check(name + '-receipt-written',
                   (c.receipt(nxt) or {}).get('error') == 'restart-refused',
                   str(c.receipt(nxt)))
        case.check(name + '-barrier-missing',
                   not (c.root / 'state' / 'barriers' / nxt).exists())
        case.check(name + '-txn-retained', c.exists('state/pending.json'))
        return c, old, nxt

    # (a) the barrier is written by recovery and the attempt settles.
    c, old, nxt = crash_after_receipt('heal')
    receipt_gen = (c.receipt(nxt) or {}).get('gen')
    r = c.apply(mode='--reconcile-only')
    case.check('heal-exit', r.returncode == 0,
               r.stdout.decode() + r.stderr.decode())
    case.check('heal-no-freeze', not c.exists('state/freeze'))
    barrier = c.root / 'state' / 'barriers' / nxt
    case.check('heal-barrier', barrier.is_file() and
               'attempt=' + nxt in barrier.read_text() and
               'result=failed' in barrier.read_text() and
               'error=restart-refused' in barrier.read_text(),
               barrier.read_text() if barrier.is_file() else 'missing')
    case.check('heal-active-old', c.state_text('active') == old,
               str(c.state_text('active')))
    case.check('heal-pending-cleared', not c.exists('state/pending.json'))
    case.check('heal-new-removed', bool(receipt_gen) and
               not c.exists('state/generations/' + str(receipt_gen)))
    case.check('heal-receipt-kept',
               (c.receipt(nxt) or {}).get('error') == 'restart-refused')

    # (b) the barrier cannot be written: the receipt is durable but the pair is
    # not, so the transaction is kept and the device freezes - never "settled".
    c, old, nxt = crash_after_receipt('blocked')
    receipt_gen = (c.receipt(nxt) or {}).get('gen')
    barriers = c.root / 'state' / 'barriers'
    barriers.mkdir(parents=True, exist_ok=True)
    bar_ro = mount_tmpfs(c, 'rrb-bar-tmpfs', '1m')
    try:
        bind_ro(bar_ro, barriers)
        try:
            r = c.apply(mode='--reconcile-only')
        finally:
            umount(barriers)
    finally:
        umount(bar_ro)
    case.check('blocked-exit', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('blocked-freeze', 'barrier-unproven' in
               (c.state_text('freeze') or ''), str(c.state_text('freeze')))
    case.check('blocked-txn-kept', c.exists('state/pending.json') and
               c.exists('state/claim.json'))
    case.check('blocked-active-kept',
               bool(receipt_gen) and c.state_text('active') == str(receipt_gen),
               '%s != %s' % (c.state_text('active'), receipt_gen))
    case.check('blocked-new-kept', bool(receipt_gen) and
               c.exists('state/generations/' + str(receipt_gen)))
    case.check('blocked-barrier-absent',
               not (barriers / nxt).exists())
    # Writable again: the same durable receipt now completes, so the freeze is
    # a retryable scene, not a lost transaction.
    (c.root / 'state' / 'freeze').unlink()
    r = c.apply(mode='--reconcile-only')
    case.check('blocked-retry-settles', r.returncode == 0,
               r.stdout.decode() + r.stderr.decode())
    case.check('blocked-retry-barrier', (barriers / nxt).is_file() and
               'error=restart-refused' in (barriers / nxt).read_text())
    case.check('blocked-retry-pending-cleared',
               not c.exists('state/pending.json'))
    case.check('blocked-retry-active-old', c.state_text('active') == old,
               str(c.state_text('active')))


def test_attempt_immutable(case):
    """receipts are create-once; attempts are globally unique."""
    global SUITE
    SUITE = 'attempt-immutable'
    state = case.root / 'state'
    script = '. %s; . %s; . %s; S=%s; ' % (
        COMMON / 'contract' / 'state.sh', COMMON / 'contract' / 'digest.sh',
        COMMON / 'contract' / 'receipt.sh', state)
    case.check('state-init', case.reader(script + 'pm_state_init "$S"; echo rc=$?')
               .stdout.strip() == b'rc=0')
    mut = att('mutate1')
    first = script + ('pm_receipt_write "$S" %s v1-aaaaaaaaaaaa dev1 applied "" '
                      '0123456789abcdef "" "" verified; echo rc=$?' % mut)
    case.check('create-once', case.reader(first).stdout.strip() == b'rc=0')
    receipt = state / 'receipts' / (mut + '.json')
    original = receipt.read_bytes()
    second = script + ('pm_receipt_write "$S" %s v1-aaaaaaaaaaaa dev1 failed '
                       'conflict 0123456789abcdef "" "" receipt; echo rc=$?' % mut)
    case.check('conflict-rc', case.reader(second).stdout.strip() == b'rc=3')
    case.check('receipt-untouched', receipt.read_bytes() == original)
    diagnostics = sorted(p.name for p in (state / 'diagnostics').glob(mut + '-*.json'))
    case.check('diagnostic-written', len(diagnostics) == 1, str(diagnostics))
    note = json.loads((state / 'diagnostics' / diagnostics[0]).read_text())
    case.check('diagnostic-shape', note.get('kind') == 'receipt-conflict' and
               note.get('existing', {}).get('result') == 'applied' and
               (note.get('attempted') or {}).get('result') == 'failed', str(note))

    # A committed bundle whose attempt is already owned is skipped untouched.
    c = sandbox('attempt-immutable-bundle')
    src = c.source(version=2)
    attempt = 'c0000000-0000-4000-8000-000000000001'
    c.publish(src, attempt)
    saved = c.root / 'saved-bundle'
    shutil.copytree(c.root / 'inbox' / ('bundle-v2-000000000002-' + attempt), saved)
    c.apply()
    receipt_bytes = (c.root / 'state' / 'receipts' / (attempt + '.json')).read_bytes()
    squatter = c.root / 'inbox' / ('bundle-v9-000000000009-' + attempt)
    shutil.copytree(saved, squatter)
    snapshot_bytes = (squatter / 'bundle.json').read_bytes()
    r = c.apply()
    case.check('squatter-idle', r.returncode == 0 and b'idle' in r.stdout,
               r.stdout.decode())
    case.check('squatter-untouched', (squatter / 'bundle.json').read_bytes() == snapshot_bytes
               and squatter.is_dir())
    case.check('squatter-not-claimed', not any(c.root.glob('inbox/claimed-*')))
    case.check('squatter-receipt-untouched',
               (c.root / 'state' / 'receipts' / (attempt + '.json')).read_bytes() == receipt_bytes)
    attention = (c.root / 'state' / 'attention').read_text()
    case.check('squatter-attention', ('attempt-collision-skipped:' + attempt) in attention,
               attention)


def test_reconcile_order(case):
    """the pending attempt is settled first, then unrelated claims."""
    global SUITE
    SUITE = 'reconcile-order'
    gen_old = '1111111111111111'
    gen_new = '2222222222222222'
    pending_att = att('pending-a')
    foreign = att('foreign-b')
    c = sandbox('reconcile-order-mismatch')
    c.make_generation(gen_old)
    (c.root / 'state' / 'active').write_text(gen_old + '\n')
    pending_fixture(c, pending_att, 'prepared', gen_old, gen_new, version=2)
    (c.root / 'inbox' / ('claimed-' + foreign)).mkdir()
    r = c.apply(mode='--reconcile-only')
    # Two claimed directories were found, so the round settles them and then
    # refuses to start a new transaction.
    case.check('two-claims-block', r.returncode == 10, r.stderr.decode())
    case.check('pending-resolved', not c.exists('state/pending.json'))
    r = c.apply(mode='--reconcile-only')
    case.check('settles', r.returncode == 0, r.stderr.decode())
    case.check('pending-own-receipt',
               (c.receipt(pending_att) or {}).get('error') == 'pre-commit',
               str(c.receipt(pending_att)))
    case.check('pending-not-unknown',
               (c.receipt(pending_att) or {}).get('result') != 'failed' or
               (c.receipt(pending_att) or {}).get('error') != 'unknown')
    # The pending attempt's own scene is settled by its own path (pre-commit),
    # never by the unrelated-claim sweep that writes failed/unknown.
    reason = (c.root / 'state' / 'quarantine' / pending_att / 'reason')
    case.check('pending-own-quarantine-reason',
               reason.exists() and 'reason=pre-commit' in reason.read_text(),
               reason.read_text() if reason.exists() else 'missing')
    case.check('foreign-claimed-settled',
               c.exists('state/quarantine/' + foreign) and
               (c.receipt(foreign) or {}).get('error') == 'unknown')
    case.check('active-kept', c.state_text('active') == gen_old)
    case.check('gen-new-removed', not c.exists('state/generations/' + gen_new))

    # A claimed directory of an already committed attempt is never re-judged:
    # no failure receipt, no quarantine, only the leftover directory is dropped.
    c = sandbox('reconcile-order-committed')
    src = c.source(version=2)
    done = 'eeeeeeee-0000-4000-8000-000000000005'
    c.publish(src, done)
    c.apply()
    receipt_before = (c.root / 'state' / 'receipts' / (done + '.json')).read_bytes()
    # A leftover copy of the committed bundle, as a crash after the commit but
    # before the claim cleanup would leave it. the copy must
    # be provable (same bytes, same attempt/device/snapshot/gen/digests); a
    # hand-made stub is not enough to authorise a drop.
    left = c.root / 'inbox' / ('claimed-' + done)
    left.mkdir()
    claimed_fixture(c, done, version=2)
    other = att('stray-c')
    (c.root / 'inbox' / ('claimed-' + other)).mkdir()
    r = c.apply(mode='--reconcile-only')
    case.check('committed-round-exit', r.returncode == 10,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    case.check('committed-receipt-untouched',
               (c.root / 'state' / 'receipts' / (done + '.json')).read_bytes() ==
               receipt_before)
    case.check('committed-not-quarantined', not c.exists('state/quarantine/' + done))
    case.check('committed-claimed-dropped', not c.exists('inbox/claimed-' + done))
    case.check('stray-settled',
               c.exists('state/quarantine/' + other) and
               (c.receipt(other) or {}).get('error') == 'unknown')
    case.check('committed-active-kept', c.state_text('active') is not None)
    r = c.apply(mode='--reconcile-only')
    case.check('committed-clean-round', r.returncode == 0, r.stderr.decode())


def test_write_failures(case):
    """real terminal write failure and real space refusal."""
    global SUITE
    SUITE = 'write-failure'
    # 1. A read-only receipts directory: the terminal receipt write fails.
    src = case.source(version=2)
    attempt = 'd0000000-0000-4000-8000-000000000001'
    case.publish(src, attempt)
    ro_src = mount_tmpfs(case, 'ro-tmpfs', '1m')
    receipts_dir = case.root / 'state' / 'receipts'
    receipts_dir.mkdir(parents=True, exist_ok=True)
    ro_dir = ro_src / 'receipts'
    ro_dir.mkdir()
    try:
        bind_ro(ro_dir, receipts_dir)
    except Exception:
        umount(ro_src)
        raise
    try:
        r = case.apply()
    finally:
        umount(receipts_dir)
        umount(ro_src)
    case.check('erofs-exit-78', r.returncode == 78,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    case.check('erofs-receipt-failed', b'receipt-write-failed' in r.stderr, r.stderr.decode())
    case.check('erofs-no-switch-undo',
               case.state_text('active') is not None and case.state_json('applied.json') is not None)
    case.check('erofs-scene-kept', case.exists('state/pending.json') and
               any(case.root.glob('inbox/claimed-*')) and
               any((case.root / 'state').glob('work-*')))
    case.check('erofs-no-receipts', not list(receipts_dir.glob('*.json')))
    # Once writable again the transaction settles from the kept scene, and the
    # three records must agree afterwards (receipt / barrier / pending).
    r = case.apply()
    case.check('erofs-recovery', r.returncode == 0, r.stdout.decode() + r.stderr.decode())
    receipt = case.receipt(attempt)
    case.check('erofs-recovery-receipt', (receipt or {}).get('result') == 'applied',
               str(receipt))
    case.check('erofs-recovery-pending-cleared', not case.exists('state/pending.json'))
    case.check('erofs-recovery-barrier-absent',
               not (case.root / 'state' / 'barriers' / attempt).exists())
    case.check('erofs-recovery-scene-cleared',
               not any(case.root.glob('inbox/claimed-*')) and
               not any((case.root / 'state').glob('work-*')))
    case.check('erofs-recovery-single-receipt', len(case.receipts()) == 1,
               str(case.receipts()))

    # 2. A filesystem too small for the 64 MiB reserve: refuse before switching.
    c = sandbox('write-failure-space')
    mnt = mount_tmpfs(c, 'mnt', '4m')
    try:
        state_dir = mnt / 'state'
        inbox_dir = mnt / 'inbox'
        state_dir.mkdir()
        inbox_dir.mkdir()
        (mnt / 'base.json').write_bytes((c.root / 'base.json').read_bytes())
        (mnt / 'params').write_bytes((c.root / 'params').read_bytes())
        src = c.source(version=2)
        rec = c.publish_at(src, 'd0000000-0000-4000-8000-000000000002',
                           inbox_dir, state_dir)
        c.check('space-published', rec['publish_status'] == 'published', str(rec))
        r = c.apply(state=state_dir, inbox=inbox_dir, base=mnt / 'base.json',
                    params=mnt / 'params')
        c.check('space-exit-78', r.returncode == 78,
                'rc=%d %s' % (r.returncode, r.stderr.decode()))
        c.check('space-no-active', not (state_dir / 'active').exists())
        c.check('space-no-applied', not (state_dir / 'applied.json').exists())
        c.check('space-bundle-kept', any(inbox_dir.glob('bundle-*')))
        c.check('space-no-claim', not any(inbox_dir.glob('claimed-*')))
    finally:
        umount(mnt)

    # 3. A read-only generations directory: the generation cannot be written,
    #    so the transaction must stop before the pointer moves.
    c = sandbox('write-failure-generation')
    src = c.source(version=2)
    c.publish(src, 'd0000000-0000-4000-8000-000000000004')
    gens = c.root / 'state' / 'generations'
    gens.mkdir(parents=True, exist_ok=True)
    gen_ro = mount_tmpfs(c, 'gen-tmpfs', '1m')
    try:
        bind_ro(gen_ro, gens)
        try:
            r = c.apply()
        finally:
            umount(gens)
    finally:
        umount(gen_ro)
    # The generation cannot be written, so the receipt cannot be written either:
    # the run stops with the receipt-write exit code and keeps the scene.
    c.check('generation-write-exit', r.returncode == 1,
            'rc=%d %s' % (r.returncode, r.stderr.decode()))
    c.check('generation-write-no-switch', not (c.root / 'state' / 'active').exists())
    c.check('generation-write-no-applied', not (c.root / 'state' / 'applied.json').exists())
    c.check('generation-write-receipt', (c.receipt(
        'd0000000-0000-4000-8000-000000000004') or {}).get('error') == 'unknown')

    # 4. Barrier write fails after the receipt: the scene survives untouched.
    c = sandbox('write-failure-barrier')
    src = c.source(version=2)
    attempt = 'd0000000-0000-4000-8000-000000000005'
    c.publish(src, attempt)
    barriers = c.root / 'state' / 'barriers'
    barriers.mkdir(parents=True, exist_ok=True)
    bar_ro = mount_tmpfs(c, 'bar-tmpfs', '1m')
    try:
        bind_ro(bar_ro, barriers)
        try:
            r = c.apply(extra={'FAKE_VERIFY': 'fail'})
        finally:
            umount(barriers)
    finally:
        umount(bar_ro)
    c.check('barrier-write-exit-78', r.returncode == 78,
            'rc=%d %s' % (r.returncode, r.stderr.decode()))
    c.check('barrier-write-receipt-kept',
            (c.receipt(attempt) or {}).get('error') == 'pre-commit')
    c.check('barrier-write-scene-kept',
            c.exists('state/pending.json') and
            any(c.root.glob('inbox/claimed-*')) and
            any((c.root / 'state').glob('work-*')))
    c.check('barrier-write-generation-kept',
            any((c.root / 'state' / 'generations').glob('[0-9a-f]' * 16)))
    # With barriers writable again the attempt completes from the receipt it
    # already has: the recorded terminal state is finished, not re-committed.
    gen = (c.receipt(attempt) or {}).get('gen')
    r = c.apply()
    c.check('barrier-write-recovery', r.returncode == 0,
            r.stdout.decode() + r.stderr.decode())
    receipt = c.receipt(attempt)
    c.check('barrier-write-recovery-receipt',
            receipt is not None and receipt['result'] == 'failed' and
            receipt['error'] == 'pre-commit', str(receipt))
    c.check('barrier-write-recovery-no-second-receipt', len(c.receipts()) == 1,
            str(c.receipts()))
    c.check('barrier-write-recovery-pending-cleared',
            not c.exists('state/pending.json'))
    c.check('barrier-write-recovery-scene-cleared',
            not any(c.root.glob('inbox/claimed-*')) and
            not any((c.root / 'state').glob('work-*')))
    c.check('barrier-write-recovery-active-cleared', c.state_text('active') is None)
    c.check('barrier-write-recovery-gen-removed',
            gen is not None and not c.exists('state/generations/' + gen))


def test_persistence(case):
    """a failing sync is reported, never 'ok'."""
    global SUITE
    SUITE = 'persistence'
    fake = case.root / 'fakesync'
    fake.mkdir()
    sync = fake / 'sync'
    sync.write_text('#!/bin/sh\nexit 1\n')
    os.chmod(sync, 0o755)
    state = case.root / 'state'
    script = ('PATH=%s:$PATH; . %s; . %s; S=%s; pm_state_write_text "$S/x" value; echo rc=$?'
              % (fake, COMMON / 'contract' / 'state.sh',
                 COMMON / 'contract' / 'digest.sh', state))
    out = case.reader(script)
    case.check('sync-failure-reported', out.stdout.strip().endswith(b'rc=1'), out.stdout.decode())
    case.check('unsynced-record-not-published', not (state / 'x').exists())

    c = sandbox('persistence-publish')
    src = c.source(version=2)
    env = dict(os.environ)
    env['PATH'] = str(fake) + ':' + env.get('PATH', '')
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22', env=env)
    rec = publish.publish_one(str(src), str(c.inventory()), c.device,
                              str(c.root / 'inbox'), str(c.root / 'state'),
                              str(c.root / 'out'), 'eng1', str(PUBLISHER), transport,
                              wait=0, attempt='d0000000-0000-4000-8000-000000000003')
    case.check('publish-sync-failure', rec['publish_status'] == 'failed' and
               rec['error'] == 'sync-failed', str(rec))
    case.check('publish-nothing-committed', not any((c.root / 'inbox').glob('bundle-*')))


def test_generation_inputs(case):
    """materialisation consumes the verified WORK and bundle content."""
    global SUITE
    SUITE = 'generation-inputs'
    driver_lib = COMMON / 'core' / 'apply-v11.sh'
    contract = COMMON / 'contract'
    base = case.root / 'base.json'
    params = case.root / 'params'
    work1 = case.root / 'work1'
    work2 = case.root / 'work2'
    for work, run in ((work1, b'{"version":2,"batches":0}\n'),
                      (work2, b'{"version":2,"batches":7}\n')):
        work.mkdir()
        (work / 'snapshot.json').write_text('{"snapshot_id":"v2-000000000002","version":2}\n')
        (work / 'rules.json').write_text('{"schema_version":1}\n')
        (work / 'devices.json').write_text('{"devices":[]}\n')
        (work / 'run.json').write_bytes(run)
    out1 = case.root / 'cfg1'
    out2 = case.root / 'cfg2'
    # Measurements are the build input now; run.json is delivery metadata only.
    meas1 = case.root / 'meas1.json'
    meas2 = case.root / 'meas2.json'
    meas1.write_text('[{"tag":"n1","score":1,"m":1}]\n')
    meas2.write_text('[{"tag":"n1","score":2,"m":2}]\n')
    driver = ('W=$1; B=$2; P=$3; O=$4; set --; '
              'PM_CONTRACT_DIR=%s PM_LIB_ONLY=1 . %s; '
              'ENGINE=eng1; JQ_BIN=jq; platform_materialize "$W" "$B" "$P" "$O"; echo rc=$?'
              % (contract, driver_lib))
    for work, meas, out in ((work1, meas1, out1), (work2, meas2, out2)):
        done = case.reader('sh -c %s _ %s %s %s %s'
                           % (shell_quote(driver), work, base, params, out),
                           env={'V11_MEASUREMENTS': str(meas)})
        case.check('materialize-%s' % work.name, done.stdout.strip().endswith(b'rc=0'),
                   done.stderr.decode())
    case.check('materialize-differs', out1.exists() and out2.exists() and
               out1.read_bytes() != out2.read_bytes())
    case.check('materialize-sees-measurement', b'"m":2' in out2.read_bytes())
    # The old run.json-as-measurements path is gone: the same measurement over
    # two different run.json documents produces the same config ...
    same = case.root / 'cfg-same'
    done = case.reader('sh -c %s _ %s %s %s %s'
                       % (shell_quote(driver), work2, base, params, same),
                       env={'V11_MEASUREMENTS': str(meas1)})
    case.check('materialize-ignores-run', done.stdout.strip().endswith(b'rc=0') and
               same.read_bytes() == out1.read_bytes(), done.stderr.decode())
    # ... and without an exported measurement there is nothing to build from.
    none = case.root / 'cfg-none'
    done = case.reader('sh -c %s _ %s %s %s %s'
                       % (shell_quote(driver), work1, base, params, none))
    case.check('materialize-refuses-without-measurement',
               done.stdout.strip().endswith(b'rc=1') and not none.exists(),
               done.stdout.decode() + done.stderr.decode())

    def digests(work):
        script = ('. %s; W=%s; B=%s; P=%s; '
                  'pm_digest_bundle_raw32 "$W" dev1 eng1 > %s/raw; '
                  'pm_digest_bundle "$W" dev1 eng1; '
                  'pm_digest_local_inputs %s/raw "$B" "$P" eng1; '
                  'pm_digest_generation %s/raw "$B" "$P" eng1'
                  % (contract / 'digest.sh', work, base, params, case.root,
                     case.root, case.root))
        return case.reader(script).stdout.decode().split()
    d1 = digests(work1)
    d2 = digests(work2)
    case.check('digest-digest-differs', len(d1) == 3 and len(d2) == 3 and d1[0] != d2[0], str(d1 + d2))
    case.check('digest-local-differs', d1[1] != d2[1], str(d1 + d2))
    case.check('digest-generation-differs', d1[2] != d2[2], str(d1 + d2))

    # The shipped engine really hands WORK and the private snapshots over.
    c = sandbox('generation-inputs-apply')
    log = c.root / 'materialize.log'
    src = c.source(version=2)
    c.publish(src, 'e0000000-0000-4000-8000-000000000001')
    r = c.apply(extra={'FAKE_MATERIALIZE_LOG': log})
    case.check('apply-materialize', r.returncode == 0, r.stderr.decode())
    entries = dict(line.split('=', 1) for line in log.read_text().splitlines() if '=' in line)
    case.check('materialize-work-is-verified-copy',
               '/work-' in entries.get('work', ''), str(entries))
    case.check('materialize-base-is-private',
               '/.inputs-' in entries.get('base', ''), str(entries))
    case.check('materialize-params-is-private',
               '/.inputs-' in entries.get('params', ''), str(entries))


def test_state_validation(case):
    """corrupt or inconsistent state freezes, never pointer-rewrites."""
    global SUITE
    SUITE = 'state-validation'

    def seeded(name):
        c = sandbox(name)
        src = c.source(version=2)
        c.publish(src, 'f0000000-0000-4000-8000-000000000001')
        c.apply()
        return c

    c = seeded('state-validation-corrupt')
    (c.root / 'state' / 'applied.json').write_text('{"schema":1,"gen":\n')
    active = c.state_text('active')
    r = c.apply(mode='--reconcile-only')
    case.check('corrupt-applied-freezes', r.returncode == 10, r.stderr.decode())
    case.check('corrupt-applied-freeze-file', c.exists('state/freeze'))
    case.check('corrupt-applied-no-pointer-change', c.state_text('active') == active)

    c = seeded('state-validation-missing-gen')
    applied = c.state_json('applied.json')
    shutil.rmtree(c.root / 'state' / 'generations' / applied['gen'])
    r = c.apply(mode='--reconcile-only')
    case.check('missing-gen-freezes', r.returncode == 10, r.stderr.decode())
    case.check('missing-gen-no-rewrite', (c.state_json('applied.json') or {}).get('gen') == applied['gen'])

    c = seeded('state-validation-meta')
    applied = c.state_json('applied.json')
    meta_path = c.root / 'state' / 'generations' / applied['gen'] / 'meta.json'
    meta = json.loads(meta_path.read_text())
    meta['config_sha256'] = 'f' * 64
    meta_path.write_text(json.dumps(meta) + '\n')
    r = c.apply(mode='--reconcile-only')
    case.check('meta-mismatch-freezes', r.returncode == 10, r.stderr.decode())

    c = seeded('state-validation-installed')
    (c.root / 'state' / 'installed').write_text('not json\n')
    r = c.apply(mode='--reconcile-only')
    case.check('installed-corrupt-freezes', r.returncode == 10, r.stderr.decode())

    # active != applied: the applied generation is re-proved and restored.
    c = seeded('state-validation-diverged')
    applied = c.state_json('applied.json')
    other = '9999999999999999'
    c.make_generation(other, snapshot='v1-000000000001')
    (c.root / 'state' / 'active').write_text(other + '\n')
    r = c.apply(mode='--reconcile-only')
    case.check('diverged-restored', r.returncode == 0, r.stderr.decode())
    case.check('diverged-active-is-applied', c.state_text('active') == applied['gen'])

    c = seeded('state-validation-diverged-fail')
    applied = c.state_json('applied.json')
    other = '8888888888888888'
    c.make_generation(other, snapshot='v1-000000000001')
    (c.root / 'state' / 'active').write_text(other + '\n')
    r = c.apply(mode='--reconcile-only', extra={'FAKE_VERIFY': 'fail'})
    case.check('diverged-fail-freezes', r.returncode == 10, r.stderr.decode())
    case.check('diverged-fail-active-kept', c.state_text('active') == other)

    # applied present but installed gone is backfilled after proof.
    c = seeded('state-validation-installed-backfill')
    (c.root / 'state' / 'installed').unlink()
    r = c.apply(mode='--reconcile-only')
    case.check('installed-backfill', r.returncode == 0 and
               (c.state_json('installed') or {}).get('gen') == c.state_text('active'),
               r.stderr.decode())


def test_path_guard(case):
    """symlinked roots are refused; identity values are validated."""
    global SUITE
    SUITE = 'path-guard'
    real = case.root / 'real-state'
    real.mkdir()
    link = case.root / 'state-link'
    link.symlink_to(real)
    r = case.apply(state=link)
    case.check('symlink-state-refused', r.returncode != 0, r.stdout.decode())
    case.check('symlink-state-untouched', not list(real.iterdir()))

    out = case.reader('. %s; pm_path_secure %s 700; echo rc=$?'
                      % (COMMON / 'contract' / 'state.sh', link))
    case.check('path-secure-symlink', out.stdout.strip().endswith(b'rc=1'))

    c = sandbox('path-guard-mode')
    src = c.source(version=2)
    c.publish(src, 'a1000000-0000-4000-8000-000000000001')
    c.apply()
    case.check('state-mode-0700', (os.stat(c.root / 'state').st_mode & 0o777) == 0o700)
    case.check('inbox-mode-0700', (os.stat(c.root / 'inbox').st_mode & 0o777) == 0o700)

    # The publisher refuses traversal/control-character identity values.
    inbox = c.root / 'inbox'
    stage = inbox / '.stage-bad'
    stage.mkdir()
    (stage / 'bundle.json.tmp').write_text('{}')
    def publisher(snapshot='v2-000000000002', attempt='a1000000-0000-4000-8000-00000000000b',
                  device='dev1'):
        return subprocess.run(['sh', str(PUBLISHER), '--inbox', str(inbox),
                               '--stage', str(stage), '--snapshot', snapshot,
                               '--attempt', attempt, '--device', device,
                               '--engine', 'eng1', '--files',
                               'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(os.environ, JQ_BIN='jq'))
    for label, value in (('traversal', 'v2-../../etc'), ('slash', 'v2-0000000000/2'),
                         ('control', 'v2-0000000000\x012')):
        done = publisher(snapshot=value)
        case.check('publish-%s-refused' % label,
                   done.returncode != 0 and b'PUBLISH-ERROR:invalid-snapshot' in done.stderr,
                   done.stderr.decode())
    done = publisher(attempt='../evil')
    case.check('publish-attempt-refused',
               done.returncode != 0 and b'PUBLISH-ERROR:invalid-attempt' in done.stderr,
               done.stderr.decode())
    done = publisher(device='..')
    case.check('publish-device-refused',
               done.returncode != 0 and b'PUBLISH-ERROR:invalid-device' in done.stderr,
               done.stderr.decode())
    # A duplicate file list is not the formal set.
    done = subprocess.run(['sh', str(PUBLISHER), '--inbox', str(inbox), '--stage', str(stage),
                           '--snapshot', 'v2-000000000002', '--attempt',
                           'a1000000-0000-4000-8000-00000000000c', '--device', 'dev1',
                           '--engine', 'eng1', '--files',
                           'run.json run.json rules.json snapshot.json',
                           '--jq', DEVICE_JQ],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(os.environ))
    case.check('publish-duplicate-files-refused',
               done.returncode != 0 and b'PUBLISH-ERROR:invalid-manifest' in done.stderr,
               done.stderr.decode())


def test_digest_inputs(case):
    """unreadable inputs fail the digest; params are validated."""
    global SUITE
    SUITE = 'digest-inputs'
    contract = COMMON / 'contract'
    work = case.root / 'work'
    work.mkdir()
    (work / 'snapshot.json').write_text('{}\n')
    (work / 'rules.json').write_text('{}\n')
    (work / 'devices.json').write_text('{}\n')
    (work / 'run.json').mkdir()   # a directory is not a readable input
    out = case.reader('. %s; pm_digest_bundle_raw32 %s dev1 eng1 | wc -c'
                      % (contract / 'digest.sh', work))
    case.check('unreadable-input-fails', out.stdout.strip() == b'0', out.stdout.decode())

    big = case.root / 'big'
    big.mkdir()
    (big / 'snapshot.json').write_bytes(b'x' * 8192)
    (big / 'rules.json').write_text('{}\n')
    (big / 'devices.json').write_text('{}\n')
    (big / 'run.json').write_text('{}\n')
    pmroot = case.root / 'pmroot'
    pmroot.mkdir()
    out = case.reader('( ulimit -f 1; PM_TMPROOT=%s . %s; '
                      'pm_digest_bundle_raw32 %s dev1 eng1 ) 2>/dev/null | wc -c'
                      % (pmroot, contract / 'digest.sh', big))
    case.check('short-write-fails', out.stdout.strip() == b'0', out.stdout.decode())
    case.check('no-temp-leftovers', not list(pmroot.glob('.v11-digest-*')),
               str(list(pmroot.glob('.v11-digest-*'))))

    c = sandbox('digest-inputs-params')
    (c.root / 'params').write_bytes(b'port=1080\x00platform=linux\x00')
    src = c.source(version=2)
    c.publish(src, 'a2000000-0000-4000-8000-000000000001')
    r = c.apply()
    case.check('unsorted-params-refused', r.returncode != 0, r.stdout.decode())
    case.check('unsorted-params-nothing-claimed',
               not any(c.root.glob('inbox/claimed-*')) and
               not (c.root / 'state' / 'applied.json').exists())


def test_degraded_round(case):
    """Same-round comparison: only a strictly higher candidate applies; a tie
    keeps the active generation and records skipped/score-not-higher with a
    top-level comparison, null error and the active generation."""
    global SUITE
    SUITE = 'comparison-round'
    c = sandbox('comparison-apply')
    src = c.source(version=2)
    c.publish(src, 'a3000000-0000-4000-8000-000000000001')
    r = c.apply()
    case.check('first-applied', r.returncode == 0, r.stderr.decode())
    first = c.receipt('a3000000-0000-4000-8000-000000000001') or {}
    case.check('first-comparison', (first.get('comparison') or {}).get('decision') == 'apply',
               str(first))
    active_gen = c.state_text('active')
    # Same node path in a new snapshot version: the union retests the path once
    # and equal scores keep the running generation.
    same_nodes = json.loads((src / 'snapshot.json').read_text())['nodes']
    keep_src = c.source(version=3, nodes=same_nodes, name='src-keep')
    c.publish(keep_src, 'a3000000-0000-4000-8000-000000000002')
    r = c.apply()
    case.check('keep-exit', r.returncode == 0, r.stdout.decode() + r.stderr.decode())
    keep = c.receipt('a3000000-0000-4000-8000-000000000002') or {}
    comparison = keep.get('comparison') or {}
    case.check('keep-result', keep.get('result') == 'skipped' and
               keep.get('error') is None, str(keep))
    case.check('keep-stage', keep.get('stage') == 'score-not-higher', str(keep))
    case.check('keep-gen', keep.get('gen') == active_gen, str(keep))
    case.check('keep-comparison',
               set(comparison) == {'candidate', 'current', 'decision'} and
               comparison.get('decision') == 'keep' and
               comparison.get('candidate') == comparison.get('current'),
               str(comparison))
    case.check('keep-active-kept', c.state_text('active') == active_gen)
    case.check('keep-applied-kept',
               c.state_json('applied.json')['attempt'] ==
               'a3000000-0000-4000-8000-000000000001')
    case.check('keep-output', b'skipped:score-not-higher' in r.stdout, r.stdout.decode())
    case.check('keep-no-freeze', not c.exists('state/freeze'))
    # A crash after the keep receipt but before cleanup is recoverable: all six
    # receipt identity fields agree with the claim record (bound to the kept
    # active generation), so reconcile drops the scene without freezing.
    crash = sandbox('comparison-keep-crash')
    csrc = crash.source(version=2)
    crash.publish(csrc, 'a3000000-0000-4000-8000-000000000010')
    r = crash.apply()
    case.check('keep-crash-first', r.returncode == 0, r.stderr.decode())
    cactive = crash.state_text('active')
    same2 = json.loads((csrc / 'snapshot.json').read_text())['nodes']
    crash.publish(crash.source(version=3, nodes=same2, name='keep2'),
                  'a3000000-0000-4000-8000-000000000011')
    r = crash.apply(extra={'PM_FAIL_AT': 'cleanup'})
    case.check('keep-crash-killed', r.returncode < 0, 'rc=%d' % r.returncode)
    rj = crash.receipt('a3000000-0000-4000-8000-000000000011') or {}
    case.check('keep-crash-receipt',
               rj.get('result') == 'skipped' and rj.get('error') is None and
               rj.get('stage') == 'score-not-higher' and rj.get('gen') == cactive and
               (rj.get('comparison') or {}).get('decision') == 'keep', str(rj))
    r = crash.apply(mode='--reconcile-only')
    case.check('keep-crash-reconcile', r.returncode == 0, r.stderr.decode())
    case.check('keep-crash-no-freeze', not crash.exists('state/freeze'))
    case.check('keep-crash-scene-clean',
               not crash.exists('state/claim.json') and
               not any(crash.root.glob('inbox/claimed-*')) and
               not any(crash.root.glob('state/work-*')))
    case.check('keep-crash-receipt-kept',
               (crash.receipt('a3000000-0000-4000-8000-000000000011') or {})
               .get('result') == 'skipped')
    case.check('keep-crash-active-kept', crash.state_text('active') == cactive)
    # An incomplete sample cannot be compared: failed/measure-failed, no switch.
    nxt = c.source(version=4, name='src-incomplete')
    c.publish(nxt, 'a3000000-0000-4000-8000-000000000003')
    incomplete = json.dumps([{'tag': 'probe-0', 'measured': False,
                              'eligible': False, 'reliability': 0,
                              'rtt': None, 'speed': None, 'country': '',
                              'sites': {}}], separators=(',', ':'))
    r = c.apply(extra={'FAKE_MEASURE_BODY': incomplete})
    case.check('incomplete-exit', r.returncode == 1, r.stdout.decode())
    bad = c.receipt('a3000000-0000-4000-8000-000000000003') or {}
    case.check('incomplete-receipt', bad.get('result') == 'failed' and
               bad.get('error') == 'measure-failed', str(bad))
    case.check('incomplete-no-switch', c.state_text('active') == active_gen)
    case.check('incomplete-no-generation',
               len(list((c.root / 'state' / 'generations').iterdir())) == 1)


def test_p2(case):
    """temp root, attention dedup, formal file set."""
    global SUITE
    SUITE = 'p2'
    state = case.root / 'state'
    script = ('PM_CONTRACT_DIR=%s PM_LIB_ONLY=1 . %s; ST=%s; '
              % (COMMON / 'contract', APPLY, state))
    out = case.reader(script + 'pm_note "$ST" "k:one"; pm_note "$ST" "k:one"; '
                      'pm_note "$ST" "k:two"; wc -l < "$ST/attention"')
    case.check('attention-dedup', out.stdout.strip() == b'2', out.stdout.decode())
    lines = (state / 'attention').read_text().splitlines()
    case.check('attention-structured', len(lines) == 2 and
               all(line.split('\t')[1].startswith('k:') for line in lines), str(lines))

    manifest = {'attempt_id': 'a4000000-0000-4000-8000-000000000001'}
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22',
                                  env=dict(os.environ))
    for label, files in (('duplicate', ('run.json', 'run.json', 'rules.json', 'snapshot.json')),
                         ('subset', ('run.json', 'rules.json', 'snapshot.json'))):
        try:
            publish.publish_bundle(transport, case.root, str(case.root / 'inbox'),
                                   str(state), str(PUBLISHER), manifest, files=files,
                                   engine_version='eng1')
            refused = False
        except publish.PublishFailure as failure:
            refused = failure.token == 'invalid-manifest'
        case.check('publish-fileset-%s' % label, refused)

    tmp_root = Path(os.environ.get('PM_TMPROOT') or os.environ['TMPDIR'])
    case.check('no-digest-temp-left', not list(tmp_root.glob('.v11-digest-*')),
               str(list(tmp_root.glob('.v11-digest-*'))))
    case.check('bundle-files-unique', len(set(publish.BUNDLE_FILES)) == 4)


# ============================================ 
def att_env(root, body, env=None, timeout=60):
    """Run a shell snippet with the contract libraries loaded and STATE/INBOX set."""
    prefix = ('. %s; . %s; . %s; . %s; STATE=%s; INBOX=%s; '
              % (COMMON / 'contract' / 'digest.sh', COMMON / 'contract' / 'lock.sh',
                 COMMON / 'contract' / 'receipt.sh', COMMON / 'contract' / 'state.sh',
                 root / 'state', root / 'inbox'))
    e = dict(os.environ)
    if env:
        e.update(env)
    return subprocess.run(['sh', '-c', prefix + body], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=e, timeout=timeout)


def driver_env(root, body, env=None, timeout=60):
    """Run a shell snippet with apply-v11.sh loaded as a library (PM_LIB_ONLY)."""
    prefix = ('PM_CONTRACT_DIR=%s PM_LIB_ONLY=1 . %s; ST=%s; INBOX=%s; '
              'DEVICE=dev1; PLATFORM=linux; ENGINE=eng1; JQ_BIN=jq; '
              % (COMMON / 'contract', APPLY, root / 'state', root / 'inbox'))
    e = dict(os.environ)
    if env:
        e.update(env)
    return subprocess.run(['sh', '-c', prefix + body], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, env=e, timeout=timeout)


# (make_lock/lock_right removed: the flock lock has no owner record)


def test_commit_undecidable(case):
    """an unreadable applied.json freezes; absence means uncommitted."""
    global SUITE
    SUITE = 'commit-undecidable'
    gen_new = '2222222222222222'
    pending_att = att('undecidable')

    # (1) applied.json exists but is invalid, with a pending transaction that
    #     could otherwise be rolled back: freeze and touch nothing.
    c = sandbox('undecidable-invalid')
    c.make_generation(gen_new, attempt=att('gen-new'), snapshot='v2-000000000002')
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    c.write_json('state/pending.json', {
        'schema': 1, 'attempt': pending_att, 'stage': 'switched', 'device_id': 'dev1',
        'snapshot_id': 'v2-000000000002', 'version': 2, 'gen_old': '1111111111111111',
        'gen_new': gen_new, 'bundle_digest': 'sha256:' + 'a' * 64,
        'local_inputs_digest': 'sha256:' + 'b' * 64})
    (c.root / 'state' / 'applied.json').write_text('{"schema":1,"gen":\n')
    r = c.apply(mode='--reconcile-only')
    case.check('invalid-applied-freezes', r.returncode == 10, r.stderr.decode())
    case.check('invalid-applied-freeze-file', c.exists('state/freeze'))
    case.check('invalid-applied-no-receipt', c.receipt(pending_att) is None,
               str(c.receipt(pending_att)))
    case.check('invalid-applied-active-kept', c.state_text('active') == gen_new)
    case.check('invalid-applied-gen-kept', c.exists('state/generations/' + gen_new))
    case.check('invalid-applied-no-restart',
               not c.exists('state/generations/%s/.running' % gen_new))
    case.check('invalid-applied-pending-kept', c.exists('state/pending.json'))

    # (2) applied.json absent: definitely uncommitted, so a first-install
    #     transaction that cannot be proven is stopped and reported pre-commit.
    c = sandbox('undecidable-absent')
    c.make_generation(gen_new, attempt=att('gen-first'))
    (c.root / 'state' / 'active').write_text(gen_new + '\n')
    pending_fixture(c, att('absent-commit'), 'switched', '', gen_new, version=2)
    r = c.apply(mode='--reconcile-only', extra={'FAKE_VERIFY': 'fail'})
    case.check('absent-applied-not-frozen', r.returncode == 0, r.stderr.decode())
    case.check('absent-applied-precommit',
               (c.receipt(att('absent-commit')) or {}).get('error') == 'pre-commit',
               str(c.receipt(att('absent-commit'))))
    case.check('absent-applied-no-freeze', not c.exists('state/freeze'))
    case.check('absent-applied-cleaned', not c.exists('state/generations/' + gen_new))

    # (3) committed recovery re-checks the generation meta before proving it.
    c = sandbox('undecidable-meta')
    src = c.source(version=2)
    committed = 'eeeeeeee-0000-4000-8000-000000000005'
    c.publish(src, committed)
    c.apply()
    applied = c.state_json('applied.json')
    gen = applied['gen']
    receipt_path = c.root / 'state' / 'receipts' / (committed + '.json')
    receipt_before = receipt_path.read_bytes()
    meta_path = c.root / 'state' / 'generations' / gen / 'meta.json'
    meta = json.loads(meta_path.read_text())
    meta['config_sha256'] = 'f' * 64
    meta_path.write_text(json.dumps(meta) + '\n')
    c.write_json('state/pending.json', {
        'schema': 1, 'attempt': committed, 'stage': 'switched', 'device_id': 'dev1',
        'snapshot_id': applied['snapshot_id'], 'version': applied['version'],
        'gen_old': gen, 'gen_new': gen, 'bundle_digest': applied['bundle_digest'],
        'local_inputs_digest': applied['local_inputs_digest']})
    r = c.apply(mode='--reconcile-only')
    case.check('committed-meta-freezes', r.returncode == 10, r.stderr.decode())
    case.check('committed-meta-freeze-file', c.exists('state/freeze'))
    case.check('committed-meta-applied-kept',
               (c.state_json('applied.json') or {}).get('result') == 'applied')
    case.check('committed-meta-receipt-untouched',
               receipt_path.read_bytes() == receipt_before)
    case.check('committed-meta-single-receipt', len(c.receipts()) == 1, str(c.receipts()))


def test_receipt_atomic(case):
    """no hard links means fail closed; a mismatched receipt freezes."""
    global SUITE
    SUITE = 'receipt-atomic'
    # (1) a filesystem without hard links: the record is refused, not written
    #     through the target name.
    c = sandbox('receipt-nolink')
    fake = c.root / 'nolink'
    fake.mkdir()
    shim = fake / 'ln'
    shim.write_text('#!/bin/sh\necho "ln: Operation not supported" >&2\nexit 1\n')
    os.chmod(shim, 0o755)
    out = att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                          'pm_receipt_write "$STATE" %s v1-000000000001 dev1 '
                          'applied "" 0123456789abcdef "" "" verified; echo rc=$?'
                  % att('nolink'), env={'PATH': str(fake) + ':' + os.environ['PATH']})
    case.check('nolink-write-fails', out.stdout.strip().endswith(b'rc=1'),
               out.stdout.decode() + out.stderr.decode())
    case.check('nolink-no-target',
               not (c.root / 'state' / 'receipts' / (att('nolink') + '.json')).exists())
    case.check('nolink-no-partial',
               not list((c.root / 'state' / 'receipts').glob('*')))

    # (2) content matching: same attempt, same terminal state -> match; a
    #     different result/gen -> mismatch.
    c = sandbox('receipt-match')
    digest = 'sha256:' + 'a' * 64
    local = 'sha256:' + 'b' * 64
    a = att('match-1')
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                    'pm_receipt_write "$STATE" %s v1-000000000001 dev1 applied "" '
                    '0123456789abcdef %s %s verified >/dev/null'
            % (a, digest, local))
    out = att_env(c.root, 'pm_receipt_matches "$STATE" %s dev1 v1-000000000001 '
                          '0123456789abcdef %s %s applied; echo rc=$?'
                  % (a, digest, local))
    case.check('match-same', out.stdout.strip().endswith(b'rc=0'), out.stdout.decode())
    out = att_env(c.root, 'pm_receipt_matches "$STATE" %s dev1 v1-000000000001 '
                          '0123456789abcdef %s %s failed; echo rc=$?'
                  % (a, digest, local))
    case.check('match-different-result', out.stdout.strip().endswith(b'rc=1'))
    out = att_env(c.root, 'pm_receipt_matches "$STATE" %s dev1 v1-000000000001 '
                          '1111111111111111 %s %s applied; echo rc=$?'
                  % (a, digest, local))
    case.check('match-different-gen', out.stdout.strip().endswith(b'rc=1'))
    out = att_env(c.root, 'pm_receipt_matches "$STATE" %s dev2 v1-000000000001 '
                          '0123456789abcdef %s %s applied; echo rc=$?'
                  % (a, digest, local))
    case.check('match-different-device', out.stdout.strip().endswith(b'rc=1'))

    # (3) a conflicting existing receipt freezes and keeps the scene; it is
    #     never treated as a successful write.
    c = sandbox('receipt-conflict')
    a = att('conflict-1')
    out = driver_env(c.root, 'pm_state_init "$ST" >/dev/null; '
                             'pm_receipt_at %s v1-000000000001 failed conflict '
                             '0123456789abcdef "" "" switched; echo rc=$?; '
                             'pm_receipt_at %s v1-000000000001 applied "" '
                             '0123456789abcdef "" "" verified; echo rc2=$?'
                     % (a, a))
    words = out.stdout.decode().split()
    case.check('conflict-first-ok', 'rc=0' in words, str(words) + out.stderr.decode())
    case.check('conflict-mismatch-refused', 'rc2=2' in words, str(words))
    case.check('conflict-freeze', (c.root / 'state' / 'freeze').exists())
    receipt = json.loads((c.root / 'state' / 'receipts' / (a + '.json')).read_text())
    case.check('conflict-receipt-kept', receipt['result'] == 'failed' and
               receipt['error'] == 'conflict', str(receipt))
    # The same terminal state is accepted (idempotent recovery).
    out = driver_env(c.root, 'pm_receipt_at %s v1-000000000001 failed conflict '
                             '0123456789abcdef "" "" switched; echo rc=$?' % a)
    case.check('conflict-same-ok', out.stdout.strip().endswith(b'rc=0'), out.stdout.decode())

    # (4) end to end: an apply whose receipt cannot be created on a filesystem
    #     without hard links stops with the scene kept, and settles once the
    #     filesystem supports it again.
    c = sandbox('receipt-nolink-apply')
    src = c.source(version=2)
    attempt = att('nolink-apply')
    c.publish(src, attempt)
    fake = c.root / 'nolink2'
    fake.mkdir()
    shim = fake / 'ln'
    shim.write_text('#!/bin/sh\necho "ln: Operation not supported" >&2\nexit 1\n')
    os.chmod(shim, 0o755)
    env = dict(os.environ)
    env['PATH'] = str(fake) + ':' + env.get('PATH', '')
    r = subprocess.run(['sh', str(APPLY), '--state', str(c.root / 'state'),
                        '--inbox', str(c.root / 'inbox'), '--device', c.device,
                        '--platform', 'linux', '--engine-version', 'eng1',
                        '--base', str(c.root / 'base.json'),
                        '--params', str(c.root / 'params'), '--hooks', str(HOOKS)],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
                       timeout=60)
    case.check('apply-nolink-exit-78', r.returncode == 78,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    case.check('apply-nolink-no-receipt', not c.receipts(), str(c.receipts()))
    case.check('apply-nolink-scene-kept',
               c.exists('state/pending.json') and
               any(c.root.glob('inbox/claimed-*')) and
               any((c.root / 'state').glob('work-*')))
    r = c.apply()
    case.check('apply-nolink-recovery', r.returncode == 0,
               r.stdout.decode() + r.stderr.decode())
    case.check('apply-nolink-recovery-receipt',
               (c.receipt(attempt) or {}).get('result') == 'applied')


def test_publish_commit(case):
    """the publisher re-derives the identity; post-commit flushes are
    reported as committed-unknown, never as undelivered."""
    global SUITE
    SUITE = 'publish-commit'
    attempt = att('pub-1')
    c = sandbox('publish-commit-manifest')
    src = c.source(version=2)
    # Build the bundle by hand so the manifest can be tampered with.
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    manifest = publish.build_device_bundle(src, entry, 'eng1', attempt, build)
    stage = c.root / 'inbox' / ('.stage-' + attempt)
    stage.mkdir()
    for name in publish.BUNDLE_FILES:
        shutil.copyfile(str(build / name), str(stage / name))
    manifest_bytes = (build / 'bundle.json').read_bytes()
    (stage / 'bundle.json.tmp').write_bytes(manifest_bytes)

    def run_publisher(extra_env=None):
        e = dict(os.environ, JQ_BIN='jq')
        if extra_env:
            e.update(extra_env)
        return subprocess.run(['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'),
                               '--stage', str(stage), '--snapshot', manifest['snapshot_id'],
                               '--attempt', attempt, '--device', c.device,
                               '--engine', 'eng1', '--files',
                               'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=e)

    # (a) a tampered size in the manifest is caught even though the sha matches.
    tampered = json.loads(manifest_bytes)
    tampered['files'][0]['size'] = tampered['files'][0]['size'] + 1
    (stage / 'bundle.json.tmp').write_text(json.dumps(tampered) + '\n')
    done = run_publisher()
    case.check('size-mismatch-refused',
               done.returncode != 0 and b'PUBLISH-ERROR:size-mismatch' in done.stderr,
               done.stderr.decode())
    case.check('size-mismatch-no-bundle',
               not (c.root / 'inbox' / ('bundle-%s-%s' % (manifest['snapshot_id'], attempt))).exists())

    # (b) a wrong bundle_digest is caught by the independent recomputation.
    tampered = json.loads(manifest_bytes)
    tampered['bundle_digest'] = 'sha256:' + '0' * 64
    (stage / 'bundle.json.tmp').write_text(json.dumps(tampered) + '\n')
    done = run_publisher()
    case.check('digest-mismatch-refused',
               done.returncode != 0 and b'PUBLISH-ERROR:digest-mismatch' in done.stderr,
               done.stderr.decode())

    # (c) every flush after the commit marker is moved reports committed-unknown
    #     and leaves a claimable bundle.
    syncbin = c.root / 'syncbin'
    syncbin.mkdir()
    (syncbin / 'sync').write_text(
        '#!/bin/sh\n'
        'log=${SYNC_LOG:-/dev/null}\n'
        'printf "%s\\n" "sync:$*" >> "$log"\n'
        'last=\n'
        'for a in "$@"; do last=$a; done\n'
        'if [ -n "${SYNC_FAIL_MATCH:-}" ] && [ "$last" = "$SYNC_FAIL_MATCH" ]; then\n'
        '  n=$(cat "$SYNC_COUNT" 2>/dev/null || echo 0)\n'
        '  n=$((n + 1))\n'
        '  printf "%s\\n" "$n" > "$SYNC_COUNT"\n'
        '  if [ "$n" -gt "${SYNC_FAIL_SKIP:-0}" ]; then\n'
        '    printf "sync: simulated failure\\n" >&2\n'
        '    exit 1\n'
        '  fi\n'
        'fi\n'
        'exec /bin/sync "$@"\n')
    os.chmod(syncbin / 'sync', 0o755)
    target = c.root / 'inbox' / ('bundle-%s-%s' % (manifest['snapshot_id'], attempt))
    points = (
        ('marker', str(target / 'bundle.json'), 0),
        ('target-dir', str(target), 0),
        ('inbox-first', str(c.root / 'inbox'), 0),
        ('inbox-after-stage', str(c.root / 'inbox'), 1),
    )
    for label, match, skip in points:
        if target.exists():
            shutil.rmtree(str(target))
        if stage.exists():
            shutil.rmtree(str(stage))
        stage.mkdir()
        for name in publish.BUNDLE_FILES:
            shutil.copyfile(str(build / name), str(stage / name))
        (stage / 'bundle.json.tmp').write_bytes(manifest_bytes)
        counter = c.root / ('sync-count-' + label)
        env = {'PATH': str(syncbin) + ':' + os.environ['PATH'],
               'SYNC_FAIL_MATCH': match, 'SYNC_FAIL_SKIP': str(skip),
               'SYNC_COUNT': str(counter), 'SYNC_LOG': str(c.root / ('sync-' + label))}
        done = run_publisher(env)
        case.check('postcommit-%s-unknown' % label,
                   done.returncode != 0 and
                   ('PUBLISH-COMMITTED-UNKNOWN:' + attempt).encode() in done.stderr and
                   b'PUBLISH-OK' not in done.stdout,
                   done.stdout.decode() + done.stderr.decode())
        case.check('postcommit-%s-claimable' % label,
                   (target / 'bundle.json').is_file() and
                   all((target / n).is_file() for n in publish.BUNDLE_FILES))
        case.check('postcommit-%s-flush-attempted' % label, counter.exists())
        # The device may claim it even though the controller saw a flush error.
        r = c.apply(mode='--reconcile-only')
        case.check('postcommit-%s-device-sees' % label, r.returncode == 0,
                   r.stderr.decode())

    # (d) the controller records committed-unknown instead of a failure, and
    #     the device can still apply the attempt.
    c = sandbox('publish-commit-controller')
    src = c.source(version=2)
    bid = att('pub-2')
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    manifest = publish.build_device_bundle(src, entry, 'eng1', bid, build)
    target = c.root / 'inbox' / ('bundle-%s-%s' % (manifest['snapshot_id'], bid))
    counter = c.root / 'sync-count'
    env = dict(os.environ)
    env['PATH'] = str(syncbin) + ':' + env.get('PATH', '')
    env.update({'SYNC_FAIL_MATCH': str(target / 'bundle.json'), 'SYNC_FAIL_SKIP': '0',
                'SYNC_COUNT': str(counter)})
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22', env=env)
    record = publish.publish_one(str(src), str(c.inventory()), c.device,
                                 str(c.root / 'inbox'), str(c.root / 'state'),
                                 str(c.root / 'out'), 'eng1', str(PUBLISHER),
                                 transport, wait=0, attempt=bid)
    case.check('controller-committed-unknown',
               record['publish_status'] == 'committed-unknown' and
               record['error'] == 'committed-unknown', str(record))
    r = c.apply()
    case.check('controller-committed-applies', r.returncode == 0, r.stderr.decode())
    case.check('controller-committed-receipt',
               (c.receipt(bid) or {}).get('result') == 'applied', str(c.receipt(bid)))


def test_raw_path(case):
    """a symlink on the caller's path is refused before any chmod."""
    global SUITE
    SUITE = 'raw-path'
    # inbox reached through a symlink that is not the last component
    real = case.root / 'real-inbox'
    real.mkdir()
    os.chmod(real, 0o755)
    (case.root / 'mid').mkdir()
    (case.root / 'mid' / 'push').symlink_to(real)
    before = (os.stat(real).st_mode & 0o777, sorted(p.name for p in real.iterdir()))
    r = case.apply(inbox=case.root / 'mid' / 'push')
    case.check('inbox-symlink-refused', r.returncode != 0, r.stdout.decode())
    after = (os.stat(real).st_mode & 0o777, sorted(p.name for p in real.iterdir()))
    case.check('inbox-symlink-not-chmodded', before[0] == after[0],
               '%o -> %o' % (before[0], after[0]))
    case.check('inbox-symlink-not-touched', before[1] == after[1], str(after[1]))
    case.check('inbox-symlink-no-bundle', not list(real.iterdir()))

    # state reached through a symlinked directory component
    real_state = case.root / 'real-state'
    real_state.mkdir()
    os.chmod(real_state, 0o755)
    (case.root / 'alias').symlink_to(real_state)
    r = case.apply(state=case.root / 'alias' / 'state')
    case.check('state-symlink-refused', r.returncode != 0, r.stdout.decode())
    case.check('state-symlink-not-created', not list(real_state.iterdir()))
    case.check('state-symlink-mode-kept',
               (os.stat(real_state).st_mode & 0o777) == 0o755,
               '%o' % (os.stat(real_state).st_mode & 0o777))

    # the resolved path is accepted (no symlink involved)
    c = sandbox('raw-path-ok')
    src = c.source(version=2)
    c.publish(src, att('raw-ok'))
    r = c.apply()
    case.check('plain-path-applies', r.returncode == 0, r.stderr.decode())


def test_sync_semantics(case):
    """a failing path flush is never downgraded to a global sync."""
    global SUITE
    SUITE = 'sync-semantics'
    reject = case.root / 'rejectsync'
    reject.mkdir()
    (reject / 'sync').write_text(
        '#!/bin/sh\n'
        'if [ "$#" -gt 0 ]; then\n'
        '  printf "sync: unrecognized option \'--\'\\n" >&2\n'
        '  exit 1\n'
        'fi\n'
        'exec /bin/sync\n')
    os.chmod(reject / 'sync', 0o755)
    accept = case.root / 'acceptsync'
    accept.mkdir()
    (accept / 'sync').write_text('#!/bin/sh\nexec /bin/sync "$@"\n')
    os.chmod(accept / 'sync', 0o755)
    ioerr = case.root / 'iosync'
    ioerr.mkdir()
    (ioerr / 'sync').write_text(
        '#!/bin/sh\n'
        'if [ "$#" -gt 0 ]; then echo "sync: Input/output error" >&2; exit 1; fi\n'
        'exit 0\n')
    os.chmod(ioerr / 'sync', 0o755)

    state = case.root / 'state'
    (state).mkdir(exist_ok=True)
    body = 'pm_state_init "$STATE" >/dev/null; pm_state_write_text "$STATE/x" value; echo rc=$?'
    out = att_env(case.root, body, env={'PATH': str(reject) + ':' + os.environ['PATH']})
    case.check('no-silent-global-sync', out.stdout.strip().endswith(b'rc=1'),
               out.stdout.decode())
    case.check('no-record-after-failed-flush', not (state / 'x').exists())
    # the mode comes from the device configuration file
    # <state>/sync-mode; an environment value of the old name is ignored.
    (state / 'sync-mode').write_text('global\n')
    out = att_env(case.root, body, env={'PATH': str(reject) + ':' + os.environ['PATH']})
    case.check('device-config-global', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode())
    case.check('device-config-global-record', (state / 'x').exists())
    out = att_env(case.root, body, env={'PATH': str(reject) + ':' + os.environ['PATH'],
                                        'PM_SYNC_FILE_MODE': 'file'})
    case.check('controller-env-ignored', out.stdout.strip().endswith(b'rc=0'),
               out.stdout.decode())
    # An invalid value is fail-closed: no flush is attempted and the write
    # reports failure (never a silent downgrade to the path form).
    (state / 'sync-mode').write_text('Global\n')
    if (state / 'x').exists():
        (state / 'x').unlink()
    out = att_env(case.root, body, env={'PATH': str(accept) + ':' + os.environ['PATH']})
    case.check('invalid-mode-fail-closed', out.stdout.strip().endswith(b'rc=1'),
               out.stdout.decode())
    case.check('invalid-mode-no-record', not (state / 'x').exists())
    (state / 'sync-mode').unlink()
    out = att_env(case.root, 'pm_sync_probe "$STATE"; echo rc=$?',
                  env={'PATH': str(reject) + ':' + os.environ['PATH']})
    case.check('probe-global', out.stdout.strip().endswith(b'global\nrc=0'),
               out.stdout.decode())
    out = att_env(case.root, 'pm_sync_probe "$STATE"; echo rc=$?',
                  env={'PATH': str(accept) + ':' + os.environ['PATH']})
    case.check('probe-file', out.stdout.strip().endswith(b'file\nrc=0'),
               out.stdout.decode())
    out = att_env(case.root, 'pm_sync_probe "$STATE"; echo rc=$?',
                  env={'PATH': str(ioerr) + ':' + os.environ['PATH']})
    case.check('probe-io-error-undecided', out.stdout.strip().endswith(b'rc=1'),
               out.stdout.decode())

    # I/O-class messages are not "operand rejected".
    for label, message in (('invalid-argument', 'sync: invalid argument'),
                           ('not-supported', 'sync: operation not supported')):
        d = case.root / ('fake-' + label)
        d.mkdir()
        (d / 'sync').write_text(
            '#!/bin/sh\nif [ "$#" -gt 0 ]; then echo "%s" >&2; exit 1; fi\n'
            'exec /bin/sync\n' % message)
        os.chmod(d / 'sync', 0o755)
        out = att_env(case.root, 'pm_sync_probe "$STATE"; echo rc=$?',
                      env={'PATH': str(d) + ':' + os.environ['PATH']})
        case.check('probe-%s-undecided' % label,
                   out.stdout.strip().endswith(b'rc=1'), out.stdout.decode())

    # the publisher has no local reader for the device's state
    # at all - the flush mode is device-only. A FIFO at <state>/sync-mode would
    # block any controller-side read, so the publish must still complete and the
    # device must fail closed with its own token.
    case.check('no-controller-sync-reader',
               not hasattr(publish, 'resolve_sync_mode') and
               not hasattr(publish, 'sync_config_path'))
    c = sandbox('sync-fifo-state')
    src = c.source(version=2)
    os.mkfifo(c.root / 'state' / 'sync-mode')
    record = c.publish(src, att('sync-fifo'))
    case.check('fifo-not-read-by-controller',
               record['publish_status'] == 'failed' and
               record['error'] == 'sync-mode-invalid', str(record))

    # publisher: a failing path flush before the commit is a plain failure
    c = sandbox('sync-publisher')
    src = c.source(version=2)
    attempt = att('sync-pub')
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    manifest = publish.build_device_bundle(src, entry, 'eng1', attempt, build)
    stage = c.root / 'inbox' / ('.stage-' + attempt)
    stage.mkdir()
    for name in publish.BUNDLE_FILES:
        shutil.copyfile(str(build / name), str(stage / name))
    (stage / 'bundle.json.tmp').write_bytes((build / 'bundle.json').read_bytes())
    done = subprocess.run(['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'),
                           '--stage', str(stage), '--snapshot', manifest['snapshot_id'],
                           '--attempt', attempt, '--device', c.device,
                           '--engine', 'eng1', '--files',
                           'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(os.environ, JQ_BIN='jq',
                                   PATH=str(reject) + ':' + os.environ['PATH']))
    case.check('publisher-precommit-sync-fails',
               done.returncode != 0 and b'PUBLISH-ERROR:sync-failed' in done.stderr and
               b'PUBLISH-OK' not in done.stdout, done.stderr.decode())
    case.check('publisher-precommit-no-bundle',
               not (c.root / 'inbox' / ('bundle-%s-%s' % (manifest['snapshot_id'],
                                                          attempt))).exists())



    # Same rejecting sync binary, but the mode is configured 'global' in the
    # device's own state directory: the device reads it, the flush falls back to
    # a whole-system sync and the commit succeeds.
    (c.root / 'state' / 'sync-mode').write_text('global\n')
    done = subprocess.run(['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'),
                           '--stage', str(stage), '--snapshot', manifest['snapshot_id'],
                           '--attempt', attempt, '--device', c.device,
                           '--engine', 'eng1', '--files',
                           'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(os.environ, JQ_BIN='jq',
                                   PATH=str(reject) + ':' + os.environ['PATH']))
    case.check('publisher-config-file-global',
               done.returncode == 0 and ('PUBLISH-OK:' + attempt) in done.stdout.decode(),
               done.stdout.decode() + done.stderr.decode())


def test_attempt_uuid(case):
    """one attempt format (lowercase UUIDv4) on every layer."""
    global SUITE
    SUITE = 'attempt-uuid'
    c = sandbox('attempt-uuid-publisher')
    src = c.source(version=2)
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    bad_ids = ('ABCDEF00-0000-4000-8000-000000000001',
               '00000000-0000-0000-0000-000000000000',
               '2f8c1d40-5f2b-1c7a-9e52-0d1f4b6a8c31',
               'not-a-uuid', 'abcdef00-0000-4000-8000-00000000001')
    for bad in bad_ids:
        manifest = publish.build_device_bundle(src, entry, 'eng1',
                                               att('placeholder'), build)
        stage = c.root / 'inbox' / ('.stage-' + bad)
        stage.mkdir(exist_ok=True)
        for name in publish.BUNDLE_FILES:
            shutil.copyfile(str(build / name), str(stage / name))
        (stage / 'bundle.json.tmp').write_bytes((build / 'bundle.json').read_bytes())
        done = subprocess.run(['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'),
                               '--stage', str(stage), '--snapshot',
                               manifest['snapshot_id'], '--attempt', bad,
                               '--device', c.device, '--engine', 'eng1',
                               '--files', 'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=dict(os.environ, JQ_BIN='jq'))
        case.check('publisher-refuses-%s' % bad[:8],
                   done.returncode != 0 and b'PUBLISH-ERROR:invalid-attempt' in done.stderr,
                   done.stderr.decode())
    # The controller refuses to publish an attempt it did not generate as UUIDv4.
    try:
        publish.publish_one(str(src), str(c.inventory()), c.device,
                            str(c.root / 'inbox'), str(c.root / 'state'),
                            str(c.root / 'out'), 'eng1', str(PUBLISHER),
                            publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                              host='localhost', user='root', port='22',
                                              env=dict(os.environ)),
                            wait=0, attempt='ABCDEF00-0000-4000-8000-000000000001')
        refused = False
    except publish.PublishFailure as failure:
        refused = failure.token == 'invalid-attempt'
    case.check('controller-refuses-uppercase', refused)
    case.check('controller-generated-is-uuid4',
               publish.ATTEMPT_RE.match(str(uuid.uuid4())) is not None)

    # The device ignores a bundle whose attempt id is not UUIDv4.
    c = sandbox('attempt-uuid-device')
    bad = c.root / 'inbox' / 'bundle-v2-000000000002-junk-attempt'
    bad.mkdir()
    for name in ('snapshot.json', 'devices.json', 'rules.json', 'run.json'):
        (bad / name).write_text('{}\n')
    (bad / 'bundle.json').write_text(json.dumps({
        'schema': 1, 'attempt_id': 'junk-attempt', 'snapshot_id': 'v2-000000000002',
        'device_id': 'dev1', 'bundle_digest': 'sha256:' + 'a' * 64,
        'files': [], 'created_at': '2026-11-30T00:00:00Z'}) + '\n')
    r = c.apply()
    case.check('device-idle-on-bad-attempt',
               r.returncode == 0 and b'idle' in r.stdout, r.stdout.decode())
    case.check('device-no-claim', not any(c.root.glob('inbox/claimed-*')))
    case.check('device-no-receipt', c.receipts() == [])


def test_params_vectors(case):
    """params are validated as bytes, not lines."""
    global SUITE
    SUITE = 'params-vectors'
    vectors = {
        'ok': (b'platform=linux\x00port=1080\x00', 0),
        'trailing-nul': (b'platform=linux\x00port=1080\x00\x00', 1),
        'no-terminator': (b'platform=linux\x00port=1080', 1),
        'leading-nul': (b'\x00platform=linux\x00port=1080\x00', 1),
        'empty-entry': (b'platform=linux\x00\x00port=1080\x00', 1),
        'newline': (b'platform=li\nnux\x00port=1080\x00', 1),
        'cr': (b'platform=li\rnux\x00port=1080\x00', 1),
        'bad-key': (b'Platform=linux\x00port=1080\x00', 1),
        'empty-value': (b'platform=\x00port=1080\x00', 1),
        'duplicate': (b'platform=linux\x00platform=linux\x00port=1\x00', 1),
        'unsorted': (b'port=1080\x00platform=linux\x00', 1),
        'missing': (b'platform=linux\x00', 1),
        'empty': (b'', 1),
        'value-with-space': (b'log=/var/log/x y\x00platform=linux\x00port=1\x00', 0),
        'del-byte': (b'platform=linux\x00port=10\x7f80\x00', 1),
    }
    for label, (data, want) in vectors.items():
        path = case.root / ('params-' + label)
        path.write_bytes(data)
        out = case.reader('. %s; PM_TMPROOT=%s pm_digest_params_check %s; echo rc=$?'
                          % (COMMON / 'contract' / 'digest.sh', case.root, path))
        rc = 0 if out.stdout.strip().endswith(b'rc=0') else 1
        case.check('vector-%s' % label, rc == want,
                   '%r -> %s' % (data, out.stdout.decode().strip()))

    # The engine refuses an invalid params file before claiming anything.
    c = sandbox('params-engine')
    (c.root / 'params').write_bytes(b'platform=linux\x00port=1080\x00\x00')
    src = c.source(version=2)
    c.publish(src, att('params-bad'))
    r = c.apply()
    case.check('engine-invalid-params', r.returncode != 0, r.stdout.decode())
    case.check('engine-invalid-nothing-claimed', not any(c.root.glob('inbox/claimed-*')))
    case.check('engine-invalid-no-applied', not c.exists('state/applied.json'))


def test_materialize_four(case):
    """Stage E: identity and build inputs are no longer the same set.

    snapshot/devices/rules are both part of the bundle identity and (with the
    measured ranking) drive the generated config. run.json is only delivery
    metadata: it still changes the bundle identity but never the config.
    Measurements drive the config but are not part of the identity, so they can
    never cause (or prevent) a skip.
    """
    global SUITE
    SUITE = 'materialize-four'
    driver_lib = COMMON / 'core' / 'apply-v11.sh'
    contract = COMMON / 'contract'
    base = case.root / 'base.json'
    params = case.root / 'params'
    driver = ('W=$1; B=$2; P=$3; O=$4; set --; '
              'PM_CONTRACT_DIR=%s PM_LIB_ONLY=1 . %s; '
              'ENGINE=eng1; JQ_BIN=jq; platform_materialize "$W" "$B" "$P" "$O"; '
              'echo rc=$?' % (contract, driver_lib))
    meas = case.root / 'measure.json'
    meas.write_text('[{"tag":"n1","score":1}]\n')
    variants = {
        'snapshot.json': (b'{"snapshot_id":"v2-000000000002","version":2}\n',
                          b'{"snapshot_id":"v2-000000000002","version":2,"x":1}\n'),
        'devices.json': (b'{"devices":[]}\n', b'{"devices":[{"id":"dev1"}]}\n'),
        'rules.json': (b'{"schema_version":1}\n', b'{"schema_version":1,"x":2}\n'),
        'run.json': (b'{"version":2,"batches":0}\n', b'{"version":2,"batches":7}\n'),
    }
    for name, (one, two) in variants.items():
        works = []
        outs = []
        for index, body in ((1, one), (2, two)):
            work = case.root / ('work-%s-%d' % (name.split('.')[0], index))
            work.mkdir(exist_ok=True)
            for other in variants:
                (work / other).write_text(
                    (one if other == name else variants[other][0]).decode())
            (work / name).write_bytes(body)
            out = case.root / ('cfg-%s-%d' % (name.split('.')[0], index))
            done = case.reader('sh -c %s _ %s %s %s %s'
                               % (shell_quote(driver), work, base, params, out),
                               env={'V11_MEASUREMENTS': str(meas)})
            case.check('materialize-run-%s-%d' % (name.split('.')[0], index),
                       done.stdout.strip().endswith(b'rc=0'), done.stderr.decode())
            works.append(work)
            outs.append(out)
        # identity: the bundle digest changes.
        digests = []
        for work in works:
            out = case.reader('. %s; pm_digest_bundle %s dev1 eng1'
                              % (contract / 'digest.sh', work))
            digests.append(out.stdout.decode().strip())
        case.check('identity-%s' % name.split('.')[0],
                   digests[0] and digests[1] and digests[0] != digests[1], str(digests))
        if name == 'run.json':
            # Delivery metadata only: a different run.json never changes what
            # the device builds.
            case.check('output-runjson-is-metadata',
                       outs[0].exists() and outs[1].exists() and
                       outs[0].read_bytes() == outs[1].read_bytes())
        else:
            # output: the materialised configuration changes.
            case.check('output-%s' % name.split('.')[0],
                       outs[0].exists() and outs[1].exists() and
                       outs[0].read_bytes() != outs[1].read_bytes())

    # Measurements drive the config but never the bundle identity.
    work = case.root / 'work-meas'
    work.mkdir(exist_ok=True)
    for other in variants:
        (work / other).write_text(variants[other][0].decode())
    m2 = case.root / 'measure2.json'
    m2.write_text('[{"tag":"n1","score":2}]\n')
    a = case.root / 'cfg-m1'
    b = case.root / 'cfg-m2'
    for mfile, out in ((meas, a), (m2, b)):
        done = case.reader('sh -c %s _ %s %s %s %s'
                           % (shell_quote(driver), work, base, params, out),
                           env={'V11_MEASUREMENTS': str(mfile)})
        case.check('materialize-measurement-%s' % out.name,
                   done.stdout.strip().endswith(b'rc=0'), done.stderr.decode())
    case.check('output-measurement', a.read_bytes() != b.read_bytes())
    d = case.reader('. %s; pm_digest_bundle %s dev1 eng1'
                    % (contract / 'digest.sh', work))
    case.check('identity-measurement-not-in-bundle', bool(d.stdout.strip()))


def test_write_recovery_consistency(case):
    """after a real write failure the recovery is exact, not '0 or 1'."""
    global SUITE
    SUITE = 'write-recovery'
    # (1) receipt write failure: the kept scene settles to exactly one terminal
    #     receipt, with no leftover pending/claim/claimed/work.
    src = case.source(version=2)
    attempt = att('wr-receipt')
    case.publish(src, attempt)
    ro_src = mount_tmpfs(case, 'ro2-tmpfs', '1m')
    receipts_dir = case.root / 'state' / 'receipts'
    receipts_dir.mkdir(parents=True, exist_ok=True)
    ro_dir = ro_src / 'receipts'
    ro_dir.mkdir()
    bind = subprocess.run(['mount', '--bind', str(ro_dir), str(receipts_dir)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if bind.returncode != 0:
        umount(ro_src)
        raise RuntimeError('bind mount failed: %s' % bind.stderr.decode())
    remount = subprocess.run(['mount', '-o', 'remount,ro,bind', str(receipts_dir)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if remount.returncode != 0:
        umount(receipts_dir)
        umount(ro_src)
        raise RuntimeError('remount ro failed: %s' % remount.stderr.decode())
    try:
        r = case.apply()
    finally:
        umount(receipts_dir)
        umount(ro_src)
    case.check('receipt-fail-exit', r.returncode == 78,
               'rc=%d %s' % (r.returncode, r.stderr.decode()))
    case.check('receipt-fail-scene',
               case.exists('state/pending.json') and
               any(case.root.glob('inbox/claimed-*')) and
               any((case.root / 'state').glob('work-*')))
    case.check('receipt-fail-no-receipt', not list(receipts_dir.glob('*.json')))
    r = case.apply()
    case.check('receipt-recovery-exit', r.returncode == 0,
               r.stdout.decode() + r.stderr.decode())
    case.check('receipt-recovery-receipt',
               (case.receipt(attempt) or {}).get('result') == 'applied')
    case.check('receipt-recovery-consistent',
               not case.exists('state/pending.json') and
               not any(case.root.glob('inbox/claimed-*')) and
               not any((case.root / 'state').glob('work-*')) and
               not list((case.root / 'state' / 'barriers').glob('*')))

    # (2) barrier write failure after the receipt: the receipt already ended the
    #     attempt, so recovery completes that terminal state instead of
    #     committing again or writing a second record.
    c = sandbox('write-recovery-barrier')
    src = c.source(version=2)
    attempt = att('wr-barrier')
    c.publish(src, attempt)
    barriers = c.root / 'state' / 'barriers'
    barriers.mkdir(parents=True, exist_ok=True)
    bar_ro = mount_tmpfs(c, 'bar2-tmpfs', '1m')
    bind = subprocess.run(['mount', '--bind', str(bar_ro), str(barriers)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if bind.returncode != 0:
        umount(bar_ro)
        raise RuntimeError('bind mount failed: %s' % bind.stderr.decode())
    remount = subprocess.run(['mount', '-o', 'remount,ro,bind', str(barriers)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if remount.returncode != 0:
        umount(barriers)
        umount(bar_ro)
        raise RuntimeError('remount ro failed: %s' % remount.stderr.decode())
    try:
        r = c.apply(extra={'FAKE_VERIFY': 'fail'})
    finally:
        umount(barriers)
        umount(bar_ro)
    c.check('barrier-fail-exit', r.returncode == 78,
            'rc=%d %s' % (r.returncode, r.stderr.decode()))
    c.check('barrier-fail-receipt',
            (c.receipt(attempt) or {}).get('error') == 'pre-commit')
    gen = (c.receipt(attempt) or {}).get('gen')
    c.check('barrier-fail-scene',
            c.exists('state/pending.json') and any(c.root.glob('inbox/claimed-*')))
    r = c.apply()
    c.check('barrier-recovery-exit', r.returncode == 0,
            r.stdout.decode() + r.stderr.decode())
    receipt = c.receipt(attempt)
    c.check('barrier-recovery-receipt-kept',
            receipt is not None and receipt['error'] == 'pre-commit' and
            receipt['result'] == 'failed', str(receipt))
    c.check('barrier-recovery-active-cleared', c.state_text('active') is None)
    c.check('barrier-recovery-gen-removed',
            gen is not None and not c.exists('state/generations/' + gen))
    c.check('barrier-recovery-consistent',
            not c.exists('state/pending.json') and
            not any(c.root.glob('inbox/claimed-*')) and
            not any((c.root / 'state').glob('work-*')))
    c.check('barrier-recovery-no-new-receipts', len(c.receipts()) == 1, str(c.receipts()))
    r = c.apply(mode='--reconcile-only')
    c.check('barrier-recovery-idempotent', r.returncode == 0, r.stderr.decode())
    c.check('barrier-recovery-still-one', len(c.receipts()) == 1, str(c.receipts()))




# ============================================ 
def test_freeze_first(case):
    """freeze is honoured before any reconciliation or write."""
    global SUITE
    SUITE = 'freeze-first'
    c = sandbox('freeze-first-pending')
    gen_old = '1111111111111111'
    c.make_generation(gen_old)
    (c.root / 'state' / 'active').write_text(gen_old + '\n')
    att_p = att('ff-pending')
    c.write_json('state/pending.json', {
        'schema': 1, 'attempt': att_p, 'stage': 'prepared', 'device_id': 'dev1',
        'snapshot_id': 'v2-000000000002', 'version': 2, 'gen_old': gen_old,
        'gen_new': '2222222222222222', 'bundle_digest': 'sha256:' + 'a' * 64,
        'local_inputs_digest': 'sha256:' + 'b' * 64})
    (c.root / 'inbox' / ('claimed-' + att_p)).mkdir()
    (c.root / 'state' / 'freeze').write_text('operator\n')
    r = c.apply()
    case.check('freeze-exit-10', r.returncode == 10,
               r.stdout.decode() + r.stderr.decode())
    case.check('freeze-pending-kept', c.exists('state/pending.json'))
    case.check('freeze-claimed-kept', c.exists('inbox/claimed-' + att_p))
    case.check('freeze-no-receipt', c.receipt(att_p) is None)
    case.check('freeze-content-kept', c.state_text('freeze') == 'operator')

    # A ready bundle is not claimed or applied while frozen either.
    c = sandbox('freeze-first-ready')
    src = c.source(version=2)
    c.publish(src, att('ff-ready'))
    (c.root / 'state' / 'freeze').write_text('operator\n')
    r = c.apply()
    case.check('freeze-ready-exit', r.returncode == 10, r.stdout.decode())
    case.check('freeze-ready-no-apply', not c.exists('state/applied.json'))
    case.check('freeze-ready-bundle-kept', any(c.root.glob('inbox/bundle-*')))
    case.check('freeze-ready-no-claim', not any(c.root.glob('inbox/claimed-*')))


def test_applied_classification(case):
    """only a genuinely absent applied.json is 'none'; anything else
    that is not a readable valid regular file is 'invalid' (freeze)."""
    global SUITE
    SUITE = 'applied-class'
    gen = '0123456789abcdef'
    valid = {'schema': 1, 'device_id': 'dev1', 'snapshot_id': 'v1-000000000001',
             'version': 1, 'gen': gen, 'attempt': att('applied-valid'),
             'bundle_digest': 'sha256:' + 'a' * 64,
             'local_inputs_digest': 'sha256:' + 'b' * 64,
             'result': 'applied', 'at': '2026-11-30T00:00:00Z'}

    def classify(setup):
        c = sandbox('applied-class-' + setup.__name__)
        c.make_generation(gen)
        setup(c)
        out = driver_env(c.root, 'pm_applied_state')
        return out.stdout.strip()

    def absent(c):
        pass

    def directory(c):
        (c.root / 'state' / 'applied.json').mkdir()

    def dangling(c):
        (c.root / 'state' / 'applied.json').symlink_to(c.root / 'nope')

    def symlink(c):
        real = c.root / 'real-applied.json'
        real.write_text(json.dumps(valid) + '\n')
        (c.root / 'state' / 'applied.json').symlink_to(real)

    def fifo(c):
        os.mkfifo(c.root / 'state' / 'applied.json')

    def badjson(c):
        (c.root / 'state' / 'applied.json').write_text('{ not json')

    def ok(c):
        (c.root / 'state' / 'applied.json').write_text(json.dumps(valid) + '\n')

    for setup, want in ((absent, 'none'), (directory, 'invalid'),
                        (dangling, 'invalid'), (symlink, 'invalid'),
                        (fifo, 'invalid'), (badjson, 'invalid'), (ok, 'ok')):
        got = classify(setup)
        case.check('state-%s-%s' % (setup.__name__, want), got == want.encode(), got)

    # End to end: a directory at applied.json freezes instead of meaning 'none'.
    c = sandbox('applied-class-e2e')
    (c.root / 'state' / 'applied.json').mkdir()
    r = c.apply(mode='--reconcile-only')
    case.check('dir-applied-freezes', r.returncode == 10, r.stderr.decode())
    case.check('dir-applied-freeze-file', c.exists('state/freeze'))


def test_receipt_fields(case):
    """every identity field is compared; empty is never a wildcard."""
    global SUITE
    SUITE = 'receipt-fields'
    c = sandbox('receipt-fields')
    a = att('rf')
    digest = 'sha256:' + 'a' * 64
    local = 'sha256:' + 'b' * 64
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                    'pm_receipt_write "$STATE" %s v1-000000000001 dev1 failed conflict '
                    '0123456789abcdef %s %s verified >/dev/null' % (a, digest, local))

    def match(**kw):
        args = dict(attempt=a, device='dev1', snap='v1-000000000001',
                    gen='0123456789abcdef', bundle=digest, local=local,
                    result='failed', error='conflict')
        args.update(kw)
        body = ('pm_receipt_matches "$STATE" %s %s %s %s %s %s %s %s; echo rc=$?' %
                (shell_quote(args['attempt']), shell_quote(args['device']),
                 shell_quote(args['snap']), shell_quote(args['gen']),
                 shell_quote(args['bundle']), shell_quote(args['local']),
                 shell_quote(args['result']), shell_quote(args['error'])))
        return att_env(c.root, body).stdout.strip().endswith(b'rc=0')

    case.check('fields-all-match', match())
    case.check('fields-device', not match(device='dev2'))
    case.check('fields-snapshot', not match(snap='v2-000000000002'))
    case.check('fields-gen', not match(gen='1111111111111111'))
    case.check('fields-bundle', not match(bundle='sha256:' + 'c' * 64))
    case.check('fields-local', not match(local='sha256:' + 'd' * 64))
    case.check('fields-result', not match(result='applied'))
    case.check('fields-error', not match(error='unknown'))
    # Empty expected values are compared (null), not skipped.
    case.check('fields-empty-gen-not-skipped', not match(gen=''))
    case.check('fields-empty-bundle-not-skipped', not match(bundle=''))
    case.check('fields-missing-receipt', not match(attempt=att('rf-other')))


def test_recovery_consistency(case):
    """a receipt only drops/settles evidence it actually describes."""
    global SUITE
    SUITE = 'recovery-consistency'

    a = att('rc-claimed')
    c = sandbox('recovery-claimed-mismatch')
    d = c.root / 'inbox' / ('claimed-' + a)
    d.mkdir()
    (d / 'snapshot.json').write_text('{"snapshot_id":"v2-000000000002"}\n')
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                    'v3-000000000003 dev1 applied "" 0123456789abcdef "" "" verified '
                    '>/dev/null' % a)
    before = (c.root / 'state' / 'receipts' / (a + '.json')).read_bytes()
    r = c.apply(mode='--reconcile-only')
    case.check('claimed-mismatch-exit', r.returncode == 10, r.stderr.decode())
    case.check('claimed-mismatch-freeze', c.exists('state/freeze'))
    case.check('claimed-mismatch-kept', d.is_dir())
    case.check('claimed-mismatch-receipt-kept',
               (c.root / 'state' / 'receipts' / (a + '.json')).read_bytes() == before)

    a2 = att('rc-undecidable')
    c = sandbox('recovery-claimed-undecidable')
    d = c.root / 'inbox' / ('claimed-' + a2)
    d.mkdir()
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                    'v1-000000000001 dev1 failed unknown "" "" "" "" claimed >/dev/null' % a2)
    r = c.apply(mode='--reconcile-only')
    case.check('claimed-undecidable-exit', r.returncode == 10, r.stderr.decode())
    case.check('claimed-undecidable-kept', d.is_dir())

    a3 = att('rc-pending')
    c = sandbox('recovery-pending-mismatch')
    gen_old = '1111111111111111'
    c.make_generation(gen_old)
    (c.root / 'state' / 'active').write_text(gen_old + '\n')
    c.write_json('state/pending.json', {
        'schema': 1, 'attempt': a3, 'stage': 'prepared', 'device_id': 'dev1',
        'snapshot_id': 'v2-000000000002', 'version': 2, 'gen_old': gen_old,
        'gen_new': '2222222222222222', 'bundle_digest': 'sha256:' + 'a' * 64,
        'local_inputs_digest': 'sha256:' + 'b' * 64})
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                    'v3-000000000003 dev1 failed pre-commit "" "" "" "" prepared '
                    '>/dev/null' % a3)
    r = c.apply(mode='--reconcile-only')
    case.check('pending-mismatch-exit', r.returncode == 10, r.stderr.decode())
    case.check('pending-mismatch-freeze', c.exists('state/freeze'))
    case.check('pending-mismatch-kept', c.exists('state/pending.json'))

    # Control: a fully provable leftover of a terminated attempt is dropped.
    a4 = att('rc-consistent')
    c = sandbox('recovery-claimed-consistent')
    manifest, local = claimed_fixture(c, a4, version=1)
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                    'pm_receipt_write "$STATE" %s %s dev1 applied "" '
                    '0123456789abcdef %s %s verified >/dev/null'
             % (a4, shell_quote(manifest['snapshot_id']),
                shell_quote(manifest['bundle_digest']), shell_quote(local)))
    r = c.apply(mode='--reconcile-only')
    case.check('claimed-consistent-exit', r.returncode == 0, r.stderr.decode())
    case.check('claimed-consistent-dropped', not c.exists('inbox/claimed-' + a4))

    # ... but a claim record without the generation (or any other field) is not
    # "close enough": freeze and keep the directory.
    a5 = att('rc-claim-incomplete')
    c = sandbox('recovery-claim-incomplete')
    manifest, local = claimed_fixture(c, a5, version=1)
    record = json.loads((c.root / 'state' / 'claim.json').read_text())
    record['gen'] = None
    c.write_json('state/claim.json', record)
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                    'pm_receipt_write "$STATE" %s %s dev1 applied "" '
                    '0123456789abcdef %s %s verified >/dev/null'
             % (a5, shell_quote(manifest['snapshot_id']),
                shell_quote(manifest['bundle_digest']), shell_quote(local)))
    r = c.apply(mode='--reconcile-only')
    case.check('claim-incomplete-exit', r.returncode == 10, r.stderr.decode())
    case.check('claim-incomplete-kept', c.exists('inbox/claimed-' + a5))
    case.check('claim-incomplete-freeze', c.exists('state/freeze'))


def test_recovery_receipt_strict(case):
    """a receipt settles a pending/claimed scene only when all
    six identity fields are present and equal. Missing/conflicting/unprovable
    evidence freezes and keeps everything; an empty value is never a wildcard."""
    global SUITE
    SUITE = 'recovery-strict'
    gen_old = '1111111111111111'
    gen_new = '2222222222222222'

    def scene(tag, attempt, override):
        c = sandbox('strict-' + tag)
        c.make_generation(gen_old)
        (c.root / 'state' / 'active').write_text(gen_old + '\n')
        # pending + claim + claimed bundle are all present and
        # provable, exactly as a real interrupted transaction leaves them; only
        # the receipt is varied.
        manifest, local = pending_fixture(c, attempt, 'prepared', gen_old, gen_new,
                                          version=2)
        fields = {'gen': gen_new, 'bundle': manifest['bundle_digest'], 'local': local}
        fields.update(override)
        att_env(c.root,
                'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                '%s dev1 failed pre-commit %s %s %s prepared >/dev/null'
                % (attempt, shell_quote(manifest['snapshot_id']),
                   shell_quote(fields['gen']), shell_quote(fields['bundle']),
                   shell_quote(fields['local'])))
        before = (c.root / 'state' / 'receipts' / (attempt + '.json')).read_bytes()
        r = c.apply(mode='--reconcile-only')
        return c, r, before, attempt

    # (a) same attempt/snapshot/device, different bundle digest.
    a = att('strict-bundle')
    c, r, before, _ = scene('bundle', a, {'bundle': 'sha256:' + 'c' * 64})
    case.check('bundle-diff-exit', r.returncode == 10, r.stderr.decode())
    case.check('bundle-diff-freeze', c.exists('state/freeze'))
    case.check('bundle-diff-pending-kept', c.exists('state/pending.json'))
    case.check('bundle-diff-claimed-kept', c.exists('inbox/claimed-' + a))
    case.check('bundle-diff-receipt-untouched',
               (c.root / 'state' / 'receipts' / (a + '.json')).read_bytes() == before)

    # (b) same everything, but the receipt records no generation (null).
    b = att('strict-gen')
    c, r, before, _ = scene('gen', b, {'gen': ''})
    case.check('gen-null-exit', r.returncode == 10, r.stderr.decode())
    case.check('gen-null-pending-kept', c.exists('state/pending.json'))
    case.check('gen-null-freeze', c.exists('state/freeze'))

    # (c) same everything, but local_inputs_digest is missing (null).
    d = att('strict-local')
    c, r, before, _ = scene('local', d, {'local': ''})
    case.check('local-null-exit', r.returncode == 10, r.stderr.decode())
    case.check('local-null-claimed-kept', c.exists('inbox/claimed-' + d))
    case.check('local-null-freeze', c.exists('state/freeze'))

    # (d) control: all six match -> settled, receipt kept byte-identical.
    e = att('strict-ok')
    c, r, before, _ = scene('ok', e, {})
    case.check('all-match-exit', r.returncode == 0, r.stderr.decode())
    case.check('all-match-pending-gone', not c.exists('state/pending.json'))
    case.check('all-match-claimed-gone', not c.exists('inbox/claimed-' + e))
    case.check('all-match-receipt-kept',
               (c.root / 'state' / 'receipts' / (e + '.json')).read_bytes() == before)
    case.check('all-match-no-freeze', not c.exists('state/freeze'))

    # (e) a claimed directory whose bytes do not match the claim record's
    #     bundle digest is not the leftover copy: freeze and keep it.
    f = att('strict-bytes')
    c = sandbox('strict-bytes')
    manifest, flocal = claimed_fixture(c, f, version=1)
    (c.root / 'inbox' / ('claimed-' + f) / 'rules.json').write_bytes(b'{"tampered":1}\n')
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; '
                    'pm_receipt_write "$STATE" %s %s dev1 applied "" '
                    '0123456789abcdef %s %s verified >/dev/null'
             % (f, shell_quote(manifest['snapshot_id']),
                shell_quote(manifest['bundle_digest']), shell_quote(flocal)))
    r = c.apply(mode='--reconcile-only')
    case.check('bytes-exit', r.returncode == 10, r.stderr.decode())
    case.check('bytes-kept', c.exists('inbox/claimed-' + f))
    case.check('bytes-freeze', c.exists('state/freeze'))


def test_inflight_barrier(case):
    """a started commit is persisted per device; a later call
    settles or observes it and never generates a new attempt while it is open."""
    global SUITE
    SUITE = 'inflight'
    c = sandbox('inflight-block')
    src = c.source(version=2)
    first = att('inflight-1')
    log = c.root / 'transport.log'
    saved = dict(os.environ)
    os.environ['FAKE_TRANSPORT_LOG'] = str(log)
    os.environ['FAKE_SSH_EMPTY_COMMIT'] = '1'
    try:
        record = c.publish(src, first)
    finally:
        os.environ.clear()
        os.environ.update(saved)
    case.check('commit-unknown', record['publish_status'] == 'committed-unknown',
               str(record))
    intent = c.root / 'out' / '_inflight' / 'dev1.json'
    case.check('inflight-persisted', intent.is_file())
    stored = json.loads(intent.read_text())
    case.check('inflight-attempt', stored.get('attempt') == first, str(stored))
    case.check('inflight-evidence', isinstance(stored.get('evidence'), str) and
               stored['evidence'].endswith('.stage-' + first), str(stored))

    calls_before = [line for line in log.read_text().splitlines() if 'publish.sh' in line]

    # A second call without an explicit attempt must refuse to mint one.
    try:
        c.publish_auto(src)
        blocked = None
    except publish.PublishInFlight as failure:
        blocked = failure
    case.check('redelivery-blocked', blocked is not None and
               blocked.token == 'redelivery-blocked', repr(blocked))
    case.check('blocked-reports-attempt', blocked is not None and blocked.attempt == first)
    calls_after = [line for line in log.read_text().splitlines() if 'publish.sh' in line]
    case.check('blocked-no-new-commit', len(calls_after) == len(calls_before),
               '\n'.join(calls_after))
    stages = sorted(p.name for p in c.root.glob('inbox/.stage-*'))
    case.check('blocked-no-new-stage', stages == ['.stage-' + first], str(stages))

    # A restarted controller process hits the same on-disk barrier: run the CLI.
    probes_before = len(log.read_text().splitlines())
    cli = subprocess.run(
        [sys.executable, str(LIBV11 / 'publish.py'),
         '--bundle', str(src), '--devices', str(c.inventory()),
         '--device', c.device, '--inbox', str(c.root / 'inbox'),
         '--state', str(c.root / 'state'), '--out', str(c.root / 'out'),
         '--engine-version', 'eng1', '--publisher-script', str(PUBLISHER),
         '--ssh', str(FAKE_SSH), '--scp', str(FAKE_SCP)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=dict(os.environ, FAKE_TRANSPORT_LOG=str(log)))
    case.check('restart-refused', cli.returncode == 3, cli.stderr.decode())
    case.check('restart-token', b'redelivery-blocked' in cli.stderr, cli.stderr.decode())
    new_lines = log.read_text().splitlines()[probes_before:]
    case.check('restart-one-probe', len(new_lines) == 1, '\n'.join(new_lines))
    case.check('restart-probe-receipt',
               len(new_lines) == 1 and new_lines[0].startswith('SSH') and
               ('receipts/' + first + '.json') in new_lines[0], '\n'.join(new_lines))

    # When the device later produces the receipt, the attempt is settled and a
    # new delivery may proceed. the receipt must be valid and
    # match the inflight identity, including the bundle digest.
    stored = json.loads(intent.read_text())
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                    '%s dev1 failed unknown 0123456789abcdef %s sha256:%s switched >/dev/null'
             % (first, shell_quote(stored['snapshot_id']),
                shell_quote(stored['bundle_digest']), 'b' * 64))
    record2 = c.publish_auto(src)
    case.check('settled-then-publish', record2['publish_status'] == 'published',
               str(record2))
    case.check('settled-new-attempt', record2['attempt'] != first, str(record2))
    # The old barrier is gone, replaced by the new attempt's barrier: a
    # published attempt keeps its inflight record until its own receipt.
    case.check('inflight-replaced',
               intent.is_file() and
               json.loads(intent.read_text()).get('attempt') == record2['attempt'],
               intent.read_text() if intent.is_file() else 'missing')
    case.check('inflight-new-awaiting',
               json.loads(intent.read_text()).get('status') == 'published-awaiting-receipt',
               intent.read_text())
    settle_record = json.loads((c.root / 'out' / 'dev1.json').read_text())
    case.check('settled-record', settle_record['attempt'] == record2['attempt'])


def test_lock_inherit(case):
    """hooks must not inherit the lock descriptor; a child that
    does inherit it keeps the lock alive after the holder dies."""
    global SUITE
    SUITE = 'lock-inherit'
    lib = COMMON / 'contract' / 'lock.sh'
    state = case.root / 'state'
    state.mkdir(parents=True, exist_ok=True)
    lock = state / 'apply.lock'
    lock.write_text('')

    def holder(tag, body):
        fifo = case.root / ('%s.fifo' % tag)
        os.mkfifo(fifo)
        mark = case.root / ('%s.mark' % tag)
        script = ('. %s; L=%s; MARK=%s; FIFO=%s; '
                  'hold() { %s; : > "$MARK"; read x < "$FIFO"; }; pm_lock_run "$L" hold'
                  % (lib, shell_quote(str(lock)), shell_quote(str(mark)),
                     shell_quote(str(fifo)), body))
        proc = subprocess.Popen(['sh', '-c', script])
        return proc, fifo, mark

    def probe():
        out = case.reader('. %s; pm_lock_probe %s; echo rc=$?' %
                          (lib, shell_quote(str(lock))))
        return out.stdout.strip().endswith(b'rc=0')

    def child_pid(path):
        for _ in range(1500):
            if path.exists() and path.read_text().strip():
                return int(path.read_text().strip())
            time.sleep(0.01)
        raise RuntimeError('child pid never appeared')

    # (a) a resident process started by a hook through pm_run_hook inherits no
    # lock descriptor: killing the transaction releases the lock immediately.
    pidfile = case.root / 'wrapped.pid'
    proc, fifo, mark = holder(
        'wrapped',
        'pm_run_hook sh -c "sleep 300 & echo \\$! > %s"' % shell_quote(str(pidfile)))
    case.check('wrapped-holder', wait_for(mark))
    child = child_pid(pidfile)
    fd_dir = Path('/proc/%d/fd' % child)
    holds = False
    if fd_dir.is_dir():
        for entry in fd_dir.iterdir():
            try:
                if os.readlink(str(entry)) == str(lock):
                    holds = True
            except OSError:
                pass
    case.check('wrapped-child-no-lock-fd', not holds, 'child still has the lock fd')
    case.check('wrapped-held-while-alive', probe())
    proc.kill()
    proc.wait(timeout=15)
    case.check('wrapped-child-alive', Path('/proc/%d' % child).exists())
    case.check('wrapped-released-after-kill', not probe())
    os.kill(child, 9)

    # (b) counter-example: a child spawned without the wrapper inherits fd 9 and
    # keeps the lock after the holder dies - proving the wrapper is what matters.
    pidfile = case.root / 'raw.pid'
    proc, fifo, mark = holder(
        'raw', 'sh -c "sleep 300 & echo \\$! > %s"' % shell_quote(str(pidfile)))
    case.check('raw-holder', wait_for(mark))
    child = child_pid(pidfile)
    proc.kill()
    proc.wait(timeout=15)
    case.check('raw-child-alive', Path('/proc/%d' % child).exists())
    case.check('raw-lock-still-held', probe())
    os.kill(child, 9)
    for _ in range(500):
        if not probe():
            break
        time.sleep(0.01)
    case.check('raw-released-after-child', not probe())


def test_sync_mode_device(case):
    """the device configuration decides the flush mode; a
    controller environment value never overrides it; invalid values fail closed."""
    global SUITE
    SUITE = 'sync-device'
    reject = case.root / 'rejectsync'
    reject.mkdir()
    (reject / 'sync').write_text(
        '#!/bin/sh\nif [ "$#" -gt 0 ]; then\n'
        '  printf "sync: unrecognized option \'--\'\\n" >&2\n  exit 1\nfi\n'
        'exec /bin/sync\n')
    os.chmod(reject / 'sync', 0o755)

    def with_env(mapping, func):
        saved = dict(os.environ)
        os.environ.update(mapping)
        try:
            return func()
        finally:
            os.environ.clear()
            os.environ.update(saved)

    # (a) device says file; the controller tries to force global. The device
    #     wins: the path flush fails and the commit is a clean failure.
    c = sandbox('sync-device-file')
    src = c.source(version=2)
    (c.root / 'state' / 'sync-mode').write_text('file\n')
    log = c.root / 'transport.log'
    record = with_env({'PATH': str(reject) + ':' + os.environ['PATH'],
                       'PM_SYNC_FILE_MODE': 'global',
                       'FAKE_TRANSPORT_LOG': str(log)},
                      lambda: c.publish(src, att('sync-a')))
    case.check('device-file-fails', record['publish_status'] == 'failed' and
               record['error'] == 'sync-failed', str(record))
    commits = [line for line in log.read_text().splitlines() if 'publish.sh' in line]
    case.check('no-env-prefix', all('PM_SYNC_FILE_MODE' not in line for line in commits),
               '\n'.join(commits))

    # (b) device says global; the same rejecting binary is fine because the
    #     device chooses a whole-system sync.
    (c.root / 'state' / 'sync-mode').write_text('global\n')
    record = with_env({'PATH': str(reject) + ':' + os.environ['PATH'],
                       'PM_SYNC_FILE_MODE': 'file',
                       'FAKE_TRANSPORT_LOG': str(log)},
                      lambda: c.publish(src, att('sync-b')))
    case.check('device-global-succeeds', record['publish_status'] == 'published',
               str(record))

    # (c) an invalid device value is fail-closed before anything is uploaded.
    c = sandbox('sync-device-invalid')
    src = c.source(version=2)
    (c.root / 'state' / 'sync-mode').write_text('Global\n')
    record = c.publish(src, att('sync-c'))
    case.check('device-invalid-token', record['publish_status'] == 'failed' and
               record['error'] == 'sync-mode-invalid', str(record))
    case.check('device-invalid-no-stage', not any(c.root.glob('inbox/.stage-*')))

    # (d) the device script itself refuses an invalid value with its own token.
    c = sandbox('sync-device-script')
    src = c.source(version=2)
    attempt = att('sync-d')
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    manifest = publish.build_device_bundle(src, entry, 'eng1', attempt, build)
    stage = c.root / 'inbox' / ('.stage-' + attempt)
    stage.mkdir()
    for name in publish.BUNDLE_FILES:
        shutil.copyfile(str(build / name), str(stage / name))
    (stage / 'bundle.json.tmp').write_bytes((build / 'bundle.json').read_bytes())
    (c.root / 'state' / 'sync-mode').write_text('nonsense\n')
    done = subprocess.run(
        ['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'), '--stage', str(stage),
         '--snapshot', manifest['snapshot_id'], '--attempt', attempt,
         '--device', c.device, '--engine', 'eng1', '--files',
         'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=dict(os.environ, JQ_BIN='jq'))
    case.check('script-invalid-token',
               b'PUBLISH-ERROR:sync-mode-invalid' in done.stderr, done.stderr.decode())
    case.check('script-invalid-no-bundle',
               not (c.root / 'inbox' / ('bundle-%s-%s' %
                                        (manifest['snapshot_id'], attempt))).exists())


def test_freeze_zero_write(case):
    """a frozen device is read-only - not even the lock file is
    created; the whole tree stays identical."""
    global SUITE
    SUITE = 'freeze-zero'
    c = sandbox('freeze-zero')
    state = c.root / 'state'
    (state / 'freeze').write_text('operator\n')
    (c.root / 'inbox' / 'bundle-v2-000000000002-x').mkdir()
    before = tree_snapshot(c.root)
    r = c.apply()
    case.check('frozen-exit-10', r.returncode == 10, r.stderr.decode())
    after = tree_snapshot(c.root)
    case.check('frozen-tree-identical', after == before,
               str({k: (before.get(k), after.get(k)) for k in set(before) | set(after)
                    if before.get(k) != after.get(k)}))
    case.check('frozen-no-lock-created', not (state / 'apply.lock').exists())
    # A second run is equally inert.
    r = c.apply()
    case.check('frozen-second-run', r.returncode == 10 and
               tree_snapshot(c.root) == before, r.stderr.decode())


def test_concurrency_overlap(case):
    """two transactions really overlap (FIFO barrier), and the
    second one is refused with 75 without changing any state."""
    global SUITE
    SUITE = 'concurrency-overlap'
    c = sandbox('concurrency-overlap')
    src = c.source(version=2)
    attempt = att('overlap')
    c.publish(src, attempt)
    fifo = c.root / 'gate.fifo'
    os.mkfifo(fifo)
    mark = c.root / 'gate.mark'
    first = c.apply_popen({'FAKE_RESTART_FIFO': str(fifo),
                           'FAKE_RESTART_MARK': str(mark)})
    try:
        case.check('first-in-transaction', wait_for(mark))
        before = tree_snapshot(c.root / 'state')
        second = c.apply()
        case.check('second-busy-75', second.returncode == 75,
                   second.stdout.decode() + second.stderr.decode())
        case.check('second-says-busy', b'busy' in second.stderr,
                   second.stderr.decode())
        case.check('second-no-state-change', tree_snapshot(c.root / 'state') == before)
    finally:
        kick_fifo(fifo)
    first.wait(timeout=60)
    case.check('first-completes', first.returncode == 0,
               first.stderr.read().decode() if first.stderr else '')
    case.check('applied-after-overlap',
               (c.state_json('applied.json') or {}).get('attempt') == attempt,
               str(c.state_json('applied.json')))



def test_publish_disconnect_before_exec(case):
    """Class 1: the remote commit command *never executed*
    (transport refused/reset before the device-side script ran). The controller
    still cannot prove the marker is absent, so the attempt is committed-unknown
    and the new attempt is refused. This is distinct from a genuine
    post-commit disconnect, which is covered separately once the device-side
    script really ran."""
    global SUITE
    SUITE = 'publish-disconnect-before-exec'

    def one(tag, extra):
        c = sandbox('publish-disc-' + tag)
        src = c.source(version=2)
        env = dict(os.environ)
        env.update(extra)
        transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                      host='localhost', user='root', port='22', env=env)
        attempt = att('disc-' + tag)
        rec = publish.publish_one(str(src), str(c.inventory()), c.device,
                                  str(c.root / 'inbox'), str(c.root / 'state'),
                                  str(c.root / 'out'), 'eng1', str(PUBLISHER),
                                  transport, wait=0, attempt=attempt)
        return c, src, attempt, rec

    # FAKE_SSH_FAIL_COMMIT exits 255 *before* running the device script: the
    # marker never landed, but the controller cannot tell, so committed-unknown.
    c, src, attempt, rec = one('drop', {'FAKE_SSH_FAIL_COMMIT': '1'})
    case.check('before-exec-committed-unknown',
               rec['publish_status'] == 'committed-unknown' and
               rec['error'] == 'committed-unknown', str(rec))
    case.check('before-exec-attempt-kept', rec['attempt'] == attempt, str(rec))
    case.check('before-exec-stage-kept',
               (c.root / 'inbox' / ('.stage-' + attempt)).is_dir())
    # the marker may be on the device; the barrier for *this* attempt
    # stays and a new attempt is refused instead of racing an unproven commit.
    inflight = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
    case.check('before-exec-inflight-kept',
               inflight.get('attempt') == attempt and
               inflight.get('status') == publish.COMMITTED_UNKNOWN_TOKEN,
               str(inflight))
    try:
        c.publish(src, att('disc-drop-2'))
        blocked = None
    except publish.PublishInFlight as failure:
        blocked = failure
    case.check('before-exec-new-attempt-blocked',
               blocked is not None and blocked.token == 'redelivery-blocked',
               repr(blocked))
    case.check('before-exec-no-new-bundle',
               not any(att('disc-drop-2') in item.name
                       for item in c.root.glob('inbox/bundle-*')),
               str(list(c.root.glob('inbox/bundle-*'))))
    case.check('before-exec-no-new-stage',
               not (c.root / 'inbox' / ('.stage-' + att('disc-drop-2'))).exists())

    c, src, attempt, rec = one('empty', {'FAKE_SSH_EMPTY_COMMIT': '1'})
    case.check('empty-committed-unknown',
               rec['publish_status'] == 'committed-unknown', str(rec))

    c, src, attempt, rec = one('token', {'FAKE_SSH_EMIT': 'PUBLISH-ERROR:hash-mismatch'})
    case.check('token-publish-failed',
               rec['publish_status'] == 'failed' and rec['error'] == 'hash-mismatch',
               str(rec))

    c, src, attempt, rec = one('scp', {'FAKE_SCP_FAIL': '1'})
    case.check('upload-publish-failed',
               rec['publish_status'] == 'failed' and rec['error'] == 'publish-failed',
               str(rec))
    case.check('upload-stage-removed',
               not (c.root / 'inbox' / ('.stage-' + attempt)).is_dir())


def test_publish_disconnect_after_commit(case):
    """Class 2: the device-side commit script really runs (bundle.json,
    the marker, lands), then the transport drops the response / resets the
    connection. The controller must record committed-unknown, keep the inflight
    barrier, and refuse a new attempt that would race the already-committed
    bundle."""
    global SUITE
    SUITE = 'publish-disconnect-after-commit'
    c = sandbox('publish-disc-after-commit')
    src = c.source(version=2)
    env = dict(os.environ)
    # Run the real commit, then discard its output and fake a reset.
    env['FAKE_SSH_COMMIT_THEN_DROP'] = '1'
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22', env=env)
    attempt = att('after-commit-1')
    rec = publish.publish_one(str(src), str(c.inventory()), c.device,
                              str(c.root / 'inbox'), str(c.root / 'state'),
                              str(c.root / 'out'), 'eng1', str(PUBLISHER),
                              transport, wait=0, attempt=attempt)

    snapshot = rec['snapshot_id']
    bundle = c.root / 'inbox' / ('bundle-%s-%s' % (snapshot, attempt))
    case.check('after-commit-committed-unknown',
               rec['publish_status'] == 'committed-unknown' and
               rec['error'] == 'committed-unknown', str(rec))
    case.check('after-commit-attempt-kept', rec['attempt'] == attempt, str(rec))
    # The device-side commit really executed: bundle.json (the marker) is there.
    case.check('after-commit-bundle-marker', (bundle / 'bundle.json').is_file(),
               str(sorted(p.name for p in (c.root / 'inbox').glob('*'))))
    case.check('after-commit-bundle-files',
               all((bundle / name).is_file() for name in publish.BUNDLE_FILES),
               str(sorted(p.name for p in bundle.glob('*'))) if bundle.is_dir() else 'no bundle')

    inflight_path = c.root / 'out' / '_inflight' / 'dev1.json'
    inflight = json.loads(inflight_path.read_text()) if inflight_path.is_file() else {}
    case.check('after-commit-inflight-kept',
               inflight.get('attempt') == attempt and
               inflight.get('status') == publish.COMMITTED_UNKNOWN_TOKEN,
               str(inflight))

    # The next attempt is refused by the barrier: no new attempt id, no new
    # stage, and crucially no second bundle racing the committed one.
    bundles_before = sorted(p.name for p in c.root.glob('inbox/bundle-*'))
    try:
        c.publish(src, att('after-commit-2'))
        blocked = None
    except publish.PublishInFlight as failure:
        blocked = failure
    case.check('after-commit-next-blocked',
               blocked is not None and blocked.token == 'redelivery-blocked',
               repr(blocked))
    case.check('after-commit-blocked-same-attempt',
               blocked is not None and blocked.attempt == attempt, repr(blocked))
    bundles_after = sorted(p.name for p in c.root.glob('inbox/bundle-*'))
    case.check('after-commit-no-new-bundle',
               bundles_after == bundles_before and
               bundles_after == ['bundle-%s-%s' % (snapshot, attempt)],
               '%s -> %s' % (bundles_before, bundles_after))
    case.check('after-commit-no-new-stage',
               sorted(p.name for p in c.root.glob('inbox/.stage-*')) == [],
               str(sorted(p.name for p in c.root.glob('inbox/.stage-*'))))
    # The barrier still points at the original attempt: no new attempt id minted.
    inflight_after = json.loads(inflight_path.read_text())
    case.check('after-commit-inflight-unchanged',
               inflight_after.get('attempt') == attempt and
               inflight_after.get('status') == publish.COMMITTED_UNKNOWN_TOKEN,
               str(inflight_after))



def test_digest_vectors(case):
    """fixed digest vectors whose constants were computed outside the
    code under test (never by calling it to produce the expectation)."""
    global SUITE
    SUITE = 'digest-vectors'
    contract = COMMON / 'contract'
    work = case.root / 'v'
    work.mkdir()
    (work / 'alpha.json').write_bytes(b'alpha-body\n')
    (work / 'beta.json').write_bytes(b'beta\x00body')
    raw = case.reader('. %s; pm_digest_bundle_raw32 %s devX e1 alpha.json beta.json | od -An -v -tx1 | tr -d " \\n"'
                      % (contract / 'digest.sh', work)).stdout.strip().decode()
    case.check('vector-raw32',
               raw == 'a7bf49d29212913ed2d5824657d47a4386c70619fdceae8a8e8bd8b6f98c57c5', raw)
    (case.root / 'base').write_bytes(b'base-body\n')
    (case.root / 'params').write_bytes(b'k1=v1\x00k2=v2\x00')
    rawfile = case.root / 'raw'
    case.reader('. %s; pm_digest_bundle_raw32 %s devX e1 alpha.json beta.json > %s'
                % (contract / 'digest.sh', work, rawfile))
    local = case.reader('. %s; pm_digest_local_inputs %s %s %s e1'
                        % (contract / 'digest.sh', rawfile, case.root / 'base',
                           case.root / 'params')).stdout.strip().decode()
    case.check('vector-local',
               local == 'sha256:b2afa6829e4ed0f6452904b705b94cae831046b838514e9ad7570b09f94a32ef',
               local)
    gen = case.reader('. %s; pm_digest_generation %s %s %s e1'
                      % (contract / 'digest.sh', rawfile, case.root / 'base',
                         case.root / 'params')).stdout.strip().decode()
    case.check('vector-gen', gen == '945ed047a3d5e808', gen)


# ============================================ 
def _applied_scene(name, attempt, version=2):
    """Run a real publish+apply, then rebuild the same bundle bytes.

    The bundle digest is a pure function of the four files + device + engine,
    so rebuilding from the same source with the same attempt yields the exact
    directory a claimed copy would hold.
    """
    c = sandbox(name)
    src = c.source(version=version)
    c.publish(src, attempt)
    done = c.apply()
    if done.returncode != 0:
        raise RuntimeError('fixture apply failed: %s' % done.stderr.decode())
    applied = c.state_json('applied.json')
    entry = publish.select_device(publish.load_devices(str(c.inventory())), c.device)
    build = c.root / 'rebuild'
    manifest = publish.build_device_bundle(src, entry, 'eng1', attempt, build)
    if manifest['bundle_digest'] != applied['bundle_digest']:
        raise RuntimeError('fixture digest mismatch')
    return c, applied, build, manifest


def _plant_leftovers(c, attempt, applied, build, parts):
    """Plant the leftovers of an interrupted cleanup for a *committed* attempt.

    ``parts`` chooses which artifacts survive: any of claimed/claim/pending/work.
    Every record is real: claim carries the six identity fields, the claimed
    directory is the rebuilt bundle, the work copy is a copy of it.
    """
    claimed = c.root / 'inbox' / ('claimed-' + attempt)
    work = c.root / 'state' / ('work-' + attempt)
    if 'claimed' in parts:
        shutil.move(str(build), str(claimed))
        source_dir = claimed
    else:
        source_dir = build
    if 'claim' in parts:
        c.write_json('state/claim.json', {
            'schema': 1, 'attempt': attempt, 'snapshot_id': applied['snapshot_id'],
            'dir': str(claimed), 'device_id': c.device, 'gen': applied['gen'],
            'bundle_digest': applied['bundle_digest'],
            'local_inputs_digest': applied['local_inputs_digest'],
            'pid': 1, 'boot_id': '00000000-0000-0000-0000-000000000000',
            'at': '2026-11-30T00:00:00Z'})
    if 'pending' in parts:
        c.write_json('state/pending.json', {
            'schema': 1, 'attempt': attempt, 'stage': 'prepared',
            'device_id': c.device, 'snapshot_id': applied['snapshot_id'],
            'version': applied['version'], 'gen_old': applied['gen'],
            'gen_new': applied['gen'], 'bundle_digest': applied['bundle_digest'],
            'local_inputs_digest': applied['local_inputs_digest']})
    if 'work' in parts:
        shutil.copytree(str(source_dir), str(work))


def test_cleanup_order(case):
    """the cleanup order (claimed -> pending -> claim -> work)
    leaves every interruption point decidable, and recovery settles it."""
    global SUITE
    SUITE = 'cleanup-order'
    attempt = att('cleanup')
    c, applied, build, _manifest = _applied_scene('cleanup-full', attempt)
    receipt_path = c.root / 'state' / 'receipts' / (attempt + '.json')
    receipt_before = receipt_path.read_bytes()
    _plant_leftovers(c, attempt, applied, build,
                     ('claimed', 'claim', 'pending', 'work'))
    r = c.apply(mode='--reconcile-only')
    case.check('full-exit', r.returncode == 0, r.stderr.decode())
    case.check('full-pending-gone', not c.exists('state/pending.json'))
    case.check('full-claim-gone', not c.exists('state/claim.json'))
    case.check('full-claimed-gone', not c.exists('inbox/claimed-' + attempt))
    case.check('full-work-gone', not c.exists('state/work-' + attempt))
    case.check('full-receipt-kept', receipt_path.read_bytes() == receipt_before)
    case.check('full-single-receipt', len(c.receipts()) == 1, str(c.receipts()))

    # Interruption point (1): claimed already removed, pending+claim+work left.
    a2 = att('cleanup-after-claimed')
    c, applied, build, _m = _applied_scene('cleanup-after-claimed', a2)
    before = (c.root / 'state' / 'receipts' / (a2 + '.json')).read_bytes()
    _plant_leftovers(c, a2, applied, build, ('claim', 'pending', 'work'))
    r = c.apply(mode='--reconcile-only')
    case.check('after-claimed-exit', r.returncode == 0, r.stderr.decode())
    case.check('after-claimed-clean',
               not c.exists('state/pending.json') and
               not c.exists('state/claim.json') and
               not c.exists('state/work-' + a2))
    case.check('after-claimed-receipt',
               (c.root / 'state' / 'receipts' / (a2 + '.json')).read_bytes() == before)

    # Interruption point (2): pending already removed, claim+work left.
    a3 = att('cleanup-after-pending')
    c, applied, build, _m = _applied_scene('cleanup-after-pending', a3)
    _plant_leftovers(c, a3, applied, build, ('claim', 'work'))
    r = c.apply(mode='--reconcile-only')
    case.check('after-pending-exit', r.returncode == 0, r.stderr.decode())
    case.check('after-pending-clean',
               not c.exists('state/claim.json') and not c.exists('state/work-' + a3))

    # Interruption point (3): only the work copy left.
    a4 = att('cleanup-after-claim')
    c, applied, build, _m = _applied_scene('cleanup-after-claim', a4)
    _plant_leftovers(c, a4, applied, build, ('work',))
    r = c.apply(mode='--reconcile-only')
    case.check('after-claim-exit', r.returncode == 0, r.stderr.decode())
    case.check('after-claim-work-gone', not c.exists('state/work-' + a4))
    case.check('after-claim-single-receipt', len(c.receipts()) == 1, str(c.receipts()))

    # A work copy with no terminal record is evidence, never deleted.
    a5 = att('cleanup-unproven-work')
    c, applied, build, _m = _applied_scene('cleanup-unproven-work', a5)
    shutil.copytree(str(build), str(c.root / 'state' / ('work-' + a5)))
    (c.root / 'state' / 'receipts' / (a5 + '.json')).unlink()
    r = c.apply(mode='--reconcile-only')
    case.check('unproven-work-exit', r.returncode == 0, r.stderr.decode())
    case.check('unproven-work-kept', c.exists('state/work-' + a5))
    attention = (c.root / 'state' / 'attention').read_text()
    case.check('unproven-work-noted', ('work-unproven:' + a5) in attention, attention)


def test_pending_crosscheck(case):
    """pending is cross-checked against the still-existing
    claim/claimed/work evidence; any conflict or missing record freezes."""
    global SUITE
    SUITE = 'pending-crosscheck'
    gen_old = '1111111111111111'
    gen_new = '2222222222222222'

    def scene(name, attempt):
        c = sandbox(name)
        c.make_generation(gen_old)
        (c.root / 'state' / 'active').write_text(gen_old + '\n')
        pending_fixture(c, attempt, 'prepared', gen_old, gen_new)
        return c

    a = att('xc-missing-claim')
    c = scene('xc-missing-claim', a)
    (c.root / 'state' / 'claim.json').unlink()
    r = c.apply(mode='--reconcile-only')
    case.check('missing-claim-exit', r.returncode == 10, r.stderr.decode())
    case.check('missing-claim-freeze', c.exists('state/freeze'))
    case.check('missing-claim-pending-kept', c.exists('state/pending.json'))
    case.check('missing-claim-claimed-kept', c.exists('inbox/claimed-' + a))
    case.check('missing-claim-no-receipt', c.receipt(a) is None, str(c.receipt(a)))

    b = att('xc-claim-mismatch')
    c = scene('xc-claim-mismatch', b)
    claim = json.loads((c.root / 'state' / 'claim.json').read_text())
    claim['bundle_digest'] = 'sha256:' + 'd' * 64
    (c.root / 'state' / 'claim.json').write_text(json.dumps(claim) + '\n')
    r = c.apply(mode='--reconcile-only')
    case.check('claim-mismatch-exit', r.returncode == 10, r.stderr.decode())
    case.check('claim-mismatch-pending-kept', c.exists('state/pending.json'))
    case.check('claim-mismatch-no-receipt', c.receipt(b) is None, str(c.receipt(b)))

    d = att('xc-claimed-mismatch')
    c = scene('xc-claimed-mismatch', d)
    (c.root / 'inbox' / ('claimed-' + d) / 'rules.json').write_bytes(b'{"tampered":1}\n')
    r = c.apply(mode='--reconcile-only')
    case.check('claimed-mismatch-exit', r.returncode == 10, r.stderr.decode())
    case.check('claimed-mismatch-kept', c.exists('inbox/claimed-' + d))
    case.check('claimed-mismatch-no-receipt', c.receipt(d) is None, str(c.receipt(d)))

    e = att('xc-work-mismatch')
    c = scene('xc-work-mismatch', e)
    work = c.root / 'state' / ('work-' + e)
    shutil.copytree(str(c.root / 'inbox' / ('claimed-' + e)), str(work))
    (work / 'run.json').write_bytes(b'{"tampered":true}\n')
    r = c.apply(mode='--reconcile-only')
    case.check('work-mismatch-exit', r.returncode == 10, r.stderr.decode())
    case.check('work-mismatch-pending-kept', c.exists('state/pending.json'))
    case.check('work-mismatch-no-receipt', c.receipt(e) is None, str(c.receipt(e)))

    f = att('xc-claim-attempt')
    c = scene('xc-claim-attempt', f)
    claim = json.loads((c.root / 'state' / 'claim.json').read_text())
    claim['attempt'] = att('xc-other-claim')
    (c.root / 'state' / 'claim.json').write_text(json.dumps(claim) + '\n')
    r = c.apply(mode='--reconcile-only')
    case.check('claim-attempt-exit', r.returncode == 10, r.stderr.decode())
    case.check('claim-attempt-kept', c.exists('state/claim.json') and
               c.exists('state/pending.json'))

    # Control: the intact scene still settles exactly as before.
    g = att('xc-intact')
    c = scene('xc-intact', g)
    r = c.apply(mode='--reconcile-only')
    case.check('intact-exit', r.returncode == 0, r.stderr.decode())
    case.check('intact-precommit', (c.receipt(g) or {}).get('error') == 'pre-commit',
               str(c.receipt(g)))
    case.check('intact-clean',
               not c.exists('state/pending.json') and
               not c.exists('state/claim.json') and
               not c.exists('inbox/claimed-' + g))


def test_publish_device_lock(case):
    """one device, one publisher. The per-device flock covers
    the whole check -> persist -> commit sequence, in-process and cross-process."""
    global SUITE
    SUITE = 'device-lock'
    c = sandbox('device-lock-inproc')
    src = c.source(version=2)
    attempt = att('lock-1')

    # the lock never creates its own directory; the caller
    # makes the chain durable first.
    try:
        with publish.device_lock(str(c.root / 'out'), c.device):
            pass
        created = None
    except publish.PublishFailure as failure:
        created = failure
    case.check('lock-never-creates', created is not None and
               created.token == 'inflight-unusable' and
               not (c.root / 'out' / '_inflight').exists(), repr(created))
    publish._ensure_dir_chain_durable(c.root / 'out' / '_inflight')

    with publish.device_lock(str(c.root / 'out'), c.device):
        try:
            c.publish(src, attempt)
            busy = None
        except publish.PublishDeviceBusy as failure:
            busy = failure
    case.check('inproc-busy', busy is not None and busy.token == 'device-busy',
               repr(busy))
    case.check('inproc-no-stage', not any(c.root.glob('inbox/.stage-*')))
    case.check('inproc-no-inflight', not (c.root / 'out' / '_inflight' /
                                          'dev1.json').exists())

    # Cross-process: a holder process takes the same device lock.
    c = sandbox('device-lock-xproc')
    src = c.source(version=2)
    marker = c.root / 'locked'
    publish._ensure_dir_chain_durable(c.root / 'out' / '_inflight')
    holder = subprocess.Popen(
        [sys.executable, '-c',
         'import fcntl, os, sys, time\n'
         'fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)\n'
         'fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n'
         'open(sys.argv[2], "w").write("locked")\n'
         'time.sleep(30)\n',
         str(c.root / 'out' / '_inflight' / 'dev1.lock'), str(marker)])
    try:
        case.check('xproc-holder-up', wait_for(marker))
        try:
            c.publish(src, att('lock-2'))
            blocked = None
        except publish.PublishDeviceBusy as failure:
            blocked = failure
        case.check('xproc-busy', blocked is not None and blocked.token == 'device-busy',
                   repr(blocked))
        case.check('xproc-no-stage', not any(c.root.glob('inbox/.stage-*')))
    finally:
        holder.kill()
        holder.wait(timeout=15)
    # The kernel releases the lock when the holder dies: publishing works again.
    record = c.publish(src, att('lock-3'))
    case.check('xproc-released', record['publish_status'] == 'published', str(record))

    # The lock describes a device, not an attempt: a different device is not
    # blocked by another device's holder.
    c = sandbox('device-lock-other-device')
    src = c.source(version=2)
    publish.load_devices(str(c.inventory(device='dev2')))
    publish._ensure_dir_chain_durable(c.root / 'out' / '_inflight')
    with publish.device_lock(str(c.root / 'out'), 'dev2'):
        record = c.publish(src, att('lock-4'))
    case.check('other-device-not-blocked', record['publish_status'] == 'published',
               str(record))
    case.check('other-device-bundle', (c.root / 'inbox' /
                                       ('bundle-v2-000000000002-' + att('lock-4'))).is_dir())


def test_inflight_failclosed(case):
    """an inflight path that is not a readable record blocks a
    new attempt instead of being treated as absent."""
    global SUITE
    SUITE = 'inflight-failclosed'

    def blocked(name, setup):
        c = sandbox(name)
        src = c.source(version=2)
        setup(c)
        try:
            c.publish_auto(src)
            failure = None
        except publish.PublishInFlight as caught:
            failure = caught
        return c, failure

    def as_directory(c):
        (c.root / 'out' / '_inflight' / 'dev1.json').mkdir(parents=True)

    c, failure = blocked('inflight-dir', as_directory)
    case.check('dir-blocked', failure is not None and
               failure.token == 'redelivery-blocked', repr(failure))
    case.check('dir-no-stage', not any(c.root.glob('inbox/.stage-*')))
    case.check('dir-path-kept', (c.root / 'out' / '_inflight' / 'dev1.json').is_dir())

    def as_symlink(c):
        target = c.root / 'elsewhere.json'
        target.write_text('{}')
        (c.root / 'out' / '_inflight').mkdir(parents=True, exist_ok=True)
        (c.root / 'out' / '_inflight' / 'dev1.json').symlink_to(target)

    c, failure = blocked('inflight-symlink', as_symlink)
    case.check('symlink-blocked', failure is not None and
               failure.token == 'redelivery-blocked', repr(failure))

    def as_bad_json(c):
        (c.root / 'out' / '_inflight').mkdir(parents=True, exist_ok=True)
        (c.root / 'out' / '_inflight' / 'dev1.json').write_text('{ not json')

    c, failure = blocked('inflight-badjson', as_bad_json)
    case.check('badjson-blocked', failure is not None and
               failure.token == 'redelivery-blocked', repr(failure))

    def as_no_attempt(c):
        (c.root / 'out' / '_inflight').mkdir(parents=True, exist_ok=True)
        (c.root / 'out' / '_inflight' / 'dev1.json').write_text(
            json.dumps({'schema': 1, 'status': 'committing'}))

    c, failure = blocked('inflight-noattempt', as_no_attempt)
    case.check('noattempt-blocked', failure is not None and
               failure.token == 'redelivery-blocked', repr(failure))

    def as_bad_status(c):
        (c.root / 'out' / '_inflight').mkdir(parents=True, exist_ok=True)
        (c.root / 'out' / '_inflight' / 'dev1.json').write_text(json.dumps({
            'schema': 1, 'attempt': att('bad-status'), 'device_id': 'dev1',
            'snapshot_id': 'v2-000000000002', 'bundle_digest': 'sha256:' + 'a' * 64,
            'status': 'done'}))

    c, failure = blocked('inflight-badstatus', as_bad_status)
    case.check('badstatus-blocked', failure is not None and
               failure.token == 'redelivery-blocked', repr(failure))

    # A *_inflight directory that is a symlink is refused outright: writing a
    # barrier through it could land anywhere.
    c = sandbox('inflight-dir-symlink')
    src = c.source(version=2)
    elsewhere = c.root / 'elsewhere'
    elsewhere.mkdir()
    (c.root / 'out' / '_inflight').symlink_to(elsewhere)
    try:
        c.publish_auto(src)
        refused = None
    except publish.PublishFailure as failure:
        refused = failure
    case.check('dir-symlink-refused', refused is not None and
               refused.token == 'inflight-unusable', repr(refused))
    case.check('dir-symlink-untouched', not list(elsewhere.iterdir()))


def test_receipt_settlement(case):
    """only a schema-valid, terminal, identity-matching receipt
    clears the barrier; forged/partial receipts keep it."""
    global SUITE
    SUITE = 'receipt-settlement'

    def pending_scene(name):
        c = sandbox(name)
        src = c.source(version=2)
        saved = dict(os.environ)
        os.environ['FAKE_SSH_EMPTY_COMMIT'] = '1'
        try:
            c.publish(src, att('rs-' + name + '-1'))
        finally:
            os.environ.clear()
            os.environ.update(saved)
        record = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
        (c.root / 'state' / 'receipts').mkdir(parents=True, exist_ok=True)
        return c, src, record

    def forged(record, **over):
        base = {
            'schema': 1, 'attempt': record['attempt'], 'device_id': 'dev1',
            'snapshot_id': record['snapshot_id'], 'result': 'applied', 'error': None,
            'gen': '0123456789abcdef', 'bundle_digest': record['bundle_digest'],
            'local_inputs_digest': 'sha256:' + 'b' * 64, 'stage': 'verified',
            'at': '2026-11-30T00:00:00Z'}
        base.update(over)
        return base

    variants = (
        ('result', {'result': 'weird'}),
        ('no-digest', {'bundle_digest': None}),
        ('digest', {'bundle_digest': 'sha256:' + 'c' * 64}),
        ('device', {'device_id': 'dev2'}),
        ('failed-no-error', {'result': 'failed', 'error': None}),
        ('schema', {'schema': 2}),
        ('no-at', {'at': None}),
        ('bad-gen', {'gen': 'nope'}),
    )
    for label, override in variants:
        c, src, record = pending_scene(label)
        receipt = forged(record, **override)
        (c.root / 'state' / 'receipts' / (record['attempt'] + '.json')).write_text(
            json.dumps(receipt) + '\n')
        try:
            c.publish_auto(src)
            failure = None
        except publish.PublishInFlight as caught:
            failure = caught
        case.check('forged-%s-blocked' % label, failure is not None and
                   failure.token == 'redelivery-blocked', repr(failure))
        inside = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
        case.check('forged-%s-barrier-kept' % label,
                   inside.get('attempt') == record['attempt'], str(inside))

    # Control: a genuinely valid terminal receipt settles the attempt.
    c, src, record = pending_scene('valid')
    receipt = forged(record, result='failed', error='pre-commit')
    (c.root / 'state' / 'receipts' / (record['attempt'] + '.json')).write_text(
        json.dumps(receipt) + '\n')
    published = c.publish_auto(src)
    case.check('valid-settles', published['publish_status'] == 'published' and
               published['attempt'] != record['attempt'], str(published))
    inside = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
    case.check('valid-new-barrier', inside.get('attempt') == published['attempt'])

    # A published attempt keeps its barrier: no new attempt until its receipt.
    try:
        c.publish_auto(src)
        second = None
    except publish.PublishInFlight as caught:
        second = caught
    case.check('published-still-blocks', second is not None and
               second.attempt == published['attempt'], repr(second))


def test_publish_engine_explicit(case):
    """the engine version is a per-call argument, never shared
    through the controller's environment."""
    global SUITE
    SUITE = 'engine-explicit'
    c = sandbox('engine-explicit')
    src = c.source(version=2)
    inventory = c.root / 'two.json'
    devices = []
    for device in ('dev1', 'dev2'):
        entry = {
            'id': device, 'platform': 'linux', 'enabled': True,
            'transport': {'method': 'ssh', 'host': 'localhost'},
            'commands': {'apply': 'apply'},
            'paths': {'config': str(c.root / 'x/config.json'),
                      'state': str(c.root / 'state'),
                      'package': str(c.root / 'x')},
            'health_port': 1080}
        devices.append(entry)
    inventory.write_text(json.dumps({'schema_version': 1, 'devices': devices}) + '\n')
    log = c.root / 'transport.log'
    env = dict(os.environ, FAKE_TRANSPORT_LOG=str(log), V11_ENGINE_VERSION='evil')
    transport = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                  host='localhost', user='root', port='22', env=env)
    first = publish.publish_one(str(src), str(inventory), 'dev1',
                                str(c.root / 'inbox'), str(c.root / 'state'),
                                str(c.root / 'out'), 'eng1', str(PUBLISHER),
                                transport, attempt=att('eng-1'))
    second = publish.publish_one(str(src), str(inventory), 'dev2',
                                 str(c.root / 'inbox'), str(c.root / 'state'),
                                 str(c.root / 'out'), 'eng2', str(PUBLISHER),
                                 transport, attempt=att('eng-2'))
    case.check('both-published', first['publish_status'] == 'published' and
               second['publish_status'] == 'published', str((first, second)))
    lines = [line for line in log.read_text().splitlines()
             if line.startswith('SSH') and 'publish.sh' in line]
    case.check('engine-one-per-device',
               any('--engine eng1' in line for line in lines) and
               any('--engine eng2' in line for line in lines), '\n'.join(lines))
    case.check('engine-never-from-env',
               all('evil' not in line for line in lines), '\n'.join(lines))


def test_sync_device_env(case):
    """the device's fixed <state>/sync-mode wins; environment
    values that used to name a file are ignored on both sides."""
    global SUITE
    SUITE = 'sync-device-env'
    reject = case.root / 'reject-env-sync'
    reject.mkdir()
    (reject / 'sync').write_text(
        '#!/bin/sh\nif [ "$#" -gt 0 ]; then\n'
        '  printf "sync: unrecognized option \'--\'\\n" >&2\n  exit 1\nfi\n'
        'exec /bin/sync\n')
    os.chmod(reject / 'sync', 0o755)
    global_mode = case.root / 'global-mode'
    global_mode.write_text('global\n')
    file_mode = case.root / 'file-mode'
    file_mode.write_text('file\n')

    def run_stage(c, attempt):
        doc = publish.load_devices(str(c.inventory()))
        entry = publish.select_device(doc, c.device)
        build = c.root / ('build-' + attempt)
        manifest = publish.build_device_bundle(c.source(version=2), entry, 'eng1',
                                               attempt, build)
        stage = c.root / 'inbox' / ('.stage-' + attempt)
        stage.mkdir()
        for name in publish.BUNDLE_FILES:
            shutil.copyfile(str(build / name), str(stage / name))
        (stage / 'bundle.json.tmp').write_bytes((build / 'bundle.json').read_bytes())
        env = dict(os.environ, JQ_BIN='jq',
                   PATH=str(reject) + ':' + os.environ['PATH'],
                   PM_SYNC_MODE_FILE=str(global_mode))
        done = subprocess.run(
            ['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'), '--stage', str(stage),
             '--snapshot', manifest['snapshot_id'], '--attempt', attempt,
             '--device', c.device, '--engine', 'eng1', '--files',
             'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        return done, manifest

    # Device config says file: the env var naming a "global" file is ignored,
    # the path flush runs, fails, and the commit stops before the marker.
    c = sandbox('sync-env-file')
    (c.root / 'state' / 'sync-mode').write_text('file\n')
    done, manifest = run_stage(c, att('sync-env-file'))
    case.check('env-cannot-force-global',
               done.returncode != 0 and b'PUBLISH-ERROR:sync-failed' in done.stderr,
               done.stderr.decode())
    case.check('env-no-bundle', not (c.root / 'inbox' / ('bundle-%s-%s' % (
        manifest['snapshot_id'], att('sync-env-file')))).exists())

    # Device config says global: an env var naming a "file" cannot downgrade it,
    # so the whole-system sync path is used and the commit succeeds.
    c = sandbox('sync-env-global')
    (c.root / 'state' / 'sync-mode').write_text('global\n')
    attempt = att('sync-env-global')
    doc = publish.load_devices(str(c.inventory()))
    entry = publish.select_device(doc, c.device)
    build = c.root / 'build'
    manifest = publish.build_device_bundle(c.source(version=2), entry, 'eng1',
                                           attempt, build)
    stage = c.root / 'inbox' / ('.stage-' + attempt)
    stage.mkdir()
    for name in publish.BUNDLE_FILES:
        shutil.copyfile(str(build / name), str(stage / name))
    (stage / 'bundle.json.tmp').write_bytes((build / 'bundle.json').read_bytes())
    done = subprocess.run(
        ['sh', str(PUBLISHER), '--inbox', str(c.root / 'inbox'), '--stage', str(stage),
         '--snapshot', manifest['snapshot_id'], '--attempt', attempt,
         '--device', c.device, '--engine', 'eng1', '--files',
         'snapshot.json devices.json rules.json run.json',
                           '--jq', DEVICE_JQ],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env=dict(os.environ, JQ_BIN='jq', PATH=str(reject) + ':' + os.environ['PATH'],
                 PM_SYNC_MODE_FILE=str(file_mode)))
    case.check('env-cannot-downgrade',
               done.returncode == 0 and ('PUBLISH-OK:' + attempt) in done.stdout.decode(),
               done.stdout.decode() + done.stderr.decode())


def test_hook_fd_interface(case):
    """the documented fd contract - pm_run_hook closes 5..9."""
    global SUITE
    SUITE = 'hook-fd'
    lib = COMMON / 'contract' / 'lock.sh'
    out = case.reader(
        '. %s; exec 9>/dev/null 8>/dev/null 7>/dev/null 6>/dev/null 5>/dev/null; '
        'pm_run_hook sh -c \'for n in 5 6 7 8 9; do '
        'if ( eval "printf \\"\\" >&$n" ) 2>/dev/null; then echo "open$n"; '
        'else echo "closed$n"; fi; done\'' % lib)
    text = out.stdout.decode()
    case.check('all-reserved-closed',
               all(('closed%d' % n) in text for n in (5, 6, 7, 8, 9)), text)
    case.check('stdlib-open', 'closed1' not in text and 'closed2' not in text,
               out.stderr.decode())


def test_lock_side_effects(case):
    """acquiring the lock does not chmod an already-correct
    lock file, and a freeze created inside the window is still honoured
    read-only."""
    global SUITE
    SUITE = 'lock-side-effects'
    c = sandbox('lock-ctime')
    init = c.apply(mode='--reconcile-only')
    case.check('init-ok', init.returncode == 0, init.stderr.decode())
    lock = c.root / 'state' / 'apply.lock'
    before = os.stat(lock)
    case.check('lock-mode-600', (before.st_mode & 0o777) == 0o600,
               '%o' % (before.st_mode & 0o777))
    again = c.apply(mode='--reconcile-only')
    case.check('second-ok', again.returncode == 0, again.stderr.decode())
    after = os.stat(lock)
    case.check('no-chmod-when-correct', before.st_ctime_ns == after.st_ctime_ns,
               '%s -> %s' % (before.st_ctime_ns, after.st_ctime_ns))
    # A wrong mode is still repaired (the documented exception).
    os.chmod(lock, 0o644)
    fixed = c.apply(mode='--reconcile-only')
    case.check('wrong-mode-repaired', fixed.returncode == 0 and
               (os.stat(lock).st_mode & 0o777) == 0o600, fixed.stderr.decode())

    # Freeze that appears after the pre-lock gate: pm_main re-checks it before
    # any write and leaves the tree exactly as it found it.
    c = sandbox('freeze-in-window')
    init = c.apply(mode='--reconcile-only')
    case.check('window-init', init.returncode == 0, init.stderr.decode())
    (c.root / 'state' / 'freeze').write_text('operator\n')
    before = tree_snapshot(c.root / 'state')
    out = driver_env(c.root, 'pm_main')
    case.check('window-frozen-10', out.returncode == 10, out.stderr.decode())
    case.check('window-read-only', tree_snapshot(c.root / 'state') == before,
               'state changed inside the freeze window')
    case.check('window-no-records',
               not c.exists('state/pending.json') and
               not c.exists('state/claim.json') and
               not c.exists('state/applied.json'))


def test_lock_capability_gate(case):
    """the transaction entry proves the lock capability first;
    an unprovable lock refuses with 76 and no transaction state is written."""
    global SUITE
    SUITE = 'lock-capability-gate'
    c = sandbox('capability-gate')
    init = c.apply(mode='--reconcile-only')
    case.check('gate-init', init.returncode == 0, init.stderr.decode())
    src = c.source(version=2)
    c.publish(src, att('cap-1'))
    before = tree_snapshot(c.root / 'state')
    r = c.apply(extra={'PM_LOCK_FORCE_IMPL': 'none'})
    case.check('gate-76', r.returncode == 76, r.stdout.decode() + r.stderr.decode())
    case.check('gate-token', b'lock-capability' in r.stderr, r.stderr.decode())
    case.check('gate-no-transaction', tree_snapshot(c.root / 'state') == before,
               'state changed although the lock was not proven')
    case.check('gate-bundle-kept',
               any(c.root.glob('inbox/bundle-*')) and
               not any(c.root.glob('inbox/claimed-*')))
    guard = c.apply(mode='--guard', extra={'PM_LOCK_FORCE_IMPL': 'none'})
    case.check('gate-guard-76', guard.returncode == 76,
               guard.stdout.decode() + guard.stderr.decode())
    # A frozen device is refused before the capability probe touches anything.
    (c.root / 'state' / 'freeze').write_text('operator\n')
    frozen = c.apply(extra={'PM_LOCK_FORCE_IMPL': 'none'})
    case.check('gate-freeze-first', frozen.returncode == 10,
               frozen.stdout.decode() + frozen.stderr.decode())


def ro_bind_dir(path):
    """Bind PATH onto itself and remount it read-only (contents stay visible).

    Unlike bind_ro (which hides the target), this keeps the existing entries
    visible while refusing every write/delete inside the directory - the exact
    failure a full or read-only medium produces for a cleanup step.
    """
    path = Path(path)
    made = subprocess.run(['mount', '--bind', str(path), str(path)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if made.returncode != 0:
        raise RuntimeError('self bind failed: %s' % made.stderr.decode())
    remount = subprocess.run(['mount', '-o', 'remount,ro,bind', str(path)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if remount.returncode != 0:
        subprocess.run(['umount', str(path)])
        raise RuntimeError('remount ro failed: %s' % remount.stderr.decode())
    probe = path / '.ro-probe'
    try:
        probe.write_text('x')
        writable = True
    except OSError:
        writable = False
    if writable:
        probe.unlink()
        subprocess.run(['umount', str(path)])
        raise RuntimeError('%s still writable after remount ro' % path)


def test_cleanup_unremovable(case):
    """if the claimed directory cannot be removed, cleanup
    stops there - pending/claim/work are kept - and recovery finishes later."""
    global SUITE
    SUITE = 'cleanup-unremovable'
    gen_old = '1111111111111111'
    gen_new = '2222222222222222'
    a = att('cu')
    c = sandbox('cleanup-unremovable')
    c.make_generation(gen_old)
    (c.root / 'state' / 'active').write_text(gen_old + '\n')
    manifest, local = pending_fixture(c, a, 'prepared', gen_old, gen_new)
    att_env(c.root, 'pm_state_init "$STATE" >/dev/null; pm_receipt_write "$STATE" %s '
                    '%s dev1 failed pre-commit %s %s %s prepared >/dev/null'
             % (a, shell_quote(manifest['snapshot_id']), gen_new,
                shell_quote(manifest['bundle_digest']), shell_quote(local)))
    inbox = c.root / 'inbox'
    ro_bind_dir(inbox)
    try:
        out = driver_env(c.root, 'ATT=%s; pm_clear_txn "$ST" "$ATT"; echo rc=$?' % a)
    finally:
        subprocess.run(['umount', str(inbox)])
    case.check('unremovable-rc', out.stdout.strip().endswith(b'rc=1'),
               out.stdout.decode() + out.stderr.decode())
    case.check('unremovable-freeze', c.exists('state/freeze'))
    case.check('unremovable-claimed-kept', c.exists('inbox/claimed-' + a))
    case.check('unremovable-pending-kept', c.exists('state/pending.json'))
    case.check('unremovable-claim-kept', c.exists('state/claim.json'))
    # The operator clears the freeze; recovery completes the terminal state.
    (c.root / 'state' / 'freeze').unlink()
    r = c.apply(mode='--reconcile-only')
    case.check('unremovable-recovery', r.returncode == 0, r.stderr.decode())
    case.check('unremovable-recovery-clean',
               not c.exists('state/pending.json') and
               not c.exists('state/claim.json') and
               not c.exists('inbox/claimed-' + a))
    case.check('unremovable-recovery-receipt',
               (c.receipt(a) or {}).get('error') == 'pre-commit', str(c.receipt(a)))


def test_inflight_durability(case):
    """a barrier that cannot be flushed is a failure - the
    commit is never sent and no bundle is published."""
    global SUITE
    SUITE = 'inflight-durability'
    c = sandbox('inflight-durability')
    src = c.source(version=2)
    log = c.root / 'transport.log'
    original = publish._fsync_dir

    def boom(path):
        raise OSError(28, 'No space left on device (simulated)')

    saved = dict(os.environ)
    os.environ['FAKE_TRANSPORT_LOG'] = str(log)
    publish._fsync_dir = boom
    try:
        try:
            c.publish(src, att('dur-1'))
            failure = None
        except publish.PublishFailure as caught:
            failure = caught
    finally:
        publish._fsync_dir = original
        os.environ.clear()
        os.environ.update(saved)
    # the out_dir chain is flushed before the lock, so the
    # failure surfaces before any attempt exists - no record, no token leak.
    case.check('durability-failed', failure is not None and
               failure.token == 'inflight-write-failed', repr(failure))
    commits = [line for line in (log.read_text() if log.exists() else '').splitlines()
               if line.startswith('SSH') and 'publish.sh' in line]
    case.check('durability-no-commit', commits == [], '\n'.join(commits))
    case.check('durability-no-bundle', not any(c.root.glob('inbox/bundle-*')))
    case.check('durability-no-stage', not any(c.root.glob('inbox/.stage-*')))
    case.check('durability-no-inflight',
               not (c.root / 'out' / '_inflight' / 'dev1.json').exists())


def test_inflight_parent_fsync(case):
    """the _inflight directory chain is flushed level by level
    and a failed parent flush is inflight-write-failed - never a commit."""
    global SUITE
    SUITE = 'inflight-parent-fsync'
    original = publish._fsync_dir
    saved = dict(os.environ)

    # (a) The parent of _inflight cannot be flushed: no record, no stage kept,
    #     no commit, no bundle.
    c = sandbox('inflight-parent-fsync')
    src = c.source(version=2)
    log = c.root / 'transport.log'
    out = c.root / 'out'
    flushed = []

    def fail_on_parent(path):
        flushed.append(Path(path))
        if Path(path) == out:
            raise OSError(5, 'simulated parent flush failure')
        return original(path)

    os.environ['FAKE_TRANSPORT_LOG'] = str(log)
    publish._fsync_dir = fail_on_parent
    try:
        try:
            c.publish(src, att('pfsync-1'))
            failure = None
        except publish.PublishFailure as caught:
            failure = caught
    finally:
        publish._fsync_dir = original
        os.environ.clear()
        os.environ.update(saved)
    case.check('parent-fsync-failed', failure is not None and
               failure.token == 'inflight-write-failed', repr(failure))
    commits = [line for line in (log.read_text() if log.exists() else '').splitlines()
               if line.startswith('SSH') and 'publish.sh' in line]
    case.check('parent-fsync-no-commit', commits == [], '\n'.join(commits))
    case.check('parent-fsync-no-bundle', not any(c.root.glob('inbox/bundle-*')),
               str(list(c.root.glob('inbox/bundle-*'))))
    case.check('parent-fsync-no-record',
               not (out / '_inflight' / 'dev1.json').exists())
    case.check('parent-fsync-attempted', out in flushed, str(flushed))

    # (b) A missing out directory is created level by level, and *every* newly
    #     created level's parent is flushed - not just the leaf.
    c = sandbox('inflight-parent-chain')
    out = c.root / 'deep' / 'a' / 'b'
    seen = []

    def record_fsync(path):
        seen.append(Path(path))
        return original(path)

    publish._fsync_dir = record_fsync
    try:
        publish.write_inflight(str(out), 'dev1', {
            'schema': 1, 'device_id': 'dev1', 'attempt': att('chain-1'),
            'snapshot_id': 'v2-000000000002',
            'bundle_digest': 'sha256:' + 'a' * 64,
            'status': 'committing', 'recorded_at': '2026-11-30T00:00:00Z'})
    finally:
        publish._fsync_dir = original
    folder = out / '_inflight'
    case.check('chain-record-written', (folder / 'dev1.json').is_file())
    required = {c.root, c.root / 'deep', c.root / 'deep' / 'a', out, folder}
    case.check('chain-every-parent-flushed', required.issubset(set(seen)),
               'missing=%s seen=%s' % (sorted(map(str, required - set(seen))),
                                       sorted(map(str, seen))))

    # (c) An intermediate parent cannot be flushed mid-chain: the record never
    #     appears and the failure is bounded.
    c = sandbox('inflight-parent-midfail')
    out = c.root / 'x' / 'y' / 'z'
    mid = c.root / 'x' / 'y'

    def fail_mid(path):
        if Path(path) == mid:
            raise OSError(5, 'simulated mid-chain flush failure')
        return original(path)

    publish._fsync_dir = fail_mid
    try:
        publish.write_inflight(str(out), 'dev1', {
            'schema': 1, 'device_id': 'dev1', 'attempt': att('chain-2'),
            'snapshot_id': 'v2-000000000002',
            'bundle_digest': 'sha256:' + 'a' * 64,
            'status': 'committing', 'recorded_at': '2026-11-30T00:00:00Z'})
        mid_failure = None
    except publish.PublishFailure as failure:
        mid_failure = failure
    finally:
        publish._fsync_dir = original
    case.check('chain-mid-failure-token', mid_failure is not None and
               mid_failure.token == 'inflight-write-failed', repr(mid_failure))
    case.check('chain-mid-no-record',
               not (out / '_inflight' / 'dev1.json').exists())


def test_inflight_dirchain_durable(case):
    """the very first publish makes the whole ``out_dir`` chain and
    ``_inflight`` provably durable *before* any remote call, the failure of any
    single parent flush blocks the commit, and a retry over the residual
    directories flushes the full chain again instead of trusting "it exists"."""
    global SUITE
    SUITE = 'inflight-dirchain'
    original = publish._fsync_dir
    saved = dict(os.environ)

    def transport_for(events):
        holder = publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                   host='localhost', user='root', port='22',
                                   env=dict(os.environ))
        raw_ssh, raw_scp = holder.ssh, holder.scp

        def ssh(command):
            events.append(('ssh', command))
            return raw_ssh(command)

        def scp(local, remote):
            events.append(('scp', str(local)))
            return raw_scp(local, remote)

        holder.ssh = ssh
        holder.scp = scp
        return holder

    def publish_at(c, src, out, attempt, events):
        return publish.publish_one(str(src), str(c.inventory()), c.device,
                                   str(c.root / 'inbox'), str(c.root / 'state'),
                                   str(out), 'eng1', str(PUBLISHER),
                                   transport_for(events), wait=0,
                                   attempt=attempt)

    # (a) A three-level out_dir that does not exist yet: every level's parent is
    #     flushed from the normal publish entry point, and all of it happens
    #     before the commit command leaves the controller.
    c = sandbox('dirchain-order')
    src = c.source(version=2)
    out = c.root / 'deep' / 'a' / 'b' / 'c'
    events = []

    def record(path):
        events.append(('fsync', Path(path)))
        return original(path)

    publish._fsync_dir = record
    try:
        record_ = publish_at(c, src, out, att('chain-order'), events)
    finally:
        publish._fsync_dir = original
        os.environ.clear()
        os.environ.update(saved)
    folder = out / '_inflight'
    # Parents of a, b and c: every one of them must carry the entry of a level
    # the first publish created.
    parents = [c.root, c.root / 'deep', c.root / 'deep' / 'a',
               c.root / 'deep' / 'a' / 'b']
    flushed = [path for kind, path in events if kind == 'fsync']
    commit_at = [index for index, (kind, value) in enumerate(events)
                 if kind == 'ssh' and 'publish.sh' in value]
    case.check('dirchain-published', record_['publish_status'] == 'published',
               str(record_))
    case.check('dirchain-parents-flushed', all(item in flushed for item in parents),
               'missing=%s' % [str(item) for item in parents if item not in flushed])
    case.check('dirchain-inflight-flushed', folder in flushed,
               str([str(item) for item in flushed]))
    case.check('dirchain-commit-sent', len(commit_at) == 1, str(commit_at))

    def first_flush(item):
        found = [index for index, (kind, value) in enumerate(events)
                 if kind == 'fsync' and value == item]
        return found[0] if found else None

    if commit_at:
        # The *first* flush of each level must precede the commit command; the
        # barrier is later rewritten (awaiting receipt), which is fine.
        late = [str(item) for item in parents
                if first_flush(item) is None or first_flush(item) > commit_at[0]]
        case.check('dirchain-parents-before-commit', late == [], str(late))
        case.check('dirchain-inflight-before-commit',
                   first_flush(folder) is not None and
                   first_flush(folder) < commit_at[0], str(first_flush(folder)))

    # (b) A flush failure at each of the three parent levels: no transport call
    #     at all, no bundle, no inflight record.
    for level in ('l1', 'l2', 'l3'):
        c = sandbox('dirchain-fail-' + level)
        src = c.source(version=2)
        out = c.root / 'x' / 'y' / 'z'
        # l1: the sandbox root (parent of x); l2: x (parent of y); l3: y
        # (parent of z) - one flush per level of a three-level out_dir.
        poison = {'l1': c.root, 'l2': c.root / 'x', 'l3': c.root / 'x' / 'y'}[level]
        log = c.root / 'transport.log'
        events = []
        os.environ['FAKE_TRANSPORT_LOG'] = str(log)

        def inject(path, poison=poison):
            events.append(('fsync', Path(path)))
            if Path(path) == poison:
                raise OSError(5, 'simulated flush failure at ' + str(poison))
            return original(path)

        publish._fsync_dir = inject
        try:
            try:
                publish_at(c, src, out, att('chain-' + level), events)
                failure = None
            except publish.PublishFailure as caught:
                failure = caught
        finally:
            publish._fsync_dir = original
            os.environ.clear()
            os.environ.update(saved)
        case.check('dirchain-%s-failed' % level,
                   failure is not None and failure.token == 'inflight-write-failed',
                   repr(failure))
        case.check('dirchain-%s-no-transport' % level,
                   [item for item in events if item[0] in ('ssh', 'scp')] == [],
                   str([item for item in events if item[0] in ('ssh', 'scp')]))
        case.check('dirchain-%s-no-bundle' % level,
                   not any(c.root.glob('inbox/bundle-*')),
                   str(list(c.root.glob('inbox/bundle-*'))))
        case.check('dirchain-%s-no-inflight' % level,
                   not (out / '_inflight' / 'dev1.json').exists())
        case.check('dirchain-%s-no-transport-log' % level,
                   not log.exists() or log.read_text() == '',
                   log.read_text() if log.exists() else '')

    # (c) Retry over the residual x/y left by the mid-chain failure (the chain
    #     walks a level at a time, so the level after the failure point is not
    #     created yet): the whole chain of parents is flushed again - an existing
    #     directory is not evidence of durability - and the publish then completes.
    c = sandbox('dirchain-retry')
    src = c.source(version=2)
    out = c.root / 'x' / 'y' / 'z'
    events = []
    first_poison = c.root / 'x' / 'y'

    def first(path):
        if Path(path) == first_poison:
            raise OSError(5, 'simulated flush failure')
        return original(path)

    publish._fsync_dir = first
    try:
        try:
            publish_at(c, src, out, att('chain-retry-1'), events)
        except publish.PublishFailure:
            pass
    finally:
        publish._fsync_dir = original
    case.check('dirchain-residual-exists',
               (c.root / 'x').is_dir() and
               (c.root / 'x' / 'y').is_dir(),
               'x=%s y=%s z=%s' % ((c.root / 'x').is_dir(),
                                   (c.root / 'x' / 'y').is_dir(), out.is_dir()))

    events = []
    retry_flushed = []

    def retry_record(path):
        retry_flushed.append(Path(path))
        return original(path)

    publish._fsync_dir = retry_record
    try:
        retry = publish_at(c, src, out, att('chain-retry-2'), events)
    finally:
        publish._fsync_dir = original
        os.environ.clear()
        os.environ.update(saved)
    full_chain = [c.root, c.root / 'x', c.root / 'x' / 'y']
    case.check('dirchain-retry-published', retry['publish_status'] == 'published',
               str(retry))
    case.check('dirchain-retry-full-chain',
               all(item in retry_flushed for item in full_chain),
               'missing=%s' % [str(item) for item in full_chain
                               if item not in retry_flushed])
    case.check('dirchain-retry-inflight-dir-flushed', out in retry_flushed,
               str([str(item) for item in retry_flushed]))
    case.check('dirchain-retry-bundle',
               any(c.root.glob('inbox/bundle-*')),
               str(list(c.root.glob('inbox/bundle-*'))))


def test_receipt_error_enumeration(case):
    """only the device contract's bounded error tokens settle a
    failed receipt; format-valid strangers keep the barrier."""
    global SUITE
    SUITE = 'receipt-error-enum'
    contract = (COMMON / 'contract' / 'receipt.sh').read_text()
    import re as _re
    match = _re.search(r"PM_RECEIPT_ERRORS='([^']*)'", contract, _re.S)
    device_errors = set(match.group(1).split()) if match else set()
    case.check('mirror-matches-contract',
               bool(device_errors) and device_errors == set(publish.RECEIPT_ERRORS),
               'device=%s controller=%s' % (sorted(device_errors),
                                            sorted(publish.RECEIPT_ERRORS)))

    def scene(name):
        c = sandbox('receipt-error-' + name)
        src = c.source(version=2)
        saved = dict(os.environ)
        os.environ['FAKE_SSH_EMPTY_COMMIT'] = '1'
        try:
            c.publish(src, att('re-' + name))
        finally:
            os.environ.clear()
            os.environ.update(saved)
        record = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
        (c.root / 'state' / 'receipts').mkdir(parents=True, exist_ok=True)
        return c, src, record

    def write_receipt(c, record, **over):
        receipt = {
            'schema': 1, 'attempt': record['attempt'], 'device_id': 'dev1',
            'snapshot_id': record['snapshot_id'], 'result': 'applied', 'error': None,
            'gen': '0123456789abcdef', 'bundle_digest': record['bundle_digest'],
            'local_inputs_digest': 'sha256:' + 'b' * 64, 'stage': 'verified',
            'at': '2026-11-30T00:00:00Z'}
        receipt.update(over)
        (c.root / 'state' / 'receipts' / (record['attempt'] + '.json')).write_text(
            json.dumps(receipt) + '\n')

    # Every legal reason settles the attempt and replaces the barrier.
    for error in sorted(publish.RECEIPT_ERRORS):
        c, src, record = scene('ok-' + error)
        write_receipt(c, record, result='failed', error=error)
        published = c.publish_auto(src)
        case.check('legal-%s-settles' % error,
                   published['publish_status'] == 'published' and
                   published['attempt'] != record['attempt'], str(published))
        inside = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
        case.check('legal-%s-new-barrier' % error,
                   inside.get('attempt') == published['attempt'], str(inside))

    # A well-formed but unknown reason, a missing one, a wrong type, or an
    # error on a non-failed result never settles: the barrier stays.
    illegal = (
        ('stranger-config', {'result': 'failed', 'error': 'invalid-config'}),
        ('stranger-snapshot', {'result': 'failed', 'error': 'invalid-snapshot'}),
        ('stranger-write', {'result': 'failed', 'error': 'receipt-write-failed'}),
        ('stranger-generic', {'result': 'failed', 'error': 'publish-failed'}),
        ('missing-error', {'result': 'failed', 'error': None}),
        ('wrong-type', {'result': 'failed', 'error': 5}),
        ('error-on-success', {'result': 'applied', 'error': 'unknown'}),
    )
    for label, override in illegal:
        c, src, record = scene(label)
        write_receipt(c, record, **override)
        try:
            c.publish_auto(src)
            failure = None
        except publish.PublishInFlight as caught:
            failure = caught
        case.check('%s-blocked' % label, failure is not None and
                   failure.token == 'redelivery-blocked', repr(failure))
        inside = json.loads((c.root / 'out' / '_inflight' / 'dev1.json').read_text())
        case.check('%s-barrier-kept' % label,
                   inside.get('attempt') == record['attempt'], str(inside))


def test_stage_retained_after_commit_start(case):
    """a stage is deleted only when the remote commit provably
    never began. Once it started, a transport error keeps stage + barrier."""
    global SUITE
    SUITE = 'stage-after-commit'
    saved = dict(os.environ)

    # (a) The commit command was sent and the transport blew up: outcome
    #     unknown, so stage and inflight stay and the next round is refused.
    c = sandbox('stage-after-commit')
    src = c.source(version=2)
    attempt = att('sacc-1')
    log = c.root / 'transport.log'

    class Exploding(publish.Transport):
        def ssh(self, command):
            if 'publish.sh' in command:
                self.calls.append(['raise', command])
                raise ConnectionResetError(104, 'simulated connection reset')
            return publish.Transport.ssh(self, command)

    os.environ['FAKE_TRANSPORT_LOG'] = str(log)
    try:
        transport = Exploding(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                              host='localhost', user='root', port='22',
                              env=dict(os.environ))
        record = publish.publish_one(str(src), str(c.inventory()), c.device,
                                     str(c.root / 'inbox'), str(c.root / 'state'),
                                     str(c.root / 'out'), 'eng1', str(PUBLISHER),
                                     transport, wait=0, attempt=attempt)
        stage = c.root / 'inbox' / ('.stage-' + attempt)
        inflight = c.root / 'out' / '_inflight' / 'dev1.json'
        case.check('commit-unknown', record['publish_status'] == 'committed-unknown'
                   and record['error'] == 'committed-unknown', str(record))
        case.check('stage-kept', stage.is_dir(), str(list(c.root.glob('inbox/*'))))
        case.check('inflight-kept', inflight.is_file())
        stored = json.loads(inflight.read_text()) if inflight.is_file() else {}
        case.check('inflight-same-attempt', stored.get('attempt') == attempt, str(stored))
        case.check('inflight-unknown-status',
                   stored.get('status') in ('committing', 'committed-unknown'), str(stored))
        case.check('no-bundle', not any(c.root.glob('inbox/bundle-*')))
        try:
            c.publish_auto(src)
            blocked = None
        except publish.PublishInFlight as failure:
            blocked = failure
        case.check('next-attempt-blocked', blocked is not None and
                   blocked.token == 'redelivery-blocked' and blocked.attempt == attempt,
                   repr(blocked))
        case.check('next-no-new-stage',
                   sorted(p.name for p in c.root.glob('inbox/.stage-*')) ==
                   ['.stage-' + attempt])
    finally:
        os.environ.clear()
        os.environ.update(saved)

    # (b) A failure *before* the commit command is proof that nothing started:
    #     the private stage is removed and no barrier is left behind.
    c = sandbox('stage-before-commit')
    src = c.source(version=2)
    attempt = att('sacc-2')

    class UploadBoom(publish.Transport):
        def scp(self, local, remote):
            raise ConnectionResetError(104, 'simulated upload failure')

    transport = UploadBoom(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                           host='localhost', user='root', port='22',
                           env=dict(os.environ))
    try:
        publish.publish_one(str(src), str(c.inventory()), c.device,
                            str(c.root / 'inbox'), str(c.root / 'state'),
                            str(c.root / 'out'), 'eng1', str(PUBLISHER),
                            transport, wait=0, attempt=attempt)
        raised = None
    except Exception as exc:
        raised = exc
    case.check('precommit-raised', isinstance(raised, ConnectionResetError), repr(raised))
    case.check('precommit-stage-removed',
               not (c.root / 'inbox' / ('.stage-' + attempt)).is_dir())
    case.check('precommit-no-inflight',
               not (c.root / 'out' / '_inflight' / 'dev1.json').exists())


def test_dirchain_boundaries(case):
    """the output directory contract.

    (a) ``--out`` must be absolute: a relative path is refused at startup
        (out-not-absolute) and nothing is created - not by publish_one and not
        by the CLI entry point.
    (b) an absolute multi-level out_dir is created and every level's parent is
        flushed from normal publish entry.
    (c) across a mount point the chain is still walked from ``/`` to target in
        order, and the mount root's parent (in the outer filesystem) is flushed
        instead of being skipped.
    (d) a flush failure at any single level - including the mount level - blocks
        the commit: no transport call, no bundle, no barrier.
    (e) retrying over the residual directories re-flushes the full chain rather
        than trusting "it exists", and then publishes.
    """
    global SUITE
    SUITE = 'dirchain-boundaries'
    original = publish._fsync_dir
    saved = dict(os.environ)

    def make_transport():
        return publish.Transport(ssh_bin=str(FAKE_SSH), scp_bin=str(FAKE_SCP),
                                 host='localhost', user='root', port='22',
                                 env=dict(os.environ))

    def publish_to(c, src, out, attempt):
        return publish.publish_one(str(src), str(c.inventory()), c.device,
                                   str(c.root / 'inbox'), str(c.root / 'state'),
                                   str(out), 'eng1', str(PUBLISHER),
                                   make_transport(), wait=0, attempt=attempt)

    # (a) relative --out refused by publish_one, nothing created.
    c = sandbox('dirchain-rel')
    src = c.source(version=2)
    saved_cwd = os.getcwd()
    os.chdir(str(c.root))
    try:
        try:
            publish.publish_one(str(src), str(c.inventory()), c.device,
                                str(c.root / 'inbox'), str(c.root / 'state'),
                                'rel/out', 'eng1', str(PUBLISHER),
                                make_transport(), wait=0, attempt=att('rel-1'))
            rel_failure = None
        except publish.PublishFailure as failure:
            rel_failure = failure
    finally:
        os.chdir(saved_cwd)
    case.check('rel-refused-token', rel_failure is not None and
               rel_failure.token == 'out-not-absolute', repr(rel_failure))
    case.check('rel-not-created', not (c.root / 'rel').exists(),
               str(sorted(p.name for p in c.root.iterdir())))
    case.check('rel-no-bundle', not any(c.root.glob('inbox/bundle-*')))
    case.check('rel-no-stage', not any(c.root.glob('inbox/.stage-*')))

    # (a2) the CLI entry point refuses a relative --out before touching anything.
    ccli = sandbox('dirchain-relcli')
    saved_cwd = os.getcwd()
    os.chdir(str(ccli.root))
    try:
        rc = publish.main(['--bundle', str(ccli.root / 'src'),
                           '--devices', str(ccli.inventory()),
                           '--device', ccli.device,
                           '--inbox', str(ccli.root / 'inbox'),
                           '--state', str(ccli.root / 'state'),
                           '--out', 'relcli/out',
                           '--engine-version', 'eng1',
                           '--publisher-script', str(PUBLISHER)])
    finally:
        os.chdir(saved_cwd)
    case.check('cli-rel-refused', rc == 1, str(rc))
    case.check('cli-rel-not-created', not (ccli.root / 'relcli').exists(),
               str(sorted(p.name for p in ccli.root.iterdir())))

    # (b) absolute multi-level chain: every parent is flushed before commit.
    c = sandbox('dirchain-abs')
    src = c.source(version=2)
    out = c.root / 'deep' / 'a' / 'b' / 'c'
    events = []

    def record_abs(path):
        events.append(Path(path))
        return original(path)

    publish._fsync_dir = record_abs
    try:
        abs_rec = publish_to(c, src, out, att('abs-1'))
    finally:
        publish._fsync_dir = original
    parents = [c.root, c.root / 'deep', c.root / 'deep' / 'a',
               c.root / 'deep' / 'a' / 'b']
    case.check('abs-published', abs_rec['publish_status'] == 'published',
               str(abs_rec))
    case.check('abs-parents-flushed', all(item in events for item in parents),
               'missing=%s' % [str(item) for item in parents if item not in events])
    case.check('abs-inflight-parent-flushed', out in events,
               str([str(item) for item in events]))

    # (c) cross a mount point: chain still ordered root->target and the mount
    #     root's parent (outer fs) is flushed, not skipped.
    c = sandbox('dirchain-mount')
    src = c.source(version=2)
    mnt = mount_tmpfs(c, 'mnt', '8m')
    out = mnt / 'a' / 'b'
    flushed = []

    def record_mount(path):
        flushed.append(Path(path))
        return original(path)

    try:
        publish._fsync_dir = record_mount
        try:
            mount_rec = publish_to(c, src, out, att('mount-1'))
        finally:
            publish._fsync_dir = original
        chain = [c.root, mnt, mnt / 'a', out, out / '_inflight']

        def first_index(item):
            for index, seen in enumerate(flushed):
                if seen == item:
                    return index
            return None

        indices = [first_index(item) for item in chain]
        case.check('mount-published', mount_rec['publish_status'] == 'published',
                   str(mount_rec))
        case.check('mount-chain-ordered',
                   all(i is not None for i in indices) and indices == sorted(indices),
                   str(list(zip([str(i) for i in chain], indices))))
        mount_at = [i for i, seen in enumerate(flushed) if seen == mnt]
        case.check('mount-parent-flushed-after-cross',
                   bool(mount_at) and any(seen == c.root for seen in
                                          flushed[mount_at[0] + 1:]),
                   'mount_at=%s tail=%s' % (mount_at,
                                            [str(i) for i in flushed[mount_at[0] + 1:
                                                                    mount_at[0] + 3]]))
    finally:
        umount(mnt)

    # (d) a flush failure at the mount level blocks the commit: no transport,
    #     no bundle, no barrier.
    c = sandbox('dirchain-mount-fail')
    src = c.source(version=2)
    mnt = mount_tmpfs(c, 'mnt', '8m')
    out = mnt / 'a' / 'b'
    log = c.root / 'transport.log'
    os.environ['FAKE_TRANSPORT_LOG'] = str(log)

    def poison_mount(path):
        if Path(path) == mnt:
            raise OSError(5, 'simulated flush failure at the mount point')
        return original(path)

    try:
        publish._fsync_dir = poison_mount
        try:
            try:
                publish_to(c, src, out, att('mount-fail-1'))
                mount_failure = None
            except publish.PublishFailure as failure:
                mount_failure = failure
        finally:
            publish._fsync_dir = original
        case.check('mount-fail-token', mount_failure is not None and
                   mount_failure.token == 'inflight-write-failed',
                   repr(mount_failure))
        case.check('mount-fail-no-inflight',
                   not (out / '_inflight' / 'dev1.json').exists())
    finally:
        umount(mnt)
        os.environ.clear()
        os.environ.update(saved)
    case.check('mount-fail-no-commit',
               not log.exists() or 'publish.sh' not in log.read_text(),
               log.read_text() if log.exists() else '')
    case.check('mount-fail-no-bundle', not any(c.root.glob('inbox/bundle-*')),
               str(sorted(p.name for p in c.root.glob('inbox/bundle-*'))))
    case.check('mount-fail-no-stage', not any(c.root.glob('inbox/.stage-*')))

    # (e) retry re-flushes every level of the residual chain, then publishes.
    c = sandbox('dirchain-retry2')
    src = c.source(version=2)
    out = c.root / 'p' / 'q' / 'r'

    def first_poison(path):
        if Path(path) == c.root / 'p' / 'q':
            raise OSError(5, 'simulated mid-chain failure')
        return original(path)

    publish._fsync_dir = first_poison
    try:
        try:
            publish_to(c, src, out, att('retry2-a'))
        except publish.PublishFailure:
            pass
    finally:
        publish._fsync_dir = original
    retry_flushed = []

    def retry_record(path):
        retry_flushed.append(Path(path))
        return original(path)

    publish._fsync_dir = retry_record
    try:
        retry_rec = publish_to(c, src, out, att('retry2-b'))
    finally:
        publish._fsync_dir = original
    full_chain = [c.root, c.root / 'p', c.root / 'p' / 'q', out]
    case.check('retry-published', retry_rec['publish_status'] == 'published',
               str(retry_rec))
    case.check('retry-refull-chain',
               all(item in retry_flushed for item in full_chain),
               'missing=%s' % [str(item) for item in full_chain
                               if item not in retry_flushed])
    case.check('retry-parent-entry-flushed',
               c.root in retry_flushed and
               retry_flushed.index(c.root) < retry_flushed.index(out),
               str([str(item) for item in retry_flushed[:6]]))


def build_with_owner_rules(build_jq, workdir, base, owner_rules):
    """Run build.jq on one fixture: one measured node, no pools, owner rules."""
    workdir.mkdir(parents=True, exist_ok=True)
    docs = {
        'snapshot': {'nodes': [{
            'tag': 'n1', 'source_id': 's1',
            'outbound': {'tag': 'n1', 'protocol': 'vless',
                         'settings': {'vnext': [{
                             'address': '192.0.2.1', 'port': 443,
                             'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                        'encryption': 'none'}]}]},
                         'streamSettings': {'network': 'tcp'}}}]},
        'measurements': [{'tag': 'n1', 'eligible': True, 'score': 1.0,
                          'country': 'US', 'sites': {}}],
        'rules': {'pools': [], 'default_pool': {'name': 'auto', 'take': 1}},
        'devices': {'devices': [{'health_port': 10810, 'inbounds': [],
                                 'owner_rules': owner_rules, 'dns': {}}]},
    }
    args = [DEVICE_JQ, '-e']
    for name in ('snapshot', 'measurements', 'rules', 'devices'):
        path = workdir / (name + '.json')
        path.write_text(json.dumps(docs[name], separators=(',', ':')) + '\n')
        args += ['--slurpfile', name, str(path)]
    base_path = workdir / 'base.json'
    base_path.write_text(json.dumps(base, separators=(',', ':')) + '\n')
    result = subprocess.run(args + ['-f', str(build_jq), str(base_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True, timeout=60)
    if result.returncode != 0:
        raise AssertionError('build.jq failed: %s' % result.stderr[-500:])
    return json.loads(result.stdout)


def test_build_conventional_outbounds(case):
    """A rule naming direct/block without that outbound must get it back once.

    A generation whose base config carries no direct/block outbound but whose
    owner rules still name them used to produce a config Xray refuses at load
    time ("non existing outTag: direct"). build.jq now synthesizes exactly the
    referenced conventional outbound, and never duplicates one already there.
    """
    jq_program = COMMON / 'core' / 'build.jq'
    work = case.root / 'build-jq'

    doc = build_with_owner_rules(jq_program, work / 'missing', {'outbounds': []}, [
        {'type': 'field', 'domain': ['geoip:private', 'geoip:cn'],
         'outboundTag': 'direct', 'ruleTag': 'owner:cn'},
        {'type': 'field', 'domain': ['geosite:private', 'geosite:cn'],
         'outboundTag': 'block', 'ruleTag': 'owner:block'},
    ])
    outs = {item['tag']: item for item in doc['outbounds']}
    case.check('build-jq/direct-added',
               outs.get('direct', {}).get('protocol') == 'freedom', str(outs))
    case.check('build-jq/direct-settings', outs.get('direct', {}).get('settings') == {})
    case.check('build-jq/block-added',
               outs.get('block', {}).get('protocol') == 'blackhole', str(outs))
    case.check('build-jq/block-settings', outs.get('block', {}).get('settings') == {})
    case.check('build-jq/unique-outbound-tags', len(outs) == len(doc['outbounds']))
    case.check('build-jq/owner-rules-kept',
               any(rule.get('outboundTag') == 'direct' for rule in doc['routing']['rules'])
               and any(rule.get('outboundTag') == 'block' for rule in doc['routing']['rules']))

    doc = build_with_owner_rules(
        jq_program, work / 'present',
        {'outbounds': [{'tag': 'direct', 'protocol': 'freedom', 'settings': {}}]},
        [{'type': 'field', 'domain': ['geoip:cn'],
          'outboundTag': 'direct', 'ruleTag': 'owner:cn'}])
    tags = [item['tag'] for item in doc['outbounds']]
    case.check('build-jq/existing-not-duplicated', tags.count('direct') == 1, str(tags))
    case.check('build-jq/unreferenced-block-not-added', 'block' not in tags, str(tags))

    doc = build_with_owner_rules(jq_program, work / 'none', {'outbounds': []}, [
        {'type': 'field', 'domain': ['example.com'],
         'balancerTag': 'auto', 'ruleTag': 'owner:site'}])
    tags = [item['tag'] for item in doc['outbounds']]
    case.check('build-jq/no-reference-no-outbound',
               'direct' not in tags and 'block' not in tags, str(tags))

    copies = [COMMON / 'core' / 'build.jq',
              COMMON.parent / 'android' / 'core' / 'build.jq',
              COMMON.parent / 'linux' / 'core' / 'build.jq',
              COMMON.parent / 'windows' / 'lib' / 'jq' / 'build.jq']
    case.check('build-jq/four-copies-identical',
               len({path.read_bytes() for path in copies}) == 1,
               str([str(path) for path in copies]))


def run_build(build_jq, workdir, docs):
    """Run build.jq over DOCS and return (parsed document, raw stdout bytes)."""
    workdir.mkdir(parents=True, exist_ok=True)
    args = [DEVICE_JQ, '-e']
    for name in ('snapshot', 'measurements', 'rules', 'devices'):
        path = workdir / (name + '.json')
        path.write_text(json.dumps(docs[name], separators=(',', ':')) + '\n')
        args += ['--slurpfile', name, str(path)]
    base_path = workdir / 'base.json'
    base_path.write_text(json.dumps(docs.get('base', {}), separators=(',', ':')) + '\n')
    result = subprocess.run(args + ['-f', str(build_jq), str(base_path)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            timeout=60)
    if result.returncode != 0:
        raise AssertionError('build.jq failed: %s' % result.stderr[-500:])
    return json.loads(result.stdout), result.stdout


def relay_fixture(filter_mode=None, relays=None):
    """One snapshot, four measured nodes, a gemini/openai pool and auto."""
    nodes = [{'tag': 'n%d' % i, 'source_id': 's%d' % i,
              'outbound': {'tag': 'n%d' % i, 'protocol': 'vless',
                           'settings': {'vnext': [{
                               'address': '192.0.2.%d' % i, 'port': i,
                               'users': [{'id': '11111111-1111-4111-8111-111111111111',
                                          'encryption': 'none'}]}]},
                           'streamSettings': {'network': 'tcp'}}}
             for i in range(1, 5)]
    measurements = [{'tag': 'n%d' % i, 'eligible': True, 'score': float(i),
                     'country': 'US',
                     'sites': {'gemini': True, 'openai': True}}
                    for i in range(1, 5)]
    gemini = {'name': 'gemini', 'enabled': True,
              'match': {'countries': None, 'exclude_tags': []}, 'take': 2,
              'domains': ['domain:gemini.google.com'],
              'empty_policy': 'block'}
    if filter_mode is not None:
        gemini['filter'] = filter_mode
    rules = {'schema_version': 1,
             'pools': [gemini,
                       {'name': 'openai', 'enabled': True,
                        'match': {'countries': None, 'exclude_tags': []},
                        'take': 2, 'domains': ['domain:openai.com'],
                        'empty_policy': 'fallback'}],
             'default_pool': {'name': 'auto', 'take': 2}}
    device = {'health_port': 10810, 'inbounds': [], 'owner_rules': [], 'dns': {}}
    if relays is not None:
        device['pool_relays'] = relays
    return {'snapshot': {'schema_version': 1, 'nodes': nodes},
            'measurements': measurements,
            'rules': rules,
            'devices': {'devices': [device]},
            'base': {'schema_version': 1, 'inbounds': [], 'outbounds': [],
                     'routing': {'rules': [], 'balancers': []}}}


RELAY_PARAMS = {'host': 'relay.example.net', 'port': 8388,
                'protocol': 'shadowsocks', 'method': '2022-blake3-aes-256-gcm',
                'password': 'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=',
                'network': 'tcp'}


def test_relay_and_filter(case):
    """Relay chains and filter:none, with a byte-identical closed state."""
    jq_program = COMMON / 'core' / 'build.jq'
    work = case.root / 'relay-build'

    # Closed state: adding filter:"site" or a disabled relay entry may not
    # change one byte of the generated configuration.
    _, absent = run_build(jq_program, work / 'absent', relay_fixture())
    _, site = run_build(jq_program, work / 'site', relay_fixture('site'))
    _, off = run_build(jq_program, work / 'off',
                       relay_fixture(relays={'gemini': {'enabled': False}}))
    case.check('relay/closed-filter-site-byte-equal', absent == site,
               '%d/%d bytes' % (len(absent), len(site)))
    case.check('relay/closed-disabled-byte-equal', absent == off,
               '%d/%d bytes' % (len(absent), len(off)))

    # filter:none takes the same members as auto, without a site probe.
    doc, _ = run_build(jq_program, work / 'none', relay_fixture('none'))
    outs = {item['tag']: item for item in doc['outbounds']}
    diffs = []
    for index in (0, 1):
        pool = outs.get('pm-gemini-%d' % index, {})
        auto = outs.get('pm-auto-%d' % index, {})
        if pool.get('settings') != auto.get('settings'):
            diffs.append((index, pool.get('settings'), auto.get('settings')))
    case.check('filter-none/members-equal-auto', not diffs, str(diffs))
    rules = doc['routing']['rules']
    case.check('filter-none/no-probe-rule',
               not any(rule.get('ruleTag') == 'pm:probe:gemini' for rule in rules),
               str([rule.get('ruleTag') for rule in rules]))
    case.check('filter-none/site-rule-kept',
               any(rule.get('ruleTag') == 'pm:site:gemini'
                   and rule.get('balancerTag') == 'gemini' for rule in rules),
               str([rule.get('ruleTag') for rule in rules]))
    case.check('filter-none/other-probe-kept',
               any(rule.get('ruleTag') == 'pm:probe:openai' for rule in rules))

    # filter:none + relay: every member gets a hop copy and a landing outbound.
    doc, _ = run_build(jq_program, work / 'none-relay',
                       relay_fixture('none', {'gemini': {'enabled': True,
                                                         'relay': RELAY_PARAMS}}))
    outs = {item['tag']: item for item in doc['outbounds']}
    case.check('relay/hops', all('pm--hop-gemini-%d' % i in outs for i in (0, 1)),
               str(sorted(outs)))
    case.check('relay/landing-dialer',
               all(outs.get('pm-gemini-%d' % i, {}).get('streamSettings', {})
                   .get('sockopt', {}).get('dialerProxy') == 'pm--hop-gemini-%d' % i
                   for i in (0, 1)), str(outs.get('pm-gemini-0')))
    case.check('relay/landing-params',
               outs.get('pm-gemini-0', {}).get('protocol') == 'shadowsocks'
               and outs['pm-gemini-0']['settings']['servers'][0]['address']
               == RELAY_PARAMS['host'])
    balancer = [item for item in doc['routing']['balancers']
                if item['tag'] == 'gemini'][0]
    case.check('relay/selector-landing-only',
               balancer['selector'] == ['pm-gemini-0', 'pm-gemini-1'],
               str(balancer['selector']))
    udp = [rule for rule in doc['routing']['rules']
           if rule.get('ruleTag') == 'pm:relay-udp:gemini']
    case.check('relay/udp-block', len(udp) == 1 and udp[0].get('network') == 'udp'
               and udp[0].get('outboundTag') == 'block', str(udp))
    case.check('relay/block-outbound', outs.get('block', {}).get('protocol') == 'blackhole')
    site_index = [rule.get('ruleTag') for rule in doc['routing']['rules']].index(
        'pm:site:gemini')
    udp_index = [rule.get('ruleTag') for rule in doc['routing']['rules']].index(
        'pm:relay-udp:gemini')
    case.check('relay/udp-before-site', udp_index < site_index,
               '%d < %d' % (udp_index, site_index))


def test_doctor_sources(case):
    """doctor reads source paths from sources.json, never a fixed default.url."""
    global SUITE
    SUITE = 'doctor-sources'
    import base64
    import platform as platform_module
    root = case.root / 'doctor'
    install = root / 'install'
    state = install / 'state'
    sources = state / 'sources'
    for path, mode in ((install, 0o755), (state, 0o700), (sources, 0o700)):
        path.mkdir(parents=True, exist_ok=True)
        os.chmod(path, mode)
    for sub in ('vendor', 'core'):
        (install / sub).mkdir()
    validate = install / 'core' / 'validate.sh'
    validate.write_text('#!/bin/sh\nexit 0\n')
    validate.chmod(0o755)
    for name in ('python3', 'jq', 'ssh', 'scp', 'flock'):
        stub = install / 'vendor' / name
        stub.write_text('#!/bin/sh\nexit 0\n')
        stub.chmod(0o755)
    userinfo = base64.urlsafe_b64encode(b'aes-128-gcm:secret').decode().rstrip('=')
    link = 'ss://%s@example.com:443#node1' % userinfo
    curl = install / 'vendor' / 'curl'
    curl.write_text('#!/bin/sh\ncat >/dev/null 2>&1 || true\n'
                    "printf '%%s\\n' '%s'\nprintf '%%s' 200\n" % link)
    curl.chmod(0o755)
    arch = {'x86_64': 'amd64', 'amd64': 'amd64',
            'aarch64': 'arm64', 'arm64': 'arm64'}.get(
                platform_module.machine().lower())
    if arch:
        xray = install / 'vendor' / ('xray-' + arch)
        xray.write_text('#!/bin/sh\nexit 0\n')
        xray.chmod(0o755)
    for name, body in (('devices.json', '{"schema_version":1,"devices":[]}\n'),
                       ('rules.json', '{}\n'), ('known_hosts', '')):
        path = install / name
        path.write_text(body)
        path.chmod(0o600)
    cfg_path = install / 'config.json'
    config = json.loads((DISTRIBUTOR / 'config' / 'config.example.json').read_text())
    config['install'].update(root=str(install), state=str(state),
                             config=str(cfg_path), units=str(install / 'units'))
    config['python'] = sys.executable
    config['controller']['devices_file'] = str(install / 'devices.json')
    config['controller']['rules_file'] = str(install / 'rules.json')
    config['engine']['shell'] = '/bin/sh'
    config['sources']['private_dir'] = str(sources)
    config['transport']['ssh']['known_hosts'] = str(install / 'known_hosts')
    config['platform']['linux']['package_root'] = str(install / 'pkg-linux')
    config['local_temp'] = str(root)
    cfg_path.write_text(json.dumps(config) + '\n')
    cfg_path.chmod(0o600)

    def doctor():
        result = subprocess.run([sys.executable, '-B',
                                 str(DISTRIBUTOR / 'bin' / 'doctor'),
                                 '--config', str(cfg_path), '--skip-remote'],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                timeout=60)
        return result, (result.stdout + result.stderr).decode('utf-8', 'replace')

    def registry(entries):
        path = sources / 'sources.json'
        path.write_text(json.dumps({'schema': 1, 'sources': entries},
                                   indent=2, sort_keys=True) + '\n')
        os.chmod(path, 0o600)

    def url_file(name, secret):
        path = sources / name
        path.write_text('https://sub.example.com/' + secret + '\n')
        os.chmod(path, 0o600)
        return path

    def entry(name, enabled=True):
        return {'enabled': enabled, 'url_file': str(sources / name)}

    # Multi-source <id>.url layout: the absent legacy default.url is not an error.
    ids = ('alpha', 'beta', 'gamma', 'delta')
    for ident in ids:
        url_file(ident + '.url', 'secret-' + ident)
    registry({ident: entry(ident + '.url') for ident in ids})
    result, text = doctor()
    case.check('multi/exit', result.returncode == 0, text)
    case.check('multi/no-default-url', b'PROBLEM' not in result.stdout, text)
    case.check('multi/no-secret', 'secret-' not in text, text)

    # Disabled sources are skipped like the fetch stage; their file may be absent.
    registry({'alpha': entry('alpha.url'),
              'disabled': entry('missing-disabled.url', enabled=False)})
    result, text = doctor()
    case.check('disabled/exit', result.returncode == 0, text)
    case.check('disabled/missing-ignored', b'PROBLEM' not in result.stdout, text)

    # Explicit url_file path need not equal <id>.url; stale legacy files are ignored.
    url_file('explicit-file.url', 'secret-explicit')
    stale = url_file('default.url', 'secret-stale')
    os.chmod(stale, 0o644)
    registry({'alias': entry('explicit-file.url')})
    result, text = doctor()
    case.check('explicit/exit', result.returncode == 0, text)
    case.check('explicit/no-secret', 'secret-' not in text, text)
    stale.unlink()

    # Legacy single-source default.url layout (enabled defaults to true).
    url_file('default.url', 'secret-legacy')
    registry({'default': {'url_file': str(sources / 'default.url')}})
    result, text = doctor()
    case.check('legacy/exit', result.returncode == 0, text)
    case.check('legacy/no-secret', 'secret-' not in text, text)

    # Missing enabled file is reported without echoing URL contents.
    registry({'alpha': entry('alpha.url'),
              'gone': entry('gone.url')})
    result, text = doctor()
    case.check('missing/exit', result.returncode != 0, text)
    case.check('missing/token', b'source-file-missing-gone' in result.stdout, text)
    case.check('missing/no-secret', 'secret-' not in text, text)

    # A non-private .url file is caught even when it is not default.url.
    os.chmod(sources / 'alpha.url', 0o644)
    registry({'alpha': entry('alpha.url')})
    result, text = doctor()
    case.check('perms/exit', result.returncode != 0, text)
    case.check('perms/token', b'sources-file-permissions' in result.stdout, text)
    os.chmod(sources / 'alpha.url', 0o600)

    # url_file outside the private directory is refused; its value is not echoed.
    registry({'escape': {'enabled': True,
                         'url_file': str(sources / '..' / 'escape.url')}})
    result, text = doctor()
    case.check('invalid-path/exit', result.returncode != 0, text)
    case.check('invalid-path/token',
               b'invalid-source-file-escape' in result.stdout, text)
    case.check('invalid-path/no-echo', b'escape.url' not in result.stdout, text)

    # Real runtime requires a boolean enabled value.
    registry({'alpha': {'enabled': 'yes', 'url_file': str(sources / 'alpha.url')}})
    result, text = doctor()
    case.check('enabled-type/exit', result.returncode != 0, text)
    case.check('enabled-type/token', b'invalid-sources-json' in result.stdout, text)


TESTS = [
    test_digest,    test_lock,
    test_receipt,
    test_state,
    test_first_install,
    test_dedupe,
    test_reconcile_a,
    test_reconcile_b,
    test_runtime_failures,
    test_enospc,
    test_crash_recovery,
    test_publisher,
    test_concurrency,
    test_same_generation,
    test_edges,
    test_steps,
    test_measure,
    test_same_gen_recovery,
    test_commit_point,
    test_restart_refused,
    test_restart_refused_recovery,
    test_restart_refused_barrier_recovery,
    test_attempt_immutable,
    test_reconcile_order,
    test_write_failures,
    test_persistence,
    test_generation_inputs,
    test_state_validation,
    test_path_guard,
    test_digest_inputs,
    test_degraded_round,
    test_p2,
    test_commit_undecidable,
    test_receipt_atomic,
    test_publish_commit,
    test_raw_path,
    test_sync_semantics,
    test_attempt_uuid,
    test_params_vectors,
    test_materialize_four,
    test_write_recovery_consistency,
    test_freeze_first,
    test_applied_classification,
    test_receipt_fields,
    test_recovery_consistency,
    test_recovery_receipt_strict,
    test_inflight_barrier,
    test_lock_inherit,
    test_sync_mode_device,
    test_freeze_zero_write,
    test_concurrency_overlap,
    test_publish_disconnect_before_exec,
    test_publish_disconnect_after_commit,
    test_digest_vectors,
    test_cleanup_order,
    test_pending_crosscheck,
    test_publish_device_lock,
    test_inflight_failclosed,
    test_receipt_settlement,
    test_publish_engine_explicit,
    test_sync_device_env,
    test_hook_fd_interface,
    test_lock_side_effects,
    test_lock_capability_gate,
    test_cleanup_unremovable,
    test_inflight_durability,
    test_inflight_parent_fsync,
    test_inflight_dirchain_durable,
    test_receipt_error_enumeration,
    test_stage_retained_after_commit_start,
    test_dirchain_boundaries,
    test_build_conventional_outbounds,
    test_relay_and_filter,
    test_doctor_sources,
]



def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--only')
    args = parser.parse_args()
    BASE.mkdir(parents=True, exist_ok=True)
    (BASE / 'tmp').mkdir(parents=True, exist_ok=True)
    os.environ['TMPDIR'] = str(BASE / 'tmp')
    os.environ['V11_TMPDIR'] = str(BASE / 'tmp')
    os.environ['PM_TMPROOT'] = str(BASE / 'tmp')
    print('sandbox: %s' % BASE)
    for test in TESTS:
        if args.only and args.only not in test.__name__:
            continue
        case = Case('sandbox-' + test.__name__)
        try:
            test(case)
        except Exception as exc:  # a test harness error is a failure, not a skip
            global FAIL
            FAIL += 1
            FAILURES.append('%s/EXCEPTION' % test.__name__)
            print('FAIL %s/EXCEPTION  %r' % (test.__name__, exc))
    print('')
    print('TOTAL %d  PASS %d  FAIL %d' % (PASS + FAIL, PASS, FAIL))
    if FAILURES:
        print('FAILED: %s' % ', '.join(FAILURES))
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
