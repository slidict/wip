# Backend matrix, 2026-12-07: Docker Desktop with the Docker VMM engine

Only `docker-desktop-vmm` was measured in this session. `wslc`, `wip` and
`docker-desktop-wsl2` were not run, so `docker-desktop-vmm/report.md` has no other
backend to compare against.

## Conditions

- Host, versions and settings: see `docker-desktop-vmm/environment.json`
  (Windows 11 Pro 26300.10075, i7-12700KF, 64 GB, Docker Desktop 4.101.0 / Engine 29.10.1,
  WSL 3.0.5.0, engine `EngineTypeWindows=docker-vmm`).
- Harness: `benchmark/scripts/Invoke-BackendMatrix.ps1` from branch `feat/backend-benchmark`
  at `7b07719`, defaults (10 runs, cold and warm), run from Windows PowerShell 5.1.
- Two local, uncommitted changes to that harness were needed to run it on this machine:
  - Docker Desktop is installed per user (`%LOCALAPPDATA%\Programs\DockerDesktop`); the
    harness only looked under `C:\Program Files\Docker\Docker`, so the lookup was widened.
  - `matrix-stats.ps1` contains a full-width colon in a regex; Windows PowerShell 5.1 reads
    the BOM-less file as CP932 and the regex fails to parse. It was replaced with `\uFF1A`.
  Neither change affects what is timed.

## Caveats

- **WSL source is N/A.** Docker VMM refuses to bind-mount files that live inside the WSL
  distro ("With Docker VMM, only files on Windows drives ... can be bind-mounted from WSL").
  Every WSL-source cell is N/A with that reason; nothing was substituted.
- **A WSLC workspace container was running throughout** (WSLC session count 1). It was idle,
  but it is a second VM on the host, so the resource baseline and every timing include it.
- **One cold restart was disturbed.** On `container-lifecycle` cold run 9, Docker Desktop
  showed a "lingering processes detected at startup" dialog (the previous `Docker Desktop.exe`
  had not exited yet) and was resolved by hand. That run's `infra_start_ms` is 137,388 ms;
  its container timings are in line with the other runs. Exclude that `infra_start_ms` value.

## Backend start (cold restarts)

`infra_start_ms` of the 59 undisturbed cold restarts across all scenarios:
median **2,520 ms**, min 2,411 ms, max 2,967 ms.

Reference only — from the older harness (`Invoke-Benchmark.ps1`), which times backend start
with the same `Start-DockerDesktopInfra` / `Start-WslcInfra` functions, in
`benchmark/results/20260915-2252` (Windows-side, median of 3 rounds):

| configuration | measured | backend start |
|---|---|---|
| wip (WSLC) | 2026-09-15 | 1,716 ms |
| Docker Desktop, WSL 2 engine | 2026-09-15 | 3,619 ms |
| Docker Desktop, Docker VMM engine | 2026-12-07 | 2,520 ms |

Windows build (26200 → 26300), Docker (29.8.0 → 29.10.1), WSL and wip versions all changed
between the two dates, and the September figures are 3 rounds each. Treat this as a direction,
not a measured difference: VMM starts faster than the WSL 2 engine did, and wip/WSLC still
started faster than VMM.
