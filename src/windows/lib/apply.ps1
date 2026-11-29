# lib/apply.ps1 - one transactional apply of a published inbox bundle.
#
# Invoked by lib/inbox.ps1 (through the supervisor service) with -Inbox naming a
# private copy of the bundle. Everything this script writes, and every timeout it
# uses, comes from config/package.config.json through lib/paths.ps1.
#
# Exit codes: 0 applied, applied-degraded, skipped or disabled; 75 apply lock
# busy or a transaction pending; 1 otherwise (state/receipts describe details).
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Device,
    [Parameter(Mandatory = $true)][string]$Inbox,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
. (Join-Path $PSScriptRoot 'jq-helper.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent) -RequireDevice
if ($P.Device -cne $Device) { throw 'device-id-mismatch' }

$pending = $P.Pending
$good = $P.LastGood
$lock = $null; $work = $null; $active = $false; $committed = $false
$stage = $null; $restore = $null; $candidateHash = $null
$phase = 'initialize'; $failed = $true; $exitCode = 1

function Input-Trace([string]$Step, [int]$Code, [string]$ErrorName = 'none') {
    if ($Step -notmatch '^[a-z0-9-]+$') { $Step = 'unknown' }
    if ($ErrorName -notmatch '^[a-z0-9-]+$') { $ErrorName = 'operation-failed' }
    [IO.File]::AppendAllText((Join-Path $P.State 'input-trace.log'), ("step=$Step exit=$Code error=$ErrorName`n"), (New-Object Text.UTF8Encoding($false)))
}
function Run-Hook([string]$Script, [string[]]$Parameters, [int]$Timeout) {
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $Parameters
    return (Invoke-ProxyCommand -Exe $P.PowerShell -ArgumentList $arguments -TimeoutMilliseconds $Timeout).Code
}
function Receipt([string]$Result, [string]$ErrorCode) {
    if ($DryRun) { return }
    Write-AtomicFile -Path (Join-Path $P.State 'last_result') -Text ($Result + "`n")
    Write-AtomicFile -Path (Join-Path $P.State 'last_error') -Text ($ErrorCode + "`n")
}
function Get-SampleTimeout {
    $timeout = [int]$P.Apply.SampleBaseMs
    try {
        $count = @((Get-Content -LiteralPath (Join-Path $work 'inbox\snapshot.json') -Raw -Encoding UTF8 | ConvertFrom-Json).nodes).Count
        if ($count -gt 0) {
            $timeout = [int][Math]::Min($P.Apply.SampleMaxMs, [Math]::Max($P.Apply.SampleBaseMs, $count * $P.Apply.SamplePerNodeMs))
        }
    } catch { $timeout = [int]$P.Apply.SampleBaseMs }
    return $timeout
}
try {
    $null = [IO.Directory]::CreateDirectory($P.State)
    $null = [IO.Directory]::CreateDirectory((Split-Path $P.Config -Parent))
    $phase = 'lock'
    $lock = Open-ProxyLock $P.ApplyLock
    if ($null -eq $lock) { $exitCode = 75; throw 'busy' }
    if (Test-Path -LiteralPath $pending) { throw 'pending-transaction' }
    $phase = 'input'
    Input-Trace 'input-start' 0
    $work = Join-Path $P.State ('.apply.' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work
    $inputs = Join-Path $work 'inbox'; $null = New-Item -ItemType Directory -Path $inputs
    foreach ($kind in @('snapshot', 'devices', 'rules')) {
        Input-Trace ("$kind-start") 0
        $source = Join-Path $Inbox ($kind + '.json')
        $item = Get-Item -LiteralPath $source -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('invalid-' + $kind) }
        $destination = Join-Path $inputs ($kind + '.json')
        [IO.File]::Copy($source, $destination)
        $validation = Invoke-Jq -Filter (Join-Path $P.JqDir 'validate-input.jq') -InputFile $destination -Args @{ kind = $kind } -AllowFailure
        if ($validation.Code -ne 0 -or -not (ConvertFrom-Json -InputObject $validation.Output).ok) { throw ('invalid-' + $kind) }
        Input-Trace ("$kind-validated") 0
    }
    $snapshot = Join-Path $inputs 'snapshot.json'; $rules = Join-Path $inputs 'rules.json'; $devices = Join-Path $inputs 'devices.json'
    $entry = Join-Path $work 'entry.json'
    Write-AtomicFile -Path $entry -Text (Invoke-Jq -Expression '[.devices[] | select(.id==$id and .platform=="windows")]|select(length==1)|.[0]' -InputFile $devices -Args @{ id = $Device })
    Input-Trace 'device-selected' 0
    $dev = Get-Content -LiteralPath $entry -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($dev.enabled -eq $false) { Receipt 'disabled' ''; Write-Output 'apply: disabled'; $failed = $false; exit 0 }
    if (-not $DryRun -and ($dev.paths.config -cne $P.Config -or $dev.paths.state -cne $P.State)) { throw 'device-path-mismatch' }
    $resolved = $entry
    foreach ($part in @('owner_rules', 'inbounds', 'dns')) {
        $value = $dev.$part
        if ($value -is [System.Management.Automation.PSCustomObject] -and $value.ref) {
            $reference = [string]$value.ref
            if ($reference -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\.json$' -or $reference.Contains('..')) { throw 'invalid-device-ref' }
            try {
                $item = Get-Item -LiteralPath (Join-Path $Inbox $reference) -Force
                if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'invalid-device-ref' }
                $referencePath = Join-Path $inputs $reference
                if (-not [IO.File]::Exists($referencePath)) { [IO.File]::Copy($item.FullName, $referencePath) }
                $next = Join-Path $work ($part + '.json')
                Write-AtomicFile -Path $next -Text (Invoke-Jq -Expression 'if ($fragment|length)==1 then .[$key]=$fragment[0] else error("fragment") end' -InputFile $resolved -Slurp @{ fragment = $referencePath } -Args @{ key = $part })
                $resolved = $next
            } catch { throw 'device-ref-resolution-failed' }
        }
    }
    $rulesHash = (Get-CanonicalHash -InputFile $rules).Substring(0, 12)
    $deviceHash = (Get-CanonicalHash -InputFile $resolved).Substring(0, 12)
    Input-Trace 'hashes-computed' 0
    $tuple = Join-Path $work 'tuple.json'
    Write-AtomicFile -Path $tuple -Text (Invoke-Jq -Expression '{snapshot_id,rules_hash:$r,device_entry_hash:$d}' -InputFile $snapshot -Args @{ r = $rulesHash; d = $deviceHash })
    $inputId = (Get-CanonicalHash -InputFile $tuple).Substring(0, 12)
    $old = Join-Path $work 'old.json'
    if (Test-Path -LiteralPath $P.Applied -PathType Leaf) {
        [IO.File]::Copy($P.Applied, $old)
        $null = Invoke-Jq -Expression 'objects | select(.device_id==$id and ((.applied_version==null and .applied_snapshot_id==null and .applied_content_hash==null and .applied_inputs_id==null) or ((.applied_version|type)=="number" and (.applied_version|floor)==.applied_version and (.applied_content_hash|test("^[0-9a-f]{12}$")) and (.applied_inputs_id|test("^[0-9a-f]{12}$")) and .applied_snapshot_id==("v"+(.applied_version|tostring)+"-"+.applied_content_hash) and (.managed|type)=="object")))' -InputFile $old -Args @{ id = $Device }
    } else {
        Write-AtomicFile -Path $old -Text ('{"device_id":' + ($Device | ConvertTo-Json -Compress) + ',"applied_version":null,"applied_snapshot_id":null,"applied_content_hash":null,"applied_inputs_id":null}')
    }
    $decision = (Invoke-Jq -Expression '$s[0] as $n | if .applied_version==null or $n.version>.applied_version then "apply" elif $n.version<.applied_version then "rollback-detected" elif $n.content_hash!=.applied_content_hash then "snapshot-version-conflict" elif $id==.applied_inputs_id then "skip" else "apply" end' -InputFile $old -Slurp @{ s = $snapshot } -Args @{ id = $inputId }) | ConvertFrom-Json
    Input-Trace 'decision-computed' 0
    if ($decision -eq 'skip') { Receipt 'skipped' ''; Write-Output 'apply: skipped'; $failed = $false; exit 0 }
    if ($decision -ne 'apply') { throw $decision }
    $phase = 'base-config'
    $base = Join-Path $work 'base.json'
    $newBase = -not [IO.File]::Exists($P.Config)
    if ($newBase) {
        Write-AtomicFile -Path $base -Text (Invoke-Jq -Expression '{log:{loglevel:$level},dns:{servers:(.dns.servers // []),hosts:(.dns.hosts // {})},inbounds:(.inbounds // []),outbounds:[],routing:{rules:[]}}' -InputFile $resolved -Args @{ level = $P.LogLevel })
    } else {
        [IO.File]::Copy($P.Config, $base)
    }
    $baseHash = Get-FileSha256 -Path $base
    if (-not $newBase -and (Get-FileSha256 -Path $P.Config) -cne $baseHash) { throw 'base-config-changed' }
    $phase = 'sample'
    if ((Run-Hook $P.SampleScript @('-Inbox', $inputs, '-Device', $Device, '-Out', $work, '-Work', $work) (Get-SampleTimeout)) -ne 0) { throw 'sample-failed' }
    $phase = 'build'
    $rank = Join-Path $work 'rank.json'
    Write-AtomicFile -Path $rank -Text (Invoke-Jq -Filter (Join-Path $P.JqDir 'score.jq') -InputFile (Join-Path $work 'measurements.json'))
    $owned = Join-Path $work 'owned.json'; Write-AtomicFile -Path $owned -Text (Invoke-Jq -Expression '.managed // {}' -InputFile $old)
    $selected = Join-Path $work 'devices.json'; Write-AtomicFile -Path $selected -Text (Invoke-Jq -Expression '.devices=$selected' -InputFile $devices -Slurp @{ selected = $resolved })
    $bundle = Join-Path $work 'bundle.json'
    Write-AtomicFile -Path $bundle -Text (Invoke-Jq -Filter (Join-Path $P.JqDir 'build.jq') -InputFile $base -Slurp @{ snapshot = $snapshot; rules = $rules; devices = $selected; measurements = $rank; owned = $owned } -Args @{ emit = 'bundle' })
    $candidate = Join-Path $work 'candidate.json'; Write-AtomicFile -Path $candidate -Text (Invoke-Jq -Expression '.config' -InputFile $bundle)
    $phase = 'candidate-test'
    if ((Invoke-ProxyCommand -Exe $P.Xray -ArgumentList @('run', '-test', '-config', $candidate) -TimeoutMilliseconds $P.Apply.XrayTestTimeoutMs).Code -ne 0) { throw 'xray-test-failed' }
    if ($DryRun) { Write-Output ('apply: candidate ' + $candidate); Write-Output 'apply: dry-run-passed'; $failed = $false; exit 0 }
    $phase = 'commit-prepare'
    if ($newBase) {
        $stage = Join-Path (Split-Path $P.Config -Parent) ('.base.' + [guid]::NewGuid().ToString('N'))
        [IO.File]::Copy($base, $stage)
        [IO.File]::Move($stage, $P.Config); $stage = $null
    }
    $candidateHash = Get-FileSha256 -Path $candidate
    if ((Get-FileSha256 -Path $P.Config) -cne $baseHash) { throw 'base-config-changed' }
    $configDir = Split-Path $P.Config -Parent
    $stage = Join-Path $configDir ('.candidate.' + [guid]::NewGuid().ToString('N'))
    $restore = Join-Path $configDir ('.restore.' + [guid]::NewGuid().ToString('N'))
    [IO.File]::Copy($candidate, $stage); [IO.File]::Copy($base, $restore)
    $goodStage = Join-Path $P.State ('.good.' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::Copy($base, $goodStage)
        if ([IO.File]::Exists($good)) { [IO.File]::Replace($goodStage, $good, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($goodStage, $good) }
    } finally { if ([IO.File]::Exists($goodStage)) { [IO.File]::Delete($goodStage) } }
    $pendingFields = '"inputs_id":"' + $inputId + '","last_good_sha256":"' + $baseHash + '","candidate_sha256":"' + $candidateHash + '"'
    Write-AtomicFile -Path $pending -Text ('{"stage":"pre-write",' + $pendingFields + '}')
    if ((Get-FileSha256 -Path $P.Config) -cne $baseHash) { throw 'base-config-changed' }
    # Arm conservatively before Replace: a crash after Replace must never leave a
    # pre-write marker that the supervisor would incorrectly discard.
    Write-AtomicFile -Path $pending -Text ('{"stage":"post-write",' + $pendingFields + '}')
    $phase = 'activate'
    [IO.File]::Replace($stage, $P.Config, [System.Management.Automation.Language.NullString]::Value); $stage = $null; $active = $true
    if ((Run-Hook $P.ReloadScript @('-HealthPort', "$($dev.health_port)") $P.Apply.ReloadTimeoutMs) -ne 0) { throw 'reload-failed' }
    $phase = 'health'
    # leastPing needs the observatory's first probe before pools are selectable;
    # its probeInterval is short relative to this settle window, so wait it out.
    Start-Sleep -Seconds $P.Apply.SettleSeconds
    $healthRun = Invoke-ProxyCommand -Exe $P.PowerShell -ArgumentList @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $P.HealthScript, '-Config', $P.Config, '-Rules', $rules,
        '-HealthPort', "$($dev.health_port)", '-TimeoutSeconds', "$($P.Apply.HealthTimeoutSeconds)") -TimeoutMilliseconds $P.Apply.HealthTimeoutMs
    $health = $healthRun.Code
    if ($health -notin @(0, 2)) { throw 'health-failed' }
    if ((Get-FileSha256 -Path $P.Config) -cne $candidateHash) { throw 'live-config-changed' }
    # Exit 2 is degraded. An unverified pool must never be recorded as a clean
    # applied even if an older health copy still exits 0 for it, so stdout is
    # checked as well; anything degraded stays applied-degraded.
    $degraded = ($health -eq 2) -or ([string]$healthRun.Output -match '(?m)(^UNVERIFIED\b|=unverified\b)')
    $result = if ($degraded) { 'applied-degraded' } else { 'applied' }
    $commit = Invoke-Jq -Expression '$s[0] as $s | {device_id:$dev,applied_version:$s.version,applied_snapshot_id:$s.snapshot_id,applied_content_hash:$s.content_hash,applied_inputs_id:$id,last_result:$result,last_error:null,health_port:($port|tonumber),managed:.managed,rules:$r[0]}' -InputFile $bundle -Slurp @{ s = $snapshot; r = $rules } -Args @{ dev = $Device; id = $inputId; result = $result; port = [string]$dev.health_port }
    $phase = 'commit'
    Write-AtomicFile -Path $P.Applied -Text $commit; $committed = $true
    [IO.File]::Delete($pending); Receipt $result ''; Write-Output ('apply: ' + $result)
    $failed = $false
} catch {
    $reason = $_.Exception.Message
    if ($reason -notmatch '^[a-z][a-z0-9-]*$') { $reason = 'operation-failed' }
    if ($phase -eq 'input') { try { Input-Trace 'input-failed' $exitCode $reason } catch { } }
    $result = 'failed'
    if ($active -and -not $committed) {
        $result = 'rollback-unconfirmed'
        try {
            if ((Get-FileSha256 -Path $P.Config) -ceq $candidateHash -and (Get-FileSha256 -Path $restore) -ceq $baseHash) {
                [IO.File]::Replace($restore, $P.Config, [System.Management.Automation.Language.NullString]::Value); $restore = $null
                if ((Run-Hook $P.ReloadScript @() $P.Apply.ReloadTimeoutMs) -eq 0 -and (Get-FileSha256 -Path $P.Config) -ceq $baseHash) {
                    $result = 'rolled-back'; [IO.File]::Delete($pending)
                }
            }
        } catch { $result = 'rollback-unconfirmed' }
    } elseif ($committed) { $result = 'commit-cleanup-unconfirmed' }
    elseif ($pendingFields -and [IO.File]::Exists($pending)) {
        try { [IO.File]::Delete($pending) } catch { $result = 'pending-cleanup-unconfirmed' }
    }
    try {
        if ($lock -and -not $DryRun) { Write-AtomicFile -Path (Join-Path $P.State 'last_result') -Text ($result + "`n") }
        Write-AtomicFile -Path (Join-Path $P.State 'last_error') -Text (('exit={0} phase={1} error={2} result={3}' -f $exitCode, $phase, $reason, $result) + "`n")
    } catch { [Console]::Error.WriteLine('apply: receipt-write-failed') }
    if ($work -and (Test-Path -LiteralPath $work -PathType Container)) { [Console]::Error.WriteLine(('apply: retained-work ' + $work)) }
    [Console]::Error.WriteLine(('apply: {0}:{1}' -f $reason, $result)); exit $exitCode
} finally {
    if ($stage -and [IO.File]::Exists($stage)) { [IO.File]::Delete($stage) }
    if ($restore -and [IO.File]::Exists($restore) -and -not ($active -and -not $committed)) { [IO.File]::Delete($restore) }
    if (-not $failed -and $work -and (Test-Path -LiteralPath $work)) { Remove-Item -LiteralPath $work -Recurse -Force }
    if ($lock) { $lock.Dispose() }
}
