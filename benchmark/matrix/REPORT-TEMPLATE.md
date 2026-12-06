# Backend matrix report: <date>

Copy this file next to the results, fill each section, and paste the tables that
`New-MatrixReport.ps1` generated. Write only what the raw files show. Delete these instructions.

## Summary

Three to five sentences: what was compared, on what host, and the main measured differences,
each with its numbers (median and p10–p90). Say which cells are N/A and why. No "faster" or
"lighter" without the scenario, source location, cache state and numbers it applies to.

## Environment

From each run's `environment.json`:

| | value |
|---|---|
| Hardware model class | |
| Windows build | |
| Power plan / on battery | |
| CPU / logical processors / memory | |
| WSL version / kernel | |
| `.wslconfig` | |
| wslc | |
| wip | |
| Docker Desktop / engine / resource settings | |
| Toolbox image ID and digests | |
| Defender real-time protection | |
| Harness commit | |

## Method

Link to [benchmark/README.md](../README.md#backend-matrix) and state only what differed from it:
runs, warm-ups, scenarios, sizes, sampling time, anything else.

## Matrix

Fill every cell with the median (p10–p90) in milliseconds, or `N/A (<reason>)`.

| Scenario | cache | wslc win | wslc wsl | wip win | wip wsl | DD WSL 2 win | DD WSL 2 wsl | DD VMM win | DD VMM wsl |
|---|---|---|---|---|---|---|---|---|---|
| cli-startup | n/a | | | | | | | | |
| container-start | cold | | | | | | | | |
| container-start | warm | | | | | | | | |
| container-ready | cold | | | | | | | | |
| container-ready | warm | | | | | | | | |
| container-remove | cold | | | | | | | | |
| container-remove | warm | | | | | | | | |
| image-build | cold | | | | | | | | |
| image-build | warm | | | | | | | | |
| git-grep | cold | | | | | | | | |
| git-grep | warm | | | | | | | | |
| git-worktree | cold | | | | | | | | |
| git-worktree | warm | | | | | | | | |
| small-io | cold | | | | | | | | |
| small-io | warm | | | | | | | | |
| large-io | cold | | | | | | | | |
| large-io | warm | | | | | | | | |
| bundle-install | cold | | | | | | | | |
| bundle-install | warm | | | | | | | | |
| npm-install | cold | | | | | | | | |
| npm-install | warm | | | | | | | | |
| test-run | cold | | | | | | | | |
| test-run | warm | | | | | | | | |
| concurrent-test-run | warm | | | | | | | | |

Resources, per backend: CPU % and memory used in `baseline`, `backend_idle`, `container_idle`
and `active`, and the change against `baseline`. Keep the VM working set in its own column.

### N/A rules

- Write `N/A` with the reason from `runs.csv`'s `note`. Never fill a cell from another backend,
  another source location, another cache state, or another machine.
- A cell with fewer successful runs than requested shows `n` and the failures; say what failed.
- A cell measured on a different host or configuration from the rest goes in its own table.

## Generated tables

Paste `report.md` from `New-MatrixReport.ps1` here.

## Findings

One bullet per finding: the measured difference, the cells it comes from, its spread, and
whether the spread of the two cells overlaps. Separate the CLI and container lifecycle's share
(`overhead_ms`) from the workload's (`inner_ms`). wip minus wslc is everything wip does
differently for the same operation, not only its process start-up.

## Limitations

At least:

- One host; results may not transfer to other hardware or settings.
- Cold runs restart the backend, but the Windows host's file cache is not dropped.
- Package installs cold include network time from public registries.
- wip minus wslc is a difference of medians of separate runs, not paired samples.
- Host CPU and memory are host-wide; their change against the baseline includes other activity.
  The baseline stops only the measured backend.
- Anything N/A, and anything that failed.

## Improvement ideas

Only ideas a measured cell supports, each naming that cell and the numbers. Mark anything else
as a hypothesis to measure next, not as a finding.

## Public summary

A short version for the README or release notes. Same numbers, same caveats, no superiority
claim the tables do not support, and a link to this report and the raw results.

Before publishing anything, run `Protect-MatrixResults.ps1 -ResultDir <dir>` and then
`Protect-MatrixResults.ps1 -ResultDir <dir> -Check`, and read the files: no user, host or
domain names, local paths, IP or MAC addresses, e-mail addresses or serial numbers. This report
must not name them either.
