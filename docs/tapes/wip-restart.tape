# Prepare this take as described in README.md.
Output docs/tapes/wip-restart.gif

Require wip

Set Shell "powershell"
Set FontSize 18
Set Width 1200
Set Height 680
Set Theme "Dracula"
Set Padding 20
Set TypingSpeed 60ms

Hide
Type@0ms "function global:prompt { '$ ' }; Clear-Host"
Enter
Sleep 500ms
Show

# Restart stops both containers first, each waiting for the stop timeout.
Type "wip restart"
Enter
Sleep 30s

Type "wip ps"
Enter
Sleep 3s
