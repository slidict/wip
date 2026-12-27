# Delegating `compose-native` to `wslc compose`

## Status: tracking — keep `compose-native`, delegate feature by feature as upstream ships

wip's `compose-native` mode reads `compose.yml` itself and drives `wslc` directly. Microsoft is
building native Compose support for WSLC on the `microsoft/WSL` `feature/compose` branch. This
note records how wip relates to that work: what it intends to hand over, what it keeps, and the
conditions under which a given feature moves. The live tracking record is
[Issue #120](https://github.com/slidict/wip/issues/120); this file is a snapshot of it, and the
Issue wins where they disagree.

## Direction

The architecture is meant to move gradually from

```text
wip -> custom Compose implementation -> wslc
```

toward

```text
wip -> developer workflow -> wslc compose
```

keeping a fallback implementation in wip wherever upstream support is not yet available.

- **Keep building what is needed today.** Upstream Compose existing on a branch is not a reason
  to stop implementing an overlapping feature that makes WSLC practical for real development
  work now.
- **Stay close to the Compose specification.** Compose-related behavior should match the spec
  as far as practical, so a project that later moves to `wslc compose` keeps the same meaning.
- **Delegate once upstream ships.** When WSLC officially supports a feature wip implements,
  prefer delegating it, and remove or simplify the wip implementation once the upstream one is
  stable.
- **Keep wip on the workflow layer.** Developer interactions (for example `wip rails console`),
  `doctor`, `init`, source synchronization and WSLC-specific workarounds are wip's own
  responsibility and are not delegation targets. Build-context staging is not on this list: it
  exists to serve Compose `build:` and moves with it.

## Upstream state as of this snapshot

Read on 2026-12-27 from the `microsoft/WSL` REST API and source.

| Check | Result |
|---|---|
| `feature/compose` head | `4039b21e` — "Merge multiple compose files in the session" (#42316), 2026-12-21 |
| `master` | no `src/windows/wslcsession/ComposeSpec.cpp`; Compose is not merged |
| Latest stable release | `3.0.5` (2026-11-03); release notes of `3.0.5`, `3.1.0` (prerelease, 2026-12-11) and the three before them do not mention Compose |
| microsoft/WSL#40948 "Compose support in WSLc" | open |

What the branch implements at `4039b21e`, read from the code:

- **Commands** (`src/windows/wslc/commands/ComposeCommand.cpp`, `CreateCommands`): `attach`,
  `create`, `kill`, `list`, `logs`, `ps`, `remove`, `start`, `stop`, `up`. Global options:
  repeatable `-f`, `--project-directory`, `-p`. `logs` takes `--follow`, `--since`, `--tail`,
  `--timestamps`, `--until`; `kill` takes `--signal`.
- **Top-level keys** (`ComposeSpec.cpp`, `ParseComposeDocument`): `version` (ignored), `name`
  (the project name) and `services`. Any other key rejects the document.
- **Service keys** (`ComposeSpec.cpp`, `c_supportedServiceProperties`): `container_name`,
  `image`, `environment`, `working_dir`, `command`, `volumes`, `ports`. Any other key rejects
  the document.
- **Multiple files** (`ComposeSpec::Parse`): documents merge in order — later scalars win,
  `environment` and `volumes` merge by key, `ports` append.
- **No interpolation.** Neither `ComposeSpec.cpp` nor the CLI-side
  `src/windows/wslc/services/ComposeService.cpp` substitutes `${VAR}` or reads `.env`.

## Feature map

"wip" names where wip implements the feature today, with line numbers as of the commit that adds
this note. "Upstream" is the `4039b21e` branch state above, which is in no release.

| Feature | wip | Upstream | Delegate when |
|---|---|---|---|
| `image`, `command`, `environment`, `working_dir`, short-syntax `volumes` / `ports` | `ComposeFile.cs` `ServiceKeys` (`:20`) | on branch | released, and wip's identity scheme is reconciled (see below) |
| `build` (`context`, `dockerfile`, `args`) and build-context staging | `ComposeFile.cs` `BuildKeys` (`:37`); `wip build` (`Program.cs:670`) | absent | upstream ships Compose `build:`; staging stays wip's until then |
| `depends_on` (`service_started`, `service_healthy`) and `healthcheck` | `ComposeFile.cs` `SupportedConditions` (`:38`) | absent | each is released; `condition: service_healthy` also needs `healthcheck` |
| `entrypoint`, `user`, `restart`, `profiles` | `ComposeFile.cs` `ServiceKeys` (`:20`) | absent | each is released |
| `${VAR}` interpolation and `.env` | `ComposeFile.cs` `Interpolate` (`:481`); `Config.cs:269` | absent | upstream interpolates with the same rules |
| `up` / `down` / `stop` / `restart` | `Program.cs:705`, `:744`, `:524`, `:527` | `up`, `stop`, `start`, `remove` on branch; no `down`, no `restart` | the matching upstream command is released, for each command; `remove` only prunes stopped containers and is not `down` |
| `ps` | `Program.cs:520` | on branch | released |
| `logs` | `Program.cs:806` | on branch since #42410 (2026-12-11) | released |
| `run`, `exec` | `Program.cs:780`, `:760` | absent | each is released |
| multiple compose files, top-level `name` | not supported — one file from `ComposeBridge.FilePath` (`ComposeBridge.cs:39`) | on branch | not a delegation item; see "Gaps in wip" |
| developer interactions, `doctor`, `init`, `sync` | wip | — | never; workflow layer |

## Why nothing can be delegated yet

1. **Nothing is released.** `wslc compose` exists only on `feature/compose`. Delegating to it
   would make wip depend on a branch build no user has.
2. **The parser fails closed.** Upstream rejects the whole document on the first key it does
   not support. A project using any wip-only key — `build`, `depends_on`, `healthcheck`,
   `entrypoint`, `user`, `restart`, `profiles` — cannot hand even its supported subset to
   `wslc compose`; wip would have to rewrite the file, which hides spec differences instead of
   removing duplication.
3. **Resource identity differs.** Containers and the network that `compose-native` creates have
   other names and no WSLC labels, so switching a project over strands the old set or collides
   with it. The divergence and its migration hazards are recorded in
   [compose-native-identity-todo.md](compose-native-identity-todo.md); that note was read at an
   earlier branch head (`dcf514b5`), and since then the branch has removed the service-level
   `name` alias (#42438) and added the top-level `name` as a project-name source.

## Gaps in wip that upstream already covers

Upstream accepts several `-f` files merged in order, and a top-level `name:`. wip reads exactly
one compose file and takes the project name from `compose.project` or the `wip.yml` directory.
Under the direction above these are candidates to implement in wip *if a project needs them
before upstream ships*, following the merge rules upstream and the Compose specification use,
so that behaviour does not change at delegation time. Neither is implemented by this note.

## How to update this note

When `feature/compose` moves, re-read the files named above at the new head rather than relying
on commit titles, and update the snapshot table, the feature map and the head commit together.
When a feature lands in a **stable** release, open an Issue to delegate it, citing the release
and the upstream file that implements it, and keep the wip fallback until the upstream
implementation is stable.
