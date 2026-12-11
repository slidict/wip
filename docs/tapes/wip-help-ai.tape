# Prepare this take as described in README.md. Ollama and wip run inside the llm sandbox,
# which has no route out; the workflow runs llm-take.sh verify and cleanup afterwards.
Output docs/tapes/wip-help-ai.gif

Require wip

Set Shell "powershell"
Set FontSize 18
Set Width 1200
Set Height 680
Set Theme "Dracula"
Set Padding 20
Set TypingSpeed 60ms

Hide
# UTF-8 keeps the model's non-ASCII characters under Windows PowerShell 5.1.
Type@0ms "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8"
Enter
Type@0ms "function global:prompt { '$ ' }; Clear-Host"
Enter
Sleep 500ms
Show

Type "wip sandbox exec --interactive llm -- bash --norc"
Enter
Wait+Line@30s /^container\$\s*$/
Sleep 500ms

Type@20ms "export WIP_AI_BASE_URL=http://localhost:11434/v1 WIP_AI_MODEL=qwen2.5:3b-demo"
Enter
Sleep 500ms

# timeout bounds the request; the Wait bounds the take if the prompt never returns.
# The question names no volumes: asked how to keep them, the model also wrote wrong things
# about destroy and an option wip does not have.
# tee keeps the whole answer in the container: llm-take.sh verify checks it there, since the
# screen VHS can read stops at its first screenful once the answer scrolls.
Type `timeout --foreground 300 wip help --ai "How do I stop a sandbox?" 2>&1 | tee /tmp/take.out`
Enter
Wait+Line@330s /^container\$\s*$/
Sleep 5s

Hide
# The image's timeout already left wip's exit status in /tmp/take.status for llm-take.sh
# verify (llm.Dockerfile); leave the sandbox.
Type@0ms "exit"
Enter
Sleep 2s
