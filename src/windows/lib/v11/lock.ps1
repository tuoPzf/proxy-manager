# lib/v11/lock.ps1 - the single transaction lock (design v6 1.3 / 2.1, v7 9).
#
# One transaction lock is one *file*, ``state\apply.lock``. On Windows the
# kernel's mandatory sharing mode is the lock: a FileStream opened with
# FileAccess.ReadWrite and FileShare.None excludes every other opener, and the
# handle is closed (and the exclusion released) by the kernel when the process
# dies. There is no owner record, no stale-lock reclamation and no PID reuse
# question - the same property flock gives the POSIX engine.
#
# Results are fixed:
#   Open-V11Lock -> FileStream on success
#                -> $null when another open handle excludes us (exit 75)
#                -> throws 'lock-unavailable' for anything else (exit 76)
#
# Failure to open for any other reason (a directory or reparse point at the
# path, a read-only volume, access denied) is never reported as contention: a
# lock that cannot be proven held is not busy, it is unavailable.
#
# The file is an install/init object: install.ps1 creates it with the protected
# ACL and state.ps1 verifies it. Open-V11Lock still uses FileMode.OpenOrCreate
# so a state root that survived an upgrade without the file can be recovered in
# one run; it never turns a directory or a reparse point into a file.

function Get-V11LockPath {
    param([Parameter(Mandatory = $true)][string]$State)
    return (Join-Path $State 'apply.lock')
}

function Test-V11PlainPath {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path) -and -not [IO.Directory]::Exists($Path)) { return $true }
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    return -not ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
}

function Open-V11Lock {
    param([Parameter(Mandatory = $true)][string]$Path)
    $parent = Split-Path -Path $Path -Parent
    if (-not [IO.Directory]::Exists($parent)) { throw 'lock-unavailable' }
    if ([IO.Directory]::Exists($Path)) { throw 'lock-unavailable' }
    if (-not (Test-V11PlainPath $Path)) { throw 'lock-unavailable' }
    try {
        return [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch [IO.IOException] {
        $code = ($_.Exception.HResult -band 0xFFFF)
        if ($code -in @(32, 33)) { return $null }
        throw 'lock-unavailable'
    } catch [UnauthorizedAccessException] {
        throw 'lock-unavailable'
    }
}

# Read-only classification for status. Never creates the file.
#   absent | free | busy | unknown
function Get-V11LockState {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not [IO.File]::Exists($Path) -and -not [IO.Directory]::Exists($Path)) { return 'absent' }
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $stream.Dispose()
        return 'free'
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 0xFFFF) -in @(32, 33)) { return 'busy' }
        return 'unknown'
    } catch { return 'unknown' }
}

# Runs SCRIPT with the transaction lock held. The body runs in this runspace, so
# a crash of the process closes the handle and releases the lock; nothing is
# left behind to reclaim.
#   0..255 the body's exit code
#   75     the lock is provably held by a live process; the body did not run
#   76     the lock file is unusable; the body did not run
function Invoke-V11Locked {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )
    $lock = $null
    try { $lock = Open-V11Lock -Path $Path } catch { return 76 }
    if ($null -eq $lock) { return 75 }
    try {
        $code = & $Body
        if ($null -eq $code) { return 0 }
        return [int]$code
    } finally {
        $lock.Dispose()
    }
}
