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

$known = @($MatrixScenarioCaches.Keys) + 'resources'
$unknown = @($Scenarios | Where-Object { $_ -notin $known })
if ($unknown.Count -gt 0) { throw "Unknown scenario(s): $($unknown -join ', '). Known: $($known -join ', ')." }

$matrixDir = (Resolve-Path (Join-Path $PSScriptRoot '..\matrix')).Path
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

function Get-CliPath {
    param([string]$Name)
    $command = Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    return $null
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

function Invoke-BackendCall {
    # Runs `<cli> <arguments>` with the source location as the working directory. From the WSL
    # source the call is made inside the distro and timed there, so wall time excludes the WSL
    # launcher; the launcher-inclusive time is kept as OriginLaunchMs. '{{SRC}}' in an argument
    # becomes the source location's absolute path.
    param([string]$SourceName, [string[]]$Arguments)
    $dir = Get-SourceDir $SourceName
    if ($SourceName -eq 'windows') {
        $resolved = @($Arguments | ForEach-Object { $_.Replace('{{SRC}}', $dir) })
        $r = Invoke-TimedProcess -FilePath (Get-CliPath $cliName) -ArgumentList $resolved -WorkingDirectory $dir
        return [pscustomobject]@{ ExitCode = $r.ExitCode; WallMs = $r.ElapsedMs; OriginLaunchMs = $null; StdOut = $r.StdOut; StdErr = $r.StdErr }
    }
    $quoted = @($Arguments | ForEach-Object { ConvertTo-BashSingleQuoted ($_.Replace('{{SRC}}', $dir)) })
    $bash = "cd $(ConvertTo-BashSingleQuoted $dir) && s=`$(date +%s%N); $wslCliName $($quoted -join ' '); rc=`$?; e=`$(date +%s%N); echo; echo WIPBENCH_ORIGIN_NS=`$((e-s)); exit `$rc"
    $r = Invoke-TimedWsl -Distro $WslDistro -BashCommand $bash
    $originNs = Get-MarkerValue -Text $r.StdOut -Name 'WIPBENCH_ORIGIN_NS'
    $wall = if ($null -ne $originNs) { $originNs / 1e6 } else { $null }
    return [pscustomobject]@{ ExitCode = $r.ExitCode; WallMs = $wall; OriginLaunchMs = $r.ElapsedMs; StdOut = $r.StdOut; StdErr = $r.StdErr }
}

function Get-RunArguments {
    # A one-off toolbox container with the source mounted at /work, running $Command.
    param([string[]]$Command)
    switch ($Backend) {
        'wslc' { return @('run', '--rm', '-v', '.:/work', '-w', '/work', $ToolboxImage) + $Command }
        'wip' { return @('run') + $Command }
        default { return @('run', '--rm', '-v', '{{SRC}}:/work', '-w', '/work', $ToolboxImage) + $Command }
    }
}

function Get-LifecycleArguments {
    param([ValidateSet('start', 'ready', 'remove')][string]$Step)
    switch ($Backend) {
        'wslc' {
            switch ($Step) {
                'start' { return @('run', '-d', '--name', $containerName, '-v', '.:/work', '-w', '/work', $ToolboxImage, 'sleep', '600') }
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
                'start' { return @('run', '-d', '--name', $containerName, '-v', '{{SRC}}:/work', '-w', '/work', $ToolboxImage, 'sleep', '600') }
                'ready' { return @('exec', $containerName, 'true') }
                'remove' { return @('rm', '-f', $containerName) }
            }
        }
    }
}

function Get-BuildArguments {
    param([bool]$NoCache)
    $flag = @()
    if ($NoCache) { $flag = @('--no-cache') }
    if ($Backend -eq 'wip') { return @('build') + $flag }
    return @('build') + $flag + @('-t', $BuildImage, 'fixture/build')
}

function Remove-MatrixContainer {
    # Best effort, before each start and after the run: a leftover container from a failed
    # run must not answer for the next one.
    param([string]$SourceName = 'windows')
    try { Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'remove') | Out-Null } catch { }
}

# --- backend infrastructure ------------------------------------------------------------------

function Start-BackendInfra {
    if ($isDocker) {
        $result = Start-DockerDesktopInfra
        if ($result.Ready -and $Source -contains 'wsl' -and -not $script:wslUnavailable) {
            $wsl = Wait-WslDockerReady -Distro $WslDistro
            return [pscustomobject]@{ Ready = $wsl.Ready; ElapsedMs = $result.ElapsedMs + $wsl.ElapsedMs }
        }
        return $result
    }
    return Start-WslcInfra
}

function Stop-BackendInfra {
    if ($isDocker) { return Stop-DockerDesktopInfra }
    return Stop-WslcInfra
}

function Test-BackendRunning {
    if ($isDocker) { return (Test-DockerReady) }
    $count = Get-WslcSessionCount
    return ($null -ne $count -and $count -gt 0)
}

function Restart-BackendInfra {
    # The cold-run reset: the backend's VM or session is stopped and started again, so its guest
    # page cache and running state start empty. Returns the start time, or throws.
    $stopped = Stop-BackendInfra
    if (-not $stopped.Stopped) { throw 'the backend did not stop within its timeout' }
    $started = Start-BackendInfra
    if (-not $started.Ready) { throw 'the backend did not become ready after the restart' }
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
    param([hashtable]$Images = @{})
    $powerRaw = Get-Safely { (powercfg /getactivescheme 2>&1) -join ' ' }
    $wslRaw = Get-Safely { Get-WslVersionText }
    $wslconfigPath = if ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.wslconfig' } else { $null }
    $settingsJson = Get-Safely { Get-DockerDesktopSettingsJson }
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
        wslc       = [ordered]@{
            found       = [bool](Get-CliPath 'wslc')
            fileVersion = (Get-Safely { Get-FileVersion (Get-CliPath 'wslc') })
        }
        wip        = [ordered]@{
            found       = [bool](Get-CliPath 'wip')
            fileVersion = (Get-Safely { Get-FileVersion (Get-CliPath 'wip') })
            versionRaw  = (Get-Safely { if (Get-CliPath 'wip') { ((wip --version 2>&1) -join ' | ') } else { 'not found' } })
        }
        dockerDesktop = [ordered]@{
            appVersion    = (Get-Safely { Get-FileVersion $dockerDesktopExe })
            cliVersionRaw = (Get-Safely { if (Get-CliPath 'docker') { ((docker version --format '{{.Client.Version}} (client) / {{.Server.Version}} (server)' 2>&1) -join ' | ') } else { 'not found' } })
            context       = (Get-Safely { if (Get-CliPath 'docker') { Get-DockerContextName } else { 'not found' } })
            engine        = (Get-DockerDesktopEngine $settingsJson)
            settings      = (Select-DockerDesktopSettings $settingsJson)
        }
        # Whether the other backend was running too: its VM competes for the same CPU and memory.
        isolation  = [ordered]@{
            dockerDesktopRunning = (Get-Safely { [bool](Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue) })
            wslcSessions         = (Get-Safely { if (Get-CliPath 'wslc') { Get-WslcSessionCount } else { 'wslc not found' } })
        }
        images     = $Images
    }
    (Protect-Output ($environment | ConvertTo-Json -Depth 8)) | Out-File -FilePath $environmentPath -Encoding utf8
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
            if (-not $infra.Ready) { throw 'Docker Desktop did not become ready for the preflight.' }
        }
        Assert-LocalDockerContext
        Assert-NoForeignDockerContainers -OwnedContainerName $containerName
        $nodeBase = (Select-String -Path (Join-Path $matrixDir 'fixture\build\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
        $pull = Invoke-TimedProcess -FilePath (Get-CliPath 'docker') -ArgumentList @('pull', $nodeBase)
        if ($pull.ExitCode -ne 0) { throw "preflight: docker pull $nodeBase failed: $(Get-Tail $pull.StdErr)" }
        $build = Invoke-TimedProcess -FilePath (Get-CliPath 'docker') -ArgumentList @('build', '-t', $ToolboxImage, (Join-Path $matrixDir 'toolbox'))
        if ($build.ExitCode -ne 0) { throw "preflight: docker build of the toolbox failed: $(Get-Tail $build.StdErr)" }
        return
    }
    $infra = Start-WslcInfra
    if (-not $infra.Ready) { throw 'WSLC did not become ready for the preflight.' }
    Assert-NoForeignWslcContainers -OwnedContainerName 'wip-bench'
    $nodeBase = (Select-String -Path (Join-Path $matrixDir 'fixture\build\Dockerfile') -Pattern '^FROM\s+(\S+)').Matches[0].Groups[1].Value
    $pull = Invoke-TimedProcess -FilePath (Get-CliPath 'wslc') -ArgumentList @('pull', $nodeBase)
    if ($pull.ExitCode -ne 0) { throw "preflight: wslc pull $nodeBase failed: $(Get-Tail $pull.StdErr)" }
    $build = Invoke-TimedProcess -FilePath (Get-CliPath 'wslc') -ArgumentList @('build', '-t', $ToolboxImage, (Join-Path $matrixDir 'toolbox'))
    if ($build.ExitCode -ne 0) { throw "preflight: wslc build of the toolbox failed: $(Get-Tail $build.StdErr)" }
}

function Initialize-Source {
    # Copies the fixture to the source location, then proves the backend sees it through the
    # mount before writing anything into it: a bind mount that silently comes up empty would
    # otherwise generate the fixture into the container's own filesystem and measure that.
    # Returns $null when ready, or the reason the location is N/A.
    param([string]$SourceName)
    $token = [guid]::NewGuid().ToString('n')
    if ($SourceName -eq 'windows') {
        New-Item -ItemType Directory -Path $WindowsSourceDir -Force | Out-Null
        Remove-Item -Path (Join-Path $WindowsSourceDir 'fixture') -Recurse -Force -ErrorAction SilentlyContinue
        Copy-Item -Path (Join-Path $matrixDir 'fixture') -Destination (Join-Path $WindowsSourceDir 'fixture') -Recurse
        Copy-Item -Path (Join-Path $matrixDir 'wip.yml') -Destination (Join-Path $WindowsSourceDir 'wip.yml') -Force
        Set-Content -Path (Join-Path $WindowsSourceDir '.wipbench-sentinel') -Value $token -NoNewline -Encoding ascii
    } else {
        if ($script:wslUnavailable) { return $script:wslUnavailable }
        $dir = ConvertTo-BashSingleQuoted $script:wslSourceAbs
        $fixture = ConvertTo-BashSingleQuoted (ConvertTo-WslPath (Join-Path $matrixDir 'fixture'))
        $wipYml = ConvertTo-BashSingleQuoted (ConvertTo-WslPath (Join-Path $matrixDir 'wip.yml'))
        $copy = Invoke-TimedWsl -Distro $WslDistro -BashCommand "mkdir -p $dir && rm -rf $dir/fixture && cp -r $fixture $dir/fixture && cp $wipYml $dir/wip.yml && printf %s $token > $dir/.wipbench-sentinel"
        if ($copy.ExitCode -ne 0) { return "could not copy the fixture into the WSL source location: $(Get-Tail $copy.StdErr)" }
        if (-not $isDocker) {
            $probe = Invoke-TimedWsl -Distro $WslDistro -BashCommand "command -v $wslCliName"
            if ($probe.ExitCode -ne 0) { return "$wslCliName is not reachable from $WslDistro (Windows interop PATH)" }
        } else {
            $probe = Invoke-TimedWsl -Distro $WslDistro -BashCommand 'command -v docker'
            if ($probe.ExitCode -ne 0) { return "docker is not available inside $WslDistro (Docker Desktop's WSL integration is off for this distro)" }
        }
    }
    $seen = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('cat', '/work/.wipbench-sentinel'))
    if ($seen.ExitCode -ne 0 -or -not ($seen.StdOut -match [regex]::Escape($token))) {
        return "the backend did not see the source location through its bind mount (sentinel not found; exit $($seen.ExitCode): $(Get-Tail ($seen.StdErr + ' ' + $seen.StdOut))). Not substituted"
    }
    Write-Log "preparing the fixture in the $SourceName source location (untimed; downloads gems and npm packages once)"
    $prepare = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'prepare'))
    if ($prepare.ExitCode -ne 0) { return "fixture preparation failed (exit $($prepare.ExitCode)): $(Get-Tail $prepare.StdErr)" }
    return $null
}

# --- one timed run ---------------------------------------------------------------------------

function Add-CallRow {
    # Records one call. A run is ok when the CLI exited 0, its wall time was read, and, when
    # the call ran a workload, the workload reported its own time.
    param([string]$SourceName, [string]$Scenario, [string]$Metric, [string]$CacheState, [int]$RunNumber,
        $Result, [bool]$ExpectInner, $InfraStartMs = $null, [string]$Note = '')
    $inner = Get-MarkerValue -Text $Result.StdOut -Name 'WIPBENCH_INNER_MS'
    $ok = $Result.ExitCode -eq 0 -and $null -ne $Result.WallMs -and (-not $ExpectInner -or $null -ne $inner)
    if (-not $ok) {
        $why = if ($Result.ExitCode -ne 0) { "exit $($Result.ExitCode)" } elseif ($null -eq $Result.WallMs) { 'no wall time' } else { 'no WIPBENCH_INNER_MS from the workload' }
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
    param([string]$SourceName, [string]$CacheState, [int]$RunNumber, $InfraStartMs, [bool]$Record = $true)
    Remove-MatrixContainer -SourceName $SourceName
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $start = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'start')
    $ready = $null
    if ($start.ExitCode -eq 0) {
        while ($clock.Elapsed.TotalSeconds -lt $ReadyTimeoutSec) {
            $probe = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'ready')
            if ($probe.ExitCode -eq 0) { $ready = $clock.Elapsed.TotalMilliseconds; break }
            Start-Sleep -Milliseconds 100
        }
    }
    $clock.Stop()
    $remove = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-LifecycleArguments 'remove')
    if (-not $Record) { return }
    Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-start' -CacheState $CacheState -RunNumber $RunNumber -Result $start -ExpectInner $false -InfraStartMs $InfraStartMs
    $readyResult = [pscustomobject]@{ ExitCode = $(if ($null -ne $ready) { 0 } else { 1 }); WallMs = $ready; OriginLaunchMs = $null; StdOut = ''; StdErr = $(if ($null -eq $ready) { "not ready within $ReadyTimeoutSec s" } else { '' }) }
    Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-ready' -CacheState $CacheState -RunNumber $RunNumber -Result $readyResult -ExpectInner $false -InfraStartMs $InfraStartMs -Note 'start command until the first successful exec, timed on the host'
    Add-CallRow -SourceName $SourceName -Scenario 'container-lifecycle' -Metric 'container-remove' -CacheState $CacheState -RunNumber $RunNumber -Result $remove -ExpectInner $false -InfraStartMs $InfraStartMs
}

function Invoke-ConcurrentRun {
    # $Concurrency test-run containers started together; the wall time is until the last exits,
    # timed on the host. inner_ms is the slowest container's own test time.
    param([string]$SourceName, [int]$RunNumber, [bool]$Record = $true)
    $jobs = @()
    for ($i = 0; $i -lt $Concurrency; $i++) {
        $jobs += Start-Job -ScriptBlock {
            param($root, $sourceName, $arguments, $backend, $windowsDir, $wslDir, $distro, $cli, $wslCli)
            . (Join-Path $root 'common.ps1')
            if ($sourceName -eq 'windows') {
                $resolved = @($arguments | ForEach-Object { $_.Replace('{{SRC}}', $windowsDir) })
                $path = (Get-Command $cli -CommandType Application | Select-Object -First 1).Source
                $r = Invoke-TimedProcess -FilePath $path -ArgumentList $resolved -WorkingDirectory $windowsDir
            } else {
                $quoted = @($arguments | ForEach-Object { ConvertTo-BashSingleQuoted ($_.Replace('{{SRC}}', $wslDir)) })
                $r = Invoke-TimedWsl -Distro $distro -BashCommand "cd $(ConvertTo-BashSingleQuoted $wslDir) && $wslCli $($quoted -join ' ')"
            }
            [pscustomobject]@{ ExitCode = $r.ExitCode; StdOut = $r.StdOut; StdErr = $r.StdErr }
        } -ArgumentList $PSScriptRoot, $SourceName, (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'test-run')), $Backend, $WindowsSourceDir, $script:wslSourceAbs, $WslDistro, $cliName, $wslCliName
    }
    # Jobs start in their own processes; the clock starts once all are launched and runs until
    # the last one has finished, so job start-up itself is not counted.
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $results = @($jobs | Wait-Job | Receive-Job)
    $clock.Stop()
    $jobs | Remove-Job -Force
    if (-not $Record) { return }
    $failed = @($results | Where-Object { $_.ExitCode -ne 0 })
    $inners = @($results | ForEach-Object { Get-MarkerValue -Text $_.StdOut -Name 'WIPBENCH_INNER_MS' } | Where-Object { $null -ne $_ })
    $slowest = if ($inners.Count -eq $Concurrency) { ($inners | Measure-Object -Maximum).Maximum } else { $null }
    $combined = [pscustomobject]@{
        ExitCode = $(if ($failed.Count -eq 0) { 0 } else { $failed[0].ExitCode }); WallMs = $clock.Elapsed.TotalMilliseconds; OriginLaunchMs = $null
        StdOut = $(if ($null -ne $slowest) { "WIPBENCH_INNER_MS=$($slowest.ToString([System.Globalization.CultureInfo]::InvariantCulture))" } else { '' })
        StdErr = (($failed | ForEach-Object { $_.StdErr }) -join ' ')
    }
    Add-CallRow -SourceName $SourceName -Scenario 'concurrent-test-run' -Metric 'concurrent-test-run' -CacheState 'warm' -RunNumber $RunNumber -Result $combined -ExpectInner $true -Note "$Concurrency containers, timed on the host"
}

function Invoke-ScenarioRun {
    param([string]$Scenario, [string]$SourceName, [string]$CacheState, [int]$RunNumber, [bool]$Record = $true)
    $infraMs = $null
    $restartsBackend = $CacheState -eq 'cold' -and $Scenario -notin @('image-build', 'bundle-install', 'npm-install')
    if ($restartsBackend) {
        try { $infraMs = Restart-BackendInfra }
        catch {
            if ($Record) {
                foreach ($metric in (Get-ScenarioMetrics $Scenario)) {
                    Add-MatrixRow @{ source = $SourceName; scenario = $Scenario; metric = $metric; cache = $CacheState; run = $RunNumber; status = 'failed'; note = "cold reset failed: $($_.Exception.Message)" }
                }
            }
            return
        }
    }
    $runId = "$Scenario-$SourceName-$CacheState-$RunNumber"
    switch ($Scenario) {
        'cli-startup' {
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments @('--help')
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $false -Note "$cliName --help" }
        }
        'container-lifecycle' { Invoke-LifecycleRun -SourceName $SourceName -CacheState $CacheState -RunNumber $RunNumber -InfraStartMs $infraMs -Record $Record }
        'image-build' {
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-BuildArguments -NoCache ($CacheState -eq 'cold'))
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $false }
        }
        'concurrent-test-run' { Invoke-ConcurrentRun -SourceName $SourceName -RunNumber $RunNumber -Record $Record }
        default {
            $command = @('node', '/opt/wipbench/inner.mjs', $Scenario, $runId)
            if ($Scenario -in @('bundle-install', 'npm-install')) { $command += $CacheState }
            $r = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments $command)
            if ($Record) { Add-CallRow -SourceName $SourceName -Scenario $Scenario -Metric $Scenario -CacheState $CacheState -RunNumber $RunNumber -Result $r -ExpectInner $true -InfraStartMs $infraMs }
            # Untimed and in its own container: removing node_modules or a worktree must not be
            # counted as the timed call's overhead.
            $clean = Invoke-BackendCall -SourceName $SourceName -Arguments (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'cleanup', $runId))
            if ($clean.ExitCode -ne 0) { Write-Log "cleanup of $runId failed (exit $($clean.ExitCode)): $(Get-Tail $clean.StdErr)" }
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

function Invoke-ResourceRound {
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
    if (-not $started.Ready) { throw 'the backend did not start for the backend_idle phase' }
    & $sample 'backend_idle'
    Remove-MatrixContainer
    $start = Invoke-BackendCall -SourceName 'windows' -Arguments (Get-LifecycleArguments 'start')
    if ($start.ExitCode -ne 0) { throw "the idle container did not start: $(Get-Tail $start.StdErr)" }
    & $sample 'container_idle'
    Remove-MatrixContainer
    # The active phase: one container running inner.mjs's CPU and file loop while sampling.
    $activeSec = [math]::Ceiling($ResourceSampleSec)
    $job = Start-Job -ScriptBlock {
        param($root, $arguments, $windowsDir, $cli)
        . (Join-Path $root 'common.ps1')
        $path = (Get-Command $cli -CommandType Application | Select-Object -First 1).Source
        Invoke-TimedProcess -FilePath $path -ArgumentList @($arguments | ForEach-Object { $_.Replace('{{SRC}}', $windowsDir) }) -WorkingDirectory $windowsDir
    } -ArgumentList $PSScriptRoot, (Get-RunArguments @('node', '/opt/wipbench/inner.mjs', 'active', "$activeSec")), $WindowsSourceDir, $cliName
    & $sample 'active'
    $active = $job | Wait-Job | Receive-Job
    $job | Remove-Job -Force
    if ($active.ExitCode -ne 0) { throw "the active workload failed: $(Get-Tail $active.StdErr)" }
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
    Invoke-Preflight
    New-MatrixEnvironment -Images (Get-ImageFacts)
    Write-Log "environment.json written to $environmentPath"

    $readySources = @()
    foreach ($sourceName in $Source) {
        $why = Initialize-Source $sourceName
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
                Write-Log "=== $scenario source=$sourceName cache=$cacheState ==="
                if ($cacheState -ne 'cold') {
                    for ($w = 1; $w -le $Warmups; $w++) { Invoke-ScenarioRun -Scenario $scenario -SourceName $sourceName -CacheState $cacheState -RunNumber 0 -Record $false }
                }
                for ($run = 1; $run -le $Runs; $run++) {
                    try { Invoke-ScenarioRun -Scenario $scenario -SourceName $sourceName -CacheState $cacheState -RunNumber $run }
                    catch {
                        foreach ($metric in (Get-ScenarioMetrics $scenario)) {
                            Add-MatrixRow @{ source = $sourceName; scenario = $scenario; metric = $metric; cache = $cacheState; run = $run; status = 'failed'; note = "harness error: $($_.Exception.Message)" }
                        }
                    }
                }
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
        Remove-MatrixContainer
        # Leave the backend as it was found: stopped if it was stopped before the run.
        if (-not $backendWasRunning) { try { Stop-BackendInfra | Out-Null } catch { Write-Log "cleanup: stopping the backend: $($_.Exception.Message)" } }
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
            $leftovers += @(Find-PrivateText -Text (Get-Content -Path $file.FullName -Raw) -Identifiers $script:Identifiers).Count
        }
        Write-Log "publishable check: $leftovers line(s) still match a private pattern$(if ($leftovers) { '; run Protect-MatrixResults.ps1 before publishing' })"
    }
    try { Reset-SystemAwake } catch { }
    Write-Log "done$(if (-not $exitedCleanly) { ' (stopped early)' })"
}
