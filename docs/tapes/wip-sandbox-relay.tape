# Prepare this take as described in README.md.
# The upstream is a stub (report-stub.ps1), not Herdr; relay-take.ps1 starts it and the
# relay while hidden and stops both at the end.
Output docs/tapes/wip-sandbox-relay.gif

Require wip

Set Shell "powershell"
Set FontSize 18
Set Width 1200
Set Height 680
Set Theme "Dracula"
Set Padding 20
Set TypingSpeed 60ms

Hide
Type@0ms "function global:prompt { '$ ' }; powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1; if ($LASTEXITCODE -eq 0) { Clear-Host }"
Enter
# Allow 30 s for the stub, 60 s for the FIFO, and time for the last probe and startup.
Sleep 120s
Show

Type@20ms "# Running in the background: wip sandbox relay reporter, with a stub upstream"
Enter
Sleep 1s

Type "wip sandbox exec --interactive reporter -- /tmp/demo-agent"
Enter
# The agent reports working, then blocked, and waits for approval.
Sleep 12s

Type "y"
Enter
Sleep 9s

Type "Get-Content reports.log"
Enter
Sleep 3s

Hide
# -Verify fails the take if a report reached reports.log after the visible Get-Content.
Type@0ms "(Get-History | Where-Object CommandLine -eq 'Get-Content reports.log' | Select-Object -Last 1).StartExecutionTime.ToUniversalTime().Ticks | Set-Content .relay-take.shown; powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Verify"
Enter
Sleep 5s
