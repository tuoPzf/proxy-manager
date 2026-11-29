# lib/jq-helper.ps1 - the single jq entry point for the package.
#
# Sourced after lib/paths.ps1. Every filter lives under lib/jq and every schema
# under lib/jq/schema; both search paths are passed explicitly, so a caller can
# never fall back to a jq module found next to the current directory.
#
# Never pass private JSON in argv: the document is always a file, and only
# variable names and scalar values travel as arguments.

function Get-JqPackage {
    if (-not $script:Package) { throw 'jq-helper: lib/paths.ps1 must run first' }
    return $script:Package
}

function Invoke-Jq {
    <#
      One jq invocation shared by apply, sample, health and the entry points.

      -Filter <file>      run a .jq program file (-f)
      -Expression <text>  run an inline program
      -Slurp <hashtable>  name -> file, passed as --slurpfile
      -Args <hashtable>   name -> scalar, passed as --arg
      -NullInput          run with -n (no implicit input document)

      Compact output and -e are always on, so an empty or null result is a
      failure rather than a silently empty string.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$InputFile,
        [string]$Filter,
        [string]$Expression,
        [hashtable]$Slurp = @{},
        [hashtable]$Args = @{},
        [switch]$NullInput,
        [switch]$AllowFailure
    )
    $package = Get-JqPackage
    if ($Filter -and $Expression) { throw 'jq-helper: pass either -Filter or -Expression' }
    if (-not $Filter -and -not $Expression) { throw 'jq-helper: a filter file or an expression is required' }
    $argv = @('-c', '-e')
    if ($NullInput) { $argv += '-n' }
    $argv += @('-L', $package.JqDir, '-L', $package.JqSchema)
    foreach ($name in @($Slurp.Keys | Sort-Object)) {
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw 'jq-helper: invalid variable name' }
        $argv += @('--slurpfile', [string]$name, [string]$Slurp[$name])
    }
    foreach ($name in @($Args.Keys | Sort-Object)) {
        if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw 'jq-helper: invalid variable name' }
        $argv += @('--arg', [string]$name, [string]$Args[$name])
    }
    if ($Filter) { $argv += @('-f', $Filter) }
    if ($Expression) { $argv += $Expression }
    $argv += $InputFile
    $result = Invoke-ProxyCommand -Exe $package.Jq -ArgumentList $argv -TimeoutMilliseconds $package.Apply.JqTimeoutMs
    if ($AllowFailure) { return @{ Code = $result.Code; Output = $result.Output } }
    if ($result.Code -ne 0) { throw 'jq-operation-failed' }
    return $result.Output.TrimEnd("`r", "`n")
}

# SHA-256 over the canonical JSON projection of a document. The projection is
# produced by lib/jq/canonical-json.jq, so the digest never depends on key order
# or on whitespace.
function Get-CanonicalHash {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$InputFile,
        [ValidateSet('identity', 'snapshot')][string]$ProjectionKind = 'identity'
    )
    $package = Get-JqPackage
    $projection = if ($ProjectionKind -eq 'snapshot') { 'snapshot_content | canonical_json' } else { 'canonical_json' }
    $argv = @('-j', '-L', $package.JqDir, ('include "canonical-json"; ' + $projection), $InputFile)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $package.Jq
    $info.Arguments = ConvertTo-ProxyArgv $argv
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $memory = New-Object IO.MemoryStream
        try {
            $copy = $process.StandardOutput.BaseStream.CopyToAsync($memory)
            $errors = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
            $process.WaitForExit()
            $null = $copy.GetAwaiter().GetResult()
            $null = $errors.GetAwaiter().GetResult()
            if ($process.ExitCode -ne 0) { throw 'canonicalization-failed' }
            $sha = [Security.Cryptography.SHA256]::Create()
            try { return ([BitConverter]::ToString($sha.ComputeHash($memory.ToArray())).Replace('-', '').ToLowerInvariant()) }
            finally { $sha.Dispose() }
        } finally { $memory.Dispose() }
    } finally { $process.Dispose() }
}
