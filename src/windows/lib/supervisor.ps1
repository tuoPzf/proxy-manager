# lib/supervisor.ps1 - WinSW service entry for the package supervisor.
#
# The service never fetches inputs and never schedules measurements. It polls the
# inbox, defers to lib/apply.ps1 for a published bundle, and performs the one
# health probe / reload recovery pass per supervisor.health_interval_seconds.
#
# A pending transaction suspends all automatic work: only an operator settles it.
[CmdletBinding()]
param([string]$Device = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
. (Join-Path $PSScriptRoot 'inbox.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent) -RequireDevice

function Write-ServiceLog([string]$Message) {
    [Console]::WriteLine(('{0:o} {1}' -f [DateTime]::UtcNow, $Message))
}

if ($Device -and $Device -cne $P.Device) {
    Write-ServiceLog 'device-id-mismatch: service argument does not match config/package.config.json'
    exit 1
}
if (-not (Test-Path -LiteralPath $P.ApplyScript -PathType Leaf)) { Write-ServiceLog 'apply-entry-missing'; exit 1 }

$interval = [Diagnostics.Stopwatch]::StartNew()
$nextHealth = $P.Supervisor.HealthIntervalSeconds
$bootStart = $true
$reloadAllowed = $true
$lastHealth = $null
$lastLoop = $null
Write-ServiceLog 'supervisor-started'
while ($true) {
    try {
        $workLock = Open-ProxyLock $P.WorkLock
        if ($workLock) {
            try {
                if ($bootStart -or $interval.Elapsed.TotalSeconds -ge $nextHealth) {
                    $applyLock = Open-ProxyLock $P.ApplyLock
                    if ($applyLock) {
                        try {
                            if (Test-Path -LiteralPath $P.Pending) {
                                try {
                                    $pendingState = Get-Content -LiteralPath $P.Pending -Raw -Encoding UTF8 | ConvertFrom-Json
                                    if ($pendingState.stage -eq 'pre-write' -and
                                        $pendingState.last_good_sha256 -match '\A[0-9a-f]{64}\z' -and
                                        (Get-FileSha256 -Path $P.Config) -ieq $pendingState.last_good_sha256) {
                                        [IO.File]::Delete($P.Pending)
                                        Write-ServiceLog 'pre-write-pending-cleared'
                                    }
                                } catch { Write-ServiceLog 'pending-inspection-failed' }
                            }
                            if (Test-Path -LiteralPath $P.Pending) {
                                if ($lastHealth -ne 'pending-transaction') { Write-ServiceLog 'pending-transaction: automatic work suspended' }
                                $lastHealth = 'pending-transaction'
                            } elseif (Test-Path -LiteralPath $P.Config -PathType Leaf) {
                                if ($bootStart) {
                                    $bootStart = $false
                                    $service = Get-Service -Name $P.XrayService
                                    try {
                                        if ($service.Status -eq 'Stopped' -and $service.StartType -ne 'Disabled') {
                                            Start-Service -InputObject $service
                                        }
                                    } finally { $service.Dispose() }
                                } elseif (Test-Path -LiteralPath $P.Applied -PathType Leaf) {
                                    $health = Invoke-ProxyCommand -Exe $P.PowerShell -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $P.HealthScript) -TimeoutMilliseconds ($P.Supervisor.HealthTimeoutSeconds * 1000)
                                    $healthState = "health-exit=$($health.Code)"
                                    if ($lastHealth -ne $healthState) { Write-ServiceLog $healthState }
                                    $lastHealth = $healthState
                                    if ($health.Code -in @(0, 2)) { $reloadAllowed = $true }
                                    elseif ($reloadAllowed -and $health.Code -ne 125) {
                                        $reloadAllowed = $false
                                        $service = Get-Service -Name $P.XrayService
                                        try {
                                            if ($service.StartType -ne 'Disabled') {
                                                $reload = Invoke-ProxyCommand -Exe $P.PowerShell -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $P.ReloadScript) -TimeoutMilliseconds ($P.Supervisor.ReloadTimeoutSeconds * 1000)
                                                Write-ServiceLog "health-reload-exit=$($reload.Code)"
                                            }
                                        } finally { $service.Dispose() }
                                    }
                                }
                            }
                        } finally {
                            $nextHealth = $interval.Elapsed.TotalSeconds + $P.Supervisor.HealthIntervalSeconds
                            $applyLock.Dispose()
                        }
                    }
                }
                if (-not (Test-Path -LiteralPath $P.Pending)) {
                    $pass = Invoke-InboxPublication -Package $P
                    if ($pass.Ran) { Write-ServiceLog "apply-exit=$($pass.Code)" }
                }
                if ($lastLoop) { Write-ServiceLog 'supervisor-loop-recovered'; $lastLoop = $null }
            } finally { $workLock.Dispose() }
        }
    } catch {
        if (-not $lastLoop) { Write-ServiceLog 'supervisor-loop-error'; $lastLoop = 'error' }
    }
    Start-Sleep -Seconds $P.Supervisor.PollSeconds
}
