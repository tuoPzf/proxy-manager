# lib/health.ps1 - read-only per-member health probe over an applied configuration.
#
# Exit codes: 0 healthy (every enabled pool reached its minimum available member
# count), 2 verified degraded (a fail-closed empty pool answered structurally),
# 1 failing (a pool fell below its minimum, unverified, or the probe itself
# failed), 124 aggregate timeout, 125 unavailable prerequisites.
#
# Every populated pool's members are probed independently through a private
# temporary Xray instance with one loopback SOCKS inbound per member, routed
# directly to that member's outbound (landing + relay hop when present). No
# production balancer or observatory is used. Workers are bounded by the
# HEALTH_PROBE_WORKERS environment variable (default 2) so only a few curl
# probes run at once. Thresholds: members 1->1, 2->1, 3->2, 4->2.
[CmdletBinding()]
param(
    [string]$Config,
    [string]$Rules,
    [ValidateRange(0, 65535)][int]$HealthPort = 0,
    [int]$TimeoutSeconds = 0
)
$clock = [Diagnostics.Stopwatch]::StartNew()
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
. (Join-Path $PSScriptRoot 'acl.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent)
if (-not $Config -or -not $Rules) {
    $active = ''
    try { $active = ([IO.File]::ReadAllText((Join-Path $P.State 'active'))).Trim() } catch { }
    if ($active -notmatch '^[0-9a-fA-F]{16}$') { exit 125 }
    $genDir = Join-Path (Join-Path $P.State 'generations') $active
    if (-not $Config) { $Config = Join-Path $genDir 'config.json' }
    if (-not $Rules) { $Rules = Join-Path $genDir 'rules.json' }
}
$committed = 'no'
if ($TimeoutSeconds -le 0) { $TimeoutSeconds = $P.Health.ProbeTimeoutSeconds }
$portFilter = Join-Path $P.JqDir 'health-port.jq'
$planFilter = Join-Path $P.JqDir 'health-plan.jq'
foreach ($path in @($Config, $Rules, $P.Curl, $P.Jq, $P.Xray, $portFilter, $planFilter)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { exit 125 }
}

$workers = 2
if (-not [string]::IsNullOrWhiteSpace($env:HEALTH_PROBE_WORKERS)) {
    $parsedWorkers = 0
    if ([int]::TryParse($env:HEALTH_PROBE_WORKERS, [ref]$parsedWorkers)) { $workers = $parsedWorkers }
}
if ($workers -lt 1) { $workers = 1 }
if ($workers -gt 8) { $workers = 8 }

$budgetMs = [int][Math]::Max(0, $TimeoutSeconds * 1000 - 1000)
function Get-RemainingMs { [int][Math]::Max(0, $budgetMs - $clock.ElapsedMilliseconds) }

function Write-Utf8NoBom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

function Get-HealthSecret {
    $bytes = [byte[]]::new(24)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Test-HealthPortFree([int]$Port) {
    $listener = $null
    try {
        $listener = New-Object -TypeName System.Net.Sockets.TcpListener -ArgumentList @(
            [Net.IPAddress]::Parse('127.0.0.1'), $Port)
        $listener.Start()
        return $true
    } catch { return $false }
    finally { if ($null -ne $listener) { try { $listener.Stop() } catch { } } }
}

function Get-HealthPorts([int]$Count, [int]$Reserved) {
    if ((Get-RemainingMs) -le 0) { return $null }
    $busy = @{}
    try {
        foreach ($connection in @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
            $p = [int]$connection.LocalPort
            if ($p -ge 1 -and $p -le 65535) { $busy[$p] = $true }
        }
    } catch { }
    if ($Reserved -ge 1 -and $Reserved -le 65535) { $busy[$Reserved] = $true }
    $result = @()
    $seed = $PID
    for ($offset = 0; $offset -lt 12000 -and $result.Count -lt $Count; $offset++) {
        if (($offset % 64) -eq 0 -and (Get-RemainingMs) -le 0) { return $null }
        $candidate = 18000 + (($seed + $offset) % 12000)
        if ($busy.ContainsKey($candidate)) { continue }
        if (-not (Test-HealthPortFree $candidate)) { continue }
        $busy[$candidate] = $true
        $result += $candidate
    }
    if ($result.Count -ne $Count) { return $null }
    return $result
}

function Start-HealthChild {
    param([string]$Exe, [string[]]$ArgumentList, [string]$AssetDir = '')
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Exe
    $info.Arguments = ConvertTo-ProxyArgv $ArgumentList
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    $previous = $env:XRAY_LOCATION_ASSET
    try {
        if (-not [string]::IsNullOrEmpty($AssetDir)) { $env:XRAY_LOCATION_ASSET = $AssetDir }
        $process = [Diagnostics.Process]::Start($info)
    } finally { $env:XRAY_LOCATION_ASSET = $previous }
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    return @{ Proc = $process; Out = $stdout; Err = $stderr }
}

function Stop-HealthChild {
    param($Child)
    if ($null -eq $Child -or $null -eq $Child.Proc) { return $true }
    $p = $Child.Proc
    try {
        if (-not $p.HasExited) {
            try { $p.Kill() } catch { }
            try { $null = $p.WaitForExit(1000) } catch { }
        }
        $gone = $p.HasExited
    } catch { $gone = $false }
    try { $p.Dispose() } catch { }
    return $gone
}

function Test-AllHealthListening($Ports, [int]$ProcessId) {
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.LocalAddress -eq '127.0.0.1' -and [int]$_.OwningProcess -eq $ProcessId })
        $seen = @{}
        foreach ($l in $listeners) { $seen[[int]$l.LocalPort] = $true }
        foreach ($port in $Ports) { if (-not $seen.ContainsKey([int]$port)) { return $false } }
        return $true
    } catch { return $false }
}

$port = 0
$tmp = $null
$xrayChild = $null
$running = New-Object System.Collections.ArrayList
$exitCode = 1
$outputLines = New-Object System.Collections.ArrayList

try {
    $portResult = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-e', '-f', $portFilter, $Config) -TimeoutMilliseconds (Get-RemainingMs)
    if ($portResult.Code -eq 124) { $exitCode = 124; throw 'timeout' }
    if ($portResult.Code -ne 0) { throw 'invalid-health-inbound' }
    $port = [int]($portResult.Output.Trim())
    if ($HealthPort -ne 0 -and $port -ne $HealthPort) { throw 'port-mismatch' }

    $planResult = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-ce', '--arg', 'committed', $committed,
        '--arg', 'secret', '', '--slurpfile', 'spec', $Rules, '--slurpfile', 'r', $Rules,
        '-f', $planFilter, $Config) -TimeoutMilliseconds (Get-RemainingMs)
    if ($planResult.Code -eq 124) { $exitCode = 124; throw 'timeout' }
    if ($planResult.Code -ne 0) { throw 'invalid-pool-config' }
    $plan = ConvertFrom-Json -InputObject $planResult.Output

    $units = @()
    $units += $plan.auto
    if ($null -ne $plan.sites) { foreach ($site in @($plan.sites)) { $units += $site } }
    $tasks = @()
    foreach ($unit in $units) {
        $members = @()
        if ($null -ne $unit.members) { $members = @($unit.members) }
        foreach ($member in $members) {
            $codes = @()
            if ($null -ne $unit.codes) { $codes = @($unit.codes | ForEach-Object { [string]$_ }) }
            $tasks += [pscustomobject]@{
                Idx = ($tasks.Count + 1); Pool = [string]$unit.name; Tag = [string]$member;
                Url = [string]$unit.url; Codes = $codes; Port = 0
            }
        }
    }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('pm-health-' + [guid]::NewGuid().ToString('N'))
    New-ProtectedDirectory -Path $tmp -Acl $P.Acl
    $curlConf = Join-Path $tmp 'curl.conf'
    $secret = ''
    if ($tasks.Count -gt 0) {
        $ports = Get-HealthPorts -Count $tasks.Count -Reserved $port
        if ($null -eq $ports) { throw 'port-window-unavailable' }
        $secret = Get-HealthSecret
        if ($secret.Length -ne 48) { throw 'secret-failed' }
        Write-Utf8NoBom $curlConf ('proxy-user = "probe:' + $secret + '"' + "`n")
        for ($i = 0; $i -lt $tasks.Count; $i++) { $tasks[$i].Port = [int]$ports[$i] }

        $spec = @()
        foreach ($t in $tasks) {
            $spec += [pscustomobject]@{ tag = $t.Tag; port = [int]$t.Port; inbound = ('pm-health-probe-' + $t.Idx) }
        }
        $specPath = Join-Path $tmp 'probe-spec.json'
        $specJson = '[' + ((@($spec) | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 5 -Compress }) -join ',') + ']'
        Write-Utf8NoBom $specPath ($specJson + "`n")
        $probeResult = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-c', '-e', '--arg', 'mode', 'probe',
            '--arg', 'secret', $secret, '--arg', 'committed', 'no',
            '--slurpfile', 'spec', $specPath, '--slurpfile', 'r', $Rules,
            '-f', $planFilter, $Config) -TimeoutMilliseconds (Get-RemainingMs)
        if ($probeResult.Code -eq 124) { $exitCode = 124; throw 'timeout' }
        if ($probeResult.Code -ne 0) { throw 'invalid-probe-config' }
        $probeCfg = Join-Path $tmp 'probe.json'
        Write-Utf8NoBom $probeCfg ($probeResult.Output.Trim() + "`n")
        $xrayChild = Start-HealthChild -Exe $P.Xray -ArgumentList @('run', '-config', $probeCfg) -AssetDir ([string]$P.XrayAsset)

        $portList = @($tasks | ForEach-Object { [int]$_.Port })
        $waitMs = [Math]::Min(3000, (Get-RemainingMs))
        $waitUntil = [DateTime]::UtcNow.AddMilliseconds([Math]::Max(0, $waitMs))
        while ([DateTime]::UtcNow -lt $waitUntil) {
            if ($xrayChild.Proc.HasExited) { break }
            if (Test-AllHealthListening -Ports $portList -ProcessId ([int]$xrayChild.Proc.Id)) { break }
            Start-Sleep -Milliseconds 100
        }
    }

    # Bounded curl worker pool. Each curl process targets one private inbound.
    $results = @{}
    if ($tasks.Count -gt 0) {
        if ((Get-RemainingMs) -le 0) { $exitCode = 124; throw 'timeout' }
        $usable = [int][Math]::Floor(([Math]::Floor((Get-RemainingMs) / 1000)) * 0.75)
        if ($usable -lt 1) { $usable = 1 }
        $waves = [int][Math]::Ceiling($tasks.Count / $workers)
        if ($waves -gt $usable) {
            $workers = [int][Math]::Ceiling($tasks.Count / $usable)
            if ($workers -gt 8) { $workers = 8 }
            if ($workers -lt 1) { $workers = 1 }
            $waves = [int][Math]::Ceiling($tasks.Count / $workers)
        }
        $probeLimit = [int][Math]::Floor($usable / $waves)
        if ($probeLimit -lt 1) { $probeLimit = 1 }
        if ($probeLimit -gt [int]$P.Health.ProbeMaxSeconds) { $probeLimit = [int]$P.Health.ProbeMaxSeconds }
        $connectTimeout = [Math]::Min(4, $probeLimit)
        if ($connectTimeout -lt 1) { $connectTimeout = 1 }

        $next = 0
        while ($next -lt $tasks.Count -or $running.Count -gt 0) {
            if ((Get-RemainingMs) -le 0) { $exitCode = 124; throw 'timeout' }
            while ($next -lt $tasks.Count -and $running.Count -lt $workers) {
                $remainSec = [int][Math]::Floor((Get-RemainingMs) / 1000)
                if ($remainSec -lt 1) { break }
                $t = $tasks[$next]
                $taskLimit = [Math]::Min($probeLimit, $remainSec)
                if ($taskLimit -lt 1) { $taskLimit = 1 }
                $argv = @('--disable', '--config', $curlConf, '--globoff', '--noproxy', '',
                    '--proxy', ('socks5h://127.0.0.1:' + $t.Port), '--proto', '=https',
                    '--connect-timeout', [string]$connectTimeout, '--max-time', [string]$taskLimit,
                    '-sS', '-o', 'NUL', '-w', '%{http_code}', '--', $t.Url)
                try {
                    $child = Start-HealthChild -Exe $P.Curl -ArgumentList $argv
                    [void]$running.Add([pscustomobject]@{ Task = $t; Child = $child; Started = [DateTime]::UtcNow; Limit = $taskLimit })
                } catch {
                    $results[$t.Idx] = @{ Ok = $false; Code = '000' }
                }
                $next++
            }
            for ($i = $running.Count - 1; $i -ge 0; $i--) {
                $item = $running[$i]
                $done = $false
                $code = '000'
                $ok = $false
                try {
                    if ($item.Child.Proc.HasExited) {
                        $done = $true
                        $text = ''
                        try { $text = ([string]$item.Child.Out.GetAwaiter().GetResult()).Trim() } catch { }
                        try { $null = $item.Child.Err.GetAwaiter().GetResult() } catch { }
                        if ($item.Child.Proc.ExitCode -eq 0 -and $text -match '^[0-9]{3}$') { $code = $text }
                        if ($item.Child.Proc.ExitCode -eq 0 -and ($item.Task.Codes -contains $code)) { $ok = $true }
                    } elseif (([DateTime]::UtcNow - $item.Started).TotalSeconds -gt ($item.Limit + 2)) {
                        $done = $true
                    }
                } catch { $done = $true }
                if ($done) {
                    $results[$item.Task.Idx] = @{ Ok = $ok; Code = $code }
                    [void](Stop-HealthChild $item.Child)
                    $running.RemoveAt($i)
                }
            }
            if ($running.Count -gt 0) { Start-Sleep -Milliseconds 30 }
        }
    }

    $openai = 'unknown'; $claude = 'unknown'; $local = 'healthy'; $extra = @(); $pools = @(); $unverified = @(); $details = @()
    $result = 0
    foreach ($unit in $units) {
        $name = [string]$unit.name
        $mode = [string]$unit.mode
        $available = 0
        $taskList = @($tasks | Where-Object { $_.Pool -eq $name })
        foreach ($t in $taskList) {
            $r = $results[$t.Idx]
            if ($null -ne $r -and $r.Ok) { $available++ }
            $st = if ($null -ne $r -and $r.Ok) { 'ok' } else { 'unreachable' }
            $cd = if ($null -ne $r) { [string]$r.Code } else { '000' }
            $details += ("MEMBER {0} {1} status={2} code={3}" -f $name, $t.Tag, $st, $cd)
        }
        $required = [int]$unit.required
        $status = ''
        switch ($mode) {
            'blocked' {
                $status = 'empty'
                if ($result -eq 0) { $result = 2 }
            }
            'auto' {
                if ($available -ge $required) { $status = 'healthy' } else { $status = 'unreachable'; $result = 1 }
                $local = $status
            }
            'fallback' {
                if ($available -ge $required) { $status = 'fallback' } else { $status = 'unreachable'; $result = 1 }
            }
            'populated' {
                $pfilter = [string]$unit.filter
                $covered = [bool]$unit.covered
                if ($pfilter -ne 'none' -and ([string]$unit.probe -ne 'path' -or -not $covered)) {
                    $status = 'unverified'
                    $unverified += $name
                    $result = 1
                } elseif ($available -ge $required) {
                    $status = 'healthy'
                } else {
                    $status = 'unreachable'; $result = 1
                }
            }
            default { throw 'invalid-pool-config' }
        }
        if ($name -ne 'auto') {
            $pools += ("{0}={1}/0" -f $name, [string]$unit.display_num)
            $details += ("SITE {0} mode={1} path={2} status={3} available={4} required={5}" -f $name, $mode, [string]$unit.probe, $status, $available, $required)
            switch ($name) {
                'openai' { $openai = $status }
                'claude' { $claude = $status }
                default { $extra += ("{0}={1}" -f $name, $status) }
            }
        }
    }
    [void]$outputLines.Add("HEALTH openai=$openai claude=$claude local=$local")
    foreach ($d in $details) { [void]$outputLines.Add($d) }
    if ($pools.Count -gt 0) { [void]$outputLines.Add('POOLS ' + ($pools -join ' ')) }
    if ($extra.Count -gt 0) { [void]$outputLines.Add('PROTECTED ' + ($extra -join ' ')) }
    if ($unverified.Count -gt 0) { [void]$outputLines.Add('UNVERIFIED ' + ($unverified -join ' ')) }
    $exitCode = $result
} catch {
    if ($exitCode -eq 124) {
        $outputLines = New-Object System.Collections.ArrayList
    } elseif ($outputLines.Count -eq 0) {
        [void]$outputLines.Add('HEALTH openai=unknown claude=unknown local=invalid')
        $exitCode = 1
    }
} finally {
    foreach ($item in @($running)) { [void](Stop-HealthChild $item.Child) }
    if ($null -ne $xrayChild) { [void](Stop-HealthChild $xrayChild) }
    if ($null -ne $tmp -and (Test-Path -LiteralPath $tmp)) {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { }
    }
}
foreach ($line in $outputLines) { Write-Output $line }
exit $exitCode
