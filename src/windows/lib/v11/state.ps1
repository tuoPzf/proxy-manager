# lib/v11/state.ps1 - state layout, records and receipts (design v6 2.1/2.6,
# v7 items 3/10/11).
#
# Layout (under paths.state):
#   install-id                     32 hex, created once by install
#   installed                      {"gen":"...","at":"..."} after the first commit
#   applied.json last-good.json active
#   generations\<gen>\config.json  protected ACL, never rewritten
#   generations\<gen>\meta.json    config hash, identity of the inputs
#   pending.json claim.json
#   receipts\<attempt>.json        create-once; receipt-latest.json is a copy
#   attempts.log                   rebuildable index over receipts
#   barriers\<attempt> quarantine\<attempt>\ freeze attention diagnostics
#   work-<attempt> apply.lock
#   base-config.json               device-owned base config (first bundle)
#   params                         platform params byte string
#
# Every record is written through a same-directory temporary file whose stream
# is flushed with Flush($true) before the rename, so a reader sees either the
# previous bytes or the complete new bytes. A failed flush is a failed write:
# reporting "ok" for a record that may not survive a power cut is forbidden.
#
# Receipts are create-once. The only mechanism used is File.Move onto a name
# that must not exist: if the name is already there the write returns 3, the
# winner's bytes are untouched, and a diagnostic is dropped under diagnostics\.
# Nothing ever deletes an existing receipt.
#
# This file calls the ACL helpers from lib/acl.ps1 (Set-ProtectedFile /
# Set-ProtectedDirectory / New-ProtectedDirectory); every entry point loads
# acl.ps1 before it.

# 'applied-degraded' is retained only so a 1.1.x committed record remains
# readable after upgrade; this version has no network-quality gate and never
# produces it.
$script:V11Results = @('applied', 'applied-degraded', 'skipped', 'failed', 'disabled')
$script:V11Errors = @('conflict', 'invalid-bundle', 'version-regression', 'unknown',
    'pre-commit', 'rolled-back', 'rollback-unconfirmed', 'attempt-collision',
    'invalid-input', 'invalid-state', 'pending-unresolved', 'measure-failed')
$script:V11AttemptPattern = '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
$script:V11SnapshotPattern = '^v[0-9]+-[0-9a-f]{12}$'
$script:V11GenerationPattern = '^[0-9a-f]{16}$'
$script:V11DigestPattern = '^sha256:[0-9a-f]{64}$'
$script:V11AtPattern = '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
$script:V11DevicePattern = '^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$'

function Get-V11Now {
    return [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# ConvertFrom-Json on newer PowerShell can turn the stored ISO timestamp into a
# DateTime object; format it back before the fixed-pattern check.
function ConvertTo-V11AtText {
    param($Value)
    if ($Value -is [DateTime]) {
        return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    return [string]$Value
}

# Boot identity for the claim record. It is a diagnostic only - the lock is the
# kernel's, not a PID/boot record - so an unavailable answer is not fatal.
function Get-V11BootId {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return $os.LastBootUpTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    } catch {
        return 'unknown'
    }
}

function Test-V11AttemptId { param([string]$Value) return ($Value -match $script:V11AttemptPattern) }
function Test-V11SnapshotId { param([string]$Value) return ($Value -match $script:V11SnapshotPattern) }
function Test-V11GenerationId { param([string]$Value) return ($Value -match $script:V11GenerationPattern) }
function Test-V11DigestValue { param([string]$Value) return ($Value -match $script:V11DigestPattern) }

# A plain regular file: present, not a directory, not a reparse point.
function Test-V11PlainFile {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    try {
        if (-not [IO.File]::Exists($Path)) { return $false }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (-not $item.PSIsContainer) -and
            (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

function Test-V11PlainDirectory {
    param([string]$Path)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    try {
        if (-not [IO.Directory]::Exists($Path)) { return $false }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return $item.PSIsContainer -and
            (-not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint))
    } catch { return $false }
}

# Truthful absence. A cleanup may only claim "it is not there" when the
# provider says so (ObjectNotFound / ItemNotFoundException); any other failure -
# access denied, a share violation, a provider error - means the path may still
# exist, so it is reported and the caller fails instead of continuing as if the
# object were gone. Never decides from an exception message.
function Test-V11PathAbsent {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Label = 'cleanup'
    )
    try {
        $null = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return $false
    } catch [System.Management.Automation.ItemNotFoundException] {
        return $true
    } catch {
        $category = 'undetermined'
        try { $category = [string]$_.CategoryInfo.Category } catch { $category = 'undetermined' }
        if ($category -eq 'ObjectNotFound') { return $true }
        [Console]::Error.WriteLine('v11: ' + $Label + '-unverifiable: ' + $Path +
                                  ' (category=' + $category + '): ' + [string]$_.Exception.Message)
        throw
    }
}

# Remove a state object and prove it is gone. A removal that does not complete
# is reported and thrown: silently keeping a claimed directory, a work copy or
# a claim record would let the next run act on evidence that should be gone.
function Remove-V11Path {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Label = 'cleanup'
    )
    if (Test-V11PathAbsent -Path $Path -Label $Label) { return }
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
    } catch [System.Management.Automation.ItemNotFoundException] {
        return
    } catch {
        [Console]::Error.WriteLine('v11: ' + $Label + '-failed: ' + $Path + ': ' + [string]$_.Exception.Message)
        throw
    }
    if (-not (Test-V11PathAbsent -Path $Path -Label $Label)) {
        [Console]::Error.WriteLine('v11: ' + $Label + '-failed: ' + $Path + ': still exists after removal')
        throw ('v11: ' + $Label + '-failed: ' + $Path)
    }
}

# ------------------------------------------------------------ atomic writes
function Write-V11BytesAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [byte[]]$Bytes,
        [hashtable]$Acl
    )
    $directory = Split-Path -Path $Path -Parent
    if (-not (Test-V11PlainDirectory $directory)) { return $false }
    if ([IO.Directory]::Exists($Path)) { return $false }
    if ([IO.File]::Exists($Path) -and -not (Test-V11PlainFile $Path)) { return $false }
    $temporary = Join-Path $directory ('.v11-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $stream = $null
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        if ($null -ne $Bytes -and $Bytes.Length -gt 0) { $stream.Write($Bytes, 0, $Bytes.Length) }
        $stream.Flush($true)
        $stream.Dispose(); $stream = $null
        if ($Acl) { Set-ProtectedFile -Path $temporary -Acl $Acl }
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temporary, $Path)
        }
        $temporary = $null
        if ($Acl) { Set-ProtectedFile -Path $Path -Acl $Acl }
        return $true
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($temporary -and [IO.File]::Exists($temporary)) {
            try { [IO.File]::Delete($temporary) } catch { }
        }
    }
}

function Write-V11TextAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Text,
        [hashtable]$Acl
    )
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes([string]$Text)
    return (Write-V11BytesAtomic -Path $Path -Bytes $bytes -Acl $Acl)
}

function Write-V11JsonAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value,
        [hashtable]$Acl
    )
    $text = ConvertTo-Json -InputObject $Value -Depth 8 -Compress
    return (Write-V11TextAtomic -Path $Path -Text ($text + "`n") -Acl $Acl)
}

# Create-once publish. 0 created, 3 target already exists (untouched), 1 failed.
function New-V11FileOnce {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Target
    )
    if (-not (Test-V11PlainFile $Source)) { return 1 }
    if ([IO.File]::Exists($Target) -or [IO.Directory]::Exists($Target)) { return 3 }
    try {
        [IO.File]::Move($Source, $Target)
        return 0
    } catch [IO.IOException] {
        if ([IO.File]::Exists($Target) -or [IO.Directory]::Exists($Target)) { return 3 }
        return 1
    } catch {
        return 1
    }
}

function Read-V11JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-V11PlainFile $Path)) { throw 'state: not a plain JSON file' }
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'state: empty JSON file' }
    try { return (ConvertFrom-Json -InputObject $text) } catch { throw 'state: invalid JSON' }
}

# ------------------------------------------------------------- install state
function Get-V11InstallId {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'install-id'
    if (-not (Test-V11PlainFile $path)) { return $null }
    $line = [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8) | Select-Object -First 1
    if ($null -eq $line) { return $null }
    $line = $line.Trim()
    if ($line -notmatch '^[0-9a-f]{32}$') { return $null }
    return $line
}

function New-V11InstallId {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [hashtable]$Acl
    )
    $existing = Get-V11InstallId $State
    if ($existing) { return $existing }
    $bytes = [byte[]]::new(16)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $value = Get-V11HexFromBytes $bytes
    if (-not (Write-V11TextAtomic -Path (Join-Path $State 'install-id') -Text ($value + "`n") -Acl $Acl)) {
        throw 'state: cannot write install-id'
    }
    return $value
}

# Creates the tree and the lock file. The lock file is an init object: it is
# created here, never by a transaction, so a frozen device cannot grow one.
function Initialize-V11State {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [hashtable]$Acl
    )
    if (-not [IO.Directory]::Exists($State)) {
        New-ProtectedDirectory -Path $State -Acl $Acl
    } elseif (-not (Test-V11PlainDirectory $State)) {
        throw 'state: not a plain state directory'
    }
    foreach ($name in @('receipts', 'generations', 'barriers', 'quarantine', 'diagnostics')) {
        $path = Join-Path $State $name
        if (-not [IO.Directory]::Exists($path)) {
            New-ProtectedDirectory -Path $path -Acl $Acl
        } elseif (-not (Test-V11PlainDirectory $path)) {
            throw ('state: not a plain directory: ' + $name)
        }
    }
    $lock = Join-Path $State 'apply.lock'
    if (-not [IO.File]::Exists($lock)) {
        $stream = $null
        try {
            $stream = [IO.File]::Open($lock, [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $stream.Flush($true)
        } finally {
            if ($stream) { $stream.Dispose() }
        }
        if ($Acl) { Set-ProtectedFile -Path $lock -Acl $Acl }
    } elseif (-not (Test-V11PlainFile $lock)) {
        throw 'state: apply.lock is not a plain file'
    }
    return $true
}

function Get-V11Installed {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'installed'
    if (-not (Test-V11PlainFile $path)) { return $null }
    try { return (Read-V11JsonFile $path) } catch { return $null }
}

function Test-V11InstalledOk {
    param([Parameter(Mandatory = $true)][string]$State)
    $doc = Get-V11Installed $State
    if ($null -eq $doc) { return $false }
    return (Test-V11GenerationId ([string]$doc.gen))
}

function Write-V11Installed {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [Parameter(Mandatory = $true)][string]$Generation,
        [hashtable]$Acl
    )
    if (-not (Test-V11GenerationId $Generation)) { return $false }
    return (Write-V11JsonAtomic -Path (Join-Path $State 'installed') -Value ([ordered]@{
                gen = $Generation; at = (Get-V11Now)
            }) -Acl $Acl)
}

# ------------------------------------------------------------ active/applied
function Get-V11ActiveGeneration {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'active'
    if (-not (Test-V11PlainFile $path)) { return '' }
    $line = ([IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8) | Select-Object -First 1)
    if ($null -eq $line) { return '' }
    $line = $line.Trim()
    if (-not (Test-V11GenerationId $line)) { return '' }
    return $line
}

function Set-V11ActiveGeneration {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [Parameter(Mandatory = $true)][string]$Generation,
        [hashtable]$Acl
    )
    if (-not (Test-V11GenerationId $Generation)) { return $false }
    return (Write-V11TextAtomic -Path (Join-Path $State 'active') -Text ($Generation + "`n") -Acl $Acl)
}

function Clear-V11ActiveGeneration {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'active'
    if (-not [IO.File]::Exists($path)) { return $true }
    try { [IO.File]::Delete($path); return $true } catch { return $false }
}

function Get-V11AppliedRecord {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'applied.json'
    if (-not (Test-V11PlainFile $path)) { return $null }
    try { return (Read-V11JsonFile $path) } catch { return $null }
}

function Test-V11AppliedOk {
    param([Parameter(Mandatory = $true)][string]$State)
    $doc = Get-V11AppliedRecord $State
    if ($null -eq $doc) { return $false }
    return (
        ($doc.schema -eq 1) -and
        (Test-V11GenerationId ([string]$doc.gen)) -and
        (Test-V11SnapshotId ([string]$doc.snapshot_id)) -and
        ([string]$doc.version -match '^[0-9]{1,9}$') -and
        ([string]$doc.device_id -match $script:V11DevicePattern) -and
        (Test-V11AttemptId ([string]$doc.attempt)) -and
        (Test-V11DigestValue ([string]$doc.bundle_digest)) -and
        (Test-V11DigestValue ([string]$doc.local_inputs_digest)) -and
        ($script:V11Results -contains [string]$doc.result) -and
        ([string]$doc.result -in @('applied', 'applied-degraded'))
    )
}

# none | ok | invalid. A non-file object at the path is invalid: the commit
# record may or may not name this attempt, so nothing may be rolled back.
function Get-V11AppliedState {
    param([Parameter(Mandatory = $true)][string]$State)
    $path = Join-Path $State 'applied.json'
    if (-not [IO.File]::Exists($path) -and -not [IO.Directory]::Exists($path)) { return 'none' }
    if (Test-V11AppliedOk $State) { return 'ok' }
    return 'invalid'
}

function Write-V11AppliedRecord {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [Parameter(Mandatory = $true)][string]$Generation,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][int]$Version,
        [Parameter(Mandatory = $true)][string]$BundleDigest,
        [Parameter(Mandatory = $true)][string]$LocalDigest,
        [Parameter(Mandatory = $true)][string]$Device,
        [Parameter(Mandatory = $true)][string]$Result,
        [hashtable]$Acl
    )
    $record = [ordered]@{
        schema              = 1
        device_id           = $Device
        snapshot_id         = $Snapshot
        version             = $Version
        gen                 = $Generation
        attempt             = $Attempt
        bundle_digest       = $BundleDigest
        local_inputs_digest = $LocalDigest
        result              = $Result
        at                  = (Get-V11Now)
    }
    if (-not (Write-V11JsonAtomic -Path (Join-Path $State 'applied.json') -Value $record -Acl $Acl)) { return $false }
    # last-good is a convenience copy of the last committed record; losing it is
    # not a failed commit, but writing the applied record is.
    $null = Write-V11JsonAtomic -Path (Join-Path $State 'last-good.json') -Value $record -Acl $Acl
    return $true
}

# -------------------------------------------------------------- generations
function Get-V11GenerationDirectory {
    param([string]$State, [string]$Generation)
    return (Join-Path (Join-Path $State 'generations') $Generation)
}

function Get-V11GenerationConfigPath {
    param([string]$State, [string]$Generation)
    return (Join-Path (Get-V11GenerationDirectory $State $Generation) 'config.json')
}

function Get-V11GenerationMetaPath {
    param([string]$State, [string]$Generation)
    return (Join-Path (Get-V11GenerationDirectory $State $Generation) 'meta.json')
}

function Test-V11GenerationExists {
    param([string]$State, [string]$Generation)
    if (-not (Test-V11GenerationId $Generation)) { return $false }
    $directory = Get-V11GenerationDirectory $State $Generation
    return (Test-V11PlainDirectory $directory) -and
        (Test-V11PlainFile (Join-Path $directory 'config.json')) -and
        (Test-V11PlainFile (Join-Path $directory 'meta.json'))
}

# The meta must name the directory, carry a well-formed snapshot, and its
# config hash must still match the config bytes. Anything else is corruption.
function Test-V11GenerationMetaOk {
    param([string]$State, [string]$Generation, [string]$Snapshot)
    if (-not (Test-V11GenerationExists $State $Generation)) { return $false }
    $meta = $null
    try { $meta = Read-V11JsonFile (Get-V11GenerationMetaPath $State $Generation) } catch { return $false }
    if ([string]$meta.gen -ne $Generation) { return $false }
    if (-not (Test-V11SnapshotId ([string]$meta.snapshot_id))) { return $false }
    if ($Snapshot -and [string]$meta.snapshot_id -ne $Snapshot) { return $false }
    $want = [string]$meta.config_sha256
    if ($want -notmatch '^[0-9a-f]{64}$') { return $false }
    try {
        $got = Get-V11FileSha256Hex (Get-V11GenerationConfigPath $State $Generation)
    } catch { return $false }
    return ($got -ceq $want)
}

# mkdir is the atomic create: an existing generation directory is a failure, so
# two runs can never half-write the same generation.
function New-V11Generation {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [Parameter(Mandatory = $true)][string]$Generation,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][string]$BundleDigest,
        [Parameter(Mandatory = $true)][string]$LocalDigest,
        [Parameter(Mandatory = $true)][string]$Device,
        [Parameter(Mandatory = $true)][string]$Engine,
        [Parameter(Mandatory = $true)][string]$Platform,
        [Parameter(Mandatory = $true)][string]$ConfigFile,
        [hashtable]$Acl
    )
    if (-not (Test-V11GenerationId $Generation)) { return $false }
    if (-not (Test-V11PlainFile $ConfigFile)) { return $false }
    $root = Join-Path $State 'generations'
    if (-not (Test-V11PlainDirectory $root)) { return $false }
    $final = Join-Path $root $Generation
    if ([IO.Directory]::Exists($final) -or [IO.File]::Exists($final)) { return $false }
    try {
        New-ProtectedDirectory -Path $final -Acl $Acl
    } catch { return $false }
    try {
        $configBytes = [IO.File]::ReadAllBytes($ConfigFile)
        $configHash = Get-V11Sha256HexBytes $configBytes
        if (-not (Write-V11BytesAtomic -Path (Join-Path $final 'config.json') -Bytes $configBytes -Acl $Acl)) {
            throw 'generation: config write failed'
        }
        $meta = [ordered]@{
            schema              = 1
            gen                 = $Generation
            attempt             = $Attempt
            device_id           = $Device
            snapshot_id         = $Snapshot
            bundle_digest       = $BundleDigest
            local_inputs_digest = $LocalDigest
            config_sha256       = $configHash
            engine_version      = $Engine
            platform            = $Platform
            at                  = (Get-V11Now)
        }
        if (-not (Write-V11JsonAtomic -Path (Join-Path $final 'meta.json') -Value $meta -Acl $Acl)) {
            throw 'generation: meta write failed'
        }
        return $true
    } catch {
        try { Remove-Item -LiteralPath $final -Recurse -Force } catch { }
        return $false
    }
}

# 0 removed or absent, 2 refused because it is the active generation, 1 failed.
function Remove-V11GenerationIfInactive {
    param([string]$State, [string]$Generation)
    if (-not (Test-V11GenerationId $Generation)) { return 1 }
    if ((Get-V11ActiveGeneration $State) -eq $Generation) { return 2 }
    $directory = Get-V11GenerationDirectory $State $Generation
    if (-not [IO.Directory]::Exists($directory)) { return 0 }
    if (-not (Test-V11PlainDirectory $directory)) { return 1 }
    try {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction Stop
        return 0
    } catch { return 1 }
}

# config path a service definition must point at: the active generation when
# there is one, otherwise the configured live path (install time).
function Get-V11RunConfigPath {
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    $active = Get-V11ActiveGeneration $Package.State
    if ($active) {
        $config = Get-V11GenerationConfigPath $Package.State $active
        if (Test-V11PlainFile $config) { return $config }
    }
    return [string]$Package.Config
}

# ------------------------------------------------------------------- claim
function Get-V11ClaimRecord {
    param([string]$State)
    $path = Join-Path $State 'claim.json'
    if (-not (Test-V11PlainFile $path)) { return $null }
    try { return (Read-V11JsonFile $path) } catch { return $null }
}

function Write-V11ClaimRecord {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][string]$Directory
    )
    $record = [ordered]@{
        schema              = 1
        attempt             = $Attempt
        snapshot_id         = $Snapshot
        dir                 = $Directory
        device_id           = $Package.Device
        gen                 = $null
        bundle_digest       = $null
        local_inputs_digest = $null
        pid                 = $PID
        boot_id             = (Get-V11BootId)
        at                  = (Get-V11Now)
    }
    return (Write-V11JsonAtomic -Path (Join-Path $Package.State 'claim.json') -Value $record -Acl $Package.Acl)
}

# Extend the claim with the transaction identity once the digests are known.
# Only a claim that still names the same attempt and directory may be extended.
function Add-V11ClaimIdentity {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Generation,
        [Parameter(Mandatory = $true)][string]$BundleDigest,
        [Parameter(Mandatory = $true)][string]$LocalDigest
    )
    $current = Get-V11ClaimRecord $Package.State
    if ($null -eq $current) { return $false }
    if ([string]$current.attempt -ne $Attempt) { return $false }
    if ([string]$current.dir -ne $Directory) {
        # The record is written before the bundle directory is renamed from
        # bundle-<snapshot>-<attempt> to claimed-<attempt>. Extending the claim
        # must accept exactly that migration (same inbox, same attempt and
        # snapshot) and refuse every other path.
        $expectedOld = Join-Path $Package.Inbox ('bundle-' + $Snapshot + '-' + $Attempt)
        $expectedNew = Join-Path $Package.Inbox ('claimed-' + $Attempt)
        $oldOk = ([string]$current.dir).Equals($expectedOld, [StringComparison]::OrdinalIgnoreCase)
        $newOk = $Directory.Equals($expectedNew, [StringComparison]::OrdinalIgnoreCase)
        if (-not ($oldOk -and $newOk)) { return $false }
    }
    $record = [ordered]@{
        schema              = 1
        attempt             = $Attempt
        snapshot_id         = $Snapshot
        dir                 = $Directory
        device_id           = $Package.Device
        gen                 = $Generation
        bundle_digest       = $BundleDigest
        local_inputs_digest = $LocalDigest
        pid                 = $PID
        boot_id             = (Get-V11BootId)
        at                  = (Get-V11Now)
    }
    return (Write-V11JsonAtomic -Path (Join-Path $Package.State 'claim.json') -Value $record -Acl $Package.Acl)
}

# All six identity fields, or nothing. A caller that cannot get this line must
# freeze and keep the evidence.
function Get-V11ClaimEvidence {
    param([string]$State, [string]$Attempt)
    $claim = Get-V11ClaimRecord $State
    if ($null -eq $claim) { return $null }
    if ([string]$claim.attempt -ne $Attempt) { return $null }
    $snapshot = [string]$claim.snapshot_id
    $device = [string]$claim.device_id
    $generation = [string]$claim.gen
    $bundle = [string]$claim.bundle_digest
    $local = [string]$claim.local_inputs_digest
    if (-not (Test-V11SnapshotId $snapshot)) { return $null }
    if ([string]::IsNullOrEmpty($device)) { return $null }
    if (-not (Test-V11GenerationId $generation)) { return $null }
    if (-not (Test-V11DigestValue $bundle)) { return $null }
    if (-not (Test-V11DigestValue $local)) { return $null }
    return [pscustomobject]@{
        attempt = $Attempt; snapshot = $snapshot; device = $device
        gen = $generation; bundle = $bundle; local = $local
    }
}

# ----------------------------------------------------------------- pending
function Write-V11PendingRecord {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$Stage,
        [string]$GenerationOld,
        [Parameter(Mandatory = $true)][string]$GenerationNew,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][int]$Version,
        [Parameter(Mandatory = $true)][string]$BundleDigest,
        [Parameter(Mandatory = $true)][string]$LocalDigest
    )
    $record = [ordered]@{
        schema              = 1
        attempt             = $Attempt
        stage               = $Stage
        device_id           = $Package.Device
        snapshot_id         = $Snapshot
        version             = $Version
        gen_old             = $(if (Test-V11GenerationId $GenerationOld) { $GenerationOld } else { $null })
        gen_new             = $GenerationNew
        bundle_digest       = $BundleDigest
        local_inputs_digest = $LocalDigest
        service_snapshot    = $null
        backup_path         = $null
        at                  = (Get-V11Now)
    }
    return (Write-V11JsonAtomic -Path (Join-Path $Package.State 'pending.json') -Value $record -Acl $Package.Acl)
}

function Get-V11PendingRecord {
    param([string]$State)
    $path = Join-Path $State 'pending.json'
    if (-not (Test-V11PlainFile $path)) { return $null }
    try { return (Read-V11JsonFile $path) } catch { return $null }
}

# ----------------------------------------------------------------- receipts
function Get-V11ReceiptPath { param([string]$State, [string]$Attempt) return (Join-Path (Join-Path $State 'receipts') ($Attempt + '.json')) }
function Test-V11ReceiptExists { param([string]$State, [string]$Attempt) return (Test-V11PlainFile (Get-V11ReceiptPath $State $Attempt)) }

# A comparison is exactly {candidate,current,decision}: two bounded scores in
# 0..100 and the decision those scores require. Anything else (extra keys, a
# string number, NaN, a decision that disagrees with the numbers) is refused,
# so neither a receipt nor a tampered work tree can inject node descriptors.
function Test-V11ComparisonNumber {
    param($Value)
    if (($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or
        ($Value -is [single]) -or ($Value -is [decimal])) {
        $number = [double]$Value
        return (-not ([double]::IsNaN($number) -or [double]::IsInfinity($number)))
    }
    return $false
}

function Test-V11Comparison {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $names = @($Value.PSObject.Properties | ForEach-Object { [string]$_.Name } | Sort-Object)
    if (($names -join ',') -cne 'candidate,current,decision') { return $false }
    if (-not (Test-V11ComparisonNumber $Value.candidate)) { return $false }
    if (-not (Test-V11ComparisonNumber $Value.current)) { return $false }
    $candidate = [double]$Value.candidate
    $current = [double]$Value.current
    if ($candidate -lt 0 -or $candidate -gt 100) { return $false }
    if ($current -lt 0 -or $current -gt 100) { return $false }
    $expected = if ($candidate -gt $current) { 'apply' } else { 'keep' }
    return ([string]$Value.decision -ceq $expected)
}

# The comparison of ATTEMPT lives beside its verified work tree, so a recovery
# after a crash/reboot still writes the scores into the terminal receipt. A
# missing file answers $null; a malformed one is never trusted as a score.
function Get-V11ComparisonForAttempt {
    param([string]$State, [string]$Attempt)
    if (-not (Test-V11AttemptId $Attempt)) { return $null }
    $work = Join-Path $State ('work-' + $Attempt)
    if (-not (Test-V11PlainDirectory $work)) { return $null }
    $path = Join-Path $work 'comparison.json'
    if (-not (Test-V11PlainFile $path)) { return $null }
    $doc = $null
    try { $doc = Read-V11JsonFile $path } catch { return $null }
    if (-not (Test-V11Comparison $doc)) { return $null }
    return [ordered]@{
        candidate = $doc.candidate
        current   = $doc.current
        decision  = [string]$doc.decision
    }
}

function Test-V11Receipt {
    param([string]$Path)
    if (-not (Test-V11PlainFile $Path)) { return $false }
    $doc = $null
    try { $doc = Read-V11JsonFile $Path } catch { return $false }
    $attempt = [string]$doc.attempt
    $device = [string]$doc.device_id
    $snapshot = [string]$doc.snapshot_id
    $result = [string]$doc.result
    $errorValue = $doc.error
    if ($doc.schema -ne 1) { return $false }
    if (-not (Test-V11AttemptId $attempt)) { return $false }
    if ($device -notmatch $script:V11DevicePattern) { return $false }
    if (-not (Test-V11SnapshotId $snapshot)) { return $false }
    if ($script:V11Results -notcontains $result) { return $false }
    if ($null -ne $errorValue -and ([string]$errorValue -notmatch '^[a-z][a-z0-9-]{0,63}$')) { return $false }
    if ($result -eq 'failed' -and $null -eq $errorValue) { return $false }
    if ($result -ne 'failed' -and $null -ne $errorValue) { return $false }
    if ($null -ne $doc.comparison) {
        if (-not (Test-V11Comparison $doc.comparison)) { return $false }
        if ($result -ne 'failed') {
            if ([string]$doc.comparison.decision -ceq 'apply') {
                if (@('applied', 'applied-degraded') -notcontains $result) { return $false }
            } elseif ($result -ne 'skipped') {
                return $false
            }
        }
    }
    if ($null -ne $doc.gen -and -not (Test-V11GenerationId ([string]$doc.gen))) { return $false }
    if ($null -ne $doc.bundle_digest -and -not (Test-V11DigestValue ([string]$doc.bundle_digest))) { return $false }
    if ($null -ne $doc.declared_bundle_digest) {
        if (-not (Test-V11DigestValue ([string]$doc.declared_bundle_digest))) { return $false }
        if ($result -ne 'failed' -or ([string]$doc.error) -cne 'invalid-bundle') { return $false }
    }
    if ($null -ne $doc.local_inputs_digest -and -not (Test-V11DigestValue ([string]$doc.local_inputs_digest))) { return $false }
    if ($null -ne $doc.stage -and ([string]$doc.stage -notmatch '^[a-z-]{1,32}$')) { return $false }
    if ((ConvertTo-V11AtText $doc.at) -notmatch $script:V11AtPattern) { return $false }
    return $true
}

# 0 written, 3 already present (untouched), 1 write failed, 2 invalid input.
function Write-V11ReceiptRecord {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$Attempt,
        [Parameter(Mandatory = $true)][string]$Snapshot,
        [Parameter(Mandatory = $true)][string]$Device,
        [Parameter(Mandatory = $true)][string]$Result,
        [string]$ErrorToken,
        [string]$Generation,
        [string]$BundleDigest,
        [string]$LocalDigest,
        [string]$Stage,
        [string]$DeclaredBundleDigest
    )
    if ($script:V11Results -notcontains $Result) { return 2 }
    if ($ErrorToken -and ($script:V11Errors -notcontains $ErrorToken)) { return 2 }
    if (-not (Test-V11AttemptId $Attempt)) { return 2 }
    if ($BundleDigest -and -not (Test-V11DigestValue $BundleDigest)) { return 2 }
    if ($LocalDigest -and -not (Test-V11DigestValue $LocalDigest)) { return 2 }
    if ($DeclaredBundleDigest -and -not (Test-V11DigestValue $DeclaredBundleDigest)) { return 2 }
    if ($DeclaredBundleDigest -and ($Result -ne 'failed' -or $ErrorToken -ne 'invalid-bundle')) { return 2 }
    if ($Generation -and -not (Test-V11GenerationId $Generation)) { return 2 }
    $directory = Join-Path $Package.State 'receipts'
    if (-not (Test-V11PlainDirectory $directory)) { return 1 }
    $target = Join-Path $directory ($Attempt + '.json')
    # The comparison is derived from the attempt's verified work tree, never
    # from an in-memory field: a receipt written by recovery after a crash or
    # reboot still carries the bounded scores. A malformed comparison refuses
    # the receipt instead of dropping or echoing arbitrary content.
    $comparison = $null
    $work = Join-Path $Package.State ('work-' + $Attempt)
    if ([IO.Directory]::Exists($work) -or [IO.File]::Exists($work)) {
        if (-not (Test-V11PlainDirectory $work)) { return 2 }
        $comparisonPath = Join-Path $work 'comparison.json'
        if (Test-V11PlainFile $comparisonPath) {
            $loaded = $null
            try { $loaded = Read-V11JsonFile $comparisonPath } catch { return 2 }
            if (-not (Test-V11Comparison $loaded)) { return 2 }
            $comparison = [ordered]@{
                candidate = $loaded.candidate
                current   = $loaded.current
                decision  = [string]$loaded.decision
            }
        } elseif ([IO.File]::Exists($comparisonPath) -or [IO.Directory]::Exists($comparisonPath)) {
            return 2
        }
    }
    $record = [ordered]@{
        schema              = 1
        attempt             = $Attempt
        snapshot_id         = $Snapshot
        device_id           = $Device
        result              = $Result
        error               = $(if ($ErrorToken) { $ErrorToken } else { $null })
        gen                 = $(if ($Generation) { $Generation } else { $null })
        bundle_digest       = $(if ($BundleDigest) { $BundleDigest } else { $null })
        local_inputs_digest = $(if ($LocalDigest) { $LocalDigest } else { $null })
        stage               = $(if ($Stage) { $Stage } else { $null })
        at                  = (Get-V11Now)
    }
    if ($null -ne $comparison) { $record['comparison'] = $comparison }
    if ($DeclaredBundleDigest) { $record['declared_bundle_digest'] = $DeclaredBundleDigest }
    $temporary = Join-Path $directory ('.receipt-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $written = Write-V11BytesAtomic -Path $temporary -Bytes ((New-Object Text.UTF8Encoding($false)).GetBytes((ConvertTo-Json -InputObject $record -Depth 6 -Compress) + "`n")) -Acl $Package.Acl
    if (-not $written) { return 1 }
    if (-not (Test-V11Receipt $temporary)) {
        $null = Add-V11ReceiptDiagnostic -Package $Package -Attempt $Attempt -Kind 'receipt-invalid' -Candidate $temporary
        try { [IO.File]::Delete($temporary) } catch { }
        return 2
    }
    $code = New-V11FileOnce -Source $temporary -Target $target
    try { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } } catch { }
    if ($code -eq 3) {
        $null = Add-V11ReceiptDiagnostic -Package $Package -Attempt $Attempt -Kind 'receipt-conflict' -Candidate $null
        return 3
    }
    if ($code -ne 0) { return 1 }
    if (-not (Test-V11Receipt $target)) {
        $null = Add-V11ReceiptDiagnostic -Package $Package -Attempt $Attempt -Kind 'receipt-corrupt' -Candidate $target
        return 1
    }
    # receipt-latest is a convenience copy, never the source of truth.
    try {
        [IO.File]::Copy($target, (Join-Path $Package.State 'receipt-latest.json'), $true)
    } catch { }
    $null = Add-V11AttemptLogLine -Package $Package -ReceiptPath $target
    return 0
}

function Add-V11ReceiptDiagnostic {
    param([hashtable]$Package, [string]$Attempt, [string]$Kind, [string]$Candidate)
    $directory = Join-Path $Package.State 'diagnostics'
    try {
        if (-not [IO.Directory]::Exists($directory)) { $null = [IO.Directory]::CreateDirectory($directory) }
        $existing = $null
        $existingPath = Get-V11ReceiptPath $Package.State $Attempt
        if (Test-V11PlainFile $existingPath) {
            try { $existing = Read-V11JsonFile $existingPath } catch { $existing = $null }
        }
        $candidateRecord = $null
        if ($Candidate -and (Test-V11PlainFile $Candidate)) {
            try { $candidateRecord = Read-V11JsonFile $Candidate } catch { $candidateRecord = $null }
        }
        $record = [ordered]@{
            schema = 1; attempt = $Attempt; kind = $Kind; at = (Get-V11Now)
            existing = $existing; candidate = $candidateRecord
        }
        $name = $Attempt + '-' + ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')) + '.json'
        return (Write-V11JsonAtomic -Path (Join-Path $directory $name) -Value $record -Acl $Package.Acl)
    } catch { return $false }
}

function Test-V11ReceiptMatches {
    param(
        [string]$State, [string]$Attempt, [string]$Device, [string]$Snapshot,
        [string]$Generation, [string]$BundleDigest, [string]$LocalDigest,
        [string]$Result, [string]$ErrorToken
    )
    $path = Get-V11ReceiptPath $State $Attempt
    if (-not (Test-V11Receipt $path)) { return $false }
    $doc = Read-V11JsonFile $path
    return (
        ([string]$doc.attempt -ceq $Attempt) -and
        ([string]$doc.device_id -ceq $Device) -and
        ([string]$doc.snapshot_id -ceq $Snapshot) -and
        ([string]$doc.result -ceq $Result) -and
        ([string]$doc.error -ceq $ErrorToken) -and
        ([string]$doc.gen -ceq $Generation) -and
        ([string]$doc.bundle_digest -ceq $BundleDigest) -and
        ([string]$doc.local_inputs_digest -ceq $LocalDigest)
    )
}

function Test-V11ReceiptIdentity {
    param(
        [string]$State, [string]$Attempt, [string]$Device, [string]$Snapshot,
        [string]$Generation, [string]$BundleDigest, [string]$LocalDigest
    )
    if ([string]::IsNullOrEmpty($Attempt) -or [string]::IsNullOrEmpty($Device) -or
        [string]::IsNullOrEmpty($Snapshot) -or [string]::IsNullOrEmpty($Generation) -or
        [string]::IsNullOrEmpty($BundleDigest) -or [string]::IsNullOrEmpty($LocalDigest)) { return $false }
    $path = Get-V11ReceiptPath $State $Attempt
    if (-not (Test-V11Receipt $path)) { return $false }
    $doc = Read-V11JsonFile $path
    return (
        ([string]$doc.attempt -ceq $Attempt) -and
        ([string]$doc.device_id -ceq $Device) -and
        ([string]$doc.snapshot_id -ceq $Snapshot) -and
        ($null -ne $doc.gen) -and ([string]$doc.gen -ceq $Generation) -and
        ($null -ne $doc.bundle_digest) -and ([string]$doc.bundle_digest -ceq $BundleDigest) -and
        ($null -ne $doc.local_inputs_digest) -and ([string]$doc.local_inputs_digest -ceq $LocalDigest)
    )
}

# ------------------------------------------------------------------ barrier
function Write-V11Barrier {
    param([hashtable]$Package, [string]$Attempt, [string]$Result, [string]$ErrorToken)
    $directory = Join-Path $Package.State 'barriers'
    if (-not (Test-V11PlainDirectory $directory)) { return $false }
    $text = 'attempt={0}' -f $Attempt
    $text += "`nresult=$Result`nerror=$ErrorToken`n"
    return (Write-V11TextAtomic -Path (Join-Path $directory $Attempt) -Text $text -Acl $Package.Acl)
}

function Test-V11Barrier {
    param([string]$State, [string]$Attempt)
    return (Test-V11PlainFile (Join-Path (Join-Path $State 'barriers') $Attempt))
}

# ---------------------------------------------------------- index/attention
function Add-V11AttemptLogLine {
    param([hashtable]$Package, [string]$ReceiptPath)
    try {
        $doc = Read-V11JsonFile $ReceiptPath
        $line = ('{0}{1}{2}{3}{4}{5}{6}' -f $doc.attempt, "`t", $doc.result, "`t",
            $doc.snapshot_id, "`t", $doc.device_id)
        $errorText = if ($null -eq $doc.error) { '-' } else { [string]$doc.error }
        $line = $line + "`t" + $errorText
        $path = Join-Path $Package.State 'attempts.log'
        [IO.File]::AppendAllText($path, $line + "`n", (New-Object Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

# Rebuild the index from receipts. Receipts are never modified; the index is
# sorted ordinally so rebuilds are byte-identical.
function Rebuild-V11AttemptIndex {
    param([hashtable]$Package)
    $directory = Join-Path $Package.State 'receipts'
    if (-not (Test-V11PlainDirectory $directory)) { return $false }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter '*.json' -File -Force | Sort-Object -Property Name)) {
        if (-not (Test-V11Receipt $file.FullName)) { continue }
        try {
            $doc = Read-V11JsonFile $file.FullName
            $errorText = if ($null -eq $doc.error) { '-' } else { [string]$doc.error }
            $lines.Add(('{0}{1}{2}{3}{4}{5}{6}{7}{8}' -f $doc.attempt, "`t", $doc.result, "`t",
                $doc.snapshot_id, "`t", $doc.device_id, "`t", $errorText))
        } catch { continue }
    }
    $sorted = @($lines | Sort-Object)
    $text = ''
    foreach ($line in $sorted) { $text += $line + "`n" }
    return (Write-V11TextAtomic -Path (Join-Path $Package.State 'attempts.log') -Text $text -Acl $Package.Acl)
}

# "snapshot<TAB>device" recorded for ATTEMPT in the receipt index, or $null.
function Find-V11AttemptIndex {
    param([string]$State, [string]$Attempt)
    $path = Join-Path $State 'attempts.log'
    if (-not (Test-V11PlainFile $path)) { return $null }
    foreach ($line in [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8)) {
        $fields = $line.Split("`t")
        if ($fields.Count -ge 4 -and $fields[0] -ceq $Attempt) {
            return [pscustomobject]@{ snapshot = $fields[2]; device = $fields[3] }
        }
    }
    return $null
}

function Add-V11Attention {
    param([string]$State, [string]$Key)
    if ([string]::IsNullOrEmpty($Key)) { return $true }
    $path = Join-Path $State 'attention'
    try {
        if (Test-V11PlainFile $path) {
            foreach ($line in [IO.File]::ReadAllLines($path, [Text.Encoding]::UTF8)) {
                $fields = $line.Split("`t")
                if ($fields.Count -ge 2 -and $fields[1] -ceq $Key) { return $true }
            }
        }
        [IO.File]::AppendAllText($path, ((Get-V11Now) + "`t" + $Key + "`n"), (New-Object Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

function Write-V11Freeze {
    param([string]$State, [string]$Reason)
    $null = Write-V11TextAtomic -Path (Join-Path $State 'freeze') -Text ($Reason + "`n")
    [Console]::Error.WriteLine('apply-v11: frozen:' + $Reason)
    return $true
}
