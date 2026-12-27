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

"wip" names where wip implements the feature today. Each citation is written as
`<file>.cs: <code>`, where `<code>` is text that file contains, rather than a line number, so it does
not drift as unrelated code moves; `ComposeDelegationNoteTests` checks every such citation in
this file. "Upstream" is the `4039b21e` branch state above, which is in no release.

| Feature | wip | Upstream | Delegate when |
|---|---|---|---|
| `image`, `command`, `environment`, `working_dir`, short-syntax `volumes` / `ports` | `ComposeFile.cs: string[] ServiceKeys =` | partly on branch; accepts narrower values (see "Value differences") | released with the value differences closed, and wip's identity scheme is reconciled (see below) |
| top-level keys other than `services` (`volumes`, `networks`, `x-*`, ...) — accepted and ignored | `ComposeFile.cs: document.GetValueOrDefault("services")` | only `version` and `name`; any other is rejected by the parser | upstream accepts each key; until then a file using any of them cannot be handed over |
| `build` (`context`, `dockerfile`, `args`) and build-context staging | `ComposeFile.cs: BuildKeys =`; built on `wip up` (`CliContext.cs: private void EnsureComposeImages(`), staged by `CliContext.cs: private int StageAndBuild(` | absent | upstream ships Compose `build:`; staging stays wip's until then |
| `depends_on` (`service_started`, `service_healthy`) and `healthcheck` | `ComposeFile.cs: SupportedConditions =` | absent | each is released; `condition: service_healthy` also needs `healthcheck` |
| `entrypoint`, `user`, `restart`, `profiles` | `ComposeFile.cs: string[] ServiceKeys =` | absent | each is released |
| `tty`, `stdin_open`, `networks`, `cap_add`, `dns` — accepted and ignored | `ComposeFile.cs: IgnoredServiceKeys =` | absent; rejected by the parser | upstream accepts each key; until then a file using any of them cannot be handed over |
| `${VAR}` interpolation and `.env` | `ComposeFile.cs: object? Interpolate(`; `Config.cs: new DotenvLoader(` | absent | upstream interpolates with the same rules |
| `up` / `down` / `stop` / `restart` | `Program.cs: UpCommand(`, `Program.cs: DownCommand(`, `Program.cs: Simple("stop"`, `Program.cs: Simple("restart"` | `up`, `stop`, `start`, `remove` on branch; no `down`, no `restart` | the matching upstream command is released, for each command, with the differences in "Command differences" closed; `remove` only prunes stopped containers and is not `down` |
| `ps` | `Program.cs: Simple("ps"` | on branch | released, and not before container creation moves (see "Command differences") |
| `logs` | `Program.cs: LogsCommand(` | on branch since #42410 (2026-12-11), but always for every service: it takes no service argument, while `wip logs [SERVICE]` follows one container | released with a way to select one service, and not before container creation moves (see "Command differences") |
| `sync:` mounts and `.env` values that wip adds to the containers it creates | `CommandBuilder.cs: VolumeSpecs(`, `CommandBuilder.cs: MergedEnvironment(` | absent; upstream creates containers from the compose file alone | not a delegation item, but `up` cannot move for a project that uses either until wip has a way to pass them |
| `run`, `exec` | `Program.cs: RunCommand(`, `Program.cs: ExecCommand(` | absent | each is released |
| multiple compose files, top-level `name` | not supported — one file from `ComposeBridge.cs: string FilePath(` | on branch | not a delegation item; see "Gaps in wip" |
| developer interactions, `doctor`, `init`, `sync` | wip | — | never; workflow layer |

### Value differences

Upstream accepting a key does not mean it accepts every value wip does. At `4039b21e`
(`ComposeSpec.cpp`):

- **`ports`** (`ParseComposePort`): only `HOST:CONTAINER` with two numeric ports. An address
  (`127.0.0.1:3306:3306`, as in `examples/node/compose.yml`), a protocol suffix, a range or a
  bare container port is rejected. wip passes the string to `wslc run -p` unchanged.
- **`volumes`** (`ParseComposeVolume`): only `SOURCE:/DESTINATION`, optionally ending in `:ro`
  or `:rw`. An anonymous volume (`/data`) or any other option is rejected.
- **`command`** (`ApplyComposeService`): the string form is split on spaces with no quote
  handling, so `sh -c "a && b"` is not rejected but runs with the wrong arguments. wip splits it
  as shell words. The list form is unaffected.
- **`working_dir`** (`ApplyComposeService`): only a path starting with `/`. wip passes the string
  to `wslc run -w` unchanged.

### Command differences

A command with the same name does not behave the same. At `4039b21e`:

- **`up` recreates.** `ComposeReconciler::Up` force-deletes the project's containers and creates
  new ones every time. `wip up` leaves a running container alone and starts a stopped one, so
  data in a container's writable layer survives it.
- **`up` always attaches.** `ComposeUpCommand` has no detach option, and cancelling it stops the
  project. `wip up -d` and `wip up --watch` need a detached start.
- **`create` then `start` is closer to `wip up -d`.** Neither attaches; `create` reuses the
  project's containers and `start` accepts running ones. But `create` reuses any nonempty set as
  it is, so a service added to `compose.yml` later is not created, while `wip up` creates each
  missing container. `wip restart` corresponds to `stop` then `start`, with the same gap.
- **Other commands find containers by label.** `ComposeService::ListContainers` (`ps`, `logs`)
  and the reconciler (`stop`, `start`, `remove`) see only containers carrying WSLC's project
  labels. Containers wip creates have none, so these commands cannot move before container
  creation does. Labelling wip's containers instead is rejected in
  [compose-native-identity-todo.md](compose-native-identity-todo.md).

## Why nothing can be delegated yet

1. **Nothing is released.** `wslc compose` exists only on `feature/compose`. Delegating to it
   would make wip depend on a branch build no user has.
2. **The parser fails closed.** Upstream rejects the whole document on the first key it does
   not support. A project using any wip-only key — `build`, `depends_on`, `healthcheck`,
   `entrypoint`, `user`, `restart`, `profiles`, or one that wip accepts and ignores (`tty`,
   `stdin_open`, `networks`, `cap_add`, `dns`, and top-level keys such as `volumes`,
   `networks` and `x-*`) — cannot hand even its supported subset to `wslc compose`. Nor can one
   with a `ports`, `volumes` or `working_dir` value outside upstream's syntax. wip would have to
   rewrite the file, which hides spec differences instead of removing duplication.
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
