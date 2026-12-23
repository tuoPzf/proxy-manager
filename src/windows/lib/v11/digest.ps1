# lib/v11/digest.ps1 - byte-stream digest contract (design v6 section 3, v7 12).
#
# This is the Windows implementation of the same contract as
# linux/contract/digest.sh. It never shells out: SHA-256 comes from .NET, the
# byte stream is built exactly as the POSIX engine builds it, and every member
# of the stream is fed to one incremental hash so a short read fails the digest
# instead of being hidden behind a partial buffer.
#
# Formulas (exact bytes; all names are UTF-8):
#
#   bundle_stream = for name in sorted(UTF-8 names, byte order):
#                     name || 0x00 || decimal(size) || 0x00 || content || 0x00
#                   || "device=" || device_id  || 0x00
#                   || "engine=" || engine_ver || 0x00
#   bundle_digest_raw32 = sha256(bundle_stream)
#   bundle_digest       = "sha256:" || hex(bundle_digest_raw32)
#
#   local_inputs_digest = "sha256:" || hex(sha256(
#       bundle_digest_raw32 || 0x00 ||
#       sha256(base_bytes)   || 0x00 ||
#       platform_params_bytes || 0x00 ||
#       engine_version        || 0x00 ))
#
#   gen = sha256(bundle_digest_raw32 || base_sha256_hex ||
#                platform_params_bytes || engine_version)[:16]
#
# Sorting is UTF-8 byte order, not the host's culture order: each name is keyed
# by the lowercase hex of its UTF-8 bytes, and those fixed-width keys sort
# ordinally exactly like the bytes do (a byte-order compare). Sizes are decimal
# with no leading zeros. bundle_digest_raw32 is the raw 32 bytes, never hex.
#
# platform_params_bytes is the canonical ``key=value\0`` string of the keys that
# influence generation (platform name and anything else the device adds). The
# Windows device currently contributes exactly ``platform=windows``.

$script:V11BundleFiles = @('snapshot.json', 'devices.json', 'rules.json', 'run.json')
$script:V11RequiredParamKeys = @('platform')

# Fixed vectors shared with linux/contract/digest.sh. The expected hex is the
# value an independent implementation (Python, src/windows/tests) computes; the
# self-test compares both sides on a real Windows host.
$script:V11Vectors = @{
    empty      = 'bf27a33aad8df6643e8d61c1f4e005525537778350e52c4cd94fe891b8616f95'
    nonascii   = '9833eedec685da9069ea822149b6cdf8fa5652185074f532c180c894bcd586ad'
    nulcontent = '010f1f8d7ea6c7ed55f9ccb9f8ab738cd8f0c4c561a6600371f5013144389dba'
    local      = 'sha256:e7250bf328dce6cbfe545c8a78cdbdb239e07f50876d045b5dd0cbd01bc5444f'
    localparam = 'sha256:46ff87d8ec10eba6892498400cb908cad0b70c693e9905655b17d591798a0348'
    localwin   = 'sha256:b3e392393f0cf9cec7b2f2e6948639b0e58c97619f28fa1a06871400648be34d'
    generation = 'cee7f03b55deb4a3'
    genwin     = '694ed6113e784b1f'
}

function Get-V11Utf8Bytes {
    param([string]$Text)
    if ($null -eq $Text) { $Text = '' }
    return ,((New-Object Text.UTF8Encoding($false)).GetBytes($Text))
}

function Get-V11HexFromBytes {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    return ([BitConverter]::ToString($Bytes)).Replace('-', '').ToLowerInvariant()
}

function Get-V11BytesFromHex {
    param([string]$Hex)
    if ($null -eq $Hex -or $Hex -notmatch '^[0-9a-fA-F]*$' -or ($Hex.Length % 2) -ne 0) {
        throw 'digest: invalid hex'
    }
    $bytes = [byte[]]::new([int]($Hex.Length / 2))
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($Hex.Substring($i * 2, 2), 16)
    }
    return ,$bytes
}

# Incremental hash helpers. TransformBlock feeds data without finalising, so a
# single hash covers the whole stream and no intermediate string is built.
function Add-V11HashBytes {
    param([Security.Cryptography.SHA256]$Hash, [byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return }
    $null = $Hash.TransformBlock($Bytes, 0, $Bytes.Length, $Bytes, 0)
}

function Add-V11HashText {
    param([Security.Cryptography.SHA256]$Hash, [string]$Text)
    $bytes = Get-V11Utf8Bytes $Text
    Add-V11HashBytes -Hash $Hash -Bytes $bytes
}

function Add-V11HashFile {
    param([Security.Cryptography.SHA256]$Hash, [string]$Path)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    try {
        $buffer = [byte[]]::new(1MB)
        while ($true) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $null = $Hash.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
    } finally { $stream.Dispose() }
}

function Complete-V11Hash {
    param([Security.Cryptography.SHA256]$Hash)
    $empty = [byte[]]@()
    $null = $Hash.TransformFinalBlock($empty, 0, 0)
    return $Hash.Hash
}

function Get-V11Sha256HexBytes {
    param([byte[]]$Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        if ($null -eq $Bytes) { $Bytes = [byte[]]@() }
        return (Get-V11HexFromBytes $sha.ComputeHash($Bytes))
    } finally { $sha.Dispose() }
}

function Get-V11FileSha256Hex {
    param([Parameter(Mandatory = $true)][string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'digest: not a plain file'
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        Add-V11HashFile -Hash $sha -Path $item.FullName
        return (Get-V11HexFromBytes (Complete-V11Hash $sha))
    } finally { $sha.Dispose() }
}

# Stable sort key for UTF-8 byte order. Comparing fixed-width lowercase hex
# strings ordinally is byte-for-byte equivalent to comparing the byte arrays.
function Get-V11NameSortKey {
    param([string]$Name)
    return (Get-V11HexFromBytes (Get-V11Utf8Bytes $Name))
}

# Raw 32-byte bundle digest. Without -Names the four formal members are used;
# bundle.json is the commit marker and is never hashed (that would be circular).
function Get-V11BundleRaw32Digest {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Device,
        [Parameter(Mandatory = $true)][string]$Engine,
        [string[]]$Names
    )
    if ($null -eq $Names -or $Names.Count -eq 0) { $Names = $script:V11BundleFiles }
    $root = Get-Item -LiteralPath $Directory -Force -ErrorAction Stop
    if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'digest: bundle directory is not a plain directory'
    }
    $entries = New-Object System.Collections.ArrayList
    foreach ($name in $Names) {
        if ($name -notmatch '^[A-Za-z0-9][\p{L}\p{N}._-]{0,127}$' -or $name.Contains('..')) {
            throw ('digest: invalid bundle member name: ' + $name)
        }
        $path = Join-Path $root.FullName $name
        $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
        if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw ('digest: bundle member is not a plain file: ' + $name)
        }
        $null = $entries.Add([pscustomobject]@{
                Name = $name
                Key  = (Get-V11NameSortKey $name)
                Path = $item.FullName
                Size = [string]$item.Length
            })
    }
    $sorted = @($entries | Sort-Object -Property @{ Expression = { $_.Key } })
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        foreach ($entry in $sorted) {
            Add-V11HashText -Hash $sha -Text $entry.Name
            Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
            Add-V11HashText -Hash $sha -Text $entry.Size
            Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
            Add-V11HashFile -Hash $sha -Path $entry.Path
            Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        }
        Add-V11HashText -Hash $sha -Text ('device=' + $Device)
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        Add-V11HashText -Hash $sha -Text ('engine=' + $Engine)
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        return ,(Complete-V11Hash $sha)
    } finally { $sha.Dispose() }
}

function Get-V11BundleDigest {
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Device,
        [Parameter(Mandatory = $true)][string]$Engine,
        [string[]]$Names
    )
    $raw = Get-V11BundleRaw32Digest -Directory $Directory -Device $Device -Engine $Engine -Names $Names
    return ('sha256:' + (Get-V11HexFromBytes $raw))
}

function Get-V11LocalInputsDigest {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Raw32,
        [Parameter(Mandatory = $true)][string]$BaseFile,
        [Parameter(Mandatory = $true)][string]$ParamsFile,
        [Parameter(Mandatory = $true)][string]$Engine
    )
    if ($Raw32.Length -ne 32) { throw 'digest: bundle raw digest is not 32 bytes' }
    $baseHex = Get-V11FileSha256Hex -Path $BaseFile
    $paramsBytes = [IO.File]::ReadAllBytes($ParamsFile)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        Add-V11HashBytes -Hash $sha -Bytes $Raw32
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        Add-V11HashBytes -Hash $sha -Bytes (Get-V11BytesFromHex $baseHex)
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        Add-V11HashBytes -Hash $sha -Bytes $paramsBytes
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        Add-V11HashText -Hash $sha -Text $Engine
        Add-V11HashBytes -Hash $sha -Bytes ([byte[]](0))
        return ('sha256:' + (Get-V11HexFromBytes (Complete-V11Hash $sha)))
    } finally { $sha.Dispose() }
}

function Get-V11Generation {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Raw32,
        [Parameter(Mandatory = $true)][string]$BaseFile,
        [Parameter(Mandatory = $true)][string]$ParamsFile,
        [Parameter(Mandatory = $true)][string]$Engine
    )
    if ($Raw32.Length -ne 32) { throw 'digest: bundle raw digest is not 32 bytes' }
    $baseHex = Get-V11FileSha256Hex -Path $BaseFile
    $paramsBytes = [IO.File]::ReadAllBytes($ParamsFile)
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        Add-V11HashBytes -Hash $sha -Bytes $Raw32
        Add-V11HashText -Hash $sha -Text $baseHex
        Add-V11HashBytes -Hash $sha -Bytes $paramsBytes
        Add-V11HashText -Hash $sha -Text $Engine
        $hex = Get-V11HexFromBytes (Complete-V11Hash $sha)
        return $hex.Substring(0, 16)
    } finally { $sha.Dispose() }
}

# Canonical platform_params_bytes: KEY=VALUE entries, each terminated by one
# 0x00, keys sorted and unique. The Windows device's fixed set is
# platform=windows; callers may add keys, but never an unsorted or empty one.
function New-V11ParamsBytes {
    param([hashtable]$Values)
    if ($null -eq $Values) { $Values = @{ platform = 'windows' } }
    $keys = @($Values.Keys | Sort-Object)
    $stream = New-Object IO.MemoryStream
    try {
        foreach ($key in $keys) {
            if ($key -notmatch '^[a-z][a-z0-9_]*$') { throw ('digest: invalid params key: ' + $key) }
            $value = [string]$Values[$key]
            if ($value -eq '') { throw ('digest: empty params value: ' + $key) }
            if ($value -match '[\x00-\x1f]') { throw ('digest: control byte in params value: ' + $key) }
            $entry = (Get-V11Utf8Bytes ($key + '=' + $value))
            $stream.Write($entry, 0, $entry.Length)
            $stream.WriteByte(0)
        }
        return ,($stream.ToArray())
    } finally { $stream.Dispose() }
}

# Byte-level validation of a params file, mirroring pm_digest_params_check:
# exactly one terminator per entry, no empty entry, printable ASCII only, keys
# [a-z][a-z0-9_]*, unique and in byte order, values non-empty, every required
# key present. Returns $null on success, otherwise a token.
function Test-V11ParamsBytes {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Bytes,
        [string[]]$RequiredKeys
    )
    if ($null -eq $RequiredKeys) { $RequiredKeys = $script:V11RequiredParamKeys }
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        if (@($RequiredKeys).Count -eq 0) { return $null }
        return 'missing-all'
    }
    if ($Bytes[0] -eq 0) { return 'empty-entry' }
    if ($Bytes[$Bytes.Length - 1] -ne 0) { return 'no-terminator' }
    if ($Bytes.Length -ge 2 -and $Bytes[$Bytes.Length - 2] -eq 0) { return 'trailing-nul' }
    $seen = @{}
    $last = ''
    $start = 0
    for ($i = 0; $i -lt $Bytes.Length; $i++) {
        if ($Bytes[$i] -ne 0) { continue }
        if ($i -eq $start) { return 'empty-entry' }
        $chars = New-Object System.Collections.Generic.List[char]
        for ($j = $start; $j -lt $i; $j++) {
            $b = $Bytes[$j]
            if ($b -lt 0x20 -or $b -gt 0x7e) { return 'control-byte' }
            $chars.Add([char]$b)
        }
        $entry = -join $chars
        $eq = $entry.IndexOf('=')
        if ($eq -lt 1) { return 'shape' }
        $key = $entry.Substring(0, $eq)
        $value = $entry.Substring($eq + 1)
        if ($key -notmatch '^[a-z][a-z0-9_]*$') { return 'key' }
        if ($value -eq '') { return 'empty-value' }
        if ($seen.ContainsKey($key)) { return 'duplicate' }
        if ($last -ne '' -and [string]::CompareOrdinal($key, $last) -le 0) { return 'order' }
        $seen[$key] = $true
        $last = $key
        $start = $i + 1
    }
    if ($start -ne $Bytes.Length) { return 'shape' }
    foreach ($required in @($RequiredKeys)) {
        if ($required -ne '' -and -not $seen.ContainsKey($required)) { return ('missing:' + $required) }
    }
    return $null
}

# Self-test for a real Windows host (never run by the structural test suite).
# The vectors are the shared ones; both the constant and a recomputation are
# compared, so a wrong constant and a wrong implementation cannot agree.
function Invoke-V11DigestSelfTest {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('v11-digest-' + [guid]::NewGuid().ToString('N'))
    $script:V11SelfTestFailed = $false
    $fail = 0
    $check = {
        param([string]$Name, [string]$Expected, [string]$Computed)
        if ($Expected -ceq $Computed) {
            Write-Output ('vector={0} expected={1} computed={2} ok' -f $Name, $Expected, $Computed)
        } else {
            Write-Output ('vector={0} expected={1} computed={2} FAIL' -f $Name, $Expected, $Computed)
            $script:V11SelfTestFailed = $true
        }
    }
    try {
        $v1 = Join-Path $root 'v1'; $null = [IO.Directory]::CreateDirectory($v1)
        [IO.File]::WriteAllBytes((Join-Path $v1 'a.json'), ([byte[]]@()))
        & $check 'empty-file' $script:V11Vectors.empty (Get-V11HexFromBytes (Get-V11BundleRaw32Digest -Directory $v1 -Device 'devA' -Engine 'eng1' -Names @('a.json')))

        $v2 = Join-Path $root 'v2'; $null = [IO.Directory]::CreateDirectory($v2)
        [IO.File]::WriteAllBytes((Join-Path $v2 'z.json'), [byte[]](0x78))
        [IO.File]::WriteAllBytes((Join-Path $v2 'naïve.json'), [byte[]](0x79))
        & $check 'non-ascii-name' $script:V11Vectors.nonascii (Get-V11HexFromBytes (Get-V11BundleRaw32Digest -Directory $v2 -Device 'devA' -Engine 'eng1' -Names @('z.json', 'naïve.json')))

        $v3 = Join-Path $root 'v3'; $null = [IO.Directory]::CreateDirectory($v3)
        [IO.File]::WriteAllBytes((Join-Path $v3 'n.json'), [byte[]](0x61, 0x00, 0x62, 0x00, 0x63))
        & $check 'nul-content' $script:V11Vectors.nulcontent (Get-V11HexFromBytes (Get-V11BundleRaw32Digest -Directory $v3 -Device 'devA' -Engine 'eng1' -Names @('n.json')))

        $v6 = Join-Path $root 'v6'; $null = [IO.Directory]::CreateDirectory($v6)
        [IO.File]::WriteAllBytes((Join-Path $v6 'base.json'), (Get-V11Utf8Bytes "base-config-body`n"))
        [IO.File]::WriteAllBytes((Join-Path $v6 'params'), [byte[]](0x69, 0x6e, 0x62, 0x6f, 0x75, 0x6e, 0x64, 0x3d, 0x31, 0x00, 0x70, 0x6f, 0x72, 0x74, 0x3d, 0x31, 0x30, 0x38, 0x30, 0x00, 0x70, 0x6c, 0x61, 0x74, 0x66, 0x6f, 0x72, 0x6d, 0x3d, 0x6c, 0x69, 0x6e, 0x75, 0x78, 0x00))
        [IO.File]::WriteAllBytes((Join-Path $v6 'params2'), [byte[]](0x69, 0x6e, 0x62, 0x6f, 0x75, 0x6e, 0x64, 0x3d, 0x31, 0x00, 0x70, 0x6f, 0x72, 0x74, 0x3d, 0x31, 0x30, 0x38, 0x31, 0x00, 0x70, 0x6c, 0x61, 0x74, 0x66, 0x6f, 0x72, 0x6d, 0x3d, 0x6c, 0x69, 0x6e, 0x75, 0x78, 0x00))
        $raw = Get-V11BundleRaw32Digest -Directory $v2 -Device 'devA' -Engine 'eng1' -Names @('z.json', 'naïve.json')
        & $check 'local-inputs' $script:V11Vectors.local (Get-V11LocalInputsDigest -Raw32 $raw -BaseFile (Join-Path $v6 'base.json') -ParamsFile (Join-Path $v6 'params') -Engine 'eng1')
        & $check 'params-change' $script:V11Vectors.localparam (Get-V11LocalInputsDigest -Raw32 $raw -BaseFile (Join-Path $v6 'base.json') -ParamsFile (Join-Path $v6 'params2') -Engine 'eng1')
        & $check 'generation' $script:V11Vectors.generation (Get-V11Generation -Raw32 $raw -BaseFile (Join-Path $v6 'base.json') -ParamsFile (Join-Path $v6 'params') -Engine 'eng1')

        $win = New-V11ParamsBytes @{ platform = 'windows' }
        [IO.File]::WriteAllBytes((Join-Path $v6 'params-win'), $win)
        & $check 'local-windows' $script:V11Vectors.localwin (Get-V11LocalInputsDigest -Raw32 $raw -BaseFile (Join-Path $v6 'base.json') -ParamsFile (Join-Path $v6 'params-win') -Engine 'eng1')
        & $check 'generation-windows' $script:V11Vectors.genwin (Get-V11Generation -Raw32 $raw -BaseFile (Join-Path $v6 'base.json') -ParamsFile (Join-Path $v6 'params-win') -Engine 'eng1')

        $sorted = New-V11ParamsBytes @{ platform = 'linux'; port = '1080'; inbound = '1' }
        if ($null -eq (Test-V11ParamsBytes -Bytes $sorted)) { & $check 'params-sorted-single' 'ok' 'ok' }
        else { & $check 'params-sorted-single' 'ok' 'bad' }
        $unsorted = [byte[]](0x69, 0x6e, 0x62, 0x6f, 0x75, 0x6e, 0x64, 0x3d, 0x31, 0x00, 0x70, 0x6f, 0x72, 0x74, 0x3d, 0x31, 0x30, 0x38, 0x30, 0x00, 0x70, 0x6c, 0x61, 0x74, 0x66, 0x6f, 0x72, 0x6d, 0x3d, 0x6c, 0x69, 0x6e, 0x75, 0x78, 0x00)
        if ($null -eq (Test-V11ParamsBytes -Bytes $unsorted)) { & $check 'params-unsorted' 'bad' 'ok' }
        else { & $check 'params-unsorted' 'bad' 'bad' }
        $tail = [byte[]](0x70, 0x6c, 0x61, 0x74, 0x66, 0x6f, 0x72, 0x6d, 0x3d, 0x6c, 0x69, 0x6e, 0x75, 0x78, 0x00, 0x00)
        if ($null -eq (Test-V11ParamsBytes -Bytes $tail)) { & $check 'params-trailing-nul' 'bad' 'ok' }
        else { & $check 'params-trailing-nul' 'bad' 'bad' }
        $noTerm = [byte[]](0x70, 0x6c, 0x61, 0x74, 0x66, 0x6f, 0x72, 0x6d, 0x3d, 0x6c, 0x69, 0x6e, 0x75, 0x78)
        if ($null -eq (Test-V11ParamsBytes -Bytes $noTerm)) { & $check 'params-no-terminator' 'bad' 'ok' }
        else { & $check 'params-no-terminator' 'bad' 'bad' }
    } finally {
        if ([IO.Directory]::Exists($root)) { Remove-Item -LiteralPath $root -Recurse -Force }
    }
    if ($script:V11SelfTestFailed) { return 1 }
    return 0
}
