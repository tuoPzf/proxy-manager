# lib/acl.ps1 - protected directories, files and records.
#
# LocalSystem services must never execute files from a directory a standard user
# can write. Every object this package creates below the install root carries an
# explicit DACL: inheritance is removed and only the configured identities keep
# the configured rights. The owner SID is forced to the configured owner, so an
# administrator cannot lose control of the tree to a later creation by another
# identity.
#
# The owner and the allowed SIDs come from acl.* in package.config.json.

function Get-PackageRights {
    param([hashtable]$Acl)
    if (-not $Acl -or -not $Acl.Rights) { throw 'acl: rights missing' }
    if ($Acl.Rights -notin @('FullControl', 'Modify', 'ReadAndExecute')) { throw 'acl: unsupported rights' }
    return [Security.AccessControl.FileSystemRights]$Acl.Rights
}

function New-PackageDirectorySecurity {
    param([hashtable]$Acl)
    $rights = Get-PackageRights $Acl
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new([string]$Acl.OwnerSid))
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    foreach ($sid in @($Acl.AllowedSids)) {
        $identity = [Security.Principal.SecurityIdentifier]::new([string]$sid)
        $rule = [Security.AccessControl.FileSystemAccessRule]::new($identity, $rights, $inheritance, 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    return $security
}

function New-PackageFileSecurity {
    param([hashtable]$Acl)
    $rights = Get-PackageRights $Acl
    $security = [Security.AccessControl.FileSecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $security.SetOwner([Security.Principal.SecurityIdentifier]::new([string]$Acl.OwnerSid))
    foreach ($sid in @($Acl.AllowedSids)) {
        $identity = [Security.Principal.SecurityIdentifier]::new([string]$sid)
        $rule = [Security.AccessControl.FileSystemAccessRule]::new($identity, $rights, 'None', 'None', 'Allow')
        $security.AddAccessRule($rule)
    }
    return $security
}

function Test-ProtectedAcl {
    <#
      Verifies an ACL object against the configuration: protected DACL, owner in
      the allowed set, one Allow rule per allowed SID and nothing else.
    #>
    param([System.Security.AccessControl.FileSystemSecurity]$Acl, [hashtable]$Cfg)
    if ($null -eq $Acl) { return $false }
    if (-not $Acl.AreAccessRulesProtected) { return $false }
    $allowed = @($Cfg.AllowedSids)
    $sidType = [Security.Principal.SecurityIdentifier]
    try { $owner = $Acl.GetOwner($sidType).Value } catch { return $false }
    if ($allowed -notcontains $owner) { return $false }
    $rules = @($Acl.GetAccessRules($true, $true, $sidType))
    if ($rules.Count -ne $allowed.Count) { return $false }
    foreach ($rule in $rules) {
        $sid = $rule.IdentityReference.Value
        if ($allowed -notcontains $sid) { return $false }
        if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { return $false }
        if ($rule.FileSystemRights -ne (Get-PackageRights $Cfg)) { return $false }
        if (@($rules | Where-Object { $_.IdentityReference.Value -eq $sid }).Count -ne 1) { return $false }
    }
    return $true
}

function New-ProtectedDirectory {
    param([Parameter(Mandatory = $true)][string]$Path, [hashtable]$Acl)
    $security = New-PackageDirectorySecurity $Acl
    $null = [IO.Directory]::CreateDirectory($Path, $security)
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw ('acl: not a plain directory: ' + $Path)
    }
    if (-not (Test-ProtectedAcl (Get-Acl -LiteralPath $Path) $Acl)) {
        throw ('acl: directory ACL is not trusted: ' + $Path)
    }
}

function Set-ProtectedDirectory {
    param([Parameter(Mandatory = $true)][string]$Path, [hashtable]$Acl)
    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw ('acl: not a plain directory: ' + $Path)
    }
    Set-Acl -LiteralPath $Path -AclObject (New-PackageDirectorySecurity $Acl)
    if (-not (Test-ProtectedAcl (Get-Acl -LiteralPath $Path) $Acl)) {
        throw ('acl: directory ACL is not trusted: ' + $Path)
    }
}

function Set-ProtectedFile {
    param([Parameter(Mandatory = $true)][string]$Path, [hashtable]$Acl)
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw ('acl: not a plain file: ' + $Path)
    }
    Set-Acl -LiteralPath $Path -AclObject (New-PackageFileSecurity $Acl)
}

# Applies the protected ACL to PATH and, recursively, to everything below it.
# A reparse point anywhere in the tree is a refusal: following it would apply
# the ACL to a target outside the install root.
function Protect-PackageTree {
    param([Parameter(Mandatory = $true)][string]$Path, [hashtable]$Acl)
    $items = @((Get-Item -LiteralPath $Path -Force)) + @(Get-ChildItem -LiteralPath $Path -Recurse -Force)
    foreach ($item in $items) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw ('acl: reparse point in tree: ' + $item.FullName) }
        if ($item.PSIsContainer) { Set-Acl -LiteralPath $item.FullName -AclObject (New-PackageDirectorySecurity $Acl) }
        else { Set-Acl -LiteralPath $item.FullName -AclObject (New-PackageFileSecurity $Acl) }
    }
}

# Writes a small record (device id, manifest, journal) atomically and with the
# protected file ACL already in place before the rename publishes it.
function Write-ProtectedFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text,
        [hashtable]$Acl
    )
    $utf8 = New-Object Text.UTF8Encoding($false)
    $temporary = $Path + '.tmp-' + [guid]::NewGuid().ToString('N')
    $stream = $null
    try {
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        $bytes = $utf8.GetBytes($Text)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
        $stream.Dispose()
        $stream = $null
        Set-Acl -LiteralPath $temporary -AclObject (New-PackageFileSecurity $Acl)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
        $temporary = $null
    } finally {
        if ($stream) { $stream.Dispose() }
        if ($temporary -and [IO.File]::Exists($temporary)) {
            try { [IO.File]::Delete($temporary) } catch { }
        }
    }
}
