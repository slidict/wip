# Pure helpers for the backend matrix: statistics, parsing of tool output, the raw-result
# schema, and the markdown report. Nothing here starts a process or touches a backend, so
# Test-BackendMatrix.ps1 can run all of it on any OS. Dot-source it:
#   . (Join-Path $PSScriptRoot 'matrix-stats.ps1')

$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture

# The backends the matrix knows. Each run of Invoke-BackendMatrix.ps1 measures one of them.
$MatrixBackends = @('wslc', 'wip', 'docker-desktop-wsl2', 'docker-desktop-vmm')

# Every scenario and the cache states it is measured in. 'n/a' means the scenario has no
# cold/warm distinction. What cold and warm mean differs by scenario; benchmark/README.md has
# the table, and the report repeats it.
$MatrixScenarioCaches = [ordered]@{
    'cli-startup'         = @('n/a')
    'container-lifecycle' = @('cold', 'warm')
    'image-build'         = @('cold', 'warm')
    'git-grep'            = @('cold', 'warm')
    'git-worktree'        = @('cold', 'warm')
    'small-io'            = @('cold', 'warm')
    'large-io'            = @('cold', 'warm')
    'bundle-install'      = @('cold', 'warm')
    'npm-install'         = @('cold', 'warm')
    'test-run'            = @('cold', 'warm')
    'concurrent-test-run' = @('warm')
}

# container-lifecycle writes three metrics per run; every other scenario writes one, named
# after itself.
$MatrixScenarioMetrics = @{
    'container-lifecycle' = @('container-start', 'container-ready', 'container-remove')
}

# One raw row per timed run (status ok or failed) or per combination that could not be
# measured (status na, with the reason in note). Times are milliseconds.
#   wall_ms           the CLI call, timed in the shell it was issued from
#   inner_ms          the workload's own time, measured inside the container
#   overhead_ms       wall_ms - inner_ms: CLI, container create/start/mount/exit/remove
#   origin_launch_ms  WSL source only: the whole call including starting the WSL launcher
#   infra_start_ms    cold runs only: how long the backend took to come back up first
$MatrixColumns = @(
    'timestamp', 'backend', 'source', 'scenario', 'metric', 'cache', 'run', 'status',
    'wall_ms', 'inner_ms', 'overhead_ms', 'origin_launch_ms', 'infra_start_ms', 'exit_code', 'note'
)

function ConvertTo-InvariantString {
    param($Value)
    # A string test, not `$Value -eq ''`: PowerShell converts '' to the left side's type, so
    # `0 -eq ''` is true and a successful exit code 0 would be written as an empty cell.
    if ($null -eq $Value -or ($Value -is [string] -and $Value -eq '')) { return '' }
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        return ([double]$Value).ToString('0.###', $script:Invariant)
    }
    return [string]$Value
}

function ConvertTo-NullableDouble {
    param($Value)
    if ($null -eq $Value) { return $null }
    $text = ([string]$Value).Trim()
    if ($text -eq '') { return $null }
    $number = 0.0
    if ([double]::TryParse($text, [System.Globalization.NumberStyles]::Float, $script:Invariant, [ref]$number)) { return $number }
    return $null
}

function New-MatrixRow {
    # Builds a row in column order, so Export-Csv always writes the same header.
    param([hashtable]$Values)
    $row = [ordered]@{}
    foreach ($column in $MatrixColumns) {
        $value = $Values[$column]
        $text = ConvertTo-InvariantString $value
        $row[$column] = ($text -replace "`r?`n", ' ')
    }
    return [pscustomobject]$row
}

function Get-Percentile {
    # Linear interpolation between closest ranks (the R-7 / Excel PERCENTILE.INC definition):
    # p in [0, 100]. Returns $null for an empty input.
    param([double[]]$Values, [double]$P)
    if (-not $Values -or $Values.Count -eq 0) { return $null }
    $sorted = [double[]]($Values | Sort-Object)
    if ($sorted.Count -eq 1) { return $sorted[0] }
    $rank = ($P / 100.0) * ($sorted.Count - 1)
    $low = [math]::Floor($rank)
    $high = [math]::Ceiling($rank)
    if ($low -eq $high) { return $sorted[$low] }
    return $sorted[$low] + ($rank - $low) * ($sorted[$high] - $sorted[$low])
}

function Get-SampleSummary {
    param([object[]]$Values)
    $numbers = [double[]]@($Values | ForEach-Object { ConvertTo-NullableDouble $_ } | Where-Object { $null -ne $_ })
    if ($numbers.Count -eq 0) {
        return [ordered]@{ n = 0; median = $null; p10 = $null; p25 = $null; p75 = $null; p90 = $null; iqr = $null; min = $null; max = $null }
    }
    $p25 = Get-Percentile $numbers 25
    $p75 = Get-Percentile $numbers 75
    return [ordered]@{
        n      = $numbers.Count
        median = Get-Percentile $numbers 50
        p10    = Get-Percentile $numbers 10
        p25    = $p25
        p75    = $p75
        p90    = Get-Percentile $numbers 90
        iqr    = $p75 - $p25
        min    = ($numbers | Measure-Object -Minimum).Minimum
        max    = ($numbers | Measure-Object -Maximum).Maximum
    }
}

function Get-MarkerValue {
    # Reads `NAME=<number>` from tool output (inner.mjs prints WIPBENCH_INNER_MS, the WSL
    # wrapper prints WIPBENCH_ORIGIN_NS). The last occurrence wins; $null when absent.
    param([string]$Text, [string]$Name)
    if (-not $Text) { return $null }
    $found = [regex]::Matches($Text, '(?m)^' + [regex]::Escape($Name) + '=([0-9]+(?:\.[0-9]+)?)\s*$')
    if ($found.Count -eq 0) { return $null }
    return ConvertTo-NullableDouble $found[$found.Count - 1].Groups[1].Value
}

function Get-SpanMs {
    # Wall time of calls that ran side by side: from the earliest start to the latest end, in
    # milliseconds. Starts and ends are timestamps on one clock (Stopwatch ticks on Windows, or
    # nanoseconds from date +%s%N inside one distro); UnitsPerMs converts them. $null when any
    # call did not report both, so a partial set is never reported as the whole.
    param([double[]]$Starts, [double[]]$Ends, [double]$UnitsPerMs, [int]$Expected)
    if (-not $Starts -or -not $Ends -or $Starts.Count -ne $Expected -or $Ends.Count -ne $Expected) { return $null }
    $first = ($Starts | Measure-Object -Minimum).Minimum
    $last = ($Ends | Measure-Object -Maximum).Maximum
    if ($last -lt $first) { return $null }
    return ($last - $first) / $UnitsPerMs
}

function Test-MatrixContainerListed {
    # Whether a container list names the container. Reads `wslc list --all --format json` (a
    # JSON array) and `docker ps -a --format '{{json .}}'` (one JSON object per line), with the
    # name in Name or Names (a string, comma-separated, or an array; a leading '/' ignored).
    # Records in the deleted state are tombstones older WSLC keeps, not containers. Throws when
    # the text is not a container list, so "could not tell" never reads as "not there".
    param([string]$Text, [string]$Name)
    if (-not $Text -or -not $Text.Trim()) { return $false }
    $trimmed = $Text.Trim()
    $records = @()
    try {
        # ForEach-Object enumerates the array: Windows PowerShell 5.1's ConvertFrom-Json writes
        # a JSON array as one object, which @() alone would keep as a single nested record.
        if ($trimmed.StartsWith('[')) { $records = @($trimmed | ConvertFrom-Json | ForEach-Object { $_ }) }
        else { $records = @($trimmed -split "\r?\n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json }) }
    } catch { throw "the container list is not JSON: $($_.Exception.Message)" }
    foreach ($record in $records) {
        if ($null -eq $record) { continue }
        $names = @()
        if ($record.PSObject.Properties.Name -contains 'Name') { $names = @([string]$record.Name) }
        elseif ($record.PSObject.Properties.Name -contains 'Names') {
            $names = @($record.Names | ForEach-Object { ([string]$_) -split ',' })
        } else { throw 'a container list record has no name' }
        $state = ''
        if ($record.PSObject.Properties.Name -contains 'State') {
            $state = if ($record.State -is [string]) { $record.State } elseif ($record.State.Status) { [string]$record.State.Status } else { '' }
        }
        if ($state -eq 'deleted') { continue }
        if (@($names | ForEach-Object { $_.Trim().TrimStart('/') }) -contains $Name) { return $true }
    }
    return $false
}

# The file that marks a source directory as created by Invoke-BackendMatrix.ps1, which may then
# replace its fixture and wip.yml.
$MatrixOwnerMarker = '.wipbench-owned'

function Get-SourceDirRefusal {
    # Why the harness must not write into a Windows source directory, or $null: it may use a
    # directory that does not exist yet, an empty one, or one it marked as its own. Anything
    # else could be a project whose fixture directory and wip.yml setup would replace.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return "the Windows source location is a file, not a directory" }
    if (Test-Path -LiteralPath (Join-Path $Path $MatrixOwnerMarker)) { return $null }
    if (@(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop).Count -eq 0) { return $null }
    return "the Windows source directory is not empty and was not created by this harness (no $MatrixOwnerMarker); choose a new or empty -WindowsSourceDir"
}

function New-WslClaimCommand {
    # The bash counterpart of Get-SourceDirRefusal: exits 98 when the directory exists, is not
    # empty and has no marker; otherwise creates it and marks it.
    param([string]$Dir)
    $d = ConvertTo-BashSingleQuoted $Dir
    $marker = ConvertTo-BashSingleQuoted $MatrixOwnerMarker
    return "if [ -e $d ] && [ ! -e $d/$marker ] && [ -n `"`$(ls -A $d 2>/dev/null)`" ]; then echo 'not created by this harness' >&2; exit 98; fi; mkdir -p $d && : > $d/$marker"
}

function Compare-DockerEngineIdentity {
    # Whether docker on Windows and docker inside the distro reach the same engine, from
    # `docker info --format '{{.ID}}'` on each side. Returns the reason the WSL source is N/A,
    # or $null when both name the same engine.
    param($Windows, $Wsl)
    if ($Windows.ExitCode -ne 0) { return "could not read the engine ID from docker on Windows (exit $($Windows.ExitCode))" }
    if ($Wsl.ExitCode -ne 0) { return "could not read the engine ID from docker inside the distro (exit $($Wsl.ExitCode))" }
    $windowsId = ([string]$Windows.StdOut).Trim()
    $wslId = ([string]$Wsl.StdOut).Trim()
    if (-not $windowsId -or -not $wslId) { return 'docker info printed no engine ID' }
    if ($windowsId -ne $wslId) { return "docker inside the distro reaches a different engine than Docker Desktop on Windows (a docker context, DOCKER_HOST or a daemon of the distro's own); not substituted" }
    return $null
}

function Get-ExistingResultFiles {
    # Result files already in a directory. A run never writes into a directory that has any:
    # runs.csv would mix two invocations' rows under the second one's environment.json.
    param([string]$Dir)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return @() }
    return @(@('runs.csv', 'samples.csv', 'environment.json', 'report.md', 'run.log') | Where-Object { Test-Path -LiteralPath (Join-Path $Dir $_) })
}

function Get-CallFailure {
    # Why a timed call failed, or $null when it succeeded: the CLI exited 0, its wall time was
    # read, and, when the call ran a workload, the workload reported its own time.
    param($Result, [bool]$ExpectInner)
    if ($Result.ExitCode -ne 0) { return "exit $($Result.ExitCode)" }
    if ($null -eq $Result.WallMs) { return 'no wall time' }
    if ($ExpectInner -and $null -eq (Get-MarkerValue -Text $Result.StdOut -Name 'WIPBENCH_INNER_MS')) { return 'no WIPBENCH_INNER_MS from the workload' }
    return $null
}

function Test-WslcSessionRunning {
    # Whether a WSLC session must be treated as running, from Get-WslcSessionCount. $null means
    # the count could not be read; that counts as running, so the harness never terminates a
    # session it cannot prove it started itself.
    param($Count)
    return ($null -eq $Count -or $Count -gt 0)
}

function Resolve-MatrixPath {
    # An absolute file-system path, resolved once against PowerShell's current location. A
    # relative path would otherwise be read against whichever directory each later step runs
    # in, and `docker run -v relative:/work` reads it as a named volume.
    param([string]$Path)
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Get-MatrixEnvironmentSections {
    # The tool sections environment.json records for a backend: only the tools that backend
    # runs. wip drives wslc, so wip records both; the Docker Desktop backends record Docker
    # Desktop only. Whether the other backend was running is in the isolation section instead.
    param([string]$Backend)
    switch ($Backend) {
        'wslc' { return @('wslc') }
        'wip' { return @('wslc', 'wip') }
        default { return @('dockerDesktop') }
    }
}

function Get-ImageIdFromInspect {
    # The image ID (sha256:<64 hex>, the digest of the image's configuration) from
    # `docker image inspect --format '{{.Id}}'` (the bare ID) or `wslc inspect --type image
    # --format json` (a JSON array with one record). Throws when the output is anything else,
    # so a run never falls back to a tag.
    param([string]$Text)
    $trimmed = ([string]$Text).Trim()
    if ($trimmed -match '^sha256:[0-9a-f]{64}$') { return $trimmed }
    try { $records = @($trimmed | ConvertFrom-Json | ForEach-Object { $_ }) } catch { throw 'the image inspect output is neither an image ID nor JSON' }
    if ($records.Count -ne 1) { throw "the image inspect output has $($records.Count) records, not one" }
    $id = $null
    foreach ($name in @('Id', 'ID')) { if ($records[0].PSObject.Properties.Name -contains $name) { $id = [string]$records[0].$name; break } }
    if ($id -match '^[0-9a-f]{64}$') { $id = "sha256:$id" }
    if ($id -notmatch '^sha256:[0-9a-f]{64}$') { throw 'the image inspect output has no image ID' }
    return $id
}

function New-MatrixWipYml {
    # matrix/wip.yml with the toolbox image and the build tag the other backends use, so wip
    # and wslc run the same image (by ID) and build to the same tag. Throws unless each field
    # occurs exactly once in the template.
    param([string]$Template, [string]$ToolboxImage, [string]$BuildImage)
    $text = $Template
    foreach ($field in @(@{ key = 'image'; value = $ToolboxImage }, @{ key = 'tag'; value = $BuildImage })) {
        $pattern = '(?m)^(\s+' + $field.key + ':[ \t]*)\S.*$'
        $found = [regex]::Matches($text, $pattern).Count
        if ($found -ne 1) { throw "matrix/wip.yml must have exactly one '$($field.key):' line; it has $found" }
        if ($field.value -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/@-]*$') { throw "not an image reference: $($field.value)" }
        # The value was checked above to hold no '$', so it is literal in the replacement.
        $text = [regex]::Replace($text, $pattern, '${1}"' + $field.value + '"')
    }
    return $text
}

function ConvertFrom-KeyValueText {
    # `Key: value` lines, such as the WSL launcher's --version output, in whatever language the
    # host prints them. Lines without a colon are ignored. Full-width colons count too.
    param([string]$Text)
    $result = [ordered]@{}
    if (-not $Text) { return $result }
    foreach ($line in ($Text -split "\r?\n")) {
        $match = [regex]::Match($line, '^\s*([^:：]+?)\s*[:：]\s*(.+?)\s*$')
        if ($match.Success) { $result[$match.Groups[1].Value] = $match.Groups[2].Value }
    }
    return $result
}

function ConvertFrom-PowerCfgText {
    # `powercfg /getactivescheme` prints one line with the scheme GUID and its name in
    # parentheses; the label before the GUID is localized, so only the GUID and the name are read.
    param([string]$Text)
    $match = [regex]::Match([string]$Text, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s*\((.+)\)')
    if (-not $match.Success) { return [ordered]@{ guid = $null; name = $null } }
    return [ordered]@{ guid = $match.Groups[1].Value.ToLowerInvariant(); name = $match.Groups[2].Value.Trim() }
}

function Test-HelpListsOption {
    # True when a CLI's --help text lists the option as its own token, not as a prefix of a
    # longer one (--no-cache must not match --no-cache-filter).
    param([string]$HelpText, [string]$Option)
    if (-not $HelpText) { return $false }
    return [regex]::IsMatch($HelpText, '(?<![\w-])' + [regex]::Escape($Option) + '(?![\w-])')
}

# Docker Desktop setting names that describe the engine and its resources. Only these are
# copied into environment.json: the settings file also holds proxy, registry and path settings,
# and the names of integrated distros, which are not the benchmark's business and may be private.
$DockerDesktopSettingPattern = '(?i)^(wslEngineEnabled|engineType.*|.*libkrun.*|useVirtualizationFramework.*|.*vmm.*|memoryMiB|cpus|swapMiB|diskSizeMiB|.*[Ff]ileSharing.*Implementation.*|useResourceSaver|autoPauseTimeoutSeconds|kubernetesEnabled|enableIntegrationWithDefaultWslDistro)$'

function Select-DockerDesktopSettings {
    param([string]$SettingsJson)
    $selected = [ordered]@{}
    if (-not $SettingsJson) { return $selected }
    try { $settings = $SettingsJson | ConvertFrom-Json } catch { return $selected }
    foreach ($property in $settings.PSObject.Properties) {
        if ($property.Name -match $DockerDesktopSettingPattern) {
            $selected[$property.Name] = $property.Value
        }
    }
    return $selected
}

function Get-DockerDesktopEngine {
    # Which engine Docker Desktop's settings select. 'vmm' only when a setting whose name
    # mentions VMM is true; 'wsl2' when wslEngineEnabled is true; 'hyperv' when it is false;
    # 'unknown' when the settings say neither. The harness never switches the engine itself.
    param([string]$SettingsJson)
    if (-not $SettingsJson) { return [ordered]@{ engine = 'unknown'; evidence = 'Docker Desktop settings file not found' } }
    try { $settings = $SettingsJson | ConvertFrom-Json } catch { return [ordered]@{ engine = 'unknown'; evidence = 'the Docker Desktop settings file is not valid JSON' } }
    # An engine named by value (a key such as EngineTypeWindows with "docker-vmm") wins over
    # the older boolean settings, which can stay behind after a switch.
    $named = $settings.PSObject.Properties | Where-Object { $_.Name -match '(?i)^engine' -and $_.Value -is [string] -and $_.Value -match '(?i)vmm|wsl|hyper' } | Select-Object -First 1
    if ($named) {
        $engine = if ($named.Value -match '(?i)vmm') { 'vmm' } elseif ($named.Value -match '(?i)wsl') { 'wsl2' } else { 'hyperv' }
        return [ordered]@{ engine = $engine; evidence = "$($named.Name)=$($named.Value)" }
    }
    $vmm = $settings.PSObject.Properties | Where-Object { $_.Name -match '(?i)vmm' -and $_.Value -eq $true } | Select-Object -First 1
    if ($vmm) { return [ordered]@{ engine = 'vmm'; evidence = "$($vmm.Name)=true" } }
    $wslEngine = $settings.PSObject.Properties | Where-Object { $_.Name -eq 'wslEngineEnabled' } | Select-Object -First 1
    if ($wslEngine -and $wslEngine.Value -eq $true) { return [ordered]@{ engine = 'wsl2'; evidence = 'wslEngineEnabled=true' } }
    if ($wslEngine -and $wslEngine.Value -eq $false) { return [ordered]@{ engine = 'hyperv'; evidence = 'wslEngineEnabled=false' } }
    # Name the engine-like keys, so the report shows the representation this release uses.
    $candidates = @($settings.PSObject.Properties | Where-Object { $_.Name -match '(?i)engine|vmm|krun|hyper' } | ForEach-Object { "$($_.Name)=$($_.Value)" })
    return [ordered]@{ engine = 'unknown'; evidence = "neither an engine name, wslEngineEnabled nor a VMM setting is present$(if ($candidates) { ' (engine-like keys: ' + ($candidates -join ', ') + ')' })" }
}

function Get-MatrixSummary {
    # Groups raw rows by backend, source, metric and cache. Statistics use ok rows only; failed
    # rows are counted, and an na row carries its reason. One output object per group.
    param([object[]]$Rows)
    $groups = $Rows | Group-Object { "$($_.backend)|$($_.source)|$($_.metric)|$($_.cache)" }
    foreach ($group in $groups) {
        $first = $group.Group[0]
        $ok = @($group.Group | Where-Object { $_.status -eq 'ok' })
        $na = @($group.Group | Where-Object { $_.status -eq 'na' })
        [pscustomobject][ordered]@{
            backend  = $first.backend
            source   = $first.source
            scenario = $first.scenario
            metric   = $first.metric
            cache    = $first.cache
            ok       = $ok.Count
            failed   = @($group.Group | Where-Object { $_.status -eq 'failed' }).Count
            na       = if ($na.Count -gt 0) { ($na | Select-Object -ExpandProperty note -Unique) -join '; ' } else { $null }
            wall     = Get-SampleSummary @($ok | ForEach-Object { $_.wall_ms })
            inner    = Get-SampleSummary @($ok | ForEach-Object { $_.inner_ms })
            overhead = Get-SampleSummary @($ok | ForEach-Object { $_.overhead_ms })
        }
    }
}

function Get-WipOverhead {
    # The wip CLI's own cost: for every metric, source and cache measured both through wip and
    # through wslc directly, the difference of the wall-time medians. Medians of separate runs,
    # not paired samples, so the difference carries both groups' spread.
    param([object[]]$Summary)
    foreach ($wip in ($Summary | Where-Object { $_.backend -eq 'wip' -and $_.ok -gt 0 })) {
        $wslc = $Summary | Where-Object { $_.backend -eq 'wslc' -and $_.source -eq $wip.source -and $_.metric -eq $wip.metric -and $_.cache -eq $wip.cache -and $_.ok -gt 0 } | Select-Object -First 1
        if (-not $wslc) { continue }
        [pscustomobject][ordered]@{
            metric          = $wip.metric
            source          = $wip.source
            cache           = $wip.cache
            wipMedianMs     = $wip.wall.median
            wslcMedianMs    = $wslc.wall.median
            differenceMs    = $wip.wall.median - $wslc.wall.median
        }
    }
}

function Get-ResourceSummary {
    # samples.csv rows from sample-host.ps1 (config = backend). Medians per backend and phase,
    # and the change against that backend's baseline phase. The change still includes whatever
    # else the host did meanwhile, so the report labels it as host-wide.
    param([object[]]$Samples)
    $byBackend = $Samples | Group-Object config
    foreach ($backendGroup in $byBackend) {
        $baseline = @($backendGroup.Group | Where-Object { $_.phase -eq 'baseline' })
        $baseMem = (Get-SampleSummary @($baseline | ForEach-Object { $_.mem_used_mb })).median
        $baseCpu = (Get-SampleSummary @($baseline | ForEach-Object { $_.cpu_pct })).median
        foreach ($phaseGroup in ($backendGroup.Group | Group-Object phase)) {
            $cpu = (Get-SampleSummary @($phaseGroup.Group | ForEach-Object { $_.cpu_pct })).median
            $mem = (Get-SampleSummary @($phaseGroup.Group | ForEach-Object { $_.mem_used_mb })).median
            [pscustomobject][ordered]@{
                backend        = $backendGroup.Name
                phase          = $phaseGroup.Name
                samples        = $phaseGroup.Count
                cpuPctMedian   = $cpu
                memUsedMbMedian = $mem
                cpuPctVsBaseline = if ($null -ne $cpu -and $null -ne $baseCpu) { $cpu - $baseCpu } else { $null }
                memMbVsBaseline  = if ($null -ne $mem -and $null -ne $baseMem) { $mem - $baseMem } else { $null }
                processWsMbMedian = (Get-SampleSummary @($phaseGroup.Group | ForEach-Object { $_.related_process_ws_mb })).median
                vmWsMbMedian      = (Get-SampleSummary @($phaseGroup.Group | ForEach-Object { $_.related_vm_ws_mb })).median
            }
        }
    }
}

function Format-Ms {
    param($Value)
    if ($null -eq $Value) { return '' }
    return ([double]$Value).ToString('0.0', $script:Invariant)
}

$MatrixCacheMeaning = [ordered]@{
    'container-lifecycle' = 'cold: backend restarted before each run; warm: backend already running. container-ready runs from the start command until the first successful exec, polled every 100 ms, in the shell the calls were made from'
    'image-build'         = 'cold: build cache bypassed (--no-cache), base image already pulled; warm: rebuild of an unchanged context'
    'git-grep'            = 'cold: backend restarted before each run (guest page cache empty; host file cache not dropped); warm: after one untimed run'
    'git-worktree'        = 'as git-grep'
    'small-io'            = 'as git-grep'
    'large-io'            = 'as git-grep'
    'test-run'            = 'as git-grep'
    'bundle-install'      = 'cold: empty gem cache, downloads from rubygems.org; warm: --local from a populated vendor/cache, no network'
    'npm-install'         = 'cold: empty npm cache, downloads from the registry; warm: --offline from a populated cache, no network'
    'concurrent-test-run' = 'warm only: N test-run containers released together after one untimed run; wall time from the first call starting to the last call ending, without PowerShell job start-up'
}

function ConvertTo-MatrixMarkdown {
    param([object[]]$Rows, [object[]]$Samples = @(), [object[]]$Environments = @())
    $summary = @(Get-MatrixSummary $Rows)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# Backend matrix: results')
    $lines.Add('')
    $lines.Add('Generated from the raw `runs.csv` and `samples.csv` of each result directory (benchmark/scripts/matrix-stats.ps1). Times are milliseconds. Statistics use successful runs only; `n` is their count and `failed` the failed runs. N/A rows were not measured, and the reason is given; no other result stands in for them.')
    $lines.Add('')
    if ($Environments.Count -gt 0) {
        $lines.Add('## Environments')
        $lines.Add('')
        $lines.Add('| backend | captured | Windows build | WSL | wslc | wip | Docker Desktop | engine |')
        $lines.Add('|---|---|---|---|---|---|---|---|')
        foreach ($environment in $Environments) {
            $captured = $environment.capturedAt
            # ConvertFrom-Json turns ISO timestamps into DateTime on PowerShell 7; print them back as ISO.
            if ($captured -is [datetime]) { $captured = $captured.ToString('yyyy-MM-ddTHH:mm:ssK', $script:Invariant) }
            $lines.Add("| $($environment.harness.backend) | $captured | $($environment.host.windowsBuild) | $($environment.wsl.version) | $($environment.wslc.fileVersion) | $($environment.wip.fileVersion) | $($environment.dockerDesktop.appVersion) | $($environment.dockerDesktop.engine.engine) |")
        }
        $lines.Add('')
    }
    # Sections in scenario order (the order of $MatrixScenarioCaches), metrics in their own order.
    $order = New-Object System.Collections.Generic.List[string]
    foreach ($scenarioName in @($MatrixScenarioCaches.Keys) + 'resources') {
        $metrics = if ($MatrixScenarioMetrics.ContainsKey($scenarioName)) { $MatrixScenarioMetrics[$scenarioName] } else { @($scenarioName) }
        foreach ($m in $metrics) { $order.Add($m) }
    }
    $present = @($summary | Select-Object -ExpandProperty metric -Unique)
    $ordered = @($order | Where-Object { $_ -in $present }) + @($present | Where-Object { $_ -notin $order })
    foreach ($metric in $ordered) {
        $scenario = ($summary | Where-Object { $_.metric -eq $metric } | Select-Object -First 1).scenario
        $lines.Add("## $metric")
        $lines.Add('')
        if ($MatrixCacheMeaning.Contains($scenario)) {
            $lines.Add("Cache: $($MatrixCacheMeaning[$scenario]).")
            $lines.Add('')
        }
        $lines.Add('| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|---|---|---|---|')
        foreach ($item in ($summary | Where-Object { $_.metric -eq $metric } | Sort-Object backend, source, cache)) {
            if ($item.na -and $item.ok -eq 0) {
                $lines.Add("| $($item.backend) | $($item.source) | $($item.cache) | N/A | | | | | | | | | $($item.na) |")
                continue
            }
            $w = $item.wall
            $lines.Add("| $($item.backend) | $($item.source) | $($item.cache) | $($w.n) | $($item.failed) | $(Format-Ms $w.median) | $(Format-Ms $w.p10) | $(Format-Ms $w.p90) | $(Format-Ms $w.iqr) | $(Format-Ms $w.min) | $(Format-Ms $w.max) | $(Format-Ms $item.inner.median) | $(Format-Ms $item.overhead.median) |")
        }
        $lines.Add('')
    }
    $overhead = @(Get-WipOverhead $summary)
    if ($overhead.Count -gt 0) {
        $lines.Add('## wip minus wslc (wip median - wslc median)')
        $lines.Add('')
        $lines.Add('A difference of medians from separate runs, not paired samples. It is everything wip does differently for the same operation (reading wip.yml, its checks, any extra wslc calls, and for container-lifecycle `up -d` and `down` against `run -d` and `remove -f`), not only process start-up.')
        $lines.Add('')
        $lines.Add('| metric | source | cache | wip | wslc | difference |')
        $lines.Add('|---|---|---|---|---|---|')
        foreach ($item in $overhead) {
            $lines.Add("| $($item.metric) | $($item.source) | $($item.cache) | $(Format-Ms $item.wipMedianMs) | $(Format-Ms $item.wslcMedianMs) | $(Format-Ms $item.differenceMs) |")
        }
        $lines.Add('')
    }
    $resources = @(Get-ResourceSummary $Samples)
    if ($resources.Count -gt 0) {
        $lines.Add('## Host CPU and memory')
        $lines.Add('')
        $lines.Add('Host-wide values sampled about once a second. The change against the baseline (the measured backend stopped; the other backends are not stopped by the harness) includes everything else the host did meanwhile. Process and VM working sets are separate columns and must not be added together.')
        $lines.Add('')
        $lines.Add('| backend | phase | samples | CPU % | CPU % vs baseline | memory used MB | MB vs baseline | backend processes WS MB | VM WS MB |')
        $lines.Add('|---|---|---|---|---|---|---|---|---|')
        foreach ($item in ($resources | Sort-Object backend, phase)) {
            $lines.Add("| $($item.backend) | $($item.phase) | $($item.samples) | $(Format-Ms $item.cpuPctMedian) | $(Format-Ms $item.cpuPctVsBaseline) | $(Format-Ms $item.memUsedMbMedian) | $(Format-Ms $item.memMbVsBaseline) | $(Format-Ms $item.processWsMbMedian) | $(Format-Ms $item.vmWsMbMedian) |")
        }
        $lines.Add('')
    }
    return ($lines -join "`n")
}

# --- availability ----------------------------------------------------------------------------

function Get-MatrixBackendStatus {
    # Whether a backend can be measured, from facts the caller gathered: $null when it can, or
    # the reason it is N/A. Shared by Invoke-BackendMatrix.ps1 and Test-MatrixPrerequisites.ps1,
    # so the check and the run never disagree. Facts: wslc, wip, docker (CLI found on PATH),
    # dockerDesktop (application installed), settingsJson (Docker Desktop's settings file).
    param([ValidateSet('wslc', 'wip', 'docker-desktop-wsl2', 'docker-desktop-vmm')][string]$Backend, [hashtable]$Facts)
    switch ($Backend) {
        'wslc' { if (-not $Facts.wslc) { return 'wslc was not found on PATH' } }
        'wip' {
            if (-not $Facts.wip) { return 'wip was not found on PATH' }
            if (-not $Facts.wslc) { return 'wslc, which wip drives, was not found on PATH' }
        }
        default {
            if (-not $Facts.dockerDesktop) { return 'Docker Desktop is not installed (Docker Desktop.exe not found in its default install folder)' }
            if (-not $Facts.docker) { return 'the docker CLI was not found on PATH' }
            $wanted = if ($Backend -eq 'docker-desktop-vmm') { 'vmm' } else { 'wsl2' }
            $engine = Get-DockerDesktopEngine $Facts.settingsJson
            if ($engine.engine -ne $wanted) {
                return "Docker Desktop is not set to the $wanted engine (detected: $($engine.engine); $($engine.evidence)). Select it in Docker Desktop's settings and rerun; this harness does not switch engines"
            }
        }
    }
    return $null
}

# --- .wslconfig ------------------------------------------------------------------------------

# Settings that shape performance and carry no path or name. Anything else in .wslconfig (the
# kernel, swapFile and kernelModules paths, for instance) is not recorded.
$WslConfigKeys = @('memory', 'processors', 'swap', 'localhostForwarding', 'nestedVirtualization', 'vmIdleTimeout',
    'networkingMode', 'dnsTunneling', 'dnsProxy', 'firewall', 'autoProxy', 'sparseVhd', 'autoMemoryReclaim',
    'guiApplications', 'pageReporting', 'safeMode', 'hostAddressLoopback', 'defaultVhdSize')

function Select-WslConfigSettings {
    param([string]$Text)
    $selected = [ordered]@{}
    if (-not $Text) { return $selected }
    $section = ''
    foreach ($line in ($Text -split "\r?\n")) {
        $trimmed = $line.Trim()
        if ($trimmed -match '^\[(.+)\]$') { $section = $matches[1].Trim(); continue }
        if ($trimmed -match '^[#;]' -or $trimmed -notmatch '^([A-Za-z.]+)\s*=\s*(.*)$') { continue }
        $key = $matches[1]
        $value = ($matches[2] -replace '\s+[#;].*$', '').Trim()
        if ($key -in $WslConfigKeys) { $selected["$section.$key"] = $value }
    }
    return $selected
}

# --- publishable output ----------------------------------------------------------------------

# Results are meant to be published. Everything the harness writes passes through
# ConvertTo-PublishableText, and Protect-MatrixResults.ps1 can re-apply and check it on a result
# directory. It replaces local absolute paths, UNC paths, e-mail addresses, MAC addresses, IP
# addresses that identify a network, and the given identifiers (user, host and domain names).
# Over-replacing is the safe failure: a placeholder never identifies anyone.

function Test-IdentifyingIPv4 {
    # A dotted quad is treated as an address, not a version number, when it is in a private,
    # link-local or shared range, or when the text uses it as one (after :// or @, or before a
    # :port). Loopback and 0.0.0.0 identify nothing and are kept.
    param([string]$Text, [int]$Index, [int]$Length, [int[]]$Octets)
    if ($Octets | Where-Object { $_ -gt 255 }) { return $false }
    if ($Octets[0] -eq 127 -or ($Octets -join '.') -eq '0.0.0.0') { return $false }
    $private = $Octets[0] -eq 10 -or ($Octets[0] -eq 172 -and $Octets[1] -ge 16 -and $Octets[1] -le 31) -or
        ($Octets[0] -eq 192 -and $Octets[1] -eq 168) -or ($Octets[0] -eq 169 -and $Octets[1] -eq 254) -or
        ($Octets[0] -eq 100 -and $Octets[1] -ge 64 -and $Octets[1] -le 127)
    if ($private) { return $true }
    $before = $Text.Substring([math]::Max(0, $Index - 3), [math]::Min(3, $Index))
    $after = $Text.Substring($Index + $Length)
    return ($before -match '(://|@)$') -or ($after -match '^:\d')
}

$script:PublishableRules = @(
    @{ kind = 'unc-path'; pattern = '(?<![\w\\:])\\\\(?:\\\\)?[^\s"''<>|,;()\\]+(?:\\+[^\s"''<>|,;()\\]+)*'; replacement = '<path>' }
    @{ kind = 'windows-path'; pattern = '(?<![\w])[A-Za-z]:(?:\\{1,2}|/)[^\s"''<>|,;()]*(?:[ ][^\s"''<>|,;()\\/]+(?:\\{1,2}|/)[^\s"''<>|,;()]*)*'; replacement = '<path>' }
    @{ kind = 'unix-path'; pattern = '(?<![\w.~-])/(?:home|root|Users|mnt|tmp|media|var/folders|run/user)(?:/[^\s"''<>|,;()]*)?'; replacement = '<path>' }
    @{ kind = 'email'; pattern = '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'; replacement = '<email>' }
    @{ kind = 'mac'; pattern = '(?<![\w:-])[0-9A-Fa-f]{2}([:-])[0-9A-Fa-f]{2}(?:\1[0-9A-Fa-f]{2}){4}(?![\w:-])'; replacement = '<mac>' }
)

function Edit-RegexMatches {
    # Replaces each match of Pattern for which Decide returns true, and counts them. Decide is
    # called here, in this scope, with the match and the original text.
    param([string]$Text, [string]$Pattern, [scriptblock]$Decide, [string]$Replacement, [ref]$Count)
    $builder = New-Object System.Text.StringBuilder
    $last = 0
    $replaced = 0
    foreach ($m in [regex]::Matches($Text, $Pattern)) {
        if (& $Decide $m $Text) {
            [void]$builder.Append($Text, $last, $m.Index - $last).Append($Replacement)
            $last = $m.Index + $m.Length
            $replaced++
        }
    }
    [void]$builder.Append($Text, $last, $Text.Length - $last)
    $Count.Value = $replaced
    return $builder.ToString()
}

function Invoke-PublishableScan {
    # Returns the sanitized text and how many replacements each kind made.
    param([string]$Text, [string[]]$Identifiers = @())
    $counts = [ordered]@{}
    if ($null -eq $Text) { return [pscustomobject]@{ Text = $Text; Findings = $counts } }
    $result = $Text
    foreach ($rule in $script:PublishableRules) {
        $hits = [regex]::Matches($result, $rule.pattern).Count
        if ($hits -gt 0) {
            $counts[$rule.kind] = $hits
            $result = [regex]::Replace($result, $rule.pattern, $rule.replacement)
        }
    }
    # Replaced match by match with a loop, not a scriptblock evaluator: a scriptblock passed to
    # [regex]::Replace (or one made with GetNewClosure) resolves functions from another scope,
    # and where the caller dot-sourced this file (as CI's pwsh steps do) the helper was not found.
    $ipv4 = 0
    $result = Edit-RegexMatches -Text $result -Pattern '(?<![\w.])(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?![\w]|\.\d)' -Decide {
        param($m, $text)
        $octets = [int[]]@($m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value)
        Test-IdentifyingIPv4 -Text $text -Index $m.Index -Length $m.Length -Octets $octets
    } -Replacement '<ip>' -Count ([ref]$ipv4)
    if ($ipv4 -gt 0) { $counts['ipv4'] = $ipv4 }
    $ipv6 = 0
    $result = Edit-RegexMatches -Text $result -Pattern '(?i)(?<![\w:.])[0-9a-f]{0,4}(?::[0-9a-f]{0,4}){2,7}(?![\w:])' -Decide {
        param($m, $text)
        $value = $m.Value
        ($value.Contains('::') -and $value -notin @('::', '::1')) -or $value.Split(':').Count -ge 6
    } -Replacement '<ip>' -Count ([ref]$ipv6)
    if ($ipv6 -gt 0) { $counts['ipv6'] = $ipv6 }
    # Longest first, so a user name inside a host name (jane in jane-pc) cannot leave part of
    # the host name behind.
    foreach ($identifier in ($Identifiers | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique | Sort-Object -Property Length -Descending)) {
        $pattern = '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($identifier) + '(?![A-Za-z0-9])'
        $hits = [regex]::Matches($result, $pattern).Count
        if ($hits -gt 0) {
            $counts['identifier'] = [int]$counts['identifier'] + $hits
            $result = [regex]::Replace($result, $pattern, '<redacted>')
        }
    }
    return [pscustomobject]@{ Text = $result; Findings = $counts }
}

function ConvertTo-PublishableJson {
    # Sanitizes the string values of a JSON document and nothing else: keys, numbers, true,
    # false and null are left as they are, so a host named FALSE cannot turn a boolean into
    # <redacted> and break the file. A value whose sanitized form is no longer a valid JSON
    # string is replaced as a whole.
    param([string]$Json, [string[]]$Identifiers = @())
    if (-not $Json) { return $Json }
    $builder = New-Object System.Text.StringBuilder
    $last = 0
    foreach ($m in [regex]::Matches($Json, '"((?:[^"\\]|\\.)*)"(\s*:)?')) {
        [void]$builder.Append($Json, $last, $m.Index - $last)
        $last = $m.Index + $m.Length
        if ($m.Groups[2].Success) { [void]$builder.Append($m.Value); continue }
        $content = $m.Groups[1].Value
        $clean = ConvertTo-PublishableText -Text (Get-SanitizedPath $content) -Identifiers $Identifiers
        if ($clean -ne $content) {
            $valid = $true
            try { $null = ('"' + $clean + '"') | ConvertFrom-Json -ErrorAction Stop } catch { $valid = $false }
            if (-not $valid) { $clean = '<redacted>' }
        }
        [void]$builder.Append('"').Append($clean).Append('"')
    }
    [void]$builder.Append($Json, $last, $Json.Length - $last)
    return $builder.ToString()
}

function Find-PrivateContent {
    # Find-PrivateText, except that a .json file is checked through its string values only
    # (see ConvertTo-PublishableJson): the lines its sanitizing would change.
    param([string]$Text, [bool]$IsJson, [string[]]$Identifiers = @())
    if (-not $IsJson) { return @(Find-PrivateText -Text $Text -Identifiers $Identifiers) }
    if (-not $Text) { return @() }
    $before = $Text -split "\r?\n"
    $after = (ConvertTo-PublishableJson -Json $Text -Identifiers $Identifiers) -split "\r?\n"
    $found = @()
    for ($i = 0; $i -lt $before.Count; $i++) {
        if ($i -ge $after.Count -or $before[$i] -ne $after[$i]) { $found += [pscustomobject]@{ line = $i + 1; kinds = 'private value in a JSON string' } }
    }
    return $found
}

function ConvertTo-PublishableText {
    param([string]$Text, [string[]]$Identifiers = @())
    return (Invoke-PublishableScan -Text $Text -Identifiers $Identifiers).Text
}

function Find-PrivateText {
    # Which lines of a text still contain something ConvertTo-PublishableText would replace.
    # Reports line numbers and kinds only, never the matched value, so the report itself can be
    # shared.
    param([string]$Text, [string[]]$Identifiers = @())
    $lineNumber = 0
    foreach ($line in ([string]$Text -split "\r?\n")) {
        $lineNumber++
        $scan = Invoke-PublishableScan -Text $line -Identifiers $Identifiers
        if ($scan.Findings.Count -gt 0) {
            [pscustomobject]@{ line = $lineNumber; kinds = (@($scan.Findings.Keys) -join ',') }
        }
    }
}

function Get-LocalIdentifiers {
    # The names that identify this machine and account, from the environment. Used as the
    # default identifier list when writing or checking results.
    $names = @($env:USERNAME, $env:USER, $env:COMPUTERNAME, $env:HOSTNAME, $env:USERDOMAIN, $env:USERDNSDOMAIN)
    try { $names += [System.Net.Dns]::GetHostName() } catch { }
    return @($names | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique)
}
