#!/usr/bin/env python3
"""Publish one built bundle to every enabled device and record a receipt.

This is the packaged form of the former distribute.sh. Device connection
details come from the devices document; the inventory, local host aliases,
platform package roots and engine binaries come from the configuration. The
three publishers (POSIX shell, Android shell, Windows PowerShell) share one
claim/attempted contract from ``contract.py``.
"""
import argparse
import concurrent.futures
import datetime
import fcntl
import json
import os
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import contract  # noqa: E402
import config as config_module  # noqa: E402
import gates  # noqa: E402
import receipt as receipt_module  # noqa: E402

STOP = {'received': None}
LIVE = {}
LIVE_LOCK = threading.RLock()


def _on_signal(signum, _frame):
    if STOP['received'] is None:
        STOP['received'] = signum
    with LIVE_LOCK:
        groups = list(LIVE.values())
    for proc in groups:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except OSError:
            pass


def _install_signals():
    for name in ('SIGTERM', 'SIGINT'):
        sig = getattr(signal, name, None)
        if sig is not None:
            signal.signal(sig, _on_signal)


class Context:
    """Everything one distribution round needs, resolved once up front."""

    def __init__(self, config):
        self.config = config
        self.root = Path(config.get('install.root'))
        self.config_path = str(Path(config.source).resolve()) if config.source else ''
        self.inventory = str(config.get('transport.ansible.inventory'))
        self.local_hosts = set(config.get('transport.ansible.local_hosts'))
        self.methods = set(config.get('transport.methods'))
        self.linux_jq = str(config.get('platform.linux.jq'))
        self.android_jq = str(config.get('platform.android.jq'))
        self.local_temp = str(config.get('local_temp'))
        self.platform_dir = self.root / 'platform'
        self.ansible_plugins = self.platform_dir / 'ansible' / 'plugins' / 'action'


def _now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat().replace('+00:00', 'Z')


def validate_inputs(context, bundle, devices_path):
    files = [bundle / name for name in contract.BUNDLE_FILES]
    if any(not item.is_file() or item.is_symlink() for item in files):
        raise ValueError('invalid bundle')
    try:
        docs = [json.loads(item.read_text(encoding='utf-8')) for item in files]
    except (OSError, ValueError):
        raise ValueError('invalid bundle')
    try:
        selected = json.loads(Path(devices_path).read_text(encoding='utf-8'))
    except (OSError, ValueError):
        raise ValueError('invalid devices document')
    if selected != docs[1]:
        raise ValueError('devices file differs from bundle devices.json')
    snapshot_id = docs[0].get('snapshot_id', '')
    if not isinstance(snapshot_id, str) or not re.fullmatch(contract.SNAPSHOT_ID_RE, snapshot_id):
        raise ValueError('invalid snapshot id')
    entries = selected.get('devices')
    if not isinstance(entries, list):
        raise ValueError('invalid devices document')
    ids = set()
    hosts = set()
    for device in entries:
        if not isinstance(device, dict):
            raise ValueError('invalid device')
        enabled = device.get('enabled', True)
        if type(enabled) is not bool:
            raise ValueError('invalid enabled')
        ident = device.get('id')
        if (not isinstance(ident, str) or
                not re.fullmatch(contract.DEVICE_ID_RE, ident) or ident in ids):
            raise ValueError('invalid device id')
        transport = device.get('transport')
        if not isinstance(transport, dict):
            raise ValueError('invalid transport')
        host = transport.get('host')
        method = transport.get('method')
        if (not isinstance(host, str) or not re.fullmatch(contract.HOST_RE, host) or
                method not in context.methods):
            raise ValueError('invalid transport')
        if device.get('platform') not in contract.PLATFORMS:
            raise ValueError('invalid platform')
        if enabled and host in hosts:
            raise ValueError('duplicate enabled host')
        ids.add(ident)
        if enabled:
            hosts.add(host)
    return docs, entries, snapshot_id


def enabled_devices(entries):
    return [device for device in entries if device.get('enabled', True)]


def _quote_powershell(value):
    return "'" + str(value).replace("'", "''") + "'"


def observe(context, device, snapshot_id, deadline):
    """Return the public receipt fields read from the device, or None."""
    host = device['transport']['host']
    platform = device['platform']
    paths = device.get('paths') if isinstance(device.get('paths'), dict) else {}
    state_dir = paths.get('state')
    config_path = paths.get('config')
    if not state_dir or not config_path:
        return None
    if host in context.local_hosts:
        conn = ['-i', 'localhost,', '-c', 'local']
        target = 'localhost'
    else:
        conn = ['-i', context.inventory]
        target = host
    if platform == 'windows':
        module = 'win_shell'
        command = (
            "$ErrorActionPreference='Stop'; "
            "$s=Get-Content -Raw -LiteralPath " + _quote_powershell(state_dir + '\\' + contract.STATE_APPLIED_RECORD) +
            " | ConvertFrom-Json; "
            "$h=(Get-FileHash -Algorithm SHA256 -LiteralPath " + _quote_powershell(config_path) +
            " -ErrorAction SilentlyContinue).Hash; "
            "'" + contract.RECEIPT_MARKER + "' + (@{applied_snapshot_id=$s.applied_snapshot_id;"
            "last_result=$s.last_result;last_error=$s.last_error;config_sha256=$h} | ConvertTo-Json -Compress)")
    else:
        module = 'raw' if platform == 'android' else 'shell'
        jq = context.android_jq if platform == 'android' else context.linux_jq
        applied = state_dir.rstrip('/') + '/' + contract.STATE_APPLIED_RECORD
        command = (
            's=$(cat ' + shlex.quote(applied) + ' | ' + shlex.quote(jq) +
            " -ce '{applied_snapshot_id,last_result,last_error}') || exit 1; "
            'h=$(sha256sum ' + shlex.quote(config_path) + " 2>/dev/null | cut -d ' ' -f 1); "
            "printf '" + contract.RECEIPT_MARKER + "%s\\n" + contract.RECEIPT_HASH_MARKER + "%s\\n' \"$s\" \"$h\"")
    command_line = ['ansible', target] + conn
    if platform == 'linux' and target != 'localhost':
        command_line.append('-b')
    command_line += ['-m', module, '-a', command]
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return None
    key = device['id'] + ':observe'
    try:
        proc = subprocess.Popen(command_line, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, start_new_session=True)
        with LIVE_LOCK:
            LIVE[key] = proc
        end = time.monotonic() + min(remaining, contract.OBSERVE_TIMEOUT_S)
        while True:
            try:
                output, _ = proc.communicate(timeout=contract.POLL_INTERVAL_S)
                break
            except subprocess.TimeoutExpired:
                if STOP['received'] is not None or time.monotonic() >= end:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.communicate()
                    return None
    except OSError:
        return None
    finally:
        with LIVE_LOCK:
            LIVE.pop(key, None)
    if proc.returncode:
        return None
    try:
        text = output.decode('utf-8', 'replace')
        match = re.search(r'(?m)^' + re.escape(contract.RECEIPT_MARKER) + r'(\{[^\r\n]*\})\s*$', text)
        if not match:
            return None
        result = json.loads(match.group(1))
        if not isinstance(result, dict):
            return None
        if platform != 'windows':
            digest = re.search(r'(?m)^' + re.escape(contract.RECEIPT_HASH_MARKER) +
                               r'([0-9a-fA-F]{64})\s*$', text)
            result['config_sha256'] = digest.group(1) if digest else None
        return result
    except (OSError, ValueError):
        return None


def collect(context, device, snapshot_id, receipt, wait_apply):
    deadline = time.monotonic() + wait_apply
    while time.monotonic() < deadline:
        if STOP['received'] is not None:
            return
        state = observe(context, device, snapshot_id, deadline)
        if state and state.get('applied_snapshot_id') == snapshot_id:
            result = state.get('last_result')
            if result in contract.OBSERVED_APPLY:
                receipt['apply_status'] = result if result in contract.ACCEPTED_APPLY else 'failed'
                receipt['applied_snapshot_id'] = snapshot_id
                digest = state.get('config_sha256')
                if isinstance(digest, str) and re.fullmatch(contract.SHA256_RE, digest):
                    receipt['config_sha256'] = digest.lower()
                error = state.get('last_error')
                if (receipt['apply_status'] == 'failed' and isinstance(error, str) and
                        re.fullmatch(contract.ERROR_TOKEN_RE, error)):
                    receipt['error'] = error
                return
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(contract.WAIT_POLL_S, remaining))


def parse_publish_error(raw):
    text = (raw or b'').decode('utf-8', 'replace')
    found = [m.group(1) for m in re.finditer(re.escape(contract.PUBLISH_ERROR_LITERAL) +
                                             r'([a-z][a-z0-9-]{0,47})', text)]
    for token in reversed(found):
        if token in contract.PUBLISH_ERROR_TOKENS:
            return token
    return 'publish-failed'


def has_publish_error(raw):
    return contract.PUBLISH_ERROR_LITERAL in (raw or b'').decode('utf-8', 'replace')


def cleanup_unconfirmed(raw):
    text = (raw or b'').decode('utf-8', 'replace')
    if contract.PUBLISH_ERROR_LITERAL in text:
        return False
    return contract.PUBLISH_WARN_LITERAL in text


def publisher_command(context, device):
    platform = device['platform']
    if platform == 'windows':
        return [sys.executable, '-B', str(HERE / 'publish.py'), '--launch', 'windows']
    script = context.platform_dir / 'posix' / ('publish-%s.sh' % platform)
    return [str(context.config.get('engine.shell')), str(script)]


def publish_one(context, device, bundle, out_dir, snapshot_id, wait_apply):
    env = os.environ.copy()
    env.update({
        'PD_ROOT': str(context.root),
        'PD_CONFIG': context.config_path,
        'PUBLISH_BUNDLE': str(bundle),
        'PUBLISH_HOST': device['transport']['host'],
        'PUBLISH_DEVICE': device['id'],
    })
    error = None
    cleanup = None
    key = device['id'] + ':publish'
    with LIVE_LOCK:
        if STOP['received'] is not None:
            return False
        try:
            proc = subprocess.Popen(publisher_command(context, device), env=env,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, start_new_session=True)
        except OSError:
            proc = None
            stopping = False
        else:
            LIVE[key] = proc
            stopping = STOP['received'] is not None
    if proc is None:
        error = 'publisher-unavailable'
    else:
        if stopping:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                pass
        try:
            output, _ = proc.communicate(timeout=contract.PUBLISH_TIMEOUT_S)
            code = proc.returncode
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.communicate()
            code = None
        finally:
            with LIVE_LOCK:
                LIVE.pop(key, None)
        if STOP['received'] is not None and (code is None or code < 0):
            return False
        if code is None:
            error = 'timeout-outcome-unknown'
        elif has_publish_error(output):
            error = parse_publish_error(output)
        elif code == 0:
            if device['platform'] == 'windows' and cleanup_unconfirmed(output):
                cleanup = 'unconfirmed'
        elif device['platform'] == 'windows' and (code == contract.EXIT_CLEANUP or cleanup_unconfirmed(output)):
            cleanup = 'unconfirmed'
        else:
            error = 'publish-failed'
    publish_status = 'published' if error is None else (
        'failed' if error == 'publisher-unavailable' else 'unknown')
    if publish_status != 'published' and STOP['received'] is not None:
        return False
    record = receipt_module.build(
        device['id'], snapshot_id, publish_status,
        'failed' if publish_status == 'failed' else 'unknown',
        error=error, cleanup=cleanup,
        published_at=_now() if publish_status == 'published' else None)
    receipt_module.save(out_dir, device['id'], record)
    if publish_status == 'published' and wait_apply:
        collect(context, device, snapshot_id, record, wait_apply)
        receipt_module.save(out_dir, device['id'], record)
    return (publish_status == 'published' and
            record['apply_status'] in contract.ACCEPTED_APPLY)


def terminate_receipts(out_dir, devices, snapshot_id):
    for device in devices:
        target = Path(out_dir) / (device['id'] + '.json')
        try:
            if target.exists() or target.is_symlink():
                continue
        except OSError:
            pass
        record = receipt_module.build(device['id'], snapshot_id, 'unknown', 'unknown',
                                      status='terminated')
        try:
            receipt_module.save(out_dir, device['id'], record)
        except OSError:
            pass


def distribute(context, bundle, devices_path, out_dir, parallel, wait_apply):
    bundle = Path(bundle).resolve()
    out_dir = Path(out_dir).absolute()
    try:
        _docs, entries, snapshot_id = validate_inputs(context, bundle, devices_path)
    except (ValueError, KeyError, TypeError):
        print('distribute: invalid inputs', file=sys.stderr)
        return contract.EXIT_CONFIG
    try:
        gates.safe_output_dir(out_dir)
    except gates.GateError:
        print('distribute: unsafe output directory', file=sys.stderr)
        return contract.EXIT_CONFIG
    try:
        lock = os.open(str(out_dir / '.distribute.lock'),
                       os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        info = os.fstat(lock)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_nlink != 1):
            raise ValueError('invalid lock')
        os.fchmod(lock, 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except (OSError, ValueError):
        print('distribute: invalid inputs or busy lock', file=sys.stderr)
        return contract.EXIT_CONFIG

    enabled = enabled_devices(entries)
    if STOP['received'] is not None:
        terminate_receipts(out_dir, enabled, snapshot_id)
        print('distribute: terminated by signal %d before publish' % STOP['received'],
              file=sys.stderr)
        return contract.EXIT_TERMINATED
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=parallel) as pool:
        futures = [pool.submit(publish_one, context, device, bundle, out_dir,
                               snapshot_id, wait_apply) for device in enabled]
        kill_at = None
        while futures:
            done, _ = concurrent.futures.wait(futures, timeout=contract.POLL_INTERVAL_S)
            for future in done:
                futures.remove(future)
                try:
                    results.append(future.result())
                except Exception:  # one worker failing must not hide the others
                    results.append(False)
            if STOP['received'] is not None:
                if kill_at is None:
                    kill_at = time.monotonic() + contract.STOP_GRACE_S
                elif time.monotonic() >= kill_at:
                    with LIVE_LOCK:
                        groups = list(LIVE.values())
                    for proc in groups:
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except OSError:
                            pass
                    kill_at = time.monotonic() + contract.STOP_GRACE_S
    with LIVE_LOCK:
        leftovers = list(LIVE.values())
    for proc in leftovers:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
    if STOP['received'] is not None:
        terminate_receipts(out_dir, enabled, snapshot_id)
        print('distribute: terminated by signal %d' % STOP['received'], file=sys.stderr)
        return contract.EXIT_TERMINATED
    return contract.EXIT_OK if all(results) else contract.EXIT_FAILED


# -- Windows launcher ----------------------------------------------------
def _windows_playbook(context):
    play = r'''- hosts: all
  gather_facts: false
  tasks:
    - name: Create private stage
      ansible.windows.win_shell: |
        $ErrorActionPreference = 'Stop'
        $path = "{{ lookup('env', 'PD_WINDOWS_ROOT') }}\{{ lookup('env', 'PUB_STAGE') }}"
        if (Test-Path -LiteralPath $path) { throw 'stage-exists' }
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
          $principal = New-Object Security.Principal.SecurityIdentifier($sid)
          $rule = New-Object Security.AccessControl.FileSystemAccessRule($principal, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
          $acl.AddAccessRule($rule)
        }
        $null = [IO.Directory]::CreateDirectory($path, $acl)
        $actual = Get-Acl -LiteralPath $path
        $rules = @($actual.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        if (-not $actual.AreAccessRulesProtected -or $rules.Count -ne 2) { throw 'stage-acl-invalid' }
        foreach ($rule in $rules) {
          if ($rule.IdentityReference.Value -notin @('S-1-5-18', 'S-1-5-32-544') -or $rule.AccessControlType -ne 'Allow' -or $rule.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl) { throw 'stage-acl-invalid' }
        }
    - name: Transfer inputs
      ansible.windows.win_copy:
        src: "{{ lookup('env', 'PUBLISH_BUNDLE') }}/{{ item }}"
        dest: "{{ lookup('env', 'PD_WINDOWS_ROOT') }}\{{ lookup('env', 'PUB_STAGE') }}\{{ item }}"
      loop: [snapshot.json, devices.json, rules.json]
    - name: Transfer publisher
      ansible.windows.win_copy:
        src: "{{ lookup('env', 'PD_ROOT') }}/platform/windows/publish_windows.ps1"
        dest: "{{ lookup('env', 'PD_WINDOWS_ROOT') }}\state\{{ lookup('env', 'PD_PUBLISHER_PREFIX') }}{{ lookup('env', 'PUB_STAGE') }}.ps1"
    - name: Transfer contract
      ansible.windows.win_copy:
        src: "{{ lookup('env', 'PD_ROOT') }}/lib/generated/contract.ps1"
        dest: "{{ lookup('env', 'PD_WINDOWS_ROOT') }}\state\{{ lookup('env', 'PD_CONTRACT_FILE') }}"
    - name: Publish
      ansible.windows.win_shell: "& '{{ lookup('env', 'PD_WINDOWS_ROOT') }}\\state\\{{ lookup('env', 'PD_PUBLISHER_PREFIX') }}{{ lookup('env', 'PUB_STAGE') }}.ps1' -Stage '{{ lookup('env', 'PUB_STAGE') }}' -Contract '{{ lookup('env', 'PD_WINDOWS_ROOT') }}\\state\\{{ lookup('env', 'PD_CONTRACT_FILE') }}'"
'''
    return play


def launcher(mode):
    """Run the Windows playbook; returns ansible-playbook's exit code."""
    if mode != 'windows':
        return contract.EXIT_CONFIG
    try:
        host = os.environ['PUBLISH_HOST']
        config = config_module.load(os.environ['PD_CONFIG'])
    except (KeyError, config_module.ConfigError):
        print('distribute: launcher configuration missing', file=sys.stderr)
        return contract.EXIT_CONFIG
    context = Context(config)
    stage = str(config.get('platform.windows.stage_prefix')) + uuid.uuid4().hex
    env = os.environ.copy()
    env.update({
        'ANSIBLE_ACTION_PLUGINS': str(context.ansible_plugins),
        'PUB_STAGE': stage,
        'PD_WINDOWS_ROOT': str(config.get('platform.windows.package_root')),
        'PD_PUBLISHER_PREFIX': str(config.get('platform.windows.publisher_prefix')),
        'PD_CONTRACT_FILE': str(config.get('platform.windows.contract_file')),
    })
    inventory = context.inventory if host not in context.local_hosts else 'localhost,'
    conn = ['-c', 'local'] if host in context.local_hosts else []
    play = _windows_playbook(context)
    tmpdir = tempfile.mkdtemp(prefix='pd-play-', dir=context.local_temp)
    try:
        playbook = Path(tmpdir) / 'publish.yml'
        playbook.write_text(play, encoding='utf-8')
        os.chmod(playbook, 0o600)
        return subprocess.run(['ansible-playbook', '-i', inventory, '--limit', host] + conn +
                              [str(playbook)], env=env, stdin=subprocess.DEVNULL).returncode
    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description='Publish one snapshot bundle.')
    parser.add_argument('--config', help='configuration file (required except for --launch)')
    parser.add_argument('--bundle')
    parser.add_argument('--devices')
    parser.add_argument('--out')
    parser.add_argument('--parallel', type=int)
    parser.add_argument('--wait-apply', type=int)
    parser.add_argument('--launch', choices=('windows',))
    args = parser.parse_args(argv)
    if args.launch:
        return launcher(args.launch)
    if not (args.config and args.bundle and args.devices and args.out):
        parser.error('--config, --bundle, --devices and --out are required')
    try:
        cfg = config_module.load(args.config)
    except config_module.ConfigError as exc:
        print('distribute: %s' % exc, file=sys.stderr)
        return contract.EXIT_CONFIG
    parallel = args.parallel if args.parallel is not None else int(cfg.get('snapshot.parallel'))
    wait_apply = args.wait_apply if args.wait_apply is not None else int(cfg.get('controller.wait_apply'))
    if not 1 <= parallel <= contract.CONTROLLER_PARALLEL_MAX or wait_apply < 0:
        print('distribute: arguments', file=sys.stderr)
        return contract.EXIT_CONFIG
    _install_signals()
    os.umask(0o077)
    return distribute(Context(cfg), args.bundle, args.devices, args.out, parallel, wait_apply)


if __name__ == '__main__':
    sys.exit(main())
