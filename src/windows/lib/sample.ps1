# lib/sample.ps1 - device-local probe pass used by one apply.
#
# Runs one temporary Xray instance per snapshot node on a loopback SOCKS port and
# measures latency, download speed, country and per-pool reachability. The probe
# window, attempt counts and per-probe timeouts come from sample.* in
# config/package.config.json; the URLs and thresholds come from the bundle's
# rules.json, which the controller built.
#
# Exit 0 when at least one row is eligible, 1 otherwise. Nothing here selects an
# executable from inbox content.
param(
    [Parameter(Mandatory = $true)][string]$Inbox,
    [Parameter(Mandatory = $true)][string]$Device,
    [Parameter(Mandatory = $true)][string]$Out,
    [Parameter(Mandatory = $true)][string]$Work
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'paths.ps1')
$P = Get-Package -PackageRoot (Split-Path $PSScriptRoot -Parent) -RequireDevice
if ($P.Device -cne $Device) { throw 'device-id-mismatch' }
$utf8 = New-Object Text.UTF8Encoding($false)
$Netstat = Join-Path $env:SystemRoot 'System32\netstat.exe'
$script:proc = $null; $script:probeStart = $null; $script:runDir = $null; $script:stage = $null
$script:cleanupFailed = $false

function Median($values) {
    $sorted = @($values | Sort-Object); $count = $sorted.Count
    if ($count -eq 0) { return $null }
    if ($count % 2) { return [double]$sorted[[int][math]::Floor($count / 2)] }
    return ([double]$sorted[($count / 2) - 1] + [double]$sorted[$count / 2]) / 2
}
function Stop-Probe {
    if ($null -eq $script:proc) { return }
    try {
        if (-not $script:proc.HasExited) {
            $current = Get-Process -Id $script:proc.Id -ErrorAction Stop
            if ($null -eq $script:probeStart -or $current.StartTime.ToUniversalTime().Ticks -ne $script:probeStart) { throw 'probe-identity-mismatch' }
            # Kill through the original process handle, never a fresh PID lookup.
            $script:proc.Kill(); if (-not $script:proc.WaitForExit(5000)) { throw 'probe-stop-timeout' }
        }
        $script:proc.Dispose(); $script:proc = $null; $script:probeStart = $null
    } catch { $script:cleanupFailed = $true; throw 'probe-cleanup-unconfirmed' }
}
function Listener-Lines {
    $result = Invoke-ProxyCommand -Exe $Netstat -ArgumentList @('-ano', '-p', 'tcp') -TimeoutMilliseconds 5000
    if ($result.Code -ne 0) { throw 'netstat-failed' }
    # Keep all TCP rows: without relying on localized state text, treating
    # connected sockets as busy is conservative and avoids port collisions.
    return @($result.Output -split "`r?`n" | Where-Object { $_ -match '^\s*TCP\s+\S+:\d+\s+\S+\s+\S+\s+\d+\s*$' })
}
function Owns-Port([int]$port) {
    if ($null -eq $script:proc -or $script:proc.HasExited) { return $false }
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction Stop |
            Where-Object { $_.LocalAddress -eq '127.0.0.1' })
        return ($listeners.Count -eq 1 -and [int]$listeners[0].OwningProcess -eq $script:proc.Id -and -not $script:proc.HasExited)
    } catch {
        # A TCP listening socket has the unspecified remote endpoint, unlike an
        # established connection. Confirm the exact PID and endpoint twice;
        # state text is localized and deliberately ignored.
        $pattern = '^\s*TCP\s+127\.0\.0\.1:' + $port + '\s+0\.0\.0\.0:0\s+\S+\s+' + $script:proc.Id + '\s*$'
        $first = @(Listener-Lines | Where-Object { $_ -match $pattern })
        if ($first.Count -ne 1) { return $false }
        Start-Sleep -Milliseconds 50
        $second = @(Listener-Lines | Where-Object { $_ -match $pattern })
        return ($second.Count -eq 1 -and -not $script:proc.HasExited)
    }
}
function Request([int]$port, [int]$seconds, [string]$url, [string]$dest, [long]$cap) {
    if (-not (Owns-Port $port)) { throw 'probe-listener-lost' }
    $arguments = @('--disable', '--globoff', '--noproxy', '', '--proxy', ("socks5h://127.0.0.1:{0}" -f $port), '--max-time', "$seconds", '-sS', '-o', $dest, '-w', '%{http_code} %{time_total} %{speed_download} %{size_download}')
    if ($cap -gt 0) { $arguments += @('--max-filesize', "$($cap + 1)") }
    $arguments += @('--url', $url)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $P.Curl; $info.Arguments = ConvertTo-ProxyArgv $arguments
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(($seconds + 5) * 1000)) { $process.Kill(); $process.WaitForExit(); $code = 124 } else { $code = $process.ExitCode }
        $text = $stdout.GetAwaiter().GetResult(); $errorText = $stderr.GetAwaiter().GetResult()
        if ($code -ne 0) { [IO.File]::AppendAllText((Join-Path $script:runDir 'curl.err'), $errorText + "`n", $utf8) }
        $result = @{ Code = $code; Output = $text }
    } finally { $process.Dispose() }
    if (-not (Owns-Port $port)) { throw 'probe-listener-lost' }
    $row = @{ rc = $result.Code; code = '000'; elapsed = 0.0; speed = 0.0; size = 0.0 }
    if ($result.Output -match '^\s*(\d{3})\s+([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s*$') {
        $culture = [Globalization.CultureInfo]::InvariantCulture
        $row.code = $Matches[1]; $row.elapsed = [double]::Parse($Matches[2], $culture)
        $row.speed = [double]::Parse($Matches[3], $culture); $row.size = [double]::Parse($Matches[4], $culture)
    }
    return $row
}
function New-Row($tag, $pools) {
    $sites = @{}; $http = @{}; $attempts = @{}; $successes = @{}
    foreach ($pool in $pools) { $sites[$pool.name] = $false; $http[$pool.name] = '000'; $attempts[$pool.name] = 0; $successes[$pool.name] = 0 }
    return @{ tag = $tag; country = ''; ip = ''; rtt = $null; speed = $null; latency_successes = 0; download_successes = 0; reliability = 0; eligible = $false; sites = $sites; http = $http; site_attempts = $attempts; site_successes = $successes }
}
$exitCode = 1
try {
    foreach ($exe in @($P.Xray, $P.Curl, $Netstat)) { if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'missing-dependency' } }
    foreach ($dir in @($Inbox, $Out, $Work)) { if (-not (Test-Path -LiteralPath $dir -PathType Container)) { throw 'directory-missing' } }
    $probeRoot = Join-Path $P.State 'probe-work'
    if (-not (Test-Path -LiteralPath $probeRoot -PathType Container)) { $null = New-Item -ItemType Directory -Path $probeRoot }
    $runDir = Join-Path $probeRoot ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $runDir
    $snapshot = Get-Content -LiteralPath (Join-Path $Inbox 'snapshot.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $rules = Get-Content -LiteralPath (Join-Path $Inbox 'rules.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $devices = Get-Content -LiteralPath (Join-Path $Inbox 'devices.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($snapshot.schema_version -ne 1 -or $rules.schema_version -ne 1 -or $devices.schema_version -ne 1) { throw 'invalid-schema' }
    $selected = @($devices.devices | Where-Object { $_.id -ceq $Device -and $_.enabled -ne $false })
    if ($selected.Count -ne 1) { throw 'device-not-enabled-or-unknown' }
    $dns = $selected[0].dns
    if ($dns -and $dns.ref) {
        $reference = [string]$dns.ref
        if ($reference -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*\.json$' -or $reference.Contains('..')) { throw 'invalid-dns-ref' }
        $dnsPath = Join-Path $Inbox $reference
        $item = Get-Item -LiteralPath $dnsPath -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'invalid-dns-ref' }
        $dns = Get-Content -LiteralPath $dnsPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    if ($dns) { foreach ($property in $dns.PSObject.Properties) { if ($property.Name -notin @('hosts', 'servers')) { throw 'invalid-dns' } } }
    $probe = $rules.probe; $pools = @($rules.pools); $nodes = @($snapshot.nodes)
    foreach ($value in @($probe.download_bytes, $probe.download_rounds, $probe.protected_rounds)) { if ($null -eq $value -or $value -isnot [ValueType] -or $value -lt 1 -or $value -gt 2147483647 -or [math]::Floor($value) -ne $value) { throw 'invalid-probe-settings' } }
    foreach ($url in @($probe.latency_url, $probe.download_url, $probe.country_url) + @($pools | ForEach-Object { $_.site.url })) { if ($url -notmatch '^https://[^\s\x00-\x1f]+$') { throw 'invalid-probe-settings' } }
    $tags = @{}; $names = @{}
    foreach ($node in $nodes) { if (-not $node.tag -or $tags.ContainsKey([string]$node.tag) -or -not $node.outbound) { throw 'invalid-node' }; $tags[[string]$node.tag] = $true }
    foreach ($pool in $pools) { if (-not $pool.name -or $names.ContainsKey([string]$pool.name) -or @($pool.site.codes).Count -eq 0) { throw 'invalid-pool' }; $names[[string]$pool.name] = $true }
    $rows = New-Object System.Collections.ArrayList
    foreach ($node in $nodes) { $null = $rows.Add((New-Row $node.tag $pools)) }
    $failed = $false; $index = 0
    foreach ($node in $nodes) {
        $row = $rows[$index]; $index++
        try {
            $busy = @{}
            foreach ($line in (Listener-Lines)) { if ($line -match '^\s*TCP\s+\S+:(\d+)\s') { $busy[[int]$Matches[1]] = $true } }
            $port = 0
            for ($candidate = $P.Sample.PortWindowStart; $candidate -lt $P.Sample.PortWindowEnd; $candidate++) {
                if (-not $busy.ContainsKey($candidate) -and $candidate -ne $selected[0].health_port) { $port = $candidate; break }
            }
            if (-not $port) { throw 'port-unavailable' }
            $config = @{ log = @{ loglevel = $P.LogLevel }; inbounds = @(@{ listen = '127.0.0.1'; port = $port; protocol = 'socks'; tag = 'sample-in'; settings = @{ auth = 'noauth'; udp = $false } }); outbounds = @($node.outbound, @{ tag = 'direct'; protocol = 'freedom' }); routing = @{ rules = @(@{ type = 'field'; inboundTag = @('sample-in'); outboundTag = [string]$node.outbound.tag }) } }
            $configPath = Join-Path $runDir 'probe.json'
            [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 100 -Compress), $utf8)
            $script:proc = Start-Process -FilePath $P.Xray -ArgumentList (ConvertTo-ProxyArgv @('run', '-config', $configPath)) -RedirectStandardOutput (Join-Path $runDir 'probe.out') -RedirectStandardError (Join-Path $runDir 'probe.err') -PassThru -WindowStyle Hidden
            # Windows has no /proc starttime; UTC StartTime ticks are the
            # equivalent process-birth identity for PID reuse checks.
            $script:probeStart = (Get-Process -Id $script:proc.Id -ErrorAction Stop).StartTime.ToUniversalTime().Ticks
            [IO.File]::WriteAllText((Join-Path $runDir 'probe.pid'), ([string]$script:proc.Id + "`n"), $utf8)
            [IO.File]::WriteAllText((Join-Path $runDir 'probe.starttime'), ([string]$script:probeStart + "`n"), $utf8)
            $owned = $false
            for ($try = 0; $try -lt $P.Sample.ReadyAttempts; $try++) {
                if (Owns-Port $port) { $owned = $true; break }
                Start-Sleep -Milliseconds $P.Sample.ReadyIntervalMs
            }
            if (-not $owned) { throw 'probe-start-failed' }
            $latency = New-Object System.Collections.ArrayList; $download = New-Object System.Collections.ArrayList
            for ($i = 0; $i -lt $P.Sample.LatencyAttempts; $i++) {
                $result = Request $port $P.Sample.LatencyTimeout $probe.latency_url 'NUL' 65536
                if ($result.rc -eq 0 -and $result.code -in $P.Health.LatencyCodes) { $null = $latency.Add($result.elapsed) }
            }
            if ($latency.Count -ge 2) {
                for ($i = 0; $i -lt $probe.download_rounds; $i++) {
                    $result = Request $port $P.Sample.DownloadTimeout ($probe.download_url + $probe.download_bytes) 'NUL' $probe.download_bytes
                    if ($result.rc -eq 0 -and $result.code -eq '200' -and $result.size -eq $probe.download_bytes) { $null = $download.Add($result.speed) }
                }
            }
            $row.latency_successes = $latency.Count; $row.download_successes = $download.Count
            $row.rtt = Median $latency; $row.speed = Median $download
            $row.reliability = ($latency.Count + $download.Count) / ($P.Sample.LatencyAttempts + [double]$probe.download_rounds)
            $row.eligible = ($latency.Count -ge 2 -and $download.Count -eq $probe.download_rounds -and $row.rtt -gt 0 -and $row.speed -gt 0)
            if ($download.Count -eq $probe.download_rounds) {
                $trace = Join-Path $runDir 'trace.txt'; $result = Request $port $P.Sample.SiteTimeout $probe.country_url $trace 65536
                if ($result.rc -eq 0 -and $result.code -eq '200' -and (Test-Path -LiteralPath $trace)) {
                    $lines = @(Get-Content -LiteralPath $trace); $loc = @($lines | Where-Object { $_ -match '^loc=' }); $ip = @($lines | Where-Object { $_ -match '^ip=' })
                    if ($loc.Count -eq 1 -and $loc[0] -cmatch '^loc=([A-Z]{2})$') { $row.country = $Matches[1] }
                    if ($ip.Count -eq 1) { $address = $null; if ([Net.IPAddress]::TryParse($ip[0].Substring(3), [ref]$address)) { $row.ip = $address.ToString() } }
                }
                foreach ($pool in $pools) {
                    if ($pool.enabled -eq $false) { continue }
                    $required = 1; if ($pool.empty_policy -eq 'block') { $required = [int]$probe.protected_rounds }
                    for ($i = 0; $i -lt $required; $i++) {
                        $result = Request $port $P.Sample.SiteTimeout $pool.site.url 'NUL' 0; $row.site_attempts[$pool.name]++; $row.http[$pool.name] = $result.code
                        if ($result.rc -ne 0 -or [int]$result.code -notin @($pool.site.codes)) { break }
                        $row.site_successes[$pool.name]++
                    }
                    $row.sites[$pool.name] = ($row.site_successes[$pool.name] -eq $required)
                }
            }
        } catch {
            $row.eligible = $false; $failed = $true
            [Console]::Error.WriteLine(('sample: probe-failed index={0}' -f ($index - 1)))
        } finally { Stop-Probe }
    }
    $stage = Join-Path $Out ('.sample.' + [guid]::NewGuid().ToString('N') + '.json')
    [IO.File]::WriteAllText($stage, (ConvertTo-Json -InputObject @($rows.ToArray()) -Depth 100), $utf8)
    $destination = Join-Path $Out 'measurements.json'
    if (Test-Path -LiteralPath $destination -PathType Leaf) { [IO.File]::Replace($stage, $destination, $null) } else { [IO.File]::Move($stage, $destination) }
    $stage = $null
    if (-not $failed -and @($rows | Where-Object { $_.eligible }).Count -gt 0) { $exitCode = 0 }
} catch { [Console]::Error.WriteLine('sample: run-failed') }
finally {
    try { Stop-Probe } catch { $exitCode = 1 }
    if ($stage -and (Test-Path -LiteralPath $stage)) { try { Remove-Item -LiteralPath $stage -Force } catch { $exitCode = 1 } }
    if ($runDir -and -not $script:cleanupFailed -and (Test-Path -LiteralPath $runDir)) {
        if ($exitCode -ne 0 -and (Test-Path -LiteralPath (Join-Path $runDir 'curl.err'))) {
            [Console]::Error.WriteLine(('sample: curl diagnostics retained at {0}' -f $runDir))
        } else { try { Remove-Item -LiteralPath $runDir -Recurse -Force } catch { $exitCode = 1 } }
    }
    if ($script:cleanupFailed) { $exitCode = 1; [Console]::Error.WriteLine('sample: probe-cleanup-unconfirmed') }
}
exit $exitCode
