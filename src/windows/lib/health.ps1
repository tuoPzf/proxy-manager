# lib/health.ps1 - read-only health probe over an applied configuration.
#
# Exit codes: 0 healthy (every populated pool proven by its own path), 2 verified
# degraded (a fail-closed or fallback pool answered structurally, or a populated
# pool has no probe path), 1 failing, 124 aggregate timeout, 125 unavailable
# prerequisites.
#
# A populated pool without its own probe evidence is unverified, never healthy:
# it makes the whole check degraded so 0 only ever means every pool verified.
[CmdletBinding()]
param(
    [string]$Config,
    [string]$Rules,
    [ValidateRange(0, 65535)][int]$HealthPort = 0,
    [int]$TimeoutSeconds = 0
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent)
if (-not $Config) { $Config = $P.Config }
$committed = 'no'
if (-not $Rules) { $Rules = $P.Applied; $committed = 'yes' }
if ($TimeoutSeconds -le 0) { $TimeoutSeconds = $P.Health.ProbeTimeoutSeconds }
$portFilter = Join-Path $P.JqDir 'health-port.jq'
$planFilter = Join-Path $P.JqDir 'health-plan.jq'
foreach ($path in @($Config, $Rules, $P.Curl, $P.Jq, $portFilter, $planFilter)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { exit 125 }
}

$clock = [Diagnostics.Stopwatch]::StartNew()
function Get-RemainingMs { [int][Math]::Max(0, $TimeoutSeconds * 1000 - $clock.ElapsedMilliseconds) }
function Invoke-Probe([string]$Url) {
    Invoke-ProxyCommand -Exe $P.Curl -ArgumentList @('--disable', '--globoff', '--silent',
        '--noproxy', '', '--proxy', $proxy, '--max-time', "$($P.Health.ProbeMaxSeconds)",
        '-o', 'NUL', '-w', '%{http_code}', '--', $Url) -TimeoutMilliseconds (Get-RemainingMs)
}
# A single transport failure must not roll back an otherwise good candidate:
# retry once like the latency probe. HTTP codes are never retried.
function Invoke-SiteProbe([string]$Url) {
    $result = Invoke-Probe $Url
    if ($result.Code -eq 124) { return $result }
    if ($result.Code -ne 0) {
        Start-Sleep -Seconds $P.Health.RetryDelaySeconds
        $result = Invoke-Probe $Url
    }
    return $result
}

try {
    $portResult = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-e', '-f', $portFilter, $Config) -TimeoutMilliseconds (Get-RemainingMs)
    if ($portResult.Code -eq 124) { exit 124 }
    if ($portResult.Code -ne 0) { throw 'invalid-health-inbound' }
    $port = [int]($portResult.Output.Trim())
    if ($HealthPort -ne 0 -and $port -ne $HealthPort) { throw 'port-mismatch' }
    $proxy = "socks5h://127.0.0.1:$port"
    $planResult = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-ce', '--arg', 'committed', $committed,
        '--slurpfile', 'r', $Rules, '-f', $planFilter, $Config) -TimeoutMilliseconds (Get-RemainingMs)
    if ($planResult.Code -eq 124) { exit 124 }
    if ($planResult.Code -ne 0) { throw 'invalid-pool-config' }
    $plan = ConvertFrom-Json -InputObject $planResult.Output

    $probe = Invoke-Probe $plan.latency
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        if ($probe.Code -eq 124) { exit 124 }
        if ($probe.Code -eq 0 -and $probe.Output.Trim() -in $P.Health.LatencyCodes) { break }
        if ($attempt -lt 2) { Start-Sleep -Seconds 5; $probe = Invoke-Probe $plan.latency }
    }
    $local = 'healthy'; $result = 0
    if ($probe.Code -ne 0 -or $probe.Output.Trim() -notin $P.Health.LatencyCodes) { $local = 'unreachable'; $result = 1 }
    $status = @{ openai = 'unknown'; claude = 'unknown' }
    $pools = @(); $extra = @(); $unverified = @()
    foreach ($site in $plan.sites) {
        $state = 'unreachable'
        if ($site.mode -eq 'blocked') {
            # Structure only: an empty fail-closed pool answers nothing itself,
            # and any 200 through auto belongs to another route.
            $state = 'empty'
            if ($result -eq 0) { $result = 2 }
        } elseif ($site.mode -eq 'fallback') {
            $probe = Invoke-SiteProbe $site.url
            if ($probe.Code -eq 124) { exit 124 }
            if ($probe.Code -eq 0 -and $probe.Output.Trim() -in $site.codes) {
                $state = 'fallback'
                if ($result -eq 0) { $result = 2 }
            } else {
                $state = 'unreachable'; $result = 1
            }
        } elseif ($site.mode -eq 'populated') {
            if ($site.probe -ne 'path' -or -not [bool]$site.covered) {
                if ($site.filter -eq 'none') {
                    # filter:none pools have no site gate by design, so they have
                    # no pool-owned probe path on purpose. Report them without
                    # treating the absence as a fault or a degradation.
                    $state = 'unfiltered'
                } else {
                    # No pool-owned probe path (or the URL host is outside the pool
                    # domains): the auto probe cannot stand in for this pool, so the
                    # pool stays unverified and the overall result is degraded.
                    $state = 'unverified'
                    if ($result -eq 0) { $result = 2 }
                    $unverified += [string]$site.name
                }
            } else {
                $probe = Invoke-SiteProbe $site.url
                if ($probe.Code -eq 124) { exit 124 }
                if ($probe.Code -eq 0 -and $probe.Output.Trim() -in $site.codes) { $state = 'healthy' }
                else { $state = 'unreachable'; $result = 1 }
            }
        } else { throw 'invalid-pool-config' }
        $pools += "$($site.name)=$($site.num)/0"
        if ($site.name -in @('openai', 'claude')) { $status[$site.name] = $state }
        else { $extra += "$($site.name)=$state" }
    }
    Write-Output "HEALTH openai=$($status.openai) claude=$($status.claude) local=$local"
    if ($pools.Count) { Write-Output ('POOLS ' + ($pools -join ' ')) }
    if ($extra.Count) { Write-Output ('PROTECTED ' + ($extra -join ' ')) }
    if ($unverified.Count) { Write-Output ('UNVERIFIED ' + ($unverified -join ' ')) }
    exit $result
} catch {
    Write-Output 'HEALTH openai=unknown claude=unknown local=invalid'
    exit 1
}
