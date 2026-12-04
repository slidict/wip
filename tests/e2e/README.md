# End-to-end tests against real WSLC

Everything else in `tests/` runs without WSLC on purpose. The unit and golden suites prove
what wip *would* send to `wslc` — they replay a corpus and compare argv arrays — which is why
they run on Linux and macOS too, and why they stay fast. What they cannot prove is that
`wslc` accepts any of it.

This directory is the other half: `run-e2e.ps1` drives the published `wip.exe` through the
whole lifecycle against real containers and asserts on exit codes and output. A renamed
`wslc` flag, or a different shape for `wslc list --format json`, fails here rather than in
someone's terminal.

**Nothing else depends on it.** The `Test` workflow does not run this, and no test in
`tests/Wip.Tests` reaches WSLC — that separation is the point, not an oversight.

## What it covers

| Step | Asserted |
|---|---|
| preflight | `wslc version`, and `wslc run --rm <base image> echo …` — the environment, before any wip command |
| `wip version` / `wip config` | exit 0; wip resolves `wslc` and reads the fixture |
| `wip build` | exit 0; builds `wip-e2e:latest` from the fixture Dockerfile |
| `wip up -d` | exit 0; `wslc list --all` shows the container **running**, and `wip ps` reports the same state (the state column, not just the name) |
| `wip exec` | exit 0 and the build-time marker comes back; an `interaction:` entry (`wip marker`) reaches the same container |
| `wip exec` (failing command) | a non-zero status inside the container is forwarded as wip's own |
| `wip run` | exit 0, the marker is echoed, and the long-lived container is untouched |
| `wip down` | exit 0; the container is gone from `wslc list --all` |
| sandbox command override | a one-shot CMD image remains running with a declared command; without it, create reports failure and the container exits |
| sandbox resource and privilege limits | `sandbox-security.ps1`: inspect records the declared CPU, memory, user and dropped capabilities; inside the container `cpu.max`, `memory.max`, `id -u` and the capability masks agree; `chown` fails without `CAP_CHOWN` after working on a control sandbox; the limits survive stop and resume; an owned container without them is refused until destroyed and recreated |
| egress gateway | `egress-gateway.ps1`: with a gateway built from `gateway/` (and a delayed variant) passed through `WIP_EGRESS_GATEWAY_IMAGE`, internet TCP and the declared resolver work; another resolver, the host's addresses, another network's container, the uplink gateway, `169.254.169.254`, the gateway's own ports and the discovered public address are blocked; route changes fail inside the sandbox; nothing leaves while the gateway is stopped (and `exec` is refused), before a delayed gateway has applied its rules, or after a restart until it is verified; a failing discovery URL blocks egress and refuses the start; an overlapping subnet is refused |
| lightweight security scan | the engine scans an internal HTTP target, collects its report and omitted-check data, and records zero successful external probes |

## Running it locally

Requires Windows with WSL2 and WSLC, and PowerShell 7 (`pwsh`).

```powershell
dotnet publish src/Wip.Cli/Wip.Cli.csproj -c Release -r win-x64 -o artifacts/win-x64
pwsh tests/e2e/run-e2e.ps1 -Wip artifacts/win-x64/wip.exe
```

Useful switches:

- `-BaseImage mirror.example/alpine:3.20` — build on something other than Docker Hub's
  `alpine:3.20`. The script rewrites the `FROM` line in its scratch copy, so the checked-in
  `Dockerfile` must keep that line a plain `FROM <image>`.
- `-KeepWorkspace` — leave the scratch project behind instead of deleting it.
- `-Wslc C:\path\to\wslc.exe` — used for the preflight and for diagnostics only; wip still
  resolves its own `wslc` through `wip.yml`.

The fixture is copied to a scratch directory under `RUNNER_TEMP`/`TEMP` before anything runs,
so a checkout on the WSL filesystem does not reach `wslc` as a UNC path — see
[Running it from a WSL2 shell](../../README.md#running-it-from-a-wsl2-shell).

Cleanup removes the `wip-e2e-app` container whether the run passed or failed, and the
fixture's `command: sleep 600` bounds the container's life even if the script is killed
outright. The `wip-e2e-net` network and the `wip-e2e:latest` image are left in place — both
are reused by the next run, and the CI runner is thrown away regardless. Named sandbox and
volume fixtures use a unique resource namespace; their consumers are inspected for fixture
ownership before removal. Volume finalizers explicitly remove only the declared owned
storage after consumers are gone. Nonzero cleanup fails the run. Failed runs keep the scratch
configuration/journal for recovery, even without `-KeepWorkspace`.

## Sandbox command overrides

`sandbox-command.ps1`, called by `run-e2e.ps1`, builds `Dockerfile.sandbox-command` from the
already built fixture image. It clears ENTRYPOINT and uses a one-shot `/bin/true` CMD. Two
sandbox configurations use that same image: `command: [sleep, '600']` must create a running
sandbox with sleep as PID 1 and remain running after a delayed check; omitting `command`
must fail creation and report an exited container.

This tests command/CMD replacement, not ENTRYPOINT replacement. A fixed image ENTRYPOINT is
unchanged by the sandbox command field. Each external invocation in this scenario, including
build, status and cleanup, has a bounded deadline. Sandbox cleanup verifies ownership; the
built image uses a tag containing the run's resource namespace. After sandbox cleanup, the
finalizer deletes only that tag, with `wslc rmi`. A failed deletion fails the run the way other
cleanup failures do, without replacing whatever the assertions reported first.
Real WSLC execution runs in the Windows e2e workflow; the unit suite does not execute this
scenario.

## Security scans

`security-scan.ps1`, called by `run-e2e.ps1` on every pull request, exercises the engine with a
small reviewed scanner script and the internal-only `ScanHarness` executable. It does not
register a test scanner in the production tool table. A namespace-scoped target image is
built from the existing Alpine fixture; the scanner runs the fixed script using a resolved
immutable Alpine reference. The script sends HTTP to the declared internal target and writes
raw report JSON plus omitted-check information. During execution it probes forbidden egress
paths, rejects unsupported probes, and records zero successful external attempts. Every
external invocation and cleanup has a deadline, and built fixture tags are removed after
their consumers.

The workflow publishes the harness alongside the CLI:

```powershell
dotnet publish tests/e2e/ScanHarness/ScanHarness.csproj -c Release -o artifacts/scan
pwsh tests/e2e/run-e2e.ps1 -Wip artifacts/win-x64/wip.exe -ScanHarness artifacts/scan/scan-fixture.exe
```

`zap-scan.ps1` is separate and uses the production CLI with `--tool zap`. The workflow invokes
it only for `schedule` and `workflow_dispatch`, never `pull_request`. It downloads the pinned
ZAP image, creates a nonroot scanner sandbox and a single unauthenticated internal HTTP page,
then checks the native JSON report, provenance, omitted-check information and stopped scanner.
Warnings are allowed only when a report is returned; scan errors or timeouts fail the test.
The download has a ten-minute bound and the short scan a separate outer deadline. Cleanup
uses the dedicated namespace and destroys the scanner and target through ownership checks.
It reuses the previously built target fixture image and does not build a new ZAP image.

```powershell
pwsh tests/e2e/zap-scan.ps1 -Wip artifacts/win-x64/wip.exe -Wslc C:\path\to\wslc.exe
```

ZAP's compressed image is about 1.12 GiB. Keeping it out of pull-request runs avoids spending
the 45-minute job budget on a large download and avoids making unrelated changes depend on
registry availability. Both scenarios need real Windows WSLC; they cannot run in the Linux
sandbox used for the managed unit suite.

## The terminal half

`pty-session.ps1` covers what only exists when a terminal does: whether the container's
shell sees a tty, the size it reads, whether a resize reaches it, whether Ctrl-C arrives as
an interrupt rather than as a byte of text, and whether `sandbox attach` reaches the main
process. The fixture image's CMD ticks once a second so an attached session has something to
show for itself; nothing else in the suite reads that output.

A CI runner has no terminal, but that only means nobody hands one over — a process can create
one. [`PtyHarness`](PtyHarness) calls `CreatePseudoConsole` (ConPTY), starts wip inside that
console, and drives the session from a script of directives (`send`, `expect`, `resize`,
`ctrl-c`, `eof`, `sleep`). Publish it alongside `wip.exe`:

```powershell
dotnet publish tests/e2e/PtyHarness/PtyHarness.csproj -c Release -o artifacts/pty
pwsh tests/e2e/run-e2e.ps1 -Wip artifacts/win-x64/wip.exe -PtyHarness artifacts/pty/pty-harness.exe
```

Two things the harness learned the hard way, both documented at their call sites:

- A process attached to a pseudo console still inherits the creator's standard handles when
  the creator has its own, so a CI step's redirected pipes reach the child and `isatty` is
  false — measured as `IsInputRedirected=True` in a correctly sized 80x24 console, with
  `wslc exec -i` then failing with `ERROR_INVALID_HANDLE`. The harness therefore starts the
  command through a second stage that opens the console's own `CONIN$`/`CONOUT$` first.
- Closing the console's input before the session ends is read as the terminal going away. The
  close event reaches `wslc`, which dies with `STATUS_CONTROL_C_EXIT`, and wip faithfully
  reports that instead of the status the shell chose. A session that ends itself is given the
  chance to; the outcome is written to `--result` before anything is closed, which is why the
  assertions read that file rather than the harness's own exit code.

## The report relay

`relay-lifecycle.ps1` runs `wip sandbox relay` against the `relay-fixture` sandbox
(`report_relay: true`). Herdr is not on the runner. On Windows the relay uses `--upstream` as a
local named pipe name, so a second pwsh serves that pipe, records each request and answers like
Herdr. The scenario checks FIFO creation, owner and mode; reuse and refusal of an existing FIFO;
the per-sandbox lock; delivery of a `herdr-report` line with relay-stamped `source` and
`pane_id`; refusal of a sandbox-supplied `pane_id`; and reader recovery after `cat` exits.

## In CI

[`.github/workflows/e2e-windows.yml`](../../.github/workflows/e2e-windows.yml) runs it on
`windows-latest`. It publishes `wip.exe` and the test harnesses, sets up WSLC, then runs this
script. It runs on every pull request, plus weekly and on demand. The separate `Test`
workflow runs without WSLC.

Both E2E and [Record tapes](../../.github/workflows/record-tapes.yml) use
[`setup-wslc`](../../.github/actions/setup-wslc/action.yml) to update stable WSL from GitHub
with `wsl --update --web-download` and put `wslc` on PATH. Its **Verify wslc is available**
step reports a missing backend before a test or recording starts.

## Adding a case

Keep fixtures minimal and use only disposable data. `volume-lifecycle.ps1` tests declared
storage via explicit backend `--mount type=volume` consumers: persistent data survives
container recreation; two references protect ephemeral storage until final detach; the
next ephemeral cycle is empty. This verifies storage without implementing the subsequent
sandbox mount integration. Bind-mount/path-resolution coverage remains separate.
