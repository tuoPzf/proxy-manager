# install.ps1 - install this bundle for one Windows device (v1.1 initialisation).
#
#   install.ps1 -Config FILE [-Device ID] [-Source DIR] [-BinarySource DIR]
#                 [-ReplaceBinaries] [-NoServices]
#
# Elevated Windows PowerShell 5.1. Installation is inert: it verifies the
# bundle, publishes the payload, installs the bundled binaries, creates the
# v1.1 state root (install-id, apply.lock, receipts/generations/...), renders
# the two WinSW definitions and registers the services. It never starts them
# and never writes a live Xray configuration; the first claimed bundle creates
# the device base config (state\base-config.json) and the first committed
# transaction points the Xray service at its generation.
#
# Ownership (v6 section 4, v7 items 7/11):
#   state\install-id             random 32 hex, created once
#   state\installed.manifest.json
#                                {version, install_id, files:[{path, sha256,
#                                 mode, install_id, owner_class, file_id}]}
#   owner_class                  package | operator
#   file_id                      NTFS (volume:index) identity
#   mode                         the object's SDDL (audit only)
#
# A service name belongs to exactly one installation. If a configured name
# already exists and its wrapper row in this installation's manifest does not
# prove ownership (same install id, same sha256, same file id), the install is
# refused before the first write:
#   service X already exists and is not managed by this installation;
#   remove it or choose another name
# There is no takeover path: it only existed to migrate an older architecture,
# and this package is independent of that architecture. An existing
# state\base-config.json is device data; the installer never writes it and
# never takes it over.
#
# Exit codes: 0 installed (or already identical), 1 refused with nothing
# written, including a service name that belongs to somebody else.
[CmdletBinding()]
param(
    [string]$Config = '',
    [string]$Device = '',
    [string]$Source = '',
    [string]$BinarySource = '',
    [switch]$ReplaceBinaries,
    [switch]$NoServices
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\digest.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\lock.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\fileid.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\state.ps1')

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'install: run from an elevated PowerShell'
}
$sourceRoot = if ($Source) { (Resolve-Path -LiteralPath $Source).ProviderPath } else { (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath }
# The install root is an operator choice. It is validated by its own shape
# (absolute, not a drive root, plain directory if it already exists), never by
# a directory name: the default is %ProgramData%\proxy-manager, any other path
# is only used when the configuration names it explicitly, and a directory left
# over from an unrelated installation is not consulted.
#
# Every refusal below is a read-only walk, and it happens *before* the default
# configuration is rendered to a temporary file: a refused root leaves no
# temporary file, no directory and no state behind. The finally at the end of
# this script covers every failure path, including the throws that happen
# before the install lock is taken.
$tempConfig = $null
$tempConfigCleanupFailed = $false
$installLock = $null
$added = New-Object System.Collections.ArrayList
try {

function Get-NormalizedInstallPath {
    param([Parameter(Mandatory = $true)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path)
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
}

# Lexical normalisation plus reparse-point resolution without creating anything.
# A link is replaced in place: the tail after it is kept and resolved against
# the link target, so an alias is resolved the same way a direct path would be.
# A reparse point
# that cannot be read - including a dangling one - is refused instead of
# followed blindly or silently skipped.
function Resolve-InstallRootAlias {
    param([Parameter(Mandatory = $true)][string]$Path)
    $current = Get-NormalizedInstallPath $Path
    for ($hop = 0; $hop -lt 40; $hop++) {
        $trimmed = $current.TrimEnd('\')
        $root = [IO.Path]::GetPathRoot($current)
        if ($null -eq $root -or $trimmed.Length -le $root.TrimEnd('\').Length) { return $current }
        $buffer = $root.TrimEnd('\')
        $link = ''
        $aliasTarget = ''
        foreach ($segment in $trimmed.Substring($root.Length).Split('\')) {
            if ([string]::IsNullOrEmpty($segment)) { continue }
            $buffer = $buffer + '\' + $segment
            if (-not [string]::IsNullOrEmpty($link)) { continue }
            # Get-Item, not Test-Path: Test-Path reports $false for a dangling
            # reparse point, which would skip the alias entirely. A genuinely
            # absent component (the tail below an install root that is not
            # created yet) is skipped, but a component that exists and cannot
            # be inspected - access denied, a provider error, anything that is
            # not a plain "path does not exist" - stops the install: a possible
            # alias must never be skipped just because it cannot be read.
            #
            # Only the error *category* decides: ObjectNotFound means the
            # provider proved the name is not there. The message text is never
            # read, because a path or a provider can carry any wording; every
            # other category is undeterminable and refuses the install.
            $item = $null
            try {
                $item = Get-Item -LiteralPath $buffer -Force -ErrorAction Stop
            } catch [System.Management.Automation.ItemNotFoundException] {
                $item = $null
            } catch {
                $category = 'undetermined'
                try { $category = [string]$_.CategoryInfo.Category } catch { $category = 'undetermined' }
                if ($category -eq 'ObjectNotFound') {
                    $item = $null
                } else {
                    throw ('install: legacy-root-alias-unreadable: cannot inspect ' + $buffer +
                           '; refusing to skip a possible alias (category=' + $category + ')')
                }
            }
            if ($null -eq $item) { continue }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                $target = $null
                try { $target = @($item.Target)[0] } catch { $target = $null }
                if ([string]::IsNullOrWhiteSpace([string]$target)) {
                    throw ('install: legacy-root-unresolved-alias: cannot resolve the reparse point ' + $buffer)
                }
                $link = $buffer
                $aliasTarget = [string]$target
            }
        }
        if ([string]::IsNullOrEmpty($link)) { return $current }
        $tail = $current.Substring($link.Length)
        if ($aliasTarget -match '^[A-Za-z]:' -or $aliasTarget.StartsWith('\\')) {
            $current = Get-NormalizedInstallPath ($aliasTarget + $tail)
        } else {
            $current = Get-NormalizedInstallPath ((Split-Path -Parent $link) + '\' + $aliasTarget + $tail)
        }
    }
    throw ('install: legacy-root-unresolved-alias: too many reparse point hops in ' + $Path)
}

# Reject only an install root that is malformed on its own terms: after alias
# resolution it must not be empty or a drive root, and if something already
# exists there it must be a plain directory. No directory name is special, so a
# pre-existing tree - whatever it is called - does not decide the install.
function Assert-InstallRootAllowed {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Label
    )
    $normalized = Resolve-InstallRootAlias $Path
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        throw ('install: ' + $Label + '-invalid: empty path')
    }
    $root = [IO.Path]::GetPathRoot($normalized)
    if ($null -eq $root -or $normalized.TrimEnd('\').Length -le $root.TrimEnd('\').Length) {
        throw ('install: ' + $Label + '-invalid: a drive root is not an install root: ' + $Path)
    }
    if (Test-Path -LiteralPath $normalized) {
        $item = Get-Item -LiteralPath $normalized -Force
        if (-not $item.PSIsContainer) {
            throw ('install: ' + $Label + '-occupied: not a directory: ' + $Path)
        }
    }
}

function Get-DefaultInstallRoot {
    $common = [Environment]::GetFolderPath('CommonApplicationData')
    if ([string]::IsNullOrWhiteSpace($common)) { return $null }
    return (Join-Path $common 'proxy-manager')
}

# Reads install_root out of a configuration file without writing or validating
# anything else. Used only to validate the configured root before the default
# configuration is rendered; Get-Package stays the authority.
function Get-PeekedInstallRoot {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $document = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    } catch { return $null }
    if ($null -eq $document) { return $null }
    $value = [string]$document.install_root
    if ([string]::IsNullOrWhiteSpace($value)) { return $null }
    return $value
}

# No -Config: the shipped example is the default. Render it to a private
# temporary file with the requested device id, and install that byte content as
# config\package.config.json (protected ACL, like 0600 on the POSIX agents).
# The install_root the example declares is validated *before* that temporary
# file is written.
if ([string]::IsNullOrWhiteSpace($Config)) {
    if ([string]::IsNullOrWhiteSpace($Device)) {
        throw 'install: -Config omitted; pass -Device ID so the shipped default configuration can be rendered'
    }
    $examplePath = Join-Path $sourceRoot 'config\package.config.example.json'
    if (-not (Test-Path -LiteralPath $examplePath -PathType Leaf)) {
        throw 'install: config\package.config.example.json is missing'
    }
    $peekRoot = Get-PeekedInstallRoot -Path $examplePath
    if ([string]::IsNullOrWhiteSpace($peekRoot)) { $peekRoot = Get-DefaultInstallRoot }
    if (-not [string]::IsNullOrWhiteSpace($peekRoot)) {
        Assert-InstallRootAllowed -Path $peekRoot -Label 'install_root'
    }
    $template = Get-Content -LiteralPath $examplePath -Raw | ConvertFrom-Json
    $template.device.id = $Device
    $tempConfig = Join-Path ([IO.Path]::GetTempPath()) ('proxy-manager-install-' + [Guid]::NewGuid().ToString('N') + '.json')
    [IO.File]::WriteAllText($tempConfig, ($template | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($false)))
    $Config = $tempConfig
}
$configSource = (Resolve-Path -LiteralPath $Config).ProviderPath
$P = Get-Package -PackageRoot $sourceRoot -ConfigPath $configSource -RequireDevice
if ($Device -and $Device -cne $P.Device) { throw ('install: -Device does not match device.id in the configuration (' + $P.Device + ')') }

Assert-InstallRootAllowed -Path $P.Root -Label 'install_root'

function Assert-JqManifest([string]$Root) {
    $jqRoot = Join-Path $Root 'lib\jq'
    $manifestPath = Join-Path $jqRoot 'MANIFEST.sha256'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw 'install: lib\jq\MANIFEST.sha256 is missing' }
    $expected = @{}
    foreach ($line in [IO.File]::ReadAllLines($manifestPath)) {
        if ($line -notmatch '\A([0-9a-f]{64})  ((?:[A-Za-z0-9._-]+\.jq|schema/[A-Za-z0-9._-]+\.json))\z') {
            throw 'install: invalid lib\jq manifest entry'
        }
        if ($expected.ContainsKey($Matches[2])) { throw ('install: duplicate lib\jq entry ' + $Matches[2]) }
        $expected[$Matches[2]] = $Matches[1]
    }
    $assets = @(Get-ChildItem -LiteralPath $jqRoot -Filter '*.jq' -File)
    $schemaDir = Join-Path $jqRoot 'schema'
    if (Test-Path -LiteralPath $schemaDir -PathType Container) {
        $assets += @(Get-ChildItem -LiteralPath $schemaDir -Filter '*.json' -File)
    }
    if ($assets.Count -eq 0 -or $assets.Count -ne $expected.Count) { throw 'install: lib\jq manifest coverage mismatch' }
    foreach ($asset in $assets) {
        $name = $asset.Name
        if ($asset.DirectoryName -eq $schemaDir) { $name = 'schema/' + $name }
        if (-not $expected.ContainsKey($name)) { throw ('install: lib\jq file not in manifest: ' + $name) }
        if ((Get-FileSha256 -Path $asset.FullName) -ne $expected[$name]) { throw ('install: lib\jq checksum mismatch: ' + $name) }
    }
}

function New-TreeDirectory([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $item = Get-Item -LiteralPath $Path -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('install: reparse point at ' + $Path) }
        return
    }
    New-ProtectedDirectory -Path $Path -Acl $P.Acl
}

function Publish-PayloadFile([string]$Root, [string]$Relative) {
    $source = Join-Path $Root $Relative
    $destination = Join-Path $P.Root $Relative
    $hash = Get-FileSha256 -Path $source
    $parent = Split-Path $destination -Parent
    New-TreeDirectory -Path $parent
    if (Test-Path -LiteralPath $destination) {
        if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { throw ('install: not a file: ' + $Relative) }
        if ((Get-FileSha256 -Path $destination) -ne $hash) {
            throw ('install: ' + $Relative + ' differs from the bundle; use upgrade.ps1')
        }
        return
    }
    [IO.File]::Copy($source, $destination)
    if ((Get-FileSha256 -Path $destination) -ne $hash) { throw ('install: published file does not match: ' + $Relative) }
    Set-ProtectedFile -Path $destination -Acl $P.Acl
}

function Get-OwnedRecord([string]$Relative, [string]$OwnerClass, [string]$InstallId) {
    $path = Join-Path $P.Root $Relative
    return [ordered]@{
        path        = $Relative
        sha256      = (Get-FileSha256 -Path $path)
        mode        = (Get-V11FileSddl $path)
        install_id  = $InstallId
        owner_class = $OwnerClass
        file_id     = (Get-V11FileId $path)
    }
}

function Write-InstalledManifest([hashtable]$Record, [string]$Version, [string]$InstallId) {
    $files = foreach ($relative in @($Record.Keys | Sort-Object)) {
        $Record[$relative]
    }
    $document = [ordered]@{ version = $Version; install_id = $InstallId; files = @($files) }
    Write-ProtectedFile -Path $P.InstalledManifest -Text ($document | ConvertTo-Json -Depth 8) -Acl $P.Acl
}

function Read-CurrentManifest {
    if (-not (Test-Path -LiteralPath $P.InstalledManifest -PathType Leaf)) { return $null }
    return (Read-JsonFile -Path $P.InstalledManifest)
}

function Find-ManifestEntry($Manifest, [string]$Relative) {
    if ($null -eq $Manifest) { return $null }
    foreach ($entry in @($Manifest.files)) {
        if ([string]$entry.path -eq $Relative) { return $entry }
    }
    return $null
}

function Test-RecordedObject($Entry, [string]$InstallId) {
    if ($null -eq $Entry) { return $false }
    if ([string]$Entry.install_id -cne $InstallId) { return $false }
    if ([string]$Entry.owner_class -cne 'package') { return $false }
    $path = Join-Path $P.Root ([string]$Entry.path).Replace('/', '\')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    if ((Get-FileSha256 -Path $path) -ne [string]$Entry.sha256) { return $false }
    $currentId = Get-V11FileId $path
    if ($null -eq $currentId -or $null -eq $Entry.file_id) { return $false }
    return ($currentId -ceq [string]$Entry.file_id)
}

# The takeover path is gone; the only service state this installer reads is
# whether a configured name is already taken (see the preflight below).

function Set-ServiceRegistration([string]$Name, [string]$Wrapper, [string]$StartType, [string]$Description) {
    $service = Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $Name.Replace("'", "''") + "'") -ErrorAction SilentlyContinue
    if ($null -eq $service) { throw ('install: service disappeared: ' + $Name) }
    $pathValue = '"' + $Wrapper + '"'
    $mode = switch ($StartType) { 'Automatic' { 'Auto' } 'Manual' { 'Manual' } default { 'Disabled' } }
    $properties = @{ PathName = $pathValue; StartMode = $mode }
    if ($Description) { $properties['Description'] = $Description }
    Set-CimInstance -InputObject $service -Property $properties -ErrorAction Stop | Out-Null
}

function Install-ServiceWrapper([string]$ServiceName, [string]$Description, [string]$Executable,
    [string]$ArgumentText, [hashtable]$Record, [string]$XrayAsset = '') {
    $wrapper = Join-Path $P.Bin ($ServiceName + '.exe')
    if (-not (Test-Path -LiteralPath $wrapper)) {
        [IO.File]::Copy($P.WinSw, $wrapper)
        Set-ProtectedFile -Path $wrapper -Acl $P.Acl
    } elseif ((Get-FileSha256 -Path $wrapper) -ne (Get-FileSha256 -Path $P.WinSw)) {
        # Left in place: a running image cannot be replaced. Report it instead
        # of silently claiming a binary this package did not write.
        Write-Warning ('install: wrapper left in place (differs from the bundled WinSW): ' + $wrapper)
    }
    $xml = Get-ServiceDefinitionXml -Package $P -ServiceName $ServiceName -Description $Description -Executable $Executable -ArgumentText $ArgumentText -XrayAsset $XrayAsset
    $xmlPath = Join-Path $P.Bin ($ServiceName + '.xml')
    if (-not (Write-V11TextAtomic -Path $xmlPath -Text $xml -Acl $P.Acl)) { throw ('install: cannot write ' + $xmlPath) }
    $Record[('bin/' + $ServiceName + '.exe')] = Get-OwnedRecord ('bin/' + $ServiceName + '.exe') 'package' $script:InstallId
    $Record[('bin/' + $ServiceName + '.xml')] = Get-OwnedRecord ('bin/' + $ServiceName + '.xml') 'package' $script:InstallId
}

function Register-Service([string]$Name, [string]$Wrapper, [string]$StartType, [System.Collections.ArrayList]$Added) {
    $existing = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($existing) {
        $existing.Dispose()
        throw ('install: service already registered: ' + $Name)
    }
    # Register as manual first so a partial setup is never armed at reboot.
    $null = New-Service -Name $Name -BinaryPathName ('"' + $Wrapper + '"') -StartupType Manual
    $null = $Added.Add($Name)
    $failure = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('failure', $Name, 'reset=', [string]$P.RecoveryReset, 'actions=', $P.RecoveryActions) -TimeoutMilliseconds 15000
    if ($failure.Code -ne 0) { throw ('install: sc failure failed for ' + $Name) }
    $flag = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('failureflag', $Name, '1') -TimeoutMilliseconds 15000
    if ($flag.Code -ne 0) { throw ('install: sc failureflag failed for ' + $Name) }
    Set-Service -Name $Name -StartupType $StartType
}

# --- preflight ---------------------------------------------------------------
$manifest = Read-BundleManifest -Root $sourceRoot
Assert-Bundle -Root $sourceRoot -Manifest $manifest
Assert-JqManifest -Root $sourceRoot

$vendorRoot = Join-Path $sourceRoot 'vendor\windows'
function Find-BinarySource([string]$FileName) {
    $candidates = @()
    if ($BinarySource) { $candidates += (Join-Path $BinarySource $FileName) }
    $candidates += (Join-Path $vendorRoot $FileName)
    $candidates += (Join-Path (Join-Path $sourceRoot 'bin') $FileName)
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { return $candidate }
    }
    return $null
}
$assetDir = $P.XrayAsset
$binaryPlan = New-Object System.Collections.ArrayList
foreach ($spec in @(
        @{ Key = 'xray'; FileName = 'xray.exe' },
        @{ Key = 'jq'; FileName = 'jq.exe' },
        @{ Key = 'winsw'; FileName = 'winsw.exe' },
        @{ Key = 'curl'; FileName = 'curl.exe' })) {
    $destination = [string]$P.Values['binaries.' + $spec.Key]
    $source = Find-BinarySource $spec.FileName
    if (-not $source -and $spec.Key -eq 'curl') {
        $systemCurl = Join-Path $env:SystemRoot 'System32\curl.exe'
        if (Test-Path -LiteralPath $systemCurl -PathType Leaf) { $source = $systemCurl }
    }
    if (Test-Path -LiteralPath $destination -PathType Leaf) {
        if ($source -and (Get-FileSha256 -Path $destination) -ne (Get-FileSha256 -Path $source)) {
            if (-not $ReplaceBinaries) {
                throw ('install: ' + $spec.Key + ' differs at ' + $destination + '; pass -ReplaceBinaries to overwrite')
            }
            $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $true })
        } else {
            $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $false })
        }
        continue
    }
    if (-not $source) {
        throw ('install: required binary missing: ' + $destination + ' (bundle has no vendor\windows\' + $spec.FileName + ')')
    }
    $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $true })
}
foreach ($geo in @('geoip.dat', 'geosite.dat')) {
    $source = Find-BinarySource $geo
    if (-not $source) { continue }
    $destination = Join-Path $assetDir $geo
    if (Test-Path -LiteralPath $destination -PathType Leaf) {
        if ((Get-FileSha256 -Path $destination) -ne (Get-FileSha256 -Path $source)) {
            if (-not $ReplaceBinaries) {
                throw ('install: ' + $geo + ' differs at ' + $destination + '; pass -ReplaceBinaries to overwrite')
            }
            $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $true })
        } else {
            $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $false })
        }
        continue
    }
    $null = $binaryPlan.Add(@{ Destination = $destination; Source = $source; Copy = $true })
}
foreach ($path in @($P.PowerShell, $P.Sc)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('install: required system tool missing: ' + $path) }
}
if (Test-Path -LiteralPath $P.InstalledConfig -PathType Leaf) {
    if ((Get-FileSha256 -Path $P.InstalledConfig) -ne (Get-FileSha256 -Path $configSource)) {
        throw ('install: installed configuration differs: ' + $P.InstalledConfig + ' (edit that file instead)')
    }
}
if (Test-Path -LiteralPath $P.DeviceFile -PathType Leaf) {
    $installedDevice = ([IO.File]::ReadAllLines($P.DeviceFile, [Text.Encoding]::UTF8) | Select-Object -First 1).Trim()
    if ($installedDevice -cne $P.Device) { throw ('install: this installation belongs to device ' + $installedDevice) }
}

$currentManifest = Read-CurrentManifest
$preInstallId = Get-V11InstallId $P.State
$alreadyInstalled = $false
if ($null -ne $currentManifest) {
    $alreadyInstalled = ([string]$currentManifest.version -eq $manifest.Version)
    if ($alreadyInstalled) {
        foreach ($relative in $manifest.Files.Keys) {
            $path = Join-Path $P.Root $relative
            if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileSha256 -Path $path) -ne $manifest.Files[$relative]) {
                $alreadyInstalled = $false
                break
            }
        }
    }
    if (-not $alreadyInstalled) { throw 'install: this tree holds a different version; use upgrade.ps1' }
}

# Refuse a foreign service *before* the first write. A service name belongs to
# exactly one installation and this package has no takeover path, so a row that
# proves ownership is the only way to continue; anything else would have to
# guess at somebody else's registration. This read-only walk is what keeps a
# refused install from having published half a tree.
if (-not $NoServices) {
    foreach ($name in @($P.XrayService, $P.SupervisorService)) {
        $live = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $live) { continue }
        $live.Dispose()
        $entry = Find-ManifestEntry $currentManifest ('bin/' + $name + '.exe')
        if (-not (Test-RecordedObject $entry $preInstallId)) {
            throw ('install: service ' + $name + ' already exists and is not managed by this installation; remove it or choose another name')
        }
    }
}

# --- install root and v1.1 state --------------------------------------------
if (Test-Path -LiteralPath $P.Root) {
    $rootItem = Get-Item -LiteralPath $P.Root -Force
    if (-not $rootItem.PSIsContainer -or ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw ('install: install root is not a plain directory: ' + $P.Root)
    }
    if (-not (Test-ProtectedAcl -Acl (Get-Acl -LiteralPath $P.Root) -Cfg $P.Acl)) { throw ('install: install root ACL is not trusted: ' + $P.Root) }
} else {
    New-ProtectedDirectory -Path $P.Root -Acl $P.Acl
}
foreach ($directory in @($P.Bin, $P.Lib, (Join-Path $P.Lib 'jq'), $P.JqSchema, $P.Platform,
        (Split-Path $P.Config -Parent), (Split-Path $P.InstalledConfig -Parent),
        (Join-Path $P.Root 'docs'), $P.State, $P.Inbox, $P.Logs)) {
    New-TreeDirectory -Path $directory
}
Set-ProtectedDirectory -Path $P.State -Acl $P.Acl
Set-ProtectedDirectory -Path $P.Inbox -Acl $P.Acl
Set-ProtectedDirectory -Path $P.Logs -Acl $P.Acl

$installLock = Open-ProxyLock $P.InstallLock
if (-not $installLock) { throw 'install: another install or upgrade is running' }
$script:InstallId = $null
try {
    $applyLock = Open-V11Lock -Path $P.ApplyLock
    if ($null -eq $applyLock) { throw 'install: an apply transaction is running; retry after it finishes' }
    $applyLock.Dispose()

    Initialize-V11State -State $P.State -Acl $P.Acl | Out-Null
    $script:InstallId = New-V11InstallId -State $P.State -Acl $P.Acl
    $installId = $script:InstallId
    # Platform params are device-owned and immutable; the first apply computes
    # the same bytes, so writing them here only removes an easy race.
    $paramsPath = $P.ParamsFile
    if (-not (Test-Path -LiteralPath $paramsPath -PathType Leaf)) {
        $paramsBytes = New-V11ParamsBytes @{ platform = 'windows' }
        if (-not (Write-V11BytesAtomic -Path $paramsPath -Bytes $paramsBytes -Acl $P.Acl)) { throw 'install: cannot write params' }
    }

    # --- payload ------------------------------------------------------------
    $published = @{}
    foreach ($relative in @($manifest.Files.Keys | Sort-Object)) {
        Publish-PayloadFile -Root $sourceRoot -Relative $relative
        $published[$relative] = Get-OwnedRecord $relative 'package' $installId
    }
    $installedManifestPath = Join-Path $P.Root 'MANIFEST.json'
    $manifestSource = Join-Path $sourceRoot 'MANIFEST.json'
    if (-not (Test-Path -LiteralPath $installedManifestPath -PathType Leaf) -or
        (Get-FileSha256 -Path $installedManifestPath) -ne (Get-FileSha256 -Path $manifestSource)) {
        [IO.File]::Copy($manifestSource, $installedManifestPath, $true)
        Set-ProtectedFile -Path $installedManifestPath -Acl $P.Acl
    }
    $published['MANIFEST.json'] = Get-OwnedRecord 'MANIFEST.json' 'package' $installId

    # --- operator configuration --------------------------------------------
    if (-not (Test-Path -LiteralPath $P.InstalledConfig -PathType Leaf)) {
        [IO.File]::Copy($configSource, $P.InstalledConfig)
        Set-ProtectedFile -Path $P.InstalledConfig -Acl $P.Acl
    }
    $published['config/package.config.json'] = Get-OwnedRecord 'config/package.config.json' 'operator' $installId

    # --- device record ------------------------------------------------------
    if (-not (Test-Path -LiteralPath $P.DeviceFile -PathType Leaf)) {
        Write-ProtectedFile -Path $P.DeviceFile -Text ($P.Device + "`n") -Acl $P.Acl
    }

    # --- binaries -----------------------------------------------------------
    foreach ($item in $binaryPlan) {
        $destination = [string]$item.Destination
        if ($item.Copy) {
            $parent = Split-Path $destination -Parent
            New-TreeDirectory -Path $parent
            [IO.File]::Copy([string]$item.Source, $destination, $true)
            Set-ProtectedFile -Path $destination -Acl $P.Acl
            if ((Get-FileSha256 -Path $destination) -ne (Get-FileSha256 -Path ([string]$item.Source))) {
                throw ('install: published binary does not match: ' + $destination)
            }
        }
        if ($destination.StartsWith($P.Root + '\', [StringComparison]::OrdinalIgnoreCase)) {
            $relative = $destination.Substring($P.Root.Length + 1).Replace('\', '/')
            $published[$relative] = Get-OwnedRecord $relative 'package' $installId
        }
    }

    # --- service definitions ------------------------------------------------
    # The live config path in a fresh installation is the configured one; the
    # first committed generation rewrites the XML to its own config.json. An
    # existing bin\<service>.exe/.xml for a service this installation owns (a
    # reinstall) is rewritten in place; a foreign service was refused above.
    Install-ServiceWrapper -ServiceName $P.SupervisorService -Description $P.SupervisorDescription `
        -Executable $P.PowerShell -ArgumentText (Get-SupervisorArgumentText $P) -Record $published
    Install-ServiceWrapper -ServiceName $P.XrayService -Description $P.XrayDescription `
        -Executable $P.Xray -ArgumentText (ConvertTo-ProxyArgv @('run', '-config', (Get-V11RunConfigPath -Package $P))) `
        -Record $published -XrayAsset $P.XrayAsset

    Write-InstalledManifest -Record $published -Version $manifest.Version -InstallId $installId

    # --- registration --------------------------------------------------------
    # A service this installation already owns (reinstall or upgrade) is
    # re-pointed at the current wrapper and recovery actions; a missing one is
    # registered. A foreign name was refused before the first write; one that
    # appeared since is refused here and rolled back.
    if (-not $NoServices) {
        foreach ($service in @(
                @{ Name = $P.XrayService; Wrapper = (Join-Path $P.Bin ($P.XrayService + '.exe')); StartType = $P.XrayStartType; Description = $P.XrayDescription },
                @{ Name = $P.SupervisorService; Wrapper = (Join-Path $P.Bin ($P.SupervisorService + '.exe')); StartType = $P.ServiceStartType; Description = $P.SupervisorDescription })) {
            $name = [string]$service.Name
            $wrapper = [string]$service.Wrapper
            $entry = Find-ManifestEntry $currentManifest ('bin/' + $name + '.exe')
            $ours = Test-RecordedObject $entry $installId
            $live = Get-Service -Name $name -ErrorAction SilentlyContinue
            if ($null -eq $live) {
                Register-Service -Name $name -Wrapper $wrapper -StartType ([string]$service.StartType) -Added $added
                continue
            }
            $live.Dispose()
            if (-not $ours) {
                throw ('install: service ' + $name + ' appeared during the install and is not managed by this installation; remove it or choose another name')
            }
            Set-ServiceRegistration -Name $name -Wrapper $wrapper -StartType ([string]$service.StartType) -Description ([string]$service.Description)
            $failure = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('failure', $name, 'reset=', [string]$P.RecoveryReset, 'actions=', $P.RecoveryActions) -TimeoutMilliseconds 15000
            if ($failure.Code -ne 0) { throw ('install: sc failure failed for ' + $name) }
            $flag = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('failureflag', $name, '1') -TimeoutMilliseconds 15000
            if ($flag.Code -ne 0) { throw ('install: sc failureflag failed for ' + $name) }
        }
    }

    if ($alreadyInstalled) {
        Write-Output ('proxy-package: already installed, version ' + $manifest.Version + ' at ' + $P.Root)
    } else {
        Write-Output ('proxy-package: installed version ' + $manifest.Version + ' at ' + $P.Root)
        Write-Output ('proxy-package: device=' + $P.Device + ' install-id=' + $installId)
        Write-Output ('proxy-package: services=' + $P.SupervisorService + ',' + $P.XrayService + ' registered, not started')
        if (-not $NoServices) { Write-Output 'proxy-package: the first claimed bundle starts Xray; see docs/INSTALL.md' }
    }
    Write-Output 'proxy-package: next: apply.ps1 (apply a published bundle); status.ps1 (health)'
    # The installer never changes the running state, so the operator has to
    # start the supervisor; the inbox poll only runs inside that service.
    if (-not $alreadyInstalled -and -not $NoServices) {
        Write-Output ('proxy-package: next: Start-Service ' + $P.SupervisorService + ' (elevated), then confirm Get-Service shows Running before publishing a bundle; until then no bundle is ever picked up')
    }
} catch {
    # $added holds only services registered by this run, so the rollback may
    # delete them. A service this installation already owned before the run is
    # left exactly where it was.
    foreach ($name in $added) {
        try {
            $cleanup = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('delete', $name) -TimeoutMilliseconds 15000
            if ($cleanup.Code -ne 0) { Write-Warning ('install: service cleanup not confirmed: ' + $name) }
        } catch { Write-Warning ('install: service cleanup not confirmed: ' + $name) }
    }
    Write-Warning 'install: the protected installation directory was retained for review'
    throw
} finally {
    if ($null -ne $installLock) { $installLock.Dispose() }
}
} finally {
    # Covers every failure path, including the throws that happen before the
    # install lock is taken (refused root, unreadable configuration, ...): the
    # temporary configuration never outlives this script. "Gone" is only
    # believed when Get-Item says the name is not there (ObjectNotFound); any
    # other failure to inspect or delete it is reported and turns into a
    # non-zero exit instead of being swallowed: a leftover file holds the
    # rendered configuration.
    if ($tempConfig) {
        $cleanupMessage = ''
        try {
            if (-not (Test-V11PathAbsent -Path $tempConfig -Label 'temp-config')) {
                try {
                    Remove-Item -LiteralPath $tempConfig -Force -ErrorAction Stop
                } catch [System.Management.Automation.ItemNotFoundException] {
                }
                if (-not (Test-V11PathAbsent -Path $tempConfig -Label 'temp-config')) {
                    throw 'the temporary configuration still exists after removal'
                }
            }
        } catch {
            $tempConfigCleanupFailed = $true
            $cleanupMessage = [string]$_.Exception.Message
        }
        if ($tempConfigCleanupFailed) {
            [Console]::Error.WriteLine('install: temp-config-cleanup-failed: ' + $tempConfig +
                                      ': ' + $cleanupMessage)
        }
    }
}
if ($tempConfigCleanupFailed) { exit 1 }
