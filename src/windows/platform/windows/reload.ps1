# platform/windows/reload.ps1 - restart the Xray service and prove readiness.
#
# The caller owns apply.lock during transactional reloads or health recovery.
# Readiness means: the listener on the health port belongs to an Xray child of
# the WinSW service process, and the port accepts a TCP connection. An unrelated
# listener on that port is a failure, not a success.
[CmdletBinding()]
param(
    [ValidateRange(0, 65535)][int]$HealthPort = 0,
    [ValidateRange(1, 120)][int]$TimeoutSeconds = 0
)
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'lib\paths.ps1')
$P = Get-Package -PackageRoot (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent)
if ($TimeoutSeconds -le 0) { $TimeoutSeconds = [int][Math]::Max(5, [Math]::Floor($P.Apply.ReloadTimeoutMs / 1000) - 5) }

function Get-ListenerOwners([int]$Port) {
    try {
        $connections = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
        return @($connections | ForEach-Object { [int]$_.OwningProcess })
    } catch {
        # netstat remains available where the NetTCPIP cmdlet is unavailable.
        $netstat = Join-Path $env:SystemRoot 'System32\netstat.exe'
        $result = Invoke-ProxyCommand -Exe $netstat -ArgumentList @('-ano', '-p', 'tcp') -TimeoutMilliseconds 5000
        if ($result.Code -ne 0) { throw 'listener-query-failed' }
        $owners = foreach ($line in ($result.Output -split "`r?`n")) {
            if ($line -match '^\s*TCP\s+\S+:(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$' -and [int]$Matches[1] -eq $Port) { [int]$Matches[2] }
        }
        return @($owners)
    }
}

try {
    if ($HealthPort -eq 0) {
        $result = Invoke-ProxyCommand -Exe $P.Jq -ArgumentList @('-e', '-f', (Join-Path $P.JqDir 'health-port.jq'), $P.Config) -TimeoutMilliseconds 5000
        if ($result.Code -ne 0) { throw 'invalid-health-inbound' }
        $HealthPort = [int]($result.Output.Trim())
    }
    $service = Get-Service -Name $P.XrayService
    if ($service.Status -ne 'Stopped') {
        Stop-Service -InputObject $service
        $service.WaitForStatus('Stopped', [TimeSpan]::FromSeconds($TimeoutSeconds))
    }
    # Do not mistake an unrelated listener for the new service's port.
    if (@(Get-ListenerOwners $HealthPort).Count -gt 0) {
        throw 'health-port-already-in-use'
    }
    Start-Service -InputObject $service
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $service.Refresh()
        if ($service.Status -eq 'Stopped') { throw 'xray-service-stopped' }
        if ($service.Status -eq 'Running') {
            # WinSW is the SCM process; the listener belongs to its Xray child.
            $scm = Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $P.XrayService.Replace("'", "''") + "'")
            $children = @(Get-CimInstance -ClassName Win32_Process -Filter ("ParentProcessId=" + [int]$scm.ProcessId) | Where-Object {
                $_.ExecutablePath -and $_.ExecutablePath -ieq $P.Xray
            })
            $owners = @(Get-ListenerOwners $HealthPort)
            $owned = @($children | Where-Object { $owners -contains [int]$_.ProcessId }).Count -eq 1
            $client = New-Object System.Net.Sockets.TcpClient
            try {
                $connect = $client.ConnectAsync('127.0.0.1', $HealthPort)
                if ($owned -and $connect.Wait(250) -and $client.Connected) { exit 0 }
            } catch [AggregateException] {
                # Connection refused while Xray starts.
            } finally { $client.Dispose() }
        }
        Start-Sleep -Milliseconds 200
    }
    throw 'health-port-timeout'
} catch {
    [Console]::Error.WriteLine('proxy-package: xray reload or readiness check failed')
    exit 1
}
