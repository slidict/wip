# Egress gateway image

`ghcr.io/slidict/wip-egress-gateway` forwards IPv4 traffic for one wip sandbox through a separate uplink. It applies the filter rules rendered by wip, masquerades outgoing traffic, and drops IPv6. wip starts it with all capabilities dropped except `NET_ADMIN`.

| Environment variable | Value |
| --- | --- |
| `WIP_EGRESS_SUBNET` | Sandbox-side IPv4 CIDR |
| `WIP_EGRESS_ADDRESS` | Next-hop IPv4 address within the sandbox subnet |
| `WIP_EGRESS_UPLINK_SUBNET` | Uplink IPv4 CIDR |
| `WIP_EGRESS_UPLINK_GATEWAY` | Default gateway IPv4 address within the uplink subnet |
| `WIP_EGRESS_RULES` | Base64-encoded `iptables-restore` filter table defining `WIP-PUBLIC` |
| `WIP_EGRESS_DISCOVERY` | Space-separated HTTPS endpoints returning public IPv4 addresses. Empty disables discovery. |
| `WIP_EGRESS_INTERVAL` | Refresh interval in seconds, at least 30 when discovery is enabled |

The entrypoint validates the inputs, finds and renames the two interfaces, drops IPv6, and installs the IPv4 filter and masquerade rule. If discovery is enabled, it queries the endpoints and installs their addresses as rejects in one transaction. The entrypoint then assigns a random locally administered MAC and exposes the next-hop address. Discovery refreshes on the configured interval.

- A failed initial or periodic discovery deliberately blocks all sandbox egress forwarding through `WIP-PUBLIC`, including flows that are already open.
- After the gateway restarts, the sandbox regains egress when its ARP entry for the old MAC expires. This took about 15 seconds in testing. The gateway sends no gratuitous ARP because it would need `NET_RAW`.
- Interface renaming means `network disconnect` is unsupported for a running gateway. Stop or remove it instead.

After exposure and each refresh, the entrypoint replaces `/run/wip-egress/state` atomically. The file contains `status=active|blocked`, `discovery=enabled|disabled`, `public=<space-separated addresses>`, and `updated=<epoch seconds>`. With discovery disabled, status is active and the public address list is empty.

## Verification and updates

**Publishing is paused** until the workflow can publish verified artifacts. Accept evidence only from `push` or `workflow_dispatch` runs on `main`, never from `pull_request` runs.

Weekly and manual scans of the pinned digest continue. If a scan fails during the pause, land the verified-artifact publish step, publish a fixed image and update the pin. Keep rebuild-and-publish disabled.

Dependabot proposes Alpine updates. The Egress gateway workflow builds, smoke-tests and scans both linux/amd64 and linux/arm64 for gateway or workflow changes and on manual runs. Any secret or fixable HIGH or CRITICAL vulnerability fails verification. The `gateway-verified` check also reports when a pull request does not affect the gateway.

When making `gateway-verified` a required check, pin its source to GitHub Actions. A pull request can change its own workflow, so workflow changes still need human review.

Open the workflow run in GitHub Actions and download `gateway-evidence-<arch>-<commit SHA>-<attempt>` under Artifacts. The retention period is 90 days. The SHA identifies the tested merge commit on pull requests. `build.json` records the tested commit, head, base and run. Each platform directory contains:

- The Alpine reference, index and selected platform digest, plus the local gateway image ID.
- The final installed packages in `packages.tsv` (name, version, revision, architecture) and a CycloneDX software bill of materials.
- Trivy vulnerability and secret scan results in JSON and the database update time.
- The smoke test log and exit status.

The comparison is informational. If unavailable, `diff.txt` records `unverified` and the reason. Pull requests also include the base branch build inputs and packages under `previous/`. See `diff.txt` or the job summary for additions, removals, upgrades and downgrades. Both builds use live APK repositories, so this comparison describes the two builds in this run. It cannot establish what is currently deployed. Failed runs may contain partial evidence.

Run `sh gateway/test/evidence-test.sh` with `jq` and Alpine's `apk` on PATH or set `APK` to the path of an apk executable.
