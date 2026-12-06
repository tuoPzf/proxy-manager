# lib/v11/fileid.ps1 - stable object identity on Windows (design v6 section 4,
# v7 item 7: "Windows 文件 ID").
#
# POSIX identity is (st_dev, st_ino). NTFS/HFS/ReFS report the same pair as
# (VolumeSerialNumber, FileIndexHigh:FileIndexLow) through
# GetFileInformationByHandle, which is the closest equivalent and survives
# renames inside the volume. PowerShell 5.1 has no managed property for it, so
# the call is P/Invoke, opened with zero access (query attributes only) and a
# full sharing mode so identifying a file never disturbs a running service.
#
# Rules:
#   * a reparse point is refused for identity purposes: the caller already
#     refuses to treat one as a package object, and following it would identify
#     a target outside the package;
#   * any failure returns $null. The contract is explicit: an unavailable file
#     id means "identity unknown", and an object whose identity cannot be
#     proven is kept, never deleted or overwritten.
#
# The "mode" column of the installed manifest is the object's SDDL, the Windows
# equivalent of a POSIX mode string. It is recorded for audit and is never the
# deciding factor for deletion - sha256, file id, install id and owner class
# are.

if (-not ('V11FileIdNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class V11FileIdNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct BY_HANDLE_FILE_INFORMATION
    {
        public uint FileAttributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
        public uint VolumeSerialNumber;
        public uint FileSizeHigh;
        public uint FileSizeLow;
        public uint NumberOfLinks;
        public uint FileIndexHigh;
        public uint FileIndexLow;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr CreateFileW(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode, IntPtr lpSecurityAttributes,
        uint dwCreationDisposition, uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool GetFileInformationByHandle(
        IntPtr hFile, out BY_HANDLE_FILE_INFORMATION lpFileInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr hObject);
}
'@
}

$script:V11FileIdInvalidHandle = [IntPtr](-1)
$script:V11FileIdOpenExisting = 3
$script:V11FileIdFlagBackupSemantics = 0x02000000
$script:V11FileIdFlagOpenReparsePoint = 0x00200000
$script:V11FileIdShareAll = 0x00000007
$script:V11FileIdReparseFlag = 0x00000400

function Get-V11FileId {
    <#
      Identity of one filesystem object as "vol:high:low" (lowercase hex), or
      $null when it cannot be read or the object is a reparse point.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)
    $handle = [IntPtr]::Zero
    try {
        $handle = [V11FileIdNative]::CreateFileW(
            $Path, 0, $script:V11FileIdShareAll, [IntPtr]::Zero,
            $script:V11FileIdOpenExisting,
            ($script:V11FileIdFlagBackupSemantics -bor $script:V11FileIdFlagOpenReparsePoint),
            [IntPtr]::Zero)
        if ($handle.ToInt64() -eq -1) { return $null }
        $info = New-Object V11FileIdNative+BY_HANDLE_FILE_INFORMATION
        if (-not [V11FileIdNative]::GetFileInformationByHandle($handle, [ref]$info)) { return $null }
        if (($info.FileAttributes -band $script:V11FileIdReparseFlag) -ne 0) { return $null }
        return ('{0:x8}:{1:x8}:{2:x8}' -f $info.VolumeSerialNumber, $info.FileIndexHigh, $info.FileIndexLow)
    } catch {
        return $null
    } finally {
        if ($handle.ToInt64() -ne 0 -and $handle.ToInt64() -ne -1) {
            $null = [V11FileIdNative]::CloseHandle($handle)
        }
    }
}

# The object's SDDL (owner + DACL). Recorded as the manifest "mode" column; an
# unreadable ACL is not an identity failure, it is simply an empty mode.
function Get-V11FileSddl {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        return [string]$acl.Sddl
    } catch {
        return ''
    }
}

# True when the ACL is protected and only the configured identities are
# allowed. Kept here so both the engine and the hooks can prove a
# generation config without depending on lib/acl.ps1's object model.
function Test-V11ProtectedFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Config
    )
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        if (-not $acl.AreAccessRulesProtected) { return $false }
        $allowed = @($Config.AllowedSids)
        $sidType = [Security.Principal.SecurityIdentifier]
        $owner = $acl.GetOwner($sidType).Value
        if ($allowed -notcontains $owner) { return $false }
        $rules = @($acl.GetAccessRules($true, $true, $sidType))
        if ($rules.Count -ne $allowed.Count) { return $false }
        foreach ($rule in $rules) {
            if ($allowed -notcontains $rule.IdentityReference.Value) { return $false }
            if ($rule.AccessControlType -ne [Security.AccessControl.AccessControlType]::Allow) { return $false }
        }
        return $true
    } catch {
        return $false
    }
}
