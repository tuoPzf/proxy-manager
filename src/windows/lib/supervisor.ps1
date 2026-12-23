# lib/supervisor.ps1 - WinSW service entry for the package supervisor.
#
# The supervisor never fetches inputs, never schedules measurements and never
# touches a transaction lock directly. It has exactly two jobs:
#
#   * when the inbox holds a committed bundle (bundle-<snapshot>-<attempt> with
#     bundle.json), a pending transaction, or a leftover claim, run apply.ps1
#     once. apply.ps1 owns the only transaction lock and does the reconcile /
#     claim / commit;
#   * on its configured interval, run apply.ps1 -Guard, the read-only
#     run-generation proof tick (no network-quality gate).
#
# A frozen device refuses both (exit 10) and the supervisor only logs it: it
# never clears a freeze and never retries faster than its poll interval.
#
# At boot the supervisor starts the installed Xray service when it is stopped
# and not disabled. That is the one startup action the old supervisor also
# performed, and it is required because Xray is registered Manual by default;
# install itself still never starts the service.
[CmdletBinding()]
param([string]$Device = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent) -RequireDevice

function Write-ServiceLog([string]$Message) {
    [Console]::WriteLine(('{0:o} {1}' -f [DateTime]::UtcNow, $Message))
}

if ($Device -and $Device -cne $P.Device) {
    Write-ServiceLog 'device-id-mismatch: service argument does not match config/package.config.json'
    exit 1
}
if (-not (Test-Path -LiteralPath $P.ApplyScript -PathType Leaf)) { Write-ServiceLog 'apply-entry-missing'; exit 1 }

$clock = [Diagnostics.Stopwatch]::StartNew()
$nextHealth = 0.0
$bootHandled = $false
$lastHealth = ''
$lastLoop = ''

function Test-InboxHasWork {
    param([hashtable]$Package)
    if (Test-Path -LiteralPath $Package.Pending -PathType Leaf) { return $true }
    if (-not (Test-Path -LiteralPath $Package.Inbox -PathType Container)) { return $false }
    $claimed = @(Get-ChildItem -LiteralPath $Package.Inbox -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'claimed-*' })
    if ($claimed.Count -gt 0) { return $true }
    foreach ($directory in @(Get-ChildItem -LiteralPath $Package.Inbox -Directory -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like 'bundle-*' })) {
        if (Test-Path -LiteralPath (Join-Path $directory.FullName 'bundle.json') -PathType Leaf) { return $true }
    }
    return $false
}

function Invoke-ApplyEntry {
    param([hashtable]$Package, [string[]]$Arguments)
    $argv = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Package.ApplyScript) + $Arguments
    $process = Start-ProxyCommand -Exe $Package.PowerShell -ArgumentList $argv
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $null = $process.WaitForExit()
        $code = $process.ExitCode
        $text = ''
        try { $text = ([string]$stdout.GetAwaiter().GetResult()).Trim() } catch { }
        try { $null = $stderr.GetAwaiter().GetResult() } catch { }
        return @{ Code = $code; Text = $text }
    } finally {
        $process.Dispose()
    }
}

Write-ServiceLog 'supervisor-started'
while ($true) {
    try {
        if (-not $bootHandled) {
            $bootHandled = $true
            $service = Get-Service -Name $P.XrayService -ErrorAction SilentlyContinue
            if ($service) {
                try {
                    if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped -and
                        $service.StartType -ne [System.ServiceProcess.ServiceStartMode]::Disabled) {
                        Start-Service -InputObject $service -ErrorAction SilentlyContinue
                        Write-ServiceLog 'xray-service-started-at-boot'
                    }
                } finally { $service.Dispose() }
            }
        }

        if (Test-InboxHasWork -Package $P) {
            $pass = Invoke-ApplyEntry -Package $P -Arguments @()
            Write-ServiceLog ('apply-exit=' + $pass.Code + $(if ($pass.Text) { '; ' + $pass.Text } else { '' }))
        }

        if ($clock.Elapsed.TotalSeconds -ge $nextHealth) {
            $guard = Invoke-ApplyEntry -Package $P -Arguments @('-Guard')
            $state = 'guard-exit=' + $guard.Code
            if ($state -ne $lastHealth) {
                Write-ServiceLog $state
                $lastHealth = $state
            }
            $nextHealth = $clock.Elapsed.TotalSeconds + [double]$P.Supervisor.HealthIntervalSeconds
        }
        if ($lastLoop) { Write-ServiceLog 'supervisor-loop-recovered'; $lastLoop = '' }
    } catch {
        if (-not $lastLoop) { Write-ServiceLog 'supervisor-loop-error'; $lastLoop = 'error' }
    }
    Start-Sleep -Seconds $P.Supervisor.PollSeconds
}
