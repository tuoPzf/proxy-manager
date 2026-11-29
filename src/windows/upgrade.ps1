# upgrade.ps1 - replace the installed code from a newer bundle.
#
#   upgrade.ps1 -Source DIR [-Prefix DIR] [-DryRun]
#
# Only code moves: the entry scripts, lib/, platform/, docs/, VERSION, the bundle
# manifest and the configuration schema/example. state/, inbox/, logs/,
# config/package.config.json, the device record and the installed binaries are
# never touched.
#
# The installed tree is copied to state\upgrade-backup\<token>\tree\ with
# manifest.before and manifest.after, state\upgrade.json records the transaction
# as in-progress before the first file is replaced, and a failure replays
# manifest.before file by file. Only a tree that hashes back to manifest.before
# counts as a rollback.
#
# Exit codes: 0 upgraded, 1 refused (nothing written), 2 rolled back and verified,
#             3 rollback not confirmed (backup and manifests kept).
[CmdletBinding()]
param(
    [string]$Source = '',
    [string]$Prefix = '',
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')

function Note([string]$Message) { [Console]::Error.WriteLine('upgrade: ' + $Message) }
function Test-Replaceable([string]$Relative) {
    if ($Relative -in @('VERSION', 'MANIFEST.json', 'install.ps1', 'upgrade.ps1', 'uninstall.ps1', 'status.ps1')) { return $true }
    if ($Relative.StartsWith('lib/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('platform/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('docs/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative -eq 'config/package.config.example.json' -or $Relative -eq 'config/package.config.schema.json') { return $true }
    return $false
}

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'upgrade: run from an elevated PowerShell'
}
$prefixPath = if ($Prefix) { (Resolve-Path -LiteralPath $Prefix).ProviderPath } else { (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath }
$P = Get-Package -PackageRoot $prefixPath -RequireDevice
if ($P.Root.TrimEnd('\') -ne $prefixPath.TrimEnd('\')) { throw ('upgrade: PREFIX in the installed configuration is ' + $P.Root) }
$null = Assert-PackageDevice -Package $P

$sourceRoot = if ($Source) { (Resolve-Path -LiteralPath $Source).ProviderPath } else { (Resolve-Path -LiteralPath $PSScriptRoot).ProviderPath }
if ($sourceRoot.TrimEnd('\') -eq $P.Root.TrimEnd('\')) { throw 'upgrade: -Source must be a new bundle, not the installed tree' }
$manifest = Read-BundleManifest -Root $sourceRoot
Assert-Bundle -Root $sourceRoot -Manifest $manifest

if (-not (Test-Path -LiteralPath $P.InstalledManifest -PathType Leaf)) { throw 'upgrade: the package is not installed here (no state\installed.manifest.json)' }
if (Test-Path -LiteralPath $P.Pending) { throw 'upgrade: an apply transaction is pending; settle it before upgrading' }
if (Test-Path -LiteralPath $P.Ready) { throw 'upgrade: the inbox holds a ready publication; let it be applied first' }
if (Test-Path -LiteralPath $P.Attempted) { throw 'upgrade: an inbox attempt is in progress; wait for it to finish' }

$plan = @($manifest.Files.Keys | Where-Object { Test-Replaceable $_ } | Sort-Object)
if ($plan.Count -eq 0) { throw 'upgrade: the source bundle contains no upgradeable files' }

$changed = @()
foreach ($relative in $plan) {
    $path = Join-Path $P.Root $relative
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileSha256 -Path $path) -ne $manifest.Files[$relative]) {
        $changed += $relative
    }
}
if ($DryRun) {
    foreach ($relative in $changed) { Write-Output ('would replace ' + $relative) }
    Write-Output ('upgrade: ' + $plan.Count + ' planned, ' + $changed.Count + ' differ, version ' + (Get-PackageVersion -PackageRoot $P.Root) + ' -> ' + $manifest.Version)
    exit 0
}

$installLock = Open-ProxyLock $P.InstallLock
if (-not $installLock) { throw 'upgrade: another install or upgrade is running' }
try {
    $applyLock = Open-ProxyLock $P.ApplyLock
    if (-not $applyLock) { throw 'upgrade: an apply transaction is running; retry after it finishes' }
    $applyLock.Dispose()

    $token = [guid]::NewGuid().ToString('N')
    $backup = Join-Path $P.UpgradeBackups $token
    $tree = Join-Path $backup 'tree'
    $beforePath = Join-Path $backup 'manifest.before'
    $afterPath = Join-Path $backup 'manifest.after'
    New-ProtectedDirectory -Path $tree -Acl $P.Acl

    $before = @{}
    foreach ($relative in $plan) {
        $path = Join-Path $P.Root $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $target = Join-Path $tree $relative.Replace('/', '\')
        $null = [IO.Directory]::CreateDirectory((Split-Path $target -Parent))
        [IO.File]::Copy($path, $target)
        $before[$relative] = Get-FileSha256 -Path $path
    }
    $writeSet = {
        param([string]$Path, [string]$Version, [hashtable]$Files)
        $entries = foreach ($relative in @($Files.Keys | Sort-Object)) { @{ path = $relative; sha256 = [string]$Files[$relative] } }
        Write-ProtectedFile -Path $Path -Text (@{ version = $Version; files = @($entries) } | ConvertTo-Json -Depth 6) -Acl $P.Acl
    }
    # manifest.before describes the tree that is being replaced, so it carries the
    # installed version, not the incoming one.
    $oldVersion = Get-PackageVersion -PackageRoot $P.Root
    & $writeSet $beforePath $oldVersion $before

    $journal = @{ token = $token; phase = 'in-progress'; backup = $backup }
    Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl

    $rollback = {
        $success = $true
        foreach ($relative in $before.Keys) {
            $source = Join-Path $tree $relative.Replace('/', '\')
            $destination = Join-Path $P.Root $relative
            try {
                $temporary = $destination + '.rollback.' + [guid]::NewGuid().ToString('N')
                [IO.File]::Copy($source, $temporary)
                if ([IO.File]::Exists($destination)) { [IO.File]::Replace($temporary, $destination, [System.Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Move($temporary, $destination) }
                if ((Get-FileSha256 -Path $destination) -ne $before[$relative]) { $success = $false }
            } catch { $success = $false }
        }
        foreach ($relative in $plan) {
            if ($before.ContainsKey($relative)) { continue }
            $destination = Join-Path $P.Root $relative
            if (Test-Path -LiteralPath $destination -PathType Leaf) {
                try { [IO.File]::Delete($destination) } catch { $success = $false }
            }
        }
        return $success
    }
    $fail = {
        param([string]$Reason)
        Note ('failed: ' + $Reason + '; rolling back')
        if (& $rollback) {
            $journal.phase = 'rolled-back'
            Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl
            exit 2
        }
        Note 'rollback could not be confirmed; backup and manifests are kept'
        $journal.phase = 'rollback-unconfirmed'
        try { Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl } catch { }
        exit 3
    }

    try {
        foreach ($relative in $plan) {
            $source = Join-Path $sourceRoot $relative
            $destination = Join-Path $P.Root $relative
            $parent = Split-Path $destination -Parent
            if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
                $null = [IO.Directory]::CreateDirectory($parent)
                Set-ProtectedDirectory -Path $parent -Acl $P.Acl
            }
            $temporary = $destination + '.upgrade.' + [guid]::NewGuid().ToString('N')
            [IO.File]::Copy($source, $temporary)
            if ([IO.File]::Exists($destination)) { [IO.File]::Replace($temporary, $destination, [System.Management.Automation.Language.NullString]::Value) }
            else { [IO.File]::Move($temporary, $destination) }
        }
        foreach ($relative in $plan) {
            $destination = Join-Path $P.Root $relative
            if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { & $fail ('missing after replacement: ' + $relative) }
            if ((Get-FileSha256 -Path $destination) -ne $manifest.Files[$relative]) { & $fail ('post-replacement verification failed: ' + $relative) }
        }

        # Records the installed set: entries outside the replaced set stay, replaced
        # entries come from the new bundle manifest.
        $installed = @{}
        $current = Read-JsonFile -Path $P.InstalledManifest
        foreach ($entry in @($current.files)) {
            $relative = [string]$entry.path
            if (-not (Test-Replaceable $relative)) { $installed[$relative] = [string]$entry.sha256 }
        }
        foreach ($relative in $plan) { $installed[$relative] = $manifest.Files[$relative] }
        $entries = foreach ($relative in @($installed.Keys | Sort-Object)) { @{ path = $relative; sha256 = [string]$installed[$relative] } }
        Write-ProtectedFile -Path $P.InstalledManifest -Text (@{ version = $manifest.Version; files = @($entries) } | ConvertTo-Json -Depth 6) -Acl $P.Acl

        $after = @{}
        foreach ($relative in $plan) { $after[$relative] = $manifest.Files[$relative] }
        & $writeSet $afterPath $manifest.Version $after
        $journal.phase = 'complete'
        try { Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl }
        catch { Note 'journal update failed; the upgrade itself is complete' }
    } catch {
        & $fail $_.Exception.Message
    }

    # The rendered WinSW definitions and the wrapper copies in paths.bin are
    # derived from code plus configuration, so they are refreshed here rather than
    # shipped as payload. A running service is never overwritten: its wrapper image
    # is in use, so the note asks for a restart instead.
    $rendered = @($P.SupervisorService, $P.XrayService)
    $template = Join-Path $P.Root 'platform\windows\service.xml.tmpl'
    $refreshed = @{}
    foreach ($service in $rendered) {
        try {
            $wrapper = Join-Path $P.Bin ($service + '.exe')
            if (Test-Path -LiteralPath $P.WinSw -PathType Leaf) {
                $sourceHash = Get-FileSha256 -Path $P.WinSw
                if (-not (Test-Path -LiteralPath $wrapper -PathType Leaf) -or (Get-FileSha256 -Path $wrapper) -ne $sourceHash) {
                    $state = Get-Service -Name $service -ErrorAction SilentlyContinue
                    $running = $false
                    if ($state) { try { $running = ($state.Status -ne 'Stopped') } finally { $state.Dispose() } }
                    if ($running) {
                        Note ('service ' + $service + ' is running; restart it to refresh ' + $service + '.exe')
                    } else {
                        [IO.File]::Copy($P.WinSw, $wrapper, $true)
                        Set-ProtectedFile -Path $wrapper -Acl $P.Acl
                    }
                }
                if (Test-Path -LiteralPath $wrapper -PathType Leaf) { $refreshed[('bin/' + $service + '.exe')] = Get-FileSha256 -Path $wrapper }
            }
            if (Test-Path -LiteralPath $template -PathType Leaf) {
                $executable = if ($service -eq $P.SupervisorService) { $P.PowerShell } else { $P.Xray }
                $argumentText = if ($service -eq $P.SupervisorService) { Get-SupervisorArgumentText $P } else { ConvertTo-ProxyArgv @('run', '-config', $P.Config) }
                $description = if ($service -eq $P.SupervisorService) { $P.SupervisorDescription } else { $P.XrayDescription }
                $assetDirectory = if ($service -eq $P.SupervisorService) { '' } else { $P.XrayAsset }
                $xml = Get-ServiceDefinitionXml -Package $P -ServiceName $service -Description $description -Executable $executable -ArgumentText $argumentText -XrayAsset $assetDirectory
                $path = Join-Path $P.Bin ($service + '.xml')
                if ((-not (Test-Path -LiteralPath $path -PathType Leaf)) -or ([IO.File]::ReadAllText($path) -ne $xml)) {
                    Write-AtomicFile -Path $path -Text $xml
                    Set-ProtectedFile -Path $path -Acl $P.Acl
                    Note ('re-rendered service definition ' + $service + '.xml; restart the service to apply it')
                }
                $refreshed[('bin/' + $service + '.xml')] = Get-FileSha256 -Path $path
            }
        } catch { Note ('service definition for ' + $service + ' was not refreshed; run install.ps1 when convenient') }
    }
    if ($refreshed.Count -gt 0) {
        try {
            $current = Read-JsonFile -Path $P.InstalledManifest
            $entries = @{}
            foreach ($entry in @($current.files)) { $entries[[string]$entry.path] = [string]$entry.sha256 }
            foreach ($key in $refreshed.Keys) { $entries[$key] = [string]$refreshed[$key] }
            $list = foreach ($key in @($entries.Keys | Sort-Object)) { @{ path = $key; sha256 = [string]$entries[$key] } }
            Write-ProtectedFile -Path $P.InstalledManifest -Text (@{ version = (Get-PackageVersion -PackageRoot $P.Root); files = @($list) } | ConvertTo-Json -Depth 6) -Acl $P.Acl
        } catch { Note 'service definition records were not updated; install.ps1 recomputes them' }
    }

    Write-Output ('upgrade: replaced ' + $plan.Count + ' files, version ' + $oldVersion + ' -> ' + (Get-PackageVersion -PackageRoot $P.Root))
} finally {
    $installLock.Dispose()
}
