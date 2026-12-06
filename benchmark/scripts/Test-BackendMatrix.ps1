<#
.SYNOPSIS
  Tests for the backend matrix's parsing, statistics and report (matrix-stats.ps1), and for
  Invoke-BackendMatrix.ps1's N/A path. Runs on Windows and Linux without any backend.
#>

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'matrix-stats.ps1')

$passed = 0
$failed = 0

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -eq $Expected) {
        $script:passed++
        Write-Host "PASS: $Message" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "FAIL: $Message" -ForegroundColor Red
        Write-Host "  Expected: '$Expected'"
        Write-Host "  Actual:   '$Actual'"
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if ($Condition) {
        $script:passed++
        Write-Host "PASS: $Message" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "FAIL: $Message" -ForegroundColor Red
    }
}

function Assert-Near {
    param($Actual, [double]$Expected, [string]$Message)
    Assert-True ($null -ne $Actual -and [math]::Abs([double]$Actual - $Expected) -lt 1e-9) "$Message (expected $Expected, got $Actual)"
}

Write-Host 'Running backend matrix tests...' -ForegroundColor Cyan

# --- statistics ------------------------------------------------------------------------------
$one_to_ten = 1..10 | ForEach-Object { [double]$_ }
$s = Get-SampleSummary $one_to_ten
Assert-Equal $s.n 10 'summary counts every value'
Assert-Near $s.median 5.5 'median of 1..10 interpolates between the middle values'
Assert-Near $s.p10 1.9 'p10 uses linear interpolation (R-7)'
Assert-Near $s.p90 9.1 'p90 uses linear interpolation (R-7)'
Assert-Near $s.p25 3.25 'p25 of 1..10'
Assert-Near $s.p75 7.75 'p75 of 1..10'
Assert-Near $s.iqr 4.5 'IQR is p75 - p25'
Assert-Near $s.min 1 'min'
Assert-Near $s.max 10 'max'
$unordered = Get-SampleSummary @('30', '10', '20')
Assert-Near $unordered.median 20 'values are sorted before the median is taken'
Assert-Near (Get-SampleSummary @('7')).p90 7 'a single value is every percentile'
Assert-Equal (Get-SampleSummary @()).n 0 'an empty input has n = 0'
Assert-Equal (Get-SampleSummary @('', $null, 'x')).median $null 'blank and non-numeric values are not counted as zero'
Assert-Near (Get-SampleSummary @('1.5', '2.5')).median 2 'numbers are parsed with the invariant culture'

# --- parsing ---------------------------------------------------------------------------------
Assert-Near (Get-MarkerValue -Text "noise`nWIPBENCH_INNER_MS=12.5`nmore" -Name 'WIPBENCH_INNER_MS') 12.5 'the inner-time marker is read from mixed output'
Assert-Near (Get-MarkerValue -Text "WIPBENCH_INNER_MS=1`r`nWIPBENCH_INNER_MS=2`r`n" -Name 'WIPBENCH_INNER_MS') 2 'the last marker wins, CRLF output included'
Assert-Equal (Get-MarkerValue -Text 'nothing here' -Name 'WIPBENCH_INNER_MS') $null 'a missing marker is $null, not 0'
Assert-Equal (Get-MarkerValue -Text 'XWIPBENCH_INNER_MS=5' -Name 'WIPBENCH_INNER_MS') $null 'a marker must start its line'

$wslEnglish = "WSL version: 2.9.1.0`nKernel version: 6.6.1.1-1`nWSLg version: 1.0.60`nWindows version: 10.0.20000.1000"
$parsed = ConvertFrom-KeyValueText $wslEnglish
Assert-Equal $parsed['WSL version'] '2.9.1.0' 'the WSL version line is parsed'
Assert-Equal $parsed['Kernel version'] '6.6.1.1-1' 'the kernel version line is parsed'
$parsedJa = ConvertFrom-KeyValueText "WSL バージョン: 2.9.1.0`nカーネル バージョン： 6.6.1.1-1"
Assert-Equal $parsedJa['WSL バージョン'] '2.9.1.0' 'localized labels are kept as printed'
Assert-Equal $parsedJa['カーネル バージョン'] '6.6.1.1-1' 'a full-width colon separates key and value too'

$power = ConvertFrom-PowerCfgText 'Power Scheme GUID: 381b4222-f694-41f0-9685-ff5bb260df2e  (Balanced)'
Assert-Equal $power.guid '381b4222-f694-41f0-9685-ff5bb260df2e' 'the power scheme GUID is parsed'
Assert-Equal $power.name 'Balanced' 'the power scheme name is parsed'
$powerJa = ConvertFrom-PowerCfgText '電源設定の GUID: 8C5E7FDA-E8BF-4A96-9A85-A6E23A8C635C  (高パフォーマンス)'
Assert-Equal $powerJa.guid '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' 'a localized label still yields the GUID, lower-cased'
Assert-Equal $powerJa.name '高パフォーマンス' 'a localized scheme name is kept'
Assert-Equal (ConvertFrom-PowerCfgText 'garbage').guid $null 'unparsable powercfg output is $null, not a guess'

Assert-True (Test-HelpListsOption -HelpText "  --no-cache   Do not use cache`n  -t, --tag" -Option '--no-cache') 'an option listed in --help is found'
Assert-True (-not (Test-HelpListsOption -HelpText '  --no-cache-filter stringArray' -Option '--no-cache')) 'a longer option sharing the prefix does not count'
Assert-True (-not (Test-HelpListsOption -HelpText '' -Option '--no-cache')) 'empty help lists nothing'

# --- Docker Desktop settings -----------------------------------------------------------------
Assert-Equal (Get-DockerDesktopEngine '{"wslEngineEnabled": true}').engine 'wsl2' 'wslEngineEnabled=true is the WSL 2 engine'
Assert-Equal (Get-DockerDesktopEngine '{"wslEngineEnabled": false}').engine 'hyperv' 'wslEngineEnabled=false is not WSL 2'
Assert-Equal (Get-DockerDesktopEngine '{"wslEngineEnabled": true, "useDockerVMM": true}').engine 'vmm' 'an enabled VMM setting wins'
Assert-Equal (Get-DockerDesktopEngine '{"useDockerVMM": false}').engine 'unknown' 'a disabled VMM setting alone decides nothing'
Assert-Equal (Get-DockerDesktopEngine $null).engine 'unknown' 'no settings file is unknown, not assumed'
Assert-Equal (Get-DockerDesktopEngine '{not json').engine 'unknown' 'an unreadable settings file is unknown'
$selected = Select-DockerDesktopSettings '{"wslEngineEnabled": true, "memoryMiB": 8192, "cpus": 8, "proxyHttp": "http://user:secret@proxy", "overrideProxyHttp": "x", "dataFolder": "C:\\Users\\someone\\data"}'
Assert-True ($selected.Contains('wslEngineEnabled') -and $selected.Contains('memoryMiB') -and $selected.Contains('cpus')) 'engine and resource settings are kept'
Assert-True (-not ($selected.Keys | Where-Object { $_ -match '(?i)proxy|folder' })) 'proxy and path settings are not copied'

# --- availability ----------------------------------------------------------------------------
$none = @{ wslc = $false; wip = $false; docker = $false; dockerDesktop = $false; settingsJson = $null }
Assert-Equal (Get-MatrixBackendStatus -Backend wslc -Facts $none) 'wslc was not found on PATH' 'wslc is N/A without wslc'
Assert-Equal (Get-MatrixBackendStatus -Backend wslc -Facts @{ wslc = $true }) $null 'wslc is available with wslc'
Assert-True ((Get-MatrixBackendStatus -Backend wip -Facts @{ wip = $true; wslc = $false }) -match 'wslc, which wip drives') 'wip needs wslc too'
Assert-True ((Get-MatrixBackendStatus -Backend docker-desktop-wsl2 -Facts $none) -match 'not installed') 'Docker Desktop backends are N/A without Docker Desktop'
$dd = @{ docker = $true; dockerDesktop = $true; settingsJson = '{"wslEngineEnabled": true}' }
Assert-Equal (Get-MatrixBackendStatus -Backend docker-desktop-wsl2 -Facts $dd) $null 'the WSL 2 backend is available when that engine is selected'
Assert-True ((Get-MatrixBackendStatus -Backend docker-desktop-vmm -Facts $dd) -match 'not set to the vmm engine \(detected: wsl2') 'the VMM backend is N/A while the WSL 2 engine is selected, with what was detected'
Assert-True ((Get-MatrixBackendStatus -Backend docker-desktop-vmm -Facts $dd) -notmatch '[A-Za-z]:\\') 'availability reasons carry no local path'

# --- .wslconfig ------------------------------------------------------------------------------
$wslconfig = Select-WslConfigSettings "[wsl2]`nmemory=16GB # half`nprocessors = 8`nkernel=C:\\Users\\someone\\kernel`nswapFile=C:\\temp\\swap.vhdx`n[experimental]`nsparseVhd=true`n# networkingMode=mirrored"
Assert-Equal $wslconfig['wsl2.memory'] '16GB' 'memory is kept, without its comment'
Assert-Equal $wslconfig['wsl2.processors'] '8' 'processors is kept'
Assert-Equal $wslconfig['experimental.sparseVhd'] 'true' 'settings keep their section'
Assert-True (-not ($wslconfig.Keys | Where-Object { $_ -match 'kernel|swapFile' })) 'path-valued settings are not recorded'
Assert-True (-not $wslconfig.Contains('experimental.networkingMode')) 'commented-out settings are not recorded'

# --- publishable output ----------------------------------------------------------------------
$private = 'C:\Users\Jane Doe\src\x.txt; \\wsl.localhost\Ubuntu\home\jane\w; /home/jane/src; /mnt/c/Users/jane; jane@example.org; aa:bb:cc:dd:ee:0f; 192.168.10.20; dial tcp 203.0.113.9:443; fe80::1a2b:3c4d; ' +
    '{"dir": "C:\\Users\\jane\\AppData"}; on WORKSTATION-7; as JANE'
$scan = Invoke-PublishableScan -Text $private -Identifiers @('workstation-7', 'jane')
foreach ($leak in @('Jane Doe', 'Doe', 'jane', 'example.org', 'aa:bb', '192.168', '203.0.113.9', 'fe80', 'WORKSTATION', 'AppData', 'Users')) {
    Assert-True ($scan.Text -notmatch [regex]::Escape($leak)) "sanitizing removes '$leak'"
}
Assert-True ($scan.Text -match '<path>' -and $scan.Text -match '<email>' -and $scan.Text -match '<mac>' -and $scan.Text -match '<ip>:443' -and $scan.Text -match '<redacted>') 'placeholders replace what was removed'
foreach ($kind in @('windows-path', 'unc-path', 'unix-path', 'email', 'mac', 'ipv4', 'ipv6', 'identifier')) {
    Assert-True ($scan.Findings.Contains($kind)) "the scan counts $kind"
}
$public = 'WSL 2.9.1.0; Windows 10.0.20000.1000; docker 27.3.1; 2026-01-02T03:04:05.678+09:00; 12:34:56; ruby:3.3-alpine@sha256:0123abcd; /work/runs/r1; /opt/wipbench/inner.mjs; 127.0.0.1:18080; 0.0.0.0; ::1; sha256:deadbeef; wip-bench-matrix; 95th percentile 1.2.3.4.5'
Assert-Equal (ConvertTo-PublishableText -Text $public -Identifiers @('nobody-here')) $public 'versions, timestamps, digests, container paths and loopback are kept'
Assert-Equal (ConvertTo-PublishableText -Text 'C:\Users\<user>\x and <repo-root>\b' ) '<path><user>\x and <repo-root>\b' 'already-placeholdered paths stay placeholders'
$findings = @(Find-PrivateText -Text "clean line`nC:\Users\jane\x`nalso clean`nhost jane-pc" -Identifiers @('jane-pc'))
Assert-Equal (($findings | ForEach-Object { $_.line }) -join ',') '2,4' 'the check reports the lines that still match'
Assert-True (-not ($findings | Where-Object { "$($_.kinds)" -match 'jane' })) 'the check reports kinds, never the matched value'

# --- raw rows and the report -----------------------------------------------------------------
$row = New-MatrixRow @{ backend = 'wslc'; scenario = 'git-grep'; metric = 'git-grep'; wall_ms = [double]1234.5678; note = "two`nlines" }
Assert-Equal (($row.PSObject.Properties.Name) -join ',') ($MatrixColumns -join ',') 'rows always have the columns in schema order'
Assert-Equal $row.wall_ms '1234.568' 'doubles are written with the invariant culture'
Assert-Equal $row.note 'two lines' 'newlines in a note are flattened'

function New-TestRow {
    param($Backend, $Metric, $Wall, $Inner = $null, $Status = 'ok', $Note = '', $Source = 'windows', $CacheState = 'warm', $Scenario = $Metric)
    New-MatrixRow @{ backend = $Backend; source = $Source; scenario = $Scenario; metric = $Metric; cache = $CacheState; status = $Status
        wall_ms = $Wall; inner_ms = $Inner; overhead_ms = $(if ($null -ne $Inner -and $null -ne $Wall) { $Wall - $Inner } else { $null }); note = $Note }
}
$rows = @(
    (New-TestRow 'wslc' 'git-grep' 100 40), (New-TestRow 'wslc' 'git-grep' 200 50), (New-TestRow 'wslc' 'git-grep' 300 60)
    (New-TestRow 'wslc' 'git-grep' 9999 -Status 'failed' -Note 'exit 1')
    (New-TestRow 'wip' 'git-grep' 150 40), (New-TestRow 'wip' 'git-grep' 250 50), (New-TestRow 'wip' 'git-grep' 350 60)
    (New-TestRow 'docker-desktop-wsl2' 'git-grep' $null -Status 'na' -Note 'Docker Desktop is not installed')
    (New-TestRow 'wslc' 'container-start' 80 -Scenario 'container-lifecycle' -CacheState 'cold')
)
# Through a real CSV file, as the report generator reads it.
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("wip-matrix-test-" + [guid]::NewGuid().ToString('n'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $csv = Join-Path $tmp 'runs.csv'
    $rows | Export-Csv -Path $csv -NoTypeInformation -Encoding utf8
    $read = @(Import-Csv $csv)
    $summary = @(Get-MatrixSummary $read)
    $wslcGrep = $summary | Where-Object { $_.backend -eq 'wslc' -and $_.metric -eq 'git-grep' }
    Assert-Equal $wslcGrep.ok 3 'only ok rows enter the statistics'
    Assert-Equal $wslcGrep.failed 1 'failed rows are counted'
    Assert-Near $wslcGrep.wall.median 200 'the failed 9999 ms run does not move the median'
    Assert-Near $wslcGrep.inner.median 50 'inner time has its own statistics'
    Assert-Near $wslcGrep.overhead.median 150 'overhead = wall - inner'
    $na = $summary | Where-Object { $_.backend -eq 'docker-desktop-wsl2' }
    Assert-Equal $na.ok 0 'an N/A cell has no samples'
    Assert-Equal $na.na 'Docker Desktop is not installed' 'an N/A cell keeps its reason'
    $overhead = @(Get-WipOverhead $summary)
    Assert-Equal $overhead.Count 1 'wip overhead is reported where wip and wslc both measured the cell'
    Assert-Near $overhead[0].differenceMs 50 'wip overhead is the difference of the medians'

    $samples = @(
        [pscustomobject]@{ config = 'wslc'; phase = 'baseline'; cpu_pct = '2'; mem_used_mb = '8000'; related_process_ws_mb = '10'; related_vm_ws_mb = '0' }
        [pscustomobject]@{ config = 'wslc'; phase = 'baseline'; cpu_pct = '4'; mem_used_mb = '8100'; related_process_ws_mb = '10'; related_vm_ws_mb = '0' }
        [pscustomobject]@{ config = 'wslc'; phase = 'backend_idle'; cpu_pct = '5'; mem_used_mb = '9050'; related_process_ws_mb = '50'; related_vm_ws_mb = '900' }
    )
    $resources = @(Get-ResourceSummary $samples)
    $idle = $resources | Where-Object { $_.phase -eq 'backend_idle' }
    Assert-Near $idle.memMbVsBaseline 1000 'memory change is measured against the baseline median'
    Assert-Near $idle.cpuPctVsBaseline 2 'CPU change is measured against the baseline median'
    Assert-Near $idle.vmWsMbMedian 900 'the VM working set is its own column'

    $markdown = ConvertTo-MatrixMarkdown -Rows $read -Samples $samples
    Assert-True ($markdown -match '\| docker-desktop-wsl2 \| windows \| warm \| N/A \|.*Docker Desktop is not installed') 'the report shows N/A with the reason'
    Assert-True ($markdown -match '\| wslc \| windows \| warm \| 3 \| 1 \| 200\.0 \|') 'the report row has n, failed and the median'
    Assert-True ($markdown -match '## wip CLI overhead') 'the report has the wip overhead table'
    Assert-True ($markdown -match '## Host CPU and memory') 'the report has the resource table'
    Assert-True ($markdown -match 'Cache: cold: backend restarted') 'the report states what cold and warm mean'

    # --- the entry point on a host without the backend -----------------------------------------
    if (Get-Command wslc -ErrorAction SilentlyContinue) {
        Write-Host 'SKIP: Invoke-BackendMatrix N/A path (wslc is installed here; this test must not run a real backend)' -ForegroundColor Yellow
    } else {
        $out = Join-Path $tmp 'na-run'
        & (Join-Path $PSScriptRoot 'Invoke-BackendMatrix.ps1') -Backend wslc -OutDir $out -Runs 2 *> $null
        $naRows = @(Import-Csv (Join-Path $out 'runs.csv'))
        Assert-True ($naRows.Count -gt 0) 'an unavailable backend still writes runs.csv'
        Assert-True (-not ($naRows | Where-Object { $_.status -ne 'na' })) 'an unavailable backend records only N/A rows, never a substitute'
        Assert-True (-not ($naRows | Where-Object { $_.note -notmatch 'wslc was not found' })) 'every N/A row gives the reason'
        $cells = @($naRows | Where-Object { $_.scenario -eq 'git-grep' } | ForEach-Object { "$($_.source)/$($_.cache)" })
        Assert-Equal (($cells | Sort-Object) -join ',') 'windows/cold,windows/warm,wsl/cold,wsl/warm' 'both sources and both cache states are marked N/A'
        Assert-Equal @($naRows | Where-Object { $_.scenario -eq 'container-lifecycle' }).Count 12 'container-lifecycle marks its three metrics in every cell'
        Assert-True (Test-Path (Join-Path $out 'environment.json')) 'the environment is captured even when nothing is measured'
        Assert-True ((Get-Content (Join-Path $out 'report.md') -Raw) -match 'N/A') 'the report is generated for an N/A run'

        # Nothing private in an N/A run's files: no local path, address or identifier.
        $leaks = 0
        foreach ($file in (Get-ChildItem -Path $out -File)) { $leaks += @(Find-PrivateText -Text (Get-Content $file.FullName -Raw) -Identifiers (Get-LocalIdentifiers)).Count }
        Assert-Equal $leaks 0 'an N/A run writes nothing private'
        $environment = Get-Content (Join-Path $out 'environment.json') -Raw | ConvertFrom-Json
        Assert-True ($environment.harness.windowsSourceDir -like 'default*' -and $environment.wslc.found -eq $false) 'locations are recorded as categories and CLIs as found or not, not as paths'
        Assert-True ($environment.PSObject.Properties.Name -contains 'isolation') 'whether the other backend was running is recorded'

        $combined = Join-Path $tmp 'combined.md'
        & (Join-Path $PSScriptRoot 'New-MatrixReport.ps1') -ResultDir $out -OutFile $combined *> $null
        Assert-True (Test-Path $combined) 'New-MatrixReport.ps1 writes the combined report'
        Assert-True (Test-Path (Join-Path $tmp 'summary.json')) 'New-MatrixReport.ps1 writes summary.json'
    }

    # --- the separate sanitize step ------------------------------------------------------------
    $dirty = Join-Path $tmp 'dirty'
    New-Item -ItemType Directory -Path $dirty | Out-Null
    Set-Content -Path (Join-Path $dirty 'runs.csv') -Value "note`n""exit 1: open /home/jane/x failed""" -Encoding utf8
    Set-Content -Path (Join-Path $dirty 'notes.md') -Value 'measured on jane-laptop, 10.0.0.7' -Encoding utf8
    Set-Content -Path (Join-Path $dirty 'raw.bin') -Value '/home/jane' -Encoding utf8
    $protect = Join-Path $PSScriptRoot 'Protect-MatrixResults.ps1'
    & $protect -ResultDir $dirty -Check -Identifiers @('jane-laptop') *> $null
    Assert-Equal $LASTEXITCODE 1 'the check fails on a directory with private values'
    Assert-True ((Get-Content (Join-Path $dirty 'runs.csv') -Raw) -match '/home/jane') 'the check changes nothing'
    & $protect -ResultDir $dirty -Identifiers @('jane-laptop') *> $null
    Assert-Equal $LASTEXITCODE 0 'sanitizing leaves nothing for the check to find'
    $csvAfter = Get-Content (Join-Path $dirty 'runs.csv') -Raw
    Assert-True ($csvAfter -notmatch 'jane' -and $csvAfter -match 'exit 1: open <path> failed') 'sanitizing replaces only the private part'
    Assert-True ((Get-Content (Join-Path $dirty 'notes.md') -Raw) -match '^measured on <redacted>, <ip>') 'identifiers and addresses are replaced'
    Assert-True ((Get-Content (Join-Path $dirty 'raw.bin') -Raw) -match '/home/jane') 'files that are not text results are left alone'

    # --- the prerequisite check -----------------------------------------------------------------
    $prereqJson = & (Join-Path $PSScriptRoot 'Test-MatrixPrerequisites.ps1') -Json -SkipNetwork 2> $null
    Assert-Equal $LASTEXITCODE 0 'the prerequisite check exits 0 whatever it finds'
    $prereq = @(($prereqJson -join "`n") | ConvertFrom-Json)
    foreach ($backend in $MatrixBackends) {
        $entry = $prereq | Where-Object { $_.check -eq "backend $backend" }
        Assert-True ($entry -and $entry.status -in @('available', 'n/a')) "the prerequisite check reports backend $backend"
    }
    Assert-True (@($prereq | Where-Object { $_.status -eq 'n/a' -and -not $_.detail }).Count -eq 0) 'every N/A in the prerequisite check has a reason'
    Assert-True (@($prereq | Where-Object { $_.check -like 'network*' }).Count -eq 0) '-SkipNetwork makes no registry request'
} finally {
    Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --- script validation (what CI can check without a backend) ---------------------------------
foreach ($script in (Get-ChildItem -Path $PSScriptRoot -Filter '*.ps1')) {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($script.FullName, [ref]$null, [ref]$errors) | Out-Null
    Assert-Equal @($errors).Count 0 "$($script.Name) parses"
}
if (Get-Command node -ErrorAction SilentlyContinue) {
    foreach ($module in (Get-ChildItem -Path (Join-Path $PSScriptRoot '..') -Recurse -Include '*.mjs', '*.js' | Where-Object { $_.FullName -notmatch '[\\/]results[\\/]' })) {
        node --check $module.FullName 2>&1 | Out-Null
        Assert-Equal $LASTEXITCODE 0 "$($module.Name) passes node --check"
    }
} else {
    Write-Host 'SKIP: node --check (node is not installed)' -ForegroundColor Yellow
}

Write-Host "Results: $passed Passed, $failed Failed" -ForegroundColor $(if ($failed -eq 0) { 'Green' } else { 'Red' })
if ($failed -gt 0) {
    exit 1
}
exit 0
