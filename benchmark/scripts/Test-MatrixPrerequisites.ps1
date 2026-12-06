<#
.SYNOPSIS
  Reports which backend-matrix backends and source locations this machine can measure, and
  what would weaken the results. Changes nothing and always exits 0.

.DESCRIPTION
  One line per check, with a status:
    available  the backend or source location can be measured
    n/a        it cannot; the detail is the reason Invoke-BackendMatrix.ps1 would record
    ok / warn  a condition for clean results (isolation, power, disk, network)
    info       a fact worth knowing (PowerShell version, power plan)
  The backend decision is the same function Invoke-BackendMatrix.ps1 uses
  (Get-MatrixBackendStatus), so the two never disagree. Output is sanitized like the results.

.EXAMPLE
  .\benchmark\scripts\Test-MatrixPrerequisites.ps1
  .\benchmark\scripts\Test-MatrixPrerequisites.ps1 -Json
#>
param(
    [string]$WslDistro = 'Ubuntu',
    [switch]$Json,
    # Skips the registry reachability check (used by the tests, so CI makes no outside requests).
    [switch]$SkipNetwork
)

. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'matrix-stats.ps1')

$identifiers = Get-LocalIdentifiers
$results = New-Object System.Collections.Generic.List[object]
function Add-Check {
    param([string]$Check, [string]$Status, [string]$Detail = '')
    $results.Add([pscustomobject]@{ check = $Check; status = $Status; detail = (ConvertTo-PublishableText -Text (Get-SanitizedPath $Detail) -Identifiers $identifiers) })
}
function Invoke-Check {
    # A check that throws is reported, never fatal: the point is to see everything at once.
    param([string]$Check, [scriptblock]$Body)
    try { & $Body } catch { Add-Check $Check 'warn' "the check itself failed: $($_.Exception.Message)" }
}
function Test-Cli { param([string]$Name) [bool](Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue) }

$dockerDesktopExe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
$settingsJson = $null
if ($env:APPDATA) {
    foreach ($name in @('settings-store.json', 'settings.json')) {
        $path = Join-Path $env:APPDATA "Docker\$name"
        if (Test-Path $path) { $settingsJson = Get-Content -Path $path -Raw; break }
    }
}
$facts = @{
    wslc          = (Test-Cli 'wslc')
    wip           = (Test-Cli 'wip')
    docker        = (Test-Cli 'docker')
    dockerDesktop = (Test-Path $dockerDesktopExe)
    settingsJson  = $settingsJson
}

Invoke-Check 'powershell' { Add-Check 'powershell' 'info' "$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)" }
Invoke-Check 'sampler host' {
    # sample-host.ps1 runs under Windows PowerShell for the resource phases.
    if (Test-Cli 'powershell.exe') { Add-Check 'sampler host' 'ok' 'powershell.exe found (resource sampling)' }
    else { Add-Check 'sampler host' 'warn' 'powershell.exe not found: the resources scenario will fail' }
}

$available = @{}
foreach ($backend in $MatrixBackends) {
    Invoke-Check "backend $backend" {
        $reason = Get-MatrixBackendStatus -Backend $backend -Facts $facts
        $available[$backend] = -not $reason
        if ($reason) { Add-Check "backend $backend" 'n/a' $reason } else { Add-Check "backend $backend" 'available' '' }
    }
}
Invoke-Check 'docker engine' {
    if ($facts.dockerDesktop) {
        $engine = Get-DockerDesktopEngine $settingsJson
        Add-Check 'docker engine' 'info' "Docker Desktop is set to: $($engine.engine) ($($engine.evidence)). Switch engines in Docker Desktop to measure the other one."
    }
}

$distroFound = $false
Invoke-Check 'source windows' { Add-Check 'source windows' 'available' 'the Windows-hosted source location needs nothing else' }
Invoke-Check "source wsl ($WslDistro)" {
    $launcher = Get-WslLauncherOrNull
    if (-not $launcher) { Add-Check "source wsl ($WslDistro)" 'n/a' 'the WSL launcher could not be resolved'; return }
    $list = Invoke-TimedProcess -FilePath $launcher -ArgumentList @('--list', '--quiet') -StreamEncoding ([System.Text.Encoding]::Unicode)
    $names = @(($list.StdOut -split "\r?\n") | ForEach-Object { $_.Trim([char]0, ' ') } | Where-Object { $_ })
    if ($names -notcontains $WslDistro) { Add-Check "source wsl ($WslDistro)" 'n/a' "the distro is not installed (-WslDistro selects another)"; return }
    $script:distroFound = $true
    Add-Check "source wsl ($WslDistro)" 'available' ''
}
if ($distroFound) {
    $inDistro = @{ 'wslc' = 'wslc.exe'; 'wip' = 'wip.exe'; 'docker-desktop-wsl2' = 'docker'; 'docker-desktop-vmm' = 'docker' }
    foreach ($backend in $MatrixBackends) {
        if (-not $available[$backend]) { continue }
        Invoke-Check "wsl source for $backend" {
            $probe = Invoke-TimedWsl -Distro $WslDistro -BashCommand "command -v $($inDistro[$backend])"
            if ($probe.ExitCode -eq 0) { Add-Check "wsl source for $backend" 'available' "$($inDistro[$backend]) is reachable inside the distro" }
            else { Add-Check "wsl source for $backend" 'n/a' "$($inDistro[$backend]) is not reachable inside the distro$(if ($backend -like 'docker-*') { ' (turn on WSL integration for it in Docker Desktop)' } else { ' (Windows interop PATH)' })" }
        }
    }
}

Invoke-Check 'isolation' {
    $dockerUp = [bool](Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)
    $sessions = if ($facts.wslc) { Get-WslcSessionCount } else { 0 }
    if ($dockerUp -or ($sessions -gt 0)) {
        Add-Check 'isolation' 'warn' "Docker Desktop running: $dockerUp; WSLC sessions: $sessions. Stop the backend you are not measuring, so its VM does not compete for CPU and memory."
    } else { Add-Check 'isolation' 'ok' 'no backend running' }
}
Invoke-Check 'power' {
    $battery = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
    if ($battery -and $battery.BatteryStatus -eq 1) { Add-Check 'power' 'warn' 'running on battery: plug in, and keep the same power plan for every backend' }
    else { Add-Check 'power' 'ok' $(if ($battery) { 'on AC power' } else { 'no battery' }) }
    $plan = ConvertFrom-PowerCfgText ((powercfg /getactivescheme 2>&1) -join ' ')
    Add-Check 'power plan' 'info' "$($plan.name) ($($plan.guid))"
}
Invoke-Check 'disk' {
    $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
    $free = (New-Object System.IO.DriveInfo($root)).AvailableFreeSpace / 1GB
    $status = if ($free -lt 20) { 'warn' } else { 'ok' }
    Add-Check 'disk' $status ("{0:N1} GB free on the temp drive (images, fixtures and large-io need several GB)" -f $free)
}
if (-not $SkipNetwork) { Invoke-Check 'network' {
    # Cold package installs download from these registries; warm ones do not.
    foreach ($url in @('https://rubygems.org/', 'https://registry.npmjs.org/')) {
        try {
            Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -TimeoutSec 10 | Out-Null
            Add-Check "network $url" 'ok' 'reachable (cold package installs download from it)'
        } catch { Add-Check "network $url" 'warn' 'not reachable: the cold bundle-install and npm-install runs will fail' }
    }
} }

if ($Json) {
    $results | ConvertTo-Json -Depth 4
} else {
    $results | Format-Table -AutoSize -Wrap | Out-String -Width 200 | Write-Host
}
exit 0
