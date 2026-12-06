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
# `0 -eq ''` is true in PowerShell; a successful exit code must still be written as 0.
Assert-Equal (New-MatrixRow @{ exit_code = 0 }).exit_code '0' 'exit code 0 is written as 0, not as an empty cell'
Assert-Equal (New-MatrixRow @{ exit_code = [double]0 }).wall_ms '' 'an absent value stays empty'
Assert-Equal (New-MatrixRow @{ wall_ms = [double]0; exit_code = 1 }).wall_ms '0' 'a zero time is written as 0'
Assert-Equal (New-MatrixRow @{ exit_code = '' }).exit_code '' 'an empty string stays empty'
$csvZero = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-zero-' + [guid]::NewGuid().ToString('n') + '.csv')
New-MatrixRow @{ status = 'ok'; exit_code = 0 } | Export-Csv -Path $csvZero -NoTypeInformation -Encoding utf8
Assert-Equal (Import-Csv $csvZero).exit_code '0' 'exit code 0 survives the CSV round trip'
Remove-Item $csvZero -Force

# --- concurrent wall time --------------------------------------------------------------------
Assert-Near (Get-SpanMs -Starts @(1000, 1200, 1100) -Ends @(5000, 4000, 6000) -UnitsPerMs 10 -Expected 3) 500 'concurrent wall time runs from the first start to the last end'
Assert-Equal (Get-SpanMs -Starts @(1000, 1200) -Ends @(5000, 4000) -UnitsPerMs 1 -Expected 3) $null 'a call without timestamps makes the wall time unknown, not shorter'
Assert-Equal (Get-SpanMs -Starts @() -Ends @() -UnitsPerMs 1 -Expected 2) $null 'no timestamps, no wall time'
# Parenthesised: in an array, the comma binds before +, so `1.7e18, 1.7e18 + 5e6` would be
# `(1.7e18, 1.7e18) + 5e6`.
Assert-Near (Get-SpanMs -Starts @(1.7e18, (1.7e18 + 5e6)) -Ends @((1.7e18 + 2e9), (1.7e18 + 3e9)) -UnitsPerMs 1e6 -Expected 2) 3000 'nanosecond timestamps from date +%s%N keep millisecond precision'

# --- container lists -------------------------------------------------------------------------
Assert-True (Test-MatrixContainerListed -Text '[{"Name":"wip-bench-matrix","State":"running"}]' -Name 'wip-bench-matrix') 'a wslc list names the container'
Assert-True (Test-MatrixContainerListed -Text '[{"Names":["/wip-bench-matrix"],"State":{"Status":"exited"}}]' -Name 'wip-bench-matrix') 'Names as an array, with a leading slash, and a stopped container count'
Assert-True (Test-MatrixContainerListed -Text "{""Names"":""other""}`n{""Names"":""x,wip-bench-matrix"",""State"":""exited""}" -Name 'wip-bench-matrix') 'docker ps one-object-per-line output is read'
Assert-True (-not (Test-MatrixContainerListed -Text '[{"Name":"wip-bench-matrix-2"},{"Name":"wip-bench"}]' -Name 'wip-bench-matrix')) 'only the exact name matches'
Assert-True (-not (Test-MatrixContainerListed -Text '[{"Name":"wip-bench-matrix","State":"deleted"}]' -Name 'wip-bench-matrix')) 'a deleted tombstone is not a container'
Assert-True (-not (Test-MatrixContainerListed -Text '' -Name 'wip-bench-matrix')) 'an empty list has no container'
Assert-True (-not (Test-MatrixContainerListed -Text '[]' -Name 'wip-bench-matrix')) 'an empty JSON list has no container'
$threw = $false
try { Test-MatrixContainerListed -Text 'CONTAINER ID   NAME' -Name 'wip-bench-matrix' | Out-Null } catch { $threw = $true }
Assert-True $threw 'output that is not a container list is an error, not "no container"'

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
    Assert-True ($markdown -match '## wip minus wslc') 'the report has the wip minus wslc table'
    Assert-True ($markdown -match 'not only process start-up') 'the wip minus wslc table does not claim to be CLI start-up alone'
    Assert-True ($markdown -notmatch 'all backends stopped') 'the baseline is not described as all backends stopped'
    Assert-True ($markdown -match '## Host CPU and memory') 'the report has the resource table'
    Assert-True ($markdown -match 'the measured backend stopped') 'the baseline is described as the measured backend stopped'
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
        Assert-True ($environment.PSObject.Properties.Name -notcontains 'dockerDesktop' -and $environment.PSObject.Properties.Name -contains 'wslc') 'a wslc run records wslc, not Docker Desktop settings'
        $runsBefore = Get-Content (Join-Path $out 'runs.csv') -Raw
        $threw = $false
        try { & (Join-Path $PSScriptRoot 'Invoke-BackendMatrix.ps1') -Backend wslc -OutDir $out -Runs 1 -Scenarios git-grep *> $null } catch { $threw = $_.Exception.Message -match 'already holds results' }
        Assert-True $threw 'a run into a directory that holds results is refused'
        Assert-Equal (Get-Content (Join-Path $out 'runs.csv') -Raw) $runsBefore 'the earlier results are left unchanged'
        if (Test-Path 'C:\Program Files\Docker\Docker\Docker Desktop.exe') {
            Write-Host 'SKIP: Docker Desktop N/A run (Docker Desktop is installed here)' -ForegroundColor Yellow
        } else {
            $dockerOut = Join-Path $tmp 'na-docker'
            & (Join-Path $PSScriptRoot 'Invoke-BackendMatrix.ps1') -Backend docker-desktop-wsl2 -OutDir $dockerOut -Runs 1 -Scenarios git-grep *> $null
            $dockerEnvironment = Get-Content (Join-Path $dockerOut 'environment.json') -Raw | ConvertFrom-Json
            $names = @($dockerEnvironment.PSObject.Properties.Name)
            Assert-True ($names -contains 'dockerDesktop' -and $names -notcontains 'wslc' -and $names -notcontains 'wip') 'a Docker Desktop run records Docker Desktop, not wslc or wip'
            $settingsPresent = $env:APPDATA -and ((Test-Path (Join-Path $env:APPDATA 'Docker\settings-store.json')) -or (Test-Path (Join-Path $env:APPDATA 'Docker\settings.json')))
            if (-not $settingsPresent) {
                Assert-Equal $dockerEnvironment.dockerDesktop.settingsFile 'not found' 'an absent settings file is recorded as not found'
                Assert-Equal $dockerEnvironment.dockerDesktop.engine.evidence 'Docker Desktop settings file not found' 'the engine evidence says the settings file was not found, not that it is invalid'
            }
        }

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

    # --- concurrent-test-run: the real function, with pwsh standing in for the backend CLI -----
    # Loaded from the harness's own AST, so the test exercises the job start-up, the release
    # and the timing that the benchmark uses, without a backend.
    $harnessAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-BackendMatrix.ps1'), [ref]$null, [ref]$null)
    $concurrentAst = $harnessAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ConcurrentRun' }, $true)
    . ([scriptblock]::Create($concurrentAst.Extent.Text.Replace('$PSScriptRoot', "'$($PSScriptRoot.Replace("'", "''"))'")))
    foreach ($helperName in @('Get-Tail', 'Format-CallFailure')) {
        . ([scriptblock]::Create($harnessAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $helperName }, $true).Extent.Text))
    }
    $script:concurrentResult = $null
    function Add-CallRow { param($SourceName, $Scenario, $Metric, $CacheState, $RunNumber, $Result, $ExpectInner, $Note) $script:concurrentResult = $Result }
    function Get-RunArguments { param([string[]]$Command) @('-NoProfile', '-NonInteractive', '-Command', "Start-Sleep -Milliseconds 300; 'WIPBENCH_INNER_MS=300'") }
    $Concurrency = 3
    $WindowsSourceDir = $tmp
    $script:wslSourceAbs = $null
    $WslDistro = 'none'
    $cliName = (Get-Process -Id $PID).Path
    $wslCliName = 'none'
    $outer = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-ConcurrentRun -SourceName 'windows' -RunNumber 1
    $outer.Stop()
    Assert-Equal $script:concurrentResult.ExitCode 0 'concurrent calls released together all succeed'
    Assert-True ($null -ne $script:concurrentResult.WallMs -and $script:concurrentResult.WallMs -ge 300) 'the concurrent wall time covers the calls'
    Assert-True ($script:concurrentResult.WallMs -lt $outer.Elapsed.TotalMilliseconds) 'the concurrent wall time leaves out job start-up'
    Assert-Equal (Get-MarkerValue -Text $script:concurrentResult.StdOut -Name 'WIPBENCH_INNER_MS') ([double]300) 'inner_ms is the slowest call''s own time'
    Assert-Equal @(Get-ChildItem -Path ([System.IO.Path]::GetTempPath()) -Filter 'wipbench-sync-*' -Directory -ErrorAction SilentlyContinue).Count 0 'the release directory is removed'
} finally {
    Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --- WSL commands: built literal, evaluated by bash inside the distro --------------------------
$wslArgs = Get-WslArgumentList -Distro 'Ubuntu' -BashCommand 'x'
Assert-True ($wslArgs -contains '--exec' -and $wslArgs -notcontains '--') 'the launcher starts bash directly (--exec), not through the default shell (--)'
$timed = New-WslTimedCommand -Dir '/w d' -Cli 'wslc.exe' -Arguments @('run', "it's")
foreach ($literal in @('s=$(date +%s%N)', 'e=$(date +%s%N)', 'WIPBENCH_ORIGIN_NS=$((e-s))', 'exit $rc')) {
    Assert-True ($timed.Contains($literal)) "the timed command keeps '$literal' literal for bash"
}
Assert-True ($timed.StartsWith("cd '/w d' || { echo 'cannot enter the source directory' >&2; exit 97; }; s=") -and $timed.Contains("wslc.exe 'run' 'it'\''s'")) 'the directory and arguments are single-quoted for bash'
$span = New-WslSpanCommand -Dir '/w' -Cli 'docker' -Arguments @('run')
Assert-True ($span.Contains('WIPBENCH_START_NS=$s') -and $span.Contains('WIPBENCH_END_NS=$e')) 'the span command keeps its timestamps literal'
$readyCmd = New-WslReadyCommand -Dir '/w' -Cli 'wslc.exe' -StartArguments @('run', '-d') -ReadyArguments @('exec', 'c', 'true') -TimeoutSec 1.5
Assert-True ($readyCmd.Contains('WIPBENCH_READY_NS=$((r-s))') -and $readyCmd.Contains('$(($(date +%s%N)-s)) -ge 1500000000')) 'the ready command keeps its loop literal, with the timeout in nanoseconds'
if ($IsLinux -and (Get-Command bash -ErrorAction SilentlyContinue)) {
    $bashPath = (Get-Command bash).Source
    $wd = [System.IO.Path]::GetTempPath()
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslTimedCommand -Dir $wd -Cli 'sleep' -Arguments @('0.2')))
    $ns = Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_ORIGIN_NS'
    Assert-True ($r.ExitCode -eq 0 -and $ns -ge 150e6 -and $ns -lt 5e9) "run by bash, the timed command measures the call (got $ns ns for sleep 0.2)"
    # The defect this fixes: an outer shell (what the launcher's -- uses) expands the
    # variables before bash runs, and the time comes out as 0.
    $outerScript = Join-Path $wd ('wipbench-outer-' + [guid]::NewGuid().ToString('n') + '.sh')
    [System.IO.File]::WriteAllText($outerScript, 'bash -lc "' + (New-WslTimedCommand -Dir $wd -Cli 'sleep' -Arguments @('0.2')) + '"' + "`n")
    $outer = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @($outerScript)
    Remove-Item $outerScript -Force
    Assert-Equal (Get-MarkerValue -Text $outer.StdOut -Name 'WIPBENCH_ORIGIN_NS') ([double]0) 'through an outer shell the same command would report 0 (the old defect)'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslSpanCommand -Dir $wd -Cli 'sleep' -Arguments @('0.1')))
    $spanMs = Get-SpanMs -Starts @(Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_START_NS') -Ends @(Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_END_NS') -UnitsPerMs 1e6 -Expected 1
    Assert-True ($spanMs -ge 80 -and $spanMs -lt 5000) "run by bash, the span command reports its start and end (got $spanMs ms)"
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslReadyCommand -Dir $wd -Cli 'sh' -StartArguments @('-c', 'exit 0') -ReadyArguments @('-c', 'exit 0') -TimeoutSec 5))
    Assert-True ($r.ExitCode -eq 0 -and (Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_READY_NS') -gt 0) 'run by bash, the ready command reports when the first probe succeeded'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslReadyCommand -Dir $wd -Cli 'sh' -StartArguments @('-c', 'exit 0') -ReadyArguments @('-c', 'exit 1') -TimeoutSec 0.3))
    Assert-True ($r.ExitCode -eq 0 -and $null -eq (Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_READY_NS') -and $r.ElapsedMs -lt 5000) 'a probe that never succeeds stops at the timeout without a ready time'
} else {
    Write-Host 'SKIP: running the WSL commands with bash (Linux only)' -ForegroundColor Yellow
}

# --- call failures, sessions, paths, environment sections, images ------------------------------
Assert-Equal (Get-CallFailure -Result ([pscustomobject]@{ ExitCode = 0; WallMs = 5; StdOut = '' }) -ExpectInner $false) $null 'a call that exited 0 with a time succeeded'
Assert-Equal (Get-CallFailure -Result ([pscustomobject]@{ ExitCode = 2; WallMs = 5; StdOut = '' }) -ExpectInner $false) 'exit 2' 'a non-zero exit is a failure'
Assert-Equal (Get-CallFailure -Result ([pscustomobject]@{ ExitCode = 0; WallMs = $null; StdOut = '' }) -ExpectInner $false) 'no wall time' 'a call without a time is a failure'
Assert-Equal (Get-CallFailure -Result ([pscustomobject]@{ ExitCode = 0; WallMs = 5; StdOut = 'x' }) -ExpectInner $true) 'no WIPBENCH_INNER_MS from the workload' 'a workload without its own time is a failure'
Assert-True (Test-WslcSessionRunning $null) 'an unreadable WSLC session count counts as running, so it is never terminated'
Assert-True (-not (Test-WslcSessionRunning 0)) 'no session is not running'
Assert-True (Test-WslcSessionRunning 2) 'sessions are running'
$here = (Get-Location).Path
Push-Location ([System.IO.Path]::GetTempPath())
try {
    $base = (Get-Location).Path
    Assert-Equal (Resolve-MatrixPath 'rel-dir') (Join-Path $base 'rel-dir') 'a relative source directory is resolved against the current location'
    Assert-True ([System.IO.Path]::IsPathRooted((Resolve-MatrixPath 'a/b'))) 'the resolved path is absolute'
    Assert-Equal (Resolve-MatrixPath $here) $here 'an absolute path stays as it is'
} finally { Pop-Location }
Assert-Equal ((Get-MatrixEnvironmentSections 'wslc') -join ',') 'wslc' 'wslc records wslc only'
Assert-Equal ((Get-MatrixEnvironmentSections 'wip') -join ',') 'wslc,wip' 'wip records wip and the wslc it drives'
Assert-Equal ((Get-MatrixEnvironmentSections 'docker-desktop-vmm') -join ',') 'dockerDesktop' 'Docker Desktop backends record Docker Desktop only'
$imageId = 'sha256:' + ('ab' * 32)
Assert-Equal (Get-ImageIdFromInspect "$imageId`n") $imageId 'docker image inspect prints the bare ID'
Assert-Equal (Get-ImageIdFromInspect ('[{"Id":"' + $imageId + '","RepoTags":["wip-bench-toolbox:latest"]}]')) $imageId 'wslc inspect --format json gives the ID in a one-record array'
Assert-Equal (Get-ImageIdFromInspect ('[{"ID":"' + ('ab' * 32) + '"}]')) $imageId 'an ID without its algorithm is read as sha256'
foreach ($bad in @('wip-bench-toolbox:latest', '[]', ('[{"Id":"' + $imageId + '"},{"Id":"' + $imageId + '"}]'), '[{"Name":"x"}]')) {
    $threw = $false
    try { Get-ImageIdFromInspect $bad | Out-Null } catch { $threw = $true }
    Assert-True $threw "no image ID is read from '$bad', so the run never falls back to a tag"
}
$template = Get-Content -Path (Join-Path $PSScriptRoot '..\matrix\wip.yml') -Raw
$generated = New-MatrixWipYml -Template $template -ToolboxImage $imageId -BuildImage 'my-build:1'
Assert-True ($generated -match ('(?m)^\s+image: "' + [regex]::Escape($imageId) + '"\r?$')) 'wip.yml names the same image ID as the other backends'
Assert-True ($generated -match '(?m)^\s+tag: "my-build:1"\r?$') 'wip.yml builds to the -BuildImage tag'
$changed = @(Compare-Object ($template -split "\r?\n") ($generated -split "\r?\n") | Where-Object { $_.SideIndicator -eq '=>' })
Assert-Equal $changed.Count 2 'nothing else in wip.yml changes'
$threw = $false
try { New-MatrixWipYml -Template $template -ToolboxImage 'bad image" x' -BuildImage 'b' | Out-Null } catch { $threw = $true }
Assert-True $threw 'a value that is not an image reference is refused'

# --- harness functions with stubbed backend calls ----------------------------------------------
function Get-HarnessFunction {
    param([string]$Name)
    $fn = $script:matrixHarnessAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true)
    if (-not $fn) { throw "Invoke-BackendMatrix.ps1 has no function $Name" }
    return [scriptblock]::Create($fn.Extent.Text)
}
$script:matrixHarnessAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-BackendMatrix.ps1'), [ref]$null, [ref]$null)
foreach ($name in @('Get-Tail', 'Format-CallFailure', 'Add-CallRow', 'Get-ScenarioMetrics', 'Invoke-ScenarioRun', 'Invoke-MatrixCombination', 'Invoke-LifecycleRun', 'Get-LifecycleArguments')) { . (Get-HarnessFunction $name) }
$script:rows = New-Object System.Collections.Generic.List[object]
$script:naRows = New-Object System.Collections.Generic.List[object]
function Add-MatrixRow { param([hashtable]$Values) $script:rows.Add($Values) }
function Add-NaRows { param($Scenario, $SourceName, $Reason, $Caches) $script:naRows.Add(@{ scenario = $Scenario; source = $SourceName; reason = $Reason; caches = $Caches }) }
function Write-Log { param($Message) }
function Remove-MatrixContainer { param($Why) }
$Backend = 'wip'; $cliName = 'wip'; $containerName = 'wip-bench-matrix'; $ReadyTimeoutSec = 5; $Runs = 2; $Warmups = 1
$script:SeedFailures = @{}

# Item: a failed warm-up is that combination's N/A, and the call returns normally.
$script:calls = New-Object System.Collections.Generic.List[int]
function Invoke-BackendCall { param($SourceName, $Arguments) $script:calls.Add(1); [pscustomobject]@{ ExitCode = 7; WallMs = 3; OriginLaunchMs = $null; StdOut = ''; StdErr = 'boom' } }
Assert-Equal (Invoke-ScenarioRun -Scenario 'cli-startup' -SourceName 'windows' -CacheState 'n/a' -RunNumber 0 -Record $false) 'exit 7: boom' 'a warm-up reports why it failed and records nothing'
Assert-Equal $script:rows.Count 0 'a warm-up writes no row'
Invoke-MatrixCombination -Scenario 'cli-startup' -SourceName 'windows' -CacheState 'warm'
Assert-Equal $script:naRows.Count 1 'a failed warm-up marks the combination N/A'
Assert-True ($script:naRows[0].reason -match '^warm-up 1 of 1 failed.*exit 7: boom' -and ($script:naRows[0].caches -join ',') -eq 'warm') 'the N/A row names the warm-up, its reason and only that cache state'
Assert-Equal $script:rows.Count 0 'nothing is timed after a failed warm-up'
function Invoke-BackendCall { param($SourceName, $Arguments) throw 'the launcher crashed' }
$script:naRows.Clear()
Invoke-MatrixCombination -Scenario 'cli-startup' -SourceName 'wsl' -CacheState 'warm'
Assert-True ($script:naRows.Count -eq 1 -and $script:naRows[0].reason -match 'harness error: the launcher crashed') 'a warm-up that throws is N/A too, and does not stop the matrix'
function Invoke-BackendCall { param($SourceName, $Arguments) [pscustomobject]@{ ExitCode = 0; WallMs = 3; OriginLaunchMs = $null; StdOut = ''; StdErr = '' } }
$script:naRows.Clear()
Invoke-MatrixCombination -Scenario 'cli-startup' -SourceName 'windows' -CacheState 'warm'
Assert-True ($script:naRows.Count -eq 0 -and $script:rows.Count -eq $Runs -and @($script:rows | Where-Object { $_.status -eq 'ok' }).Count -eq $Runs) 'after a good warm-up every run is timed'

# Item: wip down exits 0 whether or not it removed the container.
$script:rows.Clear()
function Test-MatrixContainerPresent { param($Why) $true }
$failure = Invoke-LifecycleRun -SourceName 'windows' -CacheState 'warm' -RunNumber 1 -InfraStartMs $null
$removeRow = $script:rows | Where-Object { $_.metric -eq 'container-remove' }
Assert-True ($removeRow.status -eq 'failed' -and $removeRow.note -match 'container still exists' -and $removeRow.exit_code -eq 0) 'container-remove fails when the container is still there after an exit code 0'
Assert-True ($failure -match 'container still exists') 'the lifecycle run reports the leftover container'
$script:rows.Clear()
function Test-MatrixContainerPresent { param($Why) $false }
$failure = Invoke-LifecycleRun -SourceName 'windows' -CacheState 'warm' -RunNumber 1 -InfraStartMs $null
Assert-True ($null -eq $failure -and @($script:rows | Where-Object { $_.status -eq 'ok' }).Count -eq 3) 'container-remove is ok once the container is gone'

# --- review findings: process deadlines, guards, JSON, ownership, engines ---------------------
$self = (Get-Process -Id $PID).Path
$r = Invoke-TimedProcess -FilePath $self -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 20') -TimeoutSec 1
Assert-True ($r.TimedOut -and $r.ExitCode -eq -1 -and $r.ElapsedMs -lt 15000) "a child that outlives its deadline is killed and reported as timed out (after $([int]$r.ElapsedMs) ms)"
$r = Invoke-TimedProcess -FilePath $self -ArgumentList @('-NoProfile', '-NonInteractive', '-Command', "'out'; exit 3") -TimeoutSec 60
Assert-True (-not $r.TimedOut -and $r.ExitCode -eq 3 -and $r.StdOut -match 'out') 'a child that finishes in time keeps its exit code and output'
$script:probeTimeouts = New-Object System.Collections.Generic.List[double]
function Invoke-TimedWsl { param($Distro, $BashCommand, $TimeoutSec) $script:probeTimeouts.Add($TimeoutSec); [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
$waited = Wait-WslDockerReady -Distro 'x' -TimeoutSec 1.5
Assert-True (-not $waited.Ready -and $script:probeTimeouts.Count -ge 2) 'prompt probe failures are retried until the time is up'
Assert-True (@($script:probeTimeouts | Where-Object { $_ -le 0 -or $_ -gt 1.5 }).Count -eq 0) 'each docker info probe is bounded by the time left'
. (Join-Path $PSScriptRoot 'common.ps1')

if ($IsLinux -and (Get-Command bash -ErrorAction SilentlyContinue)) {
    $bashPath = (Get-Command bash).Source
    $probeFile = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-cd-' + [guid]::NewGuid().ToString('n'))
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslTimedCommand -Dir '/nonexistent-wipbench-dir' -Cli 'touch' -Arguments @($probeFile)))
    Assert-True ($r.ExitCode -eq 97 -and $null -eq (Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_ORIGIN_NS') -and -not (Test-Path $probeFile)) 'a missing source directory stops the command before the timestamp and the CLI'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslSpanCommand -Dir '/nonexistent-wipbench-dir' -Cli 'touch' -Arguments @($probeFile)))
    Assert-True ($r.ExitCode -eq 97 -and -not (Test-Path $probeFile)) 'the span command stops on a missing directory too'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslReadyCommand -Dir '/nonexistent-wipbench-dir' -Cli 'touch' -StartArguments @($probeFile) -ReadyArguments @($probeFile) -TimeoutSec 1))
    Assert-True ($r.ExitCode -eq 97 -and -not (Test-Path $probeFile)) 'the ready command stops on a missing directory too'

    $claimRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-claim-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path (Join-Path $claimRoot 'project') | Out-Null
    Set-Content -Path (Join-Path $claimRoot 'project/wip.yml') -Value 'mine'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslClaimCommand -Dir (Join-Path $claimRoot 'project')))
    Assert-True ($r.ExitCode -eq 98 -and (Get-Content (Join-Path $claimRoot 'project/wip.yml') -Raw) -match 'mine' -and -not (Test-Path (Join-Path $claimRoot "project/$MatrixOwnerMarker"))) 'an existing project directory in WSL is refused and left untouched'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslClaimCommand -Dir (Join-Path $claimRoot 'new dir')))
    Assert-True ($r.ExitCode -eq 0 -and (Test-Path (Join-Path $claimRoot "new dir/$MatrixOwnerMarker"))) 'a new WSL directory is created and marked'
    $r = Invoke-TimedProcess -FilePath $bashPath -ArgumentList @('-lc', (New-WslClaimCommand -Dir (Join-Path $claimRoot 'new dir')))
    Assert-Equal $r.ExitCode 0 'a marked WSL directory is reused'
    Remove-Item -LiteralPath $claimRoot -Recurse -Force
}

$sourceRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-source-' + [guid]::NewGuid().ToString('n'))
try {
    Assert-Equal (Get-SourceDirRefusal -Path (Join-Path $sourceRoot 'new')) $null 'a Windows source directory that does not exist may be created'
    New-Item -ItemType Directory -Path (Join-Path $sourceRoot 'empty') | Out-Null
    Assert-Equal (Get-SourceDirRefusal -Path (Join-Path $sourceRoot 'empty')) $null 'an empty Windows source directory may be used'
    New-Item -ItemType Directory -Path (Join-Path $sourceRoot 'project/fixture') -Force | Out-Null
    Assert-True ((Get-SourceDirRefusal -Path (Join-Path $sourceRoot 'project')) -match 'not created by this harness') 'an existing project directory is refused'
    Set-Content -Path (Join-Path $sourceRoot "project/$MatrixOwnerMarker") -Value 'x'
    Assert-Equal (Get-SourceDirRefusal -Path (Join-Path $sourceRoot 'project')) $null 'a directory the harness marked may be reused'

    Assert-Equal @(Get-ExistingResultFiles -Dir (Join-Path $sourceRoot 'empty')).Count 0 'an empty result directory may be used'
    Set-Content -Path (Join-Path $sourceRoot 'empty/runs.csv') -Value 'x'
    Assert-Equal ((Get-ExistingResultFiles -Dir (Join-Path $sourceRoot 'empty')) -join ',') 'runs.csv' 'earlier results are found'

    # The publication check fails when a file cannot be read.
    $unreadable = Join-Path $sourceRoot 'unreadable'
    New-Item -ItemType Directory -Path $unreadable | Out-Null
    Set-Content -Path (Join-Path $unreadable 'clean.md') -Value 'nothing private'
    $linked = $true
    try { New-Item -ItemType SymbolicLink -Path (Join-Path $unreadable 'gone.json') -Target (Join-Path $sourceRoot 'missing.json') -ErrorAction Stop | Out-Null } catch { $linked = $false }
    if ($linked) {
        $output = & (Join-Path $PSScriptRoot 'Protect-MatrixResults.ps1') -ResultDir $unreadable -Check -Identifiers @('nobody-here') *>&1 | Out-String
        Assert-Equal $LASTEXITCODE 1 'the publication check fails when a result file cannot be read'
        Assert-True ($output -match 'not processed: .*gone\.json' -and $output -notmatch 'no private pattern found') 'it names the file it could not read and does not report the results as clean'
    } else {
        Write-Host 'SKIP: unreadable-file check (symbolic links cannot be created here)' -ForegroundColor Yellow
    }

    # The report stops when a result file cannot be read.
    $badRun = Join-Path $sourceRoot 'bad-run'
    New-Item -ItemType Directory -Path $badRun | Out-Null
    New-MatrixRow @{ backend = 'wslc'; source = 'windows'; scenario = 'git-grep'; metric = 'git-grep'; cache = 'warm'; run = 1; status = 'ok'; wall_ms = 10 } | Export-Csv -Path (Join-Path $badRun 'runs.csv') -NoTypeInformation -Encoding utf8
    Set-Content -Path (Join-Path $badRun 'environment.json') -Value '{ not json'
    $reportFile = Join-Path $sourceRoot 'report.md'
    $threw = $false
    try { & (Join-Path $PSScriptRoot 'New-MatrixReport.ps1') -ResultDir $badRun -OutFile $reportFile *> $null } catch { $threw = $true }
    Assert-True ($threw -and -not (Test-Path $reportFile)) 'an unreadable result file stops the report instead of leaving that directory out'
} finally {
    Remove-Item -LiteralPath $sourceRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$json = [ordered]@{ ok = $false; none = $null; on = $true; count = 3; note = 'built on FALSE-PC by false'; 'FALSE-PC' = 'key kept'; list = @('false', 'C:\Users\jane\x') } | ConvertTo-Json -Depth 4
$cleanJson = ConvertTo-PublishableJson -Json $json -Identifiers @('false', 'FALSE-PC', 'null', 'true')
$parsedJson = $cleanJson | ConvertFrom-Json
Assert-True ($parsedJson.ok -eq $false -and $null -eq $parsedJson.none -and $parsedJson.on -eq $true -and $parsedJson.count -eq 3) 'booleans, nulls and numbers survive identifiers that spell them'
Assert-Equal $parsedJson.note 'built on <redacted> by <redacted>' 'identifiers in string values are redacted'
Assert-True ($parsedJson.PSObject.Properties.Name -contains 'FALSE-PC') 'keys are left as they are'
Assert-True ($parsedJson.list[0] -eq '<redacted>' -and $parsedJson.list[1] -match '^<path>' -and $parsedJson.list[1] -notmatch 'jane|Users') 'string values inside arrays are sanitized'
Assert-Equal @(Find-PrivateContent -Text $cleanJson -IsJson $true -Identifiers @('false', 'FALSE-PC')).Count 0 'the JSON check does not flag the literal false'
Assert-True (@(Find-PrivateContent -Text $json -IsJson $true -Identifiers @('FALSE-PC')).Count -gt 0) 'the JSON check still flags a private string value'

$sameEngine = Compare-DockerEngineIdentity -Windows ([pscustomobject]@{ ExitCode = 0; StdOut = "ABCD:1234`n" }) -Wsl ([pscustomobject]@{ ExitCode = 0; StdOut = 'ABCD:1234' })
Assert-Equal $sameEngine $null 'the same engine ID on both sides passes'
Assert-True ((Compare-DockerEngineIdentity -Windows ([pscustomobject]@{ ExitCode = 0; StdOut = 'A' }) -Wsl ([pscustomobject]@{ ExitCode = 0; StdOut = 'B' })) -match 'different engine') 'a different engine inside the distro makes the WSL source N/A'
Assert-True ((Compare-DockerEngineIdentity -Windows ([pscustomobject]@{ ExitCode = 0; StdOut = 'A' }) -Wsl ([pscustomobject]@{ ExitCode = 1; StdOut = '' })) -match 'inside the distro') 'an unreadable engine ID is N/A too'

Assert-Equal (Get-DockerDesktopEngine '{"EngineTypeWindows": "docker-vmm", "wslEngineEnabled": true}').engine 'vmm' 'an engine named by value wins over a stale wslEngineEnabled'
Assert-Equal (Get-DockerDesktopEngine '{"EngineTypeWindows": "wsl2"}').engine 'wsl2' 'the WSL 2 engine named by value is read'
$unknownEngine = Get-DockerDesktopEngine '{"UseLibkrun": true}'
Assert-True ($unknownEngine.engine -eq 'unknown' -and $unknownEngine.evidence -match 'UseLibkrun=True') 'an unrecognised representation is reported as unknown, naming the engine-like keys it saw'

# The WSLC guard exempts only the matrix's own container.
$script:wslcLines = @('ID  NAME', 'abc wip-bench')
function wslc { $global:LASTEXITCODE = 0; $script:wslcLines }
$threw = $false
try { Assert-NoForeignWslcContainers -OwnedContainerName 'wip-bench-matrix' } catch { $threw = $true }
Assert-True $threw 'the older benchmark''s wip-bench container is foreign to the matrix'
$script:wslcLines = @('ID  NAME', 'abc wip-bench-matrix')
$threw = $false
try { Assert-NoForeignWslcContainers -OwnedContainerName 'wip-bench-matrix' } catch { $threw = $true }
Assert-True (-not $threw) 'the matrix''s own container passes the guard'
Remove-Item function:wslc
$guardCalls = @($script:matrixHarnessAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -in @('Stop-WslcInfra', 'Stop-DockerDesktopInfra', 'Assert-NoForeignWslcContainers', 'Assert-NoForeignDockerContainers') }, $true))
Assert-True ($guardCalls.Count -ge 4 -and @($guardCalls | Where-Object { $_.Extent.Text -notmatch '-OwnedContainerName \$containerName' }).Count -eq 0) 'every reset guard in the harness names the matrix''s own container'

# wslc builds from inside the context with '.'.
. (Get-HarnessFunction 'Get-BuildArguments'); . (Get-HarnessFunction 'Get-BuildSubDir')
$Backend = 'wslc'
Assert-True ((Get-BuildArguments -NoCache $true)[-1] -eq '.' -and (Get-BuildSubDir) -eq 'fixture/build') 'the wslc image build runs inside its context and passes .'
$preflight = $script:matrixHarnessAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Preflight' }, $true).Extent.Text
Assert-True ($preflight -match "@\('build', '-t', \`$ToolboxImage, '\.'\) -WorkingDirectory \(Join-Path \`$matrixDir 'toolbox'\)") 'the wslc toolbox build runs inside its context and passes .'
$Backend = 'wip'

# Source setup that throws is that source's N/A.
. (Get-HarnessFunction 'Get-SourceReadiness')
function Initialize-Source { param($SourceName) throw 'cannot convert the fixture path' }
Assert-Equal (Get-SourceReadiness 'wsl') 'source setup failed: cannot convert the fixture path' 'a throwing source setup becomes that source''s N/A reason'

# A failed package seed is N/A for that scenario's warm runs only.
$script:SeedFailures = @{ 'windows|npm-install' = 'seeding the warm package cache failed (exit 1): registry down' }
$script:rows.Clear(); $script:naRows.Clear()
function Invoke-BackendCall { param($SourceName, $Arguments) [pscustomobject]@{ ExitCode = 0; WallMs = 3; OriginLaunchMs = $null; StdOut = 'WIPBENCH_INNER_MS=2'; StdErr = '' } }
function Get-RunArguments { param([string[]]$Command) $Command }
Invoke-MatrixCombination -Scenario 'npm-install' -SourceName 'windows' -CacheState 'warm'
Assert-True ($script:naRows.Count -eq 1 -and $script:naRows[0].reason -match 'registry down' -and $script:rows.Count -eq 0) 'a failed seed makes that scenario''s warm runs N/A'
Invoke-MatrixCombination -Scenario 'npm-install' -SourceName 'windows' -CacheState 'cold'
Assert-True ($script:rows.Count -eq $Runs) 'its cold runs, which need no seed, still run'
Invoke-MatrixCombination -Scenario 'git-grep' -SourceName 'windows' -CacheState 'warm'
Assert-True ($script:naRows.Count -eq 1 -and $script:rows.Count -eq 2 * $Runs) 'other scenarios are not affected'
$script:SeedFailures = @{}

# prepare needs no network: it builds the repository and tests, and seeds nothing.
if ((Get-Command node -ErrorAction SilentlyContinue) -and (Get-Command git -ErrorAction SilentlyContinue)) {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-work-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $work | Out-Null
    $env:WIPBENCH_WORK = $work; $env:WIPBENCH_REPO_FILES = '20'; $env:WIPBENCH_TEST_FILES = '2'
    try {
        node (Join-Path $PSScriptRoot '..\matrix\toolbox\inner.mjs') prepare 2>&1 | Out-Null
        Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path (Join-Path $work 'repo/.git')) -and (Test-Path (Join-Path $work 'tests/t1.test.mjs')) -and -not (Test-Path (Join-Path $work 'seed'))) 'prepare builds the repository and tests without seeding package caches'
    } finally {
        Remove-Item Env:WIPBENCH_WORK, Env:WIPBENCH_REPO_FILES, Env:WIPBENCH_TEST_FILES -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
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
