# lib/v11/service.ps1 - service image parsing (used by uninstall.ps1).
#
# This package never takes an existing service over: install.ps1 refuses a
# configured name whose wrapper row does not prove this installation owns it.
# The only service work left is deleting the two registrations this
# installation created (uninstall.ps1), and that requires proving the service
# still runs an image inside this package's bin\ directory. Get-ServiceImagePath
# turns a service PathName - quoted or bare, optionally prefixed with \??\ -
# into that executable path so the caller can compare it against bin\.
#
# Every function takes its input explicitly; nothing here reads a script-level
# $P.

# The executable of an installed service, taken from its registration. A quoted
# image path is used as is; a bare path ends at the first argument separator.
function Get-ServiceImagePath {
    param([string]$PathName)
    $text = ([string]$PathName).Trim()
    if ($text.StartsWith('\??\')) { $text = $text.Substring(4) }
    if ($text.Length -eq 0) { return '' }
    if ($text.StartsWith('"')) {
        $end = $text.IndexOf('"', 1)
        if ($end -lt 2) { return '' }
        return $text.Substring(1, $end - 1)
    }
    if ($text -match '^([A-Za-z]:\\[^"]*?)(?: -| /|$)') { return $Matches[1].TrimEnd() }
    return ($text -split '\s+')[0]
}
