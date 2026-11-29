# install.ps1 - install this bundle for one Windows device.
#
#   install.ps1 -Config FILE [-Device ID] [-Source DIR] [-BinarySource DIR]
#               [-ReplaceBinaries] [-NoServices]
#
# Elevated Windows PowerShell 5.1. Installation is inert: it verifies the bundle,
# publishes the payload, installs the bundled binaries, writes the device record,
# renders the two WinSW service definitions and registers the services. It never
# starts them and never writes a live Xray configuration.
#
# Binaries ship inside the bundle under vendor\windows\ (xray.exe, jq.exe,
# winsw.exe, geoip.dat, geosite.dat); install copies them to binaries.* and to a
# resource directory beside paths.config. -BinarySource DIR overrides the source
# directory and remains available for an operator-supplied build. An existing
# destination with different bytes is refused unless -ReplaceBinaries is given.
#
# Every path, service name and limit comes from config/package.config.json; the
# install root is derived from CommonApplicationData unless the configuration
# sets one.
#
# Exit codes: 0 installed (or already identical), 1 refused with nothing written.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Config,
    [string]$Device = '',
    [string]$Source = '',
    [string]$BinarySource = '',
    [switch]$ReplaceBinaries,
    [switch]$NoServices
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'install: run from an elevated PowerShell'
}
$sourceRoot = if ($Source) { (Resolve-Path -LiteralPath $Source).ProviderPath } else { (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath }
$configSource = (Resolve-Path -LiteralPath $Config).ProviderPath
$P = Get-Package -PackageRoot $sourceRoot -ConfigPath $configSource -RequireDevice
if ($Device -and $Device -cne $P.Device) { throw ('install: -Device does not match device.id in the configuration (' + $P.Device + ')') }

function Assert-JqManifest([string]$Root) {
    # lib/jq is the single copy of every filter and schema; its manifest proves the
    # set is complete and unmodified before any of it is published.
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

function Publish-PayloadFile([string]$Root, [string]$Relative, [hashtable]$Record) {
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
        $Record[$Relative] = $hash
        return
    }
    [IO.File]::Copy($source, $destination)
    if ((Get-FileSha256 -Path $destination) -ne $hash) { throw ('install: published file does not match: ' + $Relative) }
    Set-ProtectedFile -Path $destination -Acl $P.Acl
    $Record[$Relative] = $hash
}

function Write-InstalledManifest([hashtable]$Record, [string]$Version) {
    $files = foreach ($relative in @($Record.Keys | Sort-Object)) {
        @{ path = $relative; sha256 = [string]$Record[$relative] }
    }
    $document = @{ version = $Version; files = @($files) }
    Write-ProtectedFile -Path $P.InstalledManifest -Text ($document | ConvertTo-Json -Depth 6) -Acl $P.Acl
}

function Install-ServiceWrapper([string]$ServiceName, [string]$Description, [string]$Executable,
    [string]$ArgumentText, [hashtable]$Record, [string]$XrayAsset = '') {
    $wrapper = Join-Path $P.Bin ($ServiceName + '.exe')
    if (-not (Test-Path -LiteralPath $wrapper)) {
        [IO.File]::Copy($P.WinSw, $wrapper)
        Set-ProtectedFile -Path $wrapper -Acl $P.Acl
    }
    $xml = Get-ServiceDefinitionXml -Package $P -ServiceName $ServiceName -Description $Description -Executable $Executable -ArgumentText $ArgumentText -XrayAsset $XrayAsset
    $xmlPath = Join-Path $P.Bin ($ServiceName + '.xml')
    Write-AtomicFile -Path $xmlPath -Text $xml
    Set-ProtectedFile -Path $xmlPath -Acl $P.Acl
    $Record[('bin/' + $ServiceName + '.exe')] = Get-FileSha256 -Path $wrapper
    $Record[('bin/' + $ServiceName + '.xml')] = Get-FileSha256 -Path $xmlPath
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

# Binaries ship in vendor\windows\ and are copied to the configured paths below
# (binaries.*). -BinarySource DIR still overrides the source; a file of the same
# name there wins over the bundle copy. An existing destination with different
# bytes is refused unless -ReplaceBinaries is passed. Geo data goes to the
# resource directory beside paths.config (its parent directory).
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
        # curl.exe is not vendored; fall back to the System32 copy on Windows 10+.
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
        throw ('install: required binary missing: ' + $destination + ' (bundle has no vendor\windows\' + $spec.FileName + '; pass -BinarySource DIR)')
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

$alreadyInstalled = $false
if (Test-Path -LiteralPath $P.InstalledManifest -PathType Leaf) {
    $record = Read-JsonFile -Path $P.InstalledManifest
    $alreadyInstalled = ([string]$record.version -eq $manifest.Version)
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

# --- install root ------------------------------------------------------------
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
$added = New-Object System.Collections.ArrayList
try {
    $applyLock = Open-ProxyLock $P.ApplyLock
    if (-not $applyLock) { throw 'install: an apply transaction is running; retry after it finishes' }
    $applyLock.Dispose()

    # --- payload ------------------------------------------------------------
    $published = @{}
    foreach ($relative in @($manifest.Files.Keys | Sort-Object)) {
        Publish-PayloadFile -Root $sourceRoot -Relative $relative -Record $published
    }
    $published['MANIFEST.json'] = Get-FileSha256 -Path (Join-Path $sourceRoot 'MANIFEST.json')
    $installedManifestPath = Join-Path $P.Root 'MANIFEST.json'
    if (-not (Test-Path -LiteralPath $installedManifestPath -PathType Leaf) -or
        (Get-FileSha256 -Path $installedManifestPath) -ne $published['MANIFEST.json']) {
        [IO.File]::Copy((Join-Path $sourceRoot 'MANIFEST.json'), $installedManifestPath, $true)
        Set-ProtectedFile -Path $installedManifestPath -Acl $P.Acl
    }

    # --- operator configuration --------------------------------------------
    if (-not (Test-Path -LiteralPath $P.InstalledConfig -PathType Leaf)) {
        [IO.File]::Copy($configSource, $P.InstalledConfig)
        Set-ProtectedFile -Path $P.InstalledConfig -Acl $P.Acl
    }
    $published['config/package.config.json'] = Get-FileSha256 -Path $P.InstalledConfig

    # --- device record ------------------------------------------------------
    if (-not (Test-Path -LiteralPath $P.DeviceFile -PathType Leaf)) {
        Write-ProtectedFile -Path $P.DeviceFile -Text ($P.Device + "`n") -Acl $P.Acl
    }

    # --- binaries -----------------------------------------------------------
    # Copy (or, when identical, keep) every planned binary and geo asset. A file
    # under the install root that this installer writes becomes a managed file in
    # the installed manifest; anything outside the root belongs to the operator
    # and is never recorded, so uninstall cannot delete it.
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
            $published[$destination.Substring($P.Root.Length + 1).Replace('\', '/')] = Get-FileSha256 -Path $destination
        }
    }

    # --- service definitions ------------------------------------------------
    Install-ServiceWrapper -ServiceName $P.SupervisorService -Description $P.SupervisorDescription -Executable $P.PowerShell -ArgumentText (Get-SupervisorArgumentText $P) -Record $published
    Install-ServiceWrapper -ServiceName $P.XrayService -Description $P.XrayDescription -Executable $P.Xray -ArgumentText (ConvertTo-ProxyArgv @('run', '-config', $P.Config)) -Record $published -XrayAsset $P.XrayAsset

    Write-InstalledManifest -Record $published -Version $manifest.Version

    # --- registration -------------------------------------------------------
    if (-not $NoServices -and -not $alreadyInstalled) {
        Register-Service -Name $P.XrayService -Wrapper (Join-Path $P.Bin ($P.XrayService + '.exe')) -StartType $P.XrayStartType -Added $added
        Register-Service -Name $P.SupervisorService -Wrapper (Join-Path $P.Bin ($P.SupervisorService + '.exe')) -StartType $P.ServiceStartType -Added $added
    }

    if ($alreadyInstalled) {
        Write-Output ('proxy-package: already installed, version ' + $manifest.Version + ' at ' + $P.Root)
    } else {
        Write-Output ('proxy-package: installed version ' + $manifest.Version + ' at ' + $P.Root)
        Write-Output ('proxy-package: device=' + $P.Device + ' services=' + $P.SupervisorService + ',' + $P.XrayService)
        if (-not $NoServices) { Write-Output 'proxy-package: services registered but not started; see docs/INSTALL.md step 6' }
    }
} catch {
    foreach ($name in $added) {
        try {
            $cleanup = Invoke-ProxyCommand -Exe $P.Sc -ArgumentList @('delete', $name) -TimeoutMilliseconds 15000
            if ($cleanup.Code -ne 0) { Write-Warning ('install: service cleanup not confirmed: ' + $name) }
        } catch { Write-Warning ('install: service cleanup not confirmed: ' + $name) }
    }
    Write-Warning 'install: the protected installation directory was retained for review'
    throw
} finally {
    $installLock.Dispose()
}
