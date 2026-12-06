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

# Every enumeration, read and write is checked: a file that cannot be processed makes the
# check incomplete, and an incomplete check never reports the results as clean.
$unprocessed = New-Object System.Collections.Generic.List[string]
$files = New-Object System.Collections.Generic.List[object]
foreach ($dir in $ResultDir) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { $unprocessed.Add("${dir}: not a directory"); continue }
    $listErrors = $null
    $listed = @(Get-ChildItem -LiteralPath $dir -File -Recurse -ErrorAction SilentlyContinue -ErrorVariable listErrors)
    foreach ($e in @($listErrors)) { $unprocessed.Add("$($e.TargetObject): could not be listed: $($e.Exception.Message)") }
    foreach ($file in ($listed | Where-Object { $_.Extension -in $extensions })) { $files.Add($file) }
}

function Read-ResultFile {
    param($File)
    try { return [System.IO.File]::ReadAllText($File.FullName) }
    catch { $unprocessed.Add("$($File.FullName): could not be read: $($_.Exception.Message)"); return $null }
}

$changed = 0
if (-not $Check) {
    foreach ($file in $files) {
        $text = Read-ResultFile $file
        if ($null -eq $text) { continue }
        # JSON through its string values only, so keys and literals stay valid.
        $clean = if ($file.Extension -eq '.json') { ConvertTo-PublishableJson -Json $text -Identifiers $Identifiers } else { ConvertTo-PublishableText -Text (Get-SanitizedPath $text) -Identifiers $Identifiers }
        if ($clean -ne $text) {
            # UTF-8 without a byte order mark, like the harness writes.
            try {
                [System.IO.File]::WriteAllText($file.FullName, $clean, (New-Object System.Text.UTF8Encoding($false)))
                $changed++
            } catch { $unprocessed.Add("$($file.FullName): could not be rewritten: $($_.Exception.Message)") }
        }
    }
    Write-Host "sanitized: $changed of $($files.Count) file(s) changed"
}

$found = 0
foreach ($file in $files) {
    $text = Read-ResultFile $file
    if ($null -eq $text) { continue }
    foreach ($hit in @(Find-PrivateContent -Text $text -IsJson ($file.Extension -eq '.json') -Identifiers $Identifiers)) {
        $found++
        Write-Host "still private: $($file.Name) line $($hit.line): $($hit.kinds)"
    }
}
$failed = $false
if ($unprocessed.Count -gt 0) {
    foreach ($item in ($unprocessed | Select-Object -Unique)) { Write-Host "not processed: $(Get-SanitizedPath $item)" -ForegroundColor Red }
    Write-Host 'the check is incomplete: fix the files above and run it again' -ForegroundColor Red
    $failed = $true
}
if ($found -gt 0) {
    Write-Host "$found line(s) still match a private pattern" -ForegroundColor Red
    $failed = $true
}
if ($failed) { exit 1 }
Write-Host 'no private pattern found (also read the files before publishing)' -ForegroundColor Green
exit 0
