# upgrade.ps1 - replace the installed code from a newer bundle (v1.2).
#
#   upgrade.ps1 -Source DIR [-Prefix DIR] [-DryRun]
#
# Only code moves: the entry scripts (including apply.ps1), lib/ (including
# lib/v11 and lib/jq), platform/, docs/, tests/, licenses/, VERSION, the
# bundle manifest and the configuration schema/example. state/, inbox/, logs/,
# config/package.config.json, the device record and the installed binaries are
# never touched.
# state\install-id is preserved and every rewritten manifest row keeps the
# installation's own install id.
#
# A pending transaction, a leftover claim, a frozen device, an unsettled
# upgrade journal or an earlier in-flight read refuses the upgrade: code must
# not move under an unsettled transaction. The installed record is validated
# as a whole first and every existing overwritten path must still be the
# package object its row names (install-id, owner, sha256 and file id = the
# identity CAS). An unrecorded path, an edited file, a reparse point or a
# changed identity is refused before anything is written.
#
# The installed tree is copied to state\upgrade-backup\<token>\tree\ with
# manifest.before, manifest.after and installed.manifest.before, state\
# upgrade.json records the transaction as in-progress before the first file is
# replaced, and a failure replays manifest.before file by file, removes files
# this run created and rewrites state\installed.manifest.json with the
# restored objects' true file id/mode. Only a tree that hashes back to
# manifest.before counts as a rollback.
#
# Both state\install.lock and state\apply.lock are held for the whole
# transaction; the pending/claim/freeze checks and the identity CAS are
# repeated under them.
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
. (Join-Path $PSScriptRoot 'lib\v11\digest.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\lock.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\fileid.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\state.ps1')

function Note([string]$Message) { [Console]::Error.WriteLine('upgrade: ' + $Message) }
function Test-Replaceable([string]$Relative) {
    if ($Relative -in @('VERSION', 'MANIFEST.json', 'install.ps1', 'upgrade.ps1', 'uninstall.ps1', 'status.ps1', 'apply.ps1')) { return $true }
    if ($Relative.StartsWith('lib/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('platform/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('docs/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('tests/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative.StartsWith('licenses/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($Relative -eq 'config/package.config.example.json' -or $Relative -eq 'config/package.config.schema.json') { return $true }
    return $false
}
function Get-Record([string]$Root, [string]$Relative, [string]$Owner, [string]$InstallId) {
    $path = Join-Path $Root $Relative.Replace('/', '\')
    return [ordered]@{
        path        = $Relative
        sha256      = (Get-FileSha256 -Path $path)
        mode        = (Get-V11FileSddl $path)
        install_id  = $InstallId
        owner_class = $Owner
        file_id     = (Get-V11FileId $path)
    }
}
function ConvertTo-ManifestRow($Entry) {
    return [ordered]@{
        path        = [string]$Entry.path
        sha256      = [string]$Entry.sha256
        mode        = [string]$Entry.mode
        install_id  = [string]$Entry.install_id
        owner_class = [string]$Entry.owner_class
        file_id     = [string]$Entry.file_id
    }
}
function Read-UpgradeInstalledManifest {
    param([string]$Path, [string]$InstallId, [string]$Version)
    $document = Read-JsonFile -Path $Path
    if ($null -eq $document -or $null -eq $document.files -or @($document.files).Count -eq 0) {
        throw 'upgrade: state\installed.manifest.json is malformed; refusing to upgrade'
    }
    if ([string]$document.install_id -cne $InstallId) {
        throw 'upgrade: state\installed.manifest.json belongs to another installation'
    }
    if ([string]$document.version -cne $Version) {
        throw ('upgrade: installed manifest version ' + [string]$document.version + ' disagrees with VERSION ' + $Version)
    }
    $entries = @{}
    foreach ($entry in @($document.files)) {
        if ($null -eq $entry) { throw 'upgrade: state\installed.manifest.json has an empty row' }
        $relative = [string]$entry.path
        if ($relative -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $relative.Contains('..')) {
            throw ('upgrade: installed manifest has an invalid path: ' + $relative)
        }
        if ($entries.ContainsKey($relative)) {
            throw ('upgrade: installed manifest has a duplicate path: ' + $relative)
        }
        if ([string]$entry.sha256 -notmatch '^[0-9a-f]{64}$') {
            throw ('upgrade: installed manifest has an invalid digest for ' + $relative)
        }
        if (@('package', 'operator') -notcontains [string]$entry.owner_class) {
            throw ('upgrade: installed manifest has an invalid owner class for ' + $relative)
        }
        if ([string]$entry.install_id -notmatch '^[0-9a-f]{32}$') {
            throw ('upgrade: installed manifest has an invalid install id for ' + $relative)
        }
        $fileId = [string]$entry.file_id
        if ($fileId -and $fileId -notmatch '^[0-9a-f]{8}:[0-9a-f]{8}:[0-9a-f]{8}$') {
            throw ('upgrade: installed manifest has an invalid file id for ' + $relative)
        }
        if ([string]$entry.owner_class -ceq 'package' -and [string]::IsNullOrEmpty($fileId)) {
            throw ('upgrade: installed manifest has no file id for package path ' + $relative)
        }
        $entries[$relative] = $entry
    }
    return [pscustomobject]@{
        Version = [string]$document.version
        Doc     = $document
        Entries = $entries
    }
}
function Test-UpgradeOwnedFile {
    param([string]$Path, $Entry, [string]$InstallId)
    if ($null -eq $Entry) { return $false }
    if ([string]$Entry.owner_class -cne 'package') { return $false }
    if ([string]$Entry.install_id -cne $InstallId) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    if ((Get-FileSha256 -Path $Path) -ne [string]$Entry.sha256) { return $false }
    $current = Get-V11FileId $Path
    if ($null -eq $current -or [string]::IsNullOrEmpty([string]$Entry.file_id)) { return $false }
    return ($current -ceq [string]$Entry.file_id)
}
function Assert-UpgradeJournalSettled {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path)) {
        if ([IO.Directory]::Exists($Path)) {
            throw 'upgrade: state\upgrade.json is not a plain file; inspect it before upgrading'
        }
        return
    }
    $journal = $null
    try { $journal = Read-JsonFile -Path $Path }
    catch { throw 'upgrade: state\upgrade.json is unreadable; inspect the backup before upgrading' }
    $phase = [string]$journal.phase
    if ($phase -eq 'complete' -or $phase -eq 'rolled-back') { return }
    if ($phase -eq 'in-progress' -or $phase -eq 'rollback-unconfirmed') {
        throw ('upgrade: a previous upgrade is unsettled (phase=' + $phase + '); inspect and settle it first')
    }
    throw 'upgrade: state\upgrade.json has an unknown phase; refusing to upgrade'
}
function Assert-UpgradeQuiescent {
    param([hashtable]$Package)
    foreach ($check in @(
            @((Join-Path $Package.State 'freeze'), 'the device is frozen; settle it before upgrading'),
            @($Package.Pending, 'an apply transaction is pending; settle it before upgrading'),
            @((Join-Path $Package.State 'claim.json'), 'a claim is in flight; let apply finish first'))) {
        if ([IO.File]::Exists($check[0]) -or [IO.Directory]::Exists($check[0])) {
            throw ('upgrade: ' + $check[1])
        }
    }
}
# Re-reads the installed record and proves the identity CAS for every planned
# path that already exists. Returns the accepted record.
function Assert-UpgradeBaseline {
    param([hashtable]$Package, [string[]]$Plan, [string]$InstallId, [string]$Version)
    $current = Read-UpgradeInstalledManifest -Path $Package.InstalledManifest -InstallId $InstallId -Version $Version
    foreach ($relative in $Plan) {
        $path = Join-Path $Package.Root $relative.Replace('/', '\')
        $present = [IO.File]::Exists($path) -or [IO.Directory]::Exists($path)
        if (-not $present) { continue }
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw ('upgrade: refusing to replace non-regular path: ' + $relative)
        }
        $entry = $current.Entries[$relative]
        if ($null -eq $entry) {
            throw ('upgrade: refusing to overwrite an unrecorded path: ' + $relative)
        }
        if (-not (Test-UpgradeOwnedFile -Path $path -Entry $entry -InstallId $InstallId)) {
            throw ('upgrade: installed object no longer matches its record: ' + $relative + ' (refusing to overwrite)')
        }
    }
    return $current
}
# Restore installed.manifest.json after a rollback with the restored files'
# true identities. Rows for paths that were not restored stay verbatim; the
# version recorded before the upgrade is kept.
function Restore-UpgradeInstalledManifest {
    param([hashtable]$Package, $Current, [hashtable]$Expected, [string]$InstallId)
    $rows = @()
    foreach ($entry in @($Current.Doc.files)) {
        $relative = [string]$entry.path
        if ($Expected.ContainsKey($relative)) {
            $path = Join-Path $Package.Root $relative.Replace('/', '\')
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
            $sha = Get-FileSha256 -Path $path
            if ($sha -ne $Expected[$relative]) { return $false }
            $identifier = Get-V11FileId $path
            if ($null -eq $identifier) { return $false }
            $rows += [ordered]@{
                path        = $relative
                sha256      = $sha
                mode        = (Get-V11FileSddl $path)
                install_id  = [string]$entry.install_id
                owner_class = [string]$entry.owner_class
                file_id     = [string]$identifier
            }
        } else {
            $rows += (ConvertTo-ManifestRow $entry)
        }
    }
    $document = [ordered]@{
        version    = [string]$Current.Version
        install_id = $InstallId
        files      = @($rows)
    }
    try {
        Write-ProtectedFile -Path $Package.InstalledManifest -Text ($document | ConvertTo-Json -Depth 8) -Acl $Package.Acl
    } catch { return $false }
    return $true
}

function Invoke-UpgradePackage {
    param([string]$Source = '', [string]$Prefix = '', [switch]$DryRun, [string]$ScriptRoot = '')
    if ([string]::IsNullOrEmpty($ScriptRoot)) { $ScriptRoot = $PSScriptRoot }
    $prefixPath = if ($Prefix) { (Resolve-Path -LiteralPath $Prefix).ProviderPath } else { (Resolve-Path -LiteralPath $ScriptRoot).ProviderPath }
    $P = Get-Package -PackageRoot $prefixPath -RequireDevice
    if ($P.Root.TrimEnd('\') -ne $prefixPath.TrimEnd('\')) { throw ('upgrade: PREFIX in the installed configuration is ' + $P.Root) }
    $null = Assert-PackageDevice -Package $P

    $sourceRoot = if ($Source) { (Resolve-Path -LiteralPath $Source).ProviderPath } else { (Resolve-Path -LiteralPath $ScriptRoot).ProviderPath }
    if ($sourceRoot.TrimEnd('\') -eq $P.Root.TrimEnd('\')) { throw 'upgrade: -Source must be a new bundle, not the installed tree' }
    $manifest = Read-BundleManifest -Root $sourceRoot
    Assert-Bundle -Root $sourceRoot -Manifest $manifest
    # MANIFEST.json cannot list its own digest, so its expected content is the
    # verified bundle file itself; it is still part of the replaceable set.
    $expected = @{}
    foreach ($relative in $manifest.Files.Keys) { $expected[$relative] = [string]$manifest.Files[$relative] }
    $expected['MANIFEST.json'] = Get-FileSha256 -Path (Join-Path $sourceRoot 'MANIFEST.json')

    if (-not [IO.File]::Exists($P.InstalledManifest)) { throw 'upgrade: the package is not installed here (no state\installed.manifest.json)' }
    $installId = Get-V11InstallId $P.State
    if (-not $installId) { throw 'upgrade: state\install-id is missing or corrupt' }
    $currentVersion = Get-PackageVersion -PackageRoot $P.Root
    Assert-UpgradeJournalSettled -Path $P.UpgradeJournal
    Assert-UpgradeQuiescent -Package $P
    $current = Assert-UpgradeBaseline -Package $P -Plan @() -InstallId $installId -Version $currentVersion

    $plan = @($expected.Keys | Where-Object { Test-Replaceable $_ } | Sort-Object)
    if ($plan.Count -eq 0) { throw 'upgrade: the source bundle contains no upgradeable files' }
    $current = Assert-UpgradeBaseline -Package $P -Plan $plan -InstallId $installId -Version $currentVersion
    $changed = @()
    foreach ($relative in $plan) {
        $path = Join-Path $P.Root $relative.Replace('/', '\')
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileSha256 -Path $path) -ne $expected[$relative]) {
            $changed += $relative
        }
    }
    if ($DryRun) {
        foreach ($relative in $changed) { [Console]::Out.WriteLine('would replace ' + $relative) }
        [Console]::Out.WriteLine('upgrade: ' + $plan.Count + ' planned, ' + $changed.Count + ' differ, version ' + $currentVersion + ' -> ' + $manifest.Version)
        return 0
    }

    $installLock = Open-ProxyLock $P.InstallLock
    if (-not $installLock) { throw 'upgrade: another install or upgrade is running' }
    try {
        $applyLock = Open-V11Lock -Path $P.ApplyLock
        if ($null -eq $applyLock) { throw 'upgrade: an apply transaction is running; retry after it finishes' }
        try {
            # Every check that could have changed before the locks were held is
            # repeated here: state quiescence, journal, record and identity CAS.
            Assert-UpgradeQuiescent -Package $P
            Assert-UpgradeJournalSettled -Path $P.UpgradeJournal
            $current = Assert-UpgradeBaseline -Package $P -Plan $plan -InstallId $installId -Version $currentVersion
            $changed = @()
            foreach ($relative in $plan) {
                $path = Join-Path $P.Root $relative.Replace('/', '\')
                if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-FileSha256 -Path $path) -ne $expected[$relative]) {
                    $changed += $relative
                }
            }

            $token = [guid]::NewGuid().ToString('N')
            $backup = Join-Path $P.UpgradeBackups $token
            $tree = Join-Path $backup 'tree'
            $beforePath = Join-Path $backup 'manifest.before'
            $afterPath = Join-Path $backup 'manifest.after'
            $savedManifest = Join-Path $backup 'installed.manifest.before'
            $before = @{}
            $obsoleteBefore = @{}
            $removedObsolete = New-Object System.Collections.ArrayList
            # Obsolete package payload the new bundle no longer ships is backed
            # up too: a rollback after it was deleted must be able to restore it.
            $obsoleteCandidates = @()
            foreach ($entry in @($current.Doc.files)) {
                $relative = [string]$entry.path
                if ($expected.ContainsKey($relative)) { continue }
                if (-not (Test-Replaceable $relative)) { continue }
                if ([string]$entry.owner_class -cne 'package') { continue }
                if ([string]$entry.install_id -cne $installId) { continue }
                $path = Join-Path $P.Root $relative.Replace('/', '\')
                if (Test-Path -LiteralPath $path -PathType Leaf) { $obsoleteCandidates += $relative }
            }
            $writeSet = {
                param([string]$Path, [string]$Version, [hashtable]$Files)
                $entries = foreach ($relative in @($Files.Keys | Sort-Object)) { @{ path = $relative; sha256 = [string]$Files[$relative] } }
                Write-ProtectedFile -Path $Path -Text (@{ version = $Version; install_id = $installId; files = @($entries) } | ConvertTo-Json -Depth 8) -Acl $P.Acl
            }
            try {
                New-ProtectedDirectory -Path $backup -Acl $P.Acl
                New-ProtectedDirectory -Path $tree -Acl $P.Acl
                [IO.File]::Copy($P.InstalledManifest, $savedManifest, $true)
                Set-ProtectedFile -Path $savedManifest -Acl $P.Acl
                foreach ($relative in (@($plan) + @($obsoleteCandidates))) {
                    $path = Join-Path $P.Root $relative.Replace('/', '\')
                    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                    $target = Join-Path $tree $relative.Replace('/', '\')
                    $targetParent = Split-Path $target -Parent
                    if (-not (Test-Path -LiteralPath $targetParent -PathType Container)) {
                        $null = [IO.Directory]::CreateDirectory($targetParent)
                    }
                    [IO.File]::Copy($path, $target, $true)
                    Set-ProtectedFile -Path $target -Acl $P.Acl
                    $hashNow = Get-FileSha256 -Path $path
                    if ($expected.ContainsKey($relative) -or $before.ContainsKey($relative)) {
                        $before[$relative] = $hashNow
                    } else {
                        $obsoleteBefore[$relative] = $hashNow
                    }
                }
                $beforeAll = @{}
                foreach ($key in $before.Keys) { $beforeAll[$key] = $before[$key] }
                foreach ($key in $obsoleteBefore.Keys) { $beforeAll[$key] = $obsoleteBefore[$key] }
                & $writeSet $beforePath $currentVersion $beforeAll
            } catch {
                try { if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop } } catch { }
                throw ('upgrade: cannot stage the backup: ' + $_.Exception.Message)
            }

            $journal = @{ token = $token; phase = 'in-progress'; backup = $backup }
            try {
                Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl
            } catch {
                try { if (Test-Path -LiteralPath $backup) { Remove-Item -LiteralPath $backup -Recurse -Force -ErrorAction Stop } } catch { }
                throw ('upgrade: cannot publish the upgrade journal: ' + $_.Exception.Message)
            }

            $rollback = {
                $success = $true
                $expectedRestored = @{}
                foreach ($relative in @($before.Keys)) { $expectedRestored[$relative] = $before[$relative] }
                foreach ($relative in @($removedObsolete)) {
                    if ($obsoleteBefore.ContainsKey($relative)) { $expectedRestored[$relative] = $obsoleteBefore[$relative] }
                }
                foreach ($relative in @($expectedRestored.Keys)) {
                    $source = Join-Path $tree $relative.Replace('/', '\')
                    $destination = Join-Path $P.Root $relative.Replace('/', '\')
                    try {
                        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { $success = $false; continue }
                        $temporary = $destination + '.rollback.' + [guid]::NewGuid().ToString('N')
                        [IO.File]::Copy($source, $temporary, $true)
                        Set-ProtectedFile -Path $temporary -Acl $P.Acl
                        if ([IO.File]::Exists($destination)) {
                            [IO.File]::Replace($temporary, $destination, [System.Management.Automation.Language.NullString]::Value)
                        } else {
                            [IO.File]::Move($temporary, $destination)
                        }
                        if ((Get-FileSha256 -Path $destination) -ne $expectedRestored[$relative]) { $success = $false }
                    } catch { $success = $false }
                }
                foreach ($relative in @($plan)) {
                    if ($before.ContainsKey($relative)) { continue }
                    $destination = Join-Path $P.Root $relative.Replace('/', '\')
                    try {
                        if ([IO.File]::Exists($destination) -or [IO.Directory]::Exists($destination)) {
                            Remove-Item -LiteralPath $destination -Recurse -Force -ErrorAction Stop
                        }
                        if ([IO.File]::Exists($destination) -or [IO.Directory]::Exists($destination)) { $success = $false }
                    } catch { $success = $false }
                }
                if ($success -and -not (Restore-UpgradeInstalledManifest -Package $P -Current $current -Expected $expectedRestored -InstallId $installId)) {
                    $success = $false
                }
                return $success
            }
            $fail = {
                param([string]$Reason)
                Note ('failed: ' + $Reason + '; rolling back')
                if (& $rollback) {
                    $journal.phase = 'rolled-back'
                    try { Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl } catch { }
                    exit 2
                }
                Note 'rollback could not be confirmed; backup and manifests are kept'
                $journal.phase = 'rollback-unconfirmed'
                try { Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl } catch { }
                exit 3
            }

            try {
                foreach ($relative in $plan) {
                    $source = Join-Path $sourceRoot $relative.Replace('/', '\')
                    $destination = Join-Path $P.Root $relative.Replace('/', '\')
                    $bytes = $null
                    try { $bytes = [IO.File]::ReadAllBytes($source) }
                    catch { & $fail ('cannot read source ' + $relative) }
                    if ((Get-V11Sha256HexBytes $bytes) -cne [string]$expected[$relative]) {
                        & $fail ('source changed after verification: ' + $relative)
                    }
                    # Re-prove the target immediately before the swap: the
                    # pre-CAS read and this write must not be separated by an
                    # operator edit or another writer.
                    if ($before.ContainsKey($relative)) {
                        if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) {
                            & $fail ('target disappeared: ' + $relative)
                        }
                        if ((Get-FileSha256 -Path $destination) -ne $before[$relative]) {
                            & $fail ('target changed since backup: ' + $relative)
                        }
                        if (-not (Test-UpgradeOwnedFile -Path $destination -Entry $current.Entries[$relative] -InstallId $installId)) {
                            & $fail ('identity changed since the upgrade check: ' + $relative)
                        }
                    } elseif ([IO.File]::Exists($destination) -or [IO.Directory]::Exists($destination)) {
                        & $fail ('target appeared during the upgrade: ' + $relative)
                    }
                    $parent = Split-Path $destination -Parent
                    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
                        New-ProtectedDirectory -Path $parent -Acl $P.Acl
                    }
                    $temporary = $destination + '.upgrade.' + [guid]::NewGuid().ToString('N')
                    try {
                        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
                        try {
                            if ($bytes.Length -gt 0) { $stream.Write($bytes, 0, $bytes.Length) }
                            $stream.Flush($true)
                        } finally { $stream.Dispose() }
                        Set-ProtectedFile -Path $temporary -Acl $P.Acl
                        if ([IO.File]::Exists($destination)) {
                            [IO.File]::Replace($temporary, $destination, [System.Management.Automation.Language.NullString]::Value)
                        } else {
                            [IO.File]::Move($temporary, $destination)
                        }
                        $temporary = $null
                    } catch {
                        & $fail ('cannot replace ' + $relative + ': ' + $_.Exception.Message)
                    } finally {
                        if ($temporary -and [IO.File]::Exists($temporary)) { try { [IO.File]::Delete($temporary) } catch { } }
                    }
                }
                foreach ($relative in $plan) {
                    $destination = Join-Path $P.Root $relative.Replace('/', '\')
                    if (-not (Test-Path -LiteralPath $destination -PathType Leaf)) { & $fail ('missing after replacement: ' + $relative) }
                    if ((Get-FileSha256 -Path $destination) -ne $expected[$relative]) {
                        & $fail ('post-replacement verification failed: ' + $relative)
                    }
                }

                # Package-owned code that the new bundle no longer ships (for
                # example the v1.1 health modules) is removed only when its row
                # proves ownership and identity. Operator files, edited files
                # and anything unproven are kept, and a kept obsolete file keeps
                # its manifest row so its identity stays recorded.
                $keptObsolete = @{}
                foreach ($entry in @($current.Doc.files)) {
                    $relative = [string]$entry.path
                    if ($expected.ContainsKey($relative)) { continue }
                    if (-not (Test-Replaceable $relative)) { continue }
                    if ([string]$entry.owner_class -cne 'package') { continue }
                    if ([string]$entry.install_id -cne $installId) { continue }
                    $path = Join-Path $P.Root $relative.Replace('/', '\')
                    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
                    $sha = $null
                    try { $sha = Get-FileSha256 -Path $path } catch { }
                    if ($sha -ne [string]$entry.sha256) {
                        $keptObsolete[$relative] = $entry
                        Note ('kept changed obsolete file: ' + $relative)
                        continue
                    }
                    $currentId = Get-V11FileId $path
                    if ($null -eq $currentId -or -not [string]$entry.file_id -or $currentId -cne [string]$entry.file_id) {
                        $keptObsolete[$relative] = $entry
                        Note ('kept obsolete file with unknown identity: ' + $relative)
                        continue
                    }
                    try {
                        [IO.File]::Delete($path)
                        $null = $removedObsolete.Add($relative)
                        Note ('removed obsolete payload ' + $relative)
                    }
                    catch { $keptObsolete[$relative] = $entry; Note ('could not remove obsolete payload ' + $relative) }
                }

                # The manifest keeps non-replaceable and kept obsolete rows
                # verbatim and replaces replaced rows only for the paths this
                # upgrade rewrote. install-id never changes.
                $installed = @{}
                foreach ($entry in @($current.Doc.files)) {
                    $relative = [string]$entry.path
                    if ($keptObsolete.ContainsKey($relative)) {
                        $installed[$relative] = ConvertTo-ManifestRow $entry
                        continue
                    }
                    if (Test-Replaceable $relative) { continue }
                    $installed[$relative] = ConvertTo-ManifestRow $entry
                }
                foreach ($relative in $plan) {
                    $installed[$relative] = Get-Record -Root $P.Root -Relative $relative -Owner 'package' -InstallId $installId
                }
                $entries = foreach ($relative in @($installed.Keys | Sort-Object)) { $installed[$relative] }
                Write-ProtectedFile -Path $P.InstalledManifest -Text ([ordered]@{
                        version = $manifest.Version; install_id = $installId; files = @($entries)
                    } | ConvertTo-Json -Depth 8) -Acl $P.Acl

                $after = @{}
                foreach ($relative in $plan) { $after[$relative] = $expected[$relative] }
                & $writeSet $afterPath $manifest.Version $after
                $journal.phase = 'complete'
                try { Write-ProtectedFile -Path $P.UpgradeJournal -Text ($journal | ConvertTo-Json -Compress) -Acl $P.Acl }
                catch { Note 'journal update failed; the upgrade itself is complete' }
            } catch {
                & $fail $_.Exception.Message
            }

            # Service definitions are derived from code plus configuration. The Xray
            # service must keep pointing at the active generation, not at the configured
            # live path, so Get-V11RunConfigPath decides.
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
                        if (Test-Path -LiteralPath $wrapper -PathType Leaf) { $refreshed[('bin/' + $service + '.exe')] = Get-Record -Root $P.Root -Relative ('bin/' + $service + '.exe') -Owner 'package' -InstallId $installId }
                    }
                    if (Test-Path -LiteralPath $template -PathType Leaf) {
                        $executable = if ($service -eq $P.SupervisorService) { $P.PowerShell } else { $P.Xray }
                        $argumentText = if ($service -eq $P.SupervisorService) { Get-SupervisorArgumentText $P } else { ConvertTo-ProxyArgv @('run', '-config', (Get-V11RunConfigPath -Package $P)) }
                        $description = if ($service -eq $P.SupervisorService) { $P.SupervisorDescription } else { $P.XrayDescription }
                        $assetDirectory = if ($service -eq $P.SupervisorService) { '' } else { $P.XrayAsset }
                        $xml = Get-ServiceDefinitionXml -Package $P -ServiceName $service -Description $description -Executable $executable -ArgumentText $argumentText -XrayAsset $assetDirectory
                        $path = Join-Path $P.Bin ($service + '.xml')
                        if ((-not (Test-Path -LiteralPath $path -PathType Leaf)) -or ([IO.File]::ReadAllText($path) -ne $xml)) {
                            if (-not (Write-V11TextAtomic -Path $path -Text $xml -Acl $P.Acl)) { throw ('cannot write ' + $path) }
                            Note ('re-rendered service definition ' + $service + '.xml; restart the service to apply it')
                        }
                        $refreshed[('bin/' + $service + '.xml')] = Get-Record -Root $P.Root -Relative ('bin/' + $service + '.xml') -Owner 'package' -InstallId $installId
                    }
                } catch { Note ('service definition for ' + $service + ' was not refreshed; run install.ps1 when convenient') }
            }
            if ($refreshed.Count -gt 0) {
                try {
                    $updated = Read-JsonFile -Path $P.InstalledManifest
                    $entryMap = @{}
                    foreach ($entry in @($updated.files)) { $entryMap[[string]$entry.path] = $entry }
                    foreach ($key in $refreshed.Keys) { $entryMap[$key] = $refreshed[$key] }
                    $list = foreach ($key in @($entryMap.Keys | Sort-Object)) { $entryMap[$key] }
                    Write-ProtectedFile -Path $P.InstalledManifest -Text ([ordered]@{ version = (Get-PackageVersion -PackageRoot $P.Root); install_id = $installId; files = @($list) } | ConvertTo-Json -Depth 8) -Acl $P.Acl
                } catch { Note 'service definition records were not updated; install.ps1 recomputes them' }
            }

            [Console]::Out.WriteLine('upgrade: replaced ' + $plan.Count + ' files, version ' + $currentVersion + ' -> ' + (Get-PackageVersion -PackageRoot $P.Root))
            return 0
        } finally {
            $applyLock.Dispose()
        }
    } finally {
        $installLock.Dispose()
    }
}

$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'upgrade: run from an elevated PowerShell'
}
$code = Invoke-UpgradePackage -Source $Source -Prefix $Prefix -DryRun:$DryRun -ScriptRoot $PSScriptRoot
exit ([int]$code)
