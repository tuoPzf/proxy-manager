# platform/windows/v11-hooks.ps1 - Windows platform hooks for the v1.1
# transaction engine (design v6 2.5, v7 items 2/8/14; stage B).
#
# Dot-sourced by lib/v11/apply.ps1 before the transaction runs. The engine binds
# $script:V11Package to the resolved package table (lib/paths.ps1) and calls
# these functions with the transaction lock held:
#
#   platform_prepare_base  WORK BASE PARAMS         first-bundle base creation
#   Invoke-V11PlatformMeasure WORK OUT [-Shard I/K] device-local ranking
#   platform_materialize   WORK BASE PARAMS OUT     build + `xray run -test`
#   platform_restart       GEN_DIR                  XML -> Restart-Service
#   platform_verify        GEN_DIR                  run-generation proof
#   platform_health        GEN_DIR                  0 ok / 2 degraded / other
#   platform_healthy       GEN_DIR                  read-only 204 probe
#   platform_stop          GEN_DIR                  stop + confirm exit
#
# Device-local measurement (Invoke-V11PlatformMeasure) is the Windows twin of
# the POSIX platform_measure hook: the snapshot's nodes are probed on *this*
# device, through a throw-away Xray process per node bound to 127.0.0.1 on a
# proved-free high port, and the ranked array is written to OUT. The controller's
# run.json is delivery metadata and is never used as a ranking. Probes use the
# same rules document, rounds, timeouts and scoring fields as core/sample.sh, so
# both packages produce interchangeable measurement rows. Like the POSIX hook it
# fans out by snapshot-index residue class (V11_MEASURE_SHARDS, default 4, at
# most 8) and merges by the snapshot's own node order before ranking once.
#
# Run-generation proof is the Windows equivalent of the POSIX /proc proof:
#
#   * the WinSW service is running and its ProcessId is the one recorded when
#     the service was (re)started;
#   * exactly one *direct child* named xray.exe exists (more than one is a
#     failure, not a warning);
#   * Win32_Process.CommandLine carries the generation config path as an exact
#     argv element, not as a substring;
#   * config.json hashes to meta.json and carries the protected ACL (only the
#     configured SYSTEM/Administrators identities);
#   * Get-NetTCPConnection shows the health port LISTENed by that child, and an
#     Established connection owned by the same child is observed while a health
#     request runs - the request before/after must see the same service PID and
#     the same child PID/creation time.
#
# The HTTP 204 belongs to platform_health. Keeping it out of platform_verify is
# what lets a provably fail-closed empty pool commit as applied-degraded
# instead of rolling back.

$script:V11HealthUrl = 'https://www.gstatic.com/generate_204'
$script:V11ServiceStatName = 'service-stat.json'

function Get-V11HookPackage {
    if ($null -eq $script:V11Package) { throw 'v11-hooks: package is not bound' }
    return $script:V11Package
}

function Get-V11JqPath {
    param([hashtable]$Package)
    if ([string]::IsNullOrEmpty([string]$Package.Jq)) { throw 'v11-hooks: jq is not configured' }
    return [string]$Package.Jq
}

function Get-V11ServiceStatPath {
    param([hashtable]$Package)
    return (Join-Path $Package.State $script:V11ServiceStatName)
}

function Get-V11CimTime {
    param($Value)
    if ($null -eq $Value) { return '' }
    try {
        if ($Value -is [datetime]) { return [string]$Value.ToUniversalTime().Ticks }
        $parsed = [datetime]::MinValue
        if ([datetime]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$parsed)) {
            return [string]$parsed.Ticks
        }
    } catch { }
    return ''
}

function Get-V11ServiceProcessId {
    param([hashtable]$Package)
    $name = ([string]$Package.XrayService).Replace("'", "''")
    try {
        $service = Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $name + "'") -ErrorAction Stop
    } catch {
        return -1
    }
    if ($null -eq $service) { return 0 }
    return [int]$service.ProcessId
}

function Get-V11XrayChildren {
    param([int]$ParentPid)
    if ($ParentPid -le 0) { return @() }
    $children = @(Get-CimInstance -ClassName Win32_Process -Filter ("ParentProcessId=" + $ParentPid) -ErrorAction Stop)
    return @($children | Where-Object { ([string]$_.Name) -ieq 'xray.exe' })
}

# Split a Win32_Process.CommandLine string into argv elements. Windows quoting
# is close enough here because the only producers are this package's own
# ConvertTo-ProxyArgv and the WinSW <arguments> element: double quotes group,
# a backslash run only escapes a following quote, and whitespace separates.
function ConvertTo-V11CommandLineTokens {
    param([string]$CommandLine)
    $tokens = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrEmpty($CommandLine)) { return @() }
    $current = New-Object Text.StringBuilder
    $inQuotes = $false
    $i = 0
    while ($i -lt $CommandLine.Length) {
        $ch = $CommandLine[$i]
        if ($ch -eq '\') {
            $run = 0
            while ($i + $run -lt $CommandLine.Length -and $CommandLine[$i + $run] -eq '\') { $run++ }
            $next = if ($i + $run -lt $CommandLine.Length) { $CommandLine[$i + $run] } else { [char]0 }
            if ($next -eq '"') {
                $pairs = [Math]::Floor($run / 2)
                for ($p = 0; $p -lt $pairs; $p++) { $null = $current.Append('\') }
                if (($run % 2) -eq 1) { $null = $current.Append('"'); $i += $run + 1; continue }
                $i += $run
                continue
            }
            for ($p = 0; $p -lt $run; $p++) { $null = $current.Append('\') }
            $i += $run
            continue
        }
        if ($ch -eq '"') {
            $inQuotes = -not $inQuotes
            $i++
            continue
        }
        if (-not $inQuotes -and [char]::IsWhiteSpace($ch)) {
            if ($current.Length -gt 0) { $tokens.Add($current.ToString()); $null = $current.Clear() }
            $i++
            continue
        }
        $null = $current.Append($ch)
        $i++
    }
    if ($current.Length -gt 0) { $tokens.Add($current.ToString()) }
    return $tokens.ToArray()
}

function Test-V11CommandLineHas {
    param([string]$CommandLine, [string]$Value)
    if ([string]::IsNullOrEmpty($CommandLine) -or [string]::IsNullOrEmpty($Value)) { return $false }
    foreach ($token in @(ConvertTo-V11CommandLineTokens $CommandLine)) {
        if ([string]::Equals($token, $Value, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-V11HealthPort {
    param([hashtable]$Package, [string]$Config)
    if (-not (Test-V11PlainFile $Config)) { return 0 }
    $filter = Join-Path $Package.JqDir 'health-port.jq'
    if (-not (Test-V11PlainFile $filter)) { return 0 }
    $result = Invoke-ProxyCommand -Exe (Get-V11JqPath $Package) `
        -ArgumentList @('-e', '-f', $filter, $Config) -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($result.Code -ne 0) { return 0 }
    $text = ([string]$result.Output).Trim()
    if ($text -notmatch '^[0-9]+$') { return 0 }
    $port = [int]$text
    if ($port -lt 1 -or $port -gt 65535) { return 0 }
    return $port
}

function Test-V11OwnedListener {
    param([int]$Port, [int]$ProcessId)
    if ($Port -le 0 -or $ProcessId -le 0) { return $false }
    try {
        $connections = @(Get-NetTCPConnection -LocalPort $Port -State Listen -OwningProcess $ProcessId -ErrorAction SilentlyContinue)
    } catch { return $false }
    return ($connections.Count -ge 1)
}

function Test-V11OwnedEstablished {
    param([int]$Port, [int]$ProcessId)
    if ($Port -le 0 -or $ProcessId -le 0) { return $false }
    try {
        $connections = @(Get-NetTCPConnection -LocalPort $Port -State Established -OwningProcess $ProcessId -ErrorAction SilentlyContinue)
    } catch { return $false }
    return ($connections.Count -ge 1)
}

function Start-V11ProbeProcess {
    param([hashtable]$Package, [int]$Port, [int]$TimeoutSeconds)
    $url = $script:V11HealthUrl
    $argv = @('--disable', '--globoff', '--silent', '--show-error',
        '--noproxy', '', '--socks5-hostname', ('127.0.0.1:' + $Port),
        '--max-time', [string]$TimeoutSeconds, '-o', 'NUL', '-w', '%{http_code}', '--', $url)
    return (Start-ProxyCommand -Exe $Package.Curl -ArgumentList $argv)
}

# One probe with connection ownership observed while it runs.
# Returns @{ Owned = bool; Status = "204"; Code = exit; ... } and never throws.
function Invoke-V11OwnedProbe {
    param([hashtable]$Package, [int]$Port, [int]$ChildPid, [int]$TimeoutSeconds)
    $result = @{ Owned = $false; Status = ''; Code = -1 }
    if ($Port -le 0 -or $ChildPid -le 0) { return $result }
    $process = $null
    try {
        $process = Start-V11ProbeProcess -Package $Package -Port $Port -TimeoutSeconds $TimeoutSeconds
    } catch {
        return $result
    }
    try {
        $probeClock = [Diagnostics.Stopwatch]::StartNew()
        $limitMs = [int][Math]::Max(0, $TimeoutSeconds * 1000)
        while ($probeClock.ElapsedMilliseconds -lt $limitMs) {
            if (Test-V11OwnedEstablished -Port $Port -ProcessId $ChildPid) { $result.Owned = $true; break }
            if ($process.HasExited) { break }
            Start-Sleep -Milliseconds 20
        }
        # Even a fast probe can close its connection before the first poll; give
        # the bookkeeping one last look before declaring the observation failed.
        if (-not $result.Owned -and (Test-V11OwnedEstablished -Port $Port -ProcessId $ChildPid)) {
            $result.Owned = $true
        }
        $wait = [int][Math]::Max(0, $limitMs - $probeClock.ElapsedMilliseconds)
        if ($process.HasExited) {
            # nothing left to wait for
        } elseif ($wait -gt 0 -and $process.WaitForExit($wait)) {
            # exited within the shared deadline
        } else {
            try { $process.Kill() } catch { }
            try { $null = $process.WaitForExit(1000) } catch { }
        }
        try { $result.Status = ([string]$process.StandardOutput.ReadToEnd()).Trim() } catch { }
        try { $null = $process.StandardError.ReadToEnd() } catch { }
        try { if ($process.HasExited) { $result.Code = $process.ExitCode } } catch { }
    } catch {
        $result.Owned = $false
    } finally {
        try { $process.Dispose() } catch { }
    }
    return $result
}

function Get-V11RunProof {
    <#
      Identity of the running generation, or $null. Checks the service PID, the
      single direct xray.exe child, its creation time and its exact argv. This
      is the cheap part shared by verify/health/stop; the caller adds the file,
      listener and HTTP proofs it needs.
    #>
    param([hashtable]$Package, [string]$Config)
    if (-not (Test-V11PlainFile $Config)) { return $null }
    $servicePid = Get-V11ServiceProcessId -Package $Package
    if ($servicePid -le 0) { return $null }
    $children = @()
    try { $children = @(Get-V11XrayChildren -ParentPid $servicePid) } catch { return $null }
    if ($children.Count -ne 1) { return $null }
    $child = $children[0]
    $childPid = [int]$child.ProcessId
    if ($childPid -le 0) { return $null }
    if (-not (Test-V11CommandLineHas -CommandLine ([string]$child.CommandLine) -Value $Config)) { return $null }
    return [pscustomobject]@{
        ServicePid   = $servicePid
        ChildPid     = $childPid
        ChildCreated = (Get-V11CimTime $child.CreationDate)
        CommandLine  = [string]$child.CommandLine
    }
}

function Test-V11ChildUnchanged {
    param([hashtable]$Package, [string]$Config, $Proof)
    if ($null -eq $Proof) { return $false }
    $now = Get-V11RunProof -Package $Package -Config $Config
    if ($null -eq $now) { return $false }
    return (
        ($now.ServicePid -eq $Proof.ServicePid) -and
        ($now.ChildPid -eq $Proof.ChildPid) -and
        ($now.ChildCreated -ceq $Proof.ChildCreated)
    )
}

function Write-V11ServiceStat {
    param([hashtable]$Package, $Proof, [string]$Config)
    $record = [ordered]@{
        schema        = 1
        service       = [string]$Package.XrayService
        service_pid   = $Proof.ServicePid
        child_pid     = $Proof.ChildPid
        child_created = $Proof.ChildCreated
        config        = $Config
        at            = (Get-V11Now)
    }
    return (Write-V11JsonAtomic -Path (Get-V11ServiceStatPath $Package) -Value $record -Acl $Package.Acl)
}

function Get-V11ServiceStat {
    param([hashtable]$Package)
    $path = Get-V11ServiceStatPath $Package
    if (-not (Test-V11PlainFile $path)) { return $null }
    try { return (Read-V11JsonFile $path) } catch { return $null }
}

# ------------------------------------------------- device-local measurement
# The probe process of the current node. It is tracked in script scope so the
# outer function can always stop it, even when the run ends in an exception.
$script:V11MeasureProbe = $null
$script:V11MeasureDrain = @()

function Get-V11MeasureBusyPorts {
    # Every TCP listener plus the device's health port: the probe window is only
    # ever chosen from ports that are provably not in use right now.
    param([int]$Reserved)
    $busy = @{}
    try {
        foreach ($connection in @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue)) {
            $port = [int]$connection.LocalPort
            if ($port -ge 1 -and $port -le 65535) { $busy[$port] = $true }
        }
    } catch { }
    if ($Reserved -ge 1 -and $Reserved -le 65535) { $busy[$Reserved] = $true }
    return $busy
}

# A candidate must actually be bindable right now: an OS-reserved range
# (Hyper-V/WSL exclusions), a listener the table does not show, or a port this
# run already handed out all disqualify it. The temporary listener is closed
# before the port is given to the probe.
function Test-V11MeasurePortFree {
    param([int]$Port)
    if ($Port -lt 1 -or $Port -gt 65535) { return $false }
    $listener = $null
    try {
        $listener = New-Object -TypeName System.Net.Sockets.TcpListener -ArgumentList @(
            [Net.IPAddress]::Parse('127.0.0.1'), $Port)
        $listener.Start()
        return $true
    } catch {
        return $false
    } finally {
        if ($null -ne $listener) { try { $listener.Stop() } catch { } }
    }
}

# A free port from the same 18000..29999 window the POSIX sampler uses. Each
# node gets its own, and a port already handed out in this run is never reused.
function Get-V11MeasurePort {
    param([hashtable]$Busy, [hashtable]$Used, [int]$Seed)
    for ($offset = 0; $offset -lt 12000; $offset++) {
        $port = 18000 + (($Seed + $offset) % 12000)
        if ($Busy.ContainsKey($port) -or $Used.ContainsKey($port)) { continue }
        if (-not (Test-V11MeasurePortFree -Port $port)) { continue }
        return $port
    }
    return 0
}

# Is PORT a 127.0.0.1 listener owned by ProcessId? Nothing else may be probed:
# a foreign listener would silently answer for a node we are measuring.
function Test-V11MeasureListener {
    param([int]$Port, [int]$ProcessId)
    if ($Port -le 0 -or $ProcessId -le 0) { return $false }
    try {
        $listeners = @(Get-NetTCPConnection -LocalPort $Port -LocalAddress '127.0.0.1' -State Listen `
                -OwningProcess $ProcessId -ErrorAction SilentlyContinue)
    } catch { return $false }
    return ($listeners.Count -ge 1)
}

function New-V11MeasureSecret {
    # 24 random bytes as lowercase hex: the probe's private SOCKS password.
    try {
        $bytes = [byte[]]::new(24)
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
        return (Get-V11HexFromBytes $bytes)
    } catch { return '' }
}

function Start-V11MeasureProbe {
    # Start one probe; the caller owns the returned process and must stop it.
    # Both pipes are drained asynchronously so a stray write can never block the
    # child, and the geo asset points at the installed data like the service.
    param([hashtable]$Package, [string]$ProbeConfig)
    if (-not (Test-V11PlainFile $ProbeConfig)) { return $null }
    if (-not (Test-V11PlainFile ([string]$Package.Xray))) { return $null }
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = [string]$Package.Xray
    $info.Arguments = ConvertTo-ProxyArgv @('run', '-config', $ProbeConfig)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $previous = $env:XRAY_LOCATION_ASSET
    $process = $null
    try {
        $env:XRAY_LOCATION_ASSET = [string]$Package.XrayAsset
        $process = [Diagnostics.Process]::Start($info)
    } catch {
        $process = $null
    } finally {
        $env:XRAY_LOCATION_ASSET = $previous
    }
    if ($null -eq $process) { return $null }
    try {
        $script:V11MeasureDrain += @($process.StandardOutput.ReadToEndAsync())
        $script:V11MeasureDrain += @($process.StandardError.ReadToEndAsync())
    } catch { }
    return $process
}

function Stop-V11MeasureProcess {
    # Kill and prove exit. $false means the child may still be alive: the caller
    # reports the run as failed instead of pretending the probe is gone.
    param($Process)
    if ($null -eq $Process) { return $true }
    $gone = $true
    try {
        if (-not $Process.HasExited) {
            try { $Process.Kill() } catch { }
            try { $null = $Process.WaitForExit(5000) } catch { }
        }
        $gone = $Process.HasExited
    } catch { $gone = $false }
    try { $Process.Dispose() } catch { }
    return $gone
}

function Stop-V11MeasureProbe {
    $process = $script:V11MeasureProbe
    $script:V11MeasureProbe = $null
    $script:V11MeasureDrain = @()
    return (Stop-V11MeasureProcess -Process $process)
}

# Wait until the probe listens on its own port. A probe that exits first is a
# failure; the POSIX sampler waits the same short window (2 s) and Windows gets
# a little more room for process start-up.
function Wait-V11MeasureProbe {
    param($Process, [int]$Port, [int]$TimeoutMilliseconds)
    if ($null -eq $Process) { return $false }
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMilliseconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if ($Process.HasExited) { return $false }
        if (Test-V11MeasureListener -Port $Port -ProcessId ([int]$Process.Id)) { return $true }
        Start-Sleep -Milliseconds 100
    }
    return $false
}

# One request through the probe's private SOCKS inbound. Fatal marks a lost
# listener (ours or somebody else's): the node measurement must stop instead of
# trusting a response that may not have come through this probe.
function Invoke-V11MeasureRequest {
    param(
        [hashtable]$Package,
        [int]$Port,
        [int]$ProcessId,
        [string]$CurlConfig,
        [string]$Url,
        [string]$Destination,
        [int]$Cap,
        [int]$Limit
    )
    $result = @{ Code = -1; Status = '000'; Elapsed = '0'; Speed = '0'; Size = '0'; Fatal = $false }
    if ($Port -le 0 -or $ProcessId -le 0 -or [string]::IsNullOrEmpty($CurlConfig)) {
        $result.Fatal = $true
        return $result
    }
    if (-not (Test-V11MeasureListener -Port $Port -ProcessId $ProcessId)) {
        $result.Fatal = $true
        return $result
    }
    $argv = @('--disable', '--config', $CurlConfig, '--globoff', '--noproxy', '',
        '--proxy', ('socks5h://127.0.0.1:' + $Port), '--proto', '=https',
        '--connect-timeout', '4', '--max-time', [string]$Limit)
    if ($Cap -gt 0) { $argv += @('--max-filesize', [string]$Cap) }
    $argv += @('-sS', '-o', $Destination,
        '-w', '%{http_code} %{time_total} %{speed_download} %{size_download}', '--url', $Url)
    $run = Invoke-ProxyCommand -Exe ([string]$Package.Curl) -ArgumentList $argv `
        -TimeoutMilliseconds (($Limit + 30) * 1000)
    $result.Code = [int]$run.Code
    $metric = @(([string]$run.Output).Trim() -split '\s+' | Where-Object { $_ -ne '' })
    if ($metric.Count -ge 4) {
        $result.Status = [string]$metric[0]
        $result.Elapsed = [string]$metric[1]
        $result.Speed = [string]$metric[2]
        $result.Size = [string]$metric[3]
    }
    if (-not (Test-V11MeasureListener -Port $Port -ProcessId $ProcessId)) { $result.Fatal = $true }
    return $result
}

# Probe one node and return its measurement row, or $null. Same rounds, gates,
# timeouts and accepted codes as the POSIX sampler: three latency requests
# (200/204), the download rounds only after at least two latency successes, the
# country lookup only after a complete download set, and one protected attempt
# per pool site.
function Measure-V11MeasureNode {
    param(
        [hashtable]$Package,
        [int]$Port,
        [int]$ProcessId,
        [int]$Index,
        [string]$CurlConfig,
        $Plan,
        [string]$LatFile,
        [string]$DownFile,
        [string]$TraceFile,
        [string]$SiteFile,
        [string]$DefaultSitesFile
    )
    $jq = Get-V11JqPath $Package
    foreach ($path in @($LatFile, $DownFile, $TraceFile, $SiteFile)) {
        try { [IO.File]::WriteAllText($path, '') } catch { return $null }
    }
    $latencyOk = 0
    for ($round = 0; $round -lt 3; $round++) {
        $probe = Invoke-V11MeasureRequest -Package $Package -Port $Port -ProcessId $ProcessId `
            -CurlConfig $CurlConfig -Url ([string]$Plan.latency_url) -Destination 'NUL' -Cap 65536 -Limit 8
        if ($probe.Fatal) { return $null }
        if ($probe.Code -eq 0 -and ($probe.Status -eq '200' -or $probe.Status -eq '204')) {
            try { $null = [IO.File]::AppendAllText($LatFile, ([string]$probe.Elapsed + "`n")) } catch { return $null }
            $latencyOk++
        }
    }
    $rounds = 0
    $bytes = 0
    try {
        $rounds = [int]$Plan.download_rounds
        $bytes = [int]$Plan.download_bytes
    } catch { return $null }
    if ($rounds -lt 1 -or $bytes -lt 1) { return $null }
    $downloadOk = 0
    if ($latencyOk -ge 2) {
        for ($round = 0; $round -lt $rounds; $round++) {
            $probe = Invoke-V11MeasureRequest -Package $Package -Port $Port -ProcessId $ProcessId `
                -CurlConfig $CurlConfig -Url ([string]$Plan.download_url + [string]$bytes) `
                -Destination 'NUL' -Cap $bytes -Limit 15
            if ($probe.Fatal) { return $null }
            if ($probe.Code -eq 0 -and $probe.Status -eq '200' -and $probe.Size -eq [string]$bytes) {
                try { $null = [IO.File]::AppendAllText($DownFile, ([string]$probe.Speed + "`n")) } catch { return $null }
                $downloadOk++
            }
        }
    }
    if ($downloadOk -eq $rounds) {
        $trace = Invoke-V11MeasureRequest -Package $Package -Port $Port -ProcessId $ProcessId `
            -CurlConfig $CurlConfig -Url ([string]$Plan.country_url) -Destination $TraceFile -Cap 65536 -Limit 10
        if ($trace.Fatal) { return $null }
        if ($trace.Code -ne 0 -or $trace.Status -ne '200') {
            try { [IO.File]::WriteAllText($TraceFile, '') } catch { return $null }
        }
        foreach ($site in @($Plan.sites)) {
            $attempts = 0
            $successes = 0
            $code = '000'
            $required = 0
            try { $required = [int]$site.required } catch { return $null }
            if ($required -lt 1) { return $null }
            $codes = @($site.codes | ForEach-Object { [string]$_ })
            while ($attempts -lt $required) {
                $probe = Invoke-V11MeasureRequest -Package $Package -Port $Port -ProcessId $ProcessId `
                    -CurlConfig $CurlConfig -Url ([string]$site.url) -Destination 'NUL' -Cap 0 -Limit 10
                if ($probe.Fatal) { return $null }
                $attempts++
                $code = [string]$probe.Status
                if ($probe.Code -ne 0) { break }
                if ($codes -contains $code) { $successes++ } else { break }
            }
            $ok = if ($successes -eq $required) { 'true' } else { 'false' }
            $line = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-n', '-c',
                '--arg', 'name', [string]$site.name, '--arg', 'code', $code,
                '--argjson', 'ok', $ok, '--argjson', 'attempts', [string]$attempts,
                '--argjson', 'successes', [string]$successes,
                '{key: $name, value: {code: $code, ok: $ok, attempts: $attempts, successes: $successes}}') `
                -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
            if ($line.Code -ne 0) { return $null }
            try {
                $null = [IO.File]::AppendAllText($SiteFile, (([string]$line.Output).Trim() + "`n"))
            } catch { return $null }
        }
    }
    $row = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-n', '-c', '-e',
        '--argjson', 'i', [string]$Index, '--argjson', 'rounds', [string]$rounds,
        '--rawfile', 'lat', $LatFile, '--rawfile', 'down', $DownFile, '--rawfile', 'trace', $TraceFile,
        '--slurpfile', 'default', $DefaultSitesFile, '--slurpfile', 'sites', $SiteFile,
        '-f', (Join-Path $Package.JqDir 'measure-row.jq')) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($row.Code -ne 0) { return $null }
    $text = ([string]$row.Output).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text
}

# The whole run: plan, one probe per node, fill, rank. Any probe failure fails
# the measurement (the POSIX sampler refuses a partial run too); the caller then
# records failed/measure-failed and never switches.
#
# -ShardIndex/-ShardCount restrict the run to one residue class of the snapshot
# indices (core/sample.sh --shard I/K): the probe loop starts at the shard index
# and steps by the shard count, the row key stays the original global index and
# the filled array holds only this class in snapshot order. A shard publishes
# its rows unranked, because the device ordering is global (minimum rtt and
# maximum speed over every node); the fan-out ranks the merge once.
function Invoke-V11MeasureRun {
    param(
        [hashtable]$Package,
        [string]$Work,
        [string]$Out,
        [string]$Temp,
        [int]$ShardIndex = 0,
        [int]$ShardCount = 1,
        [int]$ShardNodes = 0
    )
    if ($ShardCount -lt 1) { return 1 }
    if ($ShardIndex -lt 0 -or $ShardIndex -ge $ShardCount) { return 1 }
    $jq = Get-V11JqPath $Package
    foreach ($name in @('snapshot.json', 'rules.json', 'devices.json')) {
        if (-not (Test-V11PlainFile (Join-Path $Work $name))) { return 1 }
    }
    foreach ($name in @('measure-plan.jq', 'measure-probe.jq', 'measure-row.jq',
            'measure-fill.jq', 'measure-rank.jq')) {
        if (-not (Test-V11PlainFile (Join-Path $Package.JqDir $name))) { return 1 }
    }
    if (-not (Test-V11PlainFile ([string]$Package.Xray))) { return 1 }
    if (-not (Test-V11PlainFile ([string]$Package.Curl))) { return 1 }
    if (Test-V11PlainFile $Out) {
        try { [IO.File]::Delete($Out) } catch { return 1 }
    }

    # The device entry supplies the DNS override and the reserved health port.
    # A DNS reference is an unresolved fragment: refuse rather than probe with
    # someone else's resolvers (build.jq refuses the same document).
    $deviceResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '-e', '--arg', 'id', [string]$Package.Device,
        '[.devices[] | select(.id == $id)] | select(length == 1) | .[0] | select(.enabled != false) | {dns: (.dns // {}), health_port: .health_port}', (Join-Path $Work 'devices.json')) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($deviceResult.Code -ne 0) { return 1 }
    $device = $null
    try { $device = ConvertFrom-Json -InputObject ([string]$deviceResult.Output) } catch { return 1 }
    if ($null -eq $device) { return 1 }
    $healthPort = 0
    try { $healthPort = [int]$device.health_port } catch { return 1 }
    if ($healthPort -lt 1 -or $healthPort -gt 65535) { return 1 }
    foreach ($property in @($device.dns.PSObject.Properties)) {
        if ($property.Name -eq 'ref') {
            [Console]::Error.WriteLine('v11-measure: unresolved-dns-ref')
            return 1
        }
    }
    $deviceFile = Join-Path $Temp 'device.json'
    $dnsFile = Join-Path $Temp 'dns.json'
    try {
        [IO.File]::WriteAllText($deviceFile, (([string]$deviceResult.Output).Trim() + "`n"))
    } catch { return 1 }
    $dnsResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '.dns', $deviceFile) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($dnsResult.Code -ne 0) { return 1 }
    try {
        [IO.File]::WriteAllText($dnsFile, (([string]$dnsResult.Output).Trim() + "`n"))
    } catch { return 1 }

    $planResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '-e',
        '-f', (Join-Path $Package.JqDir 'measure-plan.jq'), (Join-Path $Work 'rules.json')) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($planResult.Code -ne 0) { return 1 }
    $plan = $null
    try { $plan = ConvertFrom-Json -InputObject ([string]$planResult.Output) } catch { return 1 }
    if ($null -eq $plan) { return 1 }

    $defaultSitesFile = Join-Path $Temp 'default-sites.json'
    $defaultsResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c',
        '[.pools[].name] | map({key: ., value: {ok: false, code: "000", attempts: 0, successes: 0}}) | from_entries',
        (Join-Path $Work 'rules.json')) -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($defaultsResult.Code -ne 0) { return 1 }
    try {
        [IO.File]::WriteAllText($defaultSitesFile, (([string]$defaultsResult.Output).Trim() + "`n"))
    } catch { return 1 }

    $tagsFile = Join-Path $Temp 'tags.json'
    $tagsResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c',
        '[.nodes[].tag] | select(length == (unique | length))', (Join-Path $Work 'snapshot.json')) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($tagsResult.Code -ne 0) { return 1 }
    try {
        [IO.File]::WriteAllText($tagsFile, (([string]$tagsResult.Output).Trim() + "`n"))
    } catch { return 1 }
    $count = 0
    # Windows PowerShell 5.1 wraps a JSON array in a single PSObject, so the
    # @() wrapper counted 1 no matter how many nodes the snapshot had. Count the
    # array itself; a single tag still yields 1 (string .Count is 1).
    try { $count = (ConvertFrom-Json -InputObject ([string]$tagsResult.Output)).Count } catch { return 1 }
    # A shard's work copy already holds only its residue class (the selection is
    # index % K == I, done when the copy is built), so the probe loop walks the
    # local slots 0..count-1 and maps each slot back to its original global
    # index. K=1 is the identity mapping, exactly as before. -ShardNodes is the
    # whole snapshot's node count: it proves the copy really is the class the
    # caller claims instead of measuring a mislabelled tree.
    $localCount = $count
    if ($ShardCount -gt 1) {
        if ($ShardNodes -lt 1) {
            [Console]::Error.WriteLine('v11-measure: shard-size-unknown')
            return 1
        }
        $expected = [int][Math]::Ceiling(($ShardNodes - $ShardIndex) / $ShardCount)
        if ($count -ne $expected) {
            [Console]::Error.WriteLine('v11-measure: shard-size-mismatch nodes=' + $count + ' expected=' + $expected)
            return 1
        }
    }

    $latFile = Join-Path $Temp 'lat'
    $downFile = Join-Path $Temp 'down'
    $traceFile = Join-Path $Temp 'trace'
    $siteFile = Join-Path $Temp 'site-results.ndjson'
    $rowsFile = Join-Path $Temp 'rows.ndjson'
    $curlConfig = Join-Path $Temp 'curl.conf'
    foreach ($path in @($latFile, $downFile, $traceFile, $siteFile, $rowsFile)) {
        try { [IO.File]::WriteAllText($path, '') } catch { return 1 }
    }

    $busy = Get-V11MeasureBusyPorts -Reserved $healthPort
    $used = @{}
    $seed = 0
    try { $seed = (Get-Random -Minimum 0 -Maximum 12000) } catch { $seed = ($PID % 12000) }
    $failed = $false
    for ($slot = 0; $slot -lt $count; $slot++) {
        # Original global index of this slot: row keys never move into the
        # shard's local numbering.
        $index = $ShardIndex + ($slot * $ShardCount)
        $measured = $false
        $reported = $false
        $abort = ''
        # Sibling shard processes pick their own ports from the same window, so a
        # port can be lost between the free test and the bind. That race (the
        # probe never listens) is retried on another port instead of failing the
        # node; a probe that did listen and whose request failed is a real
        # measurement failure and is not retried.
        for ($attempt = 0; $attempt -lt 3 -and $abort -eq ''; $attempt++) {
            if ($measured -or $reported) { break }
            $port = Get-V11MeasurePort -Busy $busy -Used $used -Seed ($seed + ($index * 32) + ($attempt * 4099))
            if ($port -le 0) {
                $failed = $true
                [Console]::Error.WriteLine('v11-measure: port-window-unavailable')
                $abort = 'port'
                break
            }
            $used[$port] = $true
            $secret = New-V11MeasureSecret
            $probeConfig = Join-Path $Temp ('probe-' + $slot + '-' + $attempt + '.json')
            if ($secret.Length -eq 48) {
                try {
                    [IO.File]::WriteAllText($curlConfig, ('proxy-user = "sample:' + $secret + '"' + "`n"))
                } catch { $secret = '' }
            } else { $secret = '' }
            if ($secret) {
                $configResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '-e',
                    '--argjson', 'i', [string]$slot, '--argjson', 'port', [string]$port,
                    '--arg', 'secret', $secret, '--slurpfile', 'dns', $dnsFile,
                    '-f', (Join-Path $Package.JqDir 'measure-probe.jq'), (Join-Path $Work 'snapshot.json')) `
                    -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
                if ($configResult.Code -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$configResult.Output)) {
                    try {
                        [IO.File]::WriteAllText($probeConfig, (([string]$configResult.Output).Trim() + "`n"))
                        $script:V11MeasureProbe = Start-V11MeasureProbe -Package $Package -ProbeConfig $probeConfig
                    } catch { $script:V11MeasureProbe = $null }
                }
            }
            $probePid = 0
            if ($null -ne $script:V11MeasureProbe) { $probePid = [int]$script:V11MeasureProbe.Id }
            if ($probePid -gt 0 -and (Wait-V11MeasureProbe -Process $script:V11MeasureProbe -Port $port -TimeoutMilliseconds 5000)) {
                $row = Measure-V11MeasureNode -Package $Package -Port $port -ProcessId $probePid `
                    -Index $index -CurlConfig $curlConfig -Plan $plan -LatFile $latFile -DownFile $downFile `
                    -TraceFile $traceFile -SiteFile $siteFile -DefaultSitesFile $defaultSitesFile
                if ($null -ne $row) {
                    try {
                        $null = [IO.File]::AppendAllText($rowsFile, ($row + "`n"))
                        $measured = $true
                    } catch {
                        [Console]::Error.WriteLine('v11-measure: record-write-failed index=' + $index)
                        $failed = $true
                        $reported = $true
                    }
                } else {
                    [Console]::Error.WriteLine('v11-measure: probe-failed index=' + $index)
                    $failed = $true
                    $reported = $true
                }
            } else {
                [Console]::Error.WriteLine('v11-measure: probe-start-retry index=' + $index)
            }
            if (-not (Stop-V11MeasureProbe)) {
                [Console]::Error.WriteLine('v11-measure: probe-cleanup-unconfirmed index=' + $index)
                $failed = $true
                $reported = $true
                $abort = 'cleanup'
            }
        }
        if (-not $measured -and -not $reported) {
            $failed = $true
            [Console]::Error.WriteLine('v11-measure: probe-failed index=' + $index)
        }
        if ($abort -ne '') { break }
    }
    if ($failed) {
        [Console]::Error.WriteLine('v11-measure: incomplete-probe-run')
        return 1
    }

    $fullResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-n', '-c', '-e',
        '--slurpfile', 'tags', $tagsFile, '--slurpfile', 'rows', $rowsFile,
        '--slurpfile', 'defaults', $defaultSitesFile,
        '--argjson', 'shard_i', [string]$ShardIndex,
        '--argjson', 'shard_k', [string]$ShardCount,
        '-f', (Join-Path $Package.JqDir 'measure-fill.jq')) -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($fullResult.Code -ne 0) { return 1 }
    $fullFile = Join-Path $Temp 'measurements.json'
    try {
        [IO.File]::WriteAllText($fullFile, (([string]$fullResult.Output).Trim() + "`n"))
    } catch { return 1 }
    # The filled array must hold exactly the nodes this shard owns; a missing or
    # duplicated key would otherwise only surface in the merged run.
    $expectResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-e',
        ('length == ' + [string]$localCount), $fullFile) -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($expectResult.Code -ne 0) {
        [Console]::Error.WriteLine('v11-measure: shard-fill-mismatch expected=' + $localCount)
        return 1
    }
    if ($ShardCount -eq 1) {
        $rankResult = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '-e',
            '-f', (Join-Path $Package.JqDir 'measure-rank.jq'), $fullFile) `
            -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
        if ($rankResult.Code -ne 0) { return 1 }
        $body = ([string]$rankResult.Output).Trim()
    } else {
        # A shard only publishes its residue class; the device ordering is global
        # and the fan-out applies measure-rank.jq once to the merged array.
        $body = ([string]$fullResult.Output).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($body)) { return 1 }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($body + "`n")
    if (-not (Write-V11BytesAtomic -Path $Out -Bytes $bytes -Acl $Package.Acl)) { return 1 }
    return 0
}

function Invoke-V11PlatformMeasure {
    <#
      WORK OUT [-Shard I/K] [-Temp DIR] - rank this snapshot's nodes on this
      device and publish the array.

      Without -Shard the call fans out: the snapshot indices are cut into
      V11_MEASURE_SHARDS residue classes (default 4, at most 8, never more than
      the node count) and every class is measured by its own child PowerShell,
      so no two classes share probe state, a port allocation or a process. K=1
      keeps the original single-process path unchanged.

      With -Shard I/K only the I-th residue class of the snapshot is measured:
      the work tree handed in already holds exactly the nodes with
      index % K == I (the fan-out builds that copy), and every slot is keyed by
      its original global index I, I+K, I+2K ... The published array holds only
      that class and ends up in original index order once merged. Invoked alone
      on a whole snapshot, -Shard with K > 1 refuses to guess: -ShardNodes must
      equal the snapshot size for the copy to be provably one class.

      The temporary probe tree lives in the private state directory, is ACL
      protected from creation, and is removed on every path; a probe process that
      cannot be proven gone fails the run instead of being left behind. Nothing
      outside the state directory is touched: no service, no port of the running
      configuration, no system setting.
    #>
    param([string]$Work, [string]$Out, [string]$Shard, [string]$Temp, [int]$ShardNodes = 0)
    $package = Get-V11HookPackage
    if ([string]::IsNullOrEmpty($Out)) { return 1 }
    if (-not (Test-V11PlainDirectory $Work)) { return 1 }

    $shardIndex = 0
    $shardCount = 1
    if ($PSBoundParameters.ContainsKey('Shard')) {
        $parsed = ConvertFrom-V11MeasureShard -Shard $Shard
        if ($null -eq $parsed) {
            [Console]::Error.WriteLine('v11-measure: invalid-shard:' + [string]$Shard)
            return 1
        }
        $shardIndex = [int]$parsed.Index
        $shardCount = [int]$parsed.Count
    } else {
        $shardCount = Get-V11MeasureShardCount -Package $package -Work $Work
        if ($shardCount -lt 1) {
            [Console]::Error.WriteLine('v11-measure: shard-count-unresolved')
            return 1
        }
        if ($shardCount -gt 1) {
            return (Invoke-V11MeasureFanout -Package $package -Work $Work -Out $Out -ShardCount $shardCount)
        }
        $shardCount = 1
        $shardIndex = 0
    }

    $result = 1
    $ownedTemp = $false
    $temp = $Temp
    if ([string]::IsNullOrEmpty($temp)) {
        $temp = Join-Path $package.State ('.measure-' + [guid]::NewGuid().ToString('N'))
        $ownedTemp = $true
    }
    try {
        if (-not (Test-V11PlainDirectory $temp)) {
            New-ProtectedDirectory -Path $temp -Acl $package.Acl
        }
        $result = Invoke-V11MeasureRun -Package $package -Work $Work -Out $Out -Temp $temp `
            -ShardIndex $shardIndex -ShardCount $shardCount -ShardNodes $ShardNodes
    } catch {
        [Console]::Error.WriteLine('v11-measure: ' + $_.Exception.Message)
        $result = 1
    } finally {
        if (-not (Stop-V11MeasureProbe)) {
            [Console]::Error.WriteLine('v11-measure: probe-cleanup-unconfirmed')
            $result = 1
        }
        # A caller-provided temporary tree belongs to the fan-out, which removes
        # the whole tree once every shard process is gone.
        if ($ownedTemp -and [IO.Directory]::Exists($temp)) {
            try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction Stop }
            catch {
                [Console]::Error.WriteLine('v11-measure: temp-cleanup-failed:' + $temp)
                $result = 1
            }
        }
    }
    if ($result -ne 0 -and (Test-V11PlainFile $Out)) {
        try { [IO.File]::Delete($Out) } catch { }
    }
    return $result
}

# ------------------------------------------------------------- shard fan-out
# The device-side twin of _v11_measure_fanout (Android v11-hooks.sh): the node
# set is cut into K residue classes, every class is measured by its own child
# PowerShell with its own work copy, out file and temporary tree, and the merge
# restores snapshot order before the single global ranking is applied. A child
# that exits non-zero, times out or publishes no array fails the whole
# measurement; no node is ever silently dropped.
$script:V11MeasureShardDefault = 4
$script:V11MeasureShardMax = 8
# Worst-case wall clock allowed for one shard child before it is killed and the
# measurement fails: the per-node timeouts plus start-up and cleanup.
$script:V11MeasureShardSecondsPerNode = 180
$script:V11MeasureShardGraceSeconds = 300

# The child re-sources the same package the engine loaded and binds the very
# same package table, because it is a fresh process with no inherited $script:
# state. Paths travel through the environment so no value has to be quoted into
# the -Command text.
$script:V11MeasureShardCommand = @'
& { $ErrorActionPreference = 'Stop'; $root = [string]$env:V11_MEASURE_PACKAGE_ROOT; . (Join-Path $root 'lib\paths.ps1'); . (Join-Path $root 'lib\acl.ps1'); . (Join-Path $root 'lib\v11\digest.ps1'); . (Join-Path $root 'lib\v11\state.ps1'); $script:V11Package = Get-Package -PackageRoot $root -RequireDevice; . (Join-Path $root 'platform\windows\v11-hooks.ps1'); exit (Invoke-V11PlatformMeasure -Work ([string]$env:V11_MEASURE_WORK) -Out ([string]$env:V11_MEASURE_OUT) -Shard ([string]$env:V11_MEASURE_SHARD) -Temp ([string]$env:V11_MEASURE_TEMP) -ShardNodes ([int]$env:V11_MEASURE_NODES)) }
'@

# Parse the I/K shard selector: I selects the residue class, K the class count.
# Anything else is a refusal, never a silent fallback to the whole snapshot.
function ConvertFrom-V11MeasureShard {
    param([string]$Shard)
    if ([string]::IsNullOrWhiteSpace($Shard)) { return $null }
    if ($Shard.Trim() -notmatch '^([0-9]{1,6})/([0-9]{1,6})$') { return $null }
    $index = [int]$Matches[1]
    $count = [int]$Matches[2]
    if ($count -lt 1 -or $count -gt 64) { return $null }
    if ($index -lt 0 -or $index -ge $count) { return $null }
    return [pscustomobject]@{ Index = $index; Count = $count }
}

function Get-V11MeasureNodeCount {
    param([hashtable]$Package, [string]$Work)
    $snapshot = Join-Path $Work 'snapshot.json'
    if (-not (Test-V11PlainFile $snapshot)) { return -1 }
    $result = Invoke-ProxyCommand -Exe (Get-V11JqPath $Package) `
        -ArgumentList @('-e', '-r', '.nodes | length', $snapshot) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($result.Code -ne 0) { return -1 }
    $text = ([string]$result.Output).Trim()
    if ($text -notmatch '^[0-9]+$') { return -1 }
    return [int]$text
}

# V11_MEASURE_SHARDS (default 4) bounded to 1..8 and never above the node count.
# 1 means the original single-process run. -1 refuses the measurement: a value
# that is not a plain integer, or above the hard cap, is configuration the
# device cannot honour, not a reason to quietly measure less.
function Get-V11MeasureShardCount {
    param([hashtable]$Package, [string]$Work)
    $configured = $script:V11MeasureShardDefault
    $raw = [string]$env:V11_MEASURE_SHARDS
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
        if ($raw.Trim() -notmatch '^[0-9]{1,3}$') { return -1 }
        $configured = [int]$raw.Trim()
    }
    if ($configured -lt 1 -or $configured -gt $script:V11MeasureShardMax) { return -1 }
    if ($configured -le 1) { return 1 }
    $nodes = Get-V11MeasureNodeCount -Package $Package -Work $Work
    if ($nodes -lt 0) { return -1 }
    if ($nodes -le 1) { return 1 }
    if ($configured -gt $nodes) { return $nodes }
    return $configured
}

# The shard's private work copy: snapshot.json holds only this residue class in
# original order, every other file of WORK is copied unchanged (rules.json,
# devices.json, run.json). Nothing is written back to the caller's WORK.
function Copy-V11MeasureShardWork {
    param(
        [hashtable]$Package,
        [string]$Work,
        [string]$Destination,
        [int]$ShardIndex,
        [int]$ShardCount
    )
    $snapshot = Join-Path $Work 'snapshot.json'
    if (-not (Test-V11PlainFile $snapshot)) { return $false }
    foreach ($item in @(Get-ChildItem -LiteralPath $Work -Force -File -ErrorAction SilentlyContinue)) {
        if ($item.Name -eq 'snapshot.json') { continue }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        try { [IO.File]::Copy($item.FullName, (Join-Path $Destination $item.Name), $false) }
        catch { return $false }
    }
    $result = Invoke-ProxyCommand -Exe (Get-V11JqPath $Package) -ArgumentList @('-c', '-e',
        '--argjson', 'i', [string]$ShardIndex, '--argjson', 'k', [string]$ShardCount,
        '.nodes |= [to_entries[] | select((.key % $k) == $i) | .value]', $snapshot) `
        -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
    if ($result.Code -ne 0) { return $false }
    $body = ([string]$result.Output).Trim()
    if ([string]::IsNullOrWhiteSpace($body)) { return $false }
    return (Write-V11TextAtomic -Path (Join-Path $Destination 'snapshot.json') -Text ($body + "`n"))
}

# Start one shard child. The environment carries the four values the command
# reads; it is set for the duration of the start only, so the next child gets
# its own snapshot of it and the parent's environment is left as it was.
function Start-V11MeasureShardChild {
    param(
        [hashtable]$Package,
        [string]$Work,
        [string]$Out,
        [int]$Index,
        [int]$Count,
        [int]$Nodes,
        [string]$Temp
    )
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = [string]$Package.PowerShell
    $info.Arguments = ConvertTo-ProxyArgv @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-Command', $script:V11MeasureShardCommand)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $names = @('V11_MEASURE_PACKAGE_ROOT', 'V11_MEASURE_WORK', 'V11_MEASURE_OUT',
        'V11_MEASURE_SHARD', 'V11_MEASURE_NODES', 'V11_MEASURE_TEMP')
    $previous = @{}
    foreach ($name in $names) { $previous[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
    $process = $null
    try {
        $env:V11_MEASURE_PACKAGE_ROOT = [string]$Package.Root
        $env:V11_MEASURE_WORK = $Work
        $env:V11_MEASURE_OUT = $Out
        $env:V11_MEASURE_SHARD = ([string]$Index + '/' + [string]$Count)
        $env:V11_MEASURE_NODES = [string]$Nodes
        $env:V11_MEASURE_TEMP = $Temp
        $process = [Diagnostics.Process]::Start($info)
    } catch {
        $process = $null
    } finally {
        foreach ($name in $names) {
            [Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
        }
    }
    return $process
}

function Invoke-V11MeasureFanout {
    param([hashtable]$Package, [string]$Work, [string]$Out, [int]$ShardCount)
    if ($ShardCount -lt 2) { return 1 }
    $jq = Get-V11JqPath $Package
    if ([string]::IsNullOrWhiteSpace([string]$Package.PowerShell)) { return 1 }
    if (-not (Test-V11PlainFile ([string]$Package.PowerShell))) { return 1 }
    $snapshot = Join-Path $Work 'snapshot.json'
    if (-not (Test-V11PlainFile $snapshot)) { return 1 }
    $nodes = Get-V11MeasureNodeCount -Package $Package -Work $Work
    if ($nodes -lt 1) { return 1 }
    $perShard = [int][Math]::Ceiling($nodes / $ShardCount)
    $waitMs = ([int]$script:V11MeasureShardGraceSeconds + ($perShard * [int]$script:V11MeasureShardSecondsPerNode)) * 1000

    $root = Join-Path $Package.State ('.measure-fan-' + [guid]::NewGuid().ToString('N'))
    $result = 1
    $children = @()
    try {
        New-ProtectedDirectory -Path $root -Acl $Package.Acl
        $outs = @()
        for ($index = 0; $index -lt $ShardCount; $index++) {
            $shardRoot = Join-Path $root ('sh' + $index)
            $shardWork = Join-Path $shardRoot 'work'
            $shardOutDir = Join-Path $shardRoot 'out'
            $shardTemp = Join-Path $shardRoot 'tmp'
            New-ProtectedDirectory -Path $shardRoot -Acl $Package.Acl
            New-ProtectedDirectory -Path $shardWork -Acl $Package.Acl
            New-ProtectedDirectory -Path $shardOutDir -Acl $Package.Acl
            New-ProtectedDirectory -Path $shardTemp -Acl $Package.Acl
            if (-not (Copy-V11MeasureShardWork -Package $Package -Work $Work -Destination $shardWork `
                    -ShardIndex $index -ShardCount $ShardCount)) {
                [Console]::Error.WriteLine('v11-measure: shard-work-failed index=' + $index)
                return 1
            }
            $shardFile = Join-Path $shardOutDir 'measurements.json'
            $process = Start-V11MeasureShardChild -Package $Package -Work $shardWork -Out $shardFile `
                -Index $index -Count $ShardCount -Nodes $nodes -Temp $shardTemp
            if ($null -eq $process) {
                [Console]::Error.WriteLine('v11-measure: shard-start-failed index=' + $index)
                return 1
            }
            $children += ,@{ Process = $process; Index = $index; Out = $shardFile }
            $outs += $shardFile
        }

        # Drain every child's pipes before waiting on any of them: a shard that
        # writes more than a pipe buffer must never block on an unread stream.
        foreach ($child in $children) {
            try {
                $child['Stdout'] = $child.Process.StandardOutput.ReadToEndAsync()
                $child['Stderr'] = $child.Process.StandardError.ReadToEndAsync()
            } catch { }
        }
        $bad = $false
        foreach ($child in $children) {
            $process = $child.Process
            $exited = $false
            try { $exited = $process.WaitForExit($waitMs) } catch { $exited = $false }
            if (-not $exited) {
                try { $process.Kill() } catch { }
                try { $null = $process.WaitForExit(5000) } catch { }
                [Console]::Error.WriteLine('v11-measure: shard-timeout index=' + $child.Index)
                $bad = $true
            }
            try {
                if ($null -ne $child['Stderr']) {
                    $text = ([string]$child['Stderr'].GetAwaiter().GetResult()).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($text)) { [Console]::Error.WriteLine($text) }
                }
                if ($null -ne $child['Stdout']) {
                    $text = ([string]$child['Stdout'].GetAwaiter().GetResult()).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($text)) { [Console]::Error.WriteLine($text) }
                }
            } catch { }
            $code = -1
            try { if ($process.HasExited) { $code = $process.ExitCode } } catch { }
            if ($code -ne 0) {
                [Console]::Error.WriteLine('v11-measure: shard-failed index=' + $child.Index + ' code=' + $code)
                $bad = $true
            }
            if (-not (Test-V11PlainFile $child.Out)) {
                [Console]::Error.WriteLine('v11-measure: shard-output-missing index=' + $child.Index)
                $bad = $true
            }
        }
        if ($bad) { return 1 }

        # Merge by the snapshot's own node order: the shard rows carry the tag,
        # the shipped snapshot carries the original index order, and the result
        # is exactly the array one unsharded run would have produced. Every
        # snapshot node must appear exactly once; a missing, duplicated or
        # unknown tag fails the merge instead of dropping a node.
        $program = 'add as $m | ($snap[0].nodes | map(.tag)) as $order ' +
            '| ($m | map({key: (.tag | tostring), value: .}) | from_entries) as $by ' +
            '| if ($m | length) != ($order | length) then error("shard-merge-count") ' +
            'elif ($m | map(.tag) | unique | length) != ($m | length) then error("shard-merge-duplicate") ' +
            'elif ([$order[] | select($by[.] == null)] | length) > 0 then error("shard-merge-gap") ' +
            'else [$order[] | $by[.]] end'
        $mergeArgs = @('-s', '-e', '--slurpfile', 'snap', $snapshot, $program) + $outs
        $merged = Invoke-ProxyCommand -Exe $jq -ArgumentList $mergeArgs `
            -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
        if ($merged.Code -ne 0) {
            [Console]::Error.WriteLine('v11-measure: shard-merge-failed')
            $result = 1
        } else {
            $mergedFile = Join-Path $root 'merged.json'
            try { [IO.File]::WriteAllText($mergedFile, (([string]$merged.Output).Trim() + "`n")) }
            catch { return 1 }
            $rank = Invoke-ProxyCommand -Exe $jq -ArgumentList @('-c', '-e',
                '-f', (Join-Path $Package.JqDir 'measure-rank.jq'), $mergedFile) `
                -TimeoutMilliseconds $Package.Apply.JqTimeoutMs
            if ($rank.Code -ne 0) {
                [Console]::Error.WriteLine('v11-measure: shard-rank-failed')
                $result = 1
            } else {
                $body = ([string]$rank.Output).Trim()
                if ([string]::IsNullOrWhiteSpace($body)) {
                    $result = 1
                } else {
                    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($body + "`n")
                    if (Write-V11BytesAtomic -Path $Out -Bytes $bytes -Acl $Package.Acl) { $result = 0 }
                }
            }
        }
    } catch {
        [Console]::Error.WriteLine('v11-measure: ' + $_.Exception.Message)
        $result = 1
    } finally {
        # No shard child may survive the merge: one that will not be proven gone
        # keeps the result at failure even though its output was already read.
        foreach ($child in $children) {
            $process = $child.Process
            if ($null -eq $process) { continue }
            try {
                if (-not $process.HasExited) {
                    try { $process.Kill() } catch { }
                    try { $null = $process.WaitForExit(5000) } catch { }
                }
                if (-not $process.HasExited) {
                    [Console]::Error.WriteLine('v11-measure: shard-cleanup-unconfirmed index=' + $child.Index)
                    $result = 1
                }
            } catch {
                [Console]::Error.WriteLine('v11-measure: shard-cleanup-unconfirmed index=' + $child.Index)
                $result = 1
            }
            try { $process.Dispose() } catch { }
        }
        if ([IO.Directory]::Exists($root)) {
            try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Stop }
            catch {
                [Console]::Error.WriteLine('v11-measure: temp-cleanup-failed:' + $root)
                $result = 1
            }
        }
    }
    if ($result -ne 0 -and (Test-V11PlainFile $Out)) {
        try { [IO.File]::Delete($Out) } catch { }
    }
    return $result
}

# ------------------------------------------------------------------ hooks
function platform_prepare_base {
    <#
      First-bundle base generation, using the same document shape the v1.0
      Windows apply built inline: log/dns/inbounds from the device entry,
      empty outbounds and routing (build.jq adds the managed objects). An
      existing base is device-owned and never regenerated here.
    #>
    param([string]$Work, [string]$Base, [string]$Params)
    $package = Get-V11HookPackage
    if (Test-V11PlainFile $Base) { return 0 }
    if (-not (Test-V11PlainDirectory $Work)) { return 1 }
    $devices = Join-Path $Work 'devices.json'
    if (-not (Test-V11PlainFile $devices)) { return 1 }
    $expression = '.devices[] | select(.id == $id) | {log:{loglevel:$level},dns:{servers:(.dns.servers // []),hosts:(.dns.hosts // {})},inbounds:(.inbounds // []),outbounds:[],routing:{rules:[],balancers:[]}}'
    $result = Invoke-ProxyCommand -Exe (Get-V11JqPath $package) `
        -ArgumentList @('-c', '-e', '--arg', 'id', [string]$package.Device,
        '--arg', 'level', [string]$package.LogLevel, $expression, $devices) `
        -TimeoutMilliseconds $package.Apply.JqTimeoutMs
    if ($result.Code -ne 0) { return 1 }
    $body = ([string]$result.Output).Trim()
    if ([string]::IsNullOrWhiteSpace($body)) { return 1 }
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($body + "`n")
    if (-not (Write-V11BytesAtomic -Path $Base -Bytes $bytes -Acl $package.Acl)) { return 1 }
    return 0
}

function platform_materialize {
    param([string]$Work, [string]$Base, [string]$Params, [string]$Out)
    $package = Get-V11HookPackage
    if (-not (Test-V11PlainDirectory $Work)) { return 1 }
    if (-not (Test-V11PlainFile $Base)) { return 1 }
    if ([string]::IsNullOrEmpty($Out)) { return 1 }
    foreach ($name in @('snapshot.json', 'run.json', 'rules.json', 'devices.json')) {
        if (-not (Test-V11PlainFile (Join-Path $Work $name))) { return 1 }
    }
    # The ranking is the one this device just measured and the engine exported
    # as V11_MEASUREMENTS. run.json is the controller's delivery summary and is
    # never read here: a missing ranking is a refusal, not a fallback.
    $measurements = [string]$env:V11_MEASUREMENTS
    if ([string]::IsNullOrEmpty($measurements)) { return 1 }
    if (-not (Test-V11PlainFile $measurements)) { return 1 }
    $build = Join-Path $package.JqDir 'build.jq'
    if (-not (Test-V11PlainFile $build)) { return 1 }
    $argv = @('-c', '-e',
        '--slurpfile', 'snapshot', (Join-Path $Work 'snapshot.json'),
        '--slurpfile', 'measurements', $measurements,
        '--slurpfile', 'rules', (Join-Path $Work 'rules.json'),
        '--slurpfile', 'devices', (Join-Path $Work 'devices.json'),
        '-f', $build, $Base)
    $result = Invoke-ProxyCommand -Exe (Get-V11JqPath $package) -ArgumentList $argv `
        -TimeoutMilliseconds $package.Apply.JqTimeoutMs
    if ($result.Code -ne 0) { return 1 }
    $body = ([string]$result.Output).Trim()
    if ([string]::IsNullOrWhiteSpace($body)) { return 1 }
    if (-not (Write-V11TextAtomic -Path $Out -Text ($body + "`n"))) { return 1 }
    $previous = $env:XRAY_LOCATION_ASSET
    try {
        $env:XRAY_LOCATION_ASSET = $package.XrayAsset
        $test = Invoke-ProxyCommand -Exe $package.Xray `
            -ArgumentList @('run', '-test', '-config', $Out) `
            -TimeoutMilliseconds $package.Apply.XrayTestTimeoutMs
        if ($test.Code -ne 0) {
            try { [IO.File]::Delete($Out) } catch { }
            return 1
        }
    } finally {
        $env:XRAY_LOCATION_ASSET = $previous
    }
    return 0
}

function platform_restart {
    param([string]$GenerationDirectory)
    $package = Get-V11HookPackage
    $config = Join-Path $GenerationDirectory 'config.json'
    if (-not (Test-V11PlainFile $config)) { return 1 }
    $wrapper = Join-Path $package.Bin ([string]$package.XrayService + '.exe')
    if (-not (Test-V11PlainFile $wrapper)) { return 1 }
    # Rewrite the WinSW definition so the wrapper starts this generation's own
    # config path. The XML is written atomically and protected before the
    # service is restarted; a failure here leaves the previous XML and the
    # service untouched, and the engine rolls back on its own evidence.
    try {
        $xml = Get-ServiceDefinitionXml -Package $package -ServiceName ([string]$package.XrayService) `
            -Description ([string]$package.XrayDescription) -Executable ([string]$package.Xray) `
            -ArgumentText (ConvertTo-ProxyArgv @('run', '-config', $config)) `
            -XrayAsset ([string]$package.XrayAsset)
    } catch { return 1 }
    $xmlPath = Join-Path $package.Bin ([string]$package.XrayService + '.xml')
    if (-not (Write-V11TextAtomic -Path $xmlPath -Text $xml -Acl $package.Acl)) { return 1 }
    $service = Get-Service -Name $package.XrayService -ErrorAction SilentlyContinue
    if ($null -eq $service) { return 1 }
    try {
        if ($service.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running) {
            Restart-Service -InputObject $service -Force -ErrorAction Stop
        } else {
            Start-Service -InputObject $service -ErrorAction Stop
        }
        $timeout = [TimeSpan]::FromSeconds([int]$package.ServiceStartTimeoutSeconds)
        try { $service.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, $timeout) }
        catch { return 1 }
    } catch {
        return 1
    } finally {
        $service.Dispose()
    }
    # Wait for exactly one direct xray.exe child that runs this config. The
    # service reports Running before WinSW has spawned/re-exec'd its child.
    $deadline = [DateTime]::UtcNow.AddSeconds([int]$package.ServiceStartTimeoutSeconds)
    $proof = $null
    while ([DateTime]::UtcNow -lt $deadline) {
        $candidate = Get-V11RunProof -Package $package -Config $config
        if ($null -ne $candidate) { $proof = $candidate; break }
        Start-Sleep -Milliseconds 250
    }
    if ($null -eq $proof) { return 1 }
    if (-not (Write-V11ServiceStat -Package $package -Proof $proof -Config $config)) { return 1 }
    # The switch verifies the reserved health listener right after this
    # returns; wait for the child's own bind (bounded, same 10 s as the POSIX
    # hook) so a fast exec cannot race it. A health port that cannot be read is
    # a broken generation, not a reason to skip the readiness wait. Waiting ends
    # as soon as the child we started is gone or its identity changed: neither
    # state can ever become ready.
    $port = Get-V11HealthPort -Package $package -Config $config
    if ($port -le 0) {
        $null = platform_stop -GenerationDirectory $GenerationDirectory
        return 1
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    $ready = $false
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-V11OwnedListener -Port $port -ProcessId $proof.ChildPid) { $ready = $true; break }
        if (-not (Test-V11ChildUnchanged -Package $package -Config $config -Proof $proof)) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) {
        # Identity-checked stop: the generation never proved its listener, so
        # the engine rolls back instead of deleting it.
        $null = platform_stop -GenerationDirectory $GenerationDirectory
        return 1
    }
    return 0
}

function platform_verify {
    param([string]$GenerationDirectory)
    $package = Get-V11HookPackage
    $config = Join-Path $GenerationDirectory 'config.json'
    $metaPath = Join-Path $GenerationDirectory 'meta.json'
    if (-not (Test-V11PlainFile $config)) { return 1 }
    if (-not (Test-V11PlainFile $metaPath)) { return 1 }

    $stat = Get-V11ServiceStat -Package $package
    if ($null -eq $stat) { return 1 }
    if (-not [string]::Equals([string]$stat.config, $config, [StringComparison]::OrdinalIgnoreCase)) { return 1 }

    $proof = Get-V11RunProof -Package $package -Config $config
    if ($null -eq $proof) { return 1 }
    if ($proof.ServicePid -ne [int]$stat.service_pid) { return 1 }
    if ($proof.ChildPid -ne [int]$stat.child_pid) { return 1 }
    if ($proof.ChildCreated -cne [string]$stat.child_created) { return 1 }

    # Committed bytes: hash still equals meta.json and the ACL is protected to
    # the configured identities only.
    $meta = $null
    try { $meta = Read-V11JsonFile $metaPath } catch { return 1 }
    $want = [string]$meta.config_sha256
    if ($want -notmatch '^[0-9a-f]{64}$') { return 1 }
    try { $got = Get-V11FileSha256Hex $config } catch { return 1 }
    if ($got -cne $want) { return 1 }
    if (-not (Test-V11ProtectedFile -Path $config -Config $package.Acl)) { return 1 }

    $port = Get-V11HealthPort -Package $package -Config $config
    if ($port -le 0) { return 1 }
    if (-not (Test-V11OwnedListener -Port $port -ProcessId $proof.ChildPid)) { return 1 }

    # A request must be served through a connection owned by the child, and the
    # service/child identity must be identical before and after it.
    $probe = Invoke-V11OwnedProbe -Package $package -Port $port -ChildPid $proof.ChildPid `
        -TimeoutSeconds ([int]$package.Apply.HealthTimeoutSeconds)
    if (-not $probe.Owned) { return 1 }
    if (-not (Test-V11ChildUnchanged -Package $package -Config $config -Proof $proof)) { return 1 }
    if (-not (Test-V11OwnedListener -Port $port -ProcessId $proof.ChildPid)) { return 1 }
    return 0
}

function platform_health {
    param([string]$GenerationDirectory)
    $healthClock = [Diagnostics.Stopwatch]::StartNew()
    $package = Get-V11HookPackage
    $totalMs = [int]$package.Apply.HealthTimeoutSeconds * 1000
    $config = Join-Path $GenerationDirectory 'config.json'
    $rules = Join-Path $GenerationDirectory 'rules.json'
    if (-not (Test-V11PlainFile $config)) { return 1 }
    if (-not (Test-V11PlainFile $rules)) { return 1 }
    $proof = Get-V11RunProof -Package $package -Config $config
    if ($null -eq $proof) { return 1 }
    $port = Get-V11HealthPort -Package $package -Config $config
    if ($port -le 0) { return 1 }
    if (-not (Test-V11OwnedListener -Port $port -ProcessId $proof.ChildPid)) { return 1 }

    # Own the connection observation for this health pass as well, bounded so
    # the child pool check still has time inside the same health budget.
    $remainingMs = [int][Math]::Max(0, $totalMs - [int]$healthClock.ElapsedMilliseconds)
    if ($remainingMs -le 0) { return 124 }
    $ownedTimeout = [Math]::Max(1, [Math]::Min(8, [int][Math]::Floor($remainingMs / 1000)))
    $probe = Invoke-V11OwnedProbe -Package $package -Port $port -ChildPid $proof.ChildPid `
        -TimeoutSeconds $ownedTimeout
    if (-not $probe.Owned) { return 1 }

    if (-not (Test-V11PlainFile $package.HealthScript)) { return 1 }
    $remainingMs = [int][Math]::Max(0, $totalMs - [int]$healthClock.ElapsedMilliseconds)
    if ($remainingMs -le 0) { return 124 }
    $remaining = [int][Math]::Max(1, [Math]::Floor($remainingMs / 1000))
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $package.HealthScript,
        '-Config', $config, '-Rules', $rules, '-HealthPort', [string]$port,
        '-TimeoutSeconds', [string]$remaining)
    $result = Invoke-ProxyCommand -Exe $package.PowerShell -ArgumentList $arguments `
        -TimeoutMilliseconds $remainingMs
    if ([string]$result.Output) { [Console]::Error.WriteLine([string]$result.Output) }
    if ($script:V11ApplyMode -ne 'guard') {
        try {
            $diag = Join-Path $package.State 'diagnostics'
            $diagPath = Join-Path $diag 'health-last.log'
            if ($result.Code -eq 0) {
                if (Test-Path -LiteralPath $diagPath -PathType Leaf) {
                    Remove-Item -LiteralPath $diagPath -Force -ErrorAction Stop
                }
            } else {
                if (-not (Test-Path -LiteralPath $diag -PathType Container)) {
                    if (Get-Command New-ProtectedDirectory -ErrorAction SilentlyContinue) {
                        [void](New-ProtectedDirectory -Path $diag -Acl $package.Acl)
                    } else {
                        [void](New-Item -ItemType Directory -Path $diag -Force)
                    }
                }
                $text = [string]$result.Output
                if (-not $text) { $text = ('health exit ' + [string]$result.Code) }
                if (Get-Command Write-V11TextAtomic -ErrorAction SilentlyContinue) {
                    [void](Write-V11TextAtomic -Path $diagPath -Text $text -Acl $package.Acl)
                } else {
                    [IO.File]::WriteAllText($diagPath, ($text + "`n"), (New-Object Text.UTF8Encoding($false)))
                }
            }
        } catch { }
    }
    return $result.Code
}

function platform_healthy {
    param([string]$GenerationDirectory)
    $package = Get-V11HookPackage
    $config = Join-Path $GenerationDirectory 'config.json'
    $proof = Get-V11RunProof -Package $package -Config $config
    if ($null -eq $proof) { return 1 }
    $port = Get-V11HealthPort -Package $package -Config $config
    if ($port -le 0) { return 1 }
    if (-not (Test-V11OwnedListener -Port $port -ProcessId $proof.ChildPid)) { return 1 }
    $probe = Invoke-V11OwnedProbe -Package $package -Port $port -ChildPid $proof.ChildPid `
        -TimeoutSeconds ([int]$package.Apply.HealthTimeoutSeconds)
    if (-not $probe.Owned) { return 1 }
    return $(if ($probe.Status -eq '204') { 0 } else { 1 })
}

function platform_stop {
    param([string]$GenerationDirectory)
    $package = Get-V11HookPackage
    $stat = Get-V11ServiceStat -Package $package
    $service = Get-Service -Name $package.XrayService -ErrorAction SilentlyContinue
    if ($null -ne $service) {
        try {
            if ($service.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                Stop-Service -InputObject $service -Force -ErrorAction SilentlyContinue
                try { $service.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds([int]$package.ServiceStartTimeoutSeconds)) }
                catch { }
            }
        } finally { $service.Dispose() }
    }
    # Confirm the service reports no process at all.
    $servicePid = Get-V11ServiceProcessId -Package $package
    if ($servicePid -ne 0) { return 1 }
    # Confirm the child recorded at restart is gone. A reused PID with a
    # different creation time is somebody else's process, not ours.
    if ($null -ne $stat) {
        $childPid = [int]$stat.child_pid
        if ($childPid -gt 0) {
            $process = Get-Process -Id $childPid -ErrorAction SilentlyContinue
            if ($null -ne $process) {
                try {
                    # The recorded value came from Win32_Process.CreationDate and
                    # this one from Process.StartTime; both are FILETIME based,
                    # so a 100 ms tolerance still separates a reused PID.
                    $currentTicks = Get-V11CimTime $process.StartTime
                    $recordedTicks = [string]$stat.child_created
                    if ($currentTicks -and $recordedTicks) {
                        $alive = ([math]::Abs(([int64]$currentTicks) - ([int64]$recordedTicks)) -lt 1000000)
                        if ($alive) { return 1 }
                    }
                } catch {
                    return 1
                } finally {
                    $process.Dispose()
                }
            }
        }
    }
    return 0
}
