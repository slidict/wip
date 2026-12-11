# Wiki terminal recordings

These twenty-five VHS tapes record real commands in PowerShell with a shared fixture
(the two local AI takes use their own, `llm.yml`).
The GIFs are recorded on a Windows host and committed next to their tapes.

## Tools

The host-tested versions are VHS 0.12.1, ttyd 1.7.7, and FFmpeg 9.0.2,
on Windows 11 with WSLC 3.0.3.0 (the workflow uses ttyd 1.7.3; see
"Updating the recording tools"). The first seven takes were recorded with
wip 2.12.0; the security-scan take needs wip 2.12.1 or newer, because it
declares `command:` on its sandboxes, which 2.12.0 rejects as an unsupported key.
The `wip-init`, `wip-ps`, `wip-config`, and `wip-volume` takes were recorded with
wip 2.14.0 and WSLC 3.0.5. The `wip-doctor` take was recorded by the
**Record tapes** workflow with wip 2.15.0 built from the recorded commit
(VHS 0.12.1, ttyd 1.7.3, FFmpeg 9.0.2). The `wip-version`, `wip-help`,
`wip-manual`, `wip-stop`, `wip-restart`, `wip-down`, `wip-exec`, `wip-run`,
and `wip-dispatch` takes were also recorded by the **Record tapes** workflow
with wip 2.15.0 built from the recorded commit (VHS 0.12.1, ttyd 1.7.3,
FFmpeg 9.0.2). The `wip-sandbox-relay` take was recorded by the **Record tapes**
workflow with wip 2.16.0 built from the recorded commit (VHS 0.12.1, ttyd 1.7.3,
FFmpeg 9.0.2). It needs wip 2.11.0 or newer: older versions reject the
`report_relay:` key and have no `wip sandbox relay`. The `wip-help-ai` and `wip-init-ai`
takes were recorded by the **Record tapes** workflow with wip 2.16.0 built from the recorded
commit (VHS 0.12.1, ttyd 1.7.3, FFmpeg 9.0.2). They run a Linux build of that wip inside a
sandbox, next to Ollama 0.40.21 (`llm.Dockerfile` pins the official image by digest) and
the `qwen2.5:3b` model. Install the recording tools from the
[VHS instructions](https://github.com/charmbracelet/vhs#installation),
[ttyd releases](https://github.com/tsl0922/ttyd/releases), and
[FFmpeg downloads](https://ffmpeg.org/download.html).
The VHS README requires ttyd and FFmpeg on `PATH` but specifies no minimum
versions for them. Record the actual versions with `vhs --version`,
`ttyd --version`, and `ffmpeg -version` when handing off a recording.
For example, install the recording tools with Scoop: `scoop install vhs ttyd ffmpeg`.

Also install `wip` itself and a working WSLC backend. Check `wip version` and
`wip doctor` before recording. PowerShell must be available for the tapes.
Run `prepare.sh` and the command blocks below from Git Bash or another Bash
with standard utilities (`cp`, `sed`, `date`, `mkdir`, `mktemp`, `mv`, `touch`).
The Bash running `prepare.sh` needs `wslc` on `PATH`. Use an English terminal and backend.

## Recording with the workflow

In GitHub Actions, open **Record tapes** and select **Run workflow**. Leave
`tapes` empty to record all slugs, or enter a space-separated selection:

```bash
gh workflow run record-tapes.yml -f tapes="wip-up wip-shell"
```

Download `tapes-<run number>-<run attempt>` from the run's **Artifacts** section. It contains
the generated GIFs and each take's preparation and VHS logs. Check the last
frame of every take, confirm the output is in English, and scan the whole GIF
for internal details before committing it. The workflow flags recordings with
fewer than three distinct images (counted by frame hash, so a blinking cursor alone does not pass) and keeps the GIF and logs for inspection.

A hung step fails its take instead of the whole job: preparation stops after
20 minutes and VHS after 10 (`prepare timed out`, `vhs timed out` in the job
summary), and takes not started within 55 minutes of the recording start are listed as
`skipped: budget`. A VHS whose browser never starts (its log stops after the `Set`
lines) is stopped after 90 seconds and the take runs again, in up to three attempts in
all. Each hung attempt that is followed by another keeps its log as
`logs/<slug>.vhs.start-hang-<n>.log`; the last attempt's log stays `logs/<slug>.vhs.log`.
When every attempt hangs, the summary lists `vhs start hung`. A VHS that prints its first
command just as it is being stopped is not run again, since that command may have run, and
is listed as `vhs stopped at start`. `logs/tools.log` records the VHS, ttyd and browser versions
and whether minimal `cmd` and PowerShell takes finish (`logs/probe-*`).
An empty `tapes` input records all twenty-five slugs in one job, including the long stop
and restart takes. Such a run has failed partway (the runner lost its connection, and
later takes started PowerShell with broken arguments, giving blank GIFs) and can also
reach the 55-minute budget. Enter a few slugs per run instead of leaving the input empty.

### Updating the recording tools

The workflow pins VHS, ttyd and FFmpeg in the `env` block at the top of
`.github/workflows/record-tapes.yml`. To move to a newer release, change the
tool's `*_VERSION` and its `*_SHA256` together: download the same release
asset the workflow names for the new version and take its SHA-256 with
`Get-FileHash -Algorithm SHA256` (or the digest GitHub shows for the asset).
A mismatch stops the run before anything is recorded. Update the versions listed
under **Tools** above when the recordings are made with the new tools.

The workflow uses ttyd 1.7.3, older than the host-tested 1.7.7: on the
`windows-latest` runner (the `windows-2025` image when this was checked), ttyd
1.7.4 and 1.7.7 crash with a segmentation fault as soon as a browser connects,
so every take hung until its time limit. A failed take's VHS log lists the
ttyd and browser processes it left; no `ttyd.exe` there points to this crash.
Before moving ttyd forward, run the workflow on one slug and check that the
`logs/tools.log` probes finish.

## Prepare the recording directory

Use a dedicated directory outside the checkout and outside a user profile.
For example, use `C:/wip-demo` from Git Bash on a Windows recording host.
Bind-mount sources must be accessible to the backend; avoid a WSL filesystem
path when WSLC expects a Windows filesystem path.

From the repository root, copy the assets:

```bash
mkdir -p C:/wip-demo/docs C:/wip-demo/scripts
cp -R docs/tapes C:/wip-demo/docs/
cp scripts/herdr-report C:/wip-demo/scripts/
# Only for wip-help-ai and wip-init-ai: a Linux wip from the same commit. Native AOT does
# not cross-compile from Windows, so this build is self-contained instead.
dotnet publish src/Wip.Cli/Wip.Cli.csproj --configuration Release --runtime linux-x64 \
  --self-contained -p:PublishAot=false -p:PublishSingleFile=true --output C:/wip-demo/linux-x64
cd C:/wip-demo
touch .wip-tapes-recording
```

Run every command below from this recording directory. `prepare.sh` copies
`docs/tapes/wip.yml` to `wip.yml`, gives each take a fresh network name, creates
`context/` and `source/message.txt`, and warms the build cache. It removes only
the fixture's containers and declared sandbox from the previous take, continuing
if cleanup fails (including when those resources are absent). Build and startup
failures still stop preparation. Reserve
the `wip-tapes` resource names for this fixture. The marker guards against
accidentally preparing a normal project directory.

The app and sandbox use `wip-tapes-app:latest`, built locally from the public
`ubuntu:latest` image. Its `CMD` traps SIGTERM/INT, terminates its child sleep,
and waits for it before exiting, so the sandbox stays alive and stops promptly;
the app overrides that command with its heartbeat loop. The sidecar uses Ubuntu
directly. Preparation builds the image with rsync, then runs `wip up -d` and
`wip down` to warm dependency images before recording. Warmup reuses the fixed
`wip-tapes-warm` network. It selects one fresh network per take afterward so
visible startup still shows network creation. No registry
credentials or private images are required. A nonempty `.dockerignore` enables context-copy
progress even on a local filesystem, and a changed payload forces the visible
build's one-second final step to run again.

## Generate

Prepare again before **each** take, including a retry:

```bash
bash docs/tapes/prepare.sh getting-started
vhs docs/tapes/getting-started.tape
bash docs/tapes/prepare.sh wip-up
vhs docs/tapes/wip-up.tape
bash docs/tapes/prepare.sh wip-build
vhs docs/tapes/wip-build.tape
bash docs/tapes/prepare.sh wip-shell
vhs docs/tapes/wip-shell.tape
bash docs/tapes/prepare.sh wip-logs
vhs docs/tapes/wip-logs.tape
bash docs/tapes/prepare.sh wip-sync
vhs docs/tapes/wip-sync.tape
bash docs/tapes/prepare.sh wip-sandbox
vhs docs/tapes/wip-sandbox.tape
bash docs/tapes/prepare.sh wip-security-scan
vhs docs/tapes/wip-security-scan.tape
bash docs/tapes/prepare.sh wip-init
vhs docs/tapes/wip-init.tape
bash docs/tapes/prepare.sh wip-ps
vhs docs/tapes/wip-ps.tape
bash docs/tapes/prepare.sh wip-config
vhs docs/tapes/wip-config.tape
bash docs/tapes/prepare.sh wip-volume
vhs docs/tapes/wip-volume.tape
bash docs/tapes/prepare.sh wip-doctor
vhs docs/tapes/wip-doctor.tape
bash docs/tapes/prepare.sh wip-version
vhs docs/tapes/wip-version.tape
bash docs/tapes/prepare.sh wip-help
vhs docs/tapes/wip-help.tape
bash docs/tapes/prepare.sh wip-manual
vhs docs/tapes/wip-manual.tape
bash docs/tapes/prepare.sh wip-stop
vhs docs/tapes/wip-stop.tape
bash docs/tapes/prepare.sh wip-restart
vhs docs/tapes/wip-restart.tape
bash docs/tapes/prepare.sh wip-down
vhs docs/tapes/wip-down.tape
bash docs/tapes/prepare.sh wip-exec
vhs docs/tapes/wip-exec.tape
bash docs/tapes/prepare.sh wip-run
vhs docs/tapes/wip-run.tape
bash docs/tapes/prepare.sh wip-dispatch
vhs docs/tapes/wip-dispatch.tape
bash docs/tapes/prepare.sh wip-sandbox-relay
vhs docs/tapes/wip-sandbox-relay.tape
powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Verify
bash docs/tapes/prepare.sh wip-help-ai
vhs docs/tapes/wip-help-ai.tape
bash docs/tapes/llm-take.sh verify wip-help-ai; bash docs/tapes/llm-take.sh cleanup
bash docs/tapes/prepare.sh wip-init-ai
vhs docs/tapes/wip-init-ai.tape
bash docs/tapes/llm-take.sh verify wip-init-ai; bash docs/tapes/llm-take.sh cleanup
```

Or generate all twenty-five sequentially on the recording host, stopping on failure. This
local loop has no time budget, and the workflow's per-run advice above does not apply to it:

```bash
for slug in getting-started wip-up wip-build wip-shell wip-logs wip-sync wip-sandbox wip-security-scan wip-init wip-ps wip-config wip-volume wip-doctor wip-version wip-help wip-manual wip-stop wip-restart wip-down wip-exec wip-run wip-dispatch wip-sandbox-relay wip-help-ai wip-init-ai; do
  bash docs/tapes/prepare.sh "$slug" || break
  vhs "docs/tapes/$slug.tape" || break
  if [[ $slug == wip-sandbox-relay ]]; then
    powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Verify || break
  fi
  if [[ $slug == wip-*-ai ]]; then
    bash docs/tapes/llm-take.sh verify "$slug" || break
  fi
done
if [[ -f .llm-take ]]; then bash docs/tapes/llm-take.sh cleanup; fi
```

The getting-started take begins without `wip.yml`. After showing `wip init`,
it installs `recording.yml` while hidden: the generated starter contains a
placeholder image and must be customized before use. Other tapes start with
the fixture installed in the recording directory. Shell, logs, sync, ps, stop, restart,
down, exec, and dispatch start with the app and its sidecar already running. The next
preparation tears down that stack. Run starts with no container running but keeps the
source volume that warmup mirrored, so its fresh container reads `/app/message.txt`.
Version, help, and manual need no stack, and preparation removes the warmup volume as
it does for init, config, volume, and doctor. The init take enters a
fresh subdirectory, writes the generic starter, and highlights its opening lines.
Reserve the `wip-init.XXXXXX` temporary directory pattern for this take. Preparation
cleans up earlier generated starters under that pattern. The config take shows the
effective fixture. The help take prints the opening of `wip help` through `Select-Object -First 22`: the
full help is taller than the terminal, and the typed line would scroll off. Its hidden
setup sets the console output encoding to UTF-8 so Windows PowerShell 5.1 keeps wip's
non-ASCII characters, such as the em dash in the `restart` description, instead of
replacing them. The other new takes print only ASCII. `wip help` takes no command name
without `--ai`; per-command flags come from `<command> --help`.
The manual take downloads the wiki over HTTPS. Its hidden setup defines a `wip` function
that runs the real executable with stderr merged and rewrites the account's
`$env:LOCALAPPDATA` to `%LOCALAPPDATA%`, so the visible command is just `wip manual` and
the cache path does not show the account name. Stop, restart, and down each run `wip ps` afterwards so the state
change is visible. The volume take uses the existing `scratch` declaration and shows
its status again after removing it.
The security-scan take appends an internal `scan` network plus `target` and
`scanner` sandboxes using the digest-pinned ZAP image, warms the image by
creating `target` (which serves `/tmp/index.html` over HTTP on port 8080), and
writes `target`'s internal IPv4 URL to `.target-url` before recording.
The sandbox relay take appends a `reporter` sandbox with `report_relay: true`, creates
it, and installs the repository's `scripts/herdr-report` shim and `demo-agent.sh` into
its `/tmp` (the workflow copies the shim into the recording directory, as the copy step
above does). Its hidden setup runs `relay-take.ps1`, which starts `report-stub.ps1` on a
random named pipe in place of Herdr and `wip sandbox relay reporter --upstream` against
that pipe, each in a hidden console, with `HERDR_PANE_ID` set to `demo-pane`. The stub
answers like Herdr and appends one line per report to `reports.log`; the relay logs to
`relay.log` (standard output goes to `relay.stdout.log`). The scripted agent, labelled `demo`, reports through the real shim, waits
for approval, and the take types `y`. The hidden teardown stops the stub and the relay;
preparation also stops them if an earlier take did not reach its teardown. The upstream
is a stub, so the take shows wip's side of the reporting path, not Herdr's display.
The local AI takes, `wip-help-ai` and `wip-init-ai`, install `llm.yml` as `wip.yml` and
skip the stack warmup. Nothing is installed on the host: Ollama runs in a sandbox. Preparation
builds `wip-tapes-llm:latest` from `llm.Dockerfile` and the Linux wip in `linux-x64/` with
`wip build`, then:

1. creates `llm-pull` on `llm-egress`, a network whose egress gateway reaches the internet
   but rejects the LAN, the host and other private destinations, checks that the sandboxes
   see at least three CPUs, and pulls `qwen2.5:3b` into the persistent `llm-models` volume
   (`ollama pull`, at most 15 minutes and never past the preparation limit);
2. creates `qwen2.5:3b-demo` from it with `ollama create`: the same weights with
   temperature 0, so the model does not sample, an 8192-token context (help --ai
   sends about 3500 tokens), and `num_thread 3`, matching `cpus`. Ollama otherwise starts a
   thread per CPU it sees, and with more threads than the quota allows, generation stalls.
   Temperature 0 does not make every run identical: the manual in the help prompt is
   downloaded live, so the log records its hash, and the takes' checks do not depend on the
   exact wording;
3. runs `wip manual` with `XDG_DATA_HOME` on the volume (`/models/data`, set in the image),
   so `llm` reads the manual offline;
4. destroys `llm-pull`, so nothing that can reach the internet runs during the take;
5. creates `llm` on the internal network `llm-internal` with `cpus: '3'` and `memory: 4g`,
   waits up to two minutes for `ollama serve` (the image's command) to answer, and checks
   that `ollama list` shows the model and the manual is on the volume;
6. logs three checks and stops if one fails: Ollama answers on loopback, `curl` from `llm`
   to `https://registry.ollama.ai/v2/` and to `http://1.1.1.1/` fails with a network error,
   and `wslc inspect` shows `NanoCpus` 3000000000 and `Memory` 4294967296;
7. loads the model with one short prompt, so the visible request does not include loading it,
   and logs Ollama's load and prompt times.

`cpus` is 3 because a hosted Windows runner has 4 vCPUs: a run that gave all four to `llm`
lost its runner.

Ollama listens on `127.0.0.1:11434` only, and wip inside the same container reaches it at
`http://localhost:11434/v1`, so the API never leaves the container. Each take opens
`bash --norc` in `llm` with `wip sandbox exec --interactive`, exports `WIP_AI_BASE_URL` and
`WIP_AI_MODEL`, and runs the wip command under `timeout --foreground 300` (`--foreground`
lets `wip init --ai` read the typed request), piped through `tee /tmp/take.out` so the whole
output, errors included, stays in the container. VHS `Wait` lines bound each pause, so a
request that never finishes fails the take instead of hanging it. `wip help --ai` prints
`manual: cached` and answers from the manual pages it selects. The help take asks "How do I
stop a sandbox?"; the manual's answer is `wip sandbox stop`, which keeps the container and
its mounts. The init take describes `/work/demo-app`, a small Node.js project in the image,
with a precise request that names the keys to use: looser ones made the model write `sync:`
blocks that wip rejects, or an empty `sync:` that turns sync on with its defaults. It waits on
the cursor line for the save question or the shell prompt, so a wip that exits with an error
ends the wait at once, and saves the result.
The image's `timeout` runs the real one and writes its exit status, wip's or 124 when the
limit stopped it, to `/tmp/take.status`, so a `y` that reaches the shell after an early exit
does not replace it. The hidden teardown leaves the sandbox.
`bash docs/tapes/llm-take.sh verify SLUG` prints `/tmp/take.out` into the take log and fails
unless the status is 0 and the result matches the request: for help, the output shows
`manual: cached` and names `wip sandbox stop`; for init, the saved `wip.yml`, also printed,
has only the `version`, `mode`, `container` and `dependencies` keys, however they are
quoted, and `wip config` shows it as mode `container` with container `app` and exactly one
dependency, `app`, with exactly the requested image, workdir, volume, command and port and
no other setting. Comparing `wip config`'s output, not the saved text, accepts any YAML
quoting or key order. `bash docs/tapes/llm-take.sh check-init SAVED EFFECTIVE` runs that
comparison alone on a saved file and its `wip config` output. The check reads the captured output, not the
screen, which VHS stops reading once the output scrolls. A take that fails verification is
not committed: the workflow keeps its GIF in `logs/` as `SLUG.unverified.gif`.
`bash docs/tapes/llm-take.sh cleanup` destroys both sandboxes, the volume, both networks and the egress gateway, then checks that each is gone
and appends the result to `llm-cleanup.log` (`cleanup: complete` or `cleanup: incomplete`).
For the networks and the gateway it runs `docs/tapes/wslc-present.ps1`, which reads wslc's
JSON output the way wip does, since the table output can cut long names short.
Each check has 30 seconds. A check that runs out of time is tried again, up to three
attempts, while cleanup stays 20 seconds inside `LLM_CLEANUP_TIMEOUT_SECONDS`; only when
every attempt runs out does the log say `could not check (exit 124)`.
The workflow runs verify after a successful take and cleanup after every local AI take,
even when preparation or VHS failed, each under its own limit (`LLM_VERIFY_TIMEOUT_SECONDS`,
`LLM_CLEANUP_TIMEOUT_SECONDS`), and adds `llm-cleanup.log` to the artifact's `logs/`.
Preparation also runs cleanup first while `.llm-take` shows an earlier take was not cleaned
up, and prints what that cleanup logged.
The workflow copies each take's preparation and VHS logs, and for a local AI take what
verify adds and `llm-cleanup.log`, into the job log as they are written, with workflow
commands turned off, so the live job log keeps the progress even if the runner is lost
before the artifact upload.

The sync take uses PowerShell `Start-Job` with absolute file paths because jobs
use a separate working directory. A hidden readiness marker confirms startup
before a second marker starts the three-second edit countdown; a 12-second
hidden pause covers job startup and its ten-second readiness timeout. The watcher
runs for eight seconds while the job edits the file, then the tape
reads `/app/message.txt` inside the container after Ctrl-C to show the result.

Outputs are `docs/tapes/<slug>.gif` in the recording directory. After inspecting
them, copy the GIFs into the checkout's `docs/tapes/` and commit them with
any changed source assets. Wiki pages reference the committed GIFs through
`raw.githubusercontent.com`; after the commit reaches main, use:

`![wip up demo](https://raw.githubusercontent.com/slidict/wip/main/docs/tapes/wip-up.gif)`

After the sandbox relay take, stop the hidden stub and relay before destroying
`reporter`. Run this from the recording directory even if VHS was interrupted:

```bash
powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Stop
```

VHS can exit successfully even when the hidden `-Verify` in the tape fails, so the local
steps above run `relay-take.ps1 -Verify` again after VHS and stop on a nonzero result, as the
workflow does.
If setup or report verification failed, `.relay-take.failed` records the reason.
Verification also fails if a report reached `reports.log` after the take showed it.
The workflow includes this failure in the take's VHS log and job summary, and adds
`relay.log`, `relay.stdout.log` and `reports.log` to the artifact's `logs/`.

After recording, run `wip down` and `wip sandbox destroy demo` (and
`wip sandbox destroy scanner` / `wip sandbox destroy target` after the security
scan take, `wip sandbox destroy reporter` after the sandbox relay take) with the
fixture installed. Remove the unused `wip-tapes-src` volume
with the backend's volume management commands once all fixture containers have
been removed.

`wip down` leaves networks behind. Warmup now reuses one network, but each take
that boots the stack after warmup can add one. Remove unused
fixture networks after each batch and before retrying if older batches remain.
Accumulated networks exhaust the default IPv4 address pools: startup fails with
"could not find an available, non-overlapping IPv4 address pool".

From the recording host, run `wslc network list`, then `wslc network rm NAME`
for each unused `wip-tapes-*` network, replacing `NAME` with its exact listed
name. Include older warmup networks and take networks. After the final batch,
remove the shared warmup network with `wslc network rm wip-tapes-warm` too.
Only remove fixture networks after their containers have been removed; keep
unrelated networks. The command follows the
[WSLC network cleanup example](https://github.com/microsoft/WSL/blob/master/test/windows/wslc/e2e/WSLCE2EHelpers.cpp).

Before accepting the new takes, confirm init displays the generated starter, ps shows both
running containers, config shows the effective fixture, volume ends at `not found`,
and doctor shows no `[FAIL]` line. Doctor's `[WARN]` about the local AI server is
expected where no Ollama or LM Studio server runs, as on the workflow runner. For the newer takes, confirm version shows
`wip <version>` followed by the WSLC version, help shows the typed `wip help` line, the description, usage, options, and the start of
the command list,
manual ends with `downloaded N manual page(s) to %LOCALAPPDATA%\wip\manual`, stop ends
with `wip ps` showing both containers `exited`, restart ends with both `running`, down
ends with both `not found`, exec prints `message.txt` and then `original`, run shows
`not found` for both containers and then `original`, dispatch prints
`hello from the container` twice, help-ai shows `manual: cached` and an answer naming `wip sandbox stop`, init-ai
shows a generated `wip.yml` without `sync:` or `interaction:` and `wrote /work/demo-app/wip.yml`, and sandbox relay ends with four `reports.log` lines
for `demo-pane  wip:reporter  demo` in the order `working`, `blocked`, `working`, `idle`.
Retake it if a line is missing: the relay restarts its FIFO reader after every report.

## Retake after a behavior change

| Tape / GIF slug | Wiki page | Recorded behavior |
| --- | --- | --- |
| getting-started | Getting Started | init, customize, doctor, build, up -d, hello, down |
| wip-up | wip up | network, sidecar, healthcheck wait, app, completion |
| wip-build | wip build | context-copy progress and completed build |
| wip-shell | wip shell | fixture's interactive shell, container$ prompt, one-line echo, exit |
| wip-logs | wip logs | live heartbeats with -f, Ctrl-C |
| wip-sync | wip sync | --watch, host edit, mirrored content, Ctrl-C |
| wip-sandbox | wip sandbox | create, status, list, exec --interactive, stop, destroy |
| wip-security-scan | wip security scan | security tools, sandbox create, security scan --tool zap --output, status, destroy |
| wip-init | wip init | create and display a generic starter |
| wip-ps | wip ps | primary and sidecar status after startup |
| wip-config | wip config | effective fixture configuration |
| wip-volume | wip volume | create, status, destroy, status |
| wip-doctor | wip doctor | fixture diagnostics, ending with the local AI server warning |
| wip-version | wip version | wip and WSLC versions |
| wip-help | wip help | opening of the top-level help |
| wip-manual | wip manual | wiki download with the cache path shown as %LOCALAPPDATA% |
| wip-stop | wip stop | stop the running stack, then ps shows exited |
| wip-restart | wip restart | restart the running stack, then ps shows running |
| wip-down | wip down | remove the running stack, then ps shows not found |
| wip-exec | wip exec | ls and cat /app/message.txt in the running app |
| wip-run | wip run | ps with nothing running, then cat /app/message.txt in a fresh container |
| wip-dispatch | wip dispatch | dispatch hello, then the same interaction as wip hello |
| wip-sandbox-relay | wip sandbox relay | a scripted agent reports working, blocked, working and idle through the relay to a stub upstream |
| wip-help-ai | wip help | inside the offline llm sandbox, help --ai answers one question from the local model |
| wip-init-ai | wip init | inside the offline llm sandbox, init --ai generates and saves a wip.yml for a small Node.js project |

When a command or output changes, edit the corresponding tape in this table.
Check flags in `src/Wip.Cli/Program.cs` and behavior in
`src/Wip.Cli/CliContext.cs`, `CliContext.Sandbox.cs`, or
`CliContext.Security.cs`. Update the shared fixture
and preparation script if inputs change, then regenerate every affected tape
using its prepare/render pair above. Keep the six visual settings aligned
with `docs/demo.tape`, except for the required PowerShell shell.
Inspect each retake, copy the regenerated GIF back into `docs/tapes/`, and
commit the updated GIF with its tape or fixture changes. Keep the same slug so
the Wiki's raw URL continues to work.

The fixture's `commands.shell` overrides the built-in bash/sh fallback.
It explicitly sets `interactive: true`: custom commands otherwise inherit
`interactive: false`, causing the shell to exit without accepting input.
`CliContext.Dispatch` and `CommandBuilder.Custom` use this setting; both require
`WindowsEnvironment.IsInteractive` (stdin and stdout must not be redirected)
to inherit the terminal and pass `-it` to the backend. The exec CLI's
`--interactive` default does not apply to a custom shell command. Record directly
in VHS's ttyd terminal without piping wip. The fixture uses bash `-i` without
profile files so `container$ ` remains distinct from the host's `$ ` prompt.
Accept the shell take only if `echo inside the container` prints one line
inside that container prompt, then `exit` returns to `$ `.

On the Windows recording host, `Set Shell "bash"` produced a successful VHS
exit and an empty GIF with only the background, even for a minimal echo tape.
`Set Shell "powershell"` rendered that minimal tape correctly. Keep PowerShell
when retaking these recordings; Bash is used only for preparation outside VHS.

Visible typing and sleeps budget roughly 6-20 seconds per take before VHS key
overhead. The sidecar waits two seconds; health probes poll once per second.
The watcher syncs once per second. Getting-started allows eight seconds for
startup, two seconds for hello, and two seconds for down; its init and doctor
steps have shorter display times. Sync allows three seconds for the final cat output.
The sandbox allows two seconds for creation and three seconds each for stop
and destroy. Status and list use 30ms typing and 250ms display pauses to keep
the nominal visible duration under 20 seconds. The shell has a 2.5-second entry
pause. These fixed `Sleep` budgets, without `Wait`, still need verification on
the recording host for the revised shell and sandbox takes.
Stop and restart run longer: each fixture container runs a shell or `sleep` as PID 1,
which ignores SIGTERM, so `wslc stop` waits for its timeout once per container. In the
first workflow recording, restart finished at about 21.5 seconds and the manual download
at about 9.4 seconds; their pauses are 24 and 12 seconds, a little margin for a slower
runner. With those pauses, the re-recorded manual GIF ends at about 12 seconds and the
restart GIF at about 27 seconds. Stop's 24-second pause covered its run in the first recording.
Preview each GIF: increase its `Sleep` if a command is unfinished, and reduce
idle time if needed to aim for 20 seconds. A longer host operation takes
precedence over the duration target; never hide an unfinished command.
For visible copy progress on fast disks, enlarge `context/payload/` after
preparation; the first and final counters may otherwise appear almost together.

Before delivery, inspect prompts and all output for personal paths or names.
The host prompt is fixed to `$ ` and the container prompt to `container$ `;
choose a neutral recording path because build and sync print absolute paths.
Use a clean recording account if diagnostics print machine-specific details.

## Recording notes from the Windows run

All seven tapes were attempted on the host: up, build, and logs rendered
successfully. Shell needed a Type string without escaped nested quotes. The
sandbox needed an image with a persistent CMD. Getting-started needed warm
dependency images and more startup time; sync needed job-startup coordination
and more time for both the second sync line and final cat output. These four
revisions were recorded again: getting-started reached hello and down without
garbled pull output, sync reached `updated on host`, and sandbox reached its
interactive exec and exit. Up, build, and logs remained successful. Shell still
ran echo on the host because its custom command lacked `interactive: true`;
the fixture now enables it, and the next host run confirmed `container$ `,
one-line echo output, and return to the host prompt. Sandbox still cut off at
stop: measured create/stop/destroy times were 0.87/10.36/0.90 seconds. Its
previous PID 1 sleep ignored SIGTERM until the ten-second kill timeout; the
revised CMD traps the signal and terminates and reaps its child. Keep the
three-second stop and destroy pauses and re-record sandbox to verify the fix.
Repeated batches also exhausted network pools; warmup now reuses one network,
and the cleanup steps above cover networks retained after recording. Avoid escaped
double quotes inside VHS Type strings; use plain text or a different outer
quote delimiter.

Record with a Windows account whose UI display language is English. wip's
error display follows the Windows UI language: `DisplayLanguage.cs` reads
`GetUserDefaultUILanguage`, so environment variables cannot switch it to English.
Never accept a GIF containing errors. Warm dependency images during preparation:
a pull during recording can introduce backend output, including garbled text on
a host with a different display language. Confirm that getting-started reaches
down, sync shows a second sync line and `updated on host`, and sandbox reaches
destroy before delivering the revised recordings.

## Notes from the local AI takes

Measurements and observations behind the choices above, kept apart from the procedure:

- With `num_thread` above the CPU quota, generation stalled: 38 tokens in four minutes,
  against a complete answer in under a minute with `num_thread 3`.
- On a 3-core local test, the help request took about 53 seconds (48 to read the prompt,
  5 to answer) and the init request about 10, against the 330-second `Wait`.
- Asked how to keep volumes, the model also wrote wrong things about `destroy` and an
  option wip does not have, so the help take asks how to stop a sandbox.
- "No sync, no interaction" in the init request made the model save `sync: {}` and
  `interaction: {}`; naming the keys to use did not, in five runs out of five.
- Ollama 0.40.21's `/v1/chat/completions` applies the Modelfile's temperature 0 when the
  request leaves it out: the same open question gave the same answer three times, and three
  different answers with `temperature: 1.0` in the request. The same help request still gave
  two wordings on two runs (the second reused the cached prompt), both naming
  `wip sandbox stop`.
