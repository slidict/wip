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
# The cache path is under the account's local app data. This hidden wrapper runs the real
# executable, merges stderr, and shows that path as %LOCALAPPDATA%, so the visible command
# stays `wip manual`. [string] turns a Windows PowerShell 5.1 stderr ErrorRecord into its text.
Type@0ms "function global:wip { $exe = (Get-Command -Name wip -CommandType Application | Select-Object -First 1).Source; & $exe @args 2>&1 | ForEach-Object { [string]$_ -replace [regex]::Escape($env:LOCALAPPDATA), '%LOCALAPPDATA%' } }"
Enter
Type@0ms "function global:prompt { '$ ' }; Clear-Host"
Enter
Sleep 500ms
Show

Type "wip manual"
Enter
Sleep 12s
