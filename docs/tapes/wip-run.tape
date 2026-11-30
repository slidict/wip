# Prepare this take as described in README.md.
Output docs/tapes/wip-run.gif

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

# No container is running; the fresh container still sees the mirrored source.
Type "wip ps"
Enter
Sleep 2s

Type "wip run -- cat /app/message.txt"
Enter
Sleep 4s
