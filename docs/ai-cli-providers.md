# AI CLI providers: the confirmed-version gate

`--ai-provider claude` and `--ai-provider codex` run a vendor CLI with the user's own sign-in.
wip runs one only when the model provably has **no tools at all** for that exact version and
configuration. Both providers ship with an empty confirmed list, so today they refuse to run.
User documentation lives on the wiki page *AI-Assisted Initialization*.

## What is enforced, and where

| Rule | Code |
|---|---|
| `--ai-provider` / `WIP_AI_PROVIDER` / default, unknown values rejected | `AiProviderSelection` |
| `--allow-remote-ai` on every CLI run; `--url` with a CLI provider refused, `--url` alone selects openai-compatible | `CliContext.PrepareCliProvider`, `CliContext.ResolveAiProvider` |
| An executable file from an absolute PATH search (a native `.exe` on Windows; on Unix any file with the execute bit, scripts included), run through its final link target | `CliAiProvider.ResolveExecutable` |
| No administrator-managed configuration present (files, folders, Claude Code's Windows policy registry keys, macOS managed preferences); server-delivered policies are not detected | `CliAiProvider.Prepare`, `ManagedConfigurationSources` |
| Exactly one `--version` line in the provider's format, with a version in the confirmed set; checked again right before every run | `CliAiProvider.Prepare`, `CliAiProvider.Generate`, `ClaudeCodeProvider.Confirmed`, `CodexProvider.Confirmed` |
| Fixed argv through `ArgumentList`, prompt on stdin, empty temp working directory with no repository or instruction files above it, allow-listed environment (CA-bundle variables included, proxy variables not) | `CliAiProvider`, `CliProcessRunner` |
| An abandoned run stops the CLI's process tree, then the processes still holding its pipes (Windows: Job object; Linux: `/proc`; macOS: tree only) | `CliProcessRunner`, `CliLeftovers` |
| Only a clean, tool-free success is accepted | `ClaudeCodeProvider.ParseOutput`, `CodexProvider.ParseOutput` |
| Answer validated as YAML and `Config` before it is shown or saved | `WipAiGenerator` |
| `wip doctor` only looks for the executable and managed configuration | `Doctor.CheckAiCli` |

There is no option or environment variable that widens the confirmed list.

## Confirming a version

A version is added to `Confirmed` in a reviewed change, together with what was checked, on a
machine signed in to the CLI and with no managed configuration:

1. The tool list the model receives under wip's argv is empty (built-in, MCP, plugin, hook and
   any tool the CLI adds from the model's own settings).
2. A prompt that asks the model to run a command, read or write a file, or fetch a URL produces
   no tool event and no change in the temp working directory or elsewhere.
3. The output shape the parser expects (Claude's single `result` object; Codex's JSONL turn) and
   the exit codes for success, signed-out, expired sign-in and rate limiting.
4. The existing sign-in is found from the empty working directory with the reduced environment,
   on each supported platform and install method.
5. `Ctrl-C` and the timeout leave no process behind.
6. The files the CLI reads from the working directory's ancestors are all in wip's marker list,
   and the places it reads managed policy from are all in `ManagedConfigurationSources`.

Codex has no option that removes every model tool (some are added from the model's settings), so
its list stays empty until one exists.
