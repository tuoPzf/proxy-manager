# status.ps1 - read-only status of the installed package.
#
#   status.ps1           key=value, one per line
#   status.ps1 -Json     one JSON object with the same keys
#
# Nothing here writes, starts or stops anything: services are queried, locks are
# only classified (an absent lock file is never created), state files are only
# read.
[CmdletBinding()]
param([switch]$Json)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
$P = Get-Package -PackageRoot $PSScriptRoot

function Get-LockState([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'absent' }
    try {
        $handle = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try { return 'idle' } finally { $handle.Dispose() }
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 65535) -in @(32, 33)) { return 'busy' }
        return 'unknown'
    } catch { return 'unknown' }
}
function Get-ServiceState([string]$Name) {
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $service) { return 'absent' }
    try { return ([string]$service.Status).ToLowerInvariant() } finally { $service.Dispose() }
}
function Read-FirstLine([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $line = [IO.File]::ReadAllLines($Path, [Text.Encoding]::UTF8) | Select-Object -First 1
    if ($null -eq $line) { return '' }
    return $line.Trim()
}
function Read-JsonField([string]$Path, [string]$Name) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    try {
        $document = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8))
    } catch { return '' }
    $property = $document.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return '' }
    return [string]$property.Value
}

$device = Read-FirstLine $P.DeviceFile
if (-not $device) { $device = $P.Device }
$lastResult = Read-FirstLine (Join-Path $P.State 'last_result')
if (-not $lastResult) { $lastResult = Read-JsonField $P.Applied 'last_result' }
$lastError = Read-FirstLine (Join-Path $P.State 'last_error')
if (-not $lastError) { $lastError = Read-JsonField $P.Applied 'last_error' }

$values = [ordered]@{
    prefix             = $P.Root
    version            = Get-PackageVersion -PackageRoot $P.Root
    platform           = 'windows'
    device             = $device
    config             = $P.Config
    config_file        = $P.InstalledConfig
    state_dir          = $P.State
    inbox_dir          = $P.Inbox
    log_dir            = $P.Logs
    bin_dir            = $P.Bin
    applied_version    = Read-JsonField $P.Applied 'applied_version'
    applied_snapshot_id = Read-JsonField $P.Applied 'applied_snapshot_id'
    last_result        = $lastResult
    last_error         = $lastError
    health_port        = Read-JsonField $P.Applied 'health_port'
    pending            = (Test-Path -LiteralPath $P.Pending)
    inbox_ready        = (Test-Path -LiteralPath $P.Ready)
    inbox_attempted    = (Test-Path -LiteralPath $P.Attempted)
    supervisor_service = $P.SupervisorService
    supervisor_state   = Get-ServiceState $P.SupervisorService
    xray_service       = $P.XrayService
    xray_state         = Get-ServiceState $P.XrayService
    lock_apply         = Get-LockState $P.ApplyLock
    lock_install       = Get-LockState $P.InstallLock
}

if ($Json) {
    Write-Output ($values | ConvertTo-Json -Depth 4)
    exit 0
}
foreach ($key in $values.Keys) {
    $value = $values[$key]
    if ($value -is [bool]) { $value = if ($value) { 'true' } else { 'false' } }
    Write-Output ('{0}={1}' -f $key, $value)
}
