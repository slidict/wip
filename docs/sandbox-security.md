# Sandbox resource and privilege limits

Optional limits on what a sandbox may use and what it may do. Declaring them means WSLC applies
them when it creates the container, outside the workload, and wip refuses to start, resume or
enter the container until inspect shows every declared value.

These limits narrow what a process inside the sandbox can consume and which kernel privileges
it holds. They do not by themselves contain a compromised workload, and they do not prevent
data from leaving: for the network boundary, see [network isolation](sandbox-network-isolation.md).
Several common controls cannot be set on WSLC at all; they are listed under
[Unsupported controls](#unsupported-controls) and rejected when the configuration loads.

Measured against WSLC 3.0.5.

## Schema, version 1 additive extension

```yaml
version: 1
resource_namespace: example-project
sandboxes:
  - name: tool
    image: example/tool:1
    resources:
      cpus: '1.5'      # quoted decimal, at least 0.01
      memory: 512m     # integer followed by b, k, m or g (binary units), at least 6m
    security:
      user: '1000:1000'  # numeric uid or uid:gid
      cap_drop: [ALL]    # capability names, or ALL
```

Both blocks are optional, and each needs at least one of its keys.

| Key | Passed to WSLC | Checked against inspect |
| --- | --- | --- |
| `resources.cpus` | `--cpus <value>` | `HostConfig.NanoCpus` equals the value × 10⁹, converted exactly |
| `resources.memory` | `-m <value>` | `HostConfig.Memory` equals the value in bytes (`k` = 1024) |
| `security.user` | `-u <value>` | `Config.User` equals the value exactly |
| `security.cap_drop` | one `--cap-drop <name>` per entry | `HostConfig.CapDrop` holds exactly the names passed |

- `cpus` must be at least `0.01` and `memory` at least `6m` (6291456 bytes, in any unit):
  WSLC rejects less, so the configuration is refused when it loads.
- WSLC converts `cpus` through a binary floating-point number and truncates, so some decimals
  are recorded one nanocpu short: `1.005` becomes `1004999999`. Such a value could never be
  verified, so it is refused when the configuration loads, with what WSLC would record and a
  nearby value that it records exactly (`1.006` here). Most values, such as `0.3`, `1.5` or
  `0.123456789`, are recorded exactly.
- `cpus` and `user` must be quoted: `cpus: 1.5` loads as a number and is rejected with a
  message saying so.
- `user` must be numeric. A name like `nobody` resolves through each image's own
  `/etc/passwd`, so it cannot be compared with what inspect records.
- `cap_drop` takes the kernel's names without the `CAP_` prefix (`NET_RAW`, `CHOWN`) or `ALL`.
  Lower case and a `CAP_` prefix are accepted and normalized before they are passed, because
  WSLC records the names exactly as given. A name may not repeat, and `ALL` stands alone.
- `memory` limits RAM only. WSLC reports that it cannot limit swap, and the container's
  `memory.swap.max` stays `max`.

Omitting both blocks leaves a sandbox exactly as it was before they existed: `sandbox create`
runs the same `run -d` command line, and nothing is checked. `Config.ToMapping` emits each
block only when it is declared, so a configuration without them normalizes byte-for-byte as
before.

## Create, resume and use

With a block declared, `sandbox create` does not use `run -d`. It runs `create` with the same
options plus the limits, reads the container back with `inspect`, compares every declared
value, and only then runs `start`. A value WSLC did not record therefore never runs at all.

| Situation | Result |
| --- | --- |
| A fresh container does not show a declared value | Never started, and removed. The error names the key, the declared value and the inspected value, and says creating again will not help; a second `sandbox create` reports the same |
| An existing container (running, stopped or created) does not show a declared value | Refused; run `sandbox destroy`, confirm absence, then `sandbox create` |
| A container created before the block was declared | Same: it records no limits, so it does not match |
| The inspect record has no `HostConfig` | Never matches a declaration |
| `sandbox exec`, `--interactive`, `attach` or the report relay on a container that does not match | Refused before anything runs in it |
| No block is declared | Nothing is checked |

Limits are never added to or removed from an existing container. To change them, destroy and
recreate the sandbox. Removing a block stops the checks but leaves the existing container
with whatever it was created with.

## Unsupported controls

Each key below is rejected when the configuration loads, whatever its value, with the key
and the reason. `false` is rejected too: it would add nothing and keep a key that reads as if
it were configurable.

| Key | Why it is rejected |
| --- | --- |
| `read_only_root`, `writable_paths`, `tmpfs` | WSLC `create` has no `--read-only`. With a writable root, a writable path or a tmpfs restricts nothing |
| `no_new_privileges` | WSLC `create` has no `--security-opt` |
| `seccomp` | WSLC `create` has no `--security-opt`, so no seccomp profile can be applied |
| `pids_limit`, `processes` | WSLC `create` has no `--pids-limit`. `--ulimit nproc` is not a substitute: it counts processes per user ID across every container in the VM, and it does not bind root |
| `disk` | WSLC `create` has no `--storage-opt` |
| `swap` | WSLC cannot limit swap; `resources.memory` limits RAM only |
| `egress` | Not a sandbox key: egress is declared with `egress:` on a `networks:` entry with `internal: false`. A per-sandbox allowlist is not supported, because WSLC `network create` has no egress filtering. Use `network:` with an internal network, which denies egress entirely, or with an [egress gateway network](sandbox-egress-gateway.md), which allows the internet and denies private destinations |
| `cap_add` | It widens the sandbox's privileges instead of restricting them |

These keys are rejected in `resources:`, in `security:` and directly on the sandbox. On a
`networks:` entry, `egress` declares an [egress gateway](sandbox-egress-gateway.md) and is
accepted only with `internal: false`.

## What is tested, and what is not

`tests/Wip.Tests/SandboxSecurityTests.cs` runs with no WSLC present. It covers:

- every supported key and its invalid values,
- every rejected key,
- the round trip through normalized output, with and without the blocks,
- the `create` → `inspect` → `start` order,
- refusal of a fresh container that did not record a value, of an existing or older container, and of exec, interactive sessions and attach on one,
- the unchanged behaviour without blocks.

`tests/Wip.Tests/SandboxLifecycleTests.cs` pins the whole `run` command line of a sandbox
without blocks.

`tests/e2e/sandbox-security.ps1` runs against real WSLC in CI on every pull request
(`.github/workflows/e2e-windows.yml`). It asserts:

- the values inspect records,
- the same limits from inside the container: `cpu.max`, `memory.max`, `id -u`, `id -g`, and the effective and bounding capability masks in `/proc/self/status`,
- that `memory.swap.max` stays unlimited, so the "RAM only" statement above fails the test if WSLC changes it,
- that `chown` is denied for want of permission without `CAP_CHOWN`, after showing it works on a control sandbox that declares nothing,
- that the limits hold after a stop and resume of each limited sandbox,
- that an owned container created by hand without the limits is refused until it is destroyed and recreated.

Not covered:

- Whether a workload actually stays inside the CPU or memory limit under load. The tests read the limits; they do not exhaust them.
- Behaviour on a WSLC version other than the one CI installs. If a later WSLC adds one of the unsupported options, it stays rejected here until it is implemented and tested.
