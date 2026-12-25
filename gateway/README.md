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

The egress gateway workflow runs for every pull request, push and merge queue candidate for `main`, and for manual dispatches. Its `gateway changes` job compares the candidate with the PR or merge queue base, or the previous branch tip for a push. Only candidates that change `gateway/**` or the gateway workflows are built and published. A manual dispatch, or a base that is unknown or no longer available, always builds. Each platform builds, smoke-tests and runs Trivy on a native runner. The checks are `build (amd64)` on `ubuntu-latest` and `build (arm64)` on `ubuntu-24.04-arm`. Fixable HIGH and CRITICAL findings or missing evidence fail the check. The `gateway evidence` check then confirms, as one result per candidate commit, that both platforms passed and that their evidence for that commit is complete. It uses the latest attempt of each platform, so a partial rerun keeps the evidence of a platform that was not rerun. A cancelled, skipped or failed build fails it. A candidate without gateway changes passes it at once, so it can be a required check for every pull request and merge queue candidate on `main`. If the `gateway changes` job does not succeed, the check fails.

`gateway-gate` also runs for every pull request, push, merge queue candidate and manual dispatch. It passes when the gateway did not change, the builds were skipped and `gateway evidence` passed. When the gateway changed, it passes only if `build (amd64)`, `build (arm64)` and `gateway evidence` all passed. It fails if `gateway changes` fails, if the run is cancelled, or if any of those jobs ends in another state. Requiring these checks for the candidate before approval and merge depends on the external approval and repository rules.

Only a matching push to `main` or a dispatch on `main` publishes, and only after `gateway evidence` passes. The build exports one OCI image per platform. Skopeo imports it into Docker for the smoke test and inventory. Trivy scans the OCI image directly. The publish job checks both downloaded manifests against the build outputs, verifies their configs and layers, then scans with a fresh vulnerability database before pushing either image. Skopeo preserves the manifest digests. The job checks the published platform manifests and the two entries in the final index.

The index tag is `sha-<full commit SHA>`. The platform tags add `-amd64` or `-arm64`. Pin the digest reference printed in the workflow summary. The scheduled scan checks the image pinned in wip's source.

Each publication attempt that changes the gateway has a GitHub Deployment for its commit in the `gateway` environment. An attempt that ends before the change detection finishes is treated as changing the gateway, so it also gets a deployment, which ends in `error`. It succeeds only after both platforms pass and the index is published. A failure, cancellation or skipped publish results in `failure` or `error`. Failures link to the failing job when its details are available. The companion deployment recovery workflow handles retries and closes unfinished deployments after the run ends, including cancellations that interrupt the status job.

### Evidence

| Artifact | Contents |
| --- | --- |
| `gateway-evidence-<arch>-<attempt>` | Commit, PR head, image ID and manifest digest (`image.json`), manifest, base index and platform digest, APK repositories and installed packages, CycloneDX SBOM, Trivy result, smoke log and outcomes (`result.json`) |
| `gateway-evidence-summary-<attempt>` | Result of the `gateway evidence` check, its problems, and the manifest digest, image ID, base image and source artifact of each platform (`summary.json`) |
| `gateway-evidence-publish-<attempt>` | Candidate commit and digests, pre-publication Trivy results, manifests and published index reference (`published.json`) |

Pull requests push nothing. Their individual platform manifests have digests before publication. The combined index is created at publication. When the base changes, `base-change/` records the old and new upstream repositories (currently `docker.io/library/alpine`), raw indexes, platform digests and annotations. It includes full package differences for both the bases and the final gateway images. The comparison uses the PR or merge queue base, the previous branch tip for a push (the first parent if that tip is no longer available, for example after a force push), or the selected commit’s first parent for a manual dispatch. It rebuilds that tree against live APK repositories. The inventory of an earlier deployment can differ.

Evidence is kept for up to 90 days, subject to the repository's retention limit. The OCI images used to transfer checked builds to the publish job are kept for seven days.

Run `bash gateway/test/ci.sh` to test the scripts offline with Git, jq and simulated Docker, Skopeo and GitHub responses.

## Updates

Dependabot proposes updates to the base image. Each build refreshes the installed packages with `apk upgrade`. The weekly scan of the pinned digest fails when it finds a new fixable HIGH or CRITICAL vulnerability. To refresh the gateway, merge a base image update or dispatch the workflow on `main`, then pin the new verified digest in wip's source.
