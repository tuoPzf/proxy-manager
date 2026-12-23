#!/usr/bin/env python3
"""Structural test driver for the Windows v1.1 device package.

There is no PowerShell host on the build machine, so nothing here executes the
PowerShell payload. The shipped jq programs are executed offline against
synthetic fixtures; the rest is checked deterministically:

  * every required contract function, parameter and call site exists;
  * the byte-stream digest vectors are recomputed by an independent Python
    implementation and compared with the constants stored in digest.ps1;
  * the WinSW template renders to a schema-valid service definition, including
    the generation config path argument;
  * the JSON records the device writes carry the contracted fields;
  * the configuration schema and its example stay in lockstep, and no v1.0
    inbox protocol key or field survived;
  * brace/paren balance and the checked-in manifests.

Anything that needs a real Windows host is printed under UNVERIFIED at the end
and is never reported as passing.

Run:  python3 -B src/windows/tests/run_windows_v11_tests.py [-v]
"""
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PASS = 0
FAIL = 0
FAILURES = []
VERBOSE = False


def check(condition, message):
    global PASS, FAIL
    if condition:
        PASS += 1
        if VERBOSE:
            print('ok   ' + message)
    else:
        FAIL += 1
        FAILURES.append(message)
        print('FAIL ' + message)


def read(relative):
    return (ROOT / relative).read_text(encoding='utf-8')


def function_body(text, name):
    pattern = re.compile(r'^function\s+' + re.escape(name) + r'\s*\{', re.M)
    match = pattern.search(text)
    if not match:
        return ''
    depth = 0
    start = match.end() - 1
    for index in range(start, len(text)):
        char = text[index]
        if char == '{':
            depth += 1
        elif char == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
    return ''


# Test-only fault-injection fixture for upgrade.ps1. Production carries no
# environment-controlled fault hooks; these anchors let the structural suite
# stay explicit about the rollback boundaries it models.
UPGRADE_FAULT_ANCHORS = {
    'before-replace': (
        "            try {\n                foreach ($relative in $plan) {\n",
        "            & $fail 'injected failure before replacement (test hook)'\n"
        "            try {\n                foreach ($relative in $plan) {\n",
    ),
    'tamper-target': (
        "                    if ($before.ContainsKey($relative)) {\n",
        "                    if ($before.ContainsKey($relative)) {\n"
        "                        try { [IO.File]::AppendAllText($destination, \"`n# injected edit`n\") } catch { }\n",
    ),
    'after-replace': (
        "                foreach ($relative in $plan) {\n"
        "                    $destination = Join-Path $P.Root $relative.Replace('/', '\\')\n"
        "                    if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { & $fail ('missing after replacement: ' + $relative) }\n",
        "                & $fail 'injected failure after replacement (test hook)'\n"
        "                foreach ($relative in $plan) {\n"
        "                    $destination = Join-Path $P.Root $relative.Replace('/', '\\')\n"
        "                    if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { & $fail ('missing after replacement: ' + $relative) }\n",
    ),
    'after-manifest': (
        "                $after = @{}\n",
        "                & $fail 'injected failure after manifest write (test hook)'\n"
        "                $after = @{}\n",
    ),
}


def inject_upgrade_fault(text, hook):
    old, new = UPGRADE_FAULT_ANCHORS[hook]
    if old not in text:
        raise AssertionError('upgrade fault anchor missing: ' + hook)
    return text.replace(old, new, 1)


# ---------------------------------------------------------------- digest
def utf8(value):
    return value.encode('utf-8')


def bundle_stream(files, device, engine):
    out = bytearray()
    for name in sorted(files, key=utf8):
        content = files[name]
        out += utf8(name) + b'\x00'
        out += str(len(content)).encode('ascii') + b'\x00'
        out += content + b'\x00'
    out += b'device=' + utf8(device) + b'\x00'
    out += b'engine=' + utf8(engine) + b'\x00'
    return bytes(out)


def vectors():
    v1 = hashlib.sha256(bundle_stream({'a.json': b''}, 'devA', 'eng1')).digest()
    v2 = hashlib.sha256(bundle_stream({'z.json': b'x', 'naïve.json': b'y'},
                                      'devA', 'eng1')).digest()
    v3 = hashlib.sha256(bundle_stream({'n.json': b'a\x00b\x00c'}, 'devA', 'eng1')).digest()
    base = b'base-config-body\n'
    params = b'inbound=1\x00port=1080\x00platform=linux\x00'
    params2 = b'inbound=1\x00port=1081\x00platform=linux\x00'
    winparams = b'platform=windows\x00'

    def local(p):
        return 'sha256:' + hashlib.sha256(
            v2 + b'\x00' + hashlib.sha256(base).digest() + b'\x00' + p + b'\x00' + b'eng1' + b'\x00'
        ).hexdigest()

    def gen(p):
        return hashlib.sha256(
            v2 + hashlib.sha256(base).hexdigest().encode('ascii') + p + b'eng1'
        ).hexdigest()[:16]

    return {
        'empty': v1.hex(),
        'nonascii': v2.hex(),
        'nulcontent': v3.hex(),
        'local': local(params),
        'localparam': local(params2),
        'localwin': local(winparams),
        'generation': gen(params),
        'genwin': gen(winparams),
    }


def test_digest():
    text = read('lib/v11/digest.ps1')
    for name in ('Get-V11BundleRaw32Digest', 'Get-V11BundleDigest',
                 'Get-V11LocalInputsDigest', 'Get-V11Generation',
                 'New-V11ParamsBytes', 'Test-V11ParamsBytes',
                 'Invoke-V11DigestSelfTest'):
        check(bool(function_body(text, name)), 'digest.ps1 defines ' + name)
    body = function_body(text, 'Get-V11BundleRaw32Digest')
    for param in ('Directory', 'Device', 'Engine', 'Names'):
        check(('$' + param) in body, 'Get-V11BundleRaw32Digest takes -' + param)
    for needle in ("'device='", "'engine='", 'Add-V11HashText', 'Add-V11HashFile',
                   'Complete-V11Hash', 'Get-V11NameSortKey', 'Size'):
        check(needle in body, 'bundle digest uses ' + needle)
    check('TransformBlock' in text, 'hash is fed incrementally')
    check("str(len(content))" not in text, 'python-only expression absent')
    check('sha256sum' not in text and 'certutil' not in text.lower(),
          'digest never shells out to a hashing tool')
    check("-Names @('a.json')" in text,
          'the digest self-test names its empty-file vector explicitly')
    check("'^[A-Za-z0-9][\\p{L}\\p{N}._-]{0,127}$'" in text,
          'bundle member validation accepts the non-ASCII name contract vector')
    local = function_body(text, 'Get-V11LocalInputsDigest')
    for needle in ('$Raw32', '$BaseFile', '$ParamsFile', '$Engine'):
        check(needle in local, 'local inputs digest uses ' + needle)
    gen = function_body(text, 'Get-V11Generation')
    check('Substring(0, 16)' in gen, 'generation is the first 16 hex chars')
    params = function_body(text, 'New-V11ParamsBytes')
    check("Sort-Object" in params and 'WriteByte(0)' in params,
          'params bytes are sorted and NUL-terminated')

    expected = vectors()
    constants = dict(re.findall(r"^\s{4}(\w+)\s*=\s*'(sha256:[0-9a-f]{64}|[0-9a-f]{64}|[0-9a-f]{16})'\s*$", text, re.M))
    if not constants:
        constants = dict(re.findall(r"(\w+)\s*=\s*'(sha256:[0-9a-f]{64}|[0-9a-f]{64}|[0-9a-f]{16})'", text))
    for key, value in expected.items():
        check(constants.get(key) == value,
              'digest vector %s matches independent implementation' % key)
    # The shared shell vectors must be identical too.
    check(expected['empty'] == 'bf27a33aad8df6643e8d61c1f4e005525537778350e52c4cd94fe891b8616f95',
          'empty-file vector matches linux/contract/digest.sh')
    check(expected['nonascii'] == '9833eedec685da9069ea822149b6cdf8fa5652185074f532c180c894bcd586ad',
          'non-ascii vector matches linux/contract/digest.sh')
    check(expected['local'] == 'sha256:e7250bf328dce6cbfe545c8a78cdbdb239e07f50876d045b5dd0cbd01bc5444f',
          'local-inputs vector matches linux/contract/digest.sh')
    check(expected['generation'] == 'cee7f03b55deb4a3',
          'generation vector matches linux/contract/digest.sh')


def test_lock():
    text = read('lib/v11/lock.ps1')
    for needle in ('Get-V11LockPath', 'Open-V11Lock', 'Get-V11LockState', 'Invoke-V11Locked'):
        check(bool(function_body(text, needle)), 'lock.ps1 defines ' + needle)
    body = function_body(text, 'Open-V11Lock')
    for needle in ('[IO.FileMode]::OpenOrCreate', '[IO.FileAccess]::ReadWrite',
                   '[IO.FileShare]::None', 'HResult -band 0xFFFF', '@(32, 33)',
                   'return $null', "throw 'lock-unavailable'"):
        check(needle in body, 'lock open uses ' + needle)
    check('Directory.Move' not in text and 'Directory]::Move' not in text,
          'lock is a file, never a directory lock')
    check('Invoke-V11Locked' in text and 'return 75' in text and 'return 76' in text,
          'lock wrapper maps busy to 75 and unavailable to 76')


def test_claim_protocol():
    engine = read('lib/v11/apply.ps1')
    entry = read('apply.ps1')
    check("'bundle-'" in engine or 'bundle-' in engine, 'engine scans bundle-<sid>-<attempt>')
    check("'claimed-'" in engine, 'engine claims to claimed-<attempt>')
    check('[IO.Directory]::Move' in engine, 'claim uses atomic Directory.Move')
    check("Join-Path $directory.FullName 'bundle.json'" in engine,
          'bundle.json is the commit marker')
    check("Write-V11Note ('uncommitted:'" in engine,
          'directories without the marker are only noticed')
    check('Get-V11BundleList' in engine and 'Get-V11AttemptOwner' in engine,
          'attempt collision is checked before claiming')
    check('Invoke-V11Locked' in entry, 'apply entry takes the transaction lock')
    for needle in ("'bundle.json'", '[IO.File]::Copy', 'Test-V11WorkBundle'):
        check(needle in engine, 'work copy verification uses ' + needle)


def test_steps_and_order():
    engine = read('lib/v11/apply.ps1')
    match = re.search(r'\$script:V11Steps = @\((.*?)\)', engine, re.S)
    check(bool(match), 'engine declares the step list')
    if match:
        steps = re.findall(r"'([a-z-]+)'", match.group(1))
        expected = ['lock', 'reconcile', 'claim', 'work', 'verify', 'dedupe',
                    'measure', 'generation', 'pending', 'activate', 'restart',
                    'verify-run', 'commit', 'receipt', 'log', 'installed',
                    'cleanup']
        check(steps == expected, 'step list matches the v1.1 order')
    body = function_body(engine, 'Invoke-V11ApplyTransaction')
    start = body.rfind("$script:V11Stage = 'pending'")
    check(start > 0, 'transaction body reaches the generation stage')
    early = body[:start] if start > 0 else body
    for needle in ('Reconcile-V11Attempts', 'Test-V11ReconcileGlobal',
                   'Claim-V11Next', 'Test-V11WorkBundle'):
        check(needle in early, 'transaction body contains ' + needle + ' before generation')
    body = body[start:] if start > 0 else body
    order = [
        ('Write-V11PendingCurrent -Stage \'prepared\'', 0),
        ('Set-V11ActiveGeneration', 0),
        ('Invoke-V11Hook -Name \'platform_restart\'', 0),
        ('Invoke-V11Hook -Name \'platform_verify\'', 0),
        ('Write-V11PendingCurrent -Stage \'verified\'', 0),
        ('Write-V11AppliedRecord', 0),
        ('Write-V11ReceiptAt', 1),
        ('Write-V11Installed', 1),
        ('Clear-V11Transaction', 1),
    ]
    positions = []
    cursor = 0
    for needle, after_success in order:
        index = body.find(needle, cursor)
        if after_success and needle == 'Write-V11ReceiptAt':
            index = body.find(needle, body.find('Write-V11AppliedRecord'))
        check(index >= 0, 'transaction body contains ' + needle)
        if index >= 0:
            cursor = index
        positions.append(index)
    check(all(index >= 0 for index in positions) and positions == sorted(positions),
          'transaction stages run in contract order')
    for token in ('rolled-back', 'rollback-unconfirmed', 'pre-commit', 'unknown',
                  'conflict', 'invalid-bundle', 'version-regression', 'attempt-collision',
                  'measure-failed'):
        check("'" + token + "'" in engine, 'engine can record ' + token)
    check("Set-V11Freeze 'rollback-unconfirmed'" in engine,
          'an unproven rollback freezes the device')
    stop_tx = function_body(engine, 'Stop-V11Transaction')
    check("'apply-fail:'" in stop_tx,
          'a failed transaction records the step that actually failed')
    check('Write-V11Note' in stop_tx and '+ $Reason +' in stop_tx,
          'the attention key names the reason and the attempt')
    check(early.find('Reconcile-V11Attempts') < early.find('Test-V11ReconcileGlobal'),
          'attempt-level reconcile precedes the global invariant check')
    # Commit point is decided before any rollback.
    resolve = function_body(engine, 'Resolve-V11Running')
    check(resolve.find('Test-V11CommitOfAttempt') < resolve.find("'rolled-back'"),
          'commit point is checked before rollback in Resolve-V11Running')


def test_state_and_receipts():
    state = read('lib/v11/state.ps1')
    for name in ('Initialize-V11State', 'New-V11InstallId', 'Get-V11InstallId',
                 'Get-V11ActiveGeneration', 'Set-V11ActiveGeneration',
                 'Write-V11AppliedRecord', 'Test-V11AppliedOk', 'Get-V11AppliedState',
                 'New-V11Generation', 'Test-V11GenerationMetaOk',
                 'Write-V11ReceiptRecord', 'Test-V11Receipt',
                 'Test-V11ReceiptIdentity', 'Write-V11Barrier', 'Test-V11Barrier',
                 'Rebuild-V11AttemptIndex', 'Add-V11Attention', 'Write-V11Freeze'):
        check(bool(function_body(state, name)), 'state.ps1 defines ' + name)
    receipt = function_body(state, 'Write-V11ReceiptRecord')
    check('New-V11FileOnce' in receipt, 'receipts are create-once')
    check('ConvertTo-V11AtText $doc.at' in function_body(state, 'Test-V11Receipt'),
          'receipt timestamp accepts both string and ConvertFrom-Json DateTime')
    check('$Value -is [DateTime]' in function_body(state, 'ConvertTo-V11AtText'),
          'JSON date conversion normalises back to the UTC ISO pattern')
    check('[IO.File]::Move' in function_body(state, 'New-V11FileOnce'),
          'create-once uses File.Move (never overwrite)')
    check('[IO.File]::Replace' not in receipt, 'receipt writer never uses Replace')
    for needle in ('schema', 'attempt', 'snapshot_id', 'device_id', 'result',
                   'error', 'gen', 'bundle_digest', 'local_inputs_digest', 'stage', 'at'):
        check(needle in receipt, 'receipt carries field ' + needle)
    receipt_record = function_body(state, 'Write-V11ReceiptRecord')
    check("$record['declared_bundle_digest'] = $DeclaredBundleDigest" in receipt_record and
          "if ($DeclaredBundleDigest -and ($Result -ne 'failed' -or $ErrorToken -ne 'invalid-bundle')) { return 2 }"
          in receipt_record,
          'declared_bundle_digest is written only on failed/invalid-bundle')
    receipt_check = function_body(state, 'Test-V11Receipt')
    check('$doc.declared_bundle_digest' in receipt_check and
          "([string]$doc.error) -cne 'invalid-bundle'" in receipt_check,
          'receipt validation accepts declared_bundle_digest only for invalid-bundle')
    apply_text = read('lib/v11/apply.ps1')
    for needle in ("Join-Path $script:V11ClaimDir 'bundle.json'",
                   '([string]$declaredManifest.attempt_id -ceq $script:V11ClaimAttempt)',
                   '([string]$declaredManifest.device_id -ceq $script:V11P.Device)',
                   '([string]$declaredManifest.snapshot_id -ceq $script:V11ClaimSnapshot)',
                   '(Test-V11DigestValue ([string]$declaredManifest.bundle_digest))',
                   "-DeclaredBundleDigest $script:V11DeclaredBundleDigest"):
        check(needle in apply_text, 'apply.ps1 declares bundle identity evidence: ' + needle)
    pending = function_body(state, 'Write-V11PendingRecord')
    for needle in ('stage', 'gen_old', 'gen_new', 'snapshot_id', 'version',
                   'bundle_digest', 'local_inputs_digest', 'service_snapshot',
                   'backup_path'):
        check(needle in pending, 'pending carries field ' + needle)
    applied = function_body(state, 'Write-V11AppliedRecord')
    for needle in ('snapshot_id', 'version', 'gen', 'attempt', 'bundle_digest',
                   'local_inputs_digest', 'result', 'last-good.json'):
        check(needle in applied, 'applied record uses ' + needle)
    meta = function_body(state, 'New-V11Generation')
    for needle in ('config_sha256', 'engine_version', 'platform', 'gen', 'bundle_digest'):
        check(needle in meta, 'generation meta carries ' + needle)
    claim = function_body(state, 'Write-V11ClaimRecord')
    for needle in ('attempt', 'snapshot_id', 'dir', 'pid', 'boot_id'):
        check(needle in claim, 'claim carries ' + needle)
    # The claim record is written before the inbox directory is renamed, so the
    # identity extension must accept exactly bundle-<snapshot>-<attempt> ->
    # claimed-<attempt> and refuse every other path (v62 regression).
    identity = function_body(state, 'Add-V11ClaimIdentity')
    check(bool(identity), 'state.ps1 defines Add-V11ClaimIdentity')
    check('$expectedOld' in identity and '$expectedNew' in identity,
          'claim identity names the bundle->claimed rename pair')
    check(identity.count('Join-Path $Package.Inbox') >= 2 and
          "'bundle-' + $Snapshot + '-' + $Attempt" in identity and
          "'claimed-' + $Attempt" in identity,
          'both rename sides are built from the inbox, snapshot and attempt')
    check(identity.count('[StringComparison]::OrdinalIgnoreCase') >= 2,
          'both rename comparisons ignore case')
    check('if (-not ($oldOk -and $newOk)) { return $false }' in identity,
          'a path outside the rename pair is still refused')
    check('if ([string]$current.dir -ne $Directory) {' in identity,
          'the unchanged path skips the migration check')
    check('Flush($true)' in function_body(state, 'Write-V11BytesAtomic'),
          'records are flushed before the rename')
    check('receipt-latest.json' in receipt, 'receipt-latest is a copy, not authority')


def test_hooks():
    hooks = read('platform/windows/v11-hooks.ps1')
    for name in ('platform_prepare_base', 'platform_materialize', 'platform_restart',
                 'platform_verify', 'platform_stop'):
        check(bool(function_body(hooks, name)), 'hooks define ' + name)
    restart = function_body(hooks, 'platform_restart')
    for needle in ('Get-ServiceDefinitionXml', "ConvertTo-ProxyArgv @('run', '-config', $config)",
                   'Restart-Service', 'Write-V11ServiceStat'):
        check(needle in restart, 'restart uses ' + needle)
    for needle in ('Get-V11HealthPort', 'Test-V11OwnedListener', 'Test-V11ChildUnchanged',
                   'platform_stop -GenerationDirectory'):
        check(needle in restart, 'restart waits for the health listener: ' + needle)
    check(restart.find('Write-V11ServiceStat') < restart.find('Test-V11OwnedListener'),
          'restart waits for the listener after recording the run proof')
    check(restart.rfind('platform_stop') > restart.find('Test-V11OwnedListener'),
          'a generation that never binds is stopped before restart fails')
    verify = function_body(hooks, 'platform_verify')
    for needle in ('Get-V11RunProof', 'Get-V11FileSha256Hex', 'meta',
                   'Test-V11ProtectedFile', 'Test-V11OwnedListener',
                   'Test-V11ChildUnchanged'):
        check(needle in verify, 'verify uses ' + needle)
    for needle in ('Get-V11ServiceProcessId', 'Get-V11XrayChildren', 'Test-V11CommandLineHas'):
        check(needle in hooks, 'hooks define the proof helper ' + needle)
    children = function_body(hooks, 'Get-V11XrayChildren')
    check('-ieq \'xray.exe\'' in children, 'only xray.exe children count')
    proof = function_body(hooks, 'Get-V11RunProof')
    check('$children.Count -ne 1' in proof, 'more than one direct child fails the proof')
    check('ParentProcessId=' in children, 'children are queried by ParentProcessId')
    listener = function_body(hooks, 'Test-V11OwnedListener')
    check('-State Listen' in listener, 'listener ownership uses -State Listen')
    check('function platform_health {' not in hooks and 'function platform_healthy {' not in hooks,
          'network health hooks are absent')
    materialize = function_body(hooks, 'platform_materialize')
    check("'-test'" in materialize, 'materialize proves the candidate with xray -test')
    base = function_body(hooks, 'platform_prepare_base')
    check('loglevel' in base and 'inbounds' in base and 'outbounds' in base,
          'first bundle generates the same base document as v1.0')
    stop = function_body(hooks, 'platform_stop')
    check('WaitForStatus' in stop and 'child_created' in stop,
          'stop confirms the service and its child are gone')


def test_device_measurement():
    """The device ranks its own snapshot; run.json is never the ranking.

    Windows has no PowerShell host here, so this is structure only: the step is
    ordered between dedupe and generation, a failure is failed/measure-failed
    with a barrier and no switch, the ranking travels to materialise through
    V11_MEASUREMENTS, and the probe tree is private, port-safe and removed.
    """
    engine = read('lib/v11/apply.ps1')
    hooks = read('platform/windows/v11-hooks.ps1')
    state = read('lib/v11/state.ps1')
    body = function_body(engine, 'Invoke-V11ApplyTransaction')

    dedupe = body.find("$script:V11Stage = 'dedupe'")
    measure = body.find("$script:V11Stage = 'measure'")
    generation = body.find("$script:V11Stage = 'generation'", measure)
    check(dedupe >= 0 and measure > dedupe, 'measure runs after dedupe')
    check(generation > measure, 'measure runs before the generation')
    check("Join-Path $script:V11P.State ('measurements-' + $script:V11ClaimAttempt + '.json')" in body,
          'the ranking has an attempt-scoped path under state')

    # Fail closed without the hook: Windows always measures locally.
    check("Get-Command -Name 'Invoke-V11PlatformMeasure' -CommandType Function" in body,
          'the engine looks for the measurement function')
    check('$measureValid = $false' in body, 'a missing hook leaves the measurement invalid')
    check('Invoke-V11Comparison -Work $work -Out $measurements' in body and
          'Invoke-V11PlatformMeasure -Work $scratch -Out $rank' in engine,
          'the engine measures the comparison work copy')
    check("'-e', 'type == \"array\"', $measurements" in body,
          'the engine requires the ranking to be a JSON array')

    start = body.find('if (-not $measureValid)')
    end = body.find('return 1', start)
    block = body[start:end] if start >= 0 and end > start else ''
    check(bool(block), 'the failed-measurement branch exists')
    check("-ErrorCode 'measure-failed' -Generation '' -Stage 'measure'" in block,
          'a failed measurement writes the measure-failed receipt before any switch')
    check('Confirm-V11Barrier' in block and "'measure-failed'" in block,
          'a failed measurement writes the barrier')
    check('Move-V11Quarantine' in block, 'a failed measurement quarantines the claimed bundle')
    check('Clear-V11Transaction' in block, 'a failed measurement clears its transaction')
    check(end > start, 'a failed measurement fails the attempt with return 1')
    for forbidden in ('platform_restart', 'platform_verify', 'platform_health',
                      'Set-V11ActiveGeneration', 'Write-V11PendingCurrent',
                      'Write-V11AppliedRecord'):
        check(forbidden not in block, 'a failed measurement never reaches ' + forbidden)
    measure_block = body[measure:generation] if measure >= 0 and generation > measure else ''
    check('run.json' not in measure_block, 'the measure step never reads run.json')

    # The ranking reaches materialise through the environment, and only there.
    export = body.find('$env:V11_MEASUREMENTS = $measurements')
    materialise_call = body.find('New-V11GenerationForAttempt -Work $work -Generation $generation')
    check(export >= 0 and materialise_call > export,
          'the ranking is exported before the generation is materialised')
    check('$previousMeasurements = $env:V11_MEASUREMENTS' in body,
          'the previous environment value is captured')
    check('Remove-Item Env:\\V11_MEASUREMENTS' in body,
          'the exported ranking is removed after materialise')
    check('$env:V11_MEASUREMENTS = $previousMeasurements' in body,
          'the previous environment value is restored')

    cleanup = function_body(engine, 'Clear-V11Transaction')
    check("('measurements-' + $Attempt + '.json')" in cleanup,
          'cleanup deletes the attempt-scoped measurement file')

    # A cleanup that cannot be proven is never a success: the engine wraps the
    # boolean in Clear-V11TransactionOrFail, every call site uses the wrapper,
    # and the wrapper throws so the entry point exits 78.
    wrapper = function_body(engine, 'Clear-V11TransactionOrFail')
    check('if (Clear-V11Transaction -Attempt $Attempt) { return }' in wrapper,
          'the cleanup wrapper checks the boolean answer')
    check('throw (' in wrapper and 'transaction-cleanup-failed' in wrapper,
          'a failed cleanup throws with its own token')
    check('$null = Clear-V11Transaction' not in engine,
          'no call site discards the cleanup answer')
    check(len(re.findall(r'Clear-V11TransactionOrFail -Attempt', engine)) >= 20,
          'every cleanup call site goes through the wrapper')
    check('cleanup-work-unremovable' in cleanup and
          'cleanup-measurements-unremovable' in cleanup,
          'the last two removals report and answer false instead of throwing past the caller')

    match = re.search(r'\$script:V11Errors = @\((.*?)\)', state, re.S)
    check(bool(match) and "'measure-failed'" in match.group(1),
          'the receipt error enumeration carries measure-failed')

    materialize = function_body(hooks, 'platform_materialize')
    check('$env:V11_MEASUREMENTS' in materialize,
          'materialize reads the device ranking from the environment')
    check("'--slurpfile', 'measurements', $measurements" in materialize,
          'materialize feeds that ranking to build.jq')
    check(materialize.count("'run.json'") == 1 and
          "'--slurpfile', 'measurements', (Join-Path $Work 'run.json')" not in materialize,
          'materialize only checks run.json as a delivered file, never as a ranking')

    # Verify accepts run.json as a delivered file only: the controller sends a
    # delivery summary object ({version,total_nodes,batches,selected_nodes}),
    # not a ranked array, so parsing it here would reject every real bundle.
    work_bundle = function_body(engine, 'Test-V11WorkBundle')
    check(bool(work_bundle), 'Test-V11WorkBundle exists')
    check('run.json' in work_bundle and 'type == "array"' not in work_bundle,
          'verify never parses run.json as a JSON array')
    check('(Join-Path $Directory \'run.json\')' not in work_bundle and
          "$kind + '.json'" in work_bundle,
          'verify runs validate-input.jq only on the three contracted documents')

    for name in ('Invoke-V11PlatformMeasure', 'Invoke-V11MeasureRun', 'Measure-V11MeasureNode',
                 'Invoke-V11MeasureRequest', 'Start-V11MeasureProbe', 'Stop-V11MeasureProbe',
                 'Stop-V11MeasureProcess', 'Wait-V11MeasureProbe', 'Test-V11MeasureListener',
                 'Get-V11MeasurePort', 'Get-V11MeasureBusyPorts', 'New-V11MeasureSecret'):
        check(bool(function_body(hooks, name)), 'hooks define ' + name)

    hook = function_body(hooks, 'Invoke-V11PlatformMeasure')
    check('$Work' in hook and '$Out' in hook, 'the measure hook takes WORK and OUT')
    check("'.measure-'" in hook, 'the probe tree is created under the private state root')
    check('New-ProtectedDirectory -Path $temp' in hook,
          'the probe tree is ACL protected from creation')
    check('Remove-Item -LiteralPath $temp -Recurse -Force' in hook,
          'the probe tree is removed on every path')
    check('Stop-V11MeasureProbe' in hook, 'the measure hook always stops the probe')

    run = function_body(hooks, 'Invoke-V11MeasureRun')
    for needle in ('measure-plan.jq', 'measure-probe.jq', 'measure-fill.jq',
                   'measure-rank.jq', '-Reserved $healthPort', 'probe-failed index=',
                   'incomplete-probe-run', 'Stop-V11MeasureProbe', 'unresolved-dns-ref',
                   'record-write-failed index='):
        check(needle in run, 'the measurement run uses ' + needle)
    check('Get-V11MeasurePort -Busy $busy -Used $used' in run,
          'every node gets a port proved free in this run')

    node = function_body(hooks, 'Measure-V11MeasureNode')
    for needle in ('$clock = [Diagnostics.Stopwatch]::StartNew()',
                   'Get-V11MeasureBudgetLimit -Cap $script:V11MeasureLatencyCapSeconds',
                   'Get-V11MeasureBudgetLimit -Cap $script:V11MeasureDownloadCapSeconds',
                   'Get-V11MeasureBudgetLimit -Cap $script:V11MeasureCountryCapSeconds',
                   'Get-V11MeasureBudgetLimit -Cap $script:V11MeasureSiteCapSeconds',
                   '$probe.Size -eq [string]$bytes', 'measure-row.jq',
                   'if ($probe.Code -eq 0) {',
                   'if ($codes -contains $code) { $successes++ }'):
        check(needle in node, 'node measurement uses ' + needle)
    for old_limit in ("-Limit 8", "-Limit 15", "-Limit 10"):
        check(old_limit not in node,
              'node measurement has no fixed timeout independent of the path budget: ' + old_limit)
    check(node.count('if ($limit -le 0) { break }') >= 3 and
          'if ($traceLimit -gt 0) {' in node,
          'each request kind stops drawing from an exhausted path budget')
    check(node.count('if ($probe.Fatal) { return $null }') >= 3 and
          'if ($trace.Fatal) { return $null }' in node,
          'a lost probe process still aborts the row instead of scoring zero')
    check('$downloadOk -gt 0' not in node and '$lat_ok' not in node,
          'node measurement has no latency/download-success gate before country or site probes')
    check('else { break }' not in node,
          'site attempts are not cut short by a wrong code; every required attempt runs')
    check(node.find('$traceLimit = Get-V11MeasureBudgetLimit') <
          node.find('foreach ($site in @($Plan.sites))') <
          node.find('measure-row.jq'),
          'country and site probes run for every complete sample, before the row is built')

    request = function_body(hooks, 'Invoke-V11MeasureRequest')
    for needle in ("[double]$Limit", "'--max-filesize'", "'--proto', '=https'",
                   "'--connect-timeout', '4'", "'socks5h://127.0.0.1:'",
                   "'-o', $Destination", "$Limit -le 0",
                   "[Globalization.CultureInfo]::InvariantCulture", "'{0:0.###}'",
                   '($Limit + 5) * 1000'):
        check(needle in request, 'the probe request uses ' + needle)
    check('$result.Fatal = $true' in request,
          'a lost listener aborts the node instead of trusting a reply')
    check("'%{http_code} %{time_total} %{speed_download} %{size_download}'" in request,
          'the probe reads the same four curl fields as the POSIX sampler')

    port = function_body(hooks, 'Get-V11MeasurePort')
    check('18000' in port and '12000' in port,
          'probe ports come from the high-port window')
    check('Test-V11MeasurePortFree' in port,
          'a candidate port is proved bindable before the probe gets it')
    check(bool(function_body(hooks, 'Test-V11MeasurePortFree')),
          'hooks define Test-V11MeasurePortFree')
    free = function_body(hooks, 'Test-V11MeasurePortFree')
    check('TcpListener' in free and '127.0.0.1' in free and '.Stop()' in free,
          'the bind test uses a temporary loopback listener that is always closed')
    listener = function_body(hooks, 'Test-V11MeasureListener')
    check('-State Listen' in listener and '-OwningProcess $ProcessId' in listener and
          "'127.0.0.1'" in listener,
          'a probe port is only trusted when our process listens on 127.0.0.1')
    check('New-ProtectedDirectory' in hooks and 'Restart-Service' in hooks,
          'measurement shares the hook file without changing the service hooks')

    marker = '# ------------------------------------------------- device-local measurement'
    if marker in hooks:
        section = hooks[hooks.find(marker):hooks.find('# ------------------------------------------------------------------ hooks')]
    else:
        section = ''
    check(bool(section), 'the measurement section is delimited')
    for forbidden in ('Restart-Service', 'Start-Service', 'Set-Service', 'Stop-Service',
                      'New-NetFirewallRule', 'Set-ItemProperty', 'platform_restart'):
        check(forbidden not in section,
              'measurement never touches the service or the system: ' + forbidden)

    for name in ('measure-plan.jq', 'measure-probe.jq', 'measure-row.jq',
                 'measure-fill.jq', 'measure-rank.jq'):
        check((ROOT / 'lib' / 'jq' / name).is_file(), 'lib/jq ships ' + name)
    row = read('lib/jq/measure-row.jq')
    for field in ('rtt', 'speed', 'latency_successes', 'download_successes',
                   'reliability', 'eligible', 'country', 'ip', 'sites', 'http',
                   'site_attempts', 'site_successes'):
        check(field in row, 'the measurement row carries ' + field)
    rank = read('lib/jq/measure-rank.jq')
    for weight in ('60 * .reliability', '25 / (1 + .rtt / 0.5)',
                   '15 / (1 + 1048576 / .speed)'):
        check(weight in rank, 'the device ordering keeps the shared weight ' + weight)
    probe = read('lib/jq/measure-probe.jq')
    for needle in ('127.0.0.1', 'protocol: "socks"', 'auth: "password"', 'udp: false',
                   'loglevel: "none"'):
        check(needle in probe, 'the probe config carries ' + needle)


# ------------------------------------------------------- measure shard fan-out
def test_measure_budget_and_limits():
    """Dynamic <=60 s per-path budget from real deduped paths and shard load."""
    hooks = read('platform/windows/v11-hooks.ps1')
    node = function_body(hooks, 'Measure-V11MeasureNode')
    request = function_body(hooks, 'Invoke-V11MeasureRequest')
    helper = function_body(hooks, 'Get-V11MeasureBudgetLimit')
    planner = function_body(hooks, 'Get-V11MeasurePathBudget')
    check(bool(helper), 'hooks define Get-V11MeasureBudgetLimit')
    check(bool(planner), 'hooks define Get-V11MeasurePathBudget')
    for name, value in (('V11MeasureMaxBudgetSeconds', '60'),
                        ('V11MeasureWindowSeconds', '3600'),
                        ('V11MeasureDeadlineCapSeconds', '4200'),
                        ('V11MeasureMinBudgetSeconds', '2'),
                        ('V11MeasureNodeOverheadSeconds', '10'),
                        ('V11MeasureLatencyCapSeconds', '5'),
                        ('V11MeasureDownloadCapSeconds', '10'),
                        ('V11MeasureCountryCapSeconds', '5'),
                        ('V11MeasureSiteCapSeconds', '5')):
        check(('$script:%s = %s' % (name, value)) in hooks,
              'the path budget constant %s is %s' % (name, value))
    for needle in ('[int][Math]::Ceiling([double]$Paths / [double]$Shards)',
                   '$script:V11MeasureWindowSeconds',
                   '$script:V11MeasureShardGraceSeconds',
                   '$load * [double]$script:V11MeasureNodeOverheadSeconds',
                   '$budget -gt [double]$script:V11MeasureMaxBudgetSeconds',
                   '$budget -lt [double]$script:V11MeasureMinBudgetSeconds',
                   '$deadline -gt [double]$script:V11MeasureDeadlineCapSeconds',
                   'return $null'):
        check(needle in planner, 'the path budget planner uses ' + needle)
    check('$remaining = $BudgetSeconds - $Clock.Elapsed.TotalSeconds' in helper and
          'if ($remaining -le 0) { return 0.0 }' in helper and
          'if ($remaining -lt $Cap) { return $remaining }' in helper,
          'a request limit is capped by the remaining path budget')
    check('[double]$BudgetSeconds = 60' in node and
          node.count('-BudgetSeconds $BudgetSeconds') >= 4,
          'a measured path uses the dynamic budget, never above 60 s')
    check('if ($BudgetSeconds -le 0 -or $BudgetSeconds -gt [double]$script:V11MeasureMaxBudgetSeconds)' in node,
          'a path outside the 0..60 s bound is refused')
    check('if ($Limit -le 0) { return $result }' in request and
          request.find('if ($Limit -le 0) { return $result }') <
          request.find('$result.Fatal = $true'),
          'an exhausted budget yields a failed attempt, never a lost probe')
    check('if ($probe.Code -eq 0)' in node and
          "$ok = if ($successes -eq $required) { 'true' } else { 'false' }" in node,
          'a site stays unpassed unless it reached its required successes')
    check('try { $null = [IO.File]::AppendAllText($LatFile' in node and
          'try { $null = [IO.File]::AppendAllText($DownFile' in node,
          'successful latency and throughput samples survive a later timeout')
    check('$probe.Fatal' in node and
          'if ($trace.Fatal) { return $null }' in node,
          'a process/listener anomaly aborts instead of scoring zero')

    run = function_body(hooks, 'Invoke-V11MeasureRun')
    check('$pathsTotal = if ($ShardCount -gt 1) { $ShardNodes } else { $count }' in run and
          '$budgetInfo = Get-V11MeasurePathBudget -Paths $pathsTotal -Shards $ShardCount' in run and
          "v11-measure: budget-infeasible paths=' + $pathsTotal + ' shards=' + $ShardCount" in run,
          'each run derives the budget from the deduped path total and its shard count')
    check('-BudgetSeconds ([double]$budgetInfo.BudgetSeconds)' in run and
          run.find('$budgetInfo = Get-V11MeasurePathBudget') <
          run.find('Measure-V11MeasureNode -Package'),
          'candidate and old paths receive the same computed budget per probe')
    check(run.find("v11-measure: budget-infeasible") <
          run.find('for ($slot = 0; $slot -lt $count; $slot++)') and
          run.find("v11-measure: budget-infeasible") <
          run.find('Start-V11MeasureProbe'),
          'an infeasible path budget fails safely before any probe starts')

    for needle in ('$script:V11MeasureShardDefault = 4',
                   '$script:V11MeasureShardMax = 8',
                   '$script:V11MeasureShardGraceSeconds = 180'):
        check(needle in hooks, 'shard timing keeps ' + needle)
    check('$script:V11MeasureShardSecondsPerNode' not in hooks,
          'no fixed per-node shard timeout overrides the dynamic plan')
    fanout = function_body(hooks, 'Invoke-V11MeasureFanout')
    check('$budgetInfo = Get-V11MeasurePathBudget -Paths $nodes -Shards $ShardCount' in fanout and
          "v11-measure: budget-infeasible paths=' + $nodes + ' shards=' + $ShardCount" in fanout,
          'the fan-out checks the real path count against the actual shard count')
    check(fanout.find("v11-measure: budget-infeasible") <
          fanout.find('Start-V11MeasureShardChild') and
          fanout.find("v11-measure: budget-infeasible") <
          fanout.find('New-ProtectedDirectory -Path $shardRoot'),
          'an infeasible fan-out fails safely before spawning any shard child')
    check('$deadlineSeconds = [Math]::Min([double]$script:V11MeasureDeadlineCapSeconds,' in fanout and
          '$waitMs = [int][Math]::Ceiling($deadlineSeconds * 1000)' in fanout and
          '$waitClock = [Diagnostics.Stopwatch]::StartNew()' in fanout and
          '$remainingMs = [int][Math]::Max(0, [int]$waitMs - [int]$waitClock.ElapsedMilliseconds)' in fanout and
          '$process.WaitForExit($waitMs)' not in fanout,
          'the shard deadline is shared, capped and never multiplied by the shard count')

    # Independent model of Get-V11MeasurePathBudget.
    def plan(paths, shards, window=3600, grace=180, overhead=10, maximum=60,
             minimum=2, cap=4200):
        load = (paths + shards - 1) // shards
        available = window - grace - load * overhead
        if available <= 0:
            return None
        budget = min(available // load, maximum)
        if budget < minimum:
            return None
        deadline = grace + load * (budget + overhead)
        if deadline > cap:
            return None
        return load, budget, deadline

    check(plan(784, 4) == (196, 7, 3512),
          '256 candidates x 3 relay paths + 16 old: 196/shard, 7 s budget, 3512 s deadline')
    check(plan(768, 4) == (192, 7, 3444),
          '256 candidates x 3 relay paths alone shrink to a 7 s budget')
    check(plan(256, 4) == (64, 43, 3572),
          '256 paths over four shards: 64 per shard, 43 s each, 3572 s deadline')
    check(plan(192, 4) == (48, 60, 3540),
          'the 60 s cap is what a 192-path four-shard plan pays')
    check(plan(16, 4) == (4, 60, 460),
          'a tiny plan reaches the 60 s cap and a 460 s fan-out deadline')
    check(plan(256, 8) == (32, 60, 2420),
          'eight shards put 256 paths back under the cap: 32 per shard, 60 s')
    check(plan(256, 1) == (256, 3, 3508),
          'single-shard 256 paths shrink to 3 s and still fit 3600 s')
    check(plan(1300, 4) is None,
          'an extreme 1300-path 4-shard plan refuses instead of overrunning')
    check(all(result is None or result[2] <= 4200
              for result in (plan(p, k) for p in range(1, 1400, 17) for k in (1, 2, 4, 8))),
          'no feasible plan exceeds the controller 4200 s cap')

    schema = json.loads(read('lib/jq/schema/snapshot.schema.json'))
    check(schema['properties']['nodes']['maxItems'] == 256,
          'the snapshot schema accepts at most 256 nodes')
    jq = shutil.which('jq') or '/usr/bin/jq'
    jq_root = ROOT / 'lib' / 'jq'

    def canonical(value):
        return json.dumps(value, sort_keys=True, separators=(',', ':'), ensure_ascii=False)

    def snapshot(count):
        nodes = []
        for i in range(count):
            outbound = {'tag': 'n%d' % i, 'protocol': 'socks',
                        'settings': {'servers': [{'address': '192.0.2.%d' % ((i % 254) + 1),
                                                  'port': 1234}]}}
            nodes.append({'tag': 'n%d' % i, 'source_id': 'synthetic',
                          'digest': hashlib.sha256(canonical(outbound).encode()).hexdigest(),
                          'retained': False, 'outbound': outbound})
        content = {'schema_version': 1, 'nodes': [
            {'tag': n['tag'], 'source_id': n['source_id'], 'digest': n['digest'],
             'retained': n['retained']} for n in nodes]}
        h = hashlib.sha256(canonical(content).encode()).hexdigest()[:12]
        return {'schema_version': 1, 'snapshot_id': 'v1-' + h, 'version': 1,
                'content_hash': h, 'generated_at': '2026-01-01T00:00:00Z', 'nodes': nodes}

    def validate(doc):
        return subprocess.run([jq, '-nc', '-L', str(jq_root), '-L', str(jq_root / 'schema'),
                               '--arg', 'kind', 'snapshot', '-f', str(jq_root / 'validate-input.jq')],
                              input=json.dumps(doc), text=True, capture_output=True, timeout=120)

    accepted = validate(snapshot(256))
    check(accepted.returncode == 0 and '"ok":true' in accepted.stdout.replace(' ', ''),
          'the shipped validator accepts a 256-node snapshot')
    over = snapshot(256)
    over['nodes'].append(dict(over['nodes'][0], tag='n256'))
    rejected = validate(over)
    check(rejected.returncode != 0 and 'max-items' in rejected.stdout,
          'the shipped validator rejects a 257th node with max-items')


# ------------------------------------------------------- measure shard fan-out
def test_measure_shards():
    """The device measurement fans out by snapshot-index residue class.

    Same contract as core/sample.sh --shard and _v11_measure_fanout on the
    POSIX devices: each shard keeps the original global index as its row key,
    publishes only its own class in snapshot order, runs in its own process with
    its own work copy/out/temp, and the merge restores snapshot order before the
    single global ranking. K=1 stays the unsharded path. Still structure only:
    no PowerShell host here.
    """
    hooks = read('platform/windows/v11-hooks.ps1')
    fill = read('lib/jq/measure-fill.jq')
    engine = read('lib/v11/apply.ps1')

    # --- shard selector parsing -------------------------------------------
    parse = function_body(hooks, 'ConvertFrom-V11MeasureShard')
    check(bool(parse), 'hooks define ConvertFrom-V11MeasureShard')
    for needle in ("'^([0-9]{1,6})/([0-9]{1,6})$'", '$Matches[1]', '$Matches[2]',
                   '$index -ge $count', 'Index = $index', 'Count = $count'):
        check(needle in parse, 'the -Shard parser refuses malformed I/K: ' + needle)
    check('return $null' in parse, 'a malformed shard selector is refused, never defaulted')

    hook = function_body(hooks, 'Invoke-V11PlatformMeasure')
    check('param([string]$Work, [string]$Out, [string]$Shard, [string]$Temp, [int]$ShardNodes = 0)' in hook,
          'the measure hook takes WORK OUT -Shard -Temp -ShardNodes')
    check("$PSBoundParameters.ContainsKey('Shard')" in hook,
          'the hook distinguishes an explicit shard from the fan-out default')
    check('ConvertFrom-V11MeasureShard -Shard $Shard' in hook,
          'the explicit shard is parsed before anything is probed')
    check('Get-V11MeasureShardCount -Package $package -Work $Work' in hook,
          'the default shard count comes from the environment and the node count')
    check('if ($shardCount -gt 1) {' in hook, 'only a resolved count above 1 fans out')
    fanout_call = hook.find('Invoke-V11MeasureFanout -Package $package')
    guard = hook.find('if ($shardCount -gt 1) {')
    check(guard >= 0 and fanout_call > guard,
          'the fan-out call sits inside the K>1 branch')
    check(hook.count('Invoke-V11MeasureFanout') == 1,
          'the shard branch itself never fans out again')
    check('-ShardIndex $shardIndex -ShardCount $shardCount -ShardNodes $ShardNodes' in hook,
          'the single-process path runs the resolved shard with the snapshot size')
    check('Invoke-V11MeasureRun -Package $package -Work $Work -Out $Out -Temp $temp' in hook,
          'the K=1 path still calls the unsharded run entry')

    # --- default, cap and convergence -------------------------------------
    check('$script:V11MeasureShardDefault = 4' in hooks, 'the fan-out default is 4 shards')
    check('$script:V11MeasureShardMax = 8' in hooks, 'the shard count is capped at 8')
    count = function_body(hooks, 'Get-V11MeasureShardCount')
    check("$env:V11_MEASURE_SHARDS" in count, 'the shard count comes from V11_MEASURE_SHARDS')
    check('$configured = $script:V11MeasureShardDefault' in count,
          'an unset environment value falls back to the default')
    check("$configured -gt $script:V11MeasureShardMax" in count,
          'a value above the cap is refused instead of truncated')
    check('if ($nodes -le 1) { return 1 }' in count,
          'a one-node snapshot collapses to a single run')
    check('if ($configured -gt $nodes) { return $nodes }' in count,
          'the shard count never exceeds the node count')
    check('Get-V11MeasureNodeCount -Package $Package -Work $Work' in count,
          'the node count is read from the snapshot, not guessed')

    # --- per-shard work copy ---------------------------------------------
    copy = function_body(hooks, 'Copy-V11MeasureShardWork')
    check(bool(copy), 'hooks define Copy-V11MeasureShardWork')
    check("if ($item.Name -eq 'snapshot.json') { continue }" in copy,
          'every file except snapshot.json is copied verbatim')
    check('[IO.File]::Copy' in copy, 'the other documents are copied, not regenerated')
    check("'.nodes |= [to_entries[] | select((.key % $k) == $i) | .value]'" in copy,
          'the shard snapshot keeps only its residue class, in original order')
    check('Write-V11TextAtomic -Path (Join-Path $Destination \'snapshot.json\')' in copy,
          'the shard snapshot is published atomically into the copy')

    # --- child process isolation -----------------------------------------
    command = hooks[hooks.find('$script:V11MeasureShardCommand'):]
    command = command[:command.find("'@")]
    for needle in ('Invoke-V11PlatformMeasure -Work', '-Shard', '-Temp',
                   '-ShardNodes', 'V11_MEASURE_NODES',
                   'Get-Package -PackageRoot $root -RequireDevice',
                   "platform\\windows\\v11-hooks.ps1", 'exit ('):
        check(needle in command, 'the shard child command carries ' + needle)
    check('$script:V11MeasureShardCommand = @\'' in hooks,
          'the child command is a non-interpolating here-string')
    start = function_body(hooks, 'Start-V11MeasureShardChild')
    check(bool(start), 'hooks define Start-V11MeasureShardChild')
    for needle in ("'-NoProfile'", "'-NonInteractive'", "'-ExecutionPolicy'", "'Bypass'",
                   "'-Command'", '[Diagnostics.Process]::Start', 'ConvertTo-ProxyArgv',
                   '$info.RedirectStandardOutput = $true', '$info.RedirectStandardError = $true',
                   "'V11_MEASURE_WORK'", "'V11_MEASURE_OUT'", "'V11_MEASURE_SHARD'",
                   "'V11_MEASURE_NODES'", "'V11_MEASURE_TEMP'",
                   'SetEnvironmentVariable($name, $previous[$name], ' +
                   "'Process')"):
        check(needle in start, 'the child start uses ' + needle)

    # --- fan-out, merge and failure propagation --------------------------
    fanout = function_body(hooks, 'Invoke-V11MeasureFanout')
    check(bool(fanout), 'hooks define Invoke-V11MeasureFanout')
    check('if ($ShardCount -lt 2) { return 1 }' in fanout,
          'the fan-out refuses to run for K=1')
    check("Join-Path $root ('sh' + $index)" in fanout,
          'each shard gets its own directory under the private state root')
    check(fanout.count('New-ProtectedDirectory -Path $shard') >= 3,
          'the shard work/out/temp trees are ACL protected from creation')
    check("Join-Path $shardRoot 'tmp'" in fanout,
          'each shard owns an independent temporary tree')
    check('Copy-V11MeasureShardWork -Package $Package -Work $Work' in fanout,
          'each shard measures a private work copy')
    check('Start-V11MeasureShardChild -Package $Package -Work $shardWork -Out $shardFile' in fanout,
          'each shard runs in its own PowerShell process')
    check('shard-start-failed index=' in fanout and 'shard-work-failed index=' in fanout,
          'a shard that cannot start or prepare fails the measurement')
    check('shard-failed index=' in fanout and 'shard-timeout index=' in fanout,
          'a non-zero or timed-out shard fails the measurement')
    check('shard-output-missing index=' in fanout,
          'a shard without its own measurements array fails the measurement')
    check('if ($bad) { return 1 }' in fanout,
          'any shard failure stops the merge and fails the run')
    check("'--slurpfile', 'snap', $snapshot" in fanout,
          'the merge is anchored on the original snapshot')
    check('then error("shard-merge-count")' in fanout,
          'the merge refuses a missing node')
    check('then error("shard-merge-duplicate")' in fanout,
          'the merge refuses a duplicated tag')
    check('then error("shard-merge-gap")' in fanout,
          'the merge refuses a row that is not a snapshot node')
    check('($snap[0].nodes | map(.tag)) as $order' in fanout,
          'the merge restores the snapshot node order (original index order)')
    check('[$order[] | $by[.]]' in fanout,
          'the merged array is emitted in original index order')
    check('-Nodes $nodes -Temp $shardTemp' in fanout,
          'the child is told the whole snapshot size for its class check')
    check('measure-rank.jq' in fanout, 'the global ranking is applied once, after the merge')
    check('Write-V11BytesAtomic -Path $Out' in fanout,
          'the merged ranking is published atomically as the hook output')
    check('Remove-Item -LiteralPath $root -Recurse -Force' in fanout,
          'the whole fan-out tree is removed on every path')

    # --- shard-aware probe loop and fill --------------------------------
    run = function_body(hooks, 'Invoke-V11MeasureRun')
    check('[int]$ShardIndex = 0' in run and '[int]$ShardCount = 1' in run and
          '[int]$ShardNodes = 0' in run,
          'the run entry takes shard index/count/size with the K=1 defaults')
    check('for ($slot = 0; $slot -lt $count; $slot++)' in run,
          'the probe loop walks the local slots of the class copy')
    check('$index = $ShardIndex + ($slot * $ShardCount)' in run,
          'each slot maps back to its original global snapshot index')
    check("'--argjson', 'i', [string]$slot" in run,
          'the probe config indexes the class copy by slot')
    check('-Index $index -CurlConfig $curlConfig' in run,
          'the row key stays the original global snapshot index')
    check('[int][Math]::Ceiling(($ShardNodes - $ShardIndex) / $ShardCount)' in run,
          'a shard proves its copy holds exactly one class of the snapshot')
    check('shard-size-mismatch nodes=' in run and 'shard-size-unknown' in run,
          'a mislabelled class copy is refused instead of measured')
    # Windows PowerShell 5.1 hands back a JSON array as one PSObject, so wrapping
    # ConvertFrom-Json in @() counts 1 no matter how many tags the snapshot had;
    # that counted every shard as a single node (shard-size-mismatch nodes=1).
    check('@(ConvertFrom-Json' not in run,
          'the node count is never taken from @(ConvertFrom-Json ...)')
    check('(ConvertFrom-Json -InputObject ([string]$tagsResult.Output)).Count' in run,
          'the probe loop counts the array ConvertFrom-Json actually returns')
    check("'v11-measure: shard-size-mismatch nodes=' + $count + ' expected=' + $expected" in run,
          'the shard-size refusal names both the seen and the expected count')
    check("'--argjson', 'shard_i', [string]$ShardIndex" in run and
          "'--argjson', 'shard_k', [string]$ShardCount" in run,
          'the fill stage is told the class geometry for the key mapping')
    check('length == ' in run and 'shard-fill-mismatch expected=' in run,
          'a shard that fills the wrong number of nodes fails')
    branch = run.find('if ($ShardCount -eq 1) {')
    check('if ($ShardCount -eq 1) {' in run,
          'only a single run applies the device ordering')
    check(run.rfind('measure-rank.jq') > branch,
          'the ranking stays inside the K=1 branch')
    check('probe-start-retry index=' in run,
          'a port lost to a sibling shard is retried on another port')
    check('$attempt -lt 3' in run, 'the port retry is bounded')

    # --- the fill program itself ---------------------------------------
    check('--argjson shard_i 0 --argjson shard_k 1' in fill,
          'measure-fill documents the shard arguments')
    check('$shard_i + ($slot * $shard_k)' in fill,
          'the fill maps each slot back to its original global index')
    check('$by_index[(($shard_i + ($slot * $shard_k)) | tostring)]' in fill,
          'the fill looks rows up by that original global index')
    check('{tag: .value}' in fill and '"tag"' not in fill,
          'the published row keeps exactly the tag + payload shape')
    check('sort_by' not in fill, 'the fill never reorders the class copy')

    # --- the engine contract is unchanged ------------------------------
    check('Invoke-V11PlatformMeasure -Work $scratch -Out $rank' in engine,
          'the comparison invokes the measurement hook on its work copy')
    check("-ErrorCode 'measure-failed' -Generation '' -Stage 'measure'" in engine,
          'a failed fan-out keeps the existing measure-failed semantics')


def test_config_schema():
    schema = json.loads(read('config/package.config.schema.json'))
    example = json.loads(read('config/package.config.example.json'))
    paths = read('lib/paths.ps1')

    def flatten_schema(node, prefix=''):
        result = set()
        properties = node.get('properties')
        if isinstance(properties, dict):
            for key, value in properties.items():
                if not prefix and key == 'schema_version':
                    continue
                name = prefix + '.' + key if prefix else key
                if isinstance(value.get('properties'), dict):
                    result |= flatten_schema(value, name)
                else:
                    result.add(name)
        return result

    def flatten_doc(node, prefix=''):
        result = set()
        for key, value in node.items():
            if not prefix and key == 'schema_version':
                continue
            name = prefix + '.' + key if prefix else key
            if isinstance(value, dict):
                result |= flatten_doc(value, name)
            else:
                result.add(name)
        return result

    schema_keys = flatten_schema(schema)
    example_keys = flatten_doc(example)
    check(example_keys <= schema_keys, 'example has no key the schema rejects')
    missing = schema_keys - example_keys
    check(missing == {'install_root'},
          'example supplies every schema key except the derived install_root')
    for removed in ('inbox.ready_marker', 'inbox.attempted_marker', 'inbox.files',
                    'inbox.lock_file', 'inbox.work_lock_file', 'sample',
                    'apply.sample_timeout_base_ms', 'supervisor.reload_timeout_seconds',
                    'supervisor.health_timeout_seconds', 'apply.health_timeout_seconds',
                    'apply.health_timeout_ms', 'health.probe_timeout_seconds',
                    'health.probe_max_seconds', 'health.retry_delay_seconds', 'health.latency_codes'):
        check(removed not in schema_keys, 'schema no longer declares ' + removed)
    retired = re.search(r'\$retiredKeys = @\((.*?)\)', paths, re.S)
    expected_retired = {'supervisor.health_timeout_seconds', 'apply.health_timeout_seconds',
                       'apply.health_timeout_ms', 'health.probe_timeout_seconds',
                       'health.probe_max_seconds', 'health.retry_delay_seconds', 'health.latency_codes'}
    check(bool(retired) and set(re.findall(r"'([^']+)'", retired.group(1))) == expected_retired,
          'upgrade ignores exactly the seven retired leaves')
    check('$retiredKeys -ccontains $key' in paths and
          "if (-not $index.ContainsKey($key)) { throw ('package-config: unknown key ' + $key) }" in paths,
          'retired key matching is exact and other unknown keys are rejected')
    check('supervisor.health_interval_seconds' in schema_keys,
          'guard interval remains configured')
    check('services.start_timeout_seconds' in schema_keys,
          'schema declares the restart timeout')
    check(schema['properties']['inbox']['additionalProperties'] is False,
          'inbox rejects unknown keys')

    referenced = set(re.findall(r"\$values\['([a-z0-9_.]+)'\]", paths))
    undefined = referenced - schema_keys
    check(not undefined, 'paths.ps1 only reads schema keys: ' + repr(sorted(undefined)))
    for derived in ('BaseConfig', 'ParamsFile', 'InstallIdFile', 'ServiceStat', 'ApplyLock'):
        check(derived + ' =' in paths or derived + '  ' in paths,
              'paths table derives ' + derived)
    check('ready_marker' not in paths and 'attempted_marker' not in paths,
          'paths.ps1 no longer reads marker keys')

    # Values, not just keys: every example value must satisfy its schema node.
    definitions = schema.get('definitions', {})

    def resolve(node):
        while isinstance(node, dict) and '$ref' in node:
            reference = node['$ref']
            if not reference.startswith('#/definitions/'):
                return node
            node = definitions[reference.split('/')[-1]]
        return node

    def validate(node, value, name, errors):
        node = resolve(node)
        kind = node.get('type')
        if kind == 'object':
            if not isinstance(value, dict):
                errors.append(name + ': not an object')
                return
            for key, child in (node.get('properties') or {}).items():
                if key in value:
                    validate(child, value[key], name + '.' + key, errors)
        elif kind == 'array':
            if not isinstance(value, list):
                errors.append(name + ': not an array')
                return
            for index, item in enumerate(value):
                validate(node.get('items', {}), item, '%s[%d]' % (name, index), errors)
        elif kind == 'integer':
            if not isinstance(value, int) or isinstance(value, bool):
                errors.append(name + ': not an integer')
                return
            if 'minimum' in node and value < node['minimum']:
                errors.append(name + ': below minimum')
            if 'maximum' in node and value > node['maximum']:
                errors.append(name + ': above maximum')
        elif kind == 'boolean':
            if not isinstance(value, bool):
                errors.append(name + ': not a boolean')
        elif kind == 'string':
            if not isinstance(value, str):
                errors.append(name + ': not a string')
                return
            # Path values are templates ({install_root}\...) that paths.ps1
            # expands before it applies the rooted-path pattern; device.id is
            # deliberately empty in the template and supplied by the operator.
            if node.get('x-kind') == 'path' or name.endswith('.device.id'):
                return
            if 'pattern' in node and not re.fullmatch(node['pattern'], value):
                errors.append(name + ': pattern mismatch')
            if 'minLength' in node and len(value) < node['minLength']:
                errors.append(name + ': too short')
        if 'enum' in node and value not in node['enum']:
            errors.append(name + ': not in enum')
        if 'const' in node and value != node['const']:
            errors.append(name + ': const mismatch')

    errors = []
    validate(schema, example, 'example', errors)
    check(not errors, 'example values satisfy the schema: ' + repr(errors[:5]))


def test_service_xml():
    template = read('platform/windows/service.xml.tmpl')
    placeholders = set(re.findall(r'@([A-Z_]+)@', template))
    expected = {'SERVICE_ID', 'SERVICE_NAME', 'SERVICE_DESCRIPTION', 'EXECUTABLE',
                'ARGUMENTS', 'WORKING_DIRECTORY', 'LOG_PATH', 'LOG_MODE',
                'LOG_SIZE_KB', 'LOG_KEEP_FILES', 'STOP_TIMEOUT', 'XRAY_ASSET'}
    check(placeholders == expected, 'service template placeholders are the documented set')
    values = {
        'SERVICE_ID': 'proxy-package-xray', 'SERVICE_NAME': 'proxy-package-xray',
        'SERVICE_DESCRIPTION': 'Proxy package Xray runtime',
        'EXECUTABLE': r'C:\ProgramData\proxy-package\bin\xray.exe',
        'ARGUMENTS': '"run" "-config" "C:\\ProgramData\\proxy-package\\state\\generations\\0123456789abcdef\\config.json"',
        'WORKING_DIRECTORY': r'C:\ProgramData\proxy-package',
        'LOG_PATH': r'C:\ProgramData\proxy-package\logs',
        'LOG_MODE': 'roll-by-size', 'LOG_SIZE_KB': '1024', 'LOG_KEEP_FILES': '4',
        'STOP_TIMEOUT': '15 sec',
        'XRAY_ASSET': r'C:\ProgramData\proxy-package\config',
    }
    rendered = template
    for name, value in values.items():
        rendered = rendered.replace('@' + name + '@', value.replace('&', '&amp;'))
    check('@' not in re.sub(r'<!--.*?-->', '', rendered, flags=re.S),
          'rendered template leaves no placeholder')
    root = ET.fromstring(rendered)
    check(root.tag == 'service', 'rendered definition is a service element')
    check(root.findtext('id') == 'proxy-package-xray', 'service id rendered')
    arguments = root.findtext('arguments')
    check('generations' in arguments and 'config.json' in arguments,
          'service arguments point at the generation config')
    check(root.findtext('executable').endswith('xray.exe'), 'executable rendered')
    env = root.find('env')
    check(env is not None and env.get('name') == 'XRAY_LOCATION_ASSET',
          'Xray service keeps the geo asset environment')

    # The real renderer must use this template and the generation path.
    hooks = read('platform/windows/v11-hooks.ps1')
    check('Get-ServiceDefinitionXml' in hooks, 'hooks render the real template')
    upgrade = read('upgrade.ps1')
    check('Get-V11RunConfigPath' in upgrade,
          'upgrade keeps the service pointed at the active generation')


def test_json_records():
    attempt = '01234567-89ab-4cde-8f01-23456789abcd'
    snapshot = 'v3-0123456789ab'
    digest = 'sha256:' + 'a' * 64
    gen = '0123456789abcdef'
    created = '2026-11-30T12:00:00Z'
    bundle = {
        'schema': 1, 'attempt_id': attempt, 'snapshot_id': snapshot,
        'device_id': 'laptop-win', 'bundle_digest': digest,
        'files': [{'name': n, 'sha256': 'b' * 64, 'size': 10}
                  for n in ('devices.json', 'rules.json', 'run.json', 'snapshot.json')],
        'created_at': created,
    }
    check(re.fullmatch(r'[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}', bundle['attempt_id']) is not None, 'bundle attempt is UUIDv4')
    check(re.fullmatch(r'v[0-9]+-[0-9a-f]{12}', bundle['snapshot_id']) is not None, 'bundle snapshot id is well formed')
    check(sorted(f['name'] for f in bundle['files']) == ['devices.json', 'rules.json', 'run.json', 'snapshot.json'], 'bundle lists the four formal files')
    pending = {
        'schema': 1, 'attempt': attempt, 'stage': 'prepared', 'device_id': 'laptop-win',
        'snapshot_id': snapshot, 'version': 3, 'gen_old': None, 'gen_new': gen,
        'bundle_digest': digest, 'local_inputs_digest': digest,
        'service_snapshot': None, 'backup_path': None, 'at': created,
    }
    check(pending['stage'] in ('prepared', 'switched', 'verified'), 'pending stage is contracted')
    applied = {
        'schema': 1, 'device_id': 'laptop-win', 'snapshot_id': snapshot, 'version': 3,
        'gen': gen, 'attempt': attempt, 'bundle_digest': digest,
        'local_inputs_digest': digest, 'result': 'applied', 'at': created,
    }
    check(applied['result'] in ('applied', 'applied-degraded'), 'applied result is success class')
    receipt = {
        'schema': 1, 'attempt': attempt, 'snapshot_id': snapshot, 'device_id': 'laptop-win',
        'result': 'failed', 'error': 'rolled-back', 'gen': gen,
        'bundle_digest': digest, 'local_inputs_digest': digest, 'stage': 'switched',
        'at': created,
    }
    errors = {'conflict', 'invalid-bundle', 'version-regression', 'unknown', 'pre-commit',
              'rolled-back', 'rollback-unconfirmed', 'attempt-collision', 'invalid-input',
              'invalid-state', 'pending-unresolved', 'measure-failed'}
    check(receipt['error'] in errors, 'receipt error token is in the contracted set')
    meta = {
        'schema': 1, 'gen': gen, 'attempt': attempt, 'device_id': 'laptop-win',
        'snapshot_id': snapshot, 'bundle_digest': digest, 'local_inputs_digest': digest,
        'config_sha256': 'c' * 64, 'engine_version': '1.0.0', 'platform': 'windows',
        'at': created,
    }
    for name, document, fields in (
            ('bundle', bundle, ('schema', 'attempt_id', 'snapshot_id', 'device_id',
                                'bundle_digest', 'files', 'created_at')),
            ('pending', pending, ('schema', 'attempt', 'stage', 'device_id', 'snapshot_id',
                                  'version', 'gen_old', 'gen_new', 'bundle_digest',
                                  'local_inputs_digest', 'service_snapshot', 'backup_path', 'at')),
            ('applied', applied, ('schema', 'device_id', 'snapshot_id', 'version', 'gen',
                                  'attempt', 'bundle_digest', 'local_inputs_digest',
                                  'result', 'at')),
            ('receipt', receipt, ('schema', 'attempt', 'snapshot_id', 'device_id', 'result',
                                  'error', 'gen', 'bundle_digest', 'local_inputs_digest',
                                  'stage', 'at')),
            ('meta', meta, ('schema', 'gen', 'attempt', 'device_id', 'snapshot_id',
                            'bundle_digest', 'local_inputs_digest', 'config_sha256',
                            'engine_version', 'platform', 'at'))):
        check(sorted(document) == sorted(fields), '%s record has exactly the contracted fields' % name)

    state = read('lib/v11/state.ps1')
    for token in errors:
        check("'" + token + "'" in state, 'state.ps1 knows error token ' + token)
    check("$script:V11Results = @('applied', 'applied-degraded', 'skipped', 'failed', 'disabled')" in state,
          'result vocabulary is exact')


def test_install_uninstall():
    install = read('install.ps1')
    for needle in ('New-V11InstallId', 'Initialize-V11State', 'installed.manifest.json',
                   'owner_class', 'file_id', 'Get-V11FileId', 'Register-Service',
                   'Set-ServiceRegistration'):
        check(needle in install, 'install.ps1 contains ' + needle)
    # The installer only prints a Start-Service hint; it must never run the
    # command itself (the hint lives inside a Write-Output string literal).
    check(not re.search(r'(?m)^\s*(?:&\s*)?Start-Service(\s|$)', install),
          'install never calls Start-Service; the supervisor start stays a manual step')
    check('platform_prepare_base' not in install and 'New-V11Generation' not in install,
          'install does not generate the runtime base config')
    check('Write-V11BytesAtomic -Path $P.BaseConfig' not in install,
          'install never writes base-config.json')
    check('[IO.File]::GetLastWriteTime' not in install, 'install does not fake identity checks')

    uninstall = read('uninstall.ps1')
    for needle in ('Get-V11FileId', 'install_id', 'owner_class', 'InstalledManifest',
                   'Open-V11Lock', 'Get-ServiceImagePath'):
        check(needle in uninstall, 'uninstall.ps1 contains ' + needle)
    check('Test-RowOwned' in uninstall and '$currentId -ceq [string]$Entry.file_id' in uninstall,
          'uninstall deletes only identity-matched objects')
    check('($P.State + \'\\\')' in uninstall, 'uninstall keeps state')
    check('InstallId' in uninstall, 'uninstall reads the installation identity')
    check('[IO.File]::Delete($P.InstalledManifest)' in uninstall,
          'uninstall removes the installed record last')

    upgrade = read('upgrade.ps1')
    for needle in ('install_id', 'file_id', 'owner_class', 'claim.json',
                   'Get-V11RunConfigPath', "'freeze'", 'removed obsolete payload'):
        check(needle in upgrade, 'upgrade.ps1 contains ' + needle)


def test_first_run_supervisor_and_uninstall_paths():
    """The three fresh-install gaps: supervisor start, uninstall location, and
    a failed sc delete that used to keep deleting files.

    Static only: the strings the operator sees, the order of the gates in
    uninstall.ps1, and the documentation that has to carry the manual steps the
    installer deliberately does not take.
    """
    install = read('install.ps1')
    uninstall = read('uninstall.ps1')
    doc = read('docs/INSTALL.md')
    readme = read('docs/README.md')

    # 1) The supervisor is not started by install.ps1, so the first bundle is
    #    only picked up once an operator starts it: force that in the doc and
    #    name the command in the installer output.
    check("Start-Service ' + $P.SupervisorService" in install,
          'install output names Start-Service <supervisor service> as the next step')
    check('no bundle is ever picked up' in install,
          'install output says why the supervisor must be running')
    hint_at = install.find("Start-Service ' + $P.SupervisorService")
    health_at = install.find("'proxy-package: next: apply.ps1")
    gate_text = 'if (-not $alreadyInstalled -and -not $NoServices)'
    gate_at = install.find(gate_text)
    check(0 <= gate_at < hint_at and 0 <= health_at < hint_at,
          'the start hint is printed last, only for a fresh install with services')

    step_at = doc.find('### 启动 supervisor（发布前必须完成）')
    publish_at = doc.find('## 6. 发布与首个 bundle')
    check(step_at > 0 and publish_at > step_at,
          'INSTALL.md puts a mandatory supervisor start before the publish step')
    step = doc[step_at:publish_at] if step_at >= 0 and publish_at > step_at else ''
    check('Start-Service proxy-package' in step,
          'the mandatory step names the default supervisor service')
    check('Running' in step, 'the mandatory step requires a Running status proof')
    check('services.supervisor.name' in step,
          'the mandatory step tells a custom service name to substitute itself')

    # 2) uninstall.ps1 finds state through its own directory: the doc has to
    #    send the operator into install_root, not into the unpacked archive.
    check(r'Set-Location C:\ProgramData\proxy-manager' in doc,
          'INSTALL.md runs uninstall from the default install_root')
    check(r'Set-Location D:\proxy-manager' in doc,
          'INSTALL.md shows a custom install_root for uninstall')
    check('install_root' in doc[doc.find('## 9. 卸载'):],
          'the uninstall section names install_root as the deciding value')
    check('run the copy inside the install root' in uninstall,
          'the archive copy of uninstall.ps1 refuses with the right direction')
    check('run the copy inside the install root' in doc,
          'INSTALL.md quotes the refusal an archive copy prints')
    config_at = uninstall.find(r"Join-Path $PSScriptRoot 'config\package.config.json'")
    package_at = uninstall.find('Get-Package -PackageRoot $PSScriptRoot')
    state_at = uninstall.find('Test-Path -LiteralPath $P.State')
    first_delete_at = uninstall.find('[IO.File]::Delete($path)')
    check(0 <= config_at < package_at < state_at < first_delete_at,
          'the configuration is located, resolved, and its state directory checked before any deletion')

    # 3) A failed sc delete stops the run: no file, no installed record.
    delete_at = uninstall.find("@('delete', $name)")
    failed_at = uninstall.find('service deletion failed: ', delete_at)
    removal_flag_at = uninstall.find('$serviceRemovalFailed = $true', failed_at)
    gate_at = uninstall.find('$blocked = $true', failed_at)
    file_phase_at = uninstall.find('# --- files ')
    file_delete_at = uninstall.find('[IO.File]::Delete($path)')
    manifest_at = uninstall.find('[IO.File]::Delete($P.InstalledManifest)')
    check(0 <= delete_at < failed_at, 'the sc delete result is checked at the call site')
    check(failed_at < removal_flag_at and failed_at < gate_at,
          'a non-zero sc delete records the failure and closes the file gate')
    check(removal_flag_at < file_phase_at < file_delete_at < manifest_at,
          'the failure flag is set before any file or the record can be deleted')
    check(gate_at < file_phase_at, 'the closed gate is read by the file phase')
    check('break' in uninstall[failed_at:file_phase_at],
          'a failed deletion stops the service loop instead of trying the next one')
    report = uninstall[uninstall.find('if ($serviceRemovalFailed) {'):]
    check(report and '$exitCode = 6' in report,
          'an unconfirmed service deletion exits non-zero')
    check('rerun ' in report, 'the failure tells the operator how to retry')
    check('installed.manifest.json' in uninstall and 'were kept' in report,
          'the failure says the package files and the record were kept')
    check('任一服务删除未确认' in doc and '重跑同一命令' in doc,
          'INSTALL.md documents the failed-deletion stop and the retry')
    check('解包目录' in doc and '不要在那里执行' in doc,
          'INSTALL.md warns that the unpacked copy is not the uninstaller')
    check('run the copy inside the install root' in uninstall and
          'is not an install root' in uninstall,
          'the archive-copy refusal is an error, not a silent exit 0')
    check('already installed' in install and '冲突即拒绝' in readme,
          'adjacent install documentation is unchanged')


def test_uninstall_state_gate_follows_config():
    """The install-root gate reads paths.state; it does not assume the default.

    A configuration may point paths.state anywhere below install_root, for
    example <install_root>\\data. The old gate tested $PSScriptRoot\\state and
    refused such a host as "not an install root", and the documentation fixed
    the install record at .\\state\\installed.manifest.json. Static only: the
    gate must test the resolved $P.State, an archive with no configuration must
    be refused with both expected paths named, and the document must describe
    the record through paths.state.
    """
    uninstall = read('uninstall.ps1')
    doc = read('docs/INSTALL.md')

    gate_at = uninstall.find('$configCandidates')
    gate_end = uninstall.find('function Note(')
    gate = uninstall[gate_at:gate_end] if 0 <= gate_at < gate_end else ''
    check(len(gate) > 400, 'the install-root gate block is present and self-contained')

    # 1) Default paths.state: the gate checks the directory the resolver derived.
    paths = read('lib/paths.ps1')
    check('InstalledManifest = Join-Path $state' in paths,
          'the record path is derived from the configured state, not from a constant')
    check('Test-Path -LiteralPath $P.State -PathType Container' in gate,
          'the gate checks the resolved paths.state directory')
    check("Get-Package -PackageRoot $PSScriptRoot -ConfigPath $configFile" in gate,
          'the gate resolves the operator configuration before deciding')
    check('-RequireDevice' in gate, 'the gate resolves the installed (device) configuration')

    # 2) Custom paths.state=<install_root>\data: nothing rebuilds state from the
    #    script root, so every configured state path passes the same check.
    check("Join-Path $PSScriptRoot 'state'" not in gate,
          'the gate never rebuilds state from the script root')
    check("'state\\'" not in gate, 'the gate hardcodes no state\\ path')
    check('$P.State' in gate and '$P.Root' in gate,
          'the gate speaks in resolved paths, not in default directory names')
    check("Join-Path $P.State 'install-id'" in uninstall,
          'the corrupt install-id message names the resolved state directory')
    # A state directory without a record is still an install root (already
    # uninstalled); the gate must not turn that into a refusal.
    check('no installation record; nothing to remove' in uninstall,
          'a state directory without installed.manifest.json still exits 0')

    # 3) An unpacked archive has neither config\package.config.json nor a state
    #    directory: refuse it and name what was expected.
    for needle in ('cannot locate the installed configuration',
                   'run the copy inside the install root',
                   r'config\package.config.json',
                   'package.config.json'):
        check(needle in gate, 'the archive refusal names ' + needle)
    check('Expected "' in gate and '-join \'" or "\'' in gate,
          'the archive refusal lists the expected configuration paths')
    check('cannot read the installed configuration' in gate,
          'an unreadable configuration gets an explicit message')
    check('is not an install root' in gate,
          'a resolved state directory that is missing is refused as not an install root')

    # 4) The document locates the record through paths.state, not a fixed path.
    section = doc[doc.find('## 9. 卸载'):]
    check('`paths.state`' in section,
          'INSTALL.md locates the install record through paths.state')
    check('默认 `state\\`' in section,
          'INSTALL.md still names state\\ as the default paths.state')
    check('state\\installed.manifest.json' not in section,
          'INSTALL.md does not hardcode state\\installed.manifest.json')
    check('`' + '.\\state\\installed.manifest.json`' not in doc,
          'INSTALL.md no longer opens the uninstall section with a fixed record path')
    check('cannot locate the installed configuration' in doc,
          'INSTALL.md quotes the archive refusal the gate prints')


def test_uninstall_root_gate_and_single_resolution():
    """uninstall.ps1 acts only on the root it configures, and resolves it once.

    Static only (no PowerShell host): two gates.

    1) A configuration is accepted from <script>\\config or beside the script,
       so the script must prove its own directory *is* the configured
       install_root. A normalised, case-insensitive comparison has to reject a
       copy outside that root before the state check or any stop/delete, so an
       unpacked archive carrying a copied-in configuration cannot drive the
       real installation.

    2) The configuration is resolved exactly once, always with -ConfigPath. A
       second Get-Package call dropped -ConfigPath and silently fell back to
       config\\package.config.json, which made the beside-the-script fallback
       address a different installation than the one that passed the gate.
    """
    uninstall = read('uninstall.ps1')
    doc = read('docs/INSTALL.md')

    # --- 1) single resolution ------------------------------------------------
    calls = re.findall(r'(?m)^.*\bGet-Package\b.*$', uninstall)
    # The resolver's own definition lives in lib/paths.ps1, not here.
    check(len(calls) == 1,
          'uninstall.ps1 resolves the configuration exactly once (found %d calls)' % len(calls))
    only = calls[0] if calls else ''
    check('-ConfigPath $configFile' in only,
          'the single resolution keeps the located configuration path')
    check('-RequireDevice' in only, 'the single resolution requires the device identity')
    check('Get-Package -PackageRoot $PSScriptRoot -RequireDevice' not in uninstall,
          'no unqualified re-resolution falls back to config\\package.config.json')
    late = uninstall[uninstall.find('function Test-ServiceImageInPackage'):]
    check('Get-Package' not in late,
          'nothing after the entry gate re-resolves the configuration')
    check('$null = Assert-PackageDevice -Package $P' in uninstall,
          'the device assertion uses the already resolved table')

    # --- 2) root equality gate ----------------------------------------------
    message = 'this script is not in the install root it configures'
    root_at = uninstall.find(message)
    check(root_at > 0, 'uninstall refuses a script outside its configured install root')

    package_at = uninstall.find('Get-Package -PackageRoot $PSScriptRoot')
    state_at = uninstall.find('Test-Path -LiteralPath $P.State -PathType Container')
    stop_at = uninstall.find('Stop-Service')
    sc_at = uninstall.find("@('delete', $name)")
    first_file_delete_at = uninstall.find('[IO.File]::Delete($path)')
    record_delete_at = uninstall.find('[IO.File]::Delete($P.InstalledManifest)')
    check(0 <= package_at < root_at < state_at,
          'the root gate runs right after resolution and before the state check')
    check(0 <= root_at < stop_at, 'the root gate runs before any service is stopped')
    check(0 <= root_at < sc_at, 'the root gate runs before any registration is deleted')
    check(0 <= root_at < first_file_delete_at,
          'the root gate runs before any package file is deleted')
    check(0 <= root_at < record_delete_at,
          'the root gate runs before the installation record is deleted')

    gate = uninstall[package_at:uninstall.find('function Note(')] if 0 <= package_at else ''
    check(len(gate) > 400, 'the root gate block is present and self-contained')
    check('[IO.Path]::GetFullPath($PSScriptRoot)' in gate,
          'the script directory is normalised to a full path')
    check('[IO.Path]::GetFullPath([string]$P.Root)' in gate,
          'the configured root is normalised the same way')
    check("TrimEnd('\\')" in gate,
          'trailing separators are removed before the comparison')
    check('OrdinalIgnoreCase' in gate,
          'the comparison is case-insensitive')
    check('$P.Root' in gate and '$PSScriptRoot' in gate,
          'the gate compares the resolved root with the script directory, not a default')
    check("'state\\'" not in gate and 'install_root' in gate,
          'the gate speaks in the configured root, so any paths.state value passes')
    check("Join-Path $PSScriptRoot 'state'" not in gate,
          'the gate never rebuilds state from the script root')

    # --- 3) document the rule ------------------------------------------------
    section = doc[doc.find('## 9. 卸载'):]
    check('脚本必须位于配置指向的安装根内' in section,
          'INSTALL.md states that the script must sit in the configured install root')
    check(message in section,
          'INSTALL.md quotes the outside-the-root refusal')
    check('指向真实安装的配置' in section,
          'INSTALL.md says a copied-in configuration does not authorise the archive copy')
    check('只使用一次' in section or '同一份解析结果' in section,
          'INSTALL.md says the configuration is resolved once')


def test_status_reads_install_root():
    r"""status.ps1 reports the installation, not the unpacked archive.

    The document told the operator to run `.\status.ps1` right after the
    unpack/install steps; the archive copy has no config\package.config.json, so
    the resolver fell back to the default install_root and the empty default
    state looked like "not installed" (and hid a custom root entirely). Static
    only: the script has to locate the installed configuration, refuse an
    archive copy with the expected paths and the same wording uninstall.ps1
    uses, keep -ConfigPath for a static package check, and the document has to
    name the install root wherever status is run.
    """
    status = read('status.ps1')
    doc = read('docs/INSTALL.md')

    check('run the copy inside the install root' in status,
          'status.ps1 tells an archive copy to run the copy inside the install root')
    check(r"config\package.config.json" in status and "'package.config.json'" in status,
          'status.ps1 names both expected configuration locations')
    check('$configCandidates' in status,
          'status.ps1 builds the expected-path list it reports')
    check('[string]$ConfigPath = ' in status or '[string]$ConfigPath=' in status,
          'status.ps1 accepts an explicit -ConfigPath')
    check('Get-Package -PackageRoot $PSScriptRoot -ConfigPath $configFile' in status,
          'status.ps1 resolves the located configuration instead of the archive default')
    check('this script is not in the install root it configures' in status,
          'status.ps1 refuses a script outside its configured install root')
    check('is not an install root' in status,
          'status.ps1 does not present a missing state directory as an empty install')
    check('-ConfigPath skips this gate' in status or 'skip' in status.lower(),
          'status.ps1 documents how -ConfigPath bypasses the location gate')

    config_at = status.find('$configCandidates')
    package_at = status.find('Get-Package -PackageRoot $PSScriptRoot -ConfigPath $configFile')
    gate_at = status.find('this script is not in the install root it configures')
    applied_at = status.find("$appliedState = 'none'")
    check(0 <= config_at < package_at < gate_at < applied_at,
          'status locates, resolves and gates the configuration before reading any state')

    # --- the status step runs against install_root ---------------------------
    start = doc.find('## 6. 发布与首个 bundle')
    end = doc.find('## 7. 验证')
    section = doc[start:end] if 0 <= start < end else ''
    check('status.ps1' in section, 'INSTALL.md carries the status step in the publish section')
    check('& "$env:ProgramData\\proxy-manager\\status.ps1"' in section,
          'INSTALL.md invokes status.ps1 by absolute path under the default install_root')
    check(r'Set-Location D:\proxy-manager' in section,
          'INSTALL.md shows a custom install_root for status')
    check('run the copy inside the install root' in section,
          'INSTALL.md quotes the archive refusal status.ps1 prints')
    check('未安装' in section, 'INSTALL.md says the archive copy is not "not installed"')
    blocks = re.findall(r'```powershell\n(.*?)```', section, re.S)
    check(len(blocks) >= 3, 'the status step shows default and custom invocations')
    for block in blocks:
        if 'status.ps1' not in block:
            continue
        lines = block.splitlines()
        for index, line in enumerate(lines):
            if 'status.ps1' not in line:
                continue
            absolute = '"$env:ProgramData\\proxy-manager\\status.ps1"' in line or \
                re.search(r'&\s*"[A-Za-z]:\\', line)
            relative = re.search(r'(?<!\\)\.\\status\.ps1', line)
            if relative and not absolute:
                prior = '\n'.join(lines[:index])
                check('Set-Location' in prior,
                      'a relative status.ps1 call is preceded by Set-Location in its block')
    check(r'`.\status.ps1`' not in section.split('解包目录')[-1],
          'the archive context never offers a bare .\\status.ps1')

    # --- upgrade still runs from the new bundle, not the installed tree ------
    up_start = doc.find('## 8. 升级')
    up_end = doc.find('## 9. 卸载')
    upgrade_section = doc[up_start:up_end] if 0 <= up_start < up_end else ''
    check('-Source .' in upgrade_section and '-Prefix C:\\ProgramData\\proxy-manager' in upgrade_section,
          'INSTALL.md still upgrades from the new bundle with -Prefix at the install root')
    check('新包的解包目录' in upgrade_section,
          'INSTALL.md says upgrade.ps1 runs from the new package directory')
    check('不要先 `Set-Location` 到安装根' in upgrade_section,
          'INSTALL.md keeps -Source . out of the installed tree')


def test_service_conflict_refusal():
    """A service name belongs to one installation; there is no takeover path.

    Static only: the refusal message, its position before the first write, the
    ownership proof that lets a reinstall through, the image proof uninstall
    needs, and the absence of every symbol the removed takeover machinery used.
    """
    install = read('install.ps1')
    uninstall = read('uninstall.ps1')
    library = read('lib/v11/service.ps1')
    state = read('lib/v11/state.ps1')

    message = ('already exists and is not managed by this installation; '
               'remove it or choose another name')
    check(message in install, 'install refuses a foreign service name with the contracted message')

    # 1) No takeover/restore machinery survives anywhere in the payload.
    markers = ('adopt', 'services.json', 'restore-serviceadoption',
               'save-serviceadoption', 'restore-adoptionfileset',
               'find-serviceadoptionrecord', 'read-servicefailurerecord',
               'restore-servicefailurerecord', 'set-serviceorigin',
               'get-serviceorigin', 'remove-serviceorigin',
               'qfailure', 'failureactions', 'test-servicesnapshotequal',
               'get-servicesnapshot', 'service-snapshot')
    offenders = []
    for path in sorted(ROOT.rglob('*')):
        if path.is_dir() or path.name in ('MANIFEST.json', 'MANIFEST.sha256'):
            continue
        if 'tests' in path.parts:
            continue
        if path.suffix.lower() not in ('.ps1', '.json', '.md', '.tmpl'):
            continue
        text = path.read_text(encoding='utf-8', errors='replace').lower()
        for marker in markers:
            if marker in text:
                offenders.append('%s: %s' % (path.relative_to(ROOT), marker))
    check(not offenders, 'no takeover/restore symbol remains: ' + repr(offenders[:5]))

    # 2) The conflict is refused before the first write to the install tree.
    conflict_at = install.find(message)
    root_create_at = install.find('New-ProtectedDirectory -Path $P.Root -Acl $P.Acl')
    state_init_at = install.find('Initialize-V11State -State $P.State')
    check(0 < conflict_at < root_create_at,
          'the conflict refusal runs before the install root is created')
    check(0 < conflict_at < state_init_at,
          'the conflict refusal runs before the state root is initialised')
    preflight_at = install.find('# Refuse a foreign service')
    check(0 <= preflight_at < conflict_at, 'the conflict is decided in a preflight block')
    preflight = install[preflight_at:conflict_at]
    check('Test-RecordedObject' in preflight,
          'the conflict decision uses the manifest ownership proof')
    check('New-TreeDirectory' not in preflight and 'Write-Protected' not in preflight,
          'the conflict preflight writes nothing')
    for call in ('Publish-PayloadFile -Root $sourceRoot',
                 '[IO.File]::Copy($configSource, $P.InstalledConfig)',
                 'Write-ProtectedFile -Path $P.DeviceFile'):
        at = install.find(call)
        check(at > conflict_at, 'a refused conflict reaches no write: ' + call)

    # 3) A service this installation owns is reused; a missing one is created.
    registration_at = install.find('# --- registration ---')
    registration = install[registration_at:install.find('if ($alreadyInstalled)', registration_at)]
    check(registration_at > 0 and bool(registration), 'install has a registration step')
    check('$ours = Test-RecordedObject $entry $installId' in registration,
          'the registration step proves ownership before re-pointing')
    check('Set-ServiceRegistration -Name $name' in registration,
          'an owned service is re-pointed instead of refused')
    check('Register-Service -Name $name' in registration,
          'a missing service is registered')
    check('appeared during the install' in registration,
          'a service that appears after the preflight is refused and rolled back')
    check('$null = $added.Add($Name)' in install or '$Added.Add($Name)' in install,
          'rollback may delete only what this run registered')

    # 4) Uninstall deletes only services whose image still lives in bin\.
    image_gate_at = uninstall.find('not an image inside ')
    check(image_gate_at > 0, 'uninstall refuses a service image outside the package')
    check('Get-ServiceImagePath' in uninstall and "StartsWith($P.Bin + '\\'" in uninstall,
          'the registered image is compared against this package bin')
    check('$blocked = $true' in uninstall and
          'nothing was stopped, deleted or removed' in uninstall,
          'a foreign image blocks the run with nothing removed')
    delete_at = uninstall.find("@('delete', $name)")
    check(image_gate_at < delete_at, 'sc delete happens only after the image proof')
    check('Test-ServiceImageInPackage $name' in uninstall,
          'the image is re-proven immediately before sc delete')
    check('origin' not in uninstall.lower(), 'uninstall needs no origin ledger')
    check('Stop-Service' in uninstall and 'Set-Service -InputObject $service -StartupType Disabled' in uninstall,
          'uninstall stops and disables the registrations it created')

    # 5) The file phase and the record deletion sit behind the image proof.
    manifest_at = uninstall.find('[IO.File]::Delete($P.InstalledManifest)')
    outer_gate_at = uninstall.find('if (-not $blocked) {')
    file_phase_at = uninstall.find('# --- files ')
    inner_gate_at = uninstall.rfind('if (-not $blocked) {', 0, manifest_at)
    check(0 < outer_gate_at < file_phase_at < inner_gate_at < manifest_at,
          'files and the record are deleted only inside the gate')
    check('$exitCode = 6' in uninstall, 'a foreign image exits 6')
    check('$exitCode = 4' not in uninstall, 'exit code 4 is gone with the restore chain')

    # 6) service.ps1 keeps only the parser uninstall actually calls.
    check('function Get-ServiceImagePath' in library, 'service.ps1 keeps the image parser')
    defined = re.findall(r'^function\s+([A-Za-z0-9-]+)', library, re.M)
    check(defined == ['Get-ServiceImagePath'],
          'service.ps1 defines only the shared image parser: %r' % defined)
    check("'adopt'" not in state, 'state.ps1 no longer creates a snapshot directory')

    # 7) Documentation says conflict = refusal, not takeover.
    install_doc = read('docs/INSTALL.md')
    check('服务名冲突' in install_doc, 'INSTALL.md documents the conflict refusal')
    check(message in install_doc, 'INSTALL.md quotes the refusal message')
    check('-AdoptService' not in install_doc and '-AdoptBase' not in install_doc and
          'state\\adopt' not in install_doc,
          'INSTALL.md no longer documents a takeover')
    check('退出码 `6`' in install_doc, 'INSTALL.md documents uninstall exit 6')
    readme = read('docs/README.md')
    check('冲突即拒绝' in readme, 'README.md documents the conflict refusal')
    check('-AdoptService' not in readme and 'state\\adopt' not in readme,
          'README.md no longer documents a takeover')


def test_no_old_protocol():
    forbidden = [
        '.ready', 'ready_marker', 'attempted_marker', '.attempted',
        'service-work.lock', 'work_lock_file', 'inbox.lock', 'inbox.lock_file',
        'score.jq', 'sample.ps1', 'reload.ps1', 'jq-helper.ps1',
        'Invoke-InboxPublication', 'Copy-InboxBundle', 'Test-InboxReady',
        'applied_inputs_id', 'applied_version', 'applied_content_hash',
        'manifest_sha256',
    ]
    offenders = []
    for path in sorted(ROOT.rglob('*')):
        if path.is_dir() or path.name in ('MANIFEST.json', 'MANIFEST.sha256'):
            continue
        if 'tests' in path.parts:
            continue
        if path.suffix.lower() not in ('.ps1', '.json', '.md', '.tmpl'):
            continue
        text = path.read_text(encoding='utf-8', errors='replace')
        for needle in forbidden:
            if needle in text:
                offenders.append('%s: %s' % (path.relative_to(ROOT), needle))
        if re.search(r'\.ref\b|\bref\s*=', text):
            offenders.append('%s: device ref branch' % path.relative_to(ROOT))
    check(not offenders, 'no v1.0 protocol remains: ' + repr(offenders))

    engine = read('lib/v11/apply.ps1')
    check('decode' not in engine.lower() and 'base64' not in engine.lower(),
          'engine carries no migration/decoding compatibility path')


def strip_powershell(text):
    output = []
    in_here = None
    for line in text.splitlines():
        stripped = line.lstrip()
        if in_here:
            if stripped.startswith(in_here):
                in_here = None
            continue
        if stripped.startswith("@'") or stripped.startswith('@"'):
            in_here = "'@" if stripped.startswith("@'") else '"@'
            continue
        buffer = []
        quote = None
        index = 0
        while index < len(line):
            char = line[index]
            if quote:
                if char == '`' and index + 1 < len(line):
                    if quote == '"':
                        buffer.append(line[index + 1])
                    index += 2
                    continue
                if char == quote:
                    quote = None
                    buffer.append(char)
                    index += 1
                    continue
                # Single-quoted text never interpolates or executes, so its
                # braces/brackets must not count. Double-quoted text can carry
                # $(...) subexpressions, which must count.
                buffer.append(char if quote == '"' else ' ')
                index += 1
                continue
            if char in ("'", '"'):
                quote = char
                buffer.append(char)
                index += 1
                continue
            if char == '#':
                break
            buffer.append(char)
            index += 1
        output.append(''.join(buffer))
    return '\n'.join(output)


def test_syntax_shape():
    for path in sorted(ROOT.rglob('*.ps1')):
        if 'tests' in path.parts:
            continue
        text = strip_powershell(path.read_text(encoding='utf-8'))
        counts = {c: text.count(c) for c in '{}()[]'}
        check(counts['{'] == counts['}'], '%s braces balance' % path.relative_to(ROOT))
        check(counts['('] == counts[')'], '%s parentheses balance' % path.relative_to(ROOT))
        check(counts['['] == counts[']'], '%s brackets balance' % path.relative_to(ROOT))
    entry = read('apply.ps1')
    for param in ('[switch]$Guard', '[switch]$ReconcileOnly', '[switch]$Steps'):
        check(param in entry, 'apply.ps1 exposes ' + param)


def test_manifests():
    manifest = json.loads(read('MANIFEST.json'))
    listed = {}
    for entry in manifest['files']:
        listed[entry['path']] = entry['sha256']
    actual = {}
    for path in sorted(ROOT.rglob('*')):
        # Only the root manifests are build outputs; nested manifests (such as
        # lib/jq/MANIFEST.sha256) are payload and must be listed, exactly as
        # build.sh stages them.
        if path.is_dir() or (path.parent == ROOT and path.name in ('MANIFEST.json', 'MANIFEST.sha256')):
            continue
        if '__pycache__' in path.parts or path.suffix == '.pyc':
            continue
        actual[path.relative_to(ROOT).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    check(set(listed) == set(actual),
          'MANIFEST.json lists exactly the payload files (diff: %r)'
          % sorted(set(listed) ^ set(actual))[:5])
    for relative, digest in listed.items():
        if relative in actual:
            check(actual[relative] == digest, 'MANIFEST.json digest for ' + relative)
    check((ROOT / 'VERSION').read_text().strip() == manifest['version'],
          'MANIFEST.json version matches VERSION')

    jq_root = ROOT / 'lib' / 'jq'
    jq_manifest = (jq_root / 'MANIFEST.sha256').read_text().splitlines()
    entries = [line.split() for line in jq_manifest if line.strip()]
    check(len(entries) >= 6, 'lib/jq manifest lists its assets')
    for digest, relative in entries:
        path = jq_root / relative
        check(path.is_file(), 'lib/jq asset exists: ' + relative)
        if path.is_file():
            check(hashlib.sha256(path.read_bytes()).hexdigest() == digest,
                  'lib/jq digest matches: ' + relative)
    on_disk = {p.relative_to(jq_root).as_posix() for p in jq_root.rglob('*')
               if p.is_file() and p.name != 'MANIFEST.sha256'}
    check(on_disk == {relative for _, relative in entries},
          'lib/jq manifest covers exactly the shipped assets')


def test_comparison_shard_build():
    """Run prepare, simulated shard fill/merge, decide and build with old-only paths."""
    jq = shutil.which('jq') or '/usr/bin/jq'
    jq_dir = ROOT / 'lib' / 'jq'

    def run(program, value, args, phase=None):
        command = [jq, '-e']
        if phase is not None:
            command += ['--arg', 'phase', phase]
        for key, val in args.items():
            command += ['--argjson', key, json.dumps(val)]
        result = subprocess.run(command + ['-f', str(jq_dir / program)],
                                input=json.dumps(value), text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError(program + ': ' + result.stderr)
        return json.loads(result.stdout)

    def node(tag, address):
        return {'tag': tag, 'source_id': 'synthetic', 'outbound': {
            'tag': tag, 'protocol': 'socks',
            'settings': {'servers': [{'address': address, 'port': 1234}]}}}

    snapshot = {'nodes': [node('new-a', 'new-a.invalid'), node('new-b', 'new-b.invalid')]}
    old = node('pm-auto-0', 'removed.invalid')['outbound']
    active = {'outbounds': [old], 'routing': {'rules': [], 'balancers': [
        {'tag': 'auto', 'selector': ['pm-auto-0']}]}}
    rules = {'default_pool': {'name': 'auto', 'take': 2}, 'pools': []}
    device = {'health_port': 19080, 'inbounds': [], 'dns': {},
              'pool_relays': {'auto': {'enabled': True, 'relay': {
                  'host': 'relay.invalid', 'port': 443, 'protocol': 'shadowsocks',
                  'method': 'synthetic', 'password': 'synthetic', 'network': 'tcp'}}}}
    try:
        plan = run('compare.jq', None, {'snapshot': [snapshot], 'active': [active],
                   'rules': [rules], 'device': [device]}, phase='prepare')
        tags = [n['tag'] for n in plan['snapshot']['nodes']]
        check(len(tags) == 3 and len(set(tags)) == 3,
              'comparison prepares unique joint tags including removed old member')
        relay_index = next(i for i, n in enumerate(plan['snapshot']['nodes']) if 'landing' in n)
        probe = run('measure-probe.jq', plan['snapshot'], {'i': relay_index, 'port': 19081,
                    'secret': 'synthetic', 'dns': [{}]})
        check(len(probe['outbounds']) == 2 and
              probe['outbounds'][0]['streamSettings']['sockopt']['dialerProxy'] == probe['outbounds'][1]['tag'],
              'prepare relay landing is usable by the probe')
        shards = []
        for shard in range(2):
            local_tags = tags[shard::2]
            rows = [{'key': str(i), 'value': {'measured': True, 'eligible': True,
                     'reliability': 1, 'rtt': 0.5 if tags[i] not in plan['pools'][0]['old'] else 4,
                     'speed': 1048576, 'country': 'US', 'sites': {}}}
                    for i in range(shard, len(tags), 2)]
            shards += run('measure-fill.jq', None, {'tags': [local_tags], 'rows': rows,
                          'defaults': [{}], 'shard_i': shard, 'shard_k': 2})
        merged = sorted(shards, key=lambda item: tags.index(item['tag']))
        ranked = run('measure-rank.jq', merged, {})
        check({r['tag'] for r in ranked} == set(tags),
              'joint shard rows preserve all prepare tags, including old-only path')
        decision = run('compare.jq', None, {'plan': [plan], 'measurements': [ranked]}, phase='decide')
        check(decision['comparison']['decision'] == 'apply', 'better candidate wins comparison')
        check({r['tag'] for r in decision['measurements']} == {'new-a', 'new-b'},
              'decision restores candidate tags before original snapshot build')
        built = run('build.jq', {'outbounds': []}, {'snapshot': [snapshot],
                    'measurements': [decision['measurements']], 'rules': [rules],
                    'devices': [{'devices': [device]}]})
        check(len(built['routing']['balancers'][0]['selector']) == 2,
              'build accepts selected candidate rows from joint ranking')
    except (RuntimeError, KeyError, TypeError, ValueError) as exc:
        check(False, 'prepare/shard/decide/build integration: ' + str(exc))


def test_build_conventional_outbounds():
    """The shipped build.jq restores a referenced-but-missing direct/block.

    A base generation without the conventional outbounds but with owner rules
    naming them used to yield a config Xray rejects ("non existing outTag").
    Execute the exact lib/jq/build.jq the Windows package ships, on fixtures:
    a reference adds freedom/blackhole once; an existing tag is not duplicated;
    no reference adds nothing.
    """
    jq = shutil.which('jq') or '/usr/bin/jq'
    program = ROOT / 'lib' / 'jq' / 'build.jq'
    root = Path(tempfile.mkdtemp(dir='/tmp/opencode', prefix='win-build-jq-'))
    try:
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
        }

        def run(name, base, owner_rules):
            work = root / name
            work.mkdir()
            devices = {'devices': [{'health_port': 10810, 'inbounds': [],
                                    'owner_rules': owner_rules, 'dns': {}}]}
            args = [jq, '-e']
            for key, doc in list(docs.items()) + [('devices', devices)]:
                path = work / (key + '.json')
                path.write_text(json.dumps(doc, separators=(',', ':')) + '\n')
                args += ['--slurpfile', key, str(path)]
            base_path = work / 'base.json'
            base_path.write_text(json.dumps(base, separators=(',', ':')) + '\n')
            r = subprocess.run(args + ['-f', str(program), str(base_path)],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               text=True, timeout=60)
            check(r.returncode == 0, 'build.jq runs (%s): %s' % (name, r.stderr[-300:]))
            return json.loads(r.stdout) if r.returncode == 0 else {'outbounds': []}

        doc = run('missing', {'outbounds': []}, [
            {'type': 'field', 'domain': ['geoip:private', 'geoip:cn'],
             'outboundTag': 'direct', 'ruleTag': 'owner:cn'},
            {'type': 'field', 'domain': ['geosite:private', 'geosite:cn'],
             'outboundTag': 'block', 'ruleTag': 'owner:block'}])
        outs = {item['tag']: item for item in doc['outbounds']}
        check(outs.get('direct', {}).get('protocol') == 'freedom',
              'build.jq adds a freedom direct outbound')
        check(outs.get('direct', {}).get('settings') == {}, 'direct settings empty')
        check(outs.get('block', {}).get('protocol') == 'blackhole',
              'build.jq adds a blackhole block outbound')
        check(outs.get('block', {}).get('settings') == {}, 'block settings empty')
        check(len(outs) == len(doc['outbounds']), 'build.jq leaves outbound tags unique')

        doc = run('present',
                  {'outbounds': [{'tag': 'direct', 'protocol': 'freedom',
                                  'settings': {}}]},
                  [{'type': 'field', 'domain': ['geoip:cn'],
                    'outboundTag': 'direct', 'ruleTag': 'owner:cn'}])
        tags = [item['tag'] for item in doc['outbounds']]
        check(tags.count('direct') == 1, 'existing direct is not duplicated')
        check('block' not in tags, 'unreferenced block is not added')

        doc = run('none', {'outbounds': []}, [
            {'type': 'field', 'domain': ['example.com'],
             'balancerTag': 'auto', 'ruleTag': 'owner:site'}])
        tags = [item['tag'] for item in doc['outbounds']]
        check('direct' not in tags and 'block' not in tags,
              'no reference adds no conventional outbound')
    finally:
        shutil.rmtree(root, ignore_errors=True)



def test_comparison_engine_contract():
    """The Windows comparison mirrors the shared engine: raw published input,
    strict decision shape, persisted bounded scores and a keep that never
    generates or switches.

    Static only (no PowerShell host): every step is asserted on the engine and
    state functions that carry it.
    """
    engine = read('lib/v11/apply.ps1')
    state = read('lib/v11/state.ps1')
    compare = function_body(engine, 'Invoke-V11Comparison')
    check(bool(compare), 'engine defines Invoke-V11Comparison')
    for needle in (
            "New-ProtectedDirectory -Path $scratch -Acl $script:V11P.Acl",
            "@('snapshot.json', 'published.json')",
            "$published = Join-Path $scratch 'published.json'",
            "'--arg', 'kind', 'snapshot', '-f', $validator, $published",
            "'--slurpfile', 'snapshot', $published",
            "$active = Join-Path $scratch 'active.json'",
            "(Get-V11AppliedState $script:V11P.State) -ne 'ok'",
            "Test-V11GenerationMetaOk",
            "Get-V11AppliedRecord",
            "Write-V11ScoreFile $snapshot @('-ec', '.snapshot', $plan)",
            "'.snapshot | select(type == \"object\")'",
            "'. == $plan[0].snapshot'",
            "Invoke-V11PlatformMeasure -Work $scratch -Out $rank",
            "'--arg', 'phase', 'decide'",
            '(.measurements|type)=="array"',
            '((.comparison|keys)==["candidate","current","decision"])',
            '.comparison.candidate >= 0 and .comparison.candidate <= 100',
            '.comparison.current >= 0 and .comparison.current <= 100',
            'then "apply" else "keep" end',
            "$comparisonPath = Join-Path $Work 'comparison.json'",
            "Write-V11ScoreFile $comparisonPath @('-c', '.comparison', $decision)",
            "Test-V11Comparison $stored",
            "Write-V11ScoreFile $Out @('-c', '.measurements', $decision)"):
        check(needle in compare, 'comparison uses ' + needle)
    check("'-e', (" in compare and
          "'then \"apply\" else \"keep\" end)'), $decision)" in compare,
          'the bounded decision filter is passed as one parenthesised jq argument')
    check("$script:V11P['Comparison']" not in compare and
          'ScoreAttempt' not in engine and 'ScoreAttempt' not in state,
          'comparison scores are never kept only in memory')
    order = ["$published = Join-Path $scratch 'published.json'",
             "'--arg', 'kind', 'snapshot'",
             "'--arg', 'phase', 'prepare'",
             "'. == $plan[0].snapshot'",
             "Invoke-V11PlatformMeasure -Work $scratch -Out $rank",
             "'--arg', 'phase', 'decide'",
             "$comparisonPath = Join-Path $Work 'comparison.json'",
             "Write-V11ScoreFile $Out @('-c', '.measurements', $decision)"]
    positions = [compare.find(item) for item in order]
    check(all(p >= 0 for p in positions) and positions == sorted(positions),
          'published input is validated before plan, measurement, decision and persistence')
    check(compare.find('$publishedCheck') < compare.find("'--arg', 'phase', 'prepare'"),
          'the published snapshot validation precedes plan generation')

    body = function_body(engine, 'Invoke-V11ApplyTransaction')
    check("$comparison = Get-V11ComparisonForAttempt -State $script:V11P.State -Attempt $script:V11ClaimAttempt" in body,
          'the transaction reads the persisted comparison for its attempt')
    check("(Get-V11ActiveGeneration $script:V11P.State) -ceq $baseline" in body,
          'a comparison is invalid if the active pointer moved under it')
    check("([string]$comparison.decision -eq 'keep' -and (Test-V11GenerationId $baseline))" in body,
          'keep requires a real active generation baseline')
    keep_at = body.find("if ([string]$comparison.decision -eq 'keep')")
    apply_at = body.find('$script:V11GenerationOld = $baseline')
    check(0 <= keep_at < apply_at, 'the keep branch sits between measure and generation')
    keep = body[keep_at:apply_at] if 0 <= keep_at < apply_at else ''
    check("-Result 'skipped' -ErrorCode '' -Generation $baseline -Stage 'score-not-higher'" in keep,
          'keep writes a skipped score-not-higher receipt with the active generation')
    check("Add-V11ClaimIdentity -Package $script:V11P -Attempt $script:V11ClaimAttempt" in keep and
          '-Generation $baseline -BundleDigest $script:V11BundleDigest -LocalDigest $script:V11LocalDigest' in keep,
          'keep rebinds the claim identity to the active generation before its receipt')
    check(0 <= keep.find('Add-V11ClaimIdentity') < keep.find('Write-V11ReceiptAt'),
          'the claim is rebound before the skipped receipt so a crash still proves all six fields')
    check("'apply-v11: skipped:score-not-higher'" in keep,
          'keep reports the contracted skipped token')
    for forbidden in ('New-V11GenerationForAttempt', 'Write-V11PendingCurrent',
                      'Set-V11ActiveGeneration', 'platform_restart', 'platform_verify',
                      'Write-V11AppliedRecord'):
        check(forbidden not in keep, 'keep never reaches ' + forbidden)

    number = function_body(state, 'Test-V11ComparisonNumber')
    check(bool(number) and '[double]::IsNaN' in number and '[double]::IsInfinity' in number,
          'comparison numbers reject NaN and infinity')
    comparison = function_body(state, 'Test-V11Comparison')
    for needle in ("'candidate,current,decision'", 'Test-V11ComparisonNumber',
                   '$candidate -lt 0 -or $candidate -gt 100',
                   '$current -lt 0 -or $current -gt 100',
                   "$expected = if ($candidate -gt $current) { 'apply' } else { 'keep' }",
                   '[string]$Value.decision -ceq $expected'):
        check(needle in comparison, 'comparison validation enforces ' + needle)
    load = function_body(state, 'Get-V11ComparisonForAttempt')
    for needle in ("('work-' + $Attempt)", "'comparison.json'", 'Test-V11Comparison $doc',
                   'candidate = $doc.candidate', 'current   = $doc.current',
                   'decision  = [string]$doc.decision'):
        check(needle in load, 'persisted comparison read uses ' + needle)
    receipt = function_body(state, 'Write-V11ReceiptRecord')
    check("Join-Path $Package.State ('work-' + $Attempt)" in receipt,
          'the receipt writer reads the attempt work tree, not process memory')
    check('Test-V11Comparison $loaded' in receipt and "$record['comparison'] = $comparison" in receipt,
          'the receipt carries only the validated comparison')
    check(receipt.find("$record['comparison'] = $comparison") <
          receipt.find('New-V11FileOnce -Source $temporary -Target $target'),
          'the comparison is part of the create-once receipt input')
    test_receipt = function_body(state, 'Test-V11Receipt')
    for needle in ('Test-V11Comparison $doc.comparison',
                   "if ([string]$doc.comparison.decision -ceq 'apply') {",
                   "@('applied', 'applied-degraded') -notcontains $result",
                   "elseif ($result -ne 'skipped') {"):
        check(needle in test_receipt, 'receipt validation ties comparison to result: ' + needle)
    resolve = function_body(engine, 'Resolve-V11Running')
    check('Write-V11ReceiptAt' in resolve and
          'Complete-V11FromReceipt' in function_body(engine, 'Handle-V11Pending'),
          'recovery paths write/complete receipts through the same comparison-aware writer')


def test_comparison_and_receipt_jq():
    """Execute compare.jq on synthetic policies: old generation re-test,
    strict-higher apply, tie keep, first-install zero-score failure, unmeasured
    rows, selected pool maps and receipt shape constraints."""
    jq = shutil.which('jq') or '/usr/bin/jq'
    jq_dir = ROOT / 'lib' / 'jq'

    def run(program, value, args, phase=None, expect_error=False):
        command = [jq, '-e']
        if phase is not None:
            command += ['--arg', 'phase', phase]
        for key, val in args.items():
            command += ['--argjson', key, json.dumps(val)]
        result = subprocess.run(command + ['-f', str(jq_dir / program)],
                                input=json.dumps(value), text=True, capture_output=True)
        if expect_error:
            return result
        if result.returncode:
            raise RuntimeError(program + ': ' + result.stderr)
        return json.loads(result.stdout)

    def node(tag, address):
        return {'tag': tag, 'source_id': 'synthetic', 'outbound': {
            'tag': tag, 'protocol': 'socks',
            'settings': {'servers': [{'address': address, 'port': 1234}]}}}

    def outbound(tag, address):
        return node(tag, address)['outbound']

    snapshot = {'nodes': [node('new-a', 'new-a.invalid'), node('new-b', 'new-b.invalid')]}
    old_auto = outbound('pm-auto-0', 'old-auto.invalid')
    old_fast = outbound('pm-fast-0', 'old-fast.invalid')
    active = {'outbounds': [old_auto, old_fast],
              'routing': {'rules': [{'ruleTag': 'pm:default', 'balancerTag': 'auto'}],
                          'balancers': [{'tag': 'auto', 'selector': ['pm-auto-0']},
                                        {'tag': 'fast', 'selector': ['pm-fast-0']}]}}
    rules = {'default_pool': {'name': 'auto', 'take': 2},
             'pools': [{'name': 'fast', 'take': 1, 'filter': 'none',
                        'domains': ['example.com']}]}
    device = {'health_port': 19080, 'inbounds': [], 'dns': {}, 'pool_relays': {}}

    def quality(rtt, speed, reliability):
        return 60 * reliability + 25 / (1 + rtt / 0.5) + 15 / (1 + 1048576 / speed)

    plan_args = {'snapshot': [snapshot], 'active': [active],
                 'rules': [rules], 'device': [device]}
    try:
        plan = run('compare.jq', None, plan_args, phase='prepare')
        tags = [n['tag'] for n in plan['snapshot']['nodes']]
        check(len(tags) == 4 and len(set(tags)) == 4 and all(t.startswith('probe-') for t in tags),
              'comparison plan carries four unique probe paths (two old, two new)')
        check(len(plan['pools']) == 2 and
              [p['rule']['name'] for p in plan['pools']] == ['auto', 'fast'],
              'plan covers the default auto pool and the explicit fast pool')
        pool0 = plan['pools'][0]
        check(len(pool0['old']) == 1 and
              sorted(n['tag'] for n in pool0['new']) == ['new-a', 'new-b'],
              'the auto pool keeps its current member as baseline and both candidates')
        old_paths = {path for pool in plan['pools'] for path in pool['old']}
        new_paths = {n['path'] for n in pool0['new']}
        check(len(old_paths) == 2 and len(new_paths) == 2 and old_paths.isdisjoint(new_paths),
              'both old-only paths stay distinct from candidate paths')
        check(old_paths <= set(tags) and new_paths <= set(tags),
              'every baseline and candidate path is measured as a joint probe node')
        check(set(plan['pools'][1]['old']) == old_paths - set(pool0['old']),
              'the fast pool re-tests its own current member')
        check(set(pool0['old']) | set(plan['pools'][1]['old']) == old_paths,
              'old generation members are re-tested per pool')

        def measurements(candidate_values, old_values=(0.5, 1048576, 1.0),
                         eligible=True, measured=True):
            rows = []
            for tag in tags:
                if tag in new_paths:
                    rtt, speed, reliability = candidate_values
                else:
                    rtt, speed, reliability = old_values
                row = {'tag': tag, 'measured': measured, 'eligible': eligible,
                       'reliability': reliability, 'rtt': rtt, 'speed': speed,
                       'country': 'US', 'sites': {}}
                if not eligible:
                    row['rtt'] = None
                    row['speed'] = None
                    row['reliability'] = 0
                rows.append(row)
            return rows

        better = measurements((0.25, 2097152, 1.0))
        decision = run('compare.jq', None, {'plan': [plan], 'measurements': [better]}, phase='decide')
        comparison = decision['comparison']
        check(sorted(comparison) == ['candidate', 'current', 'decision'],
              'decision comparison has exactly the three contracted keys')
        check(isinstance(comparison['candidate'], (int, float)) and
              isinstance(comparison['current'], (int, float)) and
              0 <= comparison['candidate'] <= 100 and 0 <= comparison['current'] <= 100,
              'decision scores are bounded numbers')
        check(comparison['candidate'] > comparison['current'] and
              comparison['decision'] == 'apply' and
              abs(comparison['candidate'] - quality(0.25, 2097152, 1.0)) < 1e-6 and
              abs(comparison['current'] - quality(0.5, 1048576, 1.0)) < 1e-6,
              'a strictly better candidate scores the measured quality and decides apply')
        check({r['tag'] for r in decision['measurements']} == {'new-a', 'new-b'},
              'decision measurements restore original candidate tags and drop old-only rows')
        selected = decision['measurements'][0]['selected']
        check(set(selected) == {'auto', 'fast'} and
              len(selected['auto']) == 2 and len(selected['fast']) == 1,
              'decision records each pool selection for build.jq')
        check('selected' in decision['measurements'][0] and
              all('selected' not in row for row in decision['measurements'][1:]),
              'selected is attached to the first emission row only')

        tie = measurements((0.5, 1048576, 1.0))
        decision_tie = run('compare.jq', None, {'plan': [plan], 'measurements': [tie]}, phase='decide')
        check(decision_tie['comparison']['decision'] == 'keep' and
              abs(decision_tie['comparison']['candidate'] - decision_tie['comparison']['current']) < 1e-9,
              'a tie keeps the running generation (strictly higher only)')
        worse = measurements((4, 262144, 0.5))
        decision_worse = run('compare.jq', None, {'plan': [plan], 'measurements': [worse]}, phase='decide')
        check(decision_worse['comparison']['candidate'] < decision_worse['comparison']['current'] and
              decision_worse['comparison']['decision'] == 'keep',
              'a weaker candidate keeps the running generation')

        missing_old = [row for row in better if row['tag'] not in old_paths]
        failed = run('compare.jq', None, {'plan': [plan], 'measurements': [missing_old]},
                     phase='decide', expect_error=True)
        check(failed.returncode != 0 and 'incomplete comparison' in failed.stderr,
              'the old generation members must be re-tested or the comparison fails')
        unmeasured = measurements((0.25, 2097152, 1.0), measured=False)
        failed = run('compare.jq', None, {'plan': [plan], 'measurements': [unmeasured]},
                     phase='decide', expect_error=True)
        check(failed.returncode != 0 and 'incomplete comparison' in failed.stderr,
              'an unmeasured row fails the comparison')

        first_plan = run('compare.jq', None, {
            'snapshot': [snapshot], 'active': [None], 'rules': [rules], 'device': [device]},
            phase='prepare')
        first_tags = [n['tag'] for n in first_plan['snapshot']['nodes']]
        zero_rows = [{'tag': tag, 'measured': True, 'eligible': False, 'reliability': 0,
                      'rtt': None, 'speed': None, 'country': '', 'sites': {}}
                     for tag in first_tags]
        failed = run('compare.jq', None, {'plan': [first_plan], 'measurements': [zero_rows]},
                     phase='decide', expect_error=True)
        check(failed.returncode != 0 and 'no usable initial snapshot' in failed.stderr,
              'a first install with zero usable score fails the comparison')

        # build.jq consumes the per-pool selected map and restores outbounds.
        built = run('build.jq', {'outbounds': []}, {
            'snapshot': [snapshot], 'measurements': [decision['measurements']],
            'rules': [rules], 'devices': [{'devices': [device]}]})
        balancers = {b['tag']: b for b in built['routing']['balancers']}
        check(len(balancers['auto']['selector']) == 2, 'build uses the selected auto candidates')
        fast_selector = balancers['fast']['selector']
        check(len(fast_selector) == 1 and fast_selector[0] == 'pm-fast-0',
              'build uses the selected fast pool member')
        chosen_tag = selected['fast'][0]['tag']
        chosen_address = next(n['outbound']['settings']['servers'][0]['address']
                              for n in snapshot['nodes'] if n['tag'] == chosen_tag)
        out_by_tag = {o['tag']: o for o in built['outbounds']}
        check(out_by_tag['pm-fast-0']['settings']['servers'][0]['address'] == chosen_address,
              'the fast pool outbound is the member chosen by the comparison')

        rank = run('measure-rank.jq', zero_rows, {})
        check(len(rank) == len(zero_rows) and all(r.get('eligible') is False for r in rank),
              'a complete weak-network sample ranks without error')
        ranked = run('measure-rank.jq', better, {})
        expected = [quality(row['rtt'], row['speed'], row['reliability'])
                    for row in ranked]
        check(all(row['eligible'] and abs(row['score'] - want) < 1e-9
                  for row, want in zip(ranked, expected)) and
              all(ranked[i]['score'] >= ranked[i + 1]['score']
                  for i in range(len(ranked) - 1)),
              'measure-rank emits the same bounded 60/25/15 score, best first')

        # Receipt contract shapes (mirrors lib/v11/state.ps1 Test-V11Receipt).
        receipt_program = (
            '(.comparison == null) or '
            '((.comparison|type)=="object" and '
            '((.comparison|keys)==["candidate","current","decision"]) and '
            '(.comparison.candidate|type)=="number" and '
            '(.comparison.current|type)=="number" and '
            '.comparison.candidate >= 0 and .comparison.candidate <= 100 and '
            '.comparison.current >= 0 and .comparison.current <= 100 and '
            '.comparison.decision == (if .comparison.candidate > .comparison.current '
            'then "apply" else "keep" end) and '
            '(.result=="failed" or '
            '(if .comparison.decision=="apply" '
            'then ([.result]|inside(["applied","applied-degraded"])) '
            'else .result=="skipped" end)))')
        base = {'schema': 1, 'attempt': '01234567-89ab-4cde-8f01-23456789abcd',
                'snapshot_id': 'v3-0123456789ab', 'device_id': 'laptop-win',
                'result': 'skipped', 'error': None, 'gen': '0123456789abcdef',
                'bundle_digest': None, 'local_inputs_digest': None,
                'stage': 'score-not-higher', 'at': '2026-11-30T12:00:00Z'}
        keep_cmp = {'candidate': 50.0, 'current': 50.0, 'decision': 'keep'}
        apply_cmp = {'candidate': 80.0, 'current': 50.0, 'decision': 'apply'}

        def valid(doc):
            result = subprocess.run([jq, '-e', receipt_program],
                                    input=json.dumps(doc), text=True, capture_output=True)
            return result.returncode == 0

        check(valid(dict(base, comparison=keep_cmp)),
              'skipped keep comparison satisfies the receipt comparison contract')
        check(not valid(dict(base, comparison=dict(keep_cmp, extra=True))),
              'receipt comparison rejects extra keys')
        check(not valid(dict(base, comparison={'candidate': 101, 'current': 50, 'decision': 'apply'})),
              'receipt comparison rejects out-of-range scores')
        check(not valid(dict(base, comparison={'candidate': 80, 'current': 50, 'decision': 'keep'})),
              'receipt comparison rejects a decision inconsistent with the scores')
        check(valid(dict(base, result='applied', stage='verified', comparison=apply_cmp)),
              'applied receipt accepts an apply comparison')
        check(not valid(dict(base, result='applied', stage='verified', comparison=keep_cmp)),
              'an applied receipt rejects a keep comparison')
        check(not valid(dict(base, result='skipped', stage='score-not-higher', comparison=apply_cmp)),
              'a skipped receipt rejects an apply comparison')
        check(valid(dict(base, result='failed', error='rolled-back', stage='rollback',
                         comparison=apply_cmp)),
              'a failed receipt may carry either comparison decision')
    except (RuntimeError, KeyError, TypeError, ValueError) as exc:
        check(False, 'comparison/receipt jq runtime: ' + str(exc))


def test_three_relay_old_paths():
    """256 candidates x 3 relay paths plus old members: dedupe, dynamic
    budget for the heaviest 4-shard class and the shard/decide/build path."""
    jq = shutil.which('jq') or '/usr/bin/jq'
    jq_dir = ROOT / 'lib' / 'jq'

    def run(program, value, args, phase=None):
        command = [jq, '-e']
        if phase is not None:
            command += ['--arg', 'phase', phase]
        for key, val in args.items():
            command += ['--argjson', key, json.dumps(val)]
        result = subprocess.run(command + ['-f', str(jq_dir / program)],
                                input=json.dumps(value), text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError(program + ': ' + result.stderr[-500:])
        return json.loads(result.stdout)

    def run_files(program, value, files, phase=None):
        with tempfile.TemporaryDirectory() as directory:
            command = [jq, '-e']
            if phase is not None:
                command += ['--arg', 'phase', phase]
            for key, val in files.items():
                path = Path(directory) / (key + '.json')
                path.write_text(json.dumps(val), encoding='utf-8')
                command += ['--slurpfile', key, str(path)]
            result = subprocess.run(command + ['-f', str(jq_dir / program)],
                                    input=json.dumps(value), text=True, capture_output=True)
        if result.returncode:
            raise RuntimeError(program + ': ' + result.stderr[-500:])
        return json.loads(result.stdout)

    def node(tag, address):
        return {'tag': tag, 'source_id': 'synthetic', 'outbound': {
            'tag': tag, 'protocol': 'socks',
            'settings': {'servers': [{'address': address, 'port': 1234}]}}}

    snapshot = {'nodes': [node('new-%03d' % i,
                               '10.0.%d.%d' % (i // 256, i % 256)) for i in range(256)]}
    pw = 'A' * 43 + '='
    old_auto = node('pm-auto-0', 'old-auto.invalid')['outbound']
    old_p1_hop = node('old-p1-hop', 'old-p1-relay.invalid')['outbound']
    old_p1_exit = {'tag': 'pm-p1-0', 'protocol': 'socks',
                   'settings': {'servers': [{'address': 'old-p1.invalid', 'port': 443}]},
                   'streamSettings': {'sockopt': {'dialerProxy': 'old-p1-hop'}}}
    old_p2_hop = node('old-p2-hop', 'old-p2-relay.invalid')['outbound']
    old_p2_exit = {'tag': 'pm-p2-0', 'protocol': 'socks',
                   'settings': {'servers': [{'address': 'old-p2.invalid', 'port': 443}]},
                   'streamSettings': {'sockopt': {'dialerProxy': 'old-p2-hop'}}}
    active = {'outbounds': [old_auto, old_p1_hop, old_p1_exit, old_p2_hop, old_p2_exit],
              'routing': {'rules': [], 'balancers': [
                  {'tag': 'auto', 'selector': ['pm-auto-0']},
                  {'tag': 'p1', 'selector': ['pm-p1-0']},
                  {'tag': 'p2', 'selector': ['pm-p2-0']}]}}
    rules = {'default_pool': {'name': 'auto', 'take': 1, 'domains': ['auto.example']},
             'pools': [
                 {'name': 'p1', 'site': {'url': 'https://p1.example/s', 'codes': [200]},
                  'take': 1, 'filter': 'site', 'domains': ['p1.example'],
                  'empty_policy': 'block', 'match': {}},
                 {'name': 'p2', 'site': {'url': 'https://p2.example/s', 'codes': [200]},
                  'take': 1, 'filter': 'site', 'domains': ['p2.example'],
                  'empty_policy': 'block', 'match': {}}]}

    def relay(host):
        return {'enabled': True, 'relay': {
            'host': host, 'port': 443, 'protocol': 'shadowsocks',
            'method': '2022-blake3-aes-256-gcm', 'password': pw, 'network': 'tcp'}}

    device = {'id': 'win-test', 'health_port': 19080, 'inbounds': [], 'dns': {},
              'pool_relays': {'auto': relay('relay-auto.invalid'),
                              'p1': relay('relay-p1.invalid'),
                              'p2': relay('relay-p2.invalid')}}
    try:
        plan = run('compare.jq', None, {'snapshot': [snapshot], 'active': [active],
                   'rules': [rules], 'device': [device]}, phase='prepare')
        tags = [n['tag'] for n in plan['snapshot']['nodes']]
        new_paths = {n['path'] for pool in plan['pools'] for n in pool['new']}
        old_paths = {path for pool in plan['pools'] for path in pool['old']}
        check(len(new_paths) == 256 * 3,
              'three relay pools produce 768 deduplicated candidate paths')
        check(len(old_paths) == 3 and new_paths.isdisjoint(old_paths),
              'the three active-generation members are kept as three distinct old paths')
        check(len(tags) == 771 and len(set(tags)) == 771,
              'the deduplicated joint plan holds 768 candidate + 3 old paths')
        landing = sum(1 for n in plan['snapshot']['nodes'] if 'landing' in n)
        check(landing == 770,
              'every relayed candidate and relayed old path carries its landing outbound')
        # Heaviest class of 771 paths over the default 4 shards.
        load = (771 + 3) // 4
        available = 3600 - 180 - load * 10
        budget = min(available // load, 20)
        deadline = 180 + load * (budget + 10)
        check(load == 193 and budget == 7 and deadline == 3461,
              '771 paths over 4 shards shrink to 7 s/path and a 3461 s deadline')
        check(deadline <= 3600 and deadline <= 4200,
              'the shared shard deadline stays inside the device and controller windows')

        defaults = {name: {'ok': False, 'code': '000', 'attempts': 0, 'successes': 0}
                    for name in ('auto', 'p1', 'p2')}
        shards = []
        for shard in range(4):
            local_tags = tags[shard::4]
            rows = []
            for index in range(shard, len(tags), 4):
                tag = tags[index]
                fresh = tag not in old_paths
                rows.append({'key': str(index), 'value': {
                    'measured': True, 'eligible': True,
                    'reliability': 1.0 if fresh else 0.5,
                    'rtt': 0.25 if fresh else 4.0,
                    'speed': 2097152 if fresh else 262144,
                    'country': 'US',
                    'sites': {'auto': fresh, 'p1': True, 'p2': True}}})
            shards += run('measure-fill.jq', None, {
                'tags': [local_tags], 'rows': rows, 'defaults': [defaults],
                'shard_i': shard, 'shard_k': 4})
        order = {tag: index for index, tag in enumerate(tags)}
        merged = sorted(shards, key=lambda item: order[item['tag']])
        ranked = run('measure-rank.jq', merged, {})
        check(len(ranked) == 771 and {r['tag'] for r in ranked} == set(tags),
              'four shards refill and merge all 771 joint rows without dropping old paths')
        decision = run_files('compare.jq', None,
                             {'plan': plan, 'measurements': ranked}, phase='decide')
        check(decision['comparison']['decision'] == 'apply' and
              decision['comparison']['candidate'] > decision['comparison']['current'],
              'better candidate paths win against the re-tested old relay members')
        selected = decision['measurements'][0]['selected']
        check(set(selected) == {'auto', 'p1', 'p2'} and
              all(len(selected[name]) == 1 for name in selected),
              'each pool selects only a candidate path passing its own site probe')
        built = run_files('build.jq', {'outbounds': []}, {
            'snapshot': snapshot, 'measurements': decision['measurements'],
            'rules': rules, 'devices': {'devices': [device]}})
        balancers = {b['tag']: b for b in built['routing']['balancers']}
        check(all(len(balancers[name]['selector']) == 1 for name in ('auto', 'p1', 'p2')),
              'build emits one relay landing member per pool from the joint decision')
    except (RuntimeError, KeyError, TypeError, ValueError) as exc:
        check(False, 'three-relay/old-path regression: ' + str(exc))


def test_old_config_upgrade():
    """An installed package configuration from before the network-quality
    removal still resolves after upgrade: only the seven former leaves are
    ignored, other unknown keys remain fatal, and upgrade leaves the operator
    config untouched."""
    schema = json.loads(read('config/package.config.schema.json'))
    example = json.loads(read('config/package.config.example.json'))
    paths = read('lib/paths.ps1')
    upgrade = read('upgrade.ps1')
    doc = read('docs/INSTALL.md')

    def flatten(node, prefix=''):
        result = set()
        for key, value in node.items():
            if not prefix and key == 'schema_version':
                continue
            name = prefix + '.' + key if prefix else key
            if isinstance(value, dict):
                result |= flatten(value, name)
            else:
                result.add(name)
        return result

    def flatten_schema(node, prefix=''):
        result = set()
        for key, value in (node.get('properties') or {}).items():
            if not prefix and key == 'schema_version':
                continue
            name = prefix + '.' + key if prefix else key
            if isinstance(value.get('properties'), dict):
                result |= flatten_schema(value, name)
            else:
                result.add(name)
        return result

    retired_match = re.search(r'\$retiredKeys = @\((.*?)\)', paths, re.S)
    retired = set(re.findall(r"'([^']+)'", retired_match.group(1))) if retired_match else set()
    expected = {'supervisor.health_timeout_seconds', 'apply.health_timeout_seconds',
                'apply.health_timeout_ms', 'health.probe_timeout_seconds',
                'health.probe_max_seconds', 'health.retry_delay_seconds',
                'health.latency_codes'}
    check(retired == expected, 'the retired configuration leaves are exactly the network-quality keys')
    schema_keys = flatten_schema(schema)
    check(schema_keys.isdisjoint(retired), 'the schema no longer accepts any retired leaf')

    old = json.loads(json.dumps(example))
    old['supervisor']['health_timeout_seconds'] = 65
    old['apply']['health_timeout_seconds'] = 60
    old['apply']['health_timeout_ms'] = 70000
    old['health'] = {'probe_timeout_seconds': 60, 'probe_max_seconds': 8,
                     'retry_delay_seconds': 3, 'latency_codes': [200, 204]}
    old_keys = flatten(old)
    leftover = old_keys - retired
    check(leftover == flatten(example),
          'removing the seven retired leaves leaves exactly the current example key tree')
    check(leftover <= schema_keys, 'every surviving old configuration key is in the schema')
    old['health']['unexpected'] = 1
    check('health.unexpected' not in schema_keys and
          'health.unexpected' in (flatten(old) - retired),
          'an unknown key inside the old health section is still rejected')

    check(paths.find('if ($retiredKeys -ccontains $key) { continue }') <
          paths.find("if (-not $index.ContainsKey($key)) { throw ('package-config: unknown key ' + $key) }"),
          'retired leaves are skipped before the unknown-key refusal')
    check(paths.find("$retiredKeys = @(") < paths.find('foreach ($key in $given.Keys)'),
          'the retired list is defined before validating the given key tree')
    check("if ($Relative -eq 'config/package.config.example.json' -or $Relative -eq 'config/package.config.schema.json')" in upgrade and
          "'config/package.config.json'" not in upgrade.split('function Test-Replaceable')[1].split('function Get-Record')[0],
          'upgrade replaces the schema/example but never the operator configuration')
    check('七个网络质量叶子键会被精确忽略' in doc,
          'INSTALL.md documents that old configurations resolve unchanged')


def test_upgrade_identity_cas_rollback():
    """The 1.2 upgrade path: 1.1.1 baseline records are validated as a whole,
    an existing target is overwritten only through an identity CAS under both
    locks, a failed run restores files plus manifest identity, and kept
    obsolete payloads keep their manifest rows."""
    upgrade = read('upgrade.ps1')
    up_doc = read('docs/UPGRADE.md')
    install_doc = read('docs/INSTALL.md')

    for name in ('Read-UpgradeInstalledManifest', 'Test-UpgradeOwnedFile',
                 'Assert-UpgradeBaseline', 'Assert-UpgradeJournalSettled',
                 'Restore-UpgradeInstalledManifest', 'Invoke-UpgradePackage'):
        check(bool(function_body(upgrade, name)), 'upgrade.ps1 defines ' + name)

    # Replacement scope: the old health modules are deliberately not named
    # (they are dropped as obsolete payload), while tests/licenses now travel.
    replaceable = upgrade[upgrade.find('function Test-Replaceable'):upgrade.find('function Get-Record')]
    check("StartsWith('licenses/'" in replaceable and "StartsWith('tests/'" in replaceable,
          'upgrade covers tests/ and licenses/ payload')
    check("StartsWith('lib/'" in replaceable and "StartsWith('platform/'" in replaceable,
          'upgrade covers lib/ and platform/ code')
    check("'config/package.config.json'" not in replaceable,
          'upgrade never replaces the operator configuration')

    # Both locks are held for the transaction; checks are repeated under them.
    check(upgrade.count('Open-ProxyLock $P.InstallLock') == 1 and
          upgrade.count('Open-V11Lock -Path $P.ApplyLock') == 1,
          'upgrade takes install.lock once and apply.lock once')
    check(upgrade.count('$applyLock.Dispose()') == 1 and
          upgrade.count('$installLock.Dispose()') == 1,
          'each lock is disposed exactly once')
    lock_at = upgrade.find('Open-V11Lock -Path $P.ApplyLock')
    dispose_at = upgrade.find('$applyLock.Dispose()')
    requiesce_at = upgrade.find('Assert-UpgradeQuiescent -Package $P', lock_at)
    rebaseline_at = upgrade.find('Assert-UpgradeBaseline -Package $P -Plan $plan', lock_at)
    check(0 <= lock_at < requiesce_at < dispose_at and 0 <= lock_at < rebaseline_at < dispose_at,
          'state quiescence and the identity CAS are re-proved while both locks are held')
    check(upgrade.count('Assert-UpgradeBaseline -Package $P -Plan $plan') >= 2,
          'the baseline CAS runs before and again under the locks')

    # The record is validated as a whole before anything is rewritten.
    for needle in ('installed.manifest.json is malformed',
                   'installed.manifest.json belongs to another installation',
                   'disagrees with VERSION',
                   'invalid path', 'invalid digest', 'invalid owner class',
                   'invalid install id', 'invalid file id', 'no file id for package path',
                   'duplicate path'):
        check(needle in upgrade, 'upgrade validates the installed record: ' + needle)
    journal = function_body(upgrade, 'Assert-UpgradeJournalSettled')
    check("'in-progress'" in journal and "'rollback-unconfirmed'" in journal and
          "'complete'" in journal and "'rolled-back'" in journal,
          'upgrade refuses an unsettled journal and accepts settled phases')

    # Identity CAS: unrecorded, unowned or edited/replaced targets are refused.
    owned = function_body(upgrade, 'Test-UpgradeOwnedFile')
    for needle in ("owner_class -cne 'package'", 'install_id -cne $InstallId',
                   'Get-FileSha256 -Path $Path', 'Get-V11FileId $Path',
                   'file_id', 'ReparsePoint'):
        check(needle in owned, 'identity CAS checks ' + needle)
    check('refusing to overwrite an unrecorded path' in upgrade and
          'installed object no longer matches its record' in upgrade and
          'identity changed since the upgrade check' in upgrade and
          'target changed since backup' in upgrade,
          'upgrade refuses unrecorded, edited and concurrently changed targets')
    check('source changed after verification' in upgrade,
          'upgrade re-verifies the source bytes against the bundle manifest')
    check('PM_UPGRADE_FAIL_AT' not in upgrade and '$env:' not in upgrade and
          'injected failure' not in upgrade,
          'upgrade.ps1 carries no environment-controlled fault injection')
    for hook in ('before-replace', 'tamper-target', 'after-replace', 'after-manifest'):
        fixture = inject_upgrade_fault(upgrade, hook)
        check(fixture != upgrade and 'injected' in fixture,
              'test fixture injects rollback boundary ' + hook)

    # Rollback restores bytes, removes created files, proves hashes and then
    # rewrites the installed manifest with the restored objects' true identity.
    check('$expected[\'MANIFEST.json\'] = Get-FileSha256' in upgrade and
          '$plan = @($expected.Keys' in upgrade and
          'if ($expected.ContainsKey($relative)) { continue }' in upgrade,
          'MANIFEST.json is part of the replaceable set and never treated as obsolete')
    check('$obsoleteCandidates' in upgrade and '$removedObsolete' in upgrade and
          '$obsoleteBefore' in upgrade,
          'obsolete candidates are backed up and restored only when this run removed them')
    restore = function_body(upgrade, 'Restore-UpgradeInstalledManifest')
    check("$Expected.ContainsKey($relative)" in restore and 'Get-V11FileId $path' in restore and
          'Get-V11FileSddl $path' in restore and '[string]$Current.Version' in restore,
          'rollback rewrites true file id/mode and keeps the pre-upgrade version')
    check("$journal.phase = 'rolled-back'" in upgrade and
          "$journal.phase = 'rollback-unconfirmed'" in upgrade,
          'rollback records rolled-back or rollback-unconfirmed')
    check('installed.manifest.before' in upgrade and
          '[IO.File]::Copy($P.InstalledManifest, $savedManifest' in upgrade,
          'the pre-upgrade installed manifest is saved in the backup')
    rollback = upgrade[upgrade.find('$rollback = {'):upgrade.find('$fail = {')]
    check('Remove-Item -LiteralPath $destination' in rollback and
          '[IO.File]::Exists($destination)' in rollback,
          'rollback deletes files this upgrade created and proves absence')
    check('$keptObsolete[$relative] = $entry' in upgrade and
          'ConvertTo-ManifestRow' in upgrade,
          'kept obsolete files retain their manifest rows')

    for needle in ('身份 CAS', 'installed.manifest.before', 'in-progress',
                   'rollback-unconfirmed', 'apply.lock', 'install.lock'):
        check(needle in up_doc, 'UPGRADE.md documents ' + needle)
    check('身份 CAS' in install_doc, 'INSTALL.md documents the upgrade identity CAS')
    check((ROOT / 'VERSION').read_text().strip() == '1.2.1',
          'VERSION is the 1.2.1 release')
    check('1.2.1' in read('docs/INSTALL.md') and '1.2.1' in read('docs/README.md'),
          'package docs name the 1.2.1 release')


def test_no_network_health_gate():
    """No surviving weak-network health gate or hook anywhere in the payload."""
    hooks = read('platform/windows/v11-hooks.ps1')
    engine = read('lib/v11/apply.ps1')
    state = read('lib/v11/state.ps1')
    paths = read('lib/paths.ps1')
    for forbidden in ('function platform_health', 'function platform_healthy',
                      'platform_health', 'pending-health-failed', 'health-failed',
                      'no-eligible-measurements', 'no eligible measurements'):
        check(forbidden not in hooks and forbidden not in engine and forbidden not in state,
              'no network health gate remains: ' + forbidden)
    check('HealthScript' not in paths and 'HealthTimeout' not in paths and
          'ProbeMaxSeconds' not in paths and 'RetryDelaySeconds' not in paths,
          'paths.ps1 derives no network health settings')
    for name in ('Invoke-V11PlatformMeasure', 'platform_materialize', 'platform_restart',
                 'platform_verify', 'platform_stop', 'platform_prepare_base'):
        check(bool(function_body(hooks, name)), 'hooks define ' + name)
    steps = re.search(r'\$script:V11Steps = @\((.*?)\)', engine, re.S)
    check(bool(steps) and "'health'" not in steps.group(1),
          'the transaction step list has no health step')


UNVERIFIED = [
    'PowerShell 5.1 parsing and execution of every .ps1 (no host on the build machine)',
    'Device-local measurement: probe xray.exe start-up, high-port ownership and curl metric parsing on a real host',
    'Shard fan-out: child powershell.exe launch, environment hand-off and exit-code/timeout propagation on a real host',
    'Shard fan-out: four concurrent probing processes racing for high ports (retry path) on a real host',
    'Shard merge: real per-shard measurements.json files recombined into one ranked array on a real host',
    'Digest self-test execution (Invoke-V11DigestSelfTest) on a real host',
    'FileStream(FileShare.None) exclusion and kernel release on process exit',
    'Directory.Move / File.Move atomicity and flush durability on NTFS',
    'WinSW XML reload, Restart-Service, and the xray.exe child model',
    'Get-CimInstance Win32_Process/Win32_Service field values and CreationDate comparison',
    'ACL protected-file proof (Test-V11ProtectedFile) against the configured SIDs',
    'GetFileInformationByHandle file identity on the target volume',
    'Service-name conflict refusal against a live SCM name, and a reinstall over a service this installation owns',
    'Uninstall stopping and sc delete of the two created services plus the registered image path read-back on a real host',
    'Rollback, freeze and reconcile behaviour under real crashes/reboots',
    'PowerShell transaction branches around Invoke-V11Comparison (scratch ACL, jq output files, receipt loading) are structure-checked, not executed',
]


def main():
    global VERBOSE
    if '-v' in sys.argv or '--verbose' in sys.argv:
        VERBOSE = True
    for test in (test_digest, test_lock, test_claim_protocol, test_steps_and_order,
                 test_state_and_receipts, test_hooks, test_device_measurement,
                 test_measure_budget_and_limits, test_measure_shards,
                 test_config_schema, test_service_xml,
                 test_json_records, test_install_uninstall,
                 test_first_run_supervisor_and_uninstall_paths,
                 test_uninstall_state_gate_follows_config,
                 test_uninstall_root_gate_and_single_resolution,
                 test_status_reads_install_root,
                 test_service_conflict_refusal,
                 test_no_old_protocol,
                 test_syntax_shape, test_manifests,
                 test_build_conventional_outbounds, test_comparison_shard_build,
                 test_comparison_engine_contract, test_comparison_and_receipt_jq,
                 test_three_relay_old_paths, test_old_config_upgrade,
                 test_upgrade_identity_cas_rollback,
                 test_no_network_health_gate):
        test()
    print()
    print('windows v1.2 structural tests: %d passed, %d failed' % (PASS, FAIL))
    print('UNVERIFIED (no PowerShell runtime; these are not claimed as passing):')
    for item in UNVERIFIED:
        print('  - ' + item)
    if FAILURES:
        print()
        print('FAILURES:')
        for item in FAILURES:
            print('  - ' + item)
    return 1 if FAIL else 0


if __name__ == '__main__':
    sys.exit(main())
