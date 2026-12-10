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
Type@0ms "function global:prompt { '$ ' }; powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1; Clear-Host"
Enter
# Margin for starting the stub and for the relay to create the FIFO (not yet measured).
Sleep 30s
Show

Type@20ms "# Running in the background: wip sandbox relay reporter, with a stub upstream"
Enter
Sleep 1s

Type "wip sandbox exec --interactive reporter -- /tmp/demo-agent"
Enter
# The agent reports working, then blocked, and waits for approval.
Sleep 4s

Type "y"
Enter
Sleep 3s

Type "Get-Content reports.log"
Enter
Sleep 3s

Hide
Type@0ms "powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Stop"
Enter
Sleep 3s
