# Shared helpers for the wip vs Docker Desktop benchmark. Dot-source this from
# Invoke-Benchmark.ps1 or an interactive session: `. .\common.ps1`

$ErrorActionPreference = 'Continue'

# Resolve-WslLauncher, and with it the rule for which wsl.exe is trusted, lives in one place
# for this repository. Dot-sourced rather than reimplemented: see that file's help for why a
# bare 'wsl.exe' lets the working directory win over System32, which for a benchmark run by
# hand means whatever directory the operator happened to be in.
. (Join-Path $PSScriptRoot '..\..\scripts\Show-Wsl.ps1')

# Resolve-WslLauncher probes the filesystem and queries Appx every time it is called, and the
# benchmark starts the launcher once per timed round. The installed launcher cannot move
# mid-run, so it is resolved once and remembered. Still a function rather than a top-level
# assignment: dot-sourcing this file must not fail on a machine without WSL, where only the
# scripts that actually run wsl have any business throwing.
function Get-WslLauncher {
    if (-not $script:resolvedWslLauncher) { $script:resolvedWslLauncher = Resolve-WslLauncher }
    return $script:resolvedWslLauncher
}

# The same resolution for the two best-effort paths: failure diagnostics and cleanup. Both run
# to explain or undo a failure that has already happened, so a launcher that cannot be resolved
# has to be skipped rather than thrown -- the cleanup runs from Invoke-Benchmark.ps1's finally
# on every round, and a machine with no launcher has no docker-desktop distro to terminate
# either. Everything that measures or records something uses Get-WslLauncher and fails loudly.
function Get-WslLauncherOrNull {
    try { return Get-WslLauncher } catch { return $null }
}

if (-not ('WipBench.Power' -as [type])) {
    Add-Type -Namespace WipBench -Name Power -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Auto, SetLastError = true)]
public static extern uint SetThreadExecutionState(uint esFlags);
'@
}

# A benchmark round can run unattended for minutes; Windows Modern Standby has been observed
# TWICE to suspend/kill this script's own background process mid-run with no exception logged
# (root-caused live via Kernel-Power event 507/566 landing within a second of each
# disappearance). The first attempt at a fix used only ES_SYSTEM_REQUIRED and still let the
# machine suspend once more — Modern Standby on this class of laptop appears to key off the
# *display* idle timer, not just the system one, so ES_DISPLAY_REQUIRED is included too. Even
# with this, treat unattended long runs as best-effort: keep the laptop plugged in, the lid
# open, and check on a long run periodically rather than trusting this alone.
# ES_CONTINUOUS keeps the state in effect until explicitly reset or the process exits;
# Reset-SystemAwake does the former so this doesn't leave the machine unable to sleep after the
# script ends normally.
# PowerShell's hex literal parser treats 0x80000000 as Int32 (which overflows to negative)
# before any cast runs, so [uint32]0x80000000 fails; parsing the hex digits directly avoids that.
$WipBenchEsContinuous = [Convert]::ToUInt32('80000000', 16)
$WipBenchEsSystemRequired = [Convert]::ToUInt32('00000001', 16)
$WipBenchEsDisplayRequired = [Convert]::ToUInt32('00000002', 16)

function Set-SystemAwake {
    [WipBench.Power]::SetThreadExecutionState($WipBenchEsContinuous -bor $WipBenchEsSystemRequired -bor $WipBenchEsDisplayRequired) | Out-Null
}

function Reset-SystemAwake {
    [WipBench.Power]::SetThreadExecutionState($WipBenchEsContinuous) | Out-Null
}

function Wait-HttpReady {
    param(
        [string]$Url,
        [double]$TimeoutSec = 60,
        [double]$PollIntervalSec = 0.2,
        # Without this, any 2xx response counts as "ready" — including an unrelated service
        # that happens to already own the port (a leftover container, something else on the
        # host). Checking for a substring unique to this benchmark's app catches that case
        # instead of silently benchmarking the wrong listener.
        [string]$ExpectedBodyContains = 'wip-bench'
    )
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 2
            if ($resp.StatusCode -ge 200 -and $resp.StatusCode -lt 300 -and
                (-not $ExpectedBodyContains -or $resp.Content -match [regex]::Escape($ExpectedBodyContains))) {
                $sw.Stop()
                return [pscustomobject]@{ Ready = $true; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
            }
        } catch {
            Start-Sleep -Milliseconds ([int]($PollIntervalSec * 1000))
        }
    }
    $sw.Stop()
    return [pscustomobject]@{ Ready = $false; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
}

function Test-DockerReady {
    docker info 2>$null | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Get-DockerContextName {
    $name = (docker context show 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $name) { return $null }
    return $name.Trim()
}

function Assert-LocalDockerContext {
    # docker info/run always target whatever context is current. If that context points at a
    # remote or otherwise non-Docker-Desktop engine, every timing/load number in this run would
    # describe that other engine while the "infra start" phase still only starts/stops the
    # local Docker Desktop process — silently comparing the wrong things.
    param([string]$ExpectedContext = 'desktop-linux')
    $ctx = Get-DockerContextName
    if ($ctx -and $ctx -ne $ExpectedContext) {
        throw "Refusing to run: docker context is '$ctx', not the expected local Docker Desktop context '$ExpectedContext'. Run ``docker context use $ExpectedContext`` first, or pass a different -ExpectedContext if that's genuinely the local engine on this machine."
    }
}

function Wait-DockerState {
    param([bool]$WantReady, [double]$TimeoutSec = 120)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        if ((Test-DockerReady) -eq $WantReady) {
            $sw.Stop()
            return [pscustomobject]@{ Reached = $true; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
        }
        Start-Sleep -Seconds 2
    }
    $sw.Stop()
    return [pscustomobject]@{ Reached = $false; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
}

function Start-DockerDesktopInfra {
    param([double]$TimeoutSec = 180)
    $exe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Start-Process -FilePath $exe | Out-Null
    $result = Wait-DockerState -WantReady $true -TimeoutSec $TimeoutSec
    $sw.Stop()
    if ($result.Reached) { Assert-LocalDockerContext }
    return [pscustomobject]@{
        Ready       = $result.Reached
        ElapsedMs   = $sw.Elapsed.TotalMilliseconds
    }
}

function Assert-NoForeignDockerContainers {
    # This benchmark repeatedly force-cycles Docker Desktop to reach a clean baseline. A
    # *running* container it did not create (name != wip-bench) would be hard-killed by that,
    # not stopped gracefully — restart policies then bring it back up in a crash-recovered state
    # each round. Refuse rather than repeat that incident silently; see
    # Stop-DockerDesktopInfra's comment and the pilot report for what happened the one time this
    # wasn't checked. Deliberately `docker ps` (running only), not `-a`: an already-stopped
    # container isn't at risk from cycling Docker Desktop, so it isn't a reason to refuse.
    param([string]$OwnedContainerName = 'wip-bench')
    if (-not (Test-DockerReady)) { return }
    $names = (docker ps --format '{{.Names}}' 2>$null) | Where-Object { $_ -and $_ -ne $OwnedContainerName }
    if ($names) {
        throw "Refusing to run: Docker Desktop already has running container(s) this benchmark did not create ($($names -join ', ')). This benchmark force-cycles Docker Desktop every round, which would hard-kill them. Stop them yourself first, then re-run."
    }
}

function Stop-DockerDesktopInfra {
    # -OwnedContainerName: the one container the caller created; the backend matrix passes its
    # own name. The default stays the older benchmark's container.
    param([double]$TimeoutSec = 120, [string]$OwnedContainerName = 'wip-bench')
    # Checked every time, not just once up front: something other than this benchmark could
    # start a container between rounds. See Assert-NoForeignDockerContainers for why this
    # matters — it throws rather than silently force-killing someone else's container.
    Assert-NoForeignDockerContainers -OwnedContainerName $OwnedContainerName
    # Ask nicely first (CloseMainWindow — Docker Desktop's own quit path stops containers
    # gracefully before tearing down the VM) and only escalate to a hard kill if it ignores
    # the request. A force-kill here bypasses container shutdown entirely, which can hard-kill
    # anything still running under it (see: this script's own incident with a user's
    # unrelated project containers, restarted-and-crash-recovered by repeated force kills).
    $guiProcs = Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue
    if ($guiProcs) {
        foreach ($proc in $guiProcs) { [void]$proc.CloseMainWindow() }
        $graceSw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($graceSw.Elapsed.TotalSeconds -lt 45 -and (Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)) {
            Start-Sleep -Seconds 2
        }
    }
    Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'com.docker.backend' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'com.docker.build' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    # Resolved, not a bare name. PowerShell resolves a bare command through $env:PATH, so
    # whoever can write a PATH entry decides which launcher this runs -- a weaker version of
    # the CreateProcess problem Resolve-WslLauncher exists for, but the same decision made by
    # the same untrusted input. Best effort, like the Stop-Process calls above.
    $launcher = Get-WslLauncherOrNull
    if ($launcher) {
        foreach ($distro in @('docker-desktop', 'docker-desktop-data')) {
            & $launcher --terminate $distro 2>$null | Out-Null
        }
    }
    $result = Wait-DockerState -WantReady $false -TimeoutSec $TimeoutSec
    # Normalized to .Stopped (matching Stop-WslcInfra) rather than Wait-DockerState's own
    # .Reached, so callers can check both backends' stop result the same way.
    return [pscustomobject]@{ Stopped = $result.Reached; ElapsedMs = $result.ElapsedMs }
}

function Wait-WslDockerReady {
    # Docker Desktop's WSL integration exposes /var/run/docker.sock inside the distro via its
    # own forwarder, which has been observed live to lag behind `docker info` succeeding on the
    # Windows side right after a fresh Docker Desktop start — `docker run` inside WSL then fails
    # with "Cannot connect to the Docker daemon" even though the engine itself is already up.
    # Poll from inside the distro specifically, not just the Windows side, before calling
    # wsl-docker's infra "ready".
    param([string]$Distro, [double]$TimeoutSec = 30)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        # Each probe is bounded by the time left, so a docker info that never answers ends the
        # wait as not ready instead of stalling it; a prompt failure is retried.
        $remaining = [math]::Max(1, $TimeoutSec - $sw.Elapsed.TotalSeconds)
        $r = Invoke-TimedWsl -Distro $Distro -BashCommand 'docker info' -TimeoutSec $remaining
        if ($r.ExitCode -eq 0) { $sw.Stop(); return [pscustomobject]@{ Ready = $true; ElapsedMs = $sw.Elapsed.TotalMilliseconds } }
        Start-Sleep -Milliseconds 500
    }
    $sw.Stop()
    return [pscustomobject]@{ Ready = $false; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
}

function Get-WslcSessionCount {
    # Returns $null (not 0) when the query itself failed, so callers can tell "confirmed no
    # sessions" apart from "couldn't tell" instead of treating a suppressed error as a clean
    # baseline.
    $out = wslc system session list 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    if (-not $out) { return 0 }
    # Header line + one line per session; header always present when the command succeeds.
    $lines = $out | Where-Object { $_.Trim().Length -gt 0 }
    return [Math]::Max(0, $lines.Count - 1)
}

function Start-WslcInfra {
    # A single successful `wslc list` does not prove the backend is actually up — WSLC has no
    # documented explicit "start" command, so this polls the same probe on a timeout like
    # Wait-DockerState does for Docker Desktop, instead of trusting one call. (A bare `wslc
    # list` that races a session still initializing would otherwise report Ready=$false forever
    # rather than retrying — TimeoutSec used to be accepted but silently ignored.)
    param([double]$TimeoutSec = 120)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        wslc list 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0 -and (Get-WslcSessionCount) -ge 0) { $ok = $true; break }
        Start-Sleep -Milliseconds 500
    }
    $sw.Stop()
    return [pscustomobject]@{ Ready = $ok; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
}

function Assert-NoForeignWslcContainers {
    # Mirrors Assert-NoForeignDockerContainers: `wslc system session terminate` resets the
    # entire WSLC session, not just this benchmark's own container, and this benchmark calls it
    # every round. WSLC sessions are not per-project, so anything else running under one would
    # be torn down right alongside the benchmark's own container.
    param([string]$OwnedContainerName = 'wip-bench')
    $count = Get-WslcSessionCount
    if ($null -eq $count -or $count -eq 0) { return }
    $lines = (wslc list 2>$null) | Select-Object -Skip 1 | Where-Object { $_.Trim().Length -gt 0 }
    $foreign = $lines | Where-Object { $_ -notmatch [regex]::Escape($OwnedContainerName) }
    if ($foreign) {
        throw "Refusing to run: an existing WSLC session already has container(s) this benchmark did not create. This benchmark terminates the whole WSLC session every round (wslc system session terminate), which resets every project sharing it. Stop/save them yourself first, then re-run."
    }
}

function Stop-WslcInfra {
    # -OwnedContainerName as for Stop-DockerDesktopInfra.
    param([double]$TimeoutSec = 60, [string]$OwnedContainerName = 'wip-bench')
    Assert-NoForeignWslcContainers -OwnedContainerName $OwnedContainerName
    wslc system session terminate 2>$null | Out-Null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $count = Get-WslcSessionCount
        if ($count -eq 0) { $ok = $true; break }
        Start-Sleep -Seconds 1
    }
    $sw.Stop()
    return [pscustomobject]@{ Stopped = $ok; ElapsedMs = $sw.Elapsed.TotalMilliseconds }
}

function ConvertTo-WslPath {
    # Robust drive-letter conversion instead of a bare Substring assumption, and the result is
    # always shell-escaped by the caller (ConvertTo-BashSingleQuoted) rather than interpolated
    # directly into a single-quoted Bash string, where an apostrophe in the path would otherwise
    # break — or change the meaning of — the command.
    param([string]$WindowsPath)
    $full = (Resolve-Path $WindowsPath).Path
    if ($full -notmatch '^[A-Za-z]:\\') {
        throw "Cannot convert '$full' to a WSL path: expected a drive-letter path such as C:\...; UNC paths and PSDrives are not supported here."
    }
    $drive = $full.Substring(0, 1).ToLower()
    $rest = $full.Substring(2).Replace('\', '/')
    return "/mnt/$drive$rest"
}

function ConvertTo-BashSingleQuoted {
    param([string]$Value)
    # Standard POSIX single-quote escaping: close the quote, emit an escaped literal quote,
    # reopen — a single-quoted string otherwise cannot contain a literal single quote at all.
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-SanitizedPath {
    <#
    .SYNOPSIS
      Sanitizes user-identifying filesystem paths and usernames from benchmark artifacts.
    .DESCRIPTION
      Replaces local repository paths with neutral '<repo-root>' (Windows) and '/mnt/<drive>/<repo-root>' (WSL),
      and sanitizes Windows user profile directories and usernames to prevent exposing personal environment
      information in public benchmark results.
    #>
    param(
        [string]$Path,
        [string]$RepoRoot = $null
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }

    # Resolve repository root if not explicitly provided
    if (-not $RepoRoot) {
        $candidate = (Join-Path $PSScriptRoot '..\..')
        if (Test-Path $candidate) {
            $RepoRoot = (Resolve-Path $candidate).Path
        }
    }

    $sanitized = $Path

    # 1. Sanitize local repository root (Windows and WSL, handling both single and JSON-escaped backslashes)
    if ($RepoRoot) {
        $repoNorm = $RepoRoot.TrimEnd('\', '/')
        # Windows single backslash: e.g. C:\Users\Username\codes\wip -> <repo-root>
        $sanitized = [regex]::Replace($sanitized, [regex]::Escape($repoNorm), '<repo-root>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        # Windows JSON-escaped double backslash: e.g. C:\\Users\\Username\\codes\\wip -> <repo-root>
        $repoEsc = $repoNorm.Replace('\', '\\')
        $sanitized = [regex]::Replace($sanitized, [regex]::Escape($repoEsc), '<repo-root>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

        # WSL representation: e.g. /mnt/c/Users/Username/codes/wip -> /mnt/c/<repo-root>
        if ($repoNorm -match '^([A-Za-z]):[\\/](.*)$') {
            $drive = $matches[1].ToLower()
            $rest = $matches[2].Replace('\', '/')
            $wslRepoNorm = "/mnt/$drive/$rest"
            $sanitized = [regex]::Replace($sanitized, [regex]::Escape($wslRepoNorm), "/mnt/$drive/<repo-root>", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
    }

    # 2. Sanitize specific Windows User Profile directories (Windows and WSL)
    if ($env:USERPROFILE) {
        $userProfileNorm = $env:USERPROFILE.TrimEnd('\', '/')
        $sanitized = [regex]::Replace($sanitized, [regex]::Escape($userProfileNorm), 'C:\Users\<user>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $userProfileEsc = $userProfileNorm.Replace('\', '\\')
        $sanitized = [regex]::Replace($sanitized, [regex]::Escape($userProfileEsc), 'C:\\Users\\<user>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)

        if ($userProfileNorm -match '^([A-Za-z]):[\\/](.*)$') {
            $drive = $matches[1].ToLower()
            $rest = $matches[2].Replace('\', '/')
            $wslUserProfileNorm = "/mnt/$drive/$rest"
            $sanitized = [regex]::Replace($sanitized, [regex]::Escape($wslUserProfileNorm), "/mnt/$drive/Users/<user>", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        }
    }

    # 3. Generic Windows Users path pattern: C:\Users\<username> -> C:\Users\<user>
    $sanitized = [regex]::Replace($sanitized, '(?i)\b([A-Za-z]:[\\/]Users[\\/])[^\s\\\/"]+', '$1<user>')
    $sanitized = [regex]::Replace($sanitized, '(?i)\b([A-Za-z]:\\\\Users\\\\)[^\s\\\/"]+', '$1<user>')

    # Generic WSL Users path pattern: /mnt/<drive>/Users/<username> -> /mnt/<drive>/Users/<user>
    $sanitized = [regex]::Replace($sanitized, '(?i)(/mnt/[a-z]/Users/)[^\s\\\/"]+', '$1<user>')

    # 4. Standalone username bounded by path separators, quotes, or whitespace if known
    if ($env:USERNAME -and $env:USERNAME.Length -gt 1) {
        $uEsc = [regex]::Escape($env:USERNAME)
        $pattern = '(?i)(?<=[\/\\"' + "'" + '\s]|^)' + $uEsc + '(?=[\/\\"' + "'" + '\s]|$)'
        $sanitized = [regex]::Replace($sanitized, $pattern, '<user>')
    }

    return $sanitized
}

function Format-ProcessArgument {
    param([string]$Value)
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

function Invoke-TimedProcess {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$WorkingDirectory = $null,
        # Only for a child that does not write the console's encoding. wsl.exe writes UTF-16LE
        # whenever its output is redirected rather than attached to a console, and the decoding
        # happens here: by the time the text is returned the bytes are gone and no caller can
        # undo a wrong guess. Unset for every other child, which all write the default.
        [System.Text.Encoding]$StreamEncoding = $null,
        # 0 waits as long as the child runs. Otherwise the child is killed at the deadline and
        # the result has TimedOut = $true and ExitCode = -1, so a hung child cannot stall a
        # caller that has its own timeout.
        [double]$TimeoutSec = 0
    )
    # Windows PowerShell 5.1 runs on .NET Framework, where ProcessStartInfo.ArgumentList is
    # present but left null (never auto-instantiated the way .NET Core does), so building it
    # via .Add() silently no-ops the whole argument list. Build the classic Arguments string
    # instead — it works identically on both runtimes.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($ArgumentList | ForEach-Object { Format-ProcessArgument $_ }) -join ' ')
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($StreamEncoding) {
        $psi.StandardOutputEncoding = $StreamEncoding
        $psi.StandardErrorEncoding = $StreamEncoding
    }
    $psi.UseShellExecute = $false

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $p = [System.Diagnostics.Process]::Start($psi)
    # Reading stdout to completion before touching stderr can deadlock: a child that fills the
    # stderr OS pipe buffer blocks on write before it ever closes stdout, so ReadToEnd() on
    # stdout never returns. Read both streams concurrently instead.
    $stdoutTask = $p.StandardOutput.ReadToEndAsync()
    $stderrTask = $p.StandardError.ReadToEndAsync()
    $timedOut = $false
    if ($TimeoutSec -gt 0) {
        $deadlineMs = [int][math]::Min([int]::MaxValue, [math]::Ceiling($TimeoutSec * 1000))
        if (-not $p.WaitForExit($deadlineMs)) {
            $timedOut = $true
            # The whole tree where the runtime can (.NET Core); the process itself on
            # Windows PowerShell 5.1's .NET Framework, which has no tree overload.
            try { $p.Kill($true) } catch { try { $p.Kill() } catch { } }
            [void]$p.WaitForExit(5000)
        }
        # The streams close once the child (and anything holding its pipes) is gone; a
        # grandchild that keeps them open is not waited for past a short grace period.
        [void][System.Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask), 5000)
    } else {
        [System.Threading.Tasks.Task]::WaitAll(@($stdoutTask, $stderrTask))
        $p.WaitForExit()
    }
    $stdout = if ($stdoutTask.IsCompleted) { $stdoutTask.Result } else { '' }
    $stderr = if ($stderrTask.IsCompleted) { $stderrTask.Result } else { '' }
    $sw.Stop()

    return [pscustomobject]@{
        ExitCode  = $(if ($timedOut) { -1 } else { $p.ExitCode })
        ElapsedMs = $sw.Elapsed.TotalMilliseconds
        StdOut    = $stdout
        StdErr    = $(if ($timedOut) { "timed out after $TimeoutSec s. $stderr" } else { $stderr })
        TimedOut  = $timedOut
    }
}

function Get-WslArgumentList {
    # --exec, not --: after `--` the launcher hands the rest of its command line to the distro's
    # default shell, which expands $(...), $((...)) and $var inside the double-quoted bash
    # command before bash itself runs it. Timing variables set inside the command were then
    # empty, and every WSL-side time came out as 0. --exec starts bash directly, so the command
    # reaches bash exactly as built, and its variables are evaluated there.
    param([string]$Distro, [string]$BashCommand)
    return @('-d', $Distro, '--exec', 'bash', '-lc', $BashCommand)
}

function Invoke-TimedWsl {
    param(
        [string]$Distro,
        [string]$BashCommand,
        [double]$TimeoutSec = 0
    )
    return Invoke-TimedProcess -FilePath (Get-WslLauncher) -ArgumentList (Get-WslArgumentList -Distro $Distro -BashCommand $BashCommand) -TimeoutSec $TimeoutSec
}

# Bash commands that time a CLI call inside the distro. Built with single-quoted PowerShell
# strings, so nothing in them is expanded on the Windows side either; Test-BackendMatrix.ps1
# runs them with a real bash. Arguments are quoted here; '{{SRC}}' must already be replaced.

function Get-WslCdGuard {
    # Enters the source directory or exits 97 before any timestamp is taken or any CLI runs:
    # a CLI dispatched from another directory could exit 0 and report a meaningless time.
    param([string]$Dir)
    return 'cd ' + (ConvertTo-BashSingleQuoted $Dir) + ' || { echo ''cannot enter the source directory'' >&2; exit 97; }; '
}

function New-WslTimedCommand {
    # One call: prints WIPBENCH_ORIGIN_NS, the call's own duration, and exits with its code.
    param([string]$Dir, [string]$Cli, [string[]]$Arguments)
    $call = (@($Cli) + @($Arguments | ForEach-Object { ConvertTo-BashSingleQuoted $_ })) -join ' '
    return (Get-WslCdGuard $Dir) + 's=$(date +%s%N); ' + $call +
        '; rc=$?; e=$(date +%s%N); echo; echo WIPBENCH_ORIGIN_NS=$((e-s)); exit $rc'
}

function New-WslSpanCommand {
    # One call of a set run side by side: prints its start and end (WIPBENCH_START_NS,
    # WIPBENCH_END_NS) on the distro's clock, so the set's span can be taken across calls.
    param([string]$Dir, [string]$Cli, [string[]]$Arguments)
    $call = (@($Cli) + @($Arguments | ForEach-Object { ConvertTo-BashSingleQuoted $_ })) -join ' '
    return (Get-WslCdGuard $Dir) + 's=$(date +%s%N); ' + $call +
        '; rc=$?; e=$(date +%s%N); echo; echo WIPBENCH_START_NS=$s; echo WIPBENCH_END_NS=$e; exit $rc'
}

function New-WslReadyCommand {
    # Start a container, then probe it every 100 ms until a probe succeeds or TimeoutSec
    # passes. Prints WIPBENCH_ORIGIN_NS (the start call) and WIPBENCH_READY_NS (start until the
    # first successful probe), both measured from the start call's beginning.
    param([string]$Dir, [string]$Cli, [string[]]$StartArguments, [string[]]$ReadyArguments, [double]$TimeoutSec)
    $start = (@($Cli) + @($StartArguments | ForEach-Object { ConvertTo-BashSingleQuoted $_ })) -join ' '
    $ready = (@($Cli) + @($ReadyArguments | ForEach-Object { ConvertTo-BashSingleQuoted $_ })) -join ' '
    $timeoutNs = ([int64]($TimeoutSec * 1e9)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    return (Get-WslCdGuard $Dir) + 's=$(date +%s%N); ' + $start +
        '; rc=$?; e=$(date +%s%N); echo; echo WIPBENCH_ORIGIN_NS=$((e-s)); ' +
        'if [ $rc -eq 0 ]; then while :; do if ' + $ready + ' >/dev/null 2>&1; then r=$(date +%s%N); echo WIPBENCH_READY_NS=$((r-s)); break; fi; ' +
        '[ $(($(date +%s%N)-s)) -ge ' + $timeoutNs + ' ] && break; sleep 0.1; done; fi; exit $rc'
}

function Start-HostSampler {
    param(
        [string]$CsvPath,
        [string]$Config,
        [string]$Phase,
        [int]$Round,
        [double]$DurationSec,
        [double]$IntervalSec = 1.0,
        [string]$ProcessPattern = 'Docker Desktop|com\.docker|wslservice|wslcsession|wslrelay|wslhost',
        # Reported as a separate sampler column (related_vm_ws_mb) rather than folded into
        # $ProcessPattern's sum — see sample-host.ps1's header comment for why.
        [string]$VmProcessPattern = 'vmmem|vmwp'
    )
    $scriptPath = Join-Path $PSScriptRoot 'sample-host.ps1'
    # Start-Process -ArgumentList does not auto-quote elements containing spaces (unlike
    # ProcessStartInfo.ArgumentList on .NET Core) — an unquoted -ProcessPattern value with a
    # space (e.g. 'Docker Desktop|com\.docker') silently breaks param binding and the sampler
    # exits without writing a single row. Quote every element explicitly.
    $argList = @(
        '-NoProfile', '-NonInteractive', '-File', (Format-ProcessArgument $scriptPath),
        '-CsvPath', (Format-ProcessArgument $CsvPath),
        '-Config', (Format-ProcessArgument $Config),
        '-Phase', (Format-ProcessArgument $Phase),
        '-Round', $Round,
        '-DurationSec', $DurationSec,
        '-IntervalSec', $IntervalSec,
        '-ProcessPattern', (Format-ProcessArgument $ProcessPattern),
        '-VmProcessPattern', (Format-ProcessArgument $VmProcessPattern)
    )
    return Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden -PassThru
}
