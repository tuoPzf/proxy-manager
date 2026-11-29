# lib/inbox.ps1 - the inbox protocol on the device side.
#
# The publisher stages the bundle in a sibling directory, takes inbox.lock with
# FileShare.None and swaps the inbox directory by same-volume renames, so a
# marker is never visible over an unfinished bundle:
#
#   inbox\<files>        current bundle
#   inbox\.attempted     the publisher's claim that this bundle may not be applied
#   inbox\.ready         the complete bundle is present (always the last entry)
#
# This module copies a ready bundle into a private run directory, fingerprints
# the copy, and refuses to re-apply a bundle whose previous attempt reached a
# terminal state or is still in flight. Nothing here trusts the inbox contents
# as paths: the copy is bounded in entries and bytes, and every target path is
# re-checked against the run directory.

function Test-InboxReady {
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    if (-not (Test-Path -LiteralPath $Package.Ready -PathType Leaf)) { return $false }
    $marker = Get-Item -LiteralPath $Package.Ready -Force
    if ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'invalid-ready-marker' }
    foreach ($name in $Package.InputNames) {
        $path = Join-Path $Package.Inbox $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
        $item = Get-Item -LiteralPath $path -Force
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw ('inbox-invalid-entry: ' + $name) }
    }
    return $true
}

function Clear-InboxReady {
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    if (Test-Path -LiteralPath $Package.Ready -PathType Leaf) {
        [IO.File]::Delete($Package.Ready)
    }
}

function Copy-InboxBundle {
    <#
      Copies a ready inbox into a private run directory and returns the path.
      The copy is what apply reads, so a concurrent publisher replacing the inbox
      cannot mix two batches. Throws on a reparse point, a path escape, too many
      entries or too many bytes.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    $root = Get-Item -LiteralPath $Package.Inbox -Force
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'inbox-reparse-point' }
    $directory = Join-Path $Package.State ('inbox-run-' + [guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($directory)
    $queue = New-Object 'System.Collections.Generic.Queue[string]'
    $queue.Enqueue('')
    $manifest = New-Object 'System.Collections.Generic.List[string]'
    $count = 0
    [long]$total = 0
    while ($queue.Count -gt 0) {
        $relative = $queue.Dequeue()
        $sourceDir = if ($relative) { Join-Path $Package.Inbox $relative } else { $Package.Inbox }
        foreach ($item in @(Get-ChildItem -LiteralPath $sourceDir -Force)) {
            $count++
            if ($count -gt $Package.MaxEntries) { throw 'inbox-invalid-entry' }
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'inbox-invalid-entry' }
            $rel = if ($relative) { Join-Path $relative $item.Name } else { $item.Name }
            $target = [IO.Path]::GetFullPath((Join-Path $directory $rel))
            if (-not $target.StartsWith($directory + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'inbox-path-escape'
            }
            if ($item.PSIsContainer) {
                $null = [IO.Directory]::CreateDirectory($target)
                $queue.Enqueue($rel)
                $manifest.Add('D:' + $rel)
            } else {
                $total += $item.Length
                if ($total -gt $Package.MaxBytes) { throw 'inbox-too-large' }
                [IO.File]::Copy($item.FullName, $target)
                if ((Get-Item -LiteralPath $target).Length -ne $item.Length) { throw 'inbox-changed' }
                $manifest.Add('F:' + $rel + ':' + (Get-FileSha256 -Path $target))
            }
        }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $text = (@($manifest | Sort-Object) -join "`n")
        $digest = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '')
    } finally { $sha.Dispose() }
    return @{ Directory = $directory; Identity = (@($digest, $digest, $digest) -join ':') }
}

function Get-BundleState {
    param([Parameter(Mandatory = $true)][hashtable]$Package, [string]$Path)
    if (-not [IO.File]::Exists($Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    # An empty file is a legacy exit-75 record whose prior value was restored.
    if ($text -eq '') { return $null }
    # Older builds wrote only the identity once a launch was intended; the
    # outcome is unknown, so it is treated as an interrupted first attempt.
    if ($text -match '\A[0-9A-Fa-f]{64}(:[0-9A-Fa-f]{64}){2}\z') {
        return @{ identity = $text; status = 'in-progress'; attempts = 1 }
    }
    try { $record = ConvertFrom-Json -InputObject $text } catch { throw 'invalid-bundle-state' }
    if ($record.identity -notmatch '\A[0-9A-Fa-f]{64}(:[0-9A-Fa-f]{64}){2}\z' -or
        $record.status -notin @('in-progress', 'done', 'failed', 'deferred') -or
        $record.attempts -isnot [int] -or $record.attempts -lt 1 -or $record.attempts -gt 2) {
        throw 'invalid-bundle-state'
    }
    return $record
}

function Save-BundleState {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$Identity,
        [Parameter(Mandatory = $true)][string]$Status,
        [int]$Attempts = 1,
        [string]$Reason = ''
    )
    $history = Join-Path $Package.State ('service-bundle-' + ($Identity -replace ':', '-') + '.json')
    $seen = Join-Path $Package.State 'service-last-inbox.txt'
    $record = @{ identity = $Identity; status = $Status; attempts = $Attempts; reason = $Reason; updated_at = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
    Write-AtomicFile -Path $history -Text $record
    Write-AtomicFile -Path $seen -Text $record
}

function Get-InboxIdentityState {
    <#
      Returns the recorded state for this bundle identity, or $null. A history
      file that names a different identity is a damaged record, not a hint.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$Package, [string]$Identity)
    $history = Join-Path $Package.State ('service-bundle-' + ($Identity -replace ':', '-') + '.json')
    $seen = Join-Path $Package.State 'service-last-inbox.txt'
    $state = Get-BundleState -Package $Package -Path $history
    if ($state -and $state.identity -ne $Identity) { throw 'invalid-bundle-state' }
    if (-not $state) { $state = Get-BundleState -Package $Package -Path $seen }
    if ($state -and $state.identity -ne $Identity) { return $null }
    return $state
}

function Invoke-InboxPublication {
    <#
      One inbox pass. Returns @{ Ran = <bool>; Code = <int>; Reason = <string> }.

      The inbox lock is held only while reading and swapping state, never while
      apply runs: apply owns its own lock and its own timeout, and a watchdog
      deadline must not terminate a live transaction.
    #>
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    $directory = $null
    try {
        $inboxLock = Open-ProxyLock $Package.InboxLock
        if (-not $inboxLock) { return @{ Ran = $false; Code = 0; Reason = 'inbox-lock' } }
        try {
            if (-not (Test-InboxReady -Package $Package)) { return @{ Ran = $false; Code = 0; Reason = '' } }
            $copy = Copy-InboxBundle -Package $Package
            $directory = $copy.Directory
            $identity = $copy.Identity
            $state = Get-InboxIdentityState -Package $Package -Identity $identity
            if ($state -and $state.status -ne 'deferred') {
                # A terminal attempt retires the signal; an interrupted one stays
                # blocked so a half-applied bundle is never retried silently.
                if ($state.status -in @('done', 'failed')) { Clear-InboxReady -Package $Package }
                return @{ Ran = $false; Code = 0; Reason = ('recorded-' + $state.status) }
            }
        } finally { $inboxLock.Dispose() }

        $attempts = 1
        Save-BundleState -Package $Package -Identity $identity -Status 'in-progress' -Attempts $attempts
        $errorText = ''
        $code = 1
        $proc = Start-ProxyCommand -Exe $Package.PowerShell -ArgumentList @('-NoProfile', '-NonInteractive', '-File', $Package.ApplyScript, '-Device', $Package.Device, '-Inbox', $directory)
        try {
            $out = $proc.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
            $err = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $null = $out.GetAwaiter().GetResult()
            $errorText = $err.GetAwaiter().GetResult()
            $code = $proc.ExitCode
        } finally { $proc.Dispose() }

        if ($code -eq 0) {
            Save-BundleState -Package $Package -Identity $identity -Status 'done' -Attempts $attempts
        } elseif ($code -eq 75) {
            Save-BundleState -Package $Package -Identity $identity -Status 'deferred' -Attempts $attempts -Reason 'apply-exit=75; lock-contention'
        } else {
            $reason = 'apply-exit=' + $code
            if ($errorText -match '(?m)^apply: ([a-z][a-z0-9-]*)(?::([a-z][a-z0-9-]*))?\s*$') {
                $reason += '; ' + $Matches[0].Trim()
            }
            Save-BundleState -Package $Package -Identity $identity -Status 'failed' -Attempts $attempts -Reason $reason
        }
        if ($code -ne 75) {
            $finishLock = Open-ProxyLock $Package.InboxLock
            if ($finishLock) {
                try { Clear-InboxReady -Package $Package }
                finally { $finishLock.Dispose() }
            }
        }
        return @{ Ran = $true; Code = $code; Reason = '' }
    } finally {
        if ($directory -and [IO.Directory]::Exists($directory)) {
            Remove-Item -LiteralPath $directory -Recurse -Force
        }
    }
}
