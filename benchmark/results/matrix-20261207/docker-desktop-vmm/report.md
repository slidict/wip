# Backend matrix: results

Generated from the raw `runs.csv` and `samples.csv` of each result directory (benchmark/scripts/matrix-stats.ps1). Times are milliseconds. Statistics use successful runs only; `n` is their count and `failed` the failed runs. N/A rows were not measured, and the reason is given; no other result stands in for them.

## Environments

| backend | captured | Windows build | WSL | wslc | wip | Docker Desktop | engine |
|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | 2026-12-07T19:38:56.8934407+09:00 | 26300.10075 (26H2) | 3.0.5.0 |  |  | 4.101.0.247714 (file 4.101.0.247714) | vmm |

## cli-startup

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | n/a | 10 | 0 | 227.1 | 220.6 | 236.2 | 9.3 | 220.1 | 240.3 |  |  |
| docker-desktop-vmm | wsl | n/a | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## container-start

Cache: cold: backend restarted before each run; warm: backend already running. container-ready runs from the start command until the first successful exec, polled every 100 ms, in the shell the calls were made from.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 163.2 | 156.8 | 169.7 | 8.3 | 154.5 | 173.3 |  |  |
| docker-desktop-vmm | windows | warm | 10 | 0 | 133.6 | 132.1 | 139.9 | 4.0 | 132.1 | 143.3 |  |  |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## container-ready

Cache: cold: backend restarted before each run; warm: backend already running. container-ready runs from the start command until the first successful exec, polled every 100 ms, in the shell the calls were made from.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 246.8 | 240.1 | 251.5 | 6.6 | 237.5 | 256.1 |  |  |
| docker-desktop-vmm | windows | warm | 10 | 0 | 209.7 | 207.7 | 217.0 | 5.5 | 205.6 | 223.6 |  |  |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## container-remove

Cache: cold: backend restarted before each run; warm: backend already running. container-ready runs from the start command until the first successful exec, polled every 100 ms, in the shell the calls were made from.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 102.6 | 96.9 | 108.9 | 4.9 | 95.9 | 109.8 |  |  |
| docker-desktop-vmm | windows | warm | 10 | 0 | 97.5 | 92.4 | 102.1 | 5.5 | 88.0 | 104.7 |  |  |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## image-build

Cache: cold: build cache bypassed (--no-cache), base image already pulled; warm: rebuild of an unchanged context.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 780.5 | 769.3 | 956.9 | 24.2 | 756.0 | 2072.5 |  |  |
| docker-desktop-vmm | windows | warm | 10 | 0 | 341.1 | 335.7 | 349.6 | 9.7 | 332.7 | 361.2 |  |  |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## git-grep

Cache: cold: backend restarted before each run (guest page cache empty; host file cache not dropped); warm: after one untimed run.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 613.6 | 600.6 | 688.4 | 53.0 | 595.9 | 712.7 | 241.7 | 377.6 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 634.4 | 626.5 | 642.3 | 9.2 | 623.9 | 644.3 | 375.1 | 256.2 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## git-worktree

Cache: as git-grep.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 11692.7 | 11394.6 | 12922.8 | 548.1 | 11191.5 | 14043.1 | 11269.6 | 438.8 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 33073.3 | 20443.4 | 36047.5 | 5853.8 | 16462.5 | 36574.5 | 32779.3 | 280.5 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## small-io

Cache: as git-grep.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 1230.6 | 1192.1 | 1262.5 | 46.5 | 1171.1 | 1349.1 | 812.0 | 407.8 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 1085.0 | 1009.3 | 1127.9 | 53.0 | 994.0 | 1154.5 | 808.8 | 275.3 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## large-io

Cache: as git-grep.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 1215.1 | 1177.0 | 1346.5 | 58.0 | 1159.5 | 1373.7 | 808.3 | 404.8 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 1198.0 | 1059.9 | 1306.9 | 71.3 | 1004.6 | 1545.6 | 927.0 | 271.4 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## bundle-install

Cache: cold: empty gem cache, downloads from rubygems.org; warm: --local from a populated vendor/cache, no network.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 12588.1 | 6227.0 | 16455.2 | 7169.2 | 5366.7 | 16759.8 | 12312.8 | 280.6 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 2068.5 | 1994.9 | 2235.5 | 130.0 | 1987.4 | 2404.3 | 1783.4 | 284.9 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## npm-install

Cache: cold: empty npm cache, downloads from the registry; warm: --offline from a populated cache, no network.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 4244.7 | 4085.1 | 4451.0 | 180.6 | 3918.1 | 5687.1 | 3935.9 | 303.8 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 1815.6 | 1732.5 | 2069.5 | 94.1 | 1716.2 | 2194.4 | 1515.6 | 293.7 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## test-run

Cache: as git-grep.

| backend | source | cache | n | failed | median | p10 | p90 | IQR | min | max | inner median | overhead median |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | windows | cold | 10 | 0 | 1059.9 | 1049.2 | 1089.4 | 20.0 | 1036.5 | 1094.0 | 664.9 | 387.3 |
| docker-desktop-vmm | windows | warm | 10 | 0 | 874.9 | 869.8 | 892.1 | 17.0 | 866.0 | 894.6 | 619.9 | 261.7 |
| docker-desktop-vmm | wsl | cold | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |
| docker-desktop-vmm | wsl | warm | N/A | | | | | | | | | the backend did not see the source location through its bind mount (sentinel not found; exit 125: docker: Error response from daemon: Mount denied: <path><user>/wip-bench-matrix is inside the WSL distro "Ubuntu". With Docker VMM, only files on Windows drives (for example under <path>) can be bind-mounted from WSL. Run 'docker run --help' for more information WIPBENCH_ORIGIN_NS=251660159). Not substituted |

## Host CPU and memory

Host-wide values sampled about once a second. The change against the baseline (the measured backend stopped; the other backends are not stopped by the harness) includes everything else the host did meanwhile. Process and VM working sets are separate columns and must not be added together.

| backend | phase | samples | CPU % | CPU % vs baseline | memory used MB | MB vs baseline | backend processes WS MB | VM WS MB |
|---|---|---|---|---|---|---|---|---|
| docker-desktop-vmm | active | 254 | 20.7 | 12.3 | 21795.7 | 1609.9 | 1707.4 | 2025.9 |
| docker-desktop-vmm | backend_idle | 259 | 8.4 | -0.1 | 21628.6 | 1442.9 | 1617.4 | 2026.2 |
| docker-desktop-vmm | baseline | 260 | 8.4 | 0.0 | 20185.8 | 0.0 |  | 2026.1 |
| docker-desktop-vmm | container_idle | 260 | 8.3 | -0.2 | 21634.0 | 1448.2 | 1619.9 | 2026.1 |

