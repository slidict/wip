<#
.SYNOPSIS
  Runs the backend matrix for one container backend: container start and removal, image
  builds, git, file I/O, package installs, a test run, and host CPU and memory, from a
  Windows-hosted and a WSL-native source location, each cold and warm, -Runs times.

.DESCRIPTION
  One invocation measures one backend:
    wslc                  wslc.exe directly
    wip                   wip.exe, which drives wslc
    docker-desktop-wsl2   Docker Desktop with its WSL 2 engine
    docker-desktop-vmm    Docker Desktop with its Docker VMM engine

  A backend, source location or option that is not available on this host is recorded as N/A
  with the reason, and nothing is measured in its place. The harness never installs a backend
  and never switches Docker Desktop's engine: set the engine in Docker Desktop and run the
  matching backend.

  Results go to -OutDir: runs.csv (every timed run, raw), samples.csv (host CPU and memory,
  raw), environment.json, run.log and report.md. Combine several backends' directories with
  New-MatrixReport.ps1. benchmark/README.md describes the method and every column.

.EXAMPLE
  .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend wslc -OutDir .\benchmark\results\matrix-20261206\wslc

.EXAMPLE
  # A short check of the plumbing: 2 runs, warm only, Windows source, three scenarios.
  .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend wip -OutDir $env:TEMP\matrix-check -Runs 2 -Cache warm -Source windows -Scenarios cli-startup,git-grep,small-io
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet('wslc', 'wip', 'docker-desktop-wsl2', 'docker-desktop-vmm')][string]$Backend,
    [Parameter(Mandatory = $true)][string]$OutDir,
    [ValidateRange(1, 1000)][int]$Runs = 10,
    # Untimed runs before each warm series.
    [ValidateRange(0, 10)][int]$Warmups = 1,
    [ValidateSet('cold', 'warm')][string[]]$Cache = @('cold', 'warm'),
    [ValidateSet('windows', 'wsl')][string[]]$Source = @('windows', 'wsl'),
    # Every scenario except concurrent-test-run, which is opt-in; 'resources' is the host CPU
    # and memory phase.
    [string[]]$Scenarios = @('cli-startup', 'container-lifecycle', 'image-build', 'git-grep', 'git-worktree',
        'small-io', 'large-io', 'bundle-install', 'npm-install', 'test-run', 'resources'),
    [ValidateRange(2, 64)][int]$Concurrency = 4,
    [string]$WindowsSourceDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'wip-bench-matrix'),
    [string]$WslDistro = 'Ubuntu',
    # Relative to $HOME inside the distro unless it starts with '/'.
    [string]$WslSourceDir = 'wip-bench-matrix',
    [double]$ResourceSampleSec = 30,
    [string]$ToolboxImage = 'wip-bench-toolbox:latest',
    [string]$BuildImage = 'wip-bench-build:latest',
    [double]$ReadyTimeoutSec = 60
)

. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'matrix-stats.ps1')

# Resolved once, here: every later step, background job and container mount gets the same
# absolute path (see Resolve-MatrixPath).
$WindowsSourceDir = Resolve-MatrixPath $WindowsSourceDir
$OutDir = Resolve-MatrixPath $OutDir
# The toolbox image every backend runs: the tag until the preflight has built it, then its
# image ID, which wslc, wip and docker all receive, so they cannot run different images.
$script:ToolboxRef = $ToolboxImage
$script:WipYmlText = $null
# "<source>|<scenario>" -> why that warm package cache could not be seeded.
$script:SeedFailures = @{}

$known = @($MatrixScenarioCaches.Keys) + 'resources'
$unknown = @($Scenarios | Where-Object { $_ -notin $known })
if ($unknown.Count -gt 0) { throw "Unknown scenario(s): $($unknown -join ', '). Known: $($known -join ', ')." }

$matrixDir = (Resolve-Path (Join-Path $PSScriptRoot '..\matrix')).Path
# One invocation per directory: rows appended to an earlier run's runs.csv would be reported
# under this run's environment.json. Checked before anything is written, so earlier results
# stay as they were.
$existing = @(Get-ExistingResultFiles -Dir $OutDir)
if ($existing.Count -gt 0) { throw "-OutDir already holds results ($($existing -join ', ')). Use a new directory for each run; existing results are left unchanged." }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$runsCsv = Join-Path $OutDir 'runs.csv'
$samplesCsv = Join-Path $OutDir 'samples.csv'
$logPath = Join-Path $OutDir 'run.log'
$environmentPath = Join-Path $OutDir 'environment.json'
$reportPath = Join-Path $OutDir 'report.md'
$containerName = 'wip-bench-matrix'
$isDocker = $Backend -like 'docker-desktop-*'
# User, host and domain names never reach a result file; see ConvertTo-PublishableText.
$script:Identifiers = Get-LocalIdentifiers

function Protect-Output {
    # Everything written to -OutDir passes through here: repository and profile paths first
    # (Get-SanitizedPath), then any other local path, address or identifier.
    param([string]$Text)
    if (-not $Text) { return $Text }
    return ConvertTo-PublishableText -Text (Get-SanitizedPath $Text) -Identifiers $script:Identifiers
}

function Write-Log {
    param([string]$Message)
    $line = "[{0:o}] {1}" -f (Get-Date), (Protect-Output $Message)
    Write-Host $line
    Add-Content -Path $logPath -Value $line -ErrorAction SilentlyContinue
}

function Add-MatrixRow {
    param([hashtable]$Values)
    if (-not $Values.ContainsKey('timestamp')) { $Values.timestamp = (Get-Date).ToString('o') }
    $Values.backend = $Backend
    if (-not $Values.ContainsKey('metric')) { $Values.metric = $Values.scenario }
    if ($Values.note) { $Values.note = Protect-Output ([string]$Values.note) }
    New-MatrixRow $Values | Export-Csv -Path $runsCsv -Append -NoTypeInformation -Encoding utf8
}

function Get-Tail {
    param([string]$Text, [int]$Length = 300)
    if (-not $Text) { return '' }
    $flat = ($Text -replace '\s+', ' ').Trim()
    if ($flat.Length -le $Length) { return $flat }
    return '...' + $flat.Substring($flat.Length - $Length)
}

function Get-Safely {
    # Environment facts are best effort: one that cannot be read is recorded as such, and the
    # rest are still captured.
    # Errors that would not stop a command still make the fact unavailable rather than empty.
    param([scriptblock]$Read)
    $ErrorActionPreference = 'Stop'
    try {
        $value = & $Read
        if ($null -eq $value -or ($value -is [string] -and $value -eq '')) { return 'unavailable: empty result' }
        return $value
    } catch { return "unavailable: $($_.Exception.Message)" }
}

function Get-ScenarioCaches {
    param([string]$Scenario)
    $all = @($MatrixScenarioCaches[$Scenario])
    if ($all -contains 'n/a') { return @('n/a') }
    return @($all | Where-Object { $_ -in $Cache })
}

function Get-ScenarioMetrics {
    param([string]$Scenario)
    if ($MatrixScenarioMetrics.ContainsKey($Scenario)) { return $MatrixScenarioMetrics[$Scenario] }
    return @($Scenario)
}

function Add-NaRows {
    # One na row per metric and cache of the scenario, so the report can show each cell as N/A.
    param([string]$Scenario, [string]$SourceName, [string]$Reason, [string[]]$Caches = $null)
    if ($Scenario -eq 'resources') {
        Add-MatrixRow @{ source = $SourceName; scenario = 'resources'; cache = 'n/a'; status = 'na'; note = $Reason }
        return
    }
    if (-not $Caches) { $Caches = Get-ScenarioCaches $Scenario }
    foreach ($cacheState in $Caches) {
        foreach ($metric in (Get-ScenarioMetrics $Scenario)) {
            Add-MatrixRow @{ source = $SourceName; scenario = $Scenario; metric = $metric; cache = $cacheState; status = 'na'; note = $Reason }
        }
    }
}

# --- availability ---------------------------------------------------------------------------

$dockerDesktopExe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'

function Get-DockerDesktopSettingsJson {
    foreach ($name in @('settings-store.json', 'settings.json')) {
        if (-not $env:APPDATA) { break }
        $path = Join-Path $env:APPDATA "Docker\$name"
        if (Test-Path $path) { return (Get-Content -Path $path -Raw) }
    }
    return $null
}

$script:CliPaths = @{}
function Get-CliPath {
    # Looked up once per run, so a timed call or a ready probe never includes the PATH search.
    param([string]$Name)
    if (-not $script:CliPaths.ContainsKey($Name)) {
        $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $script:CliPaths[$Name] = $(if ($command) { $command.Source } else { $null })
    }
    return $script:CliPaths[$Name]
}

function Get-BackendAvailability {
    # The rule itself is Get-MatrixBackendStatus in matrix-stats.ps1, shared with
    # Test-MatrixPrerequisites.ps1; this only gathers the facts.
    $facts = @{
        wslc          = [bool](Get-CliPath 'wslc')
        wip           = [bool](Get-CliPath 'wip')
        docker        = [bool](Get-CliPath 'docker')
        dockerDesktop = (Test-Path $dockerDesktopExe)
        settingsJson  = $(if ($isDocker) { Get-DockerDesktopSettingsJson } else { $null })
    }
    return Get-MatrixBackendStatus -Backend $Backend -Facts $facts
}

# --- running backend commands from either source location -----------------------------------

$cliName = switch ($Backend) { 'wslc' { 'wslc' } 'wip' { 'wip' } default { 'docker' } }
$wslCliName = switch ($Backend) { 'wslc' { 'wslc.exe' } 'wip' { 'wip.exe' } default { 'docker' } }
$script:wslSourceAbs = $null

function Get-SourceDir {
    param([string]$SourceName)
    if ($SourceName -eq 'windows') { return $WindowsSourceDir }
    return $script:wslSourceAbs
}

function Format-CallFailure {
    # The reason a call failed with the end of its output, or $null when it did not.
    param($Result, [bool]$ExpectInner, [string]$Failure = '')
    $why = if ($Failure) { $Failure } else { Get-CallFailure -Result $Result -ExpectInner $ExpectInner }
    if (-not $why) { return $null }
    return "${why}: $(Get-Tail ($Result.StdErr + ' ' + $Result.StdOut))".Trim()
}

function Invoke-BackendCall {
    # Runs `<cli> <arguments>` with the source location as the working directory. From the WSL
    # source the call is made inside the distro and timed there, so wall time excludes the WSL
    # launcher; the launcher-inclusive time is kept as OriginLaunchMs. '{{SRC}}' in an argument
    # becomes the source location's absolute path.
    # -SubDir runs the call in a directory below the source location.
    param([string]$SourceName, [string[]]$Arguments, [string]$SubDir = '')
    $dir = Get-SourceDir $SourceName
    $runDir = $dir
    if ($SubDir) { $runDir = $(if ($SourceName -eq 'windows') { Join-Path $dir $SubDir } else { "$dir/$SubDir" }) }
    if ($SourceName -eq 'windows') {
        $resolved = @($Arguments | ForEach-Object { $_.Replace('{{SRC}}', $dir) })
        $r = Invoke-TimedProcess -FilePath (Get-CliPath $cliName) -ArgumentList $resolved -WorkingDirectory $runDir
        return [pscustomobject]@{ ExitCode = $r.ExitCode; WallMs = $r.ElapsedMs; OriginLaunchMs = $null; StdOut = $r.StdOut; StdErr = $r.StdErr }
    }
    $bash = New-WslTimedCommand -Dir $runDir -Cli $wslCliName -Arguments @($Arguments | ForEach-Object { $_.Replace('{{SRC}}', $dir) })
    $r = Invoke-TimedWsl -Distro $WslDistro -BashCommand $bash
    $originNs = Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_ORIGIN_NS'
    $wall = if ($null -ne $originNs) { $originNs / 1e6 } else { $null }
    return [pscustomobject]@{ ExitCode = $r.ExitCode; WallMs = $wall; OriginLaunchMs = $r.ElapsedMs; StdOut = $r.StdOut; StdErr = $r.StdErr }
}

function Get-RunArguments {
    # A one-off toolbox container with the source mounted at /work, running $Command.
    param([string[]]$Command)
    switch ($Backend) {
        'wslc' { return @('run', '--rm', '-v', '.:/work', '-w', '/work', $script:ToolboxRef) + $Command }
        # The image comes from the generated wip.yml, which names the same image ID.
        'wip' { return @('run') + $Command }
        default { return @('run', '--rm', '-v', '{{SRC}}:/work', '-w', '/work', $script:ToolboxRef) + $Command }
    }
}

function Get-LifecycleArguments {
    param([ValidateSet('start', 'ready', 'remove')][string]$Step)
    switch ($Backend) {
        'wslc' {
            switch ($Step) {
                'start' { return @('run', '-d', '--name', $containerName, '-v', '.:/work', '-w', '/work', $script:ToolboxRef, 'sleep', '600') }
                'ready' { return @('exec', $containerName, 'true') }
                'remove' { return @('remove', '-f', $containerName) }
            }
        }
        'wip' {
            switch ($Step) {
                'start' { return @('up', '-d') }
                'ready' { return @('exec', 'true') }
                'remove' { return @('down') }
            }
        }
        default {
            switch ($Step) {
                'start' { return @('run', '-d', '--name', $containerName, '-v', '{{SRC}}:/work', '-w', '/work', $script:ToolboxRef, 'sleep', '600') }
                'ready' { return @('exec', $containerName, 'true') }
                'remove' { return @('rm', '-f', $containerName) }
            }
        }
    }
}

function Get-BuildArguments {
    # wslc builds from inside the context with '.', as the toolbox build does; Docker takes
    # the relative context path.
    param([bool]$NoCache)
    $flag = @()
    if ($NoCache) { $flag = @('--no-cache') }
    if ($Backend -eq 'wip') { return @('build') + $flag }
    if ($Backend -eq 'wslc') { return @('build') + $flag + @('-t', $BuildImage, '.') }
    return @('build') + $flag + @('-t', $BuildImage, 'fixture/build')
}

function Get-BuildSubDir {
    if ($Backend -eq 'wslc') { return 'fixture/build' }
    return ''
}

function Get-EngineCliPath {
    # The engine's own CLI on Windows: wip drives wslc, so a wip container is a wslc container.
    param([string]$Why)
    $engine = if ($isDocker) { Get-CliPath 'docker' } else { Get-CliPath 'wslc' }
    if (-not $engine) { throw "cannot check the $containerName container ($Why): the engine CLI was not found" }
    return $engine
}

function Test-MatrixContainerPresent {
    # Whether the harness's container exists, read from the engine's own container list.
    # Throws when the list cannot be read, so "could not tell" never reads as "not there".
    param([string]$Why)
    $listArgs = if ($isDocker) { @('ps', '-a', '--filter', "name=$containerName", '--format', '{{json .}}') } else { @('list', '--all', '--format', 'json') }
    $list = Invoke-TimedProcess -FilePath (Get-EngineCliPath -Why $Why) -ArgumentList $listArgs
    if ($list.ExitCode -ne 0) { throw "cannot check the $containerName container ($Why): the container list exited $($list.ExitCode): $(Get-Tail $list.StdErr)" }
    return (Test-MatrixContainerListed -Text $list.StdOut -Name $containerName)
}

function Remove-MatrixContainer {
    # Removes this harness's container if it exists, and does nothing when it does not, so it
    # can run before every start, before every backend stop and at the end. It uses the
    # engine's own CLI on Windows (wip drives wslc, so a wip container is a wslc container),
    # which works whichever source locations are selected or ready. A leftover container would
    # otherwise make the next start fail on its name, and Docker Desktop's stop refuses while a
    # container it does not own is running. Throws with the reason when the container is still
    # there afterwards or the list cannot be read; it never swallows a failure.
    param([string]$Why)
    # A stopped Docker Desktop runs no container, and the next start goes through this check again.
    if ($isDocker -and -not (Test-DockerReady)) { return }
    if (-not (Test-MatrixContainerPresent -Why $Why)) { return }
    $removeArgs = if ($isDocker) { @('rm', '-f', $containerName) } else { @('remove', '-f', $containerName) }
    $removed = Invoke-TimedProcess -FilePath (Get-EngineCliPath -Why $Why) -ArgumentList $removeArgs
    if (Test-MatrixContainerPresent -Why $Why) {
        throw "could not remove the leftover $containerName container ($Why): remove exited $($removed.ExitCode): $(Get-Tail ($removed.StdErr + ' ' + $removed.StdOut)). Remove it by hand and run again"
    }
    Write-Log "removed a leftover $containerName container ($Why)"
}

# --- backend infrastructure ------------------------------------------------------------------

function Start-BackendInfra {
    # -ForWsl waits until docker inside the distro reaches the engine too. Only runs from the
    # WSL source need that, so a broken WSL integration never holds up the Windows source.
    param([switch]$ForWsl)
    if ($isDocker) {
        $result = Start-DockerDesktopInfra
        if ($result.Ready -and $ForWsl) {
            $wsl = Wait-WslDockerReady -Distro $WslDistro
            return [pscustomobject]@{ Ready = $wsl.Ready; ElapsedMs = $result.ElapsedMs + $wsl.ElapsedMs; Why = $(if (-not $wsl.Ready) { "docker inside $WslDistro did not reach the engine" }) }
        }
        return [pscustomobject]@{ Ready = $result.Ready; ElapsedMs = $result.ElapsedMs; Why = $(if (-not $result.Ready) { 'Docker Desktop did not become ready' }) }
    }
    $result = Start-WslcInfra
    return [pscustomobject]@{ Ready = $result.Ready; ElapsedMs = $result.ElapsedMs; Why = $(if (-not $result.Ready) { 'WSLC did not become ready' }) }
}

function Stop-BackendInfra {
    # Our own container goes first: Docker Desktop's stop refuses while a container it did not
    # create is running, and a leftover wip-bench-matrix is not one it recognises.
    Remove-MatrixContainer -Why 'before stopping the backend'
    # The guards that refuse to reset a backend beside other containers exempt only this
    # harness's own container, not the older benchmark's wip-bench.
    if ($isDocker) { return Stop-DockerDesktopInfra -OwnedContainerName $containerName }
    return Stop-WslcInfra -OwnedContainerName $containerName
}

function Test-BackendRunning {
    # An unreadable session count counts as running, so the end of the run never terminates a
    # session the harness cannot prove it started.
    if ($isDocker) { return (Test-DockerReady) }
    return (Test-WslcSessionRunning (Get-WslcSessionCount))
}

function Restart-BackendInfra {
    # The cold-run reset: the backend's VM or session is stopped and started again, so its guest
    # page cache and running state start empty. Returns the start time, or throws.
    param([string]$SourceName)
    $stopped = Stop-BackendInfra
    if (-not $stopped.Stopped) { throw 'the backend did not stop within its timeout' }
    $started = Start-BackendInfra -ForWsl:($SourceName -eq 'wsl')
    if (-not $started.Ready) { throw "the backend did not become ready after the restart: $($started.Why)" }
    return $started.ElapsedMs
}

# --- environment -----------------------------------------------------------------------------

function Get-FileVersion {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path $Path)) { return 'not found' }
    $info = (Get-Item $Path).VersionInfo
    return "$($info.ProductVersion) (file $($info.FileVersion))"
}

function Get-HelpText {
    # A CLI's own --help output, for confirming an option exists before using it.
    param([string[]]$Arguments)
    try {
        $r = Invoke-TimedProcess -FilePath (Get-CliPath $cliName) -ArgumentList ($Arguments + '--help')
        return ($r.StdOut + "`n" + $r.StdErr)
    } catch { return '' }
}

function New-MatrixEnvironment {
    # IDictionary, not hashtable: Get-ImageFacts returns an ordered dictionary, which a
    # [hashtable] parameter does not accept.
    param([System.Collections.IDictionary]$Images = @{})
    $powerRaw = Get-Safely { (powercfg /getactivescheme 2>&1) -join ' ' }
    $wslRaw = Get-Safely { Get-WslVersionText }
    $wslconfigPath = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.wslconfig' } else { $null }
    # Read directly, not through Get-Safely: its "unavailable: ..." text is not JSON, and an
    # absent file must read as "not found", not as an invalid file.
    $settingsJson = $null
    $settingsError = $null
    try { $settingsJson = Get-DockerDesktopSettingsJson } catch { $settingsError = "unavailable: $($_.Exception.Message)" }
    $environment = [ordered]@{
        capturedAt = (Get-Date).ToString('o')
        harness    = [ordered]@{
            backend         = $Backend
            runs            = $Runs
            warmups         = $Warmups
            cache           = $Cache
            sources         = $Source
            scenarios       = $Scenarios
            concurrency     = $Concurrency
            resourceSampleSec = $ResourceSampleSec
            # Locations as categories, not paths: a path would carry the user name.
            windowsSourceDir = $(if ($PSBoundParameters.ContainsKey('WindowsSourceDir')) { 'custom' } else { 'default: %TEMP%\wip-bench-matrix' })
            wslDistro       = $(if ($PSBoundParameters.ContainsKey('WslDistro')) { 'custom' } else { 'default: Ubuntu' })
            wslSourceDir    = $(if ($PSBoundParameters.ContainsKey('WslSourceDir')) { 'custom' } else { 'default: ~/wip-bench-matrix' })
            toolboxImage    = $ToolboxImage
            buildImage      = $BuildImage
            workloadSizes   = [ordered]@{ repoFiles = 5000; smallFiles = 2000; smallFileBytes = 4096; largeFileMB = 256; testFiles = 40 }
            wipRepoCommit   = (Get-Safely { (git -C $PSScriptRoot rev-parse HEAD 2>&1) -join '' })
        }
        host       = [ordered]@{
            os                   = (Get-Safely { (Get-CimInstance Win32_OperatingSystem).Caption })
            osVersion            = (Get-Safely { (Get-CimInstance Win32_OperatingSystem).Version })
            windowsBuild         = (Get-Safely { $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'; "$($v.CurrentBuild).$($v.UBR) ($($v.DisplayVersion))" })
            # The model class, never a serial number or an asset tag.
            systemManufacturer   = (Get-Safely { (Get-CimInstance Win32_ComputerSystem).Manufacturer })
            systemModel          = (Get-Safely { (Get-CimInstance Win32_ComputerSystem).Model })
            cpu                  = (Get-Safely { (Get-CimInstance Win32_Processor | Select-Object -First 1).Name })
            cpuCores             = (Get-Safely { (Get-CimInstance Win32_Processor | Select-Object -First 1).NumberOfCores })
            cpuLogicalProcessors = (Get-Safely { (Get-CimInstance Win32_Processor | Select-Object -First 1).NumberOfLogicalProcessors })
            totalPhysicalMemoryGB = (Get-Safely { [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 2) })
            powerPlan            = (ConvertFrom-PowerCfgText $powerRaw)
            powerPlanRaw         = $powerRaw
            onBattery            = (Get-Safely { $b = Get-CimInstance Win32_Battery | Select-Object -First 1; if ($b) { $b.BatteryStatus -eq 1 } else { 'no battery' } })
            defenderRealTimeProtection = (Get-Safely { (Get-MpComputerStatus).RealTimeProtectionEnabled })
        }
        wsl        = [ordered]@{
            versionRaw = $wslRaw
            version    = (Get-WslVersionField $wslRaw)
            parsed     = $(if ($wslRaw -like 'unavailable:*') { $null } else { ConvertFrom-KeyValueText $wslRaw })
            # Only the performance settings; path-valued keys such as kernel or swapFile are left out.
            wslconfig  = (Get-Safely { if ($wslconfigPath -and (Test-Path $wslconfigPath)) { Select-WslConfigSettings (Get-Content $wslconfigPath -Raw) } else { 'absent' } })
        }
        # Whether the other backend was running too: its VM competes for the same CPU and memory.
        isolation  = [ordered]@{
            dockerDesktopRunning = (Get-Safely { [bool](Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue) })
            wslcSessions         = (Get-Safely { if (Get-CliPath 'wslc') { Get-WslcSessionCount } else { 'wslc not found' } })
        }
        images     = $Images
    }
    # Only the tools the measured backend runs; see Get-MatrixEnvironmentSections.
    foreach ($section in (Get-MatrixEnvironmentSections $Backend)) {
        switch ($section) {
            'wslc' {
                $environment.wslc = [ordered]@{
                    found       = [bool](Get-CliPath 'wslc')
                    fileVersion = (Get-Safely { Get-FileVersion (Get-CliPath 'wslc') })
                }
            }
            'wip' {
                $environment.wip = [ordered]@{
                    found       = [bool](Get-CliPath 'wip')
                    fileVersion = (Get-Safely { Get-FileVersion (Get-CliPath 'wip') })
                    versionRaw  = (Get-Safely { if (Get-CliPath 'wip') { ((wip --version 2>&1) -join ' | ') } else { 'not found' } })
                }
            }
            'dockerDesktop' {
                $environment.dockerDesktop = [ordered]@{
                    appVersion    = (Get-Safely { Get-FileVersion $dockerDesktopExe })
                    cliVersionRaw = (Get-Safely { if (Get-CliPath 'docker') { ((docker version --format '{{.Client.Version}} (client) / {{.Server.Version}} (server)' 2>&1) -join ' | ') } else { 'not found' } })
                    context       = (Get-Safely { if (Get-CliPath 'docker') { Get-DockerContextName } else { 'not found' } })
                    settingsFile  = $(if ($settingsError) { $settingsError } elseif ($settingsJson) { 'found' } else { 'not found' })
                    engine        = $(if ($settingsError) { [ordered]@{ engine = 'unknown'; evidence = $settingsError } } else { Get-DockerDesktopEngine $settingsJson })
                    settings      = (Select-DockerDesktopSettings $settingsJson)
                }
            }
        }
    }
    # String values only: sanitizing the whole text could turn true, false or null into a
    # placeholder when an identifier matches one (see ConvertTo-PublishableJson).
    (ConvertTo-PublishableJson -Json ($environment | ConvertTo-Json -Depth 8) -Identifiers $script:Identifiers) | Out-File -FilePath $environmentPath -Encoding utf8
}

function Get-WslVersionField {
    # The `WSL version` line, whatever language its label is in (it is the line whose label
    # starts with WSL); the raw text when it was not read.
    param([string]$Raw)
    if (-not $Raw -or $Raw -like 'unavailable:*') { return $Raw }
    $parsed = ConvertFrom-KeyValueText $Raw
    $key = @($parsed.Keys | Where-Object { $_ -match '^WSL\b' }) | Select-Object -First 1
    if ($key) { return $parsed[$key] }
    return 'unavailable: no WSL version line in the output'
}

function Get-WslVersionText {
    # The launcher writes UTF-16LE when redirected; see Get-WslVersionRaw in Invoke-Benchmark.ps1.
    $r = Invoke-TimedProcess -FilePath (Get-WslLauncher) -ArgumentList @('--version') -StreamEncoding ([System.Text.Encoding]::Unicode)
    return (@($r.StdOut, $r.StdErr) | Where-Object { $_ }) -join "`n"
}

function Get-ImageFacts {
    # Which bytes this run measured: image IDs and digests after the preflight build and pulls.
    $images = [ordered]@{}
    $nodeBase = (Select-String -Path (Join-Path $matrixDir 'fixture\build\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
    $rubyBase = (Select-String -Path (Join-Path $matrixDir 'toolbox\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
    $images.toolboxRef = $script:ToolboxRef
    $images.toolboxBase = $rubyBase
    $images.buildBase = $nodeBase
    if ($isDocker) {
        $images.toolbox = Get-Safely { ((docker image inspect $ToolboxImage --format '{{.Id}} {{json .RepoDigests}}' 2>&1) -join '') }
        $images.buildBaseLocal = Get-Safely { ((docker image inspect $nodeBase --format '{{.Id}} {{json .RepoDigests}}' 2>&1) -join '') }
    } else {
        $images.wslcImages = Get-Safely { ((wslc images 2>&1) -join ' | ') }
    }
    return $images
}

# --- preflight -------------------------------------------------------------------------------

function Invoke-Preflight {
    # Untimed. Builds the toolbox image, pulls the build fixture's base, and refuses to run
    # beside containers this harness did not create (see common.ps1's Assert-NoForeign*).
    if ($isDocker) {
        if (-not (Test-DockerReady)) {
            $infra = Start-BackendInfra
            if (-not $infra.Ready) { throw "Docker Desktop did not become ready for the preflight: $($infra.Why)" }
        }
        Assert-LocalDockerContext
        Assert-NoForeignDockerContainers -OwnedContainerName $containerName
        $nodeBase = (Select-String -Path (Join-Path $matrixDir 'fixture\build\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
        $pull = Invoke-TimedProcess -FilePath (Get-CliPath 'docker') -ArgumentList @('pull', $nodeBase)
        if ($pull.ExitCode -ne 0) { throw "preflight: docker pull $nodeBase failed: $(Get-Tail $pull.StdErr)" }
        $build = Invoke-TimedProcess -FilePath (Get-CliPath 'docker') -ArgumentList @('build', '-t', $ToolboxImage, (Join-Path $matrixDir 'toolbox'))
        if ($build.ExitCode -ne 0) { throw "preflight: docker build of the toolbox failed: $(Get-Tail $build.StdErr)" }
        Set-ToolboxRef -Inspect @('image', 'inspect', '--format', '{{.Id}}', $ToolboxImage)
        return
    }
    $infra = Start-WslcInfra
    if (-not $infra.Ready) { throw 'WSLC did not become ready for the preflight.' }
    Assert-NoForeignWslcContainers -OwnedContainerName $containerName
    $nodeBase = (Select-String -Path (Join-Path $matrixDir 'fixture\build\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
    $pull = Invoke-TimedProcess -FilePath (Get-CliPath 'wslc') -ArgumentList @('pull', $nodeBase)
    if ($pull.ExitCode -ne 0) { throw "preflight: wslc pull $nodeBase failed: $(Get-Tail $pull.StdErr)" }
    # From inside the context, passing '.': wslc build crashes on an absolute context path
    # (wip itself works around it the same way; see CliContext.cs).
    $build = Invoke-TimedProcess -FilePath (Get-CliPath 'wslc') -ArgumentList @('build', '-t', $ToolboxImage, '.') -WorkingDirectory (Join-Path $matrixDir 'toolbox')
    if ($build.ExitCode -ne 0) { throw "preflight: wslc build of the toolbox failed: $(Get-Tail $build.StdErr)" }
    Set-ToolboxRef -Inspect @('inspect', '--type', 'image', '--format', 'json', $ToolboxImage)
}

function Set-ToolboxRef {
    # Pins the toolbox to the image ID just built, for every later call of every backend, and
    # writes the same ID and the -BuildImage tag into the wip.yml each source location gets.
    # Throws when the ID cannot be read: running by tag could compare different images.
    param([string[]]$Inspect)
    $engine = if ($isDocker) { Get-CliPath 'docker' } else { Get-CliPath 'wslc' }
    $inspected = Invoke-TimedProcess -FilePath $engine -ArgumentList $Inspect
    if ($inspected.ExitCode -ne 0) { throw "preflight: could not read the toolbox image ID ($(Split-Path -Leaf $engine) $($Inspect -join ' ') exited $($inspected.ExitCode)): $(Get-Tail $inspected.StdErr)" }
    try { $script:ToolboxRef = Get-ImageIdFromInspect $inspected.StdOut }
    catch { throw "preflight: could not read the toolbox image ID: $($_.Exception.Message)" }
    $script:WipYmlText = New-MatrixWipYml -Template (Get-Content -Path (Join-Path $matrixDir 'wip.yml') -Raw) -ToolboxImage $script:ToolboxRef -BuildImage $BuildImage
    Write-Log "toolbox image pinned to $($script:ToolboxRef)"
}

function Initialize-Source {
    # Copies the fixture to the source location, then proves the backend sees it through the
    # mount before writing anything into it: a bind mount that silently comes up empty would
    # otherwise generate the fixture into the container's own filesystem and measure that.
    # Returns $null when ready, or the reason the location is N/A.
    param([string]$SourceName)
    $token = [guid]::NewGuid().ToString('n')
    if ($SourceName -eq 'windows') {
        # Never replace files in a directory this harness did not create; see Get-SourceDirRefusal.
        $refusal = Get-SourceDirRefusal -Path $WindowsSourceDir
        if ($refusal) { return $refusal }
        try {
            New-Item -ItemType Directory -Path $WindowsSourceDir -Force -ErrorAction Stop | Out-Null
            Set-Content -Path (Join-Path $WindowsSourceDir $MatrixOwnerMarker) -Value 'created by Invoke-BackendMatrix.ps1' -Encoding ascii -ErrorAction Stop
            Remove-Item -Path (Join-Path $WindowsSourceDir 'fixture') -Recurse -Force -ErrorAction SilentlyContinue
            Copy-Item -Path (Join-Path $matrixDir 'fixture') -Destination (Join-Path $WindowsSourceDir 'fixture') -Recurse -ErrorAction Stop
            # UTF-8 without a byte order mark, which Windows PowerShell 5.1's Set-Content would add.
            [System.IO.File]::WriteAllText((Join-Path $WindowsSourceDir 'wip.yml'), $script:WipYmlText, (New-Object System.Text.UTF8Encoding($false)))
            Set-Content -Path (Join-Path $WindowsSourceDir '.wipbench-sentinel') -Value $token -NoNewline -Encoding ascii -ErrorAction Stop
        } catch { return "could not copy the fixture into the Windows source location: $($_.Exception.Message)" }
    } else {
        if ($script:wslUnavailable) { return $script:wslUnavailable }
        $dir = ConvertTo-BashSingleQuoted $script:wslSourceAbs
        $fixture = ConvertTo-BashSingleQuoted (ConvertTo-WslPath (Join-Path $matrixDir 'fixture'))
        $generated = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-wip-' + [guid]::NewGuid().ToString('n') + '.yml')
        [System.IO.File]::WriteAllText($generated, $script:WipYmlText, (New-Object System.Text.UTF8Encoding($false)))
        $wipYml = ConvertTo-BashSingleQuoted (ConvertTo-WslPath $generated)
        $copy = Invoke-TimedWsl -Distro $WslDistro -BashCommand ((New-WslClaimCommand -Dir $script:wslSourceAbs) + " && rm -rf $dir/fixture && cp -r $fixture $dir/fixture && cp $wipYml $dir/wip.yml && printf %s $token > $dir/.wipbench-sentinel")
        Remove-Item -Path $generated -Force -ErrorAction SilentlyContinue
        if ($copy.ExitCode -eq 98) { return "the WSL source directory is not empty and was not created by this harness (no $MatrixOwnerMarker); choose a new or empty -WslSourceDir" }
        if ($copy.ExitCode -ne 0) { return "could not copy the fixture into the WSL source location: $(Get-Tail $copy.StdErr)" }
        if (-not $isDocker) {
            $probe = Invoke-TimedWsl -Distro $WslDistro -BashCommand "command -v $wslCliName"
            if ($probe.ExitCode -ne 0) { return "$wslCliName is not reachable from $WslDistro (Windows interop PATH)" }
        } else {
            $probe = Invoke-TimedWsl -Distro $WslDistro -BashCommand 'command -v docker'
            if ($probe.ExitCode -ne 0) { return "docker is not available inside $WslDistro (Docker Desktop's WSL integration is off for this distro)" }
            if (-not (Wait-WslDockerReady -Distro $WslDistro).Ready) { return "docker inside $WslDistro does not reach Docker Desktop's engine (check the WSL integration for this distro)" }
            # The same engine from both sides: a docker context, DOCKER_HOST or a daemon of the
            # distro's own would otherwise be measured under Docker Desktop's name.
            $windowsEngine = Invoke-TimedProcess -FilePath (Get-CliPath 'docker') -ArgumentList @('info', '--format', '{{.ID}}') -TimeoutSec 60
            $wslEngine = Invoke-TimedWsl -Distro $WslDistro -BashCommand "docker info --format '{{.ID}}'" -TimeoutSec 60
            $engineWhy = Compare-DockerEngineIdentity -Windows $windowsEngine -Wsl $wslEngine
            if ($engineWhy) { return $engineWhy }
        }
    }
    $seen = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('cat', '/work/.wipbench-sentinel'))
    if ($seen.ExitCode -ne 0 -or -not ($seen.StdOut -match [regex]::Escape($token))) {
        return "the backend did not see the source location through its bind mount (sentinel not found; exit $($seen.ExitCode): $(Get-Tail ($seen.StdErr + ' ' + $seen.StdOut))). Not substituted"
    }
    Write-Log "preparing the fixture in the $SourceName source location (untimed)"
    $prepare = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'prepare'))
    if ($prepare.ExitCode -ne 0) { return "fixture preparation failed (exit $($prepare.ExitCode)): $(Get-Tail $prepare.StdErr)" }
    # Package caches only for the warm package installs that will run, each on its own: a
    # registry outage makes only that scenario's warm runs N/A (Invoke-MatrixCombination).
    if ($Cache -contains 'warm') {
        foreach ($seed in @(@{ scenario = 'bundle-install'; workload = 'seed-ruby' }, @{ scenario = 'npm-install'; workload = 'seed-node' })) {
            if ($Scenarios -notcontains $seed.scenario) { continue }
            Write-Log "seeding the $($seed.scenario) warm cache in the $SourceName source location (untimed; downloads once)"
            $seeded = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', $seed.workload))
            if ($seeded.ExitCode -ne 0) {
                $script:SeedFailures["$SourceName|$($seed.scenario)"] = "seeding the warm package cache failed (exit $($seeded.ExitCode)): $(Get-Tail $seeded.StdErr)"
                Write-Log "$($seed.scenario) warm in $SourceName is N/A: $($script:SeedFailures["$SourceName|$($seed.scenario)"])"
            }
        }
    }
    return $null
}

function Get-SourceReadiness {
    # Initialize-Source, with anything it throws turned into that source location's N/A
    # reason, so one location's setup never stops the other.
    param([string]$SourceName)
    try { return (Initialize-Source $SourceName) }
    catch { return "source setup failed: $($_.Exception.Message)" }
}

# --- one timed run ---------------------------------------------------------------------------

function Add-CallRow {
    # Records one call. A run is ok when the CLI exited 0, its wall time was read, and, when
    # the call ran a workload, the workload reported its own time.
    param([string]$SourceName, [string]$Scenario, [string]$Metric, [string]$CacheState, [int]$RunNumber,
        $Result, [bool]$ExpectInner, $InfraStartMs = $null, [string]$Note = '', [string]$Failure = '')
    # -Failure fails a call whose exit code says it succeeded (wip down exits 0 either way).
    $inner = Get-MarkerValue -Text $Result.StdOut -Name 'WIPBENCH_INNER_MS'
    $why = if ($Failure) { $Failure } else { Get-CallFailure -Result $Result -ExpectInner $ExpectInner }
    $ok = -not $why
    if (-not $ok) {
        $Note = "$Note ${why}: $(Get-Tail ($Result.StdErr + ' ' + $Result.StdOut))".Trim()
    }
    $overhead = $null
    if ($null -ne $inner -and $null -ne $Result.WallMs) { $overhead = $Result.WallMs - $inner }
    Add-MatrixRow @{
        source = $SourceName; scenario = $Scenario; metric = $Metric; cache = $CacheState; run = $RunNumber
        status = $(if ($ok) { 'ok' } else { 'failed' })
        wall_ms = $Result.WallMs; inner_ms = $inner; overhead_ms = $overhead
        origin_launch_ms = $Result.OriginLaunchMs; infra_start_ms = $InfraStartMs; exit_code = $Result.ExitCode; note = $Note
    }
}

function Invoke-LifecycleRun {
    # container-ready runs from the start command until the first successful exec, polled every
    # 100 ms, in the shell the calls are made from: PowerShell for the Windows source, and one
    # bash loop inside the distro for the WSL source, so the WSL launcher's start-up is not
    # counted once per probe.
    param([string]$SourceName, [string]$CacheState, [int]$RunNumber, $InfraStartMs, [bool]$Record = $true)
    Remove-MatrixContainer -Why 'before container-lifecycle'
    $ready = $null
    if ($SourceName -eq 'windows') {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $start = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'start')
        if ($start.ExitCode -eq 0) {
            while ($clock.Elapsed.TotalSeconds -lt $ReadyTimeoutSec) {
                $probe = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'ready')
                if ($probe.ExitCode -eq 0) { $ready = $clock.Elapsed.TotalMilliseconds; break }
                Start-Sleep -Milliseconds 100
            }
        }
        $clock.Stop()
    } else {
        $dir = $script:wslSourceAbs
        $bash = New-WslReadyCommand -Dir $dir -Cli $wslCliName -TimeoutSec $ReadyTimeoutSec `
            -StartArguments @(Get-LifecycleArguments 'start' | ForEach-Object { $_.Replace('{{SRC}}', $dir) }) `
            -ReadyArguments @(Get-LifecycleArguments 'ready' | ForEach-Object { $_.Replace('{{SRC}}', $dir) })
        $r = Invoke-TimedWsl -Distro $WslDistro -BashCommand $bash
        $originNs = Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_ORIGIN_NS'
        $readyNs = Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_READY_NS'
        $start = [pscustomobject]@{ ExitCode = $r.ExitCode; WallMs = $(if ($null -ne $originNs) { $originNs / 1e6 } else { $null }); OriginLaunchMs = $r.ElapsedMs; StdOut = $r.StdOut; StdErr = $r.StdErr }
        if ($null -ne $readyNs) { $ready = $readyNs / 1e6 }
    }
    $remove = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'remove')
    # Checked untimed, after the call: an exit code 0 is not proof (wip down exits 0 even when
    # it removed nothing).
    $removeFailure = ''
    if ($remove.ExitCode -eq 0) {
        try { if (Test-MatrixContainerPresent -Why 'after container-remove') { $removeFailure = 'exit 0, but the container still exists' } }
        catch { $removeFailure = $_.Exception.Message }
    }
    $readyResult = [pscustomobject]@{ ExitCode = $(if ($null -ne $ready) { 0 } else { 1 }); WallMs = $ready; OriginLaunchMs = $null; StdOut = ''; StdErr = $(if ($null -eq $ready) { "not ready within $ReadyTimeoutSec s" } else { '' }) }
    if ($Record) {
        Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-start' -CacheState $CacheState -RunNumber $RunNumber -Result $start -ExpectInner $false -InfraStartMs $InfraStartMs
        Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-ready' -CacheState $CacheState -RunNumber $RunNumber -Result $readyResult -ExpectInner $false -InfraStartMs $InfraStartMs -Note 'start command until the first successful exec, polled every 100 ms'
        Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-remove' -CacheState $CacheState -RunNumber $RunNumber -Result $remove -ExpectInner $false -InfraStartMs $InfraStartMs -Failure $removeFailure
    }
    foreach ($check in @(@{ r = $start; f = '' }, @{ r = $readyResult; f = '' }, @{ r = $remove; f = $removeFailure })) {
        $failure = Format-CallFailure -Result $check.r -ExpectInner $false -Failure $check.f
        if ($failure) { return $failure }
    }
    return $null
}

function Invoke-ConcurrentRun {
    # $Concurrency test-run calls released together. Each job does its PowerShell start-up
    # first, signals that it is ready, and waits for the release; each call is then timed by
    # itself (Stopwatch timestamps on Windows, which share one system-wide counter, or
    # date +%s%N inside the distro), and the wall time runs from the first call's start to the
    # last call's end. Job start-up is never inside it. inner_ms is the slowest container's own
    # test time.
    param([string]$SourceName, [int]$RunNumber, [bool]$Record = $true)
    $sync = Join-Path ([System.IO.Path]::GetTempPath()) ('wipbench-sync-' + [guid]::NewGuid().ToString('n'))
    New-Item -ItemType Directory -Path $sync | Out-Null
    $releaseTimeoutSec = 300
    $jobs = @()
    try {
        for ($i = 0; $i -lt $Concurrency; $i++) {
            $jobs += Start-Job -ScriptBlock {
                param($root, $sync, $index, $sourceName, $arguments, $windowsDir, $wslDir, $distro, $cli, $wslCli, $timeoutSec)
                . (Join-Path $root 'common.ps1')
                if ($sourceName -eq 'windows') {
                    $resolved = @($arguments | ForEach-Object { $_.Replace('{{SRC}}', $windowsDir) })
                    $path = (Get-Command $cli -CommandType Application | Select-Object -First 1).Source
                } else {
                    $bash = New-WslSpanCommand -Dir $wslDir -Cli $wslCli -Arguments @($arguments | ForEach-Object { $_.Replace('{{SRC}}', $wslDir) })
                }
                New-Item -ItemType File -Path (Join-Path $sync "ready-$index") | Out-Null
                $wait = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not (Test-Path (Join-Path $sync 'go'))) {
                    if ($wait.Elapsed.TotalSeconds -gt $timeoutSec) { return [pscustomobject]@{ ExitCode = -1; StdOut = ''; StdErr = 'never released'; Start = $null; End = $null } }
                    Start-Sleep -Milliseconds 5
                }
                if ($sourceName -eq 'windows') {
                    $t0 = [System.Diagnostics.Stopwatch]::GetTimestamp()
                    $r = Invoke-TimedProcess -FilePath $path -ArgumentList $resolved -WorkingDirectory $windowsDir
                    $t1 = [System.Diagnostics.Stopwatch]::GetTimestamp()
                    return [pscustomobject]@{ ExitCode = $r.ExitCode; StdOut = $r.StdOut; StdErr = $r.StdErr; Start = [double]$t0; End = [double]$t1 }
                }
                $r = Invoke-TimedWsl -Distro $distro -BashCommand $bash
                [pscustomobject]@{ ExitCode = $r.ExitCode; StdOut = $r.StdOut; StdErr = $r.StdErr; Start = $null; End = $null }
            } -ArgumentList $PSScriptRoot, $sync, $i, $SourceName, (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'test-run')), $WindowsSourceDir, $script:wslSourceAbs, $WslDistro, $cliName, $wslCliName, $releaseTimeoutSec
        }
        $readyClock = [System.Diagnostics.Stopwatch]::StartNew()
        $readyCount = 0
        while ($readyClock.Elapsed.TotalSeconds -lt $releaseTimeoutSec) {
            $readyCount = @(Get-ChildItem -Path $sync -Filter 'ready-*').Count
            if ($readyCount -ge $Concurrency -or @($jobs | Where-Object { $_.State -in @('Completed', 'Failed', 'Stopped') }).Count -gt 0) { break }
            Start-Sleep -Milliseconds 20
        }
        # Released even when not every job is ready, so none is left waiting; such a run is failed.
        New-Item -ItemType File -Path (Join-Path $sync 'go') | Out-Null
        $results = @($jobs | Wait-Job | Receive-Job)
    } finally {
        $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $sync -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($SourceName -eq 'windows') {
        $starts = @($results | ForEach-Object { $_.Start } | Where-Object { $null -ne $_ })
        $ends = @($results | ForEach-Object { $_.End } | Where-Object { $null -ne $_ })
        $unitsPerMs = [System.Diagnostics.Stopwatch]::Frequency / 1000.0
    } else {
        $starts = @($results | ForEach-Object { Get-MarkerValue -Text $_.StdOut -Name 'WIPBENCH_START_NS' } | Where-Object { $null -ne $_ })
        $ends = @($results | ForEach-Object { Get-MarkerValue -Text $_.StdOut -Name 'WIPBENCH_END_NS' } | Where-Object { $null -ne $_ })
        $unitsPerMs = 1e6
    }
    $wall = Get-SpanMs -Starts $starts -Ends $ends -UnitsPerMs $unitsPerMs -Expected $Concurrency
    $failed = @($results | Where-Object { $_.ExitCode -ne 0 })
    $inners = @($results | ForEach-Object { Get-MarkerValue -Text $_.StdOut -Name 'WIPBENCH_INNER_MS' } | Where-Object { $null -ne $_ })
    $slowest = if ($inners.Count -eq $Concurrency) { ($inners | Measure-Object -Maximum).Maximum } else { $null }
    $stderr = (($failed | ForEach-Object { $_.StdErr }) -join ' ')
    if ($readyCount -lt $Concurrency) { $stderr = "only $readyCount of $Concurrency jobs were ready to be released together. $stderr" }
    $combined = [pscustomobject]@{
        ExitCode = $(if ($readyCount -lt $Concurrency) { -1 } elseif ($failed.Count -eq 0) { 0 } else { $failed[0].ExitCode }); WallMs = $wall; OriginLaunchMs = $null
        StdOut = $(if ($null -ne $slowest) { "WIPBENCH_INNER_MS=$($slowest.ToString([System.Globalization.CultureInfo]::InvariantCulture))" } else { '' })
        StdErr = $stderr
    }
    if ($Record) { Add-CallRow -SourceName $SourceName -Scenario 'concurrent-test-run' -Metric 'concurrent-test-run' -CacheState 'warm' -RunNumber $RunNumber -Result $combined -ExpectInner $true -Note "$Concurrency calls released together; first start to last end" }
    return (Format-CallFailure -Result $combined -ExpectInner $true)
}

function Invoke-ScenarioRun {
    # Returns why the run failed, or $null; with -Record $false (a warm-up) nothing is written,
    # and the caller decides what a failure means.
    param([string]$Scenario, [string]$SourceName, [string]$CacheState, [int]$RunNumber, [bool]$Record = $true)
    $infraMs = $null
    $restartsBackend = $CacheState -eq 'cold' -and $Scenario -notin @('image-build', 'bundle-install', 'npm-install')
    if ($restartsBackend) {
        try { $infraMs = Restart-BackendInfra -SourceName $SourceName }
        catch {
            if ($Record) {
                foreach ($metric in (Get-ScenarioMetrics $Scenario)) {
                    Add-MatrixRow @{ source = $SourceName; scenario = $Scenario; metric = $metric; cache = $CacheState; run = $RunNumber; status = 'failed'; note = "cold reset failed: $($_.Exception.Message)" }
                }
            }
            return "cold reset failed: $($_.Exception.Message)"
        }
    }
    $runId = "$Scenario-$SourceName-$CacheState-$RunNumber"
    switch ($Scenario) {
        'cli-startup' {
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments @('--help')
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $false -Note "$cliName --help" }
            return (Format-CallFailure -Result $r -ExpectInner $false)
        }
        'container-lifecycle' { return (Invoke-LifecycleRun -SourceName $SourceName -CacheState $CacheState -RunNumber $RunNumber -InfraStartMs $infraMs -Record $Record) }
        'image-build' {
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-BuildArguments -NoCache ($CacheState -eq 'cold')) -SubDir (Get-BuildSubDir)
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $false }
            return (Format-CallFailure -Result $r -ExpectInner $false)
        }
        'concurrent-test-run' { return (Invoke-ConcurrentRun -SourceName $SourceName -RunNumber $RunNumber -Record $Record) }
        default {
            $command = @('node', '/opt/wipbench/inner.mjs', $Scenario, $runId)
            if ($Scenario -in @('bundle-install', 'npm-install')) { $command += $CacheState }
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments $command)
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $true -InfraStartMs $infraMs }
            # Untimed and in its own container: removing node_modules or a worktree must not be
            # counted as the timed call's overhead.
            $clean = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'cleanup', $runId))
            if ($clean.ExitCode -ne 0) { Write-Log "cleanup of $runId failed (exit $($clean.ExitCode)): $(Get-Tail $clean.StdErr)" }
            return (Format-CallFailure -Result $r -ExpectInner $true)
        }
    }
}

function Invoke-MatrixCombination {
    # One scenario, source location and cache state: the warm-ups, then -Runs timed runs. A
    # failed warm-up leaves the warm state unreached, so this combination is N/A with the
    # reason and nothing of it is timed; a failed timed run is a failed row. Neither stops the
    # other combinations.
    param([string]$Scenario, [string]$SourceName, [string]$CacheState)
    Write-Log "=== $Scenario source=$SourceName cache=$CacheState ==="
    $seedFailure = $script:SeedFailures["$SourceName|$Scenario"]
    if ($CacheState -eq 'warm' -and $seedFailure) {
        Add-NaRows -Scenario $Scenario -SourceName $SourceName -Reason $seedFailure -Caches @($CacheState)
        return
    }
    if ($CacheState -ne 'cold') {
        $warmupFailure = $null
        for ($w = 1; $w -le $Warmups -and -not $warmupFailure; $w++) {
            try { $failure = Invoke-ScenarioRun -Scenario $Scenario -SourceName $SourceName -CacheState $CacheState -RunNumber 0 -Record $false }
            catch { $failure = "harness error: $($_.Exception.Message)" }
            if ($failure) { $warmupFailure = "warm-up $w of $Warmups failed, so the warm state was not reached: $failure" }
        }
        if ($warmupFailure) {
            Write-Log "$Scenario source=$SourceName cache=$CacheState is N/A: $warmupFailure"
            Add-NaRows -Scenario $Scenario -SourceName $SourceName -Reason $warmupFailure -Caches @($CacheState)
            return
        }
    }
    for ($run = 1; $run -le $Runs; $run++) {
        try { $null = Invoke-ScenarioRun -Scenario $Scenario -SourceName $SourceName -CacheState $CacheState -RunNumber $run }
        catch {
            foreach ($metric in (Get-ScenarioMetrics $Scenario)) {
                Add-MatrixRow @{ source = $SourceName; scenario = $Scenario; metric = $metric; cache = $CacheState; run = $run; status = 'failed'; note = "harness error: $($_.Exception.Message)" }
            }
        }
    }
}

function Get-ColdBuildUnsupportedReason {
    # Cold builds need a way to bypass the build cache. Docker's build has --no-cache; for wslc
    # and wip the option is used only when the installed CLI's own help lists it.
    if ($isDocker) { return $null }
    $help = Get-HelpText @('build')
    if (Test-HelpListsOption -HelpText $help -Option '--no-cache') { return $null }
    return "$cliName build --help does not list --no-cache, and this harness does not clear the build cache another way (it would touch images it did not create)"
}

# --- resources -------------------------------------------------------------------------------

function Wait-ContainerReady {
    # Until an exec in the harness's container succeeds, from the Windows source; throws after
    # -ReadyTimeoutSec.
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $ReadyTimeoutSec) {
        if ((Invoke-BackendCall -SourceName 'windows' -Arguments (Get-LifecycleArguments 'ready')).ExitCode -eq 0) { return }
        Start-Sleep -Milliseconds 100
    }
    throw "the idle container did not accept an exec within $ReadyTimeoutSec s"
}

function Invoke-ResourceRound {
    # Each phase is sampled only once its state is reached: the backend stopped, the backend
    # ready, the container accepting an exec, and the workload's load loop running (it writes a
    # signal file through the mount when the loop starts). Start-up never falls inside a phase.
    param([int]$Round)
    $pattern = if ($isDocker) { 'Docker Desktop|com\.docker' } else { 'wslservice|wslcsession|wslrelay|wslhost' }
    $sample = {
        param($phase)
        $p = Start-HostSampler -CsvPath $samplesCsv -Config $Backend -Phase $phase -Round $Round -DurationSec $ResourceSampleSec -ProcessPattern $pattern
        Start-Sleep -Seconds ($ResourceSampleSec + 1)
        $p | Wait-Process -ErrorAction SilentlyContinue
    }
    $stopped = Stop-BackendInfra
    if (-not $stopped.Stopped) { throw 'the backend did not stop for the baseline phase' }
    & $sample 'baseline'
    $started = Start-BackendInfra
    if (-not $started.Ready) { throw "the backend did not start for the backend_idle phase: $($started.Why)" }
    & $sample 'backend_idle'
    Remove-MatrixContainer -Why 'before container_idle'
    $start = Invoke-BackendCall -SourceName 'windows' -Arguments (Get-LifecycleArguments 'start')
    if ($start.ExitCode -ne 0) { throw "the idle container did not start: $(Get-Tail $start.StdErr)" }
    Wait-ContainerReady
    & $sample 'container_idle'
    Remove-MatrixContainer -Why 'after container_idle'
    # The active phase: one container running inner.mjs's CPU and file loop. The loop runs
    # longer than the sampling, which starts only when the loop has signalled that it runs.
    $signal = '.wipbench-active-' + [guid]::NewGuid().ToString('n')
    $signalPath = Join-Path $WindowsSourceDir $signal
    $activeSec = [math]::Ceiling($ResourceSampleSec) + 15
    $job = Start-Job -ScriptBlock {
        param($root, $arguments, $windowsDir, $cli)
        . (Join-Path $root 'common.ps1')
        $path = (Get-Command $cli -CommandType Application | Select-Object -First 1).Source
        Invoke-TimedProcess -FilePath $path -ArgumentList @($arguments | ForEach-Object { $_.Replace('{{SRC}}', $windowsDir) }) -WorkingDirectory $windowsDir
    } -ArgumentList $PSScriptRoot, (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'active', "$activeSec", $signal)), $WindowsSourceDir, $cliName
    try {
        $waitClock = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not (Test-Path $signalPath)) {
            if ($job.State -in @('Completed', 'Failed', 'Stopped')) { break }
            if ($waitClock.Elapsed.TotalSeconds -gt ($ReadyTimeoutSec + 120)) { break }
            Start-Sleep -Milliseconds 100
        }
        if (-not (Test-Path $signalPath)) {
            $early = $job | Wait-Job -Timeout ($activeSec + 60) | Receive-Job
            throw "the active workload did not signal that its load started: $(Get-Tail ($early.StdErr + ' ' + $early.StdOut))"
        }
        & $sample 'active'
        $active = $job | Wait-Job | Receive-Job
        if ($active.ExitCode -ne 0) { throw "the active workload failed: $(Get-Tail $active.StdErr)" }
    } finally {
        $job | Remove-Job -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $signalPath -Force -ErrorAction SilentlyContinue
    }
}

# --- main ------------------------------------------------------------------------------------

$script:wslUnavailable = $null
$backendWasRunning = $false
$exitedCleanly = $false
try { Set-SystemAwake } catch { }
try {
    Write-Log "backend matrix: backend=$Backend runs=$Runs cache=$($Cache -join ',') source=$($Source -join ',') scenarios=$($Scenarios -join ',')"
    $reason = Get-BackendAvailability
    if ($reason) {
        Write-Log "backend $Backend is not available: $reason. Recording N/A, measuring nothing."
        foreach ($scenario in $Scenarios) { foreach ($sourceName in $Source) { Add-NaRows -Scenario $scenario -SourceName $sourceName -Reason $reason } }
        New-MatrixEnvironment
        $exitedCleanly = $true
        return
    }

    if ($Source -contains 'wsl') {
        try {
            $homeResult = Invoke-TimedWsl -Distro $WslDistro -BashCommand 'printf %s $HOME'
            if ($homeResult.ExitCode -ne 0 -or -not $homeResult.StdOut) { throw "the $WslDistro distro did not start (exit $($homeResult.ExitCode)): $(Get-Tail $homeResult.StdErr)" }
            $script:wslSourceAbs = if ($WslSourceDir.StartsWith('/')) { $WslSourceDir } else { "$($homeResult.StdOut.Trim())/$WslSourceDir" }
        } catch {
            $script:wslUnavailable = "WSL source location unavailable: $($_.Exception.Message)"
        }
    }

    $backendWasRunning = Test-BackendRunning
    try { Invoke-Preflight }
    catch {
        $preflightFailure = "preflight failed: $($_.Exception.Message)"
        Write-Log "$preflightFailure. Recording N/A, measuring nothing."
        foreach ($scenario in $Scenarios) { foreach ($sourceName in $Source) { Add-NaRows -Scenario $scenario -SourceName $sourceName -Reason $preflightFailure } }
        New-MatrixEnvironment
        $exitedCleanly = $true
        return
    }
    New-MatrixEnvironment -Images (Get-ImageFacts)
    Write-Log "environment.json written to $environmentPath"

    $readySources = @()
    foreach ($sourceName in $Source) {
        $why = Get-SourceReadiness $sourceName
        if ($why) {
            Write-Log "source $sourceName is N/A: $why"
            foreach ($scenario in $Scenarios) { if ($scenario -ne 'resources') { Add-NaRows -Scenario $scenario -SourceName $sourceName -Reason $why } }
        } else {
            $readySources += $sourceName
        }
    }

    foreach ($scenario in ($Scenarios | Where-Object { $_ -ne 'resources' })) {
        $caches = Get-ScenarioCaches $scenario
        if ($caches.Count -eq 0) { Write-Log "$scenario has no cache state in -Cache $($Cache -join ','); skipped"; continue }
        foreach ($sourceName in $readySources) {
            foreach ($cacheState in $caches) {
                if ($scenario -eq 'image-build' -and $cacheState -eq 'cold') {
                    $why = Get-ColdBuildUnsupportedReason
                    if ($why) { Add-NaRows -Scenario $scenario -SourceName $sourceName -Reason $why -Caches @('cold'); continue }
                }
                Invoke-MatrixCombination -Scenario $scenario -SourceName $sourceName -CacheState $cacheState
            }
        }
    }

    if ($Scenarios -contains 'resources') {
        if ($readySources -notcontains 'windows') {
            Add-NaRows -Scenario 'resources' -SourceName 'windows' -Reason 'the resource phases run from the Windows source location, which is N/A or not selected'
        } else {
            for ($round = 1; $round -le $Runs; $round++) {
                Write-Log "=== resources round $round ==="
                try { Invoke-ResourceRound -Round $round }
                catch { Add-MatrixRow @{ source = 'windows'; scenario = 'resources'; cache = 'n/a'; run = $round; status = 'failed'; note = "resource round failed: $($_.Exception.Message)" } }
            }
        }
    }
    $exitedCleanly = $true
} finally {
    if (-not $reason) {
        # Reported, never swallowed: a container left behind affects the next run.
        try { Remove-MatrixContainer -Why 'end of run' }
        catch { Write-Log "CLEANUP FAILED: $($_.Exception.Message)"; Write-Warning "cleanup failed: $($_.Exception.Message)" }
        # Leave the backend as it was found: stopped if it was stopped before the run.
        if (-not $backendWasRunning) {
            try {
                $stopped = Stop-BackendInfra
                if (-not $stopped.Stopped) { throw 'the backend did not stop within its timeout' }
            } catch { Write-Log "CLEANUP FAILED: stopping the backend: $($_.Exception.Message)"; Write-Warning "cleanup failed: stopping the backend: $($_.Exception.Message)" }
        }
    }
    if (Test-Path $runsCsv) {
        $rows = @(Import-Csv $runsCsv)
        $samples = if (Test-Path $samplesCsv) { @(Import-Csv $samplesCsv) } else { @() }
        $environments = if (Test-Path $environmentPath) { @(Get-Content $environmentPath -Raw | ConvertFrom-Json) } else { @() }
        Protect-Output (ConvertTo-MatrixMarkdown -Rows $rows -Samples $samples -Environments $environments) | Out-File -FilePath $reportPath -Encoding utf8
        Write-Log "report.md written to $reportPath"
        # The same check Protect-MatrixResults.ps1 -Check runs before publishing.
        $leftovers = 0
        foreach ($file in (Get-ChildItem -Path $OutDir -File)) {
            $leftovers += @(Find-PrivateContent -Text (Get-Content -Path $file.FullName -Raw) -IsJson ($file.Extension -eq '.json') -Identifiers $script:Identifiers).Count
        }
        Write-Log "publishable check: $leftovers line(s) still match a private pattern$(if ($leftovers) { '; run Protect-MatrixResults.ps1 before publishing' })"
    }
    try { Reset-SystemAwake } catch { }
    Write-Log "done$(if (-not $exitedCleanly) { ' (stopped early)' })"
}
