# Prepare this take as described in README.md. Ollama and wip run inside the llm sandbox,
# which has no route out; the workflow runs llm-take.sh verify and cleanup afterwards.
Output docs/tapes/wip-init-ai.gif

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

# The image's working directory is a small Node.js project, /work/demo-app.
Type "wip sandbox exec --interactive llm -- bash --norc"
Enter
Wait+Line@30s /^container\$\s*$/
Sleep 500ms

Type@20ms "export WIP_AI_BASE_URL=http://localhost:11434/v1 WIP_AI_MODEL=qwen2.5:3b-demo"
Enter
Sleep 500ms

# timeout bounds the whole command; each Wait bounds the take if its prompt never appears.
# tee keeps wip's output, an error included, in the container for llm-take.sh verify.
Type "timeout --foreground 300 wip init --ai 2>&1 | tee /tmp/take.out"
Enter
Wait+Screen@30s /Describe the development environment/
Sleep 500ms

# Precise enough that the model returns a wip.yml that passes wip's validation; looser
# requests got sync: blocks it rejects. Naming the keys to use keeps out sync: {} and
# interaction: {}, which "No sync, no interaction" produced (an empty sync: turns sync on).
# llm-take.sh verify fails unless the saved file has only these keys and these values.
Type@30ms "One dependency named app: image node:20, workdir /app, volumes .:/app, command npm start, ports 3000:3000. Use only the keys version, mode, container and dependencies."
Enter
Enter
# Line, not Screen: the generated wip.yml fills the terminal, and once it scrolls, Wait+Screen
# no longer sees the newest rows. The prompt stays on the cursor line. The shell prompt ends
# the wait too, so a wip that exits with an error does not hold the take for the full wait;
# the "y" below then goes to the shell, the teardown records that, and verify fails with
# wip's output from /tmp/take.out.
Wait+Line@330s /Save this wip\.yml\? \[y\/N\]|^container\$\s*$/
Sleep 3s

Type "y"
Enter
Wait+Line@30s /^container\$\s*$/
Sleep 4s

Hide
# llm-take.sh verify reads this status after the take: wip's, not tee's. Only the wip | tee
# pipeline leaves two statuses. One means wip ended before its save question and the typed y
# ran in the shell, whose status is not wip's: write early instead.
Type@0ms "s=(${PIPESTATUS[@]}); if (( ${#s[@]} == 2 )); then echo ${s[0]}; else echo early; fi > /tmp/take.status; exit"
Enter
Sleep 2s
