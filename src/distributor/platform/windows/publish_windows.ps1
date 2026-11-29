param(
    [Parameter(Mandatory = $true)][string]$Stage,
    [Parameter(Mandatory = $true)][string]$Contract
)
$ErrorActionPreference = 'Stop'
# Contract constants (roots, prefixes, vocabulary, exit codes) are generated
# from lib/contract.py by lib/generate.py and transferred next to this script.
. $Contract

# Failures report one stable machine token on stderr so the controller receipt
# can name the cause without copying file bytes, settings or credentials. Only
# the tokens in $PDPublishErrorTokens may reach the controller; anything else
# maps to publish-failed. The token is the leading [a-z0-9-] word of the
# failing message.
function Get-PublishErrorToken([string]$Text) {
    if ([string]::IsNullOrEmpty($Text)) { return 'publish-failed' }
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -notmatch '\S') { continue }
        $hit = [regex]::Match($line, '\A\s*([a-z][a-z0-9]*(?:-[a-z0-9]+)*)')
        if ($hit.Success -and $hit.Groups[1].Value.Length -le 48 -and $PDPublishErrorTokens -contains $hit.Groups[1].Value) { return $hit.Groups[1].Value }
        return 'publish-failed'
    }
    return 'publish-failed'
}

# Commit point: the stage -> inbox directory rename. Everything above it may
# fail as a normal publish error (PUBLISH-ERROR:<token>, nonzero exit) and must
# leave the previous inbox in place. Everything below it has already published
# the bundle, so only local cleanup can fail: that is reported as
# PUBLISH-WARN:cleanup-unconfirmed with exit 10 plus a done record carrying
# cleanup=unconfirmed, and never as a failed publish.
# The body below stays at column 0: it is one atomic unit whose outcomes are
# "completed" and "threw", and this catch must wrap every statement that can fail.
try {
$root = $PDWindowsRoot
$state = Join-Path $root 'state'
$stagePrefix = $PDWindowsStagePrefix
if (-not $Stage.StartsWith($stagePrefix)) { throw 'stage-invalid: stage name' }
$suffix = $Stage.Substring($stagePrefix.Length)
if ($suffix -notmatch '^[a-f0-9]{32}$') { throw 'stage-invalid: stage name' }
$stagePath = Join-Path $root $Stage
$inbox = Join-Path $root 'inbox'
$backup = Join-Path $root ($PDWindowsBackupPrefix + $suffix)
$lockPath = Join-Path $state $PDWindowsLockFile
$pendingPath = Join-Path $state $PDWindowsPendingRecord
$donePath = Join-Path $state $PDWindowsDoneRecord
$appliedPath = Join-Path $state $PDStateAppliedRecord
$attemptedPath = Join-Path $inbox $PDInboxAttempted
$inputNames = @($PDBundleFiles)
$publisherPattern = '^' + [regex]::Escape($PDWindowsPublisherPrefix + $stagePrefix) + '([a-f0-9]{32})\.ps1$'
$backupPattern = '^' + [regex]::Escape($PDWindowsBackupPrefix) + '[a-f0-9]{32}$'
if (-not (Test-Path -LiteralPath $stagePath -PathType Container)) { throw 'stage-invalid: stage missing' }
if (Test-Path -LiteralPath (Join-Path $stagePath $PDInboxReady)) { throw 'publish-interrupted: stage already marked' }
foreach ($name in $inputNames) {
    $item = Get-Item -LiteralPath (Join-Path $stagePath $name)
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('stage-invalid: ' + $name) }
}
# Bundle identity is the copied inbox manifest, so the stage must hold exactly
# the three inputs before the marker is added. The publisher lives in state\,
# never in the stage.
$entries = @(Get-ChildItem -LiteralPath $stagePath -Force)
if ($entries.Count -ne $inputNames.Count) { throw 'stage-invalid: extra entries' }
foreach ($entry in $entries) {
    if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $entry.Name -cnotin $inputNames) {
        throw 'stage-invalid: extra entries'
    }
}
# Protect and validate the complete staged tree before touching the old inbox.
$systemSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
$adminSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
$allowedSids = @($systemSid.Value, $adminSid.Value)
function Test-AclOwner([System.Security.AccessControl.FileSystemSecurity]$Acl, [Security.Principal.SecurityIdentifier]$Sid) {
    $owner = [string]$Acl.Owner
    if ($owner -ceq $Sid.Value) { return $true }
    try {
        if ((New-Object Security.Principal.NTAccount($owner)).Translate([Security.Principal.SecurityIdentifier]).Value -ceq $Sid.Value) { return $true }
    } catch { }
    try { if ($owner -ceq $Sid.Translate([Security.Principal.NTAccount]).Value) { return $true } } catch { }
    return $false
}
function Protect-Item([System.IO.FileSystemInfo]$Item) {
    if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'stage-invalid: reparse point' }
    $acl = Get-Acl -LiteralPath $Item.FullName
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) { $null = $acl.RemoveAccessRuleSpecific($rule) }
    $inherit = if ($Item.PSIsContainer) { [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    foreach ($sid in @($systemSid, $adminSid)) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    # Owner first, then the DACL in the same write; either failing aborts.
    try {
        $acl.SetOwner($adminSid)
        Set-Acl -LiteralPath $Item.FullName -AclObject $acl
    } catch { throw 'stage-owner-set-failed' }
    $check = Get-Acl -LiteralPath $Item.FullName
    if (-not (Test-AclOwner $check $adminSid)) { throw 'stage-acl-invalid: owner' }
    if (-not $check.AreAccessRulesProtected) { throw 'stage-acl-invalid: unprotected' }
    $rules = @($check.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if ($rules.Count -ne 2) { throw 'stage-acl-invalid: rule count' }
    foreach ($rule in $rules) {
        if ($rule.IdentityReference.Value -notin $allowedSids -or $rule.AccessControlType -ne 'Allow' -or
            $rule.FileSystemRights -ne [Security.AccessControl.FileSystemRights]::FullControl) { throw 'stage-acl-invalid: rule' }
    }
    foreach ($sid in $allowedSids) { if (@($rules | Where-Object { $_.IdentityReference.Value -eq $sid }).Count -ne 1) { throw 'stage-acl-invalid: rule' } }
}
function Protect-Tree([string]$path) {
    $items = @((Get-Item -LiteralPath $path -Force)) + @(Get-ChildItem -LiteralPath $path -Recurse -Force)
    foreach ($item in $items) { Protect-Item $item }
}
# Publish markers live in state\ beside the lock. Each one is written to a fresh
# temp file in the same directory and renamed into place, so a reader sees either
# no record or a complete record. The DACL is protected and limited to SYSTEM and
# Administrators, which is the Windows form of mode 600; the owner is already an
# administrator, so a refused SetOwner does not widen the DACL that must hold.
function Write-StateRecord([string]$Path, [hashtable]$Record) {
    $text = ($Record | ConvertTo-Json -Compress)
    $temp = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $stream = $null
    try {
        $stream = New-Object IO.FileStream($temp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $bytes = [Text.Encoding]::UTF8.GetBytes($text)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        $acl = New-Object Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @($systemSid, $adminSid)) {
            $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'None', 'None', 'Allow')))
        }
        try { $acl.SetOwner($adminSid) } catch { }
        Set-Acl -LiteralPath $temp -AclObject $acl
        if (Test-Path -LiteralPath $Path) { [IO.File]::Replace($temp, $Path, $null) } else { [IO.File]::Move($temp, $Path) }
        $temp = $null
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($temp -and (Test-Path -LiteralPath $temp)) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
}
# $null means "no record". Anything unreadable, a directory or a link yields a
# per-call sentinel that can never equal another record's token, so a damaged
# marker fails closed instead of being read as a completed publish.
function Get-RecordToken([string]$Path) {
    $invalid = 'invalid-' + [guid]::NewGuid().ToString('N')
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $item = Get-Item -LiteralPath $Path -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $invalid }
        $record = (Get-Content -LiteralPath $Path -Raw -ErrorAction Stop) | ConvertFrom-Json
        $token = [string]$record.token
        if ($token -match '^[a-f0-9]{32}$') { return $token }
    } catch { }
    return $invalid
}
# Pre-commit recovery: put the previous inbox back from this run's own backup.
# Only that exact private backup is used. The move is not trusted on its own: the
# caller may only clear its pending record when this returns $true, which requires
# the inbox to exist again as a real directory holding the three inputs. Anything
# else -- no backup left, a failed move, a missing input -- is unconfirmed, and the
# pending record then stays so the next run stops at publish-interrupted instead of
# publishing over a half-restored inbox.
function Restore-OldInbox {
    if ($committed) { return $true }
    if (-not $oldMoved) { return $true }
    try {
        if ((Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $inbox)) { [IO.Directory]::Move($backup, $inbox) }
    } catch { return $false }
    try {
        if (-not (Test-Path -LiteralPath $inbox -PathType Container)) { return $false }
        $item = Get-Item -LiteralPath $inbox -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        foreach ($name in $inputNames) {
            $path = Join-Path $inbox $name
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
            $leaf = Get-Item -LiteralPath $path -Force
            if ($leaf.PSIsContainer -or ($leaf.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        }
    } catch { return $false }
    return $true
}
$self = $PSCommandPath
Protect-Tree $stagePath
# The marker is part of the bundle, not a follow-up: it is created inside the
# protected stage and then covered by the same ACL/owner pass. One directory
# rename into inbox therefore publishes the content and the signal together, and
# there is no window where inbox holds a marker over an unfinished bundle.
$readyStagePath = Join-Path $stagePath $PDInboxReady
$handle = [IO.File]::Open($readyStagePath, 'CreateNew', 'Write', 'None')
$handle.Dispose()
Protect-Tree $stagePath
$markerCheck = Get-Item -LiteralPath $readyStagePath -Force
if ($markerCheck.PSIsContainer -or $markerCheck.Length -ne 0 -or ($markerCheck.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'stage-invalid: ready marker' }
$token = [guid]::NewGuid().ToString('N')
$committed = $false
$oldMoved = $false
$cleanupFailed = $false
$exitCode = 0
$old = $false
$lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
try {
    # Cross-publish barrier: a pending record without an equal done record means
    # a previous run stopped between the two renames and its inbox state is
    # unknown. Refuse without touching anything -- no cleanup, no move. An
    # equal pair is a finished run whose stale records are simply cleared.
    $pendingToken = Get-RecordToken $pendingPath
    if ($null -ne $pendingToken) {
        $doneToken = Get-RecordToken $donePath
        if ($null -eq $doneToken -or $pendingToken -cne $doneToken) { throw 'publish-interrupted: unresolved pending publish; check state\publish-pending.json, inbox-old-*, inbox\.ready, state\pending.json and the device apply result, then delete the pending record by hand only when the inbox is confirmed good' }
        Remove-Item -LiteralPath $pendingPath -Force
        if (Test-Path -LiteralPath $donePath) { Remove-Item -LiteralPath $donePath -Force }
    }
    # Shared .attempted claim: a previous attempt is only cleared when the device
    # already reports a terminal result. Otherwise the inbox state is unknown and
    # the publisher refuses exactly like the POSIX publishers do with exit 75.
    if (Test-Path -LiteralPath $attemptedPath) {
        $attemptItem = Get-Item -LiteralPath $attemptedPath -Force
        if ($attemptItem.PSIsContainer -or ($attemptItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'inbox-busy: attempted marker' }
        $terminal = $false
        try {
            if (Test-Path -LiteralPath $appliedPath -PathType Leaf) {
                $record = Get-Content -LiteralPath $appliedPath -Raw -ErrorAction Stop | ConvertFrom-Json
                if ($PDTerminalApply -contains [string]$record.last_result) { $terminal = $true }
            }
        } catch { }
        if ($terminal) { Remove-Item -LiteralPath $attemptedPath -Force } else { throw 'inbox-busy: previous attempt unfinished' }
    }
    if (Test-Path -LiteralPath $backup) { throw 'backup-exists' }
    if ((Test-Path -LiteralPath (Join-Path $inbox $PDInboxReady)) -or (Test-Path -LiteralPath (Join-Path $state $PDStatePending))) { throw 'inbox-busy' }
    $old = Test-Path -LiteralPath $inbox
    if ($old) {
        $item = Get-Item -LiteralPath $inbox -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'stage-invalid: inbox shape' }
        if (Test-Path -LiteralPath (Join-Path $inbox $PDWindowsBackupMarker)) { throw 'backup-exists: inbox carries a backup marker' }
        Protect-Tree $inbox
    }
    # Intent before any rename. A crash from here on leaves the pending record
    # behind, which the next run reports as publish-interrupted until an operator
    # inspects the two directories. A handled failure clears its own record only
    # when Restore-OldInbox confirms the previous inbox is back; otherwise the
    # record stays and the run reports restore-unconfirmed.
    Write-StateRecord $pendingPath @{ token = $token; stage = $Stage; at = ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) }
    if ($old) {
        $oldMoved = $true
        [IO.Directory]::Move($inbox, $backup)
    }
    try {
        [IO.Directory]::Move($stagePath, $inbox)
    } catch {
        if ((Test-Path -LiteralPath $inbox) -and -not (Test-Path -LiteralPath $stagePath)) { [IO.Directory]::Move($inbox, $stagePath) }
        throw
    }
    $committed = $true
} catch {
    $restoreUnconfirmed = $false
    if (-not $committed) {
        $restored = $false
        try { $restored = Restore-OldInbox } catch { $restored = $false }
        if ($restored) {
            # The intent record is ours and provably unused: nothing was committed
            # and the previous inbox is confirmed back in place.
            try { if ((Get-RecordToken $pendingPath) -ceq $token) { Remove-Item -LiteralPath $pendingPath -Force } } catch { }
        } else {
            # The inbox state is unknown, so the intent record is the only thing
            # that will stop the next run: keep it and say so.
            $restoreUnconfirmed = $true
        }
    }
    try { $lock.Dispose() } catch { }
    if ($restoreUnconfirmed) { throw 'restore-unconfirmed: previous inbox not confirmed back after failed publish' }
    throw
}
# Past the commit point the bundle is live. Cleanup failures are recorded and
# reported, never rolled back: replacing a published inbox would be worse.
# Every pending/done read and write below stays inside the lock, including the
# cleanup=unconfirmed update, which lands before the lock is released.
$publishAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
try {
    $attempt = [IO.File]::Open($attemptedPath, 'CreateNew', 'Write', 'None')
    $attempt.Dispose()
} catch { $cleanupFailed = $true }
try {
    # Done first, pending second: a stop between the writes leaves pending.token
    # equal to done.token, which the next run reads as "already published".
    Write-StateRecord $donePath @{ token = $token; at = $publishAt }
    if (Test-Path -LiteralPath $pendingPath) { Remove-Item -LiteralPath $pendingPath -Force }
} catch { $cleanupFailed = $true }
if (-not $cleanupFailed) {
    try {
        # Only marked backups created by this publisher are eligible for pruning.
        # The current backup is always retained, regardless of filesystem clocks.
        if ($old) {
            $marker = Join-Path $backup $PDWindowsBackupMarker
            [IO.File]::WriteAllText($marker, $PDWindowsBackupMarkerText)
            Protect-Tree $backup
        }
        $backups = @()
        foreach ($candidate in @(Get-ChildItem -LiteralPath $root -Force -Directory)) {
            if ($candidate.Name -notmatch $backupPattern -or ($candidate.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $marker = Join-Path $candidate.FullName $PDWindowsBackupMarker
            if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { continue }
            $markerItem = Get-Item -LiteralPath $marker -Force
            if ($markerItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ([IO.File]::ReadAllText($marker) -cne $PDWindowsBackupMarkerText) { continue }
            $backups += $candidate
        }
        $ordered = @($backups | Sort-Object @{Expression={ if ($old -and $_.FullName -eq $backup) { 0 } else { 1 } }; Ascending=$true}, @{Expression={ (Get-Item -LiteralPath (Join-Path $_.FullName $PDWindowsBackupMarker) -Force).LastWriteTimeUtc }; Descending=$true}, Name)
        foreach ($candidate in @($ordered | Select-Object -Skip 2)) {
            # Refuse traversal of a changed tree; never follow links during cleanup.
            Protect-Tree $candidate.FullName
            Remove-Item -LiteralPath $candidate.FullName -Recurse -Force
        }
        # Remove publisher copies left behind by interrupted runs. Only our exact
        # name pattern qualifies, and only when its private stage no longer exists;
        # the publisher currently executing is never removed here.
        foreach ($file in @(Get-ChildItem -LiteralPath $state -Force -File -ErrorAction SilentlyContinue)) {
            if ($file.Name -notmatch $publisherPattern) { continue }
            if ($self -and $file.FullName -eq $self) { continue }
            if (Test-Path -LiteralPath (Join-Path $root ($stagePrefix + $Matches[1]))) { continue }
            Remove-Item -LiteralPath $file.FullName -Force
        }
        # Nothing below touches the inbox again: the bundle is already published and
        # the marker it carries was written before the rename.
    } catch { $cleanupFailed = $true }
}
# This copy is transient (the launcher transfers it for one run). Deleting the
# running script is safe here; if it fails, the next run prunes it -- and, because
# the bundle is already published, the failure is reported as unconfirmed cleanup.
if (-not $cleanupFailed) {
    try {
        if ($self -and (Split-Path $self -Parent) -eq $state -and (Split-Path $self -Leaf) -match $publisherPattern) {
            Remove-Item -LiteralPath $self -Force -ErrorAction Stop
        }
    } catch { $cleanupFailed = $true }
}
if ($cleanupFailed) {
    # Still holding the lock: the open cleanup is written into the done record
    # before the lock is released, so no reader ever sees it flip without the lock.
    # If even this write fails, the done record keeps its clean form, and the stderr
    # literal plus the cleanup exit code below still report it as unconfirmed; the
    # published inbox is untouched either way.
    try { Write-StateRecord $donePath @{ token = $token; at = $publishAt; cleanup = 'unconfirmed' } } catch { }
    $exitCode = $PDExitCleanup
}
try { $lock.Dispose() } catch { if ($exitCode -eq 0) { $exitCode = $PDExitCleanup } }
# Exit code first: a closed stderr must not turn published into a failed run.
if ($exitCode -ne 0) { try { [Console]::Error.WriteLine($PDPublishWarnLiteral) } catch { } }
} catch {
    # One line, fixed prefix, whitelisted token only: the controller extracts it
    # from the merged launcher output and never stores the surrounding text.
    $tokenText = ''
    try { $tokenText = [string]$_.Exception.Message } catch { }
    if ([string]::IsNullOrWhiteSpace($tokenText)) { try { $tokenText = [string]$_ } catch { } }
    try { [Console]::Error.WriteLine($PDPublishErrorLiteral + (Get-PublishErrorToken $tokenText)) } catch { }
    throw
}
if ($exitCode -ne 0) { exit $exitCode }
