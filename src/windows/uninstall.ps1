# uninstall.ps1 - remove the package from this device (v1.1 ownership rules).
#
#   uninstall.ps1 [-KeepServices]
#
# Elevated. A file is deleted only when its installed-manifest row proves all
# of:
#   * owner_class = package
#   * install_id   = this state directory's install-id
#   * sha256       = the object on disk now
#   * file_id      = the object on disk now (NTFS volume:index)
# Anything else is left in place and listed. The configured state, inbox and
# logs directories, the installed configuration and the device base config are
# always preserved; operator objects are never deleted.
#
# The two services belong to this installation by construction: install.ps1
# refuses a configured name it does not manage, so no source ledger is needed
# and there is no takeover snapshot to restore. Both registrations are stopped
# and deleted only after their registered image is proven to live inside this
# package's bin\; a service that points anywhere else refuses the whole run
# before anything is stopped, deleted or removed (exit 6).
#
# Order is fixed: the script's own directory must normalise to the configured
# install_root -> verify both service images -> stop and delete the
# registrations -> delete only identity-matched package files -> delete the
# installation record last. The configured state, inbox and logs directories and
# config\package.config.json survive; edited or unidentified files are kept and
# listed. -KeepServices removes files only and keeps the registrations.
#
# The whole body runs under the install lock and the v1.1 transaction lock; a
# pending transaction, a live claim or a frozen device refuses the run.
#
# Exit codes: 0 removed (or nothing left to remove), 1 refused, 5 managed files
#             left in place, 6 service image outside this package (nothing
#             stopped, deleted or removed).
[CmdletBinding()]
param([switch]$KeepServices)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\digest.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\lock.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\fileid.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\state.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\service.ps1')

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'uninstall: run from an elevated PowerShell'
}
# Everything below is resolved from this script's own directory, so the copy
# inside the unpacked archive addresses the archive, not an installation.
# The install record lives under the configured paths.state, which need not be
# the default 'state' folder: locate the operator configuration first
# (config\package.config.json under the install root, or package.config.json
# beside the script), resolve it exactly once, and only then check that the
# script sits in the root that configuration names and that the derived state
# directory exists. A configuration beside the script is accepted only when
# the script's own directory normalises to that configuration's install_root:
# otherwise an unpacked archive carrying a copied-in configuration would drive
# the real installation from a directory it does not own. An archive copy has
# neither the configuration nor a state directory; refuse it up front instead
# of failing on a missing file or, worse, reporting "nothing to remove" for a
# host that is in fact installed.
$configCandidates = @(
    (Join-Path $PSScriptRoot 'config\package.config.json'),
    (Join-Path $PSScriptRoot 'package.config.json')
)
$configFile = $null
foreach ($candidate in $configCandidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $configFile = $candidate; break }
}
if (-not $configFile) {
    throw ('uninstall: cannot locate the installed configuration; run the copy inside the install root. Expected "' + ($configCandidates -join '" or "') + '"; an unpacked archive has neither')
}
try {
    $P = Get-Package -PackageRoot $PSScriptRoot -ConfigPath $configFile -RequireDevice
} catch {
    throw ('uninstall: cannot read the installed configuration "' + $configFile + '": ' + $_.Exception.Message + '; run the copy inside the install root')
}
# The script is only allowed to act on the root its configuration names.
# Normalise both sides (full path, no trailing separator, '..' resolved) and
# compare case-insensitively, before any state check, stop or delete: a script
# outside that root is somebody else's copy, whatever configuration it found.
$scriptRoot = [IO.Path]::GetFullPath($PSScriptRoot)
$configRoot = [IO.Path]::GetFullPath([string]$P.Root)
if ($scriptRoot.Length -gt 3) { $scriptRoot = $scriptRoot.TrimEnd('\') }
if ($configRoot.Length -gt 3) { $configRoot = $configRoot.TrimEnd('\') }
if (-not $scriptRoot.Equals($configRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw ('uninstall: this script is not in the install root it configures (script "' + $scriptRoot + '", configured install_root "' + $configRoot + '"); run the copy inside the install root')
}
if (-not (Test-Path -LiteralPath $P.State -PathType Container)) {
    throw ('uninstall: ' + $P.Root + ' is not an install root (the configured paths.state "' + $P.State + '" does not exist); run the copy inside the install root, for example C:\ProgramData\proxy-manager\uninstall.ps1')
}
function Note([string]$Message) { [Console]::Error.WriteLine('uninstall: ' + $Message) }
function Get-ServiceRegistration([string]$Name) {
    $service = Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $Name.Replace("'", "''") + "'") -ErrorAction SilentlyContinue
    if ($null -eq $service) { return $null }
    return [ordered]@{
        name = $Name; path_name = [string]$service.PathName; state = [string]$service.State
    }
}
function Test-ServiceImageInPackage([string]$Name) {
    $registration = Get-ServiceRegistration $Name
    if ($null -eq $registration) { return $true }
    $image = Get-ServiceImagePath ([string]$registration.path_name)
    if ([string]::IsNullOrWhiteSpace($image)) { return $false }
    return $image.StartsWith($P.Bin + '\', [StringComparison]::OrdinalIgnoreCase)
}

# The table above is final: every later path, service and manifest decision
# reads it. Re-resolving here would drop -ConfigPath and silently fall back to
# config\package.config.json, so a package.config.json beside the script would
# have addressed a different installation than the one that passed the gate.
$null = Assert-PackageDevice -Package $P

if (Test-Path -LiteralPath (Join-Path $P.State 'freeze') -PathType Leaf) { throw 'uninstall: the device is frozen; settle or release it first' }
if (Test-Path -LiteralPath $P.Pending -PathType Leaf) { throw 'uninstall: unconfirmed transaction; settle it before uninstalling' }
if (Test-Path -LiteralPath (Join-Path $P.State 'claim.json') -PathType Leaf) { throw 'uninstall: a claim is in flight; let apply finish first' }
if (-not (Test-Path -LiteralPath $P.InstalledManifest -PathType Leaf)) {
    Write-Output 'proxy-package: no installation record; nothing to remove'
    exit 0
}

$installId = Get-V11InstallId $P.State
if (-not $installId) { throw ('uninstall: ' + (Join-Path $P.State 'install-id') + ' is missing or corrupt; refusing to delete anything') }

# The record is validated as a whole before the first stop or delete.
$record = Read-JsonFile -Path $P.InstalledManifest
$rows = @($record.files)
if ([string]$record.install_id -and [string]$record.install_id -cne $installId) {
    throw 'uninstall: installed.manifest.json belongs to another installation'
}
foreach ($entry in $rows) {
    $relative = [string]$entry.path
    if ($relative -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $relative.Contains('..')) { throw ('uninstall: invalid record path ' + $relative) }
    if ([string]$entry.sha256 -notmatch '^[0-9a-f]{64}$') { throw ('uninstall: invalid digest for ' + $relative) }
    if ([string]$entry.install_id -notmatch '^[0-9a-f]{32}$') { throw ('uninstall: invalid install id for ' + $relative) }
    if (@('package', 'operator') -notcontains [string]$entry.owner_class) { throw ('uninstall: invalid owner class for ' + $relative) }
    if ([string]$entry.file_id -and [string]$entry.file_id -notmatch '^[0-9a-f]{8}:[0-9a-f]{8}:[0-9a-f]{8}$') { throw ('uninstall: invalid file id for ' + $relative) }
}

function Test-RowOwned($Entry) {
    if ($null -eq $Entry) { return $false }
    if ([string]$Entry.owner_class -cne 'package') { return $false }
    if ([string]$Entry.install_id -cne $installId) { return $false }
    $path = Join-Path $P.Root ([string]$Entry.path).Replace('/', '\')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    if ((Get-FileSha256 -Path $path) -ne [string]$Entry.sha256) { return $false }
    $currentId = Get-V11FileId $path
    if ($null -eq $currentId -or -not [string]$Entry.file_id) { return $false }
    return ($currentId -ceq [string]$Entry.file_id)
}

$installLock = Open-ProxyLock $P.InstallLock
if (-not $installLock) { throw 'uninstall: another install or upgrade is running' }
$exitCode = 0
$removed = 0
$edited = 0
$serviceProblems = 0
# Set when sc delete does not confirm removal. A registration that survives is
# the only thing standing between this run and the package files, so the file
# phase and the record deletion are skipped: the files and the installation
# record are the material a retry needs.
$serviceRemovalFailed = $false
# Set when a service does not run an image from this package: the registration,
# every package file and the installation record are kept, so the operator can
# inspect the service instead of this run guessing at a foreign image. The same
# gate is closed by an unconfirmed sc delete ($serviceRemovalFailed).
$blocked = $false
try {
    $applyLock = Open-V11Lock -Path $P.ApplyLock
    if ($null -eq $applyLock) { throw 'uninstall: an apply transaction is active; uninstall refused' }
    try {
        if (Test-Path -LiteralPath $P.Pending -PathType Leaf) { throw 'uninstall: unconfirmed transaction; settle it before uninstalling' }

        # --- prove both service images belong to this package ----------------
        # Nothing is stopped or deleted on a failed proof: a registration that
        # points at another executable is somebody else's, whatever its name.
        if (-not $KeepServices) {
            foreach ($name in @($P.SupervisorService, $P.XrayService)) {
                $registration = Get-ServiceRegistration $name
                if ($null -eq $registration) { continue }
                $image = Get-ServiceImagePath ([string]$registration.path_name)
                if ([string]::IsNullOrWhiteSpace($image) -or
                    -not $image.StartsWith($P.Bin + '\', [StringComparison]::OrdinalIgnoreCase)) {
                    Note ('service ' + $name + ' runs "' + [string]$registration.path_name +
                          '", which is not an image inside ' + $P.Bin + '; refusing to stop or delete it')
                    $serviceProblems++
                }
            }
            if ($serviceProblems -gt 0) {
                $blocked = $true
                Note 'service image is not managed by this installation; nothing was stopped, deleted or removed'
            }
        }

        if (-not $blocked) {
            # --- services -------------------------------------------------------
            if (-not $KeepServices) {
                foreach ($name in @($P.SupervisorService, $P.XrayService)) {
                    if ($null -eq (Get-ServiceRegistration $name)) { continue }
                    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
                    if (-not $service) { continue }
                    try {
                        if ($service.Status -ne 'Stopped') {
                            Stop-Service -InputObject $service -Force
                            $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds([int]$P.ServiceStartTimeoutSeconds))
                        }
                        Set-Service -InputObject $service -StartupType Disabled
                    } finally { $service.Dispose() }
                    # Re-prove the image immediately before sc delete: a service
                    # re-pointed while stopping is not this installation's.
                    if (-not (Test-ServiceImageInPackage $name)) {
                        Note ('service image changed while stopping; not deleted: ' + $name)
                        $serviceProblems++
                        $blocked = $true
                        continue
                    }
                    $result = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('delete', $name) -TimeoutMilliseconds 15000
                    if ($result.Code -ne 0) {
                        # Non-zero is not a note: the registration still exists,
                        # so removing files now would leave a stopped service
                        # behind with no record to retry from. Stop at this step.
                        Note ('service deletion failed: ' + $name + ' (sc exit ' + [string]$result.Code + ')')
                        $serviceProblems++
                        $serviceRemovalFailed = $true
                        $blocked = $true
                        break
                    }
                }
            }

            # --- files ----------------------------------------------------------
            # Only files this installation still owns are deleted; the device
            # data directories and the installed configuration survive. The
            # $blocked gate also covers a registration that sc delete could not
            # remove, so the package files and the record stay as retry material.
            if (-not $blocked) {
                $keepData = @(($P.State + '\'), ($P.Inbox + '\'), ($P.Logs + '\'), ($P.InstalledConfig + '\'))
                foreach ($entry in $rows) {
                    $relative = [string]$entry.path
                    $path = Join-Path $P.Root ($relative.Replace('/', '\'))
                    $protected = $false
                    foreach ($prefixPath in $keepData) {
                        if ($path.StartsWith($prefixPath, [StringComparison]::OrdinalIgnoreCase)) { $protected = $true }
                    }
                    if ($protected) { continue }
                    if ([string]$entry.owner_class -ne 'package') { continue }
                    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                    if ((Get-FileSha256 -Path $path) -ne [string]$entry.sha256) {
                        Note ('kept edited file: ' + $relative)
                        $edited++
                        continue
                    }
                    $currentId = Get-V11FileId $path
                    if ($null -eq $currentId -or -not [string]$entry.file_id -or $currentId -cne [string]$entry.file_id) {
                        Note ('kept file with unknown identity: ' + $relative)
                        $edited++
                        continue
                    }
                    [IO.File]::Delete($path)
                    $removed++
                }
                # The installation record is what makes a tree "installed"; a later
                # install must be able to start from the preserved configuration and
                # state. It goes last, after every package file is gone.
                [IO.File]::Delete($P.InstalledManifest)
            }
        }
    } finally { $applyLock.Dispose() }
} finally { $installLock.Dispose() }

foreach ($directory in @($P.Bin, $P.Lib, $P.Platform, (Join-Path $P.Root 'docs'), (Join-Path $P.Root 'config'), (Join-Path $P.Root 'platform'))) {
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
    if (@(Get-ChildItem -LiteralPath $directory -Force).Count -eq 0) { Remove-Item -LiteralPath $directory -Force }
}

Write-Output ('proxy-package: removed ' + $removed + ' files' + $(if ($edited) { ', kept ' + $edited + ' unowned/edited file(s)' } else { '' }))
Write-Output ('proxy-package: kept state=' + $P.State + ' inbox=' + $P.Inbox + ' config=' + $P.InstalledConfig)
if ($serviceRemovalFailed) {
    Note ('service deletion was not confirmed; package files and ' + $P.InstalledManifest + ' were kept')
    Note ('retry: confirm the registration is gone (sc query <name>) or delete it (sc delete <name>), then rerun ' + (Join-Path $P.Root 'uninstall.ps1'))
    $exitCode = 6
} elseif ($blocked) {
    Note 'service image is not managed by this installation: uninstall stopped, registration and package files kept'
    $exitCode = 6
} elseif ($serviceProblems -gt 0) {
    Note 'one or more service registrations could not be deleted'
    $exitCode = 6
} elseif ($edited -gt 0) { $exitCode = 5 }
exit $exitCode
