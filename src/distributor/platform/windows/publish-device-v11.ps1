# publish-device-v11.ps1 - device-side commit step of the v1.1 publish
# protocol, Windows form. It is the exact counterpart of
# platform/posix/publish-device-v11.sh: same arguments, same bundle layout, same
# ordering, same outcome tokens and exit codes.
#
# The controller has already uploaded the four formal files, bundle.json.tmp and
# this script into a private stage directory below the inbox. This script:
#
#   1. validates every identity value (no separators, no '..', attempt is a
#      lowercase UUIDv4, device/snapshot/engine alphabets);
#   2. refuses an attempt that already has a receipt (attempts are unique), and
#      a stage that is not exactly <inbox>\.stage-<attempt>;
#   3. requires the formal file set to be exactly the four unique members;
#   4. verifies each staged file's sha256 AND size against bundle.json.tmp and
#      recomputes bundle_digest from the staged bytes, independently of the
#      controller (name NUL decimal(size) NUL content NUL ... device=ID NUL
#      engine=VER NUL);
#   5. flushes the staged files and the stage;
#   6. promotes bundle.json.tmp -> bundle.json inside the stage;
#   7. creates <inbox>\bundle-<snapshot>-<attempt>\ (creation is exclusive;
#      an existing name is refused);
#   8. moves each formal file into the bundle directory, verifying its sha256
#      and flushing it;
#   9. moves bundle.json last -- this is the commit -- then flushes it and the
#      bundle directory;
#  10. removes the stage and prints PUBLISH-OK:<attempt>.
#
# bundle.json is the commit marker: a bundle without it is ignored by the
# device. A failure before the marker is moved is a bounded
# PUBLISH-ERROR:<token>; a flush failure after the marker is moved is
# PUBLISH-COMMITTED-UNKNOWN:<attempt> -- the bundle exists and stays claimable,
# so it must never be reported as undelivered. Exit status is 0 only for
# PUBLISH-OK and 1 otherwise (2 for a usage error), exactly like the POSIX
# script.
#
# Durability: Windows has no portable "flush a directory" operation; the device
# package's own v1.1 recorder relies on NTFS journaling the directory entry and
# flushes file contents with FileStream.Flush($true). This script does the same
# for every file it moves, so a failure to force a file's bytes is a real
# failure and is reported as sync-failed / committed-unknown at the same point
# the POSIX script does.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Inbox,
    [Parameter(Mandatory = $true)][string]$Stage,
    [Parameter(Mandatory = $true)][string]$Snapshot,
    [Parameter(Mandatory = $true)][string]$Attempt,
    [Parameter(Mandatory = $true)][string]$Device,
    [Parameter(Mandatory = $true)][string]$Engine,
    [Parameter(Mandatory = $true)][string]$Files
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1

# Bounded token vocabulary. Only these may reach stderr; anything else maps to
# publish-failed, so free-form text can never be parsed as a decision.
$PublishErrorTokens = @(
    'invalid-input', 'publish-failed', 'attempt-collision', 'bundle-exists',
    'hash-mismatch', 'hash-failed', 'missing-file', 'missing-manifest',
    'invalid-manifest', 'device-mismatch', 'snapshot-mismatch', 'move-failed',
    'commit-failed', 'invalid-inbox', 'invalid-stage', 'receipt-unreadable',
    'invalid-snapshot', 'invalid-attempt', 'invalid-device', 'sync-failed',
    'size-failed', 'size-mismatch', 'digest-failed', 'digest-mismatch'
)
$BundleFiles = @('snapshot.json', 'devices.json', 'rules.json', 'run.json')

function Fail([string]$Token, [int]$Code = 1) {
    if ($PublishErrorTokens -notcontains $Token) { $Token = 'publish-failed' }
    try { [Console]::Error.WriteLine('PUBLISH-ERROR:' + $Token) } catch { }
    exit $Code
}

function Fail-CommittedUnknown {
    try { [Console]::Error.WriteLine('PUBLISH-COMMITTED-UNKNOWN:' + $Attempt) } catch { }
    exit 1
}

function Test-PlainFile([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    try {
        if (-not [IO.File]::Exists($Path)) { return $false }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (-not $item.PSIsContainer) -and
            (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

function Test-PlainDirectory([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    try {
        if (-not [IO.Directory]::Exists($Path)) { return $false }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return $item.PSIsContainer -and
            (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

# Truthful absence for every cleanup below. The publisher may only treat a
# path as gone when the provider says ObjectNotFound; any other failure is
# reported and ends the run non-zero, because a half-removed stage or bundle is
# exactly what must never be reported as successful.
function Test-PathAbsent([string]$Path, [string]$Label) {
    try {
        $null = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return $false
    } catch [System.Management.Automation.ItemNotFoundException] {
        return $true
    } catch {
        $category = 'undetermined'
        try { $category = [string]$_.CategoryInfo.Category } catch { $category = 'undetermined' }
        if ($category -eq 'ObjectNotFound') { return $true }
        [Console]::Error.WriteLine('publish: ' + $Label + '-unverifiable: ' + $Path +
                                  ' (category=' + $category + '): ' + [string]$_.Exception.Message)
        Fail 'commit-failed'
        return $false
    }
}

# Remove a path and prove it is gone. Used for the digest scratch file, the
# private stage and the placeholder bundle; a removal that does not complete is
# reported and thrown so the caller fails instead of publishing a leftover.
function Remove-PathStrict([string]$Path, [string]$Label) {
    if (Test-PathAbsent $Path $Label) { return }
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    } catch [System.Management.Automation.ItemNotFoundException] {
        return
    } catch {
        [Console]::Error.WriteLine('publish: ' + $Label + '-failed: ' + $Path + ': ' +
                                  [string]$_.Exception.Message)
        throw
    }
    if (-not (Test-PathAbsent $Path $Label)) {
        [Console]::Error.WriteLine('publish: ' + $Label + '-failed: ' + $Path +
                                  ': still exists after removal')
        throw ('publish: ' + $Label + '-failed: ' + $Path)
    }
}

# Roll back the placeholder bundle after a failure. The publish outcome token is
# the caller's; a rollback that cannot be completed is reported and becomes a
# non-zero exit of its own, so a half-built bundle is never left looking
# claimable.
function Remove-Rollback([string]$Path) {
    try {
        Remove-PathStrict $Path 'bundle-rollback'
    } catch {
        [Console]::Error.WriteLine('publish: cleanup-failed: ' + $Path + ': ' +
                                  [string]$_.Exception.Message)
        Fail 'commit-failed'
    }
}

# Force one file's bytes to disk. A closed handle proves the write completed; a
# failed Flush($true) means the bytes may not survive a power cut.
function Sync-File([string]$Path) {
    if (-not (Test-PlainFile $Path)) { throw 'sync-failed' }
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite,
                                  [IO.FileShare]::ReadWrite)
        $stream.Flush($true)
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Sync-Path([string]$Path, [bool]$IsDirectory) {
    if ($IsDirectory) {
        # NTFS journals the directory entry of a completed Move/CreateDirectory.
        # There is no portable directory flush; mirror the device recorder and
        # treat a real directory here as the durable form. A missing directory
        # is still a failure.
        if (-not (Test-PlainDirectory $Path)) { throw 'sync-failed' }
        return
    }
    Sync-File $Path
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path -ErrorAction Stop).Hash.ToLowerInvariant()
}

# bundle_digest over the staged bytes, in the exact stream of design v6 s3.
# Creation of the scratch file, every write into it and the hash over it are
# one unit: whatever fails, the finally below removes the file before the
# failure leaves this function. The file lives in the staged directory, so a
# leftover would be published as an unlisted file and break the bundle; a
# cleanup that does not complete is reported and thrown.
function Get-BundleDigest([string]$Directory, [string[]]$Names) {
    $sorted = [string[]]@($Names)
    try {
        [Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    } catch {
        $sorted = [string[]]@($Names | Sort-Object -CaseSensitive)
    }
    $temp = Join-Path $Directory ('.digest-' + [guid]::NewGuid().ToString('N'))
    $hex = ''
    try {
        $stream = $null
        try {
            $stream = [IO.File]::Open($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
                                      [IO.FileShare]::None)
            foreach ($name in $sorted) {
                $path = Join-Path $Directory $name
                $size = [string]((Get-Item -LiteralPath $path -Force -ErrorAction Stop).Length)
                $nameBytes = [Text.Encoding]::UTF8.GetBytes($name)
                $sizeBytes = [Text.Encoding]::ASCII.GetBytes($size)
                $stream.Write($nameBytes, 0, $nameBytes.Length)
                $stream.WriteByte(0)
                $stream.Write($sizeBytes, 0, $sizeBytes.Length)
                $stream.WriteByte(0)
                $input = [IO.File]::OpenRead($path)
                try { $input.CopyTo($stream) } finally { $input.Dispose() }
                $stream.WriteByte(0)
            }
            $deviceBytes = [Text.Encoding]::UTF8.GetBytes('device=' + $Device)
            $stream.Write($deviceBytes, 0, $deviceBytes.Length)
            $stream.WriteByte(0)
            $engineBytes = [Text.Encoding]::UTF8.GetBytes('engine=' + $Engine)
            $stream.Write($engineBytes, 0, $engineBytes.Length)
            $stream.WriteByte(0)
            $stream.Flush($true)
        } finally {
            if ($stream) { $stream.Dispose() }
        }
        $hex = Get-Sha256 $temp
    } finally {
        try {
            Remove-PathStrict $temp 'temp-digest-cleanup'
        } catch {
            [Console]::Error.WriteLine('publish: temp-digest-cleanup-failed: ' + $temp +
                                      ': ' + [string]$_.Exception.Message)
            throw
        }
    }
    return 'sha256:' + $hex
}

# ---- 1. identity values ----------------------------------------------------
if ($Snapshot -notmatch '^v[0-9]+-[0-9a-f]{12}$') { Fail 'invalid-snapshot' }
if ($Attempt -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$') {
    Fail 'invalid-attempt'
}
if ($Device -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$') { Fail 'invalid-device' }
if ($Engine -notmatch '^[A-Za-z0-9._+-]{1,64}$') { Fail 'invalid-input' }
try {
    $inboxPath = [IO.Path]::GetFullPath($Inbox)
    $stagePath = [IO.Path]::GetFullPath($Stage)
} catch { Fail 'invalid-input' }
if (-not (Test-PlainDirectory $inboxPath)) { Fail 'invalid-inbox' }
if ($inboxPath -match '(^|[\\/])\.\.([\\/]|$)') { Fail 'invalid-inbox' }
$expectedStage = [IO.Path]::GetFullPath((Join-Path $inboxPath ('.stage-' + $Attempt)))
if (-not [string]::Equals($stagePath, $expectedStage, [StringComparison]::OrdinalIgnoreCase)) {
    Fail 'invalid-stage'
}
if (-not (Test-PlainDirectory $stagePath)) { Fail 'invalid-stage' }
$statePath = [IO.Path]::GetFullPath((Join-Path $inboxPath '..\state'))

# ---- 2. attempt collision --------------------------------------------------
$receiptPath = Join-Path $statePath ('receipts\' + $Attempt + '.json')
if ([IO.File]::Exists($receiptPath) -or [IO.Directory]::Exists($receiptPath)) {
    Fail 'attempt-collision'
}
$targetName = 'bundle-' + $Snapshot + '-' + $Attempt
$targetPath = Join-Path $inboxPath $targetName
if ([IO.File]::Exists($targetPath) -or [IO.Directory]::Exists($targetPath)) { Fail 'bundle-exists' }

# ---- 3. formal file set ----------------------------------------------------
$names = @($Files -split '\s+' | Where-Object { $_ -ne '' })
if ($names.Count -ne 4) { Fail 'invalid-manifest' }
$seen = @{}
foreach ($name in $names) {
    if ($BundleFiles -cnotcontains $name) { Fail 'invalid-manifest' }
    if ($seen.ContainsKey($name)) { Fail 'invalid-manifest' }
    $seen[$name] = $true
}
if ($seen.Count -ne 4) { Fail 'invalid-manifest' }

# ---- 4. verify the staged bytes against bundle.json.tmp --------------------
$tempManifest = Join-Path $stagePath 'bundle.json.tmp'
if (-not (Test-PlainFile $tempManifest)) { Fail 'missing-manifest' }
try {
    $manifest = Get-Content -LiteralPath $tempManifest -Raw -ErrorAction Stop | ConvertFrom-Json
} catch { Fail 'invalid-manifest' }
if ($null -eq $manifest -or $null -eq $manifest.files) { Fail 'invalid-manifest' }
$manifestFiles = @($manifest.files)
if ($manifestFiles.Count -ne 4) { Fail 'invalid-manifest' }
$manifestNames = @()
foreach ($entry in $manifestFiles) {
    $name = [string]$entry.name
    if ($BundleFiles -cnotcontains $name) { Fail 'invalid-manifest' }
    $want = [string]$entry.sha256
    if ($want -notmatch '^[0-9a-f]{64}$') { Fail 'invalid-manifest' }
    if ($null -eq $entry.size -or ([string]$entry.size) -notmatch '^[0-9]+$') { Fail 'invalid-manifest' }
    $wantSize = [int64]$entry.size
    $staged = Join-Path $stagePath $name
    if (-not (Test-PlainFile $staged)) { Fail 'missing-file' }
    try { $got = Get-Sha256 $staged } catch { Fail 'hash-failed' }
    if ($got -ne $want) { Fail 'hash-mismatch' }
    $gotSize = (Get-Item -LiteralPath $staged -Force).Length
    if ($gotSize -ne $wantSize) { Fail 'size-mismatch' }
    $manifestNames += $name
}
if (@($manifestNames | Sort-Object -Unique).Count -ne 4) { Fail 'invalid-manifest' }

try {
    $declared = [string]$manifest.bundle_digest
    $manifestDevice = [string]$manifest.device_id
    $manifestSnapshot = [string]$manifest.snapshot_id
    $manifestAttempt = [string]$manifest.attempt_id
} catch { Fail 'invalid-manifest' }
if ($declared -notmatch '^sha256:[0-9a-f]{64}$') { Fail 'invalid-manifest' }
if ($manifestDevice -cne $Device) { Fail 'device-mismatch' }
if ($manifestSnapshot -cne $Snapshot) { Fail 'snapshot-mismatch' }
if ($manifestAttempt -cne $Attempt) { Fail 'invalid-manifest' }

try { $recomputed = Get-BundleDigest $stagePath $names } catch { Fail 'digest-failed' }
if ($recomputed -cne $declared) { Fail 'digest-mismatch' }

# ---- 5. flush the staged files and the stage -------------------------------
foreach ($name in $names) {
    try { Sync-Path (Join-Path $stagePath $name) $false } catch { Fail 'sync-failed' }
}
try { Sync-Path $tempManifest $false } catch { Fail 'sync-failed' }
try { Sync-Path $stagePath $true } catch { Fail 'sync-failed' }

# ---- 6. promote the manifest inside the stage ------------------------------
$stageManifest = Join-Path $stagePath 'bundle.json'
try {
    [IO.File]::Move($tempManifest, $stageManifest)
} catch { Fail 'commit-failed' }
try { Sync-File $stageManifest } catch { Fail 'sync-failed' }

# ---- 7. exclusive placeholder ----------------------------------------------
# CreateDirectory returns an existing directory instead of failing, so the
# placeholder is only accepted when it is fresh and still empty.
if ([IO.Directory]::Exists($targetPath) -or [IO.File]::Exists($targetPath)) { Fail 'bundle-exists' }
try {
    $null = [IO.Directory]::CreateDirectory($targetPath)
} catch { Fail 'bundle-exists' }
if (-not (Test-PlainDirectory $targetPath)) { Fail 'commit-failed' }
if (@(Get-ChildItem -LiteralPath $targetPath -Force).Count -ne 0) {
    Remove-Rollback $targetPath
    Fail 'bundle-exists'
}

# ---- 8. move the formal files, verifying and flushing each ------------------
foreach ($name in $names) {
    if ($BundleFiles -cnotcontains $name) { Fail 'invalid-manifest' }
    $source = Join-Path $stagePath $name
    if (-not (Test-PlainFile $source)) {
        Remove-Rollback $targetPath
        Fail 'missing-file'
    }
    try {
        $want = [string](@($manifest.files) | Where-Object { $_.name -ceq $name } | Select-Object -First 1).sha256
    } catch { $want = '' }
    if ($want -notmatch '^[0-9a-f]{64}$') {
        Remove-Rollback $targetPath
        Fail 'invalid-manifest'
    }
    $destination = Join-Path $targetPath $name
    try {
        [IO.File]::Move($source, $destination)
    } catch {
        Remove-Rollback $targetPath
        Fail 'move-failed'
    }
    if (-not (Test-PlainFile $destination)) {
        Remove-Rollback $targetPath
        Fail 'move-failed'
    }
    try { $got = Get-Sha256 $destination } catch { Fail 'hash-failed' }
    if ($got -ne $want) {
        Remove-Rollback $targetPath
        Fail 'hash-mismatch'
    }
    try { Sync-File $destination } catch {
        Remove-Rollback $targetPath
        Fail 'sync-failed'
    }
}

# ---- 9. bundle.json last: this is the commit -------------------------------
try {
    [IO.File]::Move($stageManifest, (Join-Path $targetPath 'bundle.json'))
} catch {
    Remove-Rollback $targetPath
    Fail 'commit-failed'
}
# From this instant the bundle is complete and claimable.
try { Sync-File (Join-Path $targetPath 'bundle.json') } catch { Fail-CommittedUnknown }
try { Sync-Path $targetPath $true } catch { Fail-CommittedUnknown }
try { Sync-Path $inboxPath $true } catch { Fail-CommittedUnknown }

# ---- 10. drop the stage and report -----------------------------------------
# The stage is device-side scratch. A stage that cannot be removed is reported
# and ends the run non-zero; the bundle itself is already committed, so it is
# reported as committed-unknown (it must never be called undelivered).
try {
    Remove-PathStrict $stagePath 'stage-cleanup'
} catch {
    [Console]::Error.WriteLine('publish: cleanup-failed: ' + $stagePath + ': ' +
                              [string]$_.Exception.Message)
    Fail-CommittedUnknown
}
try { Sync-Path $inboxPath $true } catch { Fail-CommittedUnknown }
[Console]::Out.WriteLine('PUBLISH-OK:' + $Attempt)
exit 0
