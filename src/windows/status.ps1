# status.ps1 - read-only status of the installed v1.1 package.
#
#   status.ps1                    key=value, one per line
#   status.ps1 -Json              one JSON object with the same keys
#   status.ps1 -ConfigPath FILE   read the configuration at FILE (static check)
#
# The reported status belongs to the installation whose configuration sits with
# this script: config\package.config.json under the install root, or
# package.config.json beside the script. The copy inside an unpacked archive has
# neither, and is refused with the paths it expected instead of silently reading
# the default install root and presenting an empty state as "not installed".
# -ConfigPath names a configuration explicitly and skips the location gate, which
# is how the archive copy can still inspect a package statically.
#
# Nothing here writes, starts or stops anything. The transaction lock is only
# classified (an absent lock file is never created), state files are only read,
# and a malformed record is reported as "invalid" rather than repaired.
[CmdletBinding()]
param([switch]$Json, [string]$ConfigPath = '')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\digest.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\lock.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\state.ps1')
# Locate the operator configuration before resolving anything. An archive copy
# has no config\package.config.json and no package.config.json, and must say so
# instead of deriving the default install_root and reporting that empty root.
# The candidate list and the refusal mirror uninstall.ps1.
$configCandidates = @(
    (Join-Path $PSScriptRoot 'config\package.config.json'),
    (Join-Path $PSScriptRoot 'package.config.json')
)
$configFile = if ($ConfigPath) { $ConfigPath } else { $null }
if (-not $configFile) {
    foreach ($candidate in $configCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $configFile = $candidate; break }
    }
}
if (-not $configFile) {
    throw ('status: cannot locate the installed configuration; run the copy inside the install root. Expected "' + ($configCandidates -join '" or "') + '"; an unpacked archive has neither (pass -ConfigPath to check a package statically)')
}
try {
    $P = Get-Package -PackageRoot $PSScriptRoot -ConfigPath $configFile
} catch {
    throw ('status: cannot read the installed configuration "' + $configFile + '": ' + $_.Exception.Message + '; run the copy inside the install root')
}
# Without an explicit -ConfigPath the script must sit in the root its own
# configuration names. Normalise both sides (full path, no trailing separator,
# '..' resolved) and compare case-insensitively, exactly as uninstall.ps1 does:
# a copy outside that root is somebody else's archive, whatever configuration it
# happens to carry. -ConfigPath skips this gate for the read-only static check.
if (-not $ConfigPath) {
    $scriptRoot = [IO.Path]::GetFullPath($PSScriptRoot)
    $configRoot = [IO.Path]::GetFullPath([string]$P.Root)
    if ($scriptRoot.Length -gt 3) { $scriptRoot = $scriptRoot.TrimEnd('\') }
    if ($configRoot.Length -gt 3) { $configRoot = $configRoot.TrimEnd('\') }
    if (-not $scriptRoot.Equals($configRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw ('status: this script is not in the install root it configures (script "' + $scriptRoot + '", configured install_root "' + $configRoot + '"); run the copy inside the install root')
    }
    if (-not (Test-Path -LiteralPath $P.State -PathType Container)) {
        throw ('status: ' + $P.Root + ' is not an install root (the configured paths.state "' + $P.State + '" does not exist); run the copy inside the install root, for example C:\ProgramData\proxy-manager\status.ps1')
    }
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
function Get-InboxCount([string]$Prefix) {
    if (-not (Test-Path -LiteralPath $P.Inbox -PathType Container)) { return 0 }
    return @(Get-ChildItem -LiteralPath $P.Inbox -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like ($Prefix + '*') }).Count
}

$appliedState = 'none'
if (Test-Path -LiteralPath $P.Applied -PathType Leaf) {
    $appliedState = if (Test-V11AppliedOk $P.State) { 'ok' } else { 'invalid' }
}
$applied = $null
if ($appliedState -eq 'ok') { $applied = Get-V11AppliedRecord $P.State }
$pending = Get-V11PendingRecord $P.State
$latest = $null
$latestPath = Join-Path $P.State 'receipt-latest.json'
if (Test-V11PlainFile $latestPath) {
    try { $latest = Read-V11JsonFile $latestPath } catch { $latest = $null }
}
$quarantine = 0
if (Test-Path -LiteralPath (Join-Path $P.State 'quarantine') -PathType Container) {
    $quarantine = @(Get-ChildItem -LiteralPath (Join-Path $P.State 'quarantine') -Directory -Force -ErrorAction SilentlyContinue).Count
}

$values = [ordered]@{
    prefix              = $P.Root
    version             = Get-PackageVersion -PackageRoot $P.Root
    platform            = 'windows'
    device              = Read-FirstLine $P.DeviceFile
    install_id          = Get-V11InstallId $P.State
    config              = $P.Config
    config_file         = $P.InstalledConfig
    state_dir           = $P.State
    inbox_dir           = $P.Inbox
    log_dir             = $P.Logs
    bin_dir             = $P.Bin
    base_config         = (Test-V11PlainFile $P.BaseConfig)
    active              = Get-V11ActiveGeneration $P.State
    applied_state       = $appliedState
    applied_snapshot_id = $(if ($applied) { [string]$applied.snapshot_id } else { '' })
    applied_gen         = $(if ($applied) { [string]$applied.gen } else { '' })
    applied_result      = $(if ($applied) { [string]$applied.result } else { '' })
    last_good_snapshot  = ''
    pending_attempt     = $(if ($pending) { [string]$pending.attempt } else { '' })
    pending_stage       = $(if ($pending) { [string]$pending.stage } else { '' })
    freeze              = (Read-FirstLine (Join-Path $P.State 'freeze'))
    last_result         = $(if ($latest) { [string]$latest.result } else { '' })
    last_error          = $(if ($latest -and $null -ne $latest.error) { [string]$latest.error } else { '' })
    inbox_committed     = (Get-InboxCount 'bundle-')
    inbox_claimed       = (Get-InboxCount 'claimed-')
    quarantine          = $quarantine
    supervisor_service  = $P.SupervisorService
    supervisor_state    = Get-ServiceState $P.SupervisorService
    xray_service        = $P.XrayService
    xray_state          = Get-ServiceState $P.XrayService
    lock_apply          = Get-V11LockState $P.ApplyLock
    lock_install        = Get-V11LockState $P.InstallLock
}

$lastGood = Join-Path $P.State 'last-good.json'
if (Test-V11PlainFile $lastGood) {
    try { $values['last_good_snapshot'] = [string](Read-V11JsonFile $lastGood).snapshot_id } catch { }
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
