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

## Checks and publishing

On pull requests and publications, the egress gateway workflow builds, smoke-tests, and scans (Trivy, fixable HIGH and CRITICAL) both platforms on native runners: amd64 on `ubuntu-latest` and arm64 on `ubuntu-24.04-arm`. The check names are `build (amd64)` and `build (arm64)`.

A push to `main` or a dispatch on `main` publishes the images that passed, without rebuilding them. They are scanned again with a freshly downloaded vulnerability database just before the push. The result is a two-platform image tagged `sha-<full commit SHA>` (the per-platform images are also tagged `sha-<SHA>-amd64` and `sha-<SHA>-arm64`). Pin the digest reference printed in the workflow summary. The scheduled scan checks the image pinned in wip's source.

Each publication is also a GitHub Deployment of the commit to the `gateway` environment. It is `success` only if both platforms passed and were published. Otherwise it is `failure` or `error`, with the failed jobs and steps in its description and a link to the run.

### Evidence

| Artifact | Contents |
| --- | --- |
| `gateway-evidence-<arch>-<attempt>` | Commit SHA and image ID (`image.json`), installed packages (`packages.tsv`), CycloneDX SBOM, Trivy result, smoke test log, step outcomes (`result.json`) |
| `gateway-evidence-publish-<attempt>` | Index and platform digests (`published.json`), manifests, pre-publish Trivy results |

Pull requests push nothing, so they record image IDs but no index or manifest digests. When a pull request changes the base image, `base-change/` in each platform artifact adds the old and new base digests, the upstream index with its source annotations, and package differences for both the base image and the built gateway.

Artifacts are kept for up to 90 days, subject to the repository's retention limit.

## Updates

Dependabot proposes updates to the base image. Each build refreshes the installed packages with `apk upgrade`. The weekly scan of the pinned digest fails when it finds a new fixable HIGH or CRITICAL vulnerability. To refresh the gateway, merge a base image update or dispatch the workflow on `main`, then pin the new verified digest in wip's source.
