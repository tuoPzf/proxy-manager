# lib/paths.ps1 - package configuration: interpret, default, validate, derive.
#
# Sourced by every entry point. Nothing in this file is a deployment path, a
# service name, a port window or a timeout: the accepted key tree is read from
# config/package.config.schema.json, the fallback values from
# config/package.config.example.json, and both are verified against the bundle
# manifest at install time. An operator configuration is merged over those
# defaults, its keys are checked against the schema tree, every value is checked
# against its schema type/pattern/range, and only then are paths derived.
#
# install_root is the one value that has no file default: it is derived from
# [Environment]::GetFolderPath('CommonApplicationData') plus '\proxy-package', so
# any drive letter or prefix works without editing code.
#
# The JSON files are read and interpreted, never dot-sourced. Unknown keys, wrong
# types, out-of-range numbers and paths that escape install_root stop the caller
# before anything is written.

function Read-ConfigFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw ('package-config: missing file ' + $Path) }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('package-config: reparse point ' + $Path) }
    if ($item.Length -gt 1MB) { throw ('package-config: file larger than 1MB ' + $Path) }
    $text = [IO.File]::ReadAllText($item.FullName, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return (ConvertFrom-Json -InputObject $text) } catch { throw ('package-config: invalid JSON in ' + $Path) }
}

function Add-ConfigEntry {
    param([string]$Key, $Value, [hashtable]$Target)
    if ($Target.ContainsKey($Key)) { throw ('package-config: duplicate key ' + $Key) }
    $Target[$Key] = $Value
}

# Flattens a nested configuration document into dotted keys. Arrays of scalars
# stay arrays; an array of objects or a null element is refused, because no
# supported key has that shape.
function Expand-ConfigNode {
    param($Node, [string]$Prefix, [hashtable]$Target)
    if ($null -eq $Node) { return }
    if ($Node -isnot [System.Management.Automation.PSCustomObject]) {
        throw ('package-config: expected an object at ' + $Prefix)
    }
    foreach ($property in @($Node.PSObject.Properties)) {
        if ($Prefix -eq '' -and $property.Name -eq 'schema_version') { continue }
        $key = if ($Prefix) { $Prefix + '.' + $property.Name } else { $property.Name }
        $value = $property.Value
        if ($value -is [System.Management.Automation.PSCustomObject]) {
            Expand-ConfigNode -Node $value -Prefix $key -Target $Target
        } elseif ($value -is [System.Array]) {
            foreach ($item in $value) {
                if ($null -eq $item -or $item -is [System.Management.Automation.PSCustomObject]) {
                    throw ('package-config: unsupported array element at ' + $key)
                }
            }
            Add-ConfigEntry -Key $key -Value @($value) -Target $Target
        } else {
            Add-ConfigEntry -Key $key -Value $value -Target $Target
        }
    }
}

function Resolve-SchemaReference {
    param($Schema, $Node)
    $reference = $Node.PSObject.Properties['$ref']
    if ($null -eq $reference) { return $Node }
    $path = [string]$reference.Value
    if ($path -notmatch '^#/([A-Za-z0-9_/]+)$') { throw ('package-config: unsupported schema reference ' + $path) }
    $current = $Schema
    foreach ($segment in ($Matches[1] -split '/')) { $current = $current.$segment }
    if ($null -eq $current) { throw ('package-config: unresolved schema reference ' + $path) }
    return $current
}

function Get-SchemaIndex {
    param($Schema, $Node, [string]$Prefix, $Index)
    $properties = $Node.PSObject.Properties['properties']
    if ($null -eq $properties) { throw ('package-config: schema object without properties at ' + $Prefix) }
    foreach ($property in @($properties.Value.PSObject.Properties)) {
        if ($Prefix -eq '' -and $property.Name -eq 'schema_version') { continue }
        $key = if ($Prefix) { $Prefix + '.' + $property.Name } else { $property.Name }
        $definition = Resolve-SchemaReference -Schema $Schema -Node $property.Value
        if ($null -ne $definition.PSObject.Properties['properties']) {
            Get-SchemaIndex -Schema $Schema -Node $definition -Prefix $key -Index $Index
        } else {
            $Index[$key] = $definition
        }
    }
}

function Expand-PackageTokens {
    # Replaces every token whose value is already known and leaves the rest in
    # place, so a caller can expand in several passes and detect a cycle.
    param([string]$Value, [hashtable]$Resolved)
    $found = [regex]::Matches($Value, '\{([A-Za-z0-9_.]+)\}')
    if ($found.Count -eq 0) { return $Value }
    $builder = New-Object Text.StringBuilder
    $offset = 0
    foreach ($token in $found) {
        $name = $token.Groups[1].Value
        $null = $builder.Append($Value.Substring($offset, $token.Index - $offset))
        if ($Resolved.ContainsKey($name)) { $null = $builder.Append([string]$Resolved[$name]) }
        else { $null = $builder.Append($token.Value) }
        $offset = $token.Index + $token.Length
    }
    $null = $builder.Append($Value.Substring($offset))
    return $builder.ToString()
}

function Test-PackagePath {
    param([string]$Key, [string]$Value)
    if ($Value -match '[\x00-\x1f"<>|*?;]') { throw ('package-config: invalid character in ' + $Key) }
    if ($Value -match '(^|[\\/])\.\.([\\/]|$)') { throw ('package-config: parent segment in ' + $Key) }
    if (-not [IO.Path]::IsPathRooted($Value)) { throw ('package-config: ' + $Key + ' must be rooted') }
    if ($Value.Length -gt 3 -and ($Value.EndsWith('\') -or $Value.EndsWith('/'))) {
        throw ('package-config: trailing separator in ' + $Key)
    }
}

# Validates one value against its schema node: JSON type, pattern, range, enum
# and array item rules. 'x-kind: path' adds the Windows path rules the JSON
# pattern alone cannot express.
function Test-SchemaValue {
    param([string]$Key, $Value, $Definition, $Schema)
    $typeProperty = $Definition.PSObject.Properties['type']
    $kindProperty = $Definition.PSObject.Properties['x-kind']
    $kind = if ($null -ne $kindProperty) { [string]$kindProperty.Value } else { 'value' }
    if ($kind -eq 'path') {
        if ($Value -isnot [string]) { throw ('package-config: ' + $Key + ' must be a string') }
        Test-PackagePath -Key $Key -Value $Value
    }
    if ($null -ne $typeProperty) {
        $type = [string]$typeProperty.Value
        switch ($type) {
            'integer' {
                if ([string]$Value -notmatch '^[0-9]{1,12}$') { throw ('package-config: ' + $Key + ' must be an integer') }
                $number = [long]$Value
                $minimum = $Definition.PSObject.Properties['minimum']
                $maximum = $Definition.PSObject.Properties['maximum']
                if ($null -ne $minimum -and $number -lt [long]$minimum.Value) { throw ('package-config: ' + $Key + ' below minimum') }
                if ($null -ne $maximum -and $number -gt [long]$maximum.Value) { throw ('package-config: ' + $Key + ' above maximum') }
                return [int]$number
            }
            'boolean' {
                if ($Value -isnot [bool]) { throw ('package-config: ' + $Key + ' must be true or false') }
                return $Value
            }
            'array' {
                if ($Value -isnot [System.Array]) { throw ('package-config: ' + $Key + ' must be an array') }
                $items = @($Value)
                $minItems = $Definition.PSObject.Properties['minItems']
                if ($null -ne $minItems -and $items.Count -lt [int]$minItems.Value) { throw ('package-config: ' + $Key + ' has too few items') }
                $itemDefinition = Resolve-SchemaReference -Schema $Schema -Node $Definition.items
                $result = foreach ($item in $items) { Test-SchemaValue -Key $Key -Value $item -Definition $itemDefinition -Schema $Schema }
                $list = [string[]]@($result)
                $unique = $Definition.PSObject.Properties['uniqueItems']
                if ($null -ne $unique -and [bool]$unique.Value -and (@($list | Select-Object -Unique).Count -ne $list.Count)) {
                    throw ('package-config: duplicate item in ' + $Key)
                }
                return $list
            }
            'string' {
                if ($Value -isnot [string]) { throw ('package-config: ' + $Key + ' must be a string') }
            }
            default { throw ('package-config: unsupported schema type for ' + $Key) }
        }
    }
    $text = [string]$Value
    $pattern = $Definition.PSObject.Properties['pattern']
    if ($null -ne $pattern -and -not [regex]::IsMatch($text, [string]$pattern.Value)) {
        throw ('package-config: ' + $Key + ' does not match its pattern')
    }
    $allowed = $Definition.PSObject.Properties['enum']
    if ($null -ne $allowed -and @($allowed.Value) -notcontains $text) {
        throw ('package-config: ' + $Key + ' is not an accepted value')
    }
    return $text
}

function Get-Package {
    <#
      Resolves the package configuration and returns the derived path table.

      -PackageRoot is the installed (or bundle) root that holds config/.
      -ConfigPath overrides the operator configuration location.
      -RequireDevice refuses an empty device.id.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$PackageRoot,
        [string]$ConfigPath,
        [switch]$RequireDevice
    )
    $configDirectory = Join-Path $PackageRoot 'config'
    $schemaPath = Join-Path $configDirectory 'package.config.schema.json'
    $defaultsPath = Join-Path $configDirectory 'package.config.example.json'
    $configFile = if ($ConfigPath) { $ConfigPath } else { Join-Path $configDirectory 'package.config.json' }

    $schema = Read-ConfigFile -Path $schemaPath
    if ($null -eq $schema) { throw 'package-config: empty schema file' }
    $index = [ordered]@{}
    Get-SchemaIndex -Schema $schema -Node $schema -Prefix '' -Index $index
    if ($index.Count -eq 0) { throw 'package-config: schema declares no keys' }

    $common = [Environment]::GetFolderPath('CommonApplicationData')
    if ([string]::IsNullOrWhiteSpace($common)) { throw 'package-config: CommonApplicationData is not available' }
    if ([string]::IsNullOrWhiteSpace($env:SystemRoot)) { throw 'package-config: SystemRoot is not available' }

    $defaults = @{}
    $defaultsDocument = Read-ConfigFile -Path $defaultsPath
    if ($null -ne $defaultsDocument) {
        foreach ($property in @($defaultsDocument.PSObject.Properties)) {
            if ($property.Name -eq 'schema_version') { continue }
            if ($property.Value -isnot [System.Management.Automation.PSCustomObject]) {
                throw ('package-config: default ' + $property.Name + ' must be an object')
            }
            Expand-ConfigNode -Node $property.Value -Prefix $property.Name -Target $defaults
        }
    }
    $defaults['install_root'] = Join-Path $common 'proxy-package'

    $given = @{}
    $document = Read-ConfigFile -Path $configFile
    if ($null -ne $document) {
        foreach ($property in @($document.PSObject.Properties)) {
            if ($property.Name -eq 'schema_version') { continue }
            if ($property.Value -isnot [System.Management.Automation.PSCustomObject]) {
                throw ('package-config: top-level ' + $property.Name + ' must be an object')
            }
            Expand-ConfigNode -Node $property.Value -Prefix $property.Name -Target $given
        }
    }
    foreach ($key in $given.Keys) {
        if (-not $index.ContainsKey($key)) { throw ('package-config: unknown key ' + $key) }
    }

    # device.id is never inherited from the template: the identity of a host is an
    # operator decision, not a default.
    $raw = @{}
    foreach ($key in $index.Keys) {
        if ($key -eq 'device.id') {
            if ($given.ContainsKey($key)) { $raw[$key] = $given[$key] }
            continue
        }
        if ($given.ContainsKey($key)) { $raw[$key] = $given[$key] }
        elseif ($defaults.ContainsKey($key)) { $raw[$key] = $defaults[$key] }
    }
    $resolved = @{ install_root = $defaults['install_root']; system_root = $env:SystemRoot }
    for ($pass = 0; $pass -lt 12; $pass++) {
        $progress = $false
        foreach ($key in $index.Keys) {
            if (-not $raw.ContainsKey($key)) { continue }
            if ($raw[$key] -isnot [string]) {
                if (-not $resolved.ContainsKey($key)) { $resolved[$key] = $raw[$key]; $progress = $true }
                continue
            }
            $expanded = Expand-PackageTokens -Value ([string]$raw[$key]) -Resolved $resolved
            if ($expanded -ne $raw[$key]) { $raw[$key] = $expanded; $progress = $true }
            if ($expanded -notmatch '\{') {
                if (-not $resolved.ContainsKey($key)) { $resolved[$key] = $expanded; $progress = $true }
            }
        }
        if (-not $progress) { break }
    }
    foreach ($key in $index.Keys) {
        if ($raw.ContainsKey($key) -and $raw[$key] -is [string] -and $raw[$key] -match '\{[A-Za-z0-9_.]+\}') {
            throw ('package-config: unresolved token in ' + $key)
        }
    }

    $values = @{}
    foreach ($key in $index.Keys) {
        if (-not $resolved.ContainsKey($key)) { throw ('package-config: missing required key ' + $key) }
        $values[$key] = Test-SchemaValue -Key $key -Value $resolved[$key] -Definition $index[$key] -Schema $schema
    }

    if ([string]$values['services.supervisor.name'] -eq [string]$values['services.xray.name']) {
        throw 'package-config: supervisor and xray service names must differ'
    }
    if ([int]$values['sample.port_window_end'] -le [int]$values['sample.port_window_start']) {
        throw 'package-config: sample.port_window_end must exceed sample.port_window_start'
    }
    if ([int]$values['apply.sample_timeout_max_ms'] -lt [int]$values['apply.sample_timeout_base_ms']) {
        throw 'package-config: apply.sample_timeout_max_ms must not be below the base timeout'
    }
    if ($RequireDevice -and [string]$values['device.id'] -eq '') { throw 'package-config: device.id is required' }

    $installRoot = [string]$values['install_root']
    if ($installRoot.Length -le 3) { throw 'package-config: install_root must not be a drive root' }
    foreach ($forbidden in @($env:SystemRoot, (Join-Path $env:SystemRoot 'System32'), $env:ProgramFiles, $env:ProgramFilesX86)) {
        if ($forbidden -and $installRoot.TrimEnd('\') -eq ([string]$forbidden).TrimEnd('\')) {
            throw ('package-config: install_root must not be ' + $forbidden)
        }
    }
    foreach ($prefixKey in @('paths.state', 'paths.inbox', 'paths.config', 'paths.logs', 'paths.bin', 'paths.lib', 'paths.platform', 'paths.package_config')) {
        $candidate = [string]$values[$prefixKey]
        if (-not ($candidate.Equals($installRoot, [StringComparison]::OrdinalIgnoreCase) -or
                  $candidate.StartsWith($installRoot + '\', [StringComparison]::OrdinalIgnoreCase))) {
            throw ('package-config: ' + $prefixKey + ' must live below install_root')
        }
    }

    $state = [string]$values['paths.state']
    $inbox = [string]$values['paths.inbox']
    $package = @{
        Root              = $installRoot
        ConfigFile        = $configFile
        Version           = Get-PackageVersion -PackageRoot $PackageRoot
        State             = $state
        Inbox             = $inbox
        Logs              = [string]$values['paths.logs']
        Bin               = [string]$values['paths.bin']
        Lib               = [string]$values['paths.lib']
        Platform          = [string]$values['paths.platform']
        Config            = [string]$values['paths.config']
        # Geo data (geoip.dat, geosite.dat) is copied beside the live config, so
        # Xray is pointed at that same directory through XRAY_LOCATION_ASSET.
        XrayAsset         = Split-Path -Parent ([string]$values['paths.config'])
        InstalledConfig   = [string]$values['paths.package_config']
        Applied           = Join-Path $state 'applied.json'
        Pending           = Join-Path $state 'pending.json'
        LastGood          = Join-Path $state 'last-good.json'
        DeviceFile        = Join-Path $state 'device-id'
        InstalledManifest = Join-Path $state 'installed.manifest.json'
        UpgradeJournal    = Join-Path $state 'upgrade.json'
        UpgradeBackups    = Join-Path $state 'upgrade-backup'
        InstallLock       = Join-Path $state 'install.lock'
        ApplyLock         = Join-Path $state ([string]$values['inbox.apply_lock_file'])
        InboxLock         = Join-Path $state ([string]$values['inbox.lock_file'])
        WorkLock          = Join-Path $state ([string]$values['inbox.work_lock_file'])
        Ready             = Join-Path $inbox ([string]$values['inbox.ready_marker'])
        Attempted         = Join-Path $inbox ([string]$values['inbox.attempted_marker'])
        InputNames        = [string[]]$values['inbox.files']
        MaxEntries        = [int]$values['inbox.max_entries']
        MaxBytes          = [int]$values['inbox.max_bytes']
        Device            = [string]$values['device.id']
        SupervisorService = [string]$values['services.supervisor.name']
        XrayService       = [string]$values['services.xray.name']
        ServiceStartType  = [string]$values['services.start_type']
        XrayStartType     = [string]$values['services.xray_start_type']
        ServiceLogMode    = [string]$values['services.log_mode']
        ServiceLogSizeKb  = [int]$values['services.log_size_kb']
        ServiceLogKeep    = [int]$values['services.log_keep']
        ServiceStopTimeout = [string]$values['services.stop_timeout']
        RecoveryActions   = [string]$values['services.recovery_actions']
        RecoveryReset     = [int]$values['services.recovery_reset_seconds']
        SupervisorDescription = [string]$values['services.supervisor.description']
        XrayDescription   = [string]$values['services.xray.description']
        Xray              = [string]$values['binaries.xray']
        Jq                = [string]$values['binaries.jq']
        Curl              = [string]$values['binaries.curl']
        WinSw             = [string]$values['binaries.winsw']
        PowerShell        = [string]$values['binaries.powershell']
        Sc                = [string]$values['binaries.sc']
        JqDir             = Join-Path ([string]$values['paths.lib']) 'jq'
        JqSchema          = Join-Path (Join-Path ([string]$values['paths.lib']) 'jq') 'schema'
        Template          = Join-Path ([string]$values['paths.platform']) 'service.xml.tmpl'
        SupervisorScript  = Join-Path ([string]$values['paths.lib']) 'supervisor.ps1'
        ApplyScript       = Join-Path ([string]$values['paths.lib']) 'apply.ps1'
        SampleScript      = Join-Path ([string]$values['paths.lib']) 'sample.ps1'
        HealthScript      = Join-Path ([string]$values['paths.lib']) 'health.ps1'
        ReloadScript      = Join-Path ([string]$values['paths.platform']) 'reload.ps1'
        Supervisor        = @{
            PollSeconds           = [int]$values['supervisor.poll_seconds']
            HealthIntervalSeconds = [int]$values['supervisor.health_interval_seconds']
            HealthTimeoutSeconds  = [int]$values['supervisor.health_timeout_seconds']
            ReloadTimeoutSeconds  = [int]$values['supervisor.reload_timeout_seconds']
        }
        Apply             = @{
            JqTimeoutMs          = [int]$values['apply.jq_timeout_ms']
            SettleSeconds        = [int]$values['apply.settle_seconds']
            HealthTimeoutSeconds = [int]$values['apply.health_timeout_seconds']
            HealthTimeoutMs      = [int]$values['apply.health_timeout_ms']
            ReloadTimeoutMs      = [int]$values['apply.reload_timeout_ms']
            XrayTestTimeoutMs    = [int]$values['apply.xray_test_timeout_ms']
            SampleBaseMs         = [int]$values['apply.sample_timeout_base_ms']
            SamplePerNodeMs      = [int]$values['apply.sample_timeout_per_node_ms']
            SampleMaxMs          = [int]$values['apply.sample_timeout_max_ms']
        }
        Health            = @{
            ProbeTimeoutSeconds = [int]$values['health.probe_timeout_seconds']
            ProbeMaxSeconds     = [int]$values['health.probe_max_seconds']
            RetryDelaySeconds   = [int]$values['health.retry_delay_seconds']
            LatencyCodes        = [string[]]$values['health.latency_codes']
        }
        Sample            = @{
            PortWindowStart = [int]$values['sample.port_window_start']
            PortWindowEnd   = [int]$values['sample.port_window_end']
            LatencyAttempts = [int]$values['sample.latency_attempts']
            LatencyTimeout  = [int]$values['sample.latency_timeout_seconds']
            DownloadTimeout = [int]$values['sample.download_timeout_seconds']
            SiteTimeout     = [int]$values['sample.site_timeout_seconds']
            ReadyAttempts   = [int]$values['sample.ready_attempts']
            ReadyIntervalMs = [int]$values['sample.ready_interval_ms']
        }
        LogLevel          = [string]$values['log.level']
        Acl               = @{
            OwnerSid    = [string]$values['acl.owner_sid']
            AllowedSids = [string[]]$values['acl.allowed_sids']
            Rights      = [string]$values['acl.rights']
        }
        Values            = $values
    }
    $script:Package = $package
    return $package
}

function Get-PackageVersion {
    param([string]$PackageRoot)
    $file = Join-Path $PackageRoot 'VERSION'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return 'unknown' }
    $line = [IO.File]::ReadAllLines($file, [Text.Encoding]::UTF8) | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($line)) { return 'unknown' }
    return $line.Trim()
}

function Get-FileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Read-JsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw ('missing-json: ' + $Path) }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('reparse-json: ' + $Path) }
    $text = [IO.File]::ReadAllText($item.FullName, [Text.Encoding]::UTF8)
    try { return ($text | ConvertFrom-Json) } catch { throw ('invalid-json: ' + $Path) }
}

# Writes TEXT to PATH through a same-directory temporary file, so a reader sees
# either the previous bytes or the complete new bytes.
function Write-AtomicFile {
    param([Parameter(Mandatory = $true)][string]$Path, [string]$Text)
    $utf8 = New-Object Text.UTF8Encoding($false)
    $temporary = Join-Path (Split-Path $Path -Parent) ('.write.' + [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($temporary, $Text, $utf8)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

# Serialize the Windows argv form explicitly (Windows PowerShell 5.1 loses empty
# arguments and can strip embedded quotes during native invocation).
function ConvertTo-ProxyArgv {
    param([string[]]$Values)
    $parts = foreach ($value in $Values) {
        '"' + (($value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $parts -join ' '
}

function Start-ProxyCommand {
    param([string]$Exe, [string[]]$ArgumentList)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Exe
    $info.Arguments = ConvertTo-ProxyArgv $ArgumentList
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    [Diagnostics.Process]::Start($info)
}

# Runs a leaf native tool and returns @{ Code = <exit>; Output = <stdout> }.
# A timeout returns code 124 and never leaves a killed child behind.
function Invoke-ProxyCommand {
    param([string]$Exe, [string[]]$ArgumentList, [int]$TimeoutMilliseconds)
    if ($TimeoutMilliseconds -le 0) { return @{ Code = 124; Output = '' } }
    $process = Start-ProxyCommand -Exe $Exe -ArgumentList $ArgumentList
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            try { $process.Kill() } catch [InvalidOperationException] { }
            return @{ Code = 124; Output = '' }
        }
        $text = $stdout.GetAwaiter().GetResult()
        $null = $stderr.GetAwaiter().GetResult()
        @{ Code = $process.ExitCode; Output = $text }
    } finally { $process.Dispose() }
}

# Exclusive lock: returns $null when another holder owns the file.
function Open-ProxyLock {
    param([string]$Path)
    try { [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
        if (($_.Exception.HResult -band 65535) -notin @(32, 33)) { throw }
        $null
    }
}

# The installed device id is the tamper record for an installation. It must exist
# and agree with the configuration before anything destructive runs.
function Assert-PackageDevice {
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    if (-not (Test-Path -LiteralPath $Package.DeviceFile -PathType Leaf)) { throw 'device-id-missing' }
    $installed = ([IO.File]::ReadAllLines($Package.DeviceFile, [Text.Encoding]::UTF8) | Select-Object -First 1)
    if ($null -ne $installed) { $installed = $installed.Trim() }
    if ([string]::IsNullOrEmpty($installed) -or $installed -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') { throw 'device-id-invalid' }
    if ($installed -cne $Package.Device) { throw ('device-id-mismatch: installation is ' + $installed) }
    return $installed
}

# --- bundle manifest ---------------------------------------------------------
# MANIFEST.json is the bundle's own inventory: version, every payload file with
# its sha256, and the binary roster (the vendored binaries are shipped payload
# files too). install and upgrade both verify it before the first write, so a
# partially copied or edited bundle is refused instead of published.

function Read-BundleManifest {
    param([Parameter(Mandatory = $true)][string]$Root)
    $path = Join-Path $Root 'MANIFEST.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'manifest: MANIFEST.json is missing' }
    $document = Read-JsonFile -Path $path
    if ($null -eq $document.version -or $null -eq $document.files) { throw 'manifest: MANIFEST.json is malformed' }
    $entries = @{}
    foreach ($entry in @($document.files)) {
        $relative = [string]$entry.path
        if ($relative -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $relative.Contains('..') -or $relative.Contains('\')) {
            throw ('manifest: invalid path ' + $relative)
        }
        if ([string]$entry.sha256 -notmatch '^[0-9a-f]{64}$') { throw ('manifest: invalid digest for ' + $relative) }
        if ($entries.ContainsKey($relative)) { throw ('manifest: duplicate entry ' + $relative) }
        $entries[$relative] = [string]$entry.sha256
    }
    if ($entries.Count -eq 0) { throw 'manifest: MANIFEST.json lists no files' }
    return @{ Version = [string]$document.version; Files = $entries; Binaries = @($document.binaries) }
}

function Assert-Bundle {
    param([Parameter(Mandatory = $true)][string]$Root, [Parameter(Mandatory = $true)][hashtable]$Manifest)
    foreach ($relative in $Manifest.Files.Keys) {
        $path = Join-Path $Root $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('manifest: entry missing: ' + $relative) }
        $item = Get-Item -LiteralPath $path -Force
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('manifest: reparse point in payload: ' + $relative) }
        if ((Get-FileSha256 -Path $path) -ne $Manifest.Files[$relative]) { throw ('manifest: checksum mismatch: ' + $relative) }
    }
    if ((Get-PackageVersion -PackageRoot $Root) -ne $Manifest.Version) { throw 'manifest: VERSION and MANIFEST.json disagree' }
    # Refuse payload files the manifest does not name. MANIFEST.json itself, an
    # operator configuration and an optional bin\ directory are the only accepted
    # exceptions.
    $listed = @{}
    foreach ($relative in $Manifest.Files.Keys) { $listed[$relative] = $true }
    $listed['MANIFEST.json'] = $true
    $listed['config/package.config.json'] = $true
    $files = @(Get-ChildItem -LiteralPath $Root -File -Force)
    foreach ($directory in @('lib', 'platform', 'config', 'docs')) {
        $candidate = Join-Path $Root $directory
        if (Test-Path -LiteralPath $candidate -PathType Container) {
            $files += @(Get-ChildItem -LiteralPath $candidate -Recurse -File -Force)
        }
    }
    foreach ($file in $files) {
        $relative = $file.FullName.Substring($Root.Length).TrimStart('\').Replace('\', '/')
        if (-not $listed.ContainsKey($relative)) { throw ('manifest: payload file not in manifest: ' + $relative) }
    }
}

# --- derived service definitions --------------------------------------------
# The WinSW XML is generated, never shipped with absolute paths. install renders
# it for both services and upgrade re-renders it after a template change, so the
# placeholder map has exactly one definition.

function Get-SupervisorArgumentText {
    param([Parameter(Mandatory = $true)][hashtable]$Package)
    return '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Package.SupervisorScript + '" -Device "' + $Package.Device + '"'
}

function Get-ServiceDefinitionXml {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Package,
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [string]$Description = '',
        [Parameter(Mandatory = $true)][string]$Executable,
        [string]$ArgumentText = '',
        [string]$XrayAsset = ''
    )
    if (-not (Test-Path -LiteralPath $Package.Template -PathType Leaf)) { throw ('service-template: missing ' + $Package.Template) }
    $text = [IO.File]::ReadAllText($Package.Template, [Text.Encoding]::UTF8)
    $values = @{
        SERVICE_ID          = $ServiceName
        SERVICE_NAME        = $ServiceName
        SERVICE_DESCRIPTION = $Description
        EXECUTABLE          = $Executable
        ARGUMENTS           = $ArgumentText
        WORKING_DIRECTORY   = $Package.Root
        LOG_PATH            = $Package.Logs
        LOG_MODE            = $Package.ServiceLogMode
        LOG_SIZE_KB         = [string]$Package.ServiceLogSizeKb
        LOG_KEEP_FILES      = [string]$Package.ServiceLogKeep
        STOP_TIMEOUT        = $Package.ServiceStopTimeout
    }
    # The XRAY_LOCATION_ASSET <env> line is optional: it is dropped whole (never
    # rendered empty) when the caller has no asset directory, and its value is
    # escaped like every other attribute.
    if ([string]::IsNullOrEmpty($XrayAsset)) {
        $text = [regex]::Replace($text, '[ \t]*<env name="XRAY_LOCATION_ASSET" value="@XRAY_ASSET@"/>[ \t]*\r?\n', '')
    } else {
        $values['XRAY_ASSET'] = $XrayAsset
    }
    foreach ($name in $values.Keys) {
        $text = $text.Replace('@' + $name + '@', [Security.SecurityElement]::Escape([string]$values[$name]))
    }
    if ($text -match '@[A-Z_]+@') { throw 'service-template: unrendered placeholder' }
    return $text
}
