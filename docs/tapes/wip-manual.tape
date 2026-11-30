# Prepare this take as described in README.md.
Output docs/tapes/wip-manual.gif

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

# The cache path is under the account's local app data; show it as %LOCALAPPDATA%.
Type "(wip manual 2>&1) -replace [regex]::Escape($env:LOCALAPPDATA), '%LOCALAPPDATA%'"
Enter
Sleep 25s
