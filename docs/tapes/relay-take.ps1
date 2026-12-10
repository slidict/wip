# Hidden setup and teardown of the wip-sandbox-relay take, run from the recording directory.
param([switch] $Stop, [switch] $Verify)

$ErrorActionPreference = 'Stop'
$recordingDir = (Get-Location).Path
$pids = Join-Path $recordingDir '.relay-take.pids'
$failure = Join-Path $recordingDir '.relay-take.failed'
$log = Join-Path $recordingDir 'reports.log'
$ready = Join-Path $recordingDir '.report-stub.ready'

function Stop-RelayTake {
    if (-not (Test-Path -LiteralPath $pids)) { return }
    $failed = foreach ($entry in Get-Content -LiteralPath $pids) {
        # Skip old PID-only entries and PIDs that now belong to another process.
        if ($entry -notmatch '^([0-9]+) ([0-9]+)$') { continue }
        $process = Get-Process -Id $Matches[1] -ErrorAction SilentlyContinue
        if (-not $process -or $process.HasExited) { continue }
        try { $startTicks = $process.StartTime.ToUniversalTime().Ticks }
        catch { continue }
        if ($startTicks -ne [long] $Matches[2] -or $process.HasExited) { continue }
        # /T also stops the relay's backend exec that reads the FIFO.
        & { $ErrorActionPreference = 'Continue'; taskkill.exe /F /T /PID $process.Id 2>&1 | Out-Null }
        if ($LASTEXITCODE -ne 0 -and -not $process.HasExited) {
            $process.Id
        }
    }
    if ($failed) { throw "could not stop relay take processes $($failed -join ', ')" }
    Remove-Item -LiteralPath $pids -Force
}

if ($Stop) {
    Stop-RelayTake
    return
}

if ($Verify) {
    try {
        if (Test-Path -LiteralPath $failure) {
            throw (Get-Content -LiteralPath $failure -Raw).Trim()
        }
        if (-not (Test-Path -LiteralPath $log)) { throw 'the relay take did not produce reports.log' }
        $states = foreach ($line in Get-Content -LiteralPath $log) {
            if ($line -cmatch '^demo-pane  wip:reporter  demo  (\S+) +') {
                $Matches[1]
            }
            else {
                throw 'reports.log contains an unexpected report'
            }
        }
        if (($states -join ' ') -cne 'working blocked working idle') {
            throw "reports.log must contain working, blocked, working, idle in order; found: $($states -join ' ')"
        }
    }
    catch {
        Set-Content -LiteralPath $failure -Value $_.Exception.Message
        throw
    }
    finally {
        Stop-RelayTake
    }
    return
}

Set-Content -LiteralPath $failure -Value 'the relay take setup did not finish'
try {
    Stop-RelayTake
    foreach ($path in $log, $ready) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
    # The relay stamps every report with this pane; the stub shows it.
    $env:HERDR_PANE_ID = 'demo-pane'
    $pipe = 'wip-tapes-' + [guid]::NewGuid().ToString('N').Substring(0, 8)

    $shell = (Get-Process -Id $PID).Path
    $stubScript = Join-Path $PSScriptRoot 'report-stub.ps1'
    # Start-Process joins its arguments with spaces, so the paths are quoted here.
    $stub = Start-Process -FilePath $shell -WorkingDirectory $recordingDir -WindowStyle Hidden -PassThru -ArgumentList `
        "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$stubScript`" -PipeName $pipe -LogPath `"$log`" -ReadyPath `"$ready`""
    Set-Content -LiteralPath $pids -Value "$($stub.Id) $($stub.StartTime.ToUniversalTime().Ticks)"

    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-Path -LiteralPath $ready)) {
        if ($stub.HasExited -or (Get-Date) -gt $deadline) { throw 'the stub upstream did not start' }
        Start-Sleep -Milliseconds 250
    }

    $wip = (Get-Command wip.exe -CommandType Application | Select-Object -First 1).Source
    $relayLog = Join-Path $recordingDir 'relay.log'
    # A hidden console keeps the relay's backend exec away from the keys typed for the demo.
    $relay = Start-Process -FilePath $wip -WorkingDirectory $recordingDir -WindowStyle Hidden -PassThru `
        -ArgumentList @('sandbox', 'relay', 'reporter', '--upstream', $pipe) -RedirectStandardError $relayLog
    Add-Content -LiteralPath $pids -Value "$($relay.Id) $($relay.StartTime.ToUniversalTime().Ticks)"

    $deadline = (Get-Date).AddSeconds(60)
    while (-not $relay.HasExited) {
        $probe = Start-Process -FilePath $wip -WorkingDirectory $recordingDir -WindowStyle Hidden -PassThru `
            -ArgumentList @('sandbox', 'exec', 'reporter', '--', 'test', '-p', '/run/wip/report.fifo')
        $remainingMs = [int] [Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $probe.WaitForExit($remainingMs)) {
            if (-not $probe.HasExited) {
                & { $ErrorActionPreference = 'Continue'; taskkill.exe /F /T /PID $probe.Id 2>&1 | Out-Null }
            }
            throw 'the report FIFO readiness check timed out'
        }
        if ($probe.ExitCode -eq 0) { break }
        if ((Get-Date) -gt $deadline) { throw 'the relay did not create the report FIFO' }
        Start-Sleep -Milliseconds 500
    }
    # Give the relay a moment to open the FIFO and check it survived startup.
    Start-Sleep -Seconds 1
    if ($relay.HasExited) { throw "the relay exited with $($relay.ExitCode); see relay.log" }
    Remove-Item -LiteralPath $failure -Force
}
catch {
    Set-Content -LiteralPath $failure -Value $_.Exception.Message
    throw
}
