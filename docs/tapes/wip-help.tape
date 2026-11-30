# Prepare this take as described in README.md.
Output docs/tapes/wip-help.gif

Require wip

Set Shell "powershell"
Set FontSize 18
Set Width 1200
Set Height 680
Set Theme "Dracula"
Set Padding 20
Set TypingSpeed 60ms

Hide
# UTF-8 keeps wip's em dash under Windows PowerShell 5.1, which otherwise prints a hyphen.
Type@0ms "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8"
Enter
Type@0ms "function global:prompt { '$ ' }; Clear-Host"
Enter
Sleep 500ms
Show

# The full help is taller than the terminal; show its opening so the typed line stays in view.
Type "wip help | Select-Object -First 22"
Enter
Sleep 4s
