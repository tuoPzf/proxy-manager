# lib/v11/apply.ps1 - the Windows v1.1 device transaction engine (design v6
# 1.3/2.2/2.3/2.4, v7 items 1/2/3/4/9/10/11).
#
# One invocation handles at most one attempt. The caller (apply.ps1 or the
# supervisor) wraps Invoke-V11Apply in the single transaction lock
# (state\apply.lock); while that handle is open every other apply, reconcile,
# guard or uninstall is refused. The lock is the kernel's: closing the handle
# (process exit, crash) releases it, so there is no stale-lock path.
#
# Reconcile order (v7 item 1): pending/claim/claimed are settled by attempt
# first, and only then are applied x active x installed checked. The normal
# transient between "active replaced" and "applied written" therefore cannot be
# mistaken for corruption.
#
# Every terminal outcome is recorded before anything is dropped (v7 item 10):
# the receipt is create-once, the barrier covers the failure classes the
# contract names, and cleanup refuses to remove a claimed/work directory whose
# attempt has no durable terminal record.
#
# Exit codes: 0 applied/skipped/idle (a legacy applied-degraded record
#             reconciles on the same 0 path), 1 failed, 2 usage,
#             10 frozen/refused by reconcile, 75 lock busy, 76 lock unavailable,
#             78 state/receipt write failed, or an attempt's transaction could
#             not be proven cleared (Clear-V11TransactionOrFail throws and the
#             entry point maps that throw to 78).

$script:V11Steps = @('lock', 'reconcile', 'claim', 'work', 'verify', 'dedupe',
    'measure', 'generation', 'pending', 'activate', 'restart', 'verify-run',
    'commit', 'receipt', 'log', 'installed', 'cleanup')

$script:V11P = $null
$script:V11BundleDigest = ''
$script:V11LocalDigest = ''
$script:V11DeclaredBundleDigest = ''
$script:V11ClaimAttempt = ''
$script:V11ClaimDir = ''
$script:V11ClaimSnapshot = ''
$script:V11Stage = 'initialize'

function Get-V11EnginePackage {
    if ($null -eq $script:V11P) { throw 'apply-v11: package is not bound' }
    return $script:V11P
}

function Write-V11Note {
    param([string]$Key)
    $null = Add-V11Attention -State $script:V11P.State -Key $Key
}

function Set-V11Freeze {
    param([string]$Reason)
    $null = Write-V11Freeze -State $script:V11P.State -Reason $Reason
}

# Provider-backed kind of a path: 'absent', 'file', 'directory' or
# 'unverifiable'. "Absent" is believed only when the provider reports
# ObjectNotFound (typed exception or category). Access denied, a share
# violation or any other provider failure is 'unverifiable', never 'absent':
# a cleanup may not decide that an object is gone from a read it could not
# perform.
function Get-V11PathKind {
    param([string]$Path)
    $item = $null
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch [System.Management.Automation.ItemNotFoundException] {
        return 'absent'
    } catch {
        $category = 'undetermined'
        try { $category = [string]$_.CategoryInfo.Category } catch { $category = 'undetermined' }
        if ($category -eq 'ObjectNotFound') { return 'absent' }
        return 'unverifiable'
    }
    if ($null -eq $item) { return 'unverifiable' }
    if ($item.PSIsContainer) { return 'directory' }
    return 'file'
}

function Get-V11ClaimedIdentity {
    <#
      Snapshot/device a claimed bundle directory declares, or $null when the two
      files disagree or the result is not a well-formed identity. A claimed
      bundle always belongs to this device; a declared device must match.
    #>
    param([string]$Directory)
    $snapshot = ''
    $bundleSnapshot = ''
    $device = ''
    if (Test-V11PlainFile (Join-Path $Directory 'snapshot.json')) {
        try { $snapshot = [string](Read-V11JsonFile (Join-Path $Directory 'snapshot.json')).snapshot_id } catch { $snapshot = '' }
    }
    if (Test-V11PlainFile (Join-Path $Directory 'bundle.json')) {
        try {
            $bundle = Read-V11JsonFile (Join-Path $Directory 'bundle.json')
            $bundleSnapshot = [string]$bundle.snapshot_id
            $device = [string]$bundle.device_id
        } catch { return $null }
    }
    if ($snapshot -and $bundleSnapshot -and $snapshot -cne $bundleSnapshot) { return $null }
    if (-not $snapshot) { $snapshot = $bundleSnapshot }
    if (-not (Test-V11SnapshotId $snapshot)) { return $null }
    if ($device -and $device -cne $script:V11P.Device) { return $null }
    return [pscustomobject]@{ snapshot = $snapshot; device = $(if ($device) { $device } else { $script:V11P.Device }) }
}

function Test-V11ClaimedMatchesClaim {
    param([string]$Directory, [string]$Attempt)
    $claim = Get-V11ClaimEvidence -State $script:V11P.State -Attempt $Attempt
    if ($null -eq $claim) { return $false }
    if ($claim.device -cne $script:V11P.Device) { return $false }
    $record = Get-V11ClaimRecord $script:V11P.State
    if ($null -eq $record) { return $false }
    $recorded = [string]$record.dir
    $expectedBundle = Join-Path $script:V11P.Inbox ('bundle-' + $claim.snapshot + '-' + $Attempt)
    if (-not ([string]::Equals($recorded, $Directory, [StringComparison]::OrdinalIgnoreCase) -or
            [string]::Equals($recorded, $expectedBundle, [StringComparison]::OrdinalIgnoreCase))) { return $false }
    $identity = Get-V11ClaimedIdentity -Directory $Directory
    if ($null -eq $identity) { return $false }
    if ($identity.snapshot -cne $claim.snapshot) { return $false }
    if ($identity.device -cne $claim.device) { return $false }
    try { $digest = Get-V11BundleDigest -Directory $Directory -Device $script:V11P.Device -Engine $script:V11P.Version } catch { return $false }
    return ($digest -ceq $claim.bundle)
}

function Test-V11ClaimedMatchesCommitted {
    param([string]$Directory, [string]$Attempt)
    if ((Get-V11AppliedState $script:V11P.State) -ne 'ok') { return $false }
    $applied = Get-V11AppliedRecord $script:V11P.State
    if ([string]$applied.attempt -cne $Attempt) { return $false }
    $snapshot = [string]$applied.snapshot_id
    $device = [string]$applied.device_id
    $generation = [string]$applied.gen
    $bundle = [string]$applied.bundle_digest
    $local = [string]$applied.local_inputs_digest
    if (-not (Test-V11SnapshotId $snapshot) -or -not (Test-V11GenerationId $generation)) { return $false }
    if ($device -cne $script:V11P.Device) { return $false }
    $identity = Get-V11ClaimedIdentity -Directory $Directory
    if ($null -eq $identity) { return $false }
    if ($identity.snapshot -cne $snapshot -or $identity.device -cne $device) { return $false }
    try { $digest = Get-V11BundleDigest -Directory $Directory -Device $script:V11P.Device -Engine $script:V11P.Version } catch { return $false }
    if ($digest -cne $bundle) { return $false }
    if (-not (Test-V11GenerationExists $script:V11P.State $generation)) { return $false }
    if (-not (Test-V11GenerationMetaOk $script:V11P.State $generation $snapshot)) { return $false }
    try { $meta = Read-V11JsonFile (Get-V11GenerationMetaPath $script:V11P.State $generation) } catch { return $false }
    return (([string]$meta.bundle_digest -ceq $bundle) -and ([string]$meta.local_inputs_digest -ceq $local))
}

function Move-V11Quarantine {
    param([string]$Attempt, [string]$Reason, [string]$Source)
    $dest = Join-Path (Join-Path $script:V11P.State 'quarantine') $Attempt
    try {
        $destKind = Get-V11PathKind $dest
        if ($destKind -eq 'directory') { Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction Stop }
        elseif ($destKind -eq 'unverifiable') { throw 'quarantine-unverifiable' }
        elseif ($destKind -ne 'absent') { throw 'quarantine-blocked' }
        $null = [IO.Directory]::CreateDirectory($dest)
        if ($Source -and (Test-V11PlainDirectory $Source)) {
            try { [IO.Directory]::Move($Source, (Join-Path $dest 'bundle')) } catch { }
        }
        $text = "attempt=$Attempt`nreason=$Reason`nat=$(Get-V11Now)`n"
        $null = Write-V11TextAtomic -Path (Join-Path $dest 'reason') -Text $text -Acl $script:V11P.Acl
        Write-V11Note ('quarantine:' + $Attempt + ':' + $Reason)
        return $true
    } catch {
        Write-V11Note ('quarantine-failed:' + $Attempt)
        return $false
    }
}

# Run jq and publish its stdout as a protected state file. Any non-zero exit
# (including jq -e's false/null answer) is a comparison failure, never a
# partial result. The caller decides the error token.
function Write-V11ScoreFile {
    param([string]$Path, [string[]]$Arguments)
    $response = Invoke-ProxyCommand -Exe $script:V11P.Jq -ArgumentList $Arguments `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($response.Code -ne 0) { throw 'comparison-invalid' }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes([string]$response.Output)
    if (-not (Write-V11BytesAtomic -Path $Path -Bytes $bytes -Acl $script:V11P.Acl)) { throw 'comparison-write' }
}

function Invoke-V11Comparison {
    param([string]$Work, [string]$Out, [string]$Generation)
    # Private scratch under the transaction, never alter the verified bundle.
    $scratch = Join-Path $Work 'comparison'
    if ((Get-V11PathKind $scratch) -ne 'absent') { throw 'comparison-conflict' }
    try { New-ProtectedDirectory -Path $scratch -Acl $script:V11P.Acl }
    catch { throw 'comparison-scratch' }
    # The untouched published snapshot stays beside the private union plan:
    # the published document is validated on its own bytes and the plan that
    # is measured is derived from that copy, never from a rewritten one.
    $published = Join-Path $scratch 'published.json'
    foreach ($pair in @(
            @('snapshot.json', 'published.json'),
            @('devices.json', 'devices.json'),
            @('rules.json', 'rules.json'),
            @('run.json', 'run.json'))) {
        $source = Join-Path $Work $pair[0]
        $target = Join-Path $scratch $pair[1]
        try { $bytes = [IO.File]::ReadAllBytes($source) } catch { throw 'comparison-input' }
        if (-not (Write-V11BytesAtomic -Path $target -Bytes $bytes -Acl $script:V11P.Acl)) {
            throw 'comparison-input'
        }
    }
    $validator = Join-Path $script:V11P.JqDir 'validate-input.jq'
    if (-not (Test-V11PlainFile $validator)) { throw 'comparison-input' }
    $publishedCheck = Invoke-ProxyCommand -Exe $script:V11P.Jq `
        -ArgumentList @('-nc', '-L', $script:V11P.JqDir, '-L', $script:V11P.JqSchema,
            '--arg', 'kind', 'snapshot', '-f', $validator, $published) `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($publishedCheck.Code -ne 0 -or ([string]$publishedCheck.Output) -notmatch '"ok"\s*:\s*true') {
        throw 'comparison-input'
    }
    # Baseline: the active generation must still be the committed one. An
    # active pointer is only usable when applied.json names it and its meta
    # still hashes the config bytes; a first install has neither.
    $active = Join-Path $scratch 'active.json'
    if ($Generation) {
        if (-not (Test-V11GenerationId $Generation)) { throw 'comparison-baseline' }
        if ((Get-V11AppliedState $script:V11P.State) -ne 'ok') { throw 'comparison-baseline' }
        if ((Get-V11ActiveGeneration $script:V11P.State) -cne $Generation) { throw 'comparison-baseline' }
        $installed = Get-V11AppliedRecord $script:V11P.State
        if ([string]$installed.gen -cne $Generation) { throw 'comparison-baseline' }
        if (-not (Test-V11GenerationMetaOk $script:V11P.State $Generation ([string]$installed.snapshot_id))) {
            throw 'comparison-baseline'
        }
        $config = Join-Path (Get-V11GenerationDirectory $script:V11P.State $Generation) 'config.json'
        if (-not (Test-V11PlainFile $config)) { throw 'comparison-baseline' }
        try { $configBytes = [IO.File]::ReadAllBytes($config) } catch { throw 'comparison-baseline' }
        if (-not (Write-V11BytesAtomic -Path $active -Bytes $configBytes -Acl $script:V11P.Acl)) {
            throw 'comparison-baseline'
        }
    } else {
        if ((Get-V11AppliedState $script:V11P.State) -ne 'none') { throw 'comparison-baseline' }
        Write-V11ScoreFile $active @('-n', 'null')
    }
    $device = Join-Path $scratch 'device.json'
    Write-V11ScoreFile $device @('-ec', '--arg', 'id', $script:V11P.Device,
        '[.devices[] | select(.id == $id)] | select(length == 1) | .[0]', (Join-Path $scratch 'devices.json'))
    $engine = Join-Path $script:V11P.JqDir 'compare.jq'
    if (-not (Test-V11PlainFile $engine)) { throw 'comparison-invalid' }
    $plan = Join-Path $scratch 'plan.json'
    Write-V11ScoreFile $plan @('-nec', '--arg', 'phase', 'prepare',
        '--slurpfile', 'snapshot', $published, '--slurpfile', 'active', $active,
        '--slurpfile', 'rules', (Join-Path $scratch 'rules.json'),
        '--slurpfile', 'device', $device, '-f', $engine)
    $snapshot = Join-Path $scratch 'snapshot.json'
    $planShape = Invoke-ProxyCommand -Exe $script:V11P.Jq `
        -ArgumentList @('-e', '.snapshot | select(type == "object")', $plan) `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($planShape.Code -ne 0) { throw 'comparison-plan' }
    Write-V11ScoreFile $snapshot @('-ec', '.snapshot', $plan)
    $planCheck = Invoke-ProxyCommand -Exe $script:V11P.Jq `
        -ArgumentList @('-e', '--slurpfile', 'plan', $plan, '. == $plan[0].snapshot', $snapshot) `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($planCheck.Code -ne 0) { throw 'comparison-plan' }
    $rank = Join-Path $scratch 'joint.json'
    if ((Invoke-V11PlatformMeasure -Work $scratch -Out $rank) -ne 0) { throw 'comparison-measure' }
    if (-not (Test-V11PlainFile $rank)) { throw 'comparison-measure' }
    $rankCheck = Invoke-ProxyCommand -Exe $script:V11P.Jq `
        -ArgumentList @('-e', 'type == "array"', $rank) `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($rankCheck.Code -ne 0) { throw 'comparison-measure' }
    $decision = Join-Path $scratch 'decision.json'
    Write-V11ScoreFile $decision @('-nec', '--arg', 'phase', 'decide',
        '--slurpfile', 'plan', $plan, '--slurpfile', 'measurements', $rank, '-f', $engine)
    $decisionCheck = Invoke-ProxyCommand -Exe $script:V11P.Jq -ArgumentList @('-e', (
        '(.measurements|type)=="array" and ((.comparison|type)=="object") and ' +
        '((.comparison|keys)==["candidate","current","decision"]) and ' +
        '(.comparison.candidate|type)=="number" and ' +
        '.comparison.candidate >= 0 and .comparison.candidate <= 100 and ' +
        '(.comparison.current|type)=="number" and ' +
        '.comparison.current >= 0 and .comparison.current <= 100 and ' +
        '.comparison.decision == (if .comparison.candidate > .comparison.current ' +
        'then "apply" else "keep" end)'), $decision) `
        -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
    if ($decisionCheck.Code -ne 0) { throw 'comparison-invalid' }
    # The bounded comparison is persisted beside the attempt's work tree so a
    # recovery after a crash or reboot still writes it into the receipt.
    $comparisonPath = Join-Path $Work 'comparison.json'
    if ((Get-V11PathKind $comparisonPath) -ne 'absent') { throw 'comparison-conflict' }
    Write-V11ScoreFile $comparisonPath @('-c', '.comparison', $decision)
    $stored = $null
    try { $stored = Read-V11JsonFile $comparisonPath } catch { throw 'comparison-invalid' }
    if (-not (Test-V11Comparison $stored)) { throw 'comparison-invalid' }
    Write-V11ScoreFile $Out @('-c', '.measurements', $decision)
}

function Write-V11ReceiptAt {
    param([string]$Attempt, [string]$Snapshot, [string]$Result, [string]$ErrorCode, [string]$Generation, [string]$Stage,
        [string]$BundleDigest = $script:V11BundleDigest, [string]$LocalDigest = $script:V11LocalDigest,
        [string]$DeclaredBundleDigest = '')
    if ($ErrorCode -and $script:V11Errors -notcontains $ErrorCode) { $ErrorCode = 'unknown' }
    $code = Write-V11ReceiptRecord -Package $script:V11P -Attempt $Attempt -Snapshot $Snapshot `
        -Device $script:V11P.Device -Result $Result -ErrorToken $ErrorCode -Generation $Generation `
        -BundleDigest $BundleDigest -LocalDigest $LocalDigest -Stage $Stage `
        -DeclaredBundleDigest $DeclaredBundleDigest
    switch ($code) {
        0 { return 0 }
        3 {
            if (Test-V11ReceiptMatches -State $script:V11P.State -Attempt $Attempt -Device $script:V11P.Device `
                    -Snapshot $Snapshot -Generation $Generation -BundleDigest $BundleDigest `
                    -LocalDigest $LocalDigest -Result $Result -ErrorToken $ErrorCode) {
                Write-V11Note ('receipt-exists:' + $Attempt)
                return 0
            }
            Set-V11Freeze ('receipt-mismatch:' + $Attempt)
            [Console]::Error.WriteLine('apply-v11: receipt-mismatch:' + $Attempt)
            return 2
        }
        default {
            [Console]::Error.WriteLine('apply-v11: receipt-write-failed:' + $(if ($Stage) { $Stage } else { 'unknown' }))
            return 1
        }
    }
}

function Confirm-V11Barrier {
    param([string]$Attempt, [string]$Result, [string]$ErrorCode)
    if (-not (Write-V11Barrier -Package $script:V11P -Attempt $Attempt -Result $Result -ErrorToken $ErrorCode)) {
        [Console]::Error.WriteLine('apply-v11: barrier-write-failed:' + $Attempt)
        exit 78
    }
}

# 0 committed, 1 not committed / definitely absent, 2 undecidable.
function Test-V11CommitOfAttempt {
    param([string]$Attempt, [string]$Generation)
    switch (Get-V11AppliedState $script:V11P.State) {
        'none' { return 1 }
        'ok' { }
        default { return 2 }
    }
    $applied = Get-V11AppliedRecord $script:V11P.State
    if ($null -eq $applied) { return 2 }
    if ([string]$applied.attempt -cne $Attempt) { return 1 }
    if ([string]$applied.gen -cne $Generation) { return 1 }
    if (@('applied', 'applied-degraded') -notcontains [string]$applied.result) { return 1 }
    return 0
}

function Clear-V11Transaction {
    param([string]$Attempt)
    if ([string]::IsNullOrEmpty($Attempt)) { return $true }
    if (-not (Test-V11ReceiptExists $script:V11P.State $Attempt) -and -not (Test-V11Barrier $script:V11P.State $Attempt)) {
        Write-V11Note ('cleanup-unproven:' + $Attempt)
        return $false
    }
    # Every existence decision comes from Get-V11PathKind, which only calls a
    # path "absent" on ObjectNotFound. An unverifiable path (access denied, a
    # share violation, any provider error) may still hold the object, so the
    # device freezes and the cleanup answers $false instead of reporting a
    # transaction cleared on evidence that could not be read.
    $claimed = Join-Path $script:V11P.Inbox ('claimed-' + $Attempt)
    $claimedKind = Get-V11PathKind $claimed
    if ($claimedKind -eq 'unverifiable') {
        Set-V11Freeze ('cleanup-claimed-unverifiable:' + $Attempt)
        return $false
    }
    if ($claimedKind -ne 'absent') {
        if ($claimedKind -ne 'directory' -or -not (Test-V11PlainDirectory $claimed) -or
            -not (Test-V11ClaimedMatchesClaim -Directory $claimed -Attempt $Attempt)) {
            Set-V11Freeze ('cleanup-claimed-mismatch:' + $Attempt)
            return $false
        }
        try { Remove-V11Path -Path $claimed -Label 'claimed-cleanup' }
        catch { Set-V11Freeze ('cleanup-claimed-unremovable:' + $Attempt); return $false }
        if ((Get-V11PathKind $claimed) -ne 'absent') {
            Set-V11Freeze ('cleanup-claimed-unverifiable:' + $Attempt)
            return $false
        }
    }
    $pendingPath = Join-Path $script:V11P.State 'pending.json'
    $pendingKind = Get-V11PathKind $pendingPath
    if ($pendingKind -eq 'unverifiable') {
        Set-V11Freeze ('cleanup-pending-unverifiable:' + $Attempt)
        return $false
    }
    if ($pendingKind -ne 'absent') {
        if ($pendingKind -ne 'file') { Set-V11Freeze ('cleanup-pending-mismatch:' + $Attempt); return $false }
        $pending = Get-V11PendingRecord $script:V11P.State
        if ($null -ne $pending -and [string]$pending.attempt -ceq $Attempt) {
            try { Remove-V11Path -Path $pendingPath -Label 'pending-cleanup' }
            catch { Set-V11Freeze ('cleanup-pending-unremovable:' + $Attempt); return $false }
            if ((Get-V11PathKind $pendingPath) -ne 'absent') {
                Set-V11Freeze ('cleanup-pending-unverifiable:' + $Attempt)
                return $false
            }
        }
    }
    $claimPath = Join-Path $script:V11P.State 'claim.json'
    $claimKind = Get-V11PathKind $claimPath
    if ($claimKind -eq 'unverifiable') {
        Set-V11Freeze ('cleanup-claim-unverifiable:' + $Attempt)
        return $false
    }
    if ($claimKind -ne 'absent') {
        if ($claimKind -ne 'file') { Set-V11Freeze ('cleanup-claim-mismatch:' + $Attempt); return $false }
        $claim = Get-V11ClaimRecord $script:V11P.State
        if ($null -ne $claim -and [string]$claim.attempt -ceq $Attempt) {
            try { Remove-V11Path -Path $claimPath -Label 'claim-cleanup' }
            catch { Set-V11Freeze ('cleanup-claim-unremovable:' + $Attempt); return $false }
            if ((Get-V11PathKind $claimPath) -ne 'absent') {
                Set-V11Freeze ('cleanup-claim-unverifiable:' + $Attempt)
                return $false
            }
        }
    }
    $work = Join-Path $script:V11P.State ('work-' + $Attempt)
    $workKind = Get-V11PathKind $work
    if ($workKind -eq 'unverifiable') {
        Set-V11Freeze ('cleanup-work-unverifiable:' + $Attempt)
        return $false
    }
    if ($workKind -ne 'absent') {
        if ($workKind -ne 'directory' -or -not (Test-V11PlainDirectory $work)) {
            Set-V11Freeze ('cleanup-work-mismatch:' + $Attempt)
            return $false
        }
        try { Remove-V11Path -Path $work -Label 'work-cleanup' }
        catch { Set-V11Freeze ('cleanup-work-unremovable:' + $Attempt); return $false }
        if ((Get-V11PathKind $work) -ne 'absent') {
            Set-V11Freeze ('cleanup-work-unverifiable:' + $Attempt)
            return $false
        }
    }
    # The attempt-scoped measurement file is a probe artifact of this attempt,
    # never an input of any record: it goes with the rest once the terminal
    # record above is durable.
    $measurements = Join-Path $script:V11P.State ('measurements-' + $Attempt + '.json')
    $measurementsKind = Get-V11PathKind $measurements
    if ($measurementsKind -eq 'unverifiable') {
        Set-V11Freeze ('cleanup-measurements-unverifiable:' + $Attempt)
        return $false
    }
    if ($measurementsKind -ne 'absent') {
        if ($measurementsKind -ne 'file') { Set-V11Freeze ('cleanup-measurements-mismatch:' + $Attempt); return $false }
        try { Remove-V11Path -Path $measurements -Label 'measurements-cleanup' }
        catch { Set-V11Freeze ('cleanup-measurements-unremovable:' + $Attempt); return $false }
        if ((Get-V11PathKind $measurements) -ne 'absent') {
            Set-V11Freeze ('cleanup-measurements-unverifiable:' + $Attempt)
            return $false
        }
    }
    return $true
}

# Clear-V11Transaction answers $false when the attempt has no durable terminal
# record, or when a state object could not be proven gone. That answer must
# never be dropped: every cleanup call site goes through this wrapper, which
# reports its own token and throws, and the entry point (apply.ps1) maps a
# throw to the state-write exit code 78. A transaction whose leftovers are not
# provably removed is therefore a non-zero outcome, never a quiet success.
function Clear-V11TransactionOrFail {
    param([string]$Attempt)
    if (Clear-V11Transaction -Attempt $Attempt) { return }
    $token = $(if ([string]::IsNullOrEmpty($Attempt)) { 'unknown' } else { $Attempt })
    [Console]::Error.WriteLine('apply-v11: transaction-cleanup-failed:' + $token)
    throw ('apply-v11: transaction-cleanup-failed:' + $token)
}

function Complete-V11Committed {
    param([string]$Attempt, [string]$Generation)
    $applied = Get-V11AppliedRecord $script:V11P.State
    $snapshot = [string]$applied.snapshot_id
    $bundle = [string]$applied.bundle_digest
    $local = [string]$applied.local_inputs_digest
    $result = [string]$applied.result
    if (@('applied', 'applied-degraded') -notcontains $result) { $result = 'applied' }
    if (-not (Test-V11GenerationExists $script:V11P.State $Generation)) { Set-V11Freeze 'committed-generation-missing'; return 10 }
    if (-not (Test-V11GenerationMetaOk $script:V11P.State $Generation $snapshot)) { Set-V11Freeze 'committed-generation-corrupt'; return 10 }
    $directory = Get-V11GenerationDirectory $script:V11P.State $Generation
    if ((Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($directory)) -ne 0) {
        Set-V11Freeze 'committed-verify-failed'
        return 10
    }
    if ((Get-V11ActiveGeneration $script:V11P.State) -ne $Generation) {
        if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $Generation -Acl $script:V11P.Acl)) {
            Set-V11Freeze 'committed-active-restore'
            return 10
        }
    }
    if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $snapshot -Result $result -ErrorCode '' -Generation $Generation -Stage 'verified' -BundleDigest $bundle -LocalDigest $local) -ne 0) { exit 78 }
    Clear-V11TransactionOrFail -Attempt $Attempt
    return 0
}

# Resolve a generation after a switch: re-prove, then commit or roll back.
function Resolve-V11Running {
    param([string]$Attempt, [string]$GenerationOld, [string]$GenerationNew, [string]$Snapshot,
        [int]$Version, [string]$BundleDigest, [string]$LocalDigest)
    $directory = Get-V11GenerationDirectory $script:V11P.State $GenerationNew

    switch (Test-V11CommitOfAttempt -Attempt $Attempt -Generation $GenerationNew) {
        0 { return (Complete-V11Committed -Attempt $Attempt -Generation $GenerationNew) }
        2 { Set-V11Freeze 'applied-undecidable'; return 10 }
    }

    if ((Get-V11ActiveGeneration $script:V11P.State) -ne $GenerationNew) {
        if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $GenerationNew -Acl $script:V11P.Acl)) {
            Set-V11Freeze 'pending-active-unrestorable'
            return 10
        }
    }
    if ((Invoke-V11Hook -Name 'platform_restart' -ArgumentList @($directory)) -eq 0 -and
        (Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($directory)) -eq 0) {
        $result = 'applied'
        if (-not (Write-V11AppliedRecord -State $script:V11P.State -Generation $GenerationNew -Attempt $Attempt `
                -Snapshot $Snapshot -Version $Version -BundleDigest $BundleDigest -LocalDigest $LocalDigest `
                -Device $script:V11P.Device -Result $result -Acl $script:V11P.Acl)) {
            Set-V11Freeze 'applied-write'
            return 10
        }
        if (-not (Test-V11InstalledOk $script:V11P.State)) {
            if (-not (Write-V11Installed -State $script:V11P.State -Generation $GenerationNew -Acl $script:V11P.Acl)) {
                Set-V11Freeze 'installed-write'
                return 10
            }
        }
        if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result $result -ErrorCode '' -Generation $GenerationNew -Stage 'verified' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
        Clear-V11TransactionOrFail -Attempt $Attempt
        return 0
    }

    if ($GenerationOld -ceq $GenerationNew) {
        if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result 'failed' -ErrorCode 'unknown' -Generation $GenerationNew -Stage 'switched' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $Attempt -Result 'failed' -ErrorCode 'unknown'
        Clear-V11TransactionOrFail -Attempt $Attempt
        return 0
    }
    if (Test-V11GenerationId $GenerationOld) {
        if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $GenerationOld -Acl $script:V11P.Acl)) {
            Set-V11Freeze 'rollback-switch'
            return 10
        }
        $oldDirectory = Get-V11GenerationDirectory $script:V11P.State $GenerationOld
        if ((Invoke-V11Hook -Name 'platform_restart' -ArgumentList @($oldDirectory)) -eq 0 -and
            (Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($oldDirectory)) -eq 0) {
            if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result 'failed' -ErrorCode 'rolled-back' -Generation $GenerationNew -Stage 'switched' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
            Confirm-V11Barrier -Attempt $Attempt -Result 'failed' -ErrorCode 'rolled-back'
            $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $GenerationNew
            $null = Move-V11Quarantine -Attempt $Attempt -Reason 'rolled-back' -Source (Join-Path $script:V11P.Inbox ('claimed-' + $Attempt))
            Clear-V11TransactionOrFail -Attempt $Attempt
            return 0
        }
        if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result 'failed' -ErrorCode 'rollback-unconfirmed' -Generation $GenerationNew -Stage 'switched' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $Attempt -Result 'failed' -ErrorCode 'rollback-unconfirmed'
        Set-V11Freeze 'rollback-unconfirmed'
        return 10
    }
    # First install: no old generation; stop and confirm the process is gone.
    if ((Invoke-V11Hook -Name 'platform_stop' -ArgumentList @($directory)) -eq 0) {
        if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result 'failed' -ErrorCode 'pre-commit' -Generation $GenerationNew -Stage 'switched' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $Attempt -Result 'failed' -ErrorCode 'pre-commit'
        if (-not (Clear-V11ActiveGeneration -State $script:V11P.State)) { Set-V11Freeze 'active-clear'; return 10 }
        $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $GenerationNew
        $null = Move-V11Quarantine -Attempt $Attempt -Reason 'pre-commit' -Source (Join-Path $script:V11P.Inbox ('claimed-' + $Attempt))
        Clear-V11TransactionOrFail -Attempt $Attempt
        return 0
    }
    if ((Write-V11ReceiptAt -Attempt $Attempt -Snapshot $Snapshot -Result 'failed' -ErrorCode 'unknown' -Generation $GenerationNew -Stage 'switched' -BundleDigest $BundleDigest -LocalDigest $LocalDigest) -ne 0) { exit 78 }
    Confirm-V11Barrier -Attempt $Attempt -Result 'failed' -ErrorCode 'unknown'
    Set-V11Freeze 'stop-unconfirmed'
    return 10
}

function Complete-V11FromReceipt {
    param([string]$Attempt, [string]$GenerationOld, [string]$GenerationNew)
    $path = Get-V11ReceiptPath $script:V11P.State $Attempt
    if (-not (Test-V11Receipt $path)) { return 1 }
    $receipt = Read-V11JsonFile $path
    $result = [string]$receipt.result
    $errorCode = if ($null -eq $receipt.error) { '' } else { [string]$receipt.error }
    $generation = if ($null -eq $receipt.gen) { '' } else { [string]$receipt.gen }
    switch ($result) {
        'applied' {
            switch (Test-V11CommitOfAttempt -Attempt $Attempt -Generation $generation) {
                0 { return (Complete-V11Committed -Attempt $Attempt -Generation $generation) }
                2 { Set-V11Freeze 'applied-undecidable'; return 10 }
            }
            Set-V11Freeze 'receipt-applied-without-commit'
            return 10
        }
        'applied-degraded' {
            switch (Test-V11CommitOfAttempt -Attempt $Attempt -Generation $generation) {
                0 { return (Complete-V11Committed -Attempt $Attempt -Generation $generation) }
                2 { Set-V11Freeze 'applied-undecidable'; return 10 }
            }
            Set-V11Freeze 'receipt-applied-without-commit'
            return 10
        }
        'failed' {
            switch ($errorCode) {
                'pre-commit' {
                    if ($generation -and (Get-V11ActiveGeneration $script:V11P.State) -eq $generation) {
                        if (-not (Clear-V11ActiveGeneration -State $script:V11P.State)) { Set-V11Freeze 'active-clear'; return 10 }
                    }
                    $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $generation
                    $null = Move-V11Quarantine -Attempt $Attempt -Reason 'pre-commit' -Source (Join-Path $script:V11P.Inbox ('claimed-' + $Attempt))
                    Clear-V11TransactionOrFail -Attempt $Attempt
                    return 0
                }
                'rolled-back' {
                    if (Test-V11GenerationId $GenerationOld) {
                        if ((Get-V11ActiveGeneration $script:V11P.State) -ne $GenerationOld) {
                            if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $GenerationOld -Acl $script:V11P.Acl)) {
                                Set-V11Freeze 'rollback-switch'
                                return 10
                            }
                        }
                        $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $GenerationNew
                        $null = Move-V11Quarantine -Attempt $Attempt -Reason 'rolled-back' -Source (Join-Path $script:V11P.Inbox ('claimed-' + $Attempt))
                        Clear-V11TransactionOrFail -Attempt $Attempt
                        return 0
                    }
                    Set-V11Freeze 'receipt-rolled-back-without-old'
                    return 10
                }
                default {
                    Set-V11Freeze ('receipt-terminal:' + $(if ($errorCode) { $errorCode } else { 'none' }))
                    return 10
                }
            }
        }
    }
    Set-V11Freeze ('receipt-terminal:' + $result)
    return 10
}

function Handle-V11Pending {
    $pendingPath = Join-Path $script:V11P.State 'pending.json'
    if (-not (Test-V11PlainFile $pendingPath)) { return 0 }
    if ((Get-V11AppliedState $script:V11P.State) -eq 'invalid') {
        Set-V11Freeze 'applied-undecidable'
        return 10
    }
    $pending = Get-V11PendingRecord $script:V11P.State
    if ($null -eq $pending) {
        Set-V11Freeze 'pending-corrupt'
        return 10
    }
    $attempt = [string]$pending.attempt
    $stage = [string]$pending.stage
    $generationOld = [string]$pending.gen_old
    $generationNew = [string]$pending.gen_new
    $snapshot = [string]$pending.snapshot_id
    $version = [int]$pending.version
    $bundle = [string]$pending.bundle_digest
    $local = [string]$pending.local_inputs_digest
    $device = [string]$pending.device_id
    $valid = (Test-V11AttemptId $attempt) -and (Test-V11GenerationId $generationNew) -and
        (Test-V11SnapshotId $snapshot) -and ($device -ceq $script:V11P.Device) -and
        (Test-V11DigestValue $bundle) -and (Test-V11DigestValue $local) -and
        (-not $generationOld -or (Test-V11GenerationId $generationOld))
    if (-not $valid) {
        if (Test-V11AttemptId $attempt) {
            $fallbackSnapshot = if (Test-V11SnapshotId $snapshot) { $snapshot } else { 'v0-000000000000' }
            if ((Write-V11ReceiptAt -Attempt $attempt -Snapshot $fallbackSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'pending' -BundleDigest '' -LocalDigest '') -ne 0) { exit 78 }
        } else {
            Write-V11Note ('pending-invalid-attempt:' + $(if ($attempt) { $attempt } else { 'none' }))
        }
        Set-V11Freeze 'pending-corrupt'
        return 10
    }
    $claim = Get-V11ClaimEvidence -State $script:V11P.State -Attempt $attempt
    if ($null -eq $claim) {
        Set-V11Freeze ('pending-claim-missing:' + $attempt)
        return 10
    }
    if ($claim.snapshot -cne $snapshot -or $claim.device -cne $device -or $claim.gen -cne $generationNew -or
        $claim.bundle -cne $bundle -or $claim.local -cne $local) {
        Set-V11Freeze ('pending-claim-mismatch:' + $attempt)
        return 10
    }
    $claimed = Join-Path $script:V11P.Inbox ('claimed-' + $attempt)
    $claimedKind = Get-V11PathKind $claimed
    if ($claimedKind -eq 'unverifiable') {
        Set-V11Freeze ('pending-claimed-undecidable:' + $attempt)
        return 10
    }
    if ($claimedKind -ne 'absent') {
        if ($claimedKind -ne 'directory' -or -not (Test-V11PlainDirectory $claimed) -or
            -not (Test-V11ClaimedMatchesClaim -Directory $claimed -Attempt $attempt)) {
            Set-V11Freeze ('pending-claimed-mismatch:' + $attempt)
            return 10
        }
    }
    $work = Join-Path $script:V11P.State ('work-' + $attempt)
    $workKind = Get-V11PathKind $work
    if ($workKind -eq 'unverifiable') {
        Set-V11Freeze ('pending-work-undecidable:' + $attempt)
        return 10
    }
    if ($workKind -ne 'absent') {
        if ($workKind -ne 'directory' -or -not (Test-V11PlainDirectory $work)) { Set-V11Freeze ('pending-work-mismatch:' + $attempt); return 10 }
        $identity = Get-V11ClaimedIdentity -Directory $work
        if ($null -eq $identity) { Set-V11Freeze ('pending-work-mismatch:' + $attempt); return 10 }
        try { $workDigest = Get-V11BundleDigest -Directory $work -Device $script:V11P.Device -Engine $script:V11P.Version }
        catch { Set-V11Freeze ('pending-work-mismatch:' + $attempt); return 10 }
        if ($identity.snapshot -cne $snapshot -or $identity.device -cne $device -or $workDigest -cne $bundle) {
            Set-V11Freeze ('pending-work-mismatch:' + $attempt)
            return 10
        }
    }
    if (Test-V11ReceiptExists $script:V11P.State $attempt) {
        if (-not (Test-V11ReceiptIdentity -State $script:V11P.State -Attempt $attempt -Device $device `
                -Snapshot $snapshot -Generation $generationNew -BundleDigest $bundle -LocalDigest $local)) {
            Set-V11Freeze ('receipt-pending-mismatch:' + $attempt)
            return 10
        }
        return (Complete-V11FromReceipt -Attempt $attempt -GenerationOld $generationOld -GenerationNew $generationNew)
    }
    $active = Get-V11ActiveGeneration $script:V11P.State
    switch ($stage) {
        'prepared' {
            if ($generationNew -ceq $active) {
                return (Resolve-V11Running -Attempt $attempt -GenerationOld $generationOld -GenerationNew $generationNew `
                    -Snapshot $snapshot -Version $version -BundleDigest $bundle -LocalDigest $local)
            }
            if ($active -ceq $generationOld -or ([string]::IsNullOrEmpty($active) -and [string]::IsNullOrEmpty($generationOld))) {
                if ((Write-V11ReceiptAt -Attempt $attempt -Snapshot $snapshot -Result 'failed' -ErrorCode 'pre-commit' -Generation $generationNew -Stage 'prepared' -BundleDigest $bundle -LocalDigest $local) -ne 0) { exit 78 }
                Confirm-V11Barrier -Attempt $attempt -Result 'failed' -ErrorCode 'pre-commit'
                $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $generationNew
                $null = Move-V11Quarantine -Attempt $attempt -Reason 'pre-commit' -Source $claimed
                Clear-V11TransactionOrFail -Attempt $attempt
                return 0
            }
            Set-V11Freeze 'pending-prepared-active-mismatch'
            return 10
        }
        'switched' {
            return (Resolve-V11Running -Attempt $attempt -GenerationOld $generationOld -GenerationNew $generationNew `
                -Snapshot $snapshot -Version $version -BundleDigest $bundle -LocalDigest $local)
        }
        'verified' {
            return (Resolve-V11Running -Attempt $attempt -GenerationOld $generationOld -GenerationNew $generationNew `
                -Snapshot $snapshot -Version $version -BundleDigest $bundle -LocalDigest $local)
        }
        default {
            Set-V11Freeze 'pending-stage-invalid'
            return 10
        }
    }
}

function Settle-V11Claimed {
    param([string]$Directory, [string]$Reason, [bool]$WriteBarrier = $true)
    $attempt = $Directory.Substring($Directory.LastIndexOf('claimed-') + 8)
    if (-not (Test-V11AttemptId $attempt)) {
        Write-V11Note ('claimed-invalid:' + (Split-Path $Directory -Leaf))
        return $true
    }
    if (Test-V11ReceiptExists $script:V11P.State $attempt) {
        $claim = Get-V11ClaimEvidence -State $script:V11P.State -Attempt $attempt
        if ($null -eq $claim) { Set-V11Freeze ('claimed-claim-undecidable:' + $attempt); return $false }
        if (-not (Test-V11ClaimedMatchesClaim -Directory $Directory -Attempt $attempt)) {
            Set-V11Freeze ('claimed-evidence-mismatch:' + $attempt)
            return $false
        }
        if (-not (Test-V11ReceiptIdentity -State $script:V11P.State -Attempt $attempt -Device $claim.device `
                -Snapshot $claim.snapshot -Generation $claim.gen -BundleDigest $claim.bundle -LocalDigest $claim.local)) {
            Set-V11Freeze ('claimed-receipt-mismatch:' + $attempt)
            return $false
        }
        Remove-V11Path -Path $Directory -Label 'claimed-cleanup'
        return $true
    }
    $snapshot = 'v0-000000000000'
    if (Test-V11PlainFile (Join-Path $Directory 'snapshot.json')) {
        try {
            $candidate = [string](Read-V11JsonFile (Join-Path $Directory 'snapshot.json')).snapshot_id
            if (Test-V11SnapshotId $candidate) { $snapshot = $candidate }
        } catch { }
    }
    if ((Write-V11ReceiptAt -Attempt $attempt -Snapshot $snapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'claimed' -BundleDigest '' -LocalDigest '') -ne 0) { exit 78 }
    if ($WriteBarrier) { Confirm-V11Barrier -Attempt $attempt -Result 'failed' -ErrorCode 'unknown' }
    $null = Move-V11Quarantine -Attempt $attempt -Reason $Reason -Source $Directory
    return $true
}

function Reconcile-V11Attempts {
    $pendingAttempt = ''
    $pending = Get-V11PendingRecord $script:V11P.State
    if ($null -ne $pending) { $pendingAttempt = [string]$pending.attempt }
    $claimAttempt = ''
    $claim = Get-V11ClaimRecord $script:V11P.State
    if ($null -ne $claim) { $claimAttempt = [string]$claim.attempt }

    $claimedDirectories = @(Get-ChildItem -LiteralPath $script:V11P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'claimed-*' } | Sort-Object -Property Name)
    $totalClaimed = $claimedDirectories.Count

    $appliedState = Get-V11AppliedState $script:V11P.State
    if ($appliedState -eq 'invalid') {
        Set-V11Freeze 'applied-undecidable'
        return $false
    }

    if ($pendingAttempt) {
        if ($claimAttempt -and $claimAttempt -cne $pendingAttempt) {
            Set-V11Freeze ('pending-claim-attempt-mismatch:' + $claimAttempt)
            return $false
        }
        if ((Handle-V11Pending) -ne 0) { return $false }
    }

    $appliedAttempt = ''
    $appliedGeneration = ''
    if ($appliedState -eq 'ok') {
        $record = Get-V11AppliedRecord $script:V11P.State
        $appliedAttempt = [string]$record.attempt
        $appliedGeneration = [string]$record.gen
    }

    foreach ($directory in $claimedDirectories) {
        if (-not (Test-V11PlainDirectory $directory.FullName)) { continue }
        $attempt = $directory.Name.Substring(8)
        if (-not (Test-V11AttemptId $attempt)) {
            Write-V11Note ('claimed-invalid:' + $directory.Name)
            continue
        }
        if ($appliedAttempt -and $attempt -ceq $appliedAttempt -and
            (Test-V11CommitOfAttempt -Attempt $attempt -Generation $appliedGeneration) -eq 0) {
            if (-not (Test-V11ClaimedMatchesCommitted -Directory $directory.FullName -Attempt $attempt)) {
                Set-V11Freeze ('committed-claimed-undecidable:' + $attempt)
                return $false
            }
            Write-V11Note ('committed-claimed-cleaned:' + $attempt)
            Remove-V11Path -Path $directory.FullName -Label 'claimed-cleanup'
            continue
        }
        if (Test-V11ReceiptExists $script:V11P.State $attempt) {
            $evidence = Get-V11ClaimEvidence -State $script:V11P.State -Attempt $attempt
            if ($null -eq $evidence) { Set-V11Freeze ('claimed-claim-undecidable:' + $attempt); return $false }
            if (-not (Test-V11ClaimedMatchesClaim -Directory $directory.FullName -Attempt $attempt)) {
                Set-V11Freeze ('claimed-receipt-mismatch:' + $attempt)
                return $false
            }
            if (-not (Test-V11ReceiptIdentity -State $script:V11P.State -Attempt $attempt -Device $evidence.device `
                    -Snapshot $evidence.snapshot -Generation $evidence.gen -BundleDigest $evidence.bundle -LocalDigest $evidence.local)) {
                Set-V11Freeze ('claimed-receipt-mismatch:' + $attempt)
                return $false
            }
            Remove-V11Path -Path $directory.FullName -Label 'claimed-cleanup'
        }
    }
    foreach ($directory in $claimedDirectories) {
        if (-not (Test-V11PlainDirectory $directory.FullName)) { continue }
        $attempt = $directory.Name.Substring(8)
        if (-not (Test-V11AttemptId $attempt)) { continue }
        if (Test-V11ReceiptExists $script:V11P.State $attempt) { continue }
        if ((Settle-V11Claimed -Directory $directory.FullName -Reason 'unclaimed-orphan') -eq $false) { return $false }
    }
    $claimPath = Join-Path $script:V11P.State 'claim.json'
    $claimKind = Get-V11PathKind $claimPath
    if ($claimKind -eq 'unverifiable') { Set-V11Freeze 'claim-undecidable'; return $false }
    if ($claimKind -eq 'file') {
        Remove-V11Path -Path $claimPath -Label 'claim-cleanup'
    } elseif ($claimKind -ne 'absent') {
        Set-V11Freeze 'claim-mismatch'
        return $false
    }

    foreach ($work in @(Get-ChildItem -LiteralPath $script:V11P.State -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'work-*' })) {
        if (-not (Test-V11PlainDirectory $work.FullName)) { continue }
        $attempt = $work.Name.Substring(5)
        if (-not (Test-V11AttemptId $attempt)) { continue }
        if ((Test-V11ReceiptExists $script:V11P.State $attempt) -or (Test-V11Barrier $script:V11P.State $attempt)) {
            Remove-V11Path -Path $work.FullName -Label 'work-cleanup'
        } else {
            Write-V11Note ('work-unproven:' + $attempt)
        }
    }

    # Uncommitted bundle directories (no bundle.json) are only noticed; they are
    # never claimed, quarantined or deleted.
    foreach ($bundle in @(Get-ChildItem -LiteralPath $script:V11P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'bundle-*' })) {
        if (-not (Test-V11PlainDirectory $bundle.FullName)) { continue }
        if (Test-V11PlainFile (Join-Path $bundle.FullName 'bundle.json')) { continue }
        Write-V11Note ('uncommitted:' + $bundle.Name)
    }

    if ($totalClaimed -gt 1) {
        Write-V11Note ('multiple-claimed-settled:' + $totalClaimed)
        [Console]::Error.WriteLine('apply-v11: multiple-claimed-settled')
        return $false
    }
    return $true
}

function Test-V11ReconcileGlobal {
    $freezeKind = Get-V11PathKind (Join-Path $script:V11P.State 'freeze')
    if ($freezeKind -ne 'absent') {
        # A freeze marker of either kind refuses; an unreadable state is
        # treated the same way (refuse, never run on a maybe-frozen device).
        [Console]::Error.WriteLine('apply-v11: frozen')
        return $false
    }
    $installedOk = Test-V11InstalledOk $script:V11P.State
    $appliedOk = Test-V11AppliedOk $script:V11P.State
    $appliedKind = Get-V11PathKind (Join-Path $script:V11P.State 'applied.json')
    if ($appliedKind -eq 'unverifiable') { Set-V11Freeze 'applied-undecidable'; return $false }
    if ($appliedKind -eq 'directory') { Set-V11Freeze 'applied-corrupt'; return $false }
    $appliedExists = ($appliedKind -eq 'file')
    $active = Get-V11ActiveGeneration $script:V11P.State

    if ($appliedExists) {
        if (-not $appliedOk) { Set-V11Freeze 'applied-corrupt'; return $false }
        $record = Get-V11AppliedRecord $script:V11P.State
        if ([string]$record.device_id -cne $script:V11P.Device) { Set-V11Freeze 'applied-device-mismatch'; return $false }
        if ([string]$record.version -notmatch '^[0-9]{1,9}$') { Set-V11Freeze 'applied-corrupt'; return $false }
    }
    $installedKind = Get-V11PathKind (Join-Path $script:V11P.State 'installed')
    if ($installedKind -eq 'unverifiable') { Set-V11Freeze 'installed-undecidable'; return $false }
    $installedExists = ($installedKind -ne 'absent')
    if ($installedExists -and -not $installedOk) { Set-V11Freeze 'installed-corrupt'; return $false }

    if ([string]::IsNullOrEmpty($active)) {
        if ($appliedExists) { Set-V11Freeze 'active-missing-applied-present'; return $false }
        if ($installedExists) { Set-V11Freeze 'active-missing-installed-present'; return $false }
        return $true
    }
    if (-not (Test-V11GenerationExists $script:V11P.State $active)) { Set-V11Freeze 'active-generation-missing'; return $false }
    $activeMeta = $null
    try { $activeMeta = Read-V11JsonFile (Get-V11GenerationMetaPath $script:V11P.State $active) } catch { Set-V11Freeze 'active-generation-corrupt'; return $false }
    if (-not (Test-V11GenerationMetaOk $script:V11P.State $active ([string]$activeMeta.snapshot_id))) {
        Set-V11Freeze 'active-generation-corrupt'
        return $false
    }

    if ($appliedExists) {
        $record = Get-V11AppliedRecord $script:V11P.State
        $generation = [string]$record.gen
        $snapshot = [string]$record.snapshot_id
        if (-not (Test-V11GenerationId $generation)) { Set-V11Freeze 'applied-corrupt'; return $false }
        if (-not (Test-V11GenerationExists $script:V11P.State $generation)) { Set-V11Freeze 'applied-generation-missing'; return $false }
        if (-not (Test-V11GenerationMetaOk $script:V11P.State $generation $snapshot)) { Set-V11Freeze 'applied-generation-mismatch'; return $false }
        if ($generation -ne $active) {
            $directory = Get-V11GenerationDirectory $script:V11P.State $generation
            if ((Invoke-V11Hook -Name 'platform_restart' -ArgumentList @($directory)) -eq 0 -and
                (Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($directory)) -eq 0) {
                if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $generation -Acl $script:V11P.Acl)) {
                    Set-V11Freeze 'active-write'
                    return $false
                }
                $active = $generation
            } else {
                Set-V11Freeze 'applied-active-mismatch'
                return $false
            }
        }
        if (-not $installedExists) {
            if ((Invoke-V11Hook -Name 'platform_verify' -ArgumentList @((Get-V11GenerationDirectory $script:V11P.State $active))) -eq 0) {
                if (-not (Write-V11Installed -State $script:V11P.State -Generation $active -Acl $script:V11P.Acl)) {
                    Set-V11Freeze 'installed-write'
                    return $false
                }
                $installedExists = $true
            } else {
                Set-V11Freeze 'installed-missing-verify-failed'
                return $false
            }
        }
    } elseif ($installedExists) {
        Set-V11Freeze 'applied-missing-with-active'
        return $false
    }

    if ($installedExists) {
        $installed = Get-V11Installed $script:V11P.State
        $installedGeneration = if ($null -eq $installed) { '' } else { [string]$installed.gen }
        if (-not (Test-V11GenerationId $installedGeneration) -or
            -not (Test-V11GenerationExists $script:V11P.State $installedGeneration)) {
            Set-V11Freeze 'installed-generation-missing'
            return $false
        }
    }
    $null = Rebuild-V11AttemptIndex -Package $script:V11P
    return $true
}

function Test-V11Space {
    param([long]$Need)
    try {
        $root = [IO.Path]::GetPathRoot($script:V11P.State)
        $drive = New-Object -TypeName System.IO.DriveInfo -ArgumentList $root
        return ($drive.AvailableFreeSpace -ge $Need)
    } catch { return $false }
}

# Owner of an attempt according to any immutable record: receipt, index, a
# not-yet-claimed bundle or a claimed directory. SELF is excluded.
function Get-V11AttemptOwner {
    param([string]$Attempt, [string]$Self)
    if (-not (Test-V11AttemptId $Attempt)) { return $null }
    if (Test-V11ReceiptExists $script:V11P.State $Attempt) {
        try {
            $receipt = Read-V11JsonFile (Get-V11ReceiptPath $script:V11P.State $Attempt)
            return [pscustomobject]@{ snapshot = [string]$receipt.snapshot_id; device = [string]$receipt.device_id }
        } catch {
            # An unreadable receipt for this attempt is not "no owner": refuse
            # the bundle by reporting a collision, the caller only skips it.
            return [pscustomobject]@{ snapshot = ''; device = '' }
        }
    }
    $row = Find-V11AttemptIndex -State $script:V11P.State -Attempt $Attempt
    if ($null -ne $row) { return [pscustomobject]@{ snapshot = $row.snapshot; device = $row.device } }
    $candidates = @()
    $candidates += @(Get-ChildItem -LiteralPath $script:V11P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like ('bundle-*-' + $Attempt) })
    $candidates += @(Get-ChildItem -LiteralPath $script:V11P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq ('claimed-' + $Attempt) })
    foreach ($candidate in $candidates) {
        if (-not (Test-V11PlainDirectory $candidate.FullName)) { continue }
        if ($Self -and [string]::Equals($candidate.FullName, $Self, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $snapshot = ''
        $device = ''
        if (Test-V11PlainFile (Join-Path $candidate.FullName 'bundle.json')) {
            try {
                $bundle = Read-V11JsonFile (Join-Path $candidate.FullName 'bundle.json')
                $snapshot = [string]$bundle.snapshot_id
                $device = [string]$bundle.device_id
            } catch { $snapshot = '' }
        }
        if (-not $snapshot -and (Test-V11PlainFile (Join-Path $candidate.FullName 'snapshot.json'))) {
            try { $snapshot = [string](Read-V11JsonFile (Join-Path $candidate.FullName 'snapshot.json')).snapshot_id } catch { $snapshot = '' }
        }
        if ($snapshot) { return [pscustomobject]@{ snapshot = $snapshot; device = $device } }
    }
    return $null
}

function Get-V11BundleList {
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($directory in @(Get-ChildItem -LiteralPath $script:V11P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'bundle-*' })) {
        if (-not (Test-V11PlainDirectory $directory.FullName)) { continue }
        if (-not (Test-V11PlainFile (Join-Path $directory.FullName 'bundle.json'))) { continue }
        $attempt = ''
        $snapshot = ''
        $device = ''
        try {
            $bundle = Read-V11JsonFile (Join-Path $directory.FullName 'bundle.json')
            $attempt = [string]$bundle.attempt_id
            $snapshot = [string]$bundle.snapshot_id
            $device = [string]$bundle.device_id
        } catch { continue }
        if (-not (Test-V11AttemptId $attempt)) { continue }
        if (-not (Test-V11SnapshotId $snapshot)) { continue }
        if ($device -cne $script:V11P.Device) { continue }
        $version = 0
        try { $version = [int](Read-V11JsonFile (Join-Path $directory.FullName 'snapshot.json')).version } catch { continue }
        if ($version -lt 0) { continue }
        $owner = Get-V11AttemptOwner -Attempt $attempt -Self $directory.FullName
        if ($null -ne $owner) {
            Write-V11Note ('attempt-collision-skipped:' + $attempt)
            continue
        }
        $items.Add([pscustomobject]@{
                Version = $version; Attempt = $attempt; Directory = $directory.FullName; Snapshot = $snapshot
            })
    }
    return $items
}

# 0 nothing to claim, 1 claimed, 2 claim record could not be written.
function Claim-V11Next {
    $items = @(Get-V11BundleList)
    if ($items.Count -eq 0) { return 0 }
    $pick = @($items | Sort-Object -Property @{ Expression = { $_.Version }; Descending = $true },
        @{ Expression = { $_.Attempt }; Descending = $true }) | Select-Object -First 1
    if ($null -eq $pick) { return 0 }
    $script:V11ClaimAttempt = [string]$pick.Attempt
    $script:V11ClaimSnapshot = [string]$pick.Snapshot
    $script:V11ClaimDir = [string]$pick.Directory
    if (-not (Write-V11ClaimRecord -Package $script:V11P -Attempt $script:V11ClaimAttempt `
            -Snapshot $script:V11ClaimSnapshot -Directory $script:V11ClaimDir)) { return 2 }
    $target = Join-Path $script:V11P.Inbox ('claimed-' + $script:V11ClaimAttempt)
    $targetKind = Get-V11PathKind $target
    if ($targetKind -ne 'absent') {
        # Something already occupies the claimed name (or could not be read):
        # drop this claim record and leave the bundle for a later reconcile.
        if ($targetKind -eq 'unverifiable') { Write-V11Note ('claim-target-undecidable:' + $script:V11ClaimAttempt) }
        Remove-V11Path -Path (Join-Path $script:V11P.State 'claim.json') -Label 'claim-cleanup'
        return 0
    }
    try {
        [IO.Directory]::Move($script:V11ClaimDir, $target)
    } catch {
        Remove-V11Path -Path (Join-Path $script:V11P.State 'claim.json') -Label 'claim-cleanup'
        return 0
    }
    $script:V11ClaimDir = $target
    return 1
}

function Test-V11WorkBundle {
    param([string]$Directory)
    foreach ($name in $script:V11BundleFiles) {
        if (-not (Test-V11PlainFile (Join-Path $Directory $name))) { return $false }
    }
    if (-not (Test-V11PlainFile (Join-Path $Directory 'bundle.json'))) { return $false }
    $bundle = $null
    try { $bundle = Read-V11JsonFile (Join-Path $Directory 'bundle.json') } catch { return $false }
    $declaredDigest = [string]$bundle.bundle_digest
    if (([string]$bundle.attempt_id -ceq $script:V11ClaimAttempt) -and
        ([string]$bundle.device_id -ceq $script:V11P.Device) -and
        ([string]$bundle.snapshot_id -ceq $script:V11ClaimSnapshot) -and
        (Test-V11DigestValue $declaredDigest)) {
        $script:V11DeclaredBundleDigest = $declaredDigest
    }
    $files = @($bundle.files)
    if ($files.Count -ne 4) { return $false }
    $names = @($files | ForEach-Object { [string]$_.name } | Sort-Object)
    if (($names -join '|') -ne 'devices.json|rules.json|run.json|snapshot.json') { return $false }
    if ([string]$bundle.attempt_id -cne $script:V11ClaimAttempt) { return $false }
    foreach ($entry in $files) {
        $name = [string]$entry.name
        if (@('snapshot.json', 'devices.json', 'rules.json', 'run.json') -notcontains $name) { return $false }
        $path = Join-Path $Directory $name
        if (-not (Test-V11PlainFile $path)) { return $false }
        try { $actual = Get-V11FileSha256Hex $path } catch { return $false }
        if ($actual -cne [string]$entry.sha256) { return $false }
        if ([string](Get-Item -LiteralPath $path -Force).Length -ne [string]$entry.size) { return $false }
    }
    if ([string]$bundle.device_id -cne $script:V11P.Device) { return $false }
    $snapshotId = [string]$bundle.snapshot_id
    $declared = ''
    try { $declared = [string](Read-V11JsonFile (Join-Path $Directory 'snapshot.json')).snapshot_id } catch { return $false }
    if ($snapshotId -cne $declared) { return $false }
    try { $digest = Get-V11BundleDigest -Directory $Directory -Device $script:V11P.Device -Engine $script:V11P.Version }
    catch { return $false }
    if ($digest -cne [string]$bundle.bundle_digest) { return $false }
    $script:V11BundleDigest = $digest
    # Schema/semantic validation of the three contracted documents. run.json is
    # the controller's delivery summary ({version,total_nodes,batches,
    # selected_nodes}), not a ranking: like the POSIX engine and
    # platform_materialize, it only has to be a delivered plain file (checked
    # above) and is never parsed here.
    $validator = Join-Path $script:V11P.JqDir 'validate-input.jq'
    if (Test-V11PlainFile $validator) {
        foreach ($kind in @('snapshot', 'devices', 'rules')) {
            $result = Invoke-ProxyCommand -Exe $script:V11P.Jq `
                -ArgumentList @('-nc', '-L', $script:V11P.JqDir, '-L', $script:V11P.JqSchema,
                '--arg', 'kind', $kind, '-f', $validator, (Join-Path $Directory ($kind + '.json'))) `
                -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
            if ($result.Code -ne 0) { return $false }
            if (([string]$result.Output) -notmatch '"ok"\s*:\s*true') { return $false }
        }
    }
    return $true
}

function Invoke-V11Hook {
    param([string]$Name, [object[]]$ArgumentList)
    $command = Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue
    if ($null -eq $command) { return 1 }
    try {
        $value = & $command @ArgumentList
        if ($null -eq $value) { return 0 }
        return [int]$value
    } catch {
        return 1
    }
}

function Set-V11GenerationRules {
    param([string]$Generation, [string]$RulesFile)
    $directory = Get-V11GenerationDirectory $script:V11P.State $Generation
    if (-not (Test-V11PlainDirectory $directory)) { return $false }
    $dest = Join-Path $directory 'rules.json'
    if (Test-V11PlainFile $dest) { return $true }
    if (-not (Test-V11PlainFile $RulesFile)) { return $false }
    try { $bytes = [IO.File]::ReadAllBytes($RulesFile) } catch { return $false }
    return (Write-V11BytesAtomic -Path $dest -Bytes $bytes -Acl $script:V11P.Acl)
}

function New-V11GenerationForAttempt {
    param([string]$Work, [string]$Generation)
    $existingDirectory = Get-V11GenerationDirectory $script:V11P.State $Generation
    $existingKind = Get-V11PathKind $existingDirectory
    if ($existingKind -eq 'unverifiable') { return $false }
    if ($existingKind -ne 'absent') {
        if ($existingKind -ne 'directory') { return $false }
        if (Test-V11GenerationExists $script:V11P.State $Generation) {
            $meta = Read-V11JsonFile (Get-V11GenerationMetaPath $script:V11P.State $Generation)
            if ([string]$meta.bundle_digest -ceq $script:V11BundleDigest -and
                [string]$meta.local_inputs_digest -ceq $script:V11LocalDigest) {
                return (Set-V11GenerationRules -Generation $Generation -RulesFile (Join-Path $Work 'rules.json'))
            }
        }
        return $false
    }
    $temporary = Join-Path $script:V11P.State ('.gen-config-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
        if ((Invoke-V11Hook -Name 'platform_materialize' -ArgumentList @($Work, (Join-Path $script:V11P.State 'base-config.json'), (Join-Path $script:V11P.State 'params'), $temporary)) -ne 0) {
            return $false
        }
        if (-not (Test-V11PlainFile $temporary)) { return $false }
        $ok = New-V11Generation -State $script:V11P.State -Generation $Generation -Attempt $script:V11ClaimAttempt `
            -Snapshot $script:V11ClaimSnapshot -BundleDigest $script:V11BundleDigest -LocalDigest $script:V11LocalDigest `
            -Device $script:V11P.Device -Engine $script:V11P.Version -Platform 'windows' -ConfigFile $temporary -Acl $script:V11P.Acl
        if (-not $ok) { return $false }
        if (-not (Set-V11GenerationRules -Generation $Generation -RulesFile (Join-Path $Work 'rules.json'))) {
            $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $Generation
            return $false
        }
        return $true
    } finally {
        # A leftover rendered config is a security and state defect: report it
        # and let the failure propagate (apply.ps1 maps it to a non-zero exit)
        # instead of deleting quietly. "Gone" is only believed when the provider
        # says ObjectNotFound; anything else is a failed cleanup.
        if (-not (Test-V11PathAbsent -Path $temporary -Label 'temp-config')) {
            try {
                Remove-Item -LiteralPath $temporary -Force -ErrorAction Stop
            } catch [System.Management.Automation.ItemNotFoundException] {
            } catch {
                [Console]::Error.WriteLine('apply-v11: temp-config-cleanup-failed: ' + $temporary +
                                          ': ' + [string]$_.Exception.Message)
                throw
            }
            if (-not (Test-V11PathAbsent -Path $temporary -Label 'temp-config')) {
                [Console]::Error.WriteLine('apply-v11: temp-config-cleanup-failed: ' + $temporary +
                                          ': still exists after deletion')
                throw ('apply-v11: temp-config-cleanup-failed: ' + $temporary)
            }
        }
    }
}

function Write-V11PendingCurrent {
    param([string]$Stage, [string]$GenerationOld, [string]$GenerationNew, [int]$Version)
    return (Write-V11PendingRecord -Package $script:V11P -Stage $Stage -GenerationOld $GenerationOld `
        -GenerationNew $GenerationNew -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot `
        -Version $Version -BundleDigest $script:V11BundleDigest -LocalDigest $script:V11LocalDigest)
}

function Stop-V11Transaction {
    param([string]$Reason)
    # The receipt keeps its fixed vocabulary (recovery branches read it), but
    # the step that actually failed must survive for the operator.
    Write-V11Note ('apply-fail:' + $Reason + ':' + $script:V11ClaimAttempt)
    if ($script:V11GenerationOld -ceq $script:V11GenerationNew) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation $script:V11GenerationNew -Stage $(if ($script:V11Stage) { $script:V11Stage } else { 'verify' })) -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'unknown'
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        [Console]::Error.WriteLine('apply-v11: failed:unknown')
        return 1
    }
    if (Test-V11GenerationId $script:V11GenerationOld) {
        if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $script:V11GenerationOld -Acl $script:V11P.Acl)) { exit 78 }
        $oldDirectory = Get-V11GenerationDirectory $script:V11P.State $script:V11GenerationOld
        if ((Invoke-V11Hook -Name 'platform_restart' -ArgumentList @($oldDirectory)) -eq 0 -and
            (Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($oldDirectory)) -eq 0) {
            if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'rolled-back' -Generation $script:V11GenerationNew -Stage 'rollback') -ne 0) { exit 78 }
            Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'rolled-back'
            $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $script:V11GenerationNew
            $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'rolled-back' -Source $script:V11ClaimDir
            Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
            [Console]::Error.WriteLine('apply-v11: failed:rolled-back')
            return 1
        }
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'rollback-unconfirmed' -Generation $script:V11GenerationNew -Stage 'rollback') -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'rollback-unconfirmed'
        Set-V11Freeze 'rollback-unconfirmed'
        [Console]::Error.WriteLine('apply-v11: failed:rollback-unconfirmed')
        return 1
    }
    if ((Invoke-V11Hook -Name 'platform_stop' -ArgumentList @((Get-V11GenerationDirectory $script:V11P.State $script:V11GenerationNew))) -eq 0) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'pre-commit' -Generation $script:V11GenerationNew -Stage 'stop') -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'pre-commit'
        $null = Clear-V11ActiveGeneration -State $script:V11P.State
        $null = Remove-V11GenerationIfInactive -State $script:V11P.State -Generation $script:V11GenerationNew
        $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'pre-commit' -Source $script:V11ClaimDir
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        [Console]::Error.WriteLine('apply-v11: failed:pre-commit')
        return 1
    }
    if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation $script:V11GenerationNew -Stage 'stop') -ne 0) { exit 78 }
    Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'unknown'
    Set-V11Freeze 'stop-unconfirmed'
    [Console]::Error.WriteLine('apply-v11: failed:unknown')
    return 1
}

function Invoke-V11ApplyTransaction {
    $script:V11BundleDigest = ''
    $script:V11LocalDigest = ''
    $script:V11DeclaredBundleDigest = ''
    $script:V11ClaimAttempt = ''
    $script:V11ClaimDir = ''
    $script:V11ClaimSnapshot = ''
    $script:V11Stage = 'reconcile'
    if (-not (Reconcile-V11Attempts)) { return 10 }
    if (-not (Test-V11ReconcileGlobal)) { return 10 }

    if (-not (Test-V11Space -Need 67108864)) {
        [Console]::Error.WriteLine('apply-v11: insufficient-space')
        return 78
    }

    # Private copies of base/params are not needed for reading (the digest reads
    # the files once, under the lock, and generation materialisation re-reads
    # the same bytes); the params file is device-owned and immutable.
    $basePath = Join-Path $script:V11P.State 'base-config.json'
    $paramsPath = Join-Path $script:V11P.State 'params'
    if (-not (Test-V11PlainFile $paramsPath)) {
        $bytes = New-V11ParamsBytes @{ platform = 'windows' }
        if (-not (Write-V11BytesAtomic -Path $paramsPath -Bytes $bytes -Acl $script:V11P.Acl)) {
            [Console]::Error.WriteLine('apply-v11: invalid-params')
            return 78
        }
    }
    $paramBytes = [IO.File]::ReadAllBytes($paramsPath)
    $paramError = Test-V11ParamsBytes -Bytes $paramBytes
    if ($null -ne $paramError) {
        [Console]::Error.WriteLine('apply-v11: invalid-params:' + $paramError)
        return 2
    }

    $script:V11Stage = 'claim'
    $claimCode = Claim-V11Next
    if ($claimCode -eq 0) {
        [Console]::Out.WriteLine('apply-v11: idle')
        return 0
    }
    if ($claimCode -ne 1) {
        [Console]::Error.WriteLine('apply-v11: state-write')
        return 78
    }

    $script:V11Stage = 'work'
    $work = Join-Path $script:V11P.State ('work-' + $script:V11ClaimAttempt)
    $workKind = Get-V11PathKind $work
    if ($workKind -eq 'unverifiable') { [Console]::Error.WriteLine('apply-v11: work-undecidable'); return 78 }
    if ($workKind -ne 'absent') { Remove-V11Path -Path $work -Label 'work-cleanup' }
    $null = [IO.Directory]::CreateDirectory($work)
    # Identity evidence for an invalid-bundle receipt: the manifest's declared
    # digest, accepted only when it names this attempt, device and snapshot.
    try {
        $declaredManifest = Read-V11JsonFile (Join-Path $script:V11ClaimDir 'bundle.json')
        if (([string]$declaredManifest.attempt_id -ceq $script:V11ClaimAttempt) -and
            ([string]$declaredManifest.device_id -ceq $script:V11P.Device) -and
            ([string]$declaredManifest.snapshot_id -ceq $script:V11ClaimSnapshot) -and
            (Test-V11DigestValue ([string]$declaredManifest.bundle_digest))) {
            $script:V11DeclaredBundleDigest = [string]$declaredManifest.bundle_digest
        }
    } catch { }
    try {
        foreach ($name in @($script:V11BundleFiles + @('bundle.json'))) {
            if (-not (Test-V11PlainFile (Join-Path $script:V11ClaimDir $name))) { throw 'invalid-bundle' }
            [IO.File]::Copy((Join-Path $script:V11ClaimDir $name), (Join-Path $work $name))
        }
    } catch {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'invalid-bundle' -Generation '' -Stage 'work' -DeclaredBundleDigest $script:V11DeclaredBundleDigest) -ne 0) { exit 78 }
        $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'invalid-bundle' -Source $script:V11ClaimDir
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        return 1
    }

    $script:V11Stage = 'verify'
    if (-not (Test-V11WorkBundle -Directory $work)) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'invalid-bundle' -Generation '' -Stage 'verify' -DeclaredBundleDigest $script:V11DeclaredBundleDigest) -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'invalid-bundle'
        $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'invalid-bundle' -Source $script:V11ClaimDir
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        return 1
    }

    # The first claimed bundle creates the device base from its own device
    # entry. An existing base is device-owned and is used verbatim.
    $script:V11Stage = 'generation'
    if (-not (Test-V11PlainFile $basePath)) {
        if ((Invoke-V11Hook -Name 'platform_prepare_base' -ArgumentList @($work, $basePath, $paramsPath)) -ne 0) {
            if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'generation') -ne 0) { exit 78 }
            Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'unknown'
            Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
            return 1
        }
    }
    if (-not (Test-V11PlainFile $basePath)) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'generation') -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'unknown'
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        return 1
    }

    $bytesEstimate = 0
    foreach ($name in @($script:V11BundleFiles + @('bundle.json'))) {
        try { $bytesEstimate += [int64](Get-Item -LiteralPath (Join-Path $work $name) -Force).Length } catch { }
    }
    if (-not (Test-V11Space -Need (($bytesEstimate * 3) + 67108864))) {
        [Console]::Error.WriteLine('apply-v11: insufficient-space')
        return 78
    }

    $script:V11Stage = 'dedupe'
    try {
        $raw = Get-V11BundleRaw32Digest -Directory $work -Device $script:V11P.Device -Engine $script:V11P.Version
        $script:V11LocalDigest = Get-V11LocalInputsDigest -Raw32 $raw -BaseFile $basePath -ParamsFile $paramsPath -Engine $script:V11P.Version
        $generation = Get-V11Generation -Raw32 $raw -BaseFile $basePath -ParamsFile $paramsPath -Engine $script:V11P.Version
    } catch {
        [Console]::Error.WriteLine('apply-v11: digest-failed')
        return 1
    }
    if (-not (Test-V11GenerationId $generation)) { [Console]::Error.WriteLine('apply-v11: digest-failed'); return 1 }
    $version = [int](Read-V11JsonFile (Join-Path $work 'snapshot.json')).version
    if ($version -lt 0) { [Console]::Error.WriteLine('apply-v11: invalid-snapshot'); return 1 }

    if (-not (Add-V11ClaimIdentity -Package $script:V11P -Attempt $script:V11ClaimAttempt `
            -Snapshot $script:V11ClaimSnapshot -Directory $script:V11ClaimDir -Generation $generation `
            -BundleDigest $script:V11BundleDigest -LocalDigest $script:V11LocalDigest)) {
        [Console]::Error.WriteLine('apply-v11: state-write')
        return 78
    }

    # Attempt identity is global: a receipt/index row for the same attempt that
    # names another device/snapshot refuses the bundle untouched.
    $owner = Get-V11AttemptOwner -Attempt $script:V11ClaimAttempt -Self $script:V11ClaimDir
    if ($null -ne $owner) {
        if ($owner.snapshot -cne $script:V11ClaimSnapshot -or $owner.device -cne $script:V11P.Device) {
            if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'attempt-collision' -Generation '' -Stage 'verify') -ne 0) { exit 78 }
            $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'attempt-collision' -Source $script:V11ClaimDir
            Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
            return 1
        }
    }

    if (Test-V11Barrier $script:V11P.State $script:V11ClaimAttempt) {
        $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'barrier' -Source $script:V11ClaimDir
        Write-V11Note ('barrier-blocked:' + $script:V11ClaimAttempt)
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        [Console]::Out.WriteLine('apply-v11: barrier')
        return 0
    }

    if ((Get-V11AppliedState $script:V11P.State) -ne 'none') {
        if ((Get-V11AppliedState $script:V11P.State) -ne 'ok') {
            Set-V11Freeze 'applied-undecidable'
            return 10
        }
        $applied = Get-V11AppliedRecord $script:V11P.State
        $appliedSnapshot = [string]$applied.snapshot_id
        $appliedVersion = [int]$applied.version
        $appliedBundle = [string]$applied.bundle_digest
        $appliedLocal = [string]$applied.local_inputs_digest
        $appliedResult = [string]$applied.result
        $appliedGeneration = [string]$applied.gen
        if ($appliedSnapshot -ceq $script:V11ClaimSnapshot) {
            if ($appliedBundle -cne $script:V11BundleDigest -or $appliedLocal -cne $script:V11LocalDigest) {
                if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'conflict' -Generation '' -Stage 'dedupe') -ne 0) { exit 78 }
                Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'conflict'
                $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'conflict' -Source $script:V11ClaimDir
                Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
                return 1
            }
            if ($appliedResult -in @('applied','applied-degraded')) {
                if ((Test-V11GenerationExists $script:V11P.State $appliedGeneration) -and
                    (Test-V11GenerationMetaOk $script:V11P.State $appliedGeneration $appliedSnapshot) -and
                    (Invoke-V11Hook -Name 'platform_verify' -ArgumentList @((Get-V11GenerationDirectory $script:V11P.State $appliedGeneration))) -eq 0) {
                    if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'skipped' -ErrorCode '' -Generation $appliedGeneration -Stage 'dedupe') -ne 0) { exit 78 }
                    Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
                    [Console]::Out.WriteLine('apply-v11: skipped')
                    return 0
                }
            }
        } else {
            $reason = $null
            if ($version -lt $appliedVersion) { $reason = 'version-regression' }
            elseif ($version -eq $appliedVersion) { $reason = 'conflict' }
            if ($reason) {
                if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode $reason -Generation '' -Stage 'dedupe') -ne 0) { exit 78 }
                Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode $reason
                $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason $reason -Source $script:V11ClaimDir
                Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
                return 1
            }
        }
    }

    # Device-local comparison (the POSIX platform_measure step): candidate
    # paths and the active generation's current paths are measured together in
    # one round on the verified WORK copy after dedupe (an identical, skipped
    # bundle never compares again) and before the generation, because its
    # outcome is the materialise input. Only a strictly higher candidate score
    # is applied; a tie or a weaker candidate keeps the running generation with
    # a skipped/score-not-higher receipt. Windows always compares: without the
    # hook, or with a failed or invalid comparison, the attempt is failed
    # before anything is generated and the running service is untouched.
    $script:V11Stage = 'measure'
    $measurements = Join-Path $script:V11P.State ('measurements-' + $script:V11ClaimAttempt + '.json')
    $measurementsKind = Get-V11PathKind $measurements
    if ($measurementsKind -eq 'unverifiable') { [Console]::Error.WriteLine('apply-v11: measurements-undecidable'); return 78 }
    if ($measurementsKind -ne 'absent') {
        Remove-V11Path -Path $measurements -Label 'measurements-cleanup'
    }
    $measureValid = $false
    $comparison = $null
    $baseline = ''
    if ($null -ne (Get-Command -Name 'Invoke-V11PlatformMeasure' -CommandType Function -ErrorAction SilentlyContinue)) {
        $baseline = Get-V11ActiveGeneration $script:V11P.State
        try {
            Invoke-V11Comparison -Work $work -Out $measurements -Generation $baseline
            $comparison = Get-V11ComparisonForAttempt -State $script:V11P.State -Attempt $script:V11ClaimAttempt
            if ($null -ne $comparison -and
                (Get-V11ActiveGeneration $script:V11P.State) -ceq $baseline -and
                ([string]$comparison.decision -eq 'apply' -or
                 ([string]$comparison.decision -eq 'keep' -and (Test-V11GenerationId $baseline)))) {
                $measureValid = $true
            }
        } catch { $measureValid = $false }
        if ($measureValid) {
            $measureValid = (Test-V11PlainFile $measurements)
            if ($measureValid) {
                $measureCheck = Invoke-ProxyCommand -Exe $script:V11P.Jq `
                    -ArgumentList @('-e', 'type == "array"', $measurements) `
                    -TimeoutMilliseconds $script:V11P.Apply.JqTimeoutMs
                $measureValid = ($measureCheck.Code -eq 0)
            }
        }
    }
    if (-not $measureValid) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'measure-failed' -Generation '' -Stage 'measure') -ne 0) { exit 78 }
        Confirm-V11Barrier -Attempt $script:V11ClaimAttempt -Result 'failed' -ErrorCode 'measure-failed'
        $null = Move-V11Quarantine -Attempt $script:V11ClaimAttempt -Reason 'measure-failed' -Source $script:V11ClaimDir
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        [Console]::Error.WriteLine('apply-v11: failed:measure-failed')
        return 1
    }

    $script:V11Stage = 'generation'
    if ([string]$comparison.decision -eq 'keep') {
        # The kept attempt never creates the candidate generation: rebind its
        # claim identity to the active generation as well, so the skipped
        # receipt and the claim agree on all six fields if the process dies
        # before cleanup and reconcile must prove the receipt describes it.
        if (-not (Add-V11ClaimIdentity -Package $script:V11P -Attempt $script:V11ClaimAttempt `
                -Snapshot $script:V11ClaimSnapshot -Directory $script:V11ClaimDir `
                -Generation $baseline -BundleDigest $script:V11BundleDigest -LocalDigest $script:V11LocalDigest)) {
            [Console]::Error.WriteLine('apply-v11: state-write')
            return 78
        }
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'skipped' -ErrorCode '' -Generation $baseline -Stage 'score-not-higher') -ne 0) { exit 78 }
        Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
        [Console]::Out.WriteLine('apply-v11: skipped:score-not-higher')
        return 0
    }
    $script:V11GenerationOld = $baseline
    $script:V11GenerationNew = $generation
    # The ranking reaches platform_materialize through the process environment,
    # the same channel the POSIX engine exports; the previous value is restored
    # so one attempt can never rank the next one.
    $previousMeasurements = $env:V11_MEASUREMENTS
    $env:V11_MEASUREMENTS = $measurements
    try {
        $generationOk = New-V11GenerationForAttempt -Work $work -Generation $generation
    } finally {
        if ($null -eq $previousMeasurements) {
            Remove-Item Env:\V11_MEASUREMENTS -ErrorAction SilentlyContinue
        } else {
            $env:V11_MEASUREMENTS = $previousMeasurements
        }
    }
    if (-not $generationOk) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'generation') -ne 0) { exit 78 }
        return 1
    }

    $script:V11Stage = 'pending'
    if (-not (Write-V11PendingCurrent -Stage 'prepared' -GenerationOld $script:V11GenerationOld -GenerationNew $generation -Version $version)) {
        if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result 'failed' -ErrorCode 'unknown' -Generation '' -Stage 'pending') -ne 0) { exit 78 }
        [Console]::Error.WriteLine('apply-v11: pending-write')
        return 78
    }

    $script:V11Stage = 'activate'
    if (-not (Set-V11ActiveGeneration -State $script:V11P.State -Generation $generation -Acl $script:V11P.Acl)) { return 78 }

    $directory = Get-V11GenerationDirectory $script:V11P.State $generation
    $script:V11Stage = 'restart'
    if ((Invoke-V11Hook -Name 'platform_restart' -ArgumentList @($directory)) -ne 0) {
        return (Stop-V11Transaction -Reason 'restart-failed')
    }
    $script:V11Stage = 'verify-run'
    if ((Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($directory)) -ne 0) {
        return (Stop-V11Transaction -Reason 'verify-failed')
    }
    $result = 'applied'

    $script:V11Stage = 'commit'
    if (-not (Write-V11PendingCurrent -Stage 'verified' -GenerationOld $script:V11GenerationOld -GenerationNew $generation -Version $version)) {
        [Console]::Error.WriteLine('apply-v11: pending-write')
        return 78
    }
    if (-not (Write-V11AppliedRecord -State $script:V11P.State -Generation $generation -Attempt $script:V11ClaimAttempt `
            -Snapshot $script:V11ClaimSnapshot -Version $version -BundleDigest $script:V11BundleDigest `
            -LocalDigest $script:V11LocalDigest -Device $script:V11P.Device -Result $result -Acl $script:V11P.Acl)) {
        [Console]::Error.WriteLine('apply-v11: applied-write')
        return 78
    }

    $script:V11Stage = 'receipt'
    if ((Write-V11ReceiptAt -Attempt $script:V11ClaimAttempt -Snapshot $script:V11ClaimSnapshot -Result $result -ErrorCode '' -Generation $generation -Stage 'verified') -ne 0) { exit 78 }
    $script:V11Stage = 'installed'
    if (-not (Test-V11InstalledOk $script:V11P.State)) {
        if (-not (Write-V11Installed -State $script:V11P.State -Generation $generation -Acl $script:V11P.Acl)) {
            [Console]::Error.WriteLine('apply-v11: installed-write')
            return 78
        }
    }
    $script:V11Stage = 'cleanup'
    Clear-V11TransactionOrFail -Attempt $script:V11ClaimAttempt
    [Console]::Out.WriteLine('apply-v11: ' + $result)
    return 0
}

function Invoke-V11Guard {
    $active = Get-V11ActiveGeneration $script:V11P.State
    if ([string]::IsNullOrEmpty($active)) { [Console]::Out.WriteLine('apply-v11: guard:no-active'); return 0 }
    $directory = Get-V11GenerationDirectory $script:V11P.State $active
    if ($null -ne (Get-Command -Name 'platform_guard' -CommandType Function -ErrorAction SilentlyContinue)) {
        $null = Invoke-V11Hook -Name 'platform_guard' -ArgumentList @($directory)
    }
    if ((Invoke-V11Hook -Name 'platform_verify' -ArgumentList @($directory)) -ne 0) { return 1 }
    [Console]::Out.WriteLine('apply-v11: guard:ok')
    return 0
}

# Entry point. The caller holds the transaction lock.
function Invoke-V11Apply {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [ValidateSet('apply', 'guard', 'reconcile', 'steps')][string]$Mode = 'apply'
    )
    $script:V11P = $Package
    $script:V11ApplyMode = $Mode
    if ($Mode -eq 'steps') { [Console]::Out.WriteLine(($script:V11Steps -join ' ')); return 0 }
    $statePath = Join-Path $Package.State 'freeze'
    if ((Get-V11PathKind $statePath) -ne 'absent') {
        # Present of either kind, or unreadable: a maybe-frozen device is
        # refused, never treated as running clean.
        [Console]::Error.WriteLine('apply-v11: frozen')
        [Console]::Out.WriteLine('apply-v11: frozen')
        return 10
    }
    if ($Mode -eq 'guard') {
        if (-not (Test-V11PlainDirectory $Package.State)) { return 0 }
        return (Invoke-V11Guard)
    }
    if (-not (Initialize-V11State -State $Package.State -Acl $Package.Acl)) {
        [Console]::Error.WriteLine('apply-v11: state-directory')
        return 1
    }
    if (-not (Test-V11PlainDirectory $Package.Inbox)) {
        [Console]::Error.WriteLine('apply-v11: insecure-inbox')
        return 1
    }
    if (-not (New-V11InstallId -State $Package.State -Acl $Package.Acl)) {
        [Console]::Error.WriteLine('apply-v11: state-directory')
        return 1
    }
    if ($Mode -eq 'reconcile') {
        if (-not (Reconcile-V11Attempts)) { return 10 }
        if (-not (Test-V11ReconcileGlobal)) { return 10 }
        [Console]::Out.WriteLine('apply-v11: reconcile:ok')
        return 0
    }
    return (Invoke-V11ApplyTransaction)
}
