<#
.SYNOPSIS
  Sanitizes backend-matrix result directories before they are published, or checks them.

.DESCRIPTION
  Invoke-BackendMatrix.ps1 already sanitizes everything it writes. Run this step on every result
  directory before publishing anyway: it covers files edited or added by hand, and it is the
  last check.

  Without -Check, every text file (.csv, .json, .md, .log, .txt) under each -ResultDir is
  rewritten with local absolute paths, UNC paths, e-mail addresses, MAC addresses, identifying
  IP addresses, and the given identifiers replaced by placeholders (<path>, <email>, <mac>, <ip>,
  <redacted>). Then the check runs.

  With -Check, nothing is changed: it lists each file and line that still matches, by kind only
  (the matched value is never printed), and exits 1 if anything matched.

  -Identifiers defaults to this machine's user, host and domain names. When sanitizing results
  copied from another machine, pass that machine's names.

  It cannot recognise every private value: read the files before publishing.

.EXAMPLE
  .\benchmark\scripts\Protect-MatrixResults.ps1 -ResultDir .\benchmark\results\matrix-20261206
  .\benchmark\scripts\Protect-MatrixResults.ps1 -ResultDir .\benchmark\results\matrix-20261206 -Check
#>
param(
    [Parameter(Mandatory = $true)][string[]]$ResultDir,
    [switch]$Check,
    [string[]]$Identifiers
)

. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'matrix-stats.ps1')

if (-not $PSBoundParameters.ContainsKey('Identifiers')) { $Identifiers = Get-LocalIdentifiers }
$extensions = @('.csv', '.json', '.md', '.log', '.txt')

$files = foreach ($dir in $ResultDir) {
    if (-not (Test-Path $dir -PathType Container)) { throw "Not a directory: $dir" }
    Get-ChildItem -Path $dir -File -Recurse | Where-Object { $_.Extension -in $extensions }
}

$changed = 0
if (-not $Check) {
    foreach ($file in $files) {
        $text = Get-Content -Path $file.FullName -Raw
        if ($null -eq $text) { continue }
        $clean = ConvertTo-PublishableText -Text (Get-SanitizedPath $text) -Identifiers $Identifiers
        if ($clean -ne $text) {
            # Written without a trailing newline change and as UTF-8, like the harness writes.
            [System.IO.File]::WriteAllText($file.FullName, $clean, (New-Object System.Text.UTF8Encoding($false)))
            $changed++
        }
    }
    Write-Host "sanitized: $changed of $(@($files).Count) file(s) changed"
}

$found = 0
foreach ($file in $files) {
    $text = Get-Content -Path $file.FullName -Raw
    foreach ($hit in @(Find-PrivateText -Text $text -Identifiers $Identifiers)) {
        $found++
        Write-Host "still private: $($file.Name) line $($hit.line): $($hit.kinds)"
    }
}
if ($found -gt 0) {
    Write-Host "$found line(s) still match a private pattern" -ForegroundColor Red
    exit 1
}
Write-Host 'no private pattern found (also read the files before publishing)' -ForegroundColor Green
exit 0
