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
Type@0ms "function global:prompt { '$ ' }; Clear-Host"
Enter
Sleep 500ms
Show

# wip help takes no command name without --ai; per-command flags come from <command> --help.
Type "wip help"
Enter
Sleep 3s

Type "wip sync --help"
Enter
Sleep 3s
