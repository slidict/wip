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

The egress gateway workflow builds and scans the amd64 and arm64 images and smoke-tests amd64. Publishing from `main` creates a multi-platform image tagged `sha-<full commit SHA>`. Pin the digest reference printed in the workflow summary. The scheduled scan checks the image pinned in wip's source.

## Updates

Dependabot proposes updates to the base image. Each build refreshes the installed packages with `apk upgrade`. The weekly scan of the pinned digest fails when it finds a new fixable HIGH or CRITICAL vulnerability. To refresh the gateway, merge a base image update or dispatch the workflow on `main`, then pin the new verified digest in wip's source.
