# Benchmarks

Two harnesses live here. Both write raw results, never estimates, and record what they could not
measure as N/A with the reason.

| Harness | Entry point | Compares |
|---|---|---|
| Backend matrix | `scripts/Invoke-BackendMatrix.ps1` | wslc, wip, Docker Desktop (WSL 2 engine), Docker Desktop (Docker VMM engine) across container lifecycle, image builds, git, file I/O, package installs, a test run, and host CPU and memory |
| HTTP app | `scripts/Invoke-Benchmark.ps1` | Docker Desktop and wip serving a small HTTP app under load, from PowerShell and from WSL ([wip-benchmark skill](../.claude/skills/wip-benchmark/SKILL.md)); `scripts/Measure-Storage.ps1` covers virtual disk growth |

The rest of this page is about the backend matrix.

## Backend matrix

### What it measures

One run of `Invoke-BackendMatrix.ps1` measures one backend:

| `-Backend` | What runs the containers |
|---|---|
| `wslc` | `wslc.exe` directly |
| `wip` | `wip.exe`, which drives wslc; the difference from `wslc` is what wip adds for the same operation |
| `docker-desktop-wsl2` | Docker Desktop, with its WSL 2 engine selected |
| `docker-desktop-vmm` | Docker Desktop, with its Docker VMM engine selected |

Every scenario runs from two source locations:

- `windows`: the source on the Windows file system (`-WindowsSourceDir`, default `%TEMP%\wip-bench-matrix`), with the CLI called from PowerShell.
- `wsl`: the source on the distro's own file system (`-WslSourceDir`, default `~/wip-bench-matrix` in `-WslDistro`), with the CLI called from bash in that distro.

The source is bind-mounted at `/work` in a toolbox container (`matrix/toolbox`: Ruby, Node.js and git on a digest-pinned base).

| Scenario | Metric(s) | cold | warm |
|---|---|---|---|
| `cli-startup` | `<cli> --help` | n/a | n/a |
| `container-lifecycle` | `container-start` (`run -d`), `container-ready` (start until the first successful `exec`, polled every 100 ms in the shell the calls are made from), `container-remove` (ok only when the container is gone afterwards: `wip down` exits 0 either way) | backend restarted before each run | backend already running |
| `image-build` | build of `matrix/fixture/build` (network-free) | `--no-cache`; the base image is already pulled | rebuild of an unchanged context |
| `git-grep`, `git-worktree` | `git grep`, `git worktree add` in a 5,000-file repository | backend restarted before each run | after one untimed run |
| `small-io`, `large-io` | 2,000 × 4 KiB files written, read, deleted; one 256 MiB file written with fsync, read, deleted | as above | as above |
| `bundle-install` | `bundle install` of `matrix/fixture/Gemfile` (pure-Ruby gems, pinned) | empty gem cache, downloads from rubygems.org | `--local` from a populated `vendor/cache`, no network |
| `npm-install` | `npm install` of `matrix/fixture/package.json` (pinned) | empty npm cache, downloads from the registry | `--offline` from a populated cache, no network |
| `test-run` | `node --test` over 40 generated files (1,000 tests) | backend restarted before each run | after one untimed run |
| `concurrent-test-run` (opt-in) | `-Concurrency` test-run calls released together once every PowerShell job has started; wall time from the first call's start to the last call's end | n/a | after one untimed run |
| `resources` | host CPU and memory, about once a second, in four phases, each sampled only once its state is reached: `baseline` (the measured backend stopped; the harness does not stop the others), `backend_idle`, `container_idle` (after the container accepts an `exec`), `active` (a CPU and file loop in one container, from the moment the loop signals that it runs) | n/a | n/a |

"Backend restarted" stops the backend's VM or session and starts it again, so the guest's page
cache and running state start empty. The Windows host's own file cache is not dropped; the
report says so.

### Separating the CLI from the backend

Each timed run records two times:

- `wall_ms`: the CLI call, timed in the shell it was made from (from the WSL source the call is timed inside bash, so starting the WSL launcher is excluded and kept separately as `origin_launch_ms`).
- `inner_ms`: the workload's own time, measured inside the container by `matrix/toolbox/inner.mjs`.

`overhead_ms = wall_ms - inner_ms` is what the CLI and the container lifecycle cost on top of
the work: create, start, mount, exit, remove. It also holds the workload's small setup inside
the container (creating its run directory, copying the Gemfile or package.json). Cleanup after
a run (deleting `node_modules`, a worktree) runs as a separate, untimed container. The report also subtracts the wslc median from
the wip median for every cell both measured: everything wip does differently for the same
operation (reading `wip.yml`, its checks, any extra wslc calls; for `container-lifecycle`,
`up -d` and `down` against `run -d` and `remove -f`), not only its process start-up. These are
medians of separate runs, not paired samples.

### Method

- Same hardware and settings for every backend. Run the backends one after another on the same host, with nothing else running, on AC power, with the same power plan. `environment.json` records the plan and the battery state, so a mismatch is visible.
- `-Runs 10` by default; one untimed warm-up (`-Warmups 1`) before each warm series.
- Statistics are the median, p10, p90 and IQR (linear interpolation between ranks, as Excel's `PERCENTILE.INC`), min and max, over successful runs only. Failed runs are counted and kept in `runs.csv` with their error; they are not retried silently.
- Every raw sample is kept: `runs.csv` (one row per timed run) and `samples.csv` (one row per host sample).
- Network: package-install cold runs download from the public registries, so they include network time and vary with it; warm runs install offline. Image builds and every other workload use no network. The toolbox image and the build fixture's base image are prepared before timing starts.
- Same image: after building the toolbox, the preflight reads its image ID (`sha256:...`), and every backend runs that ID, not the tag. For `wip`, each source location gets a `wip.yml` generated from `matrix/wip.yml` with that ID as its image and `-BuildImage` as its build tag. If the ID cannot be read, the preflight fails and the backend is N/A.
- Relative `-WindowsSourceDir` and `-OutDir` are resolved to absolute paths once, at start-up.
- The end of a run stops the backend only when it was confirmed stopped at the start. A WSLC session count that cannot be read counts as running, so a session the harness did not start is never terminated at the end. (Cold runs and the resource baseline still terminate the session, which is why the harness refuses to run beside containers it did not create.)
- Isolation: the harness refuses to run while the backend has containers it did not create, because the cold runs restart the backend. Only its own `wip-bench-matrix` counts as its own; the older benchmark's `wip-bench` container makes it refuse too. It creates one container at a time (`wip-bench-matrix`) and removes it after each use. A leftover one is removed before each start, before each backend stop (so before every cold run) and at the end; when it cannot be removed, the affected run fails with the reason, and a failure at the end is written to `run.log` and shown as a warning. It never prunes images, volumes or build caches.

### Running it by hand

The matrix is run by hand on one physical Windows machine, one backend at a time, in the order
below. Every command is run from the repository root in PowerShell. Plan for a long session:
cold runs restart the backend ten times per scenario and source location.

#### 1. Check the prerequisites

```powershell
.\benchmark\scripts\Test-MatrixPrerequisites.ps1
```

It changes nothing and always exits 0. For each backend and source location it prints
`available` or `n/a` with the reason (the same decision the run makes), and `warn` for
anything that weakens the results: the other backend still running, running on battery, low
disk space, or a package registry that cannot be reached. Rerun it after every switch below.

#### 2. Prepare the machine

- Same machine, plugged in, same power plan for every backend; close other applications.
- Leave Windows, WSL, and every tool at the same version for the whole session. If anything
  updates in between, rerun the backends measured before it, each into a new directory: a run
  refuses an `-OutDir` that already holds results, and leaves those results unchanged.
- Run a short check of the plumbing first:

  ```powershell
  .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend wslc -OutDir $env:TEMP\matrix-check -Runs 2 -Cache warm -Source windows -Scenarios cli-startup,git-grep,small-io
  ```

#### 3. Measure each backend

```powershell
$out = ".\benchmark\results\matrix-$(Get-Date -Format 'yyyyMMdd')"
```

1. **Native WSLC.** Quit Docker Desktop if it is running, so its VM does not compete for CPU and
   memory. The check must show `backend wslc` as `available` and `isolation` as `ok`.

   ```powershell
   .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend wslc -OutDir "$out\wslc"
   ```

2. **wip + WSLC.** Nothing to switch: wip drives the same WSLC, and the difference between this
   run and the previous one is wip's own CLI. Run it right after the WSLC run.

   ```powershell
   .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend wip -OutDir "$out\wip"
   ```

3. **Docker Desktop, WSL 2 engine.** Start Docker Desktop. In its settings, select the WSL 2
   based engine and turn on WSL integration for the distro used as the WSL source (`Ubuntu` by
   default); apply and let Docker Desktop restart. Make sure no WSLC session is running: the
   check's `isolation` line lists them. The check must show `backend docker-desktop-wsl2` as
   `available`.

   ```powershell
   .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend docker-desktop-wsl2 -OutDir "$out\docker-desktop-wsl2"
   ```

4. **Docker Desktop, Docker VMM engine.** In Docker Desktop's settings, select the Docker VMM
   engine, apply, and let it restart. The option's name and place depend on the Docker Desktop
   version, and not every version or platform offers it; the check reads the setting and shows
   `backend docker-desktop-vmm` as `available` only when it is selected. Run it either way: when
   the engine is not available, the run records N/A with the reason, which belongs in the report.
   The settings file's representation of the engine also changes between Docker Desktop
   releases. The harness reads an engine named by value (such as `"EngineTypeWindows":
   "docker-vmm"`) and boolean settings whose name contains `vmm`; when it recognises neither, the
   reason lists the engine-like keys it found, so the representation can be added.

   ```powershell
   .\benchmark\scripts\Invoke-BackendMatrix.ps1 -Backend docker-desktop-vmm -OutDir "$out\docker-desktop-vmm"
   ```

5. Switch Docker Desktop back to the engine you normally use.

The harness never switches engines, installs anything, or stops a backend it was not asked to
measure. It refuses to start while the backend has containers it did not create, because the
cold runs restart the backend.

Useful options: `-Scenarios` (any subset of the table above), `-Cache cold` or `-Cache warm`,
`-Source windows` or `-Source wsl`, `-Concurrency` with `-Scenarios concurrent-test-run`,
`-ResourceSampleSec` (default 30 s per phase), `-WslDistro`.

The first run in each source location writes the fixture there (the git repository and the test
files), untimed and once per backend, and then seeds the warm package caches, each only when its
scenario runs warm; a seed that fails (a registry outage, for example) makes only that
scenario's warm runs N/A. The harness writes only into a source directory that does not exist,
is empty, or holds its `.wipbench-owned` marker, so pointing `-WindowsSourceDir` or
`-WslSourceDir` at a project never replaces its files. Delete `%TEMP%\wip-bench-matrix` and
`~/wip-bench-matrix` in the distro afterwards to remove the fixture.

#### 4. Build the report

```powershell
.\benchmark\scripts\New-MatrixReport.ps1 -ResultDir "$out\wslc", "$out\wip", "$out\docker-desktop-wsl2", "$out\docker-desktop-vmm" -OutFile "$out\report.md"
```

Then write the narrative from [`matrix/REPORT-TEMPLATE.md`](matrix/REPORT-TEMPLATE.md).

#### 5. Sanitize before publishing

The harness already writes results without user names, host names, domain names, local absolute
paths, IP addresses that identify a network, MAC addresses or e-mail addresses, and it never
reads serial numbers. `environment.json` keeps what reproduces the run: the hardware model
class, CPU, memory, Windows build, WSL and kernel versions, tool versions, the engine and
resource settings, and image digests. Before publishing, run the sanitize step on the whole
directory anyway, then the check:

```powershell
.\benchmark\scripts\Protect-MatrixResults.ps1 -ResultDir $out
.\benchmark\scripts\Protect-MatrixResults.ps1 -ResultDir $out -Check
```

The first command rewrites every `.csv`, `.json`, `.md`, `.log` and `.txt` file with placeholders
(`<path>`, `<ip>`, `<mac>`, `<email>`, `<redacted>`). The second changes nothing, lists any line
that still matches by file, line and kind (never the value), and exits 1 if there is one. For
results copied from another machine, pass that machine's user and host names with
`-Identifiers`. No pattern catches everything: read the files before publishing.

#### Expected result files

```text
benchmark/results/matrix-<date>/
  report.md                      combined report (step 4)
  summary.json                   the combined report's statistics
  wslc/                          one directory per backend, each with:
    runs.csv                       every timed run, raw
    samples.csv                    host CPU and memory samples, raw (resources scenario)
    environment.json               versions, settings and conditions
    report.md                      that backend's tables
    run.log                        progress log
  wip/
  docker-desktop-wsl2/
  docker-desktop-vmm/
```

A backend that could not be measured still has `runs.csv` (N/A rows with the reason),
`environment.json`, `report.md` and `run.log`; it has no `samples.csv`.

### N/A rules

A cell is N/A, with its reason in the `note` column and in the report, when:

- the backend's CLI or application is not installed;
- Docker Desktop is not set to the engine named by `-Backend` (read from its settings file; the harness never switches the engine);
- the source location cannot be reached: the distro does not start, the CLI is not reachable from it, or the container does not see a sentinel file written into the location through its bind mount (an empty mount would otherwise measure the wrong file system);
- a cold image build is requested but the CLI's own `build --help` does not list `--no-cache`;
- the fixture could not be prepared in that location;
- a warm-up failed, so the warm state was not reached: that scenario, source location and cache state only;
- for the Docker Desktop backends from the WSL source, `docker` inside the distro does not reach the engine, or reaches a different engine than Docker Desktop on Windows (compared by `docker info` engine ID; a docker context, `DOCKER_HOST` or a daemon of the distro's own); the Windows source is still measured;
- the source directory exists, is not empty and was not created by the harness;
- a warm package cache could not be seeded: that package scenario's warm runs only;
- the preflight (toolbox image build, base image pull, the check for containers the harness did not create) fails: every cell of that backend, with the reason.

One unavailable source location never stops the other: each is prepared and checked on its
own, cold runs from the Windows source do not wait for the WSL integration, and a failed
warm-up affects only its own combination.

Nothing is substituted for an N/A cell: another backend's or location's result never stands in
for it.

### Files

| File | Contents |
|---|---|
| `runs.csv` | Every timed run: backend, source, scenario, metric, cache, run, status (`ok`, `failed`, `na`), `wall_ms`, `inner_ms`, `overhead_ms`, `origin_launch_ms`, `infra_start_ms` (cold runs), exit code, note |
| `samples.csv` | Host samples from `sample-host.ps1`: CPU %, memory used and free, the backend's process working sets, and the VM working set in its own column |
| `environment.json` | Hardware model class, Windows build, power plan, battery, CPU, memory, Defender real-time protection, whether the other backend was running, WSL version and `.wslconfig`, wslc and wip file versions and `wip --version` (which prints the WSLC version too), Docker Desktop's version, Docker Desktop's engine and resource settings, image IDs and digests, and every harness option |
| `report.md` | Tables generated from the above |
| `run.log` | Progress log |

Nothing private is written in the first place; see step 5 above for the rules and the sanitize step.

Write the narrative report from [`matrix/REPORT-TEMPLATE.md`](matrix/REPORT-TEMPLATE.md).

### Tests and CI

```powershell
./benchmark/scripts/Test-BackendMatrix.ps1
```

It checks the statistics, the parsing of tool output and settings, the report, the sanitizer
and its check, the prerequisite check, that every benchmark script parses and every JavaScript
file passes `node --check`, and that an unavailable backend produces only N/A rows with nothing
private in them. It needs no backend.

CI runs it on Windows and Linux on every pull request (`.github/workflows/test.yml`). CI never
runs a benchmark: the only call to the entry point in the tests asks for `wslc` on a machine
without it, which records N/A and measures nothing, and the test skips that call wherever wslc
is installed.
