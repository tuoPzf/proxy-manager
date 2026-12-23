# apply.ps1 - v1.1 device transaction entry point.
#
#   apply.ps1 [-Guard] [-ReconcileOnly] [-Steps]
#
# The work is lib/v11/apply.ps1: one exclusive lock over state\apply.lock,
# reconcile -> claim -> verify -> dedupe -> measure (comparison) -> generation ->
# pending -> activate -> restart -> verify-run -> commit, with receipts,
# rollback and freeze. There is no network-quality hook: the device compares
# candidate and current paths before a switch; a running generation is proved
# by process, file and listener ownership only.
# This script only resolves the package, checks the installed device identity,
# takes the lock and maps the engine's result to an exit code.
#
# -Guard          read-only run-generation proof tick (no state write, no
#                 repair, no claim); the supervisor runs it on its interval.
# -ReconcileOnly  settle pending/claimed and check the global invariants.
# -Steps          print the engine's step list and exit (diagnostics).
#
# Exit codes: 0 applied/skipped/idle/guard-ok (a legacy applied-degraded
#             record reconciles on the same 0 path),
#             1 failed, 2 usage/invalid state, 10 frozen or refused by
#             reconcile, 75 lock busy, 76 lock unavailable or state missing,
#             78 state/receipt write failed, or an attempt's transaction was
#             not proven cleared (the engine throws; this file's catch maps it
#             to 78).
[CmdletBinding()]
param(
    [switch]$Guard,
    [switch]$ReconcileOnly,
    [switch]$Steps
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\paths.ps1')
. (Join-Path $PSScriptRoot 'lib\acl.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\digest.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\lock.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\fileid.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\state.ps1')
. (Join-Path $PSScriptRoot 'lib\v11\apply.ps1')
. (Join-Path $PSScriptRoot 'platform\windows\v11-hooks.ps1')

$package = Get-Package -PackageRoot $PSScriptRoot -RequireDevice
$script:V11Package = $package

if ($Steps) {
    Write-Output ($script:V11Steps -join ' ')
    exit 0
}

$mode = 'apply'
if ($Guard) { $mode = 'guard' }
elseif ($ReconcileOnly) { $mode = 'reconcile' }

# The installed device record is the tamper check for the whole tree: it must
# exist and agree with the configuration before a transaction may run.
if ($mode -ne 'guard') {
    $null = Assert-PackageDevice -Package $package
}

if (-not (Test-V11PlainDirectory $package.State)) {
    if ($mode -eq 'guard') { exit 0 }
    [Console]::Error.WriteLine('apply-v11: state-directory')
    exit 76
}

# A frozen device is read-only: refuse before any handle is opened, and again
# inside the engine after the lock is held.
if ((Get-V11PathKind (Join-Path $package.State 'freeze')) -ne 'absent') {
    [Console]::Error.WriteLine('apply-v11: frozen')
    exit 10
}

$lockPath = Join-Path $package.State 'apply.lock'
# A guard tick is read-only: a missing lock file is an init defect, not a
# reason to create one outside install.
if ($mode -eq 'guard' -and ((Get-V11PathKind $lockPath) -eq 'absent')) { exit 0 }
$code = 0
try {
    $code = Invoke-V11Locked -Path $lockPath -Body {
        Invoke-V11Apply -Package $package -Mode $mode
    }
} catch {
    [Console]::Error.WriteLine('apply-v11: state-write')
    exit 78
}

switch ($code) {
    75 { [Console]::Error.WriteLine('apply-v11: busy'); exit 75 }
    76 { [Console]::Error.WriteLine('apply-v11: lock-unavailable'); exit 76 }
    default { exit ([int]$code) }
}
