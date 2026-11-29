#!/usr/bin/env python3
"""Device-local sampling, shared jq builder, validated atomic commit and rollback."""
import argparse
import contextlib
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

BASE = Path(__file__).resolve().parent
CFG = Path('/usr/local/etc/xray/config.json')
STATE = Path('/var/lib/proxy-pool')


def run(cmd, **kwargs):
    return subprocess.run(cmd, check=True, text=True, capture_output=True, **kwargs)


def digest(data):
    return hashlib.sha256(data).hexdigest()

# Bounded lock waits. The independent rollback timer must never hang forever on
# a stuck writer: it gives up with the journal still armed, so the journal is
# never cancelled, cleared or reported as restored by this path. After a reboot
# the transient timer is gone; the existing central cleanup retry (exact run,
# original locks) remains the recovery path -- there is no boot hook.
LOCK_WAIT = 120
RECOVER_WAIT = 240


def lock_within(lock, timeout):
    """Try to take LOCK_EX for at most timeout seconds; never blocks forever."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            if time.monotonic() >= deadline:
                return False
            time.sleep(min(2, max(0.05, deadline - time.monotonic())))


def atomic(path, data, mode=0o600, uid=None, gid=None):
    fd, name = tempfile.mkstemp(prefix='.pool-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(data)
            os.fchmod(f.fileno(), mode)
            if uid is not None:
                os.fchown(f.fileno(), uid, gid)
            f.flush()
            os.fsync(f.fileno())
        os.replace(name, path)
        directory = os.open(path.parent, os.O_DIRECTORY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def validate_policy(p):
    run(['jq', '-e', '-f', str(BASE / 'validate-policy.jq')],
        input=json.dumps(p, allow_nan=False), timeout=10)


def jq_file(program, cfg, policy, results, dest):
    r = run(['jq', '--slurpfile', 'policy', str(policy), '--slurpfile', 'results',
             str(results), '-f', str(program), str(cfg)])
    dest.write_text(r.stdout)


def validate_xray(path):
    env = {**os.environ, 'XRAY_LOCATION_ASSET': str(CFG.parent)}
    run(['/usr/local/bin/xray', 'run', '-test', '-config', str(path)], env=env, timeout=30)


def verify(require_api=True, proxy=''):
    """Legacy no-inbound probe. The route comes from PD_HEALTH_PROXY.

    A configuration without a ``pm-health-socks`` inbound has no route of its
    own, so this only runs when the operator supplies one; without it the
    candidate is unverified instead of being sent over an invented proxy.
    """
    if not proxy:
        return False
    # No keys/tokens used; a real unauthed API response, not the marketing homepage.
    for _ in range(6):
        r = subprocess.run(['curl', '--noproxy', '', '--proxy', proxy,
                            '-sS', '-o', '/dev/null', '--connect-timeout', '4', '--max-time', '10',
                            '-w', '%{http_code}', 'https://api.openai.com/v1/models'],
                           text=True, capture_output=True, timeout=15)
        if r.returncode == 0 and (r.stdout in ('200', '401') or
                                 (not require_api and r.stdout in ('403', '429'))):
            return True
        time.sleep(3)
    return False


def check_candidate(candidate, policy=None, attempts=14):
    cfg = json.loads(candidate.read_text())
    if not any(i.get('tag') == 'pm-health-socks' for i in cfg.get('inbounds', [])):
        # legacy rollback/test configurations
        return 0 if verify(proxy=os.environ.get('PD_HEALTH_PROXY', '')) else 1
    port = next(i['port'] for i in cfg['inbounds'] if i.get('tag') == 'pm-health-socks')
    deadline=time.monotonic()+130
    for attempt in range(attempts):
        if attempt and time.monotonic()>=deadline:
            break
        try:
            result = subprocess.run(['/bin/sh', str(BASE / 'check-pools.sh'), str(candidate),
                                     str(policy or BASE / 'policy.json'),
                                     f'socks5h://127.0.0.1:{port}'],
                                    capture_output=True, text=True, timeout=55)
        except subprocess.TimeoutExpired:
            if attempt + 1 < attempts:
                time.sleep(min(10,max(0,deadline-time.monotonic())))
            continue
        if result.stdout.strip().startswith('HEALTH '):
            print(result.stdout.strip(),flush=True)
        if result.returncode in (0, 2):
            return result.returncode
        if attempt + 1 < attempts:
            time.sleep(min(10,max(0,deadline-time.monotonic())))
    return 1


def restore_metadata(values):
    for name, value in values.items():
        if Path(name).name != name:
            raise RuntimeError('invalid transaction metadata name')
        path = STATE / name
        if value is None:
            path.unlink(missing_ok=True)
        else:
            atomic(path, value.encode())


def _runtime_restored_once():
    """Restoration is a local runtime property, not external provider health."""
    import socket
    try:
        run(['systemctl', 'is-active', '--quiet', 'xray'], timeout=10)
        cfg = json.loads(CFG.read_text())
        socks = next((i for i in cfg.get('inbounds', [])
                      if i.get('protocol') == 'socks' and i.get('tag') != 'pm-health-socks'), None)
        if socks is None:
            return False
        with socket.create_connection(('127.0.0.1', socks['port']), timeout=3) as conn:
            conn.sendall(b'\x05\x01\x00')
            return conn.recv(2) == b'\x05\x00'
    except (OSError, ValueError, subprocess.SubprocessError):
        return False


def runtime_restored():
    # systemctl restart can return before Xray's SOCKS listener is ready,
    # especially on the Pi. Verify local readiness with bounded retries;
    # external provider availability must not control rollback completion.
    deadline = time.monotonic() + 15
    for attempt in range(10):
        if _runtime_restored_once():
            return True
        if attempt == 9 or time.monotonic() >= deadline:
            break
        time.sleep(min(1, max(0, deadline - time.monotonic())))
    return False


def proxy_service_state():
    try:
        result = subprocess.run(['systemctl', 'show', 'xray', '--property=ActiveState', '--value'],
                                capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return 'unknown'
    value = result.stdout.strip()
    return value if result.returncode == 0 and value in (
        'active', 'reloading', 'activating', 'inactive', 'deactivating', 'failed') else 'unknown'


def require_proxy_running():
    if proxy_service_state() not in ('active', 'reloading'):
        raise RuntimeError('proxy-stopped-during-refresh; refusing automatic restart')


def restart_running_proxy():
    # The condition must be evaluated by systemd, not by a prior Python check.
    # A pending owner stop must not be replaced by our restart transaction.
    run(['systemctl', '--job-mode=fail', 'try-restart', 'xray'], timeout=30)


def recover_locked(token):
    journal = STATE / 'transaction.json'
    if not journal.exists():
        return
    record = json.loads(journal.read_text())
    if record['id'] != token or record['status'] != 'armed':
        return
    current = digest(CFG.read_bytes())
    if current not in (record['new_hash'], record['old_hash']):
        record['status'] = 'external-edit'
        atomic(journal, json.dumps(record).encode())
        raise RuntimeError('external edit; refusing transaction recovery overwrite')
    backup = Path(record['backup'])
    old = backup.read_bytes()
    if digest(old) != record['old_hash']:
        raise RuntimeError('recovery backup hash mismatch')
    stat = CFG.stat()
    atomic(CFG, old, stat.st_mode & 0o777, stat.st_uid, stat.st_gid)
    restore_metadata(record['metadata_before'])
    state = proxy_service_state() if record.get('respect_owner_stop', True) else 'active'
    if state == 'unknown':
        raise RuntimeError('service-state-unknown; recovery journal remains armed')
    if state in ('inactive', 'deactivating'):
        record['status'] = 'restored-owner-stopped'
        atomic(journal, json.dumps(record).encode())
        return
    restart_running_proxy()
    state = proxy_service_state()
    if state in ('inactive', 'deactivating'):
        record['status'] = 'restored-owner-stopped'
        atomic(journal, json.dumps(record).encode())
        return
    if state not in ('active', 'reloading'):
        raise RuntimeError('service-not-running; recovery journal remains armed')
    if not runtime_restored():
        raise RuntimeError('restored runtime not verified; journal remains armed')
    record['status'] = 'restored'
    atomic(journal, json.dumps(record).encode())


def verify_metadata_snapshot(expected_metadata):
    if expected_metadata is None:
        return
    for name, expected in expected_metadata.items():
        if Path(name).name != name:
            raise RuntimeError('invalid metadata snapshot name')
        path=STATE/name
        if path.is_symlink():
            raise RuntimeError('metadata snapshot is a symlink')
        actual=digest(path.read_bytes()) if path.exists() else None
        if actual!=expected:
            raise RuntimeError('metadata changed during sampling; refusing commit')


def validate_central_run(central_run):
    if central_run is not None and (not isinstance(central_run, str) or
                                    re.fullmatch(r'[0-9a-f]{32}', central_run) is None):
        raise ValueError('invalid central run identity')


def commit_locked(candidate, expected, metadata=None, policy=None, expected_policy=None, source_config=None, respect_owner_stop=True, expected_metadata=None, central_run=None):
    validate_central_run(central_run)
    verify_metadata_snapshot(expected_metadata)
    if digest(CFG.read_bytes()) != expected:
        raise RuntimeError('config changed during sampling; refusing to overwrite')
    validate_xray(candidate)
    if respect_owner_stop:
        require_proxy_running()
    if expected_policy is not None and canonical_hash(json.loads((BASE / 'policy.json').read_text())) != expected_policy:
        raise RuntimeError('policy changed during sampling; refusing commit')
    if metadata and 'last-report.json' in metadata:
        measurements_valid(json.loads(metadata['last-report.json']), source_config or json.loads(CFG.read_text()),
                           json.loads((BASE / 'policy.json').read_text()),
                           canonical_hash(json.loads(candidate.read_text()).get('dns', {}).get('hosts', {})))
    if metadata and 'node-dns.json' in metadata:
        run(['jq', '-e', '--argjson', 'now', str(int(time.time())), '-f',
             str(BASE / 'verify-node-stage.jq')], input=metadata['node-dns.json'], timeout=10)
    new = candidate.read_bytes()
    old = CFG.read_bytes()
    changed = json.loads(old) != json.loads(new)
    if not changed:
        new = old  # retain actual bytes/hash when semantic equality skips replacement
    stamp = str(time.time_ns())
    backup = STATE / ('before-' + stamp + '.json')
    atomic(backup, old)
    stat = CFG.stat()
    job = 'proxy-pool-rollback-' + stamp
    script = STATE / ('rollback-' + stamp + '.sh')
    metadata = dict(metadata or {})
    metadata.setdefault('last-health-outcome', '0')
    before = {name: ((STATE / name).read_text() if (STATE / name).exists() else None)
              for name in metadata}
    record = dict(id=stamp, status='armed', old_hash=digest(old), new_hash=digest(new),
                  backup=str(backup), metadata_before=before, respect_owner_stop=respect_owner_stop)
    if central_run is not None:
        record['central_run'] = central_run
    # Schedule recovery before arming the journal. A failed or interrupted
    # systemd-run cannot strand an armed journal with no guard. If scheduling
    # succeeded but its response was lost, the unique timer is harmless: its
    # recovery takes the writer lock and ignores an absent/different journal.
    # The lock is held until commit returns, including if timer setup is delayed.
    import shlex
    script.write_text('#!/bin/sh\nexec ' + ' '.join(map(shlex.quote,
        [sys.executable, '-B', str(BASE / 'refresh.py'), '--recover', stamp])) + '\n')
    script.chmod(0o700)
    run(['systemd-run', '--quiet', '--unit', job, '--on-active=300s', '/bin/sh', str(script)])
    atomic(STATE / 'transaction.json', json.dumps(record).encode())
    ok = False
    touched = False
    try:
        verify_metadata_snapshot(expected_metadata)
        if digest(CFG.read_bytes()) != expected:
            raise RuntimeError('config changed during validation; refusing to overwrite')
        if respect_owner_stop:
            require_proxy_running()
        if changed:
            touched = True
            atomic(CFG, new, stat.st_mode & 0o777, stat.st_uid, stat.st_gid)
            if respect_owner_stop:
                require_proxy_running()
            restart_running_proxy()
            require_proxy_running()
        outcome = check_candidate(candidate, policy)
        if outcome == 1:
            raise RuntimeError('Protected-pool post-check failed; restoring previous config')
        if respect_owner_stop:
            require_proxy_running()
        if digest(CFG.read_bytes()) != digest(new):
            raise RuntimeError('external config edit during post-check; refusing metadata publication')
        metadata['last-health-outcome'] = str(outcome)
        touched = True
        restore_metadata(metadata)
        record['status'] = 'committed'
        atomic(STATE / 'transaction.json', json.dumps(record).encode())
        ok = True
    finally:
        state = proxy_service_state() if respect_owner_stop else 'active'
        if not ok and touched:
            if digest(CFG.read_bytes()) == digest(new):
                atomic(CFG, old, stat.st_mode & 0o777, stat.st_uid, stat.st_gid)
                restore_metadata(before)
                state = proxy_service_state() if respect_owner_stop else 'active'
                if state not in ('inactive', 'deactivating', 'unknown'):
                    restart_running_proxy()
                    state = proxy_service_state()
        # Only cancel an armed rollback once success or restoration is confirmed.
        stopped = state in ('inactive', 'deactivating')
        restored = digest(CFG.read_bytes()) == digest(old) and (stopped or (state != 'unknown' and runtime_restored()))
        if ok or restored or not touched:
            if not ok and not touched:
                record['status'] = 'aborted-before-write'
                atomic(STATE / 'transaction.json', json.dumps(record).encode())
            elif not ok:
                record['status'] = 'restored-owner-stopped' if stopped else 'restored'
                atomic(STATE / 'transaction.json', json.dumps(record).encode())
            subprocess.run(['systemctl', 'stop', job + '.timer'], capture_output=True)
            script.unlink(missing_ok=True)
    backups = sorted(STATE.glob('before-*.json'), key=lambda f: f.stat().st_mtime)
    for f in backups[:-10]:
        f.unlink()
    print('Committed; protected-pool outcome=%d; rollback timer cancelled' % outcome, flush=True)


def commit(candidate, expected, metadata=None, policy=None, expected_policy=None, source_config=None, respect_owner_stop=True, expected_metadata=None, central_run=None):
    validate_central_run(central_run)
    with open(STATE / 'write.lock', 'a') as lock:
        if not lock_within(lock, LOCK_WAIT):
            raise RuntimeError('write-lock-busy; refusing to commit without the lock')
        journal = STATE / 'transaction.json'
        if journal.exists():
            record = json.loads(journal.read_text())
            if record['status'] == 'armed':
                recover_locked(record['id'])
        return commit_locked(candidate, expected, metadata, policy, expected_policy, source_config, respect_owner_stop, expected_metadata, central_run)


def canonical_hash(value):
    # Same canonicalization as Android jq -Sc, including its trailing newline.
    return digest(run(['jq', '-Sc', '.'], input=json.dumps(value)).stdout.encode())


def reconfirm_dns(resolved, confirmed, record, work, env, phase='reconfirmation'):
    # Retry transient resolver transport failure once, not the whole sampling
    # cycle. Neither attempt may use expired cache or skip provider agreement.
    for attempt in range(2):
        try:
            return run(['/bin/sh', str(BASE / 'node-dns.sh'), str(resolved), str(confirmed),
                        str(record), str(work)], env=env, timeout=300)
        except subprocess.CalledProcessError as exc:
            if attempt:
                raise RuntimeError('node DNS ' + phase + ' rejected: ' + exc.stderr.strip()) from None
            print('DNS ' + phase + ' unavailable; retrying once before refusing commit', flush=True)
            time.sleep(3)


def measurements_valid(rows, cfg, policy, dns_hash=None):
    now = time.time()
    sources = {o['tag']: canonical_hash(o) for o in cfg['outbounds']
               if o['tag'].startswith(('proxy-', 'slow-', 'bad-'))}
    policy_hash = canonical_hash(policy)
    if not isinstance(rows, list) or not rows:
        raise RuntimeError('empty measurements')
    if len(rows) != len(sources) or {r.get('tag') for r in rows} != set(sources):
        raise RuntimeError('measurement node set mismatch')
    for row in rows:
        age = now - row.get('sampled_at', 0)
        if age < 0 or (row.get('eligible') is not False and age > policy.get('measurement_max_age', 1800)):
            raise RuntimeError('stale or future measurement; resample required')
        if (row.get('source_sha256') != sources.get(row.get('tag')) or
                row.get('policy_sha256') != policy_hash):
            raise RuntimeError('measurement source/policy mismatch; resample required')
        if dns_hash is not None and row.get('dns_snapshot_sha256') != dns_hash:
            raise RuntimeError('measurement endpoint DNS snapshot changed; resample required')
        for site, definition in policy.get('sites',{}).items():
            if not isinstance(definition,dict) or definition.get('fail_closed') is not True:
                continue
            if row.get('eligible') is True and row.get('sites',{}).get(site) is True:
                required=policy.get('protected_probe_rounds',3)
                if (row.get('site_attempts',{}).get(site)!=required or
                        row.get('site_successes',{}).get(site)!=required):
                    raise RuntimeError('protected service lacks repeated successful probes')


def owns_ports(pid, ports):
    inodes = set()
    try:
        for fd in Path(f'/proc/{pid}/fd').iterdir():
            try:
                target = os.readlink(fd)
                if target.startswith('socket:['):
                    inodes.add(target[8:-1])
            except FileNotFoundError:
                pass
        owned = set()
        for line in Path('/proc/net/tcp').read_text().splitlines()[1:]:
            fields = line.split()
            host, port = fields[1].split(':')
            if host == '0100007F' and fields[3] == '0A' and fields[9] in inodes:
                owned.add(int(port, 16))
        return set(ports) <= owned
    except (OSError, ValueError, IndexError):
        return False


def health_due():
    outcome = check_candidate(CFG, attempts=1)
    path = STATE / 'health-state.json'
    previous = json.loads(path.read_text()) if path.exists() else {}
    now = time.time()
    failures = previous.get('failures', 0) + 1 if outcome != 0 else 0
    last_attempt = previous.get('last_attempt', 0)
    due = failures >= 2 and (now < last_attempt or now - last_attempt >= 1800)
    atomic(path, json.dumps(dict(failures=failures, outcome=outcome,
                                 checked_at=now, last_attempt=now if due else last_attempt)).encode())
    return due


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--apply', action='store_true')
    ap.add_argument('--scheduled', action='store_true')
    ap.add_argument('--health', action='store_true')
    ap.add_argument('--recover')
    ap.add_argument('--build-only', metavar='MEASUREMENTS')
    args = ap.parse_args()
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.recover:
        with open(STATE / 'write.lock', 'a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            recover_locked(args.recover)
        return
    with open(STATE / 'refresh.lock', 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print('Already running; skipped')
            return
        policy = BASE / 'policy.json'
        original_policy = json.loads(policy.read_text())
        validate_policy(original_policy)
        if args.health or args.scheduled:
            active = subprocess.run(['systemctl', 'is-active', '--quiet', 'xray'],
                                    capture_output=True, timeout=10)
            if active.returncode != 0:
                print('Proxy stopped; automatic refresh/recovery skipped', flush=True)
                return
        if args.health and not health_due():
            return
        last_success = STATE / 'last-success'
        if args.scheduled and not args.health and last_success.exists():
            age = time.time() - float(last_success.read_text())
            healthy = (STATE / 'last-health-outcome').exists() and (STATE / 'last-health-outcome').read_text().strip() == '0'
            if healthy and 0 <= age < json.loads(policy.read_text())['interval_seconds']:
                print('Recent successful refresh; scheduled run skipped', flush=True)
                return
        snapshot = CFG.read_bytes()
        cfg = json.loads(snapshot)
        source_plan_path = STATE / 'subscription-pending.json'
        source_plan_bytes = None
        source_manifest = None
        if source_plan_path.exists():
            source_plan_bytes = source_plan_path.read_bytes()
            plan = json.loads(source_plan_bytes)
            if plan.get('schema') != 1 or plan.get('base_sha256') != digest(snapshot):
                raise RuntimeError('subscription plan does not match current device config; restage required')
            staged = plan['config']
            if {k:v for k,v in cfg.items() if k != 'outbounds'} != {k:v for k,v in staged.items() if k != 'outbounds'}:
                raise RuntimeError('subscription plan attempted non-node config changes')
            old_nonsources = [o for o in cfg['outbounds'] if not o['tag'].startswith(('proxy-', 'slow-', 'bad-'))]
            new_nonsources = [o for o in staged['outbounds'] if not o['tag'].startswith(('proxy-', 'slow-', 'bad-'))]
            if old_nonsources != new_nonsources:
                raise RuntimeError('subscription plan attempted owner/generated outbound changes')
            source_manifest = plan['manifest']
            cfg = staged
        nodes = [o for o in cfg['outbounds'] if o['tag'].startswith(('proxy-', 'slow-', 'bad-'))]
        assert nodes, 'no source nodes'
        with tempfile.TemporaryDirectory(prefix='pool-', dir=STATE) as name:
            w = Path(name)
            (w / 'snapshot.json').write_text(json.dumps(cfg))
            resolved = w / 'resolved.json'
            env = {**os.environ, 'NODE_DNS_CACHE': str(STATE / 'node-dns.json')}
            reconfirm_dns(w / 'snapshot.json', resolved, w / 'node-dns.json',
                          w / 'dns-work', env, phase='bootstrap')
            cfg_resolved = json.loads(resolved.read_text())
            dns_hash = canonical_hash(cfg_resolved.get('dns', {}).get('hosts', {}))
            resolved_nodes = [o for o in cfg_resolved['outbounds']
                              if o['tag'].startswith(('proxy-', 'slow-', 'bad-'))]
            effective = json.loads(policy.read_text())
            owned_path = STATE / 'owned-rules.json'
            if owned_path.exists():
                effective['owned_rules'] = json.loads(owned_path.read_text())
            policy = w / 'policy.json'
            policy.write_text(json.dumps(effective))
            if args.build_only:
                measurements = Path(args.build_only)
                measurements_valid(json.loads(measurements.read_text()), cfg, original_policy, dns_hash)
            else:
                ins, outs, rules = [], [], []
                # Bind ephemeral ports instead of reusing another process's test ports.
                import socket
                ports = []
                for i, node in enumerate(resolved_nodes):
                    while True:
                        with socket.socket() as sock:
                            sock.bind(('127.0.0.1', 0))
                            port = sock.getsockname()[1]
                        if port not in ports:
                            break
                    ports.append(port)
                    ins.append(dict(listen='127.0.0.1', port=port, protocol='socks',
                                    settings={'auth': 'noauth'}, tag=f'i{i}'))
                    outs.append({**node, 'tag': f'o{i}'})
                    rules.append(dict(type='field', inboundTag=[f'i{i}'], outboundTag=f'o{i}'))
                test = w / 'probe.json'
                test.write_text(json.dumps(dict(log={'loglevel': 'error'}, inbounds=ins,
                                                outbounds=outs, dns=cfg_resolved.get('dns', {}),
                                                routing={'rules': rules})))
                validate_xray(test)
                with open(w / 'probe.log', 'w') as log:
                    proc = subprocess.Popen(['/usr/local/bin/xray', 'run', '-config', str(test)],
                                            stdout=log, stderr=log, start_new_session=True)
                    try:
                        time.sleep(1)
                        assert proc.poll() is None, 'probe process exited'
                        if not owns_ports(proc.pid, ports):
                            raise RuntimeError('probe listener ownership mismatch/bind collision')
                        reports = []
                        for i, node in enumerate(nodes):
                            if proc.poll() is not None:
                                raise RuntimeError('owned probe process exited')
                            report = w / f'r{i}.json'
                            env = {**os.environ, 'SOURCE_SHA256': canonical_hash(node),
                                   'POLICY_SHA256': canonical_hash(original_policy),
                                   'DNS_SNAPSHOT_SHA256': dns_hash}
                            run(['/bin/sh', str(BASE / 'sample.sh'), str(policy), str(ports[i]),
                                 node['tag'], str(report), str(w / f's{i}')], timeout=180, env=env)
                            data = json.loads(report.read_text())
                            reports.append(data)
                            print('Sampled candidate %d/%d' % (i + 1, len(nodes)), flush=True)
                        measurements = w / 'measurements.json'
                        measurements.write_text(json.dumps(reports))
                    finally:
                        proc.terminate()
                        try:
                            proc.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            proc.kill()
                            proc.wait()
            measurements_valid(json.loads(measurements.read_text()), cfg, original_policy, dns_hash)
            # Private diagnostic/retry input only; active last-report and DNS
            # metadata remain transactional. build-only revalidates all hashes.
            atomic(STATE / 'last-measurements.json', measurements.read_bytes())
            # Resolve again after potentially long serial sampling. A changed
            # endpoint must never inherit the old endpoint's service/country result.
            confirmed = w / 'confirmed.json'
            confirmed_record = w / 'confirmed-node-dns.json'
            env = {**os.environ, 'NODE_DNS_CACHE': str(w / 'node-dns.json')}
            reconfirm_dns(resolved, confirmed, confirmed_record, w / 'dns-confirm', env)
            confirmed_hash = canonical_hash(json.loads(confirmed.read_text()).get('dns', {}).get('hosts', {}))
            if confirmed_hash != dns_hash:
                reconciled = run(['jq', '--arg', 'mode', 'reconfirm-measurements',
                                  '--argjson', 'now', '0', '--argjson', 'cache', '[{}]',
                                  '--arg', 'old_hash', dns_hash, '--arg', 'new_hash', confirmed_hash,
                                  '--slurpfile', 'before', str(resolved), '--slurpfile', 'after', str(confirmed),
                                  '-f', str(BASE / 'node-dns.jq'), str(measurements)]).stdout
                measurements = w / 'reconfirmed-measurements.json'
                measurements.write_text(reconciled)
                excluded = sum(r.get('endpoint_changed') is True for r in json.loads(reconciled))
                print('DNS changed; excluded %d affected candidates without reusing their measurements' % excluded, flush=True)
                dns_hash = confirmed_hash
                measurements_valid(json.loads(reconciled), cfg, original_policy, dns_hash)
            resolved = confirmed
            ranked = w / 'ranked.json'
            ranked.write_text(run(['jq', '--slurpfile', 'policy', str(policy), '-f',
                                  str(BASE / 'score.jq'), str(measurements)]).stdout)
            candidate = w / 'candidate.json'
            jq_file(BASE / 'build.jq', resolved, policy, ranked, candidate)
            effective['emit_owned_rules'] = True
            manifest_policy = w / 'manifest-policy.json'
            manifest_policy.write_text(json.dumps(effective))
            manifest = w / 'owned-rules.json'
            jq_file(BASE / 'build.jq', resolved, manifest_policy, ranked, manifest)
            validate_xray(candidate)
            atomic(STATE / 'last-measurements.json', ranked.read_bytes())
            print('Validated candidate; top and domain pools built from one ranking', flush=True)
            if args.apply:
                measurements_valid(json.loads(ranked.read_text()), cfg, original_policy, dns_hash)
                metadata = {'last-report.json': ranked.read_text(),
                            'owned-rules.json': manifest.read_text(),
                            'node-dns.json': confirmed_record.read_text(),
                            'last-success': str(time.time())}
                if source_manifest is not None:
                    metadata['subscription-manifest.json'] = json.dumps(source_manifest)
                commit(candidate, digest(snapshot), metadata, policy, canonical_hash(original_policy), cfg,
                       respect_owner_stop=True)
                if source_plan_bytes is not None and source_plan_path.exists() and source_plan_path.read_bytes() == source_plan_bytes:
                    source_plan_path.unlink()


def install_signal_handlers():
    def cancelled(_signum, _frame):
        raise KeyboardInterrupt('cancelled')
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, cancelled)


def recover_cli(token):
    """Bounded, non-destructive recovery entry point used by the guard timer."""
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(STATE / 'write.lock', 'a') as lock:
        if not lock_within(lock, RECOVER_WAIT):
            print('Recovery lock busy; journal remains armed', file=sys.stderr)
            return 75
        recover_locked(token)
    return 0


if __name__ == '__main__':
    if len(sys.argv) != 3 or sys.argv[1] != '--recover' or not sys.argv[2] or sys.argv[2].startswith('-'):
        print('Autonomous refresh retired; only --recover ID is supported', file=sys.stderr)
        sys.exit(2)
    install_signal_handlers()
    sys.exit(recover_cli(sys.argv[2]))
