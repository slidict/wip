# Sandbox egress gateway

An opt-in network mode for a sandbox that needs the internet but must not reach the LAN, the
host, link-local addresses or other private destinations. Each sandbox gets its own network
and its own gateway container. The sandbox reaches the outside only through that gateway, and
the restriction lives in the gateway, outside the workload.

This is not complete isolation. The internet is reachable, so data can leave through any
public destination. See [residual risks](#residual-risks).

[Internal networks](sandbox-network-isolation.md) are unchanged and remain the boundary for
security scans. `wip security scan` refuses a sandbox whose network declares `egress`, because
a scan on it would not be isolated from the internet.

## Schema, version 1 additive extension

```yaml
networks:
  - name: web
    internal: false                 # still explicit
    egress:
      subnet: 10.231.0.0/24         # sandbox side; the gateway takes the first host address
      uplink_subnet: 10.231.1.0/24  # gateway's own outward network
      dns: [1.1.1.1, 1.0.0.1]       # required, IPv4
      deny: [203.0.113.0/24]        # optional extra CIDRs
      public_address:               # required; discovery: [] disables the hairpin guard explicitly
        discovery: [https://api.ipify.org]
        interval: 300               # seconds, >= 30; 300 when omitted
sandboxes:
  - name: agent
    image: example/agent:1
    network: web
```

Rejected when the configuration loads:

- `egress` on an `internal: true` network. A network declared `internal: false` without
  `egress` still cannot be referenced by a sandbox.
- `subnet` or `uplink_subnet` that is not an IPv4 CIDR without host bits (`10.231.0.1/24`
  is rejected; write `10.231.0.0/24`), inside
  `10.0.0.0/8`, `172.16.0.0/12` or `192.168.0.0/16`, with a prefix between /16 and /29; and
  two subnets that overlap each other or a subnet of another declared egress network.
- `dns` that is missing, empty, holds anything but IPv4 addresses, or contains a resolver
  covered by a `deny` entry; `deny` entries that are
  not IPv4 addresses or CIDRs without host bits. A CIDR with host bits set is rejected rather
  than masked, because `iptables` would mask it silently and enforce something other than
  what was written. A `/0` entry in `deny` is rejected too: it would deny every destination,
  and `iptables-save` prints no match for it, so it could never be verified.
- `public_address` or its `discovery` missing; a discovery URL that is not `https://` or
  contains whitespace; `interval` below 30.
- A second sandbox on the same egress network, and `ports:` on a sandbox whose network has
  `egress` (port publishing is not available there).
- `egress` anywhere else: directly on a sandbox, in `security:` or in `resources:`. The error
  points to `egress:` on a `networks[]` entry with `internal: false`.

`Config.ToMapping` emits `egress` only when it is declared, so a configuration without it
normalizes byte for byte as before.

## The mechanism

Measured on WSLC 3.0.5: an `--internal` network gives containers no default route, so it
cannot be combined with a gateway. What works is a bridge created with
`com.docker.network.bridge.inhibit_ipv4=true`. The bridge holds no address, so a container on
it reaches nothing until a gateway container claims the network's gateway address.

For an egress network, wip owns three resources, each with an owner label:

- the **sandbox network**, under the declared network's derived name, created with
  `inhibit_ipv4=true`, `enable_ip_masquerade=false`, the declared subnet and its first host
  address as the gateway;
- an **uplink network** on `uplink_subnet`, with its first host address as the network's
  gateway. The gateway container routes through that address: renaming its interfaces drops
  the default route, and Docker would otherwise pick it by network name;
- the **gateway container**, from a pinned image, with `--cap-drop ALL --cap-add NET_ADMIN`,
  the declared resolvers as `--dns`, and `--restart no`.

The gateway's `filter` table is rendered by wip in `iptables-save` canonical form and passed
to it as input:

- Policies `INPUT DROP`, `FORWARD DROP`, `OUTPUT ACCEPT`. `INPUT` accepts only `lo` and
  established traffic on the uplink.
- `FORWARD`, in order: an unconditional jump to `WIP-PUBLIC` in both directions; established
  traffic back to the subnet; port 53
  to each declared resolver; a reject for any other port 53; a reject for `0/8`, `10/8`,
  `100.64/10`, `127/8`, `169.254/16`, `172.16/12`, `192.0.0/24`, `192.0.2/24`, `192.168/16`,
  `198.18/15`, `198.51.100/24`, `203.0.113/24`, `224/4` and `240/4`, then the `deny` entries;
  and finally an accept from the subnet to the uplink.
- `WIP-PUBLIC` holds one blanket reject while discovery is enabled and has not succeeded, one
  reject per discovered public address once it has, and nothing when discovery is disabled.
- Rejections use `icmp-admin-prohibited`. The gateway masquerades the subnet on the uplink and
  sets every `ip6tables` policy to `DROP`.

The gateway applies its rules before it takes the next-hop address, and gives that interface a
random MAC address, so nothing answers for the next hop until the rules are in place and a
sandbox's stale ARP entry from before a restart points nowhere. It writes its state to
`/run/wip-egress/state` (`status=active|blocked`, `public=` as space-separated sorted addresses
in the order of the `WIP-PUBLIC` rules, `updated=` in epoch seconds).

**The hairpin guard.** Without it, a sandbox could reach a LAN router's admin page through the
host's own public address. With discovery enabled, the gateway asks each declared HTTPS
endpoint for that address, rejects what they report, and repeats on the interval, replacing
the rule in one transaction. While discovery is enabled and has not succeeded, all forwarding
is denied. Each request runs as `timeout 15 wget -T 10`, and BusyBox `wget` verifies the
endpoint's TLS certificate.

### Create and start

1. The declared subnets are checked against every existing WSLC network's IPAM subnets (except
   this sandbox's own two, by owner label) and every host IPv4 interface subnet. If either
   list cannot be read, nothing is created.
2. The two networks are created and verified by inspect.
3. The gateway is created on the uplink, connected to the sandbox network and started.
4. wip waits for the state file, then verifies the gateway (below).
5. The sandbox is created on the sandbox network only, with the declared resolvers as `--dns`,
   `--dns-search .`, and `NET_ADMIN` and `NET_RAW` dropped (unless `cap_drop` already drops
   them or `ALL`). Inspect must show the drop before it starts.

`stop` stops the sandbox, then the gateway. `destroy` removes the sandbox, the gateway and
both networks, each only when its owner label is wip's.

### Verification

Create, start, `exec`, `attach` and the report relay all run the same check against the
running gateway:

- it is running, from the image in use, with exactly `CapAdd=[NET_ADMIN]` and
  `CapDrop=[ALL]`, attached to exactly its two networks, with restart policy `no`;
- `iptables-save -t filter` equals the rendered table, with `WIP-PUBLIC` as the state file
  says (state, dump, state again; retried once if the two reads differ). Comments and
  counters are ignored;
- the state file was written no earlier than the gateway's `State.StartedAt`, truncated to
  whole seconds. The file lives in the container's writable layer, so after a restart the
  previous run's can still be there; an older one counts as missing;
- the `MASQUERADE` rule, the `ip6tables` `DROP` policies, the next-hop address on the
  sandbox-side interface, a MAC that is not Docker's, and a default route that is exactly
  `default via <uplink gateway> dev wipout`;
- the sandbox is attached to the sandbox network only, without `NET_ADMIN` and `NET_RAW`.

### The gateway image

`ghcr.io/slidict/wip-egress-gateway`, built from `gateway/` and pinned by SHA-256 digest. As a
testing aid, the environment variable `WIP_EGRESS_GATEWAY_IMAGE` replaces it. It accepts only
`<name>@sha256:<64 hex>` or `sha256:<64 hex>`; anything else is a configuration error.

## What is guaranteed

- Nothing forwards before the gateway has applied its rules, while it is stopped, or after it
  exits: the bridge holds no address and nothing answers for the next hop.
- A sandbox is never created, started or entered unless the gateway has just been verified as
  described above.
- The sandbox never holds `NET_ADMIN` or `NET_RAW`, so it cannot change its own routes or
  addresses, or send raw packets.
- Only the declared resolvers are reachable on port 53.
- Private, link-local, shared, loopback, documentation, benchmark, multicast and reserved
  ranges, the `deny` entries and the discovered public addresses are rejected.

## Fail closed

| Condition | Result |
| --- | --- |
| A declared subnet overlaps a WSLC network or a host interface subnet | Refused before anything is created; the conflict is named |
| The WSLC networks or the host interfaces cannot be read | Refused before anything is created |
| An existing network or gateway is not owned by wip or does not match the declaration | Refused; it is neither adopted, recreated nor deleted |
| The gateway is missing or stopped | `exec`, `attach` and the relay are refused; `sandbox create` starts and verifies it |
| Wrong image, capabilities, networks or restart policy | Refused, naming what differed |
| The filter table differs from the render | Refused, naming the first differing line |
| No `MASQUERADE` rule, an `ip6tables` policy other than `DROP`, no next-hop address, or Docker's MAC | Refused |
| No state file within the start wait, or only one older than the gateway's start | Refused |
| `State.StartedAt` cannot be read from inspect | Refused |
| The default route is not exactly via the uplink gateway on `wipout` | Refused |
| A periodic discovery fails while the gateway runs | The gateway denies all forwarding, flows already open included, until discovery succeeds again |
| Discovery enabled and still `status=blocked` when the start wait ends | Refused |
| The sandbox does not show `NET_ADMIN` and `NET_RAW` dropped | Refused; a fresh sandbox is removed without starting |
| `WIP_EGRESS_GATEWAY_IMAGE` is not digest-pinned | Configuration error |

A failed fresh create removes the gateway and networks it created, and a gateway it started is
stopped, so nothing is left running.

wip never runs `network disconnect` on a gateway. The gateway renames its interfaces, so
disconnecting a running one is unsupported; it is taken off a network only by stopping or
removing it.

## Residual risks

Documented, not solved:

- The public address can change between discoveries. Until the next check, the old deny rule
  stays and the new address is not denied.
- Several egress addresses (multi-WAN, per-flow CGNAT) are covered only as far as the
  endpoints report them.
- Discovery endpoints are trusted to report the address. A wrong answer weakens the hairpin
  guard and nothing else.
- The internet is reachable, so data can leave through any public destination, including
  services that relay back to the LAN.
- Host routes that are not interface subnets are not checked for overlap.
- IPv6 is not available in WSLC containers, and the gateway drops it.
- A compromised gateway image is a compromised boundary. That is why it is pinned and scanned.
- A failed periodic discovery cuts off flows that are already open as well as new ones. This
  is deliberate: the gateway fails closed rather than keep forwarding with a deny rule it can
  no longer confirm.
- After a gateway restart, a sandbox regains egress only once its ARP entry for the old MAC
  address expires: about 14 seconds measured. The gateway sends no gratuitous ARP, because
  that would need `NET_RAW`.
- Disconnecting the gateway from a network while it runs is unsupported, because it renames
  its interfaces. wip never does it; stopping or removing the gateway is the way off.
- DNS settings are not visible on the sandbox: WSLC's inspect has no `Dns` key and the
  sandbox's `/etc/resolv.conf` names only the embedded resolver. Resolvers are enforced and
  verified at the gateway instead.

## What is tested, and what is not

`tests/Wip.Tests/EgressConfigurationTests.cs` covers every validation rule and the byte-for-byte
normalization. `EgressRulesTests.cs` holds golden tests for the rendered table.
`EgressOverlapTests.cs` covers an overlap, a miss and an unreadable source.
`EgressGatewayTests.cs` runs the lifecycle against a fake backend: the full argv of each step,
and one test per fail-closed row for create, and for `exec`, `attach` and the relay.

`tests/e2e/egress-gateway.ps1` runs against real WSLC with an image built from `gateway/` and
a delayed variant, through `WIP_EGRESS_GATEWAY_IMAGE`. It asserts that internet TCP and the
declared resolver work; that another resolver, the host's addresses, another network's
container, the uplink gateway, `169.254.169.254`, the gateway's own ports and the discovered
public address are blocked; that route changes fail inside the sandbox; that nothing leaves
while the gateway is stopped (and `exec` is refused), before the delayed gateway has applied its
rules, or across a restart; that a failing discovery URL blocks egress; and that an overlapping
subnet is refused. Each probe is shown to work before anything is called blocked, and egress
after a restart is polled for up to 60 seconds, for the ARP expiry described above.

Not covered:

- The hairpin behaviour of a real home router. CI checks only that the discovered address is
  denied.
- `linux/arm64` at runtime under WSLC.
