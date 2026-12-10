# Hidden setup and teardown of the wip-sandbox-relay take, run from the recording directory.
# Starts the stub upstream (report-stub.ps1) and `wip sandbox relay reporter` against it,
# and waits until the relay has created the report FIFO. -Stop ends both.
param([switch] $Stop)
$pids = Join-Path (Get-Location) '.relay-take.pids'

if ($Stop) {
    if (Test-Path -LiteralPath $pids) {
        foreach ($id in Get-Content -LiteralPath $pids) {
            # /T also ends the relay's backend exec that reads the FIFO.
            & taskkill.exe /F /T /PID $id 2>&1 | Out-Null
        }
        Remove-Item -LiteralPath $pids
    }
    return
}

$ErrorActionPreference = 'Stop'
$log = Join-Path (Get-Location) 'reports.log'
$ready = Join-Path (Get-Location) '.report-stub.ready'
Remove-Item -LiteralPath $log, $ready -ErrorAction SilentlyContinue
# The relay stamps every report with this pane; the stub shows it.
$env:HERDR_PANE_ID = 'demo-pane'
$pipe = 'wip-tapes-' + [guid]::NewGuid().ToString('N').Substring(0, 8)

$shell = (Get-Process -Id $PID).Path
$stubScript = Join-Path $PSScriptRoot 'report-stub.ps1'
# Start-Process joins its arguments with spaces, so the paths are quoted here.
$stub = Start-Process -FilePath $shell -WindowStyle Hidden -PassThru -ArgumentList `
    "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$stubScript`" -PipeName $pipe -LogPath `"$log`" -ReadyPath `"$ready`""
Set-Content -LiteralPath $pids -Value $stub.Id

$deadline = (Get-Date).AddSeconds(30)
while (-not (Test-Path -LiteralPath $ready)) {
    if ((Get-Date) -gt $deadline) { throw 'the stub upstream did not start' }
    Start-Sleep -Milliseconds 250
}

$wip = (Get-Command wip -CommandType Application | Select-Object -First 1).Source
$relayLog = Join-Path (Get-Location) 'relay.log'
# A hidden console of its own: the relay's backend exec must not share the take's console,
# where it could read the keys typed for the demo agent.
$relay = Start-Process -FilePath $shell -WindowStyle Hidden -PassThru -ArgumentList `
    "-NoProfile -NonInteractive -Command & '$wip' sandbox relay reporter --upstream $pipe *> '$relayLog'"
Add-Content -LiteralPath $pids -Value $relay.Id

$deadline = (Get-Date).AddSeconds(60)
while ($true) {
    # Windows PowerShell turns redirected native stderr into errors, which 'Stop' would throw.
    & { $ErrorActionPreference = 'Continue'; & $wip sandbox exec reporter -- test -p /run/wip/report.fifo 2>&1 | Out-Null }
    if ($LASTEXITCODE -eq 0) { break }
    if ($relay.HasExited) { throw "the relay exited with $($relay.ExitCode); see relay.log" }
    if ((Get-Date) -gt $deadline) { throw 'the relay did not create the report FIFO' }
    Start-Sleep -Milliseconds 500
}
# Give the relay a moment to start reading the FIFO it created.
Start-Sleep -Seconds 1
