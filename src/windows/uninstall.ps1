# uninstall.ps1 - remove the package from this device.
#
#   uninstall.ps1 [-KeepServices]
#
# Elevated. Stops and deletes the two services it registered, then deletes only
# files whose bytes still match state\installed.manifest.json. Operator data is
# preserved: state\, inbox\, logs\ and config\package.config.json stay, so a
# later install resumes with the same device id and applied state.
#
# Files an operator edited are left in place and listed on stderr.
#
# Exit codes: 0 removed (or nothing left to remove), 1 refused.
[CmdletBinding()]
param([switch]$KeepServices)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')

function Note([string]$Message) { [Console]::Error.WriteLine('uninstall: ' + $Message) }

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'uninstall: run from an elevated PowerShell'
}
$P = Get-Package -PackageRoot $PSScriptRoot -RequireDevice
$null = Assert-PackageDevice -Package $P

# Never wait for the supervisor while holding its work lock, and never disable or
# delete anything until it has stopped and the transaction checks have passed.
$supervisor = Get-Service -Name $P.SupervisorService -ErrorAction SilentlyContinue
if ($supervisor) {
    try {
        if ($supervisor.Status -ne 'Stopped') {
            Stop-Service -InputObject $supervisor -NoWait
            try { $supervisor.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)) }
            catch { throw 'uninstall: supervisor stop timed out; uninstall refused without forcing termination' }
        }
    } finally { $supervisor.Dispose() }
}
$work = Open-ProxyLock $P.WorkLock
if (-not $work) { throw 'uninstall: the supervisor is working; retry after it becomes idle' }
try {
    $apply = Open-ProxyLock $P.ApplyLock
    if (-not $apply) { throw 'uninstall: an apply transaction is active; uninstall refused' }
    try {
        if (Test-Path -LiteralPath $P.Pending) { throw 'uninstall: unconfirmed transaction; settle it before uninstalling' }
        if (-not $KeepServices) {
            foreach ($name in @($P.SupervisorService, $P.XrayService)) {
                $service = Get-Service -Name $name -ErrorAction SilentlyContinue
                if (-not $service) { continue }
                try {
                    Set-Service -InputObject $service -StartupType Disabled
                    if ($service.Status -ne 'Stopped') {
                        Stop-Service -InputObject $service
                        $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
                    }
                } finally { $service.Dispose() }
                $result = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('delete', $name) -TimeoutMilliseconds 15000
                if ($result.Code -ne 0) { throw ('uninstall: service deletion failed: ' + $name) }
            }
        }
    } finally { $apply.Dispose() }
} finally { $work.Dispose() }

if (-not (Test-Path -LiteralPath $P.InstalledManifest -PathType Leaf)) {
    Write-Output 'proxy-package: no installation record; nothing to remove'
    exit 0
}
$record = Read-JsonFile -Path $P.InstalledManifest
$keepData = @(($P.State + '\'), ($P.Inbox + '\'), ($P.Logs + '\'), $P.InstalledConfig)
$removed = 0
$edited = 0
foreach ($entry in @($record.files)) {
    $relative = [string]$entry.path
    if ($relative -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $relative.Contains('..')) { throw ('uninstall: invalid record path ' + $relative) }
    $path = Join-Path $P.Root $relative.Replace('/', '\')
    $protected = $false
    foreach ($prefixPath in $keepData) { if ($path.StartsWith($prefixPath, [StringComparison]::OrdinalIgnoreCase)) { $protected = $true } }
    if ($protected) { continue }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
    if ((Get-FileSha256 -Path $path) -ne [string]$entry.sha256) { Note ('kept edited file: ' + $relative); $edited++; continue }
    [IO.File]::Delete($path)
    $removed++
}
# The installation record is what makes a tree "installed"; a later install must
# be able to start from the preserved configuration and state.
[IO.File]::Delete($P.InstalledManifest)

foreach ($directory in @($P.Bin, $P.Lib, $P.Platform, (Join-Path $P.Root 'docs'), (Join-Path $P.Root 'config'), (Join-Path $P.Root 'platform'))) {
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
    if (@(Get-ChildItem -LiteralPath $directory -Force).Count -eq 0) { Remove-Item -LiteralPath $directory -Force }
}

Write-Output ('proxy-package: removed ' + $removed + ' files' + $(if ($edited) { ', kept ' + $edited + ' edited file(s)' } else { '' }))
Write-Output ('proxy-package: kept state=' + $P.State + ' inbox=' + $P.Inbox + ' config=' + $P.InstalledConfig)
