<#
.SYNOPSIS
  Builds one markdown report from the raw results of one or more backend-matrix runs.

.DESCRIPTION
  Reads runs.csv, samples.csv and environment.json from each -ResultDir (one directory per
  Invoke-BackendMatrix.ps1 run, typically one per backend), and writes markdown tables:
  median, p10, p90, IQR, min and max per backend, source location and cache state, the wip
  CLI overhead against wslc, and host CPU and memory per phase. N/A cells keep their reason.
  Also writes summary.json beside the report with the same statistics.

  Only what the raw files contain is reported; nothing is estimated. Add the method, findings
  and limitations by hand from benchmark/matrix/REPORT-TEMPLATE.md.

.EXAMPLE
  .\benchmark\scripts\New-MatrixReport.ps1 -ResultDir .\benchmark\results\matrix-20261206\wslc, .\benchmark\results\matrix-20261206\wip -OutFile .\benchmark\results\matrix-20261206\report.md
#>
param(
    [Parameter(Mandatory = $true)][string[]]$ResultDir,
    [Parameter(Mandatory = $true)][string]$OutFile
)

. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'matrix-stats.ps1')

$rows = New-Object System.Collections.Generic.List[object]
$samples = New-Object System.Collections.Generic.List[object]
$environments = New-Object System.Collections.Generic.List[object]
foreach ($dir in $ResultDir) {
    $runs = Join-Path $dir 'runs.csv'
    if (-not (Test-Path $runs)) { throw "$runs not found: not a backend-matrix result directory" }
    foreach ($row in (Import-Csv $runs)) { $rows.Add($row) }
    $samplesPath = Join-Path $dir 'samples.csv'
    if (Test-Path $samplesPath) { foreach ($sample in (Import-Csv $samplesPath)) { $samples.Add($sample) } }
    $environmentPath = Join-Path $dir 'environment.json'
    if (Test-Path $environmentPath) { $environments.Add((Get-Content $environmentPath -Raw | ConvertFrom-Json)) }
}

$markdown = ConvertTo-MatrixMarkdown -Rows $rows.ToArray() -Samples $samples.ToArray() -Environments $environments.ToArray()
$markdown | Out-File -FilePath $OutFile -Encoding utf8

$summary = [ordered]@{
    generatedAt = (Get-Date).ToString('o')
    runs        = @(Get-MatrixSummary $rows.ToArray())
    wipOverhead = @(Get-WipOverhead @(Get-MatrixSummary $rows.ToArray()))
    resources   = @(Get-ResourceSummary $samples.ToArray())
}
$summaryPath = Join-Path (Split-Path -Parent (Resolve-Path $OutFile)) 'summary.json'
(Get-SanitizedPath ($summary | ConvertTo-Json -Depth 8)) | Out-File -FilePath $summaryPath -Encoding utf8
Write-Host "report written to $OutFile; statistics in $summaryPath"
