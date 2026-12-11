# AI CLI providers: the confirmed-version gate

`--ai-provider claude` and `--ai-provider codex` run a vendor CLI with the user's own sign-in.
wip runs one only when the model provably has **no tools at all** for that exact version and
configuration. Both providers ship with an empty confirmed list, so today they refuse to run.
User documentation lives on the wiki page *AI-Assisted Initialization*.

## What is enforced, and where

| Rule | Code |
|---|---|
| `--ai-provider` / `WIP_AI_PROVIDER` / default, unknown values rejected | `AiProviderSelection` |
| `--allow-remote-ai` on every CLI run; `--url` refused | `CliContext.PrepareCliProvider` |
| Native executable from an absolute PATH search (`.exe` only on Windows), execute bit on Unix | `CliAiProvider.ResolveExecutable` |
| No administrator-managed configuration present | `CliAiProvider.Prepare`, `ManagedConfigurationPaths` |
| `--version` in the provider's confirmed set | `CliAiProvider.Prepare`, `ClaudeCodeProvider.Confirmed`, `CodexProvider.Confirmed` |
| Fixed argv through `ArgumentList`, prompt on stdin, empty temp working directory outside any repository, allow-listed environment | `CliAiProvider`, `CliProcessRunner` |
| Only a clean, tool-free success is accepted | `ClaudeCodeProvider.ParseOutput`, `CodexProvider.ParseOutput` |
| Answer validated as YAML and `Config` before it is shown or saved | `WipAiGenerator` |
| `wip doctor` only looks for the executable | `Doctor.CheckAiCli` |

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

Codex has no option that removes every model tool (some are added from the model's settings), so
its list stays empty until one exists.
