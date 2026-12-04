using System.Text.RegularExpressions;
using Wip.Yaml;

namespace Wip.Configuration;

/// <param name="Source">
/// Host directory to mirror, relative to wip.yml's own directory unless absolute. Kept raw
/// here: resolving it belongs to execution, which knows where the config was loaded from,
/// and a raw value normalizes the same no matter which subdirectory wip was invoked from.
/// </param>
/// <param name="Mount">Where the mirror container sees the host source, read-only.</param>
/// <param name="Image">Image the mirror runs in; it must provide the sync binary.</param>
public sealed record VolumeSyncDefinition(
    string Source,
    string Mount,
    string Image,
    IReadOnlyList<string> Exclude,
    bool Delete);

/// <param name="Sync">
/// Opt-in: declares a host source this volume is mirrored from. Declaring it neither creates
/// the volume nor runs a mirror; <c>wip volume sync</c> does.
/// </param>
public sealed record VolumeDefinition(string Name, bool Persistent, string Mount, VolumeSyncDefinition? Sync = null);

/// <param name="Subnet">The sandbox side; the gateway takes its first host address.</param>
/// <param name="UplinkSubnet">The gateway's own outward network.</param>
/// <param name="Dns">The only resolvers reachable on port 53, in declared order.</param>
/// <param name="Deny">Extra destinations rejected after the reserved ranges, in declared order.</param>
/// <param name="Discovery">
/// HTTPS endpoints that report the host's public IPv4 address, so the gateway can reject it.
/// Empty disables the hairpin guard, which has to be declared rather than left out.
/// </param>
/// <param name="Interval">Seconds between discoveries.</param>
public sealed record EgressDefinition(
    Ipv4Cidr Subnet,
    Ipv4Cidr UplinkSubnet,
    IReadOnlyList<Ipv4Cidr> Dns,
    IReadOnlyList<Ipv4Cidr> Deny,
    IReadOnlyList<string> Discovery,
    int Interval)
{
    public const int DefaultInterval = 300;
    public const int MinimumInterval = 30;

    /// <summary>The next-hop address the gateway claims on the sandbox network.</summary>
    public string GatewayAddress => Ipv4Cidr.FormatAddress(Subnet.FirstHost);

    /// <summary>
    /// The uplink network's gateway, which the gateway container routes through. Declared to
    /// WSLC rather than left to it, so the container's default route can be checked exactly.
    /// </summary>
    public string UplinkGatewayAddress => Ipv4Cidr.FormatAddress(UplinkSubnet.FirstHost);
}

/// <param name="Internal">
/// Must be declared explicitly. <c>true</c> creates the network with WSLC's
/// <c>--internal</c>: a boundary outside the container, which nothing running inside it can
/// lift. A sandbox may only attach to an internal network, or to one that declares
/// <c>egress</c>, so declaring <c>false</c> alone leaves the network unreferenced rather than
/// handing a sandbox unrestricted egress by accident.
/// </param>
/// <param name="Egress">
/// Opt-in: internet egress through a per-sandbox gateway that rejects private, link-local and
/// reserved destinations. Only on <c>internal: false</c>.
/// </param>
public sealed record NetworkDefinition(string Name, bool Internal, EgressDefinition? Egress = null);

/// <param name="Cpus">The declared value, passed to <c>--cpus</c> as written.</param>
/// <param name="NanoCpus">The same value in billionths of a CPU, as inspect records it.</param>
/// <param name="Memory">The declared value, passed to <c>-m</c> as written.</param>
/// <param name="MemoryBytes">The same value in bytes, as inspect records it.</param>
public sealed record SandboxResources(string? Cpus, long? NanoCpus, string? Memory, long? MemoryBytes);

/// <param name="User">Numeric <c>uid</c> or <c>uid:gid</c>, passed to <c>-u</c> and compared verbatim.</param>
/// <param name="CapDrop">Canonical capability names (upper case, no <c>CAP_</c> prefix) or <c>ALL</c>.</param>
public sealed record SandboxSecurity(string? User, IReadOnlyList<string>? CapDrop);

/// <param name="ReportRelay">
/// Opt-in: execs export the report FIFO's path so the sandbox's CLI can report agent state
/// through <see cref="Execution.ReportRelay"/>. Off unless declared.
/// </param>
/// <param name="Network">
/// Opt-in: the only network the container is attached to. Declaring it replaces the
/// backend's default bridge, which is what denies egress; leaving it out keeps the
/// pre-existing behaviour of inheriting whatever the backend attaches by default.
/// </param>
/// <param name="Command">
/// Optional argv appended after the image reference, without shell parsing. Null preserves
/// the image's default command; an explicitly empty list is invalid.
/// </param>
/// <param name="Entrypoint">Optional executable override; arguments are supplied by Command.</param>
/// <param name="Resources">
/// Opt-in CPU and memory limits, enforced by the backend outside the container. Null asserts
/// nothing, so a sandbox without the block runs and is verified exactly as before.
/// </param>
/// <param name="Security">Opt-in user and dropped capabilities; null asserts nothing.</param>
public sealed record SandboxDefinition(
    string Name,
    string Image,
    IReadOnlyList<string> Volumes,
    bool ReportRelay = false,
    string? Network = null,
    IReadOnlyList<string>? Command = null,
    string? Entrypoint = null,
    SandboxResources? Resources = null,
    SandboxSecurity? Security = null);

/// <summary>Declarative resources only; loading never creates, mounts or deletes resources.</summary>
public sealed partial class SandboxSettings
{
    public string? ResourceNamespace { get; }
    public IReadOnlyList<VolumeDefinition> Volumes { get; }
    public IReadOnlyList<NetworkDefinition> Networks { get; }
    public IReadOnlyList<SandboxDefinition> Sandboxes { get; }

    private SandboxSettings(
        string? resourceNamespace,
        List<VolumeDefinition> volumes,
        List<NetworkDefinition> networks,
        List<SandboxDefinition> sandboxes)
    {
        ResourceNamespace = resourceNamespace;
        Volumes = volumes.AsReadOnly();
        Networks = networks.AsReadOnly();
        Sandboxes = sandboxes.AsReadOnly();
    }

    public static SandboxSettings Parse(OrderedDictionary<string, object?> raw)
    {
        var volumes = new List<VolumeDefinition>();
        var byName = new Dictionary<string, VolumeDefinition>(StringComparer.Ordinal);
        foreach (var item in Sequence(raw, "volumes"))
        {
            var entry = Entry(item, "volumes", "name", "persistent", "mount", "sync");
            var name = Name(entry, "volumes");
            if (entry.GetValueOrDefault("persistent") is not bool persistent)
                throw new ConfigException($"volumes.{name}.persistent must explicitly be true or false");
            var mount = Text(entry, "mount", $"volumes.{name}");
            if (mount.Contains(','))
                throw new ConfigException($"volumes.{name}.mount cannot contain commas");
            if (!mount.StartsWith('/') || mount.Any(char.IsControl) ||
                (mount != "/" && mount[1..].Split('/').Any(part => part is "" or "." or "..")))
                throw new ConfigException($"volumes.{name}.mount must be a canonical absolute Linux path");
            var volume = new VolumeDefinition(name, persistent, mount, ReadSync(entry.GetValueOrDefault("sync"), name, mount));
            if (!byName.TryAdd(name, volume)) throw new ConfigException($"Duplicate volume name: {name}");
            volumes.Add(volume);
        }

        // Parsed before the sandboxes so a sandbox's network reference resolves here, rather
        // than at create time, where an undeclared name would only surface once a container
        // had already been asked for.
        var networks = new List<NetworkDefinition>();
        var networksByName = new Dictionary<string, NetworkDefinition>(StringComparer.Ordinal);
        foreach (var item in Sequence(raw, "networks"))
        {
            var entry = Entry(item, "networks", "name", "internal", "egress");
            var name = Name(entry, "networks");
            if (entry.GetValueOrDefault("internal") is not bool isInternal)
                throw new ConfigException($"networks.{name}.internal must explicitly be true or false");
            // An internal network has no route out, so a gateway on it could never forward.
            if (isInternal && entry.ContainsKey("egress"))
                throw new ConfigException($"networks.{name}.egress is not supported on an internal network: it has no route for a gateway to forward; declare internal: false with egress");
            var network = new NetworkDefinition(name, isInternal, ReadEgress(entry, name));
            if (!networksByName.TryAdd(name, network)) throw new ConfigException($"Duplicate network name: {name}");
            networks.Add(network);
        }
        RejectOverlappingSubnets(networks);

        var sandboxes = new List<SandboxDefinition>();
        var sandboxNames = new HashSet<string>(StringComparer.Ordinal);
        foreach (var item in Sequence(raw, "sandboxes"))
        {
            RejectUnsupported(item, "sandboxes", UnsupportedControls.Keys, named: true);
            RejectPortsOnEgress(item, networksByName);
            var entry = Entry(item, "sandboxes", "name", "image", "volumes", "report_relay", "network", "command", "entrypoint", "resources", "security");
            var name = Name(entry, "sandboxes");
            if (!sandboxNames.Add(name)) throw new ConfigException($"Duplicate sandbox name: {name}");
            var image = Text(entry, "image", $"sandboxes.{name}");
            var references = new List<string>();
            var names = new HashSet<string>(StringComparer.Ordinal);
            var mounts = new HashSet<string>(StringComparer.Ordinal);
            foreach (var reference in Sequence(entry, "volumes"))
            {
                if (reference is not string volumeName || !byName.TryGetValue(volumeName, out var volume))
                    throw new ConfigException($"sandboxes.{name} references an undefined volume");
                if (!names.Add(volumeName)) throw new ConfigException($"sandboxes.{name} repeats volume {volumeName}");
                if (!mounts.Add(volume.Mount)) throw new ConfigException($"sandboxes.{name} has conflicting mount destinations");
                references.Add(volumeName);
            }
            var reportRelay = false;
            if (entry.ContainsKey("report_relay"))
            {
                if (entry["report_relay"] is not bool relay)
                    throw new ConfigException($"sandboxes.{name}.report_relay must explicitly be true or false");
                reportRelay = relay;
            }
            string? network = null;
            if (entry.ContainsKey("network"))
            {
                network = Text(entry, "network", $"sandboxes.{name}");
                if (!networksByName.TryGetValue(network, out var networkDef))
                    throw new ConfigException($"sandboxes.{name} references an undefined network: {network}");
                // A non-internal network would hand the sandbox unrestricted egress under a
                // key that reads as if it restricted one. An egress network is the exception:
                // its gateway is what restricts it.
                if (!networkDef.Internal && networkDef.Egress is null)
                    throw new ConfigException($"sandboxes.{name} references network {network}, which is not internal");
                // One gateway per sandbox: a shared one would let sandboxes reach each other,
                // and stopping one sandbox would cut off the other.
                if (networkDef.Egress is not null && sandboxes.FirstOrDefault(s => s.Network == network) is { } other)
                    throw new ConfigException($"sandboxes.{name} references egress network {network}, which sandboxes.{other.Name} already uses; an egress network serves exactly one sandbox");
            }
            sandboxes.Add(new SandboxDefinition(name, image, references.AsReadOnly(), reportRelay, network, ReadCommand(entry, name), ReadEntrypoint(entry, name),
                ReadResources(entry, name), ReadSecurity(entry, name)));
        }
        string? resourceNamespace = null;
        if (volumes.Count > 0 || networks.Count > 0 || sandboxes.Count > 0 || raw.ContainsKey("resource_namespace"))
        {
            resourceNamespace = Text(raw, "resource_namespace", "");
            if (!ResourceName().IsMatch(resourceNamespace)) throw new ConfigException("resource_namespace must match [a-z][a-z0-9_-]{0,62}");
        }
        return new SandboxSettings(resourceNamespace, volumes, networks, sandboxes);
    }

    public OrderedDictionary<string, object?> ToMapping()
    {
        var result = RubyValue.NewMapping();
        if (ResourceNamespace is not null) result["resource_namespace"] = ResourceNamespace;
        result["volumes"] = Volumes.Select(v =>
        {
            var mapping = Mapping(("name", v.Name), ("persistent", v.Persistent), ("mount", v.Mount));
            // Emitted only when declared, so volumes without a mirror normalize exactly as before.
            if (v.Sync is { } sync)
            {
                mapping["sync"] = Mapping(
                    ("source", sync.Source),
                    ("mount", sync.Mount),
                    ("image", sync.Image),
                    ("exclude", sync.Exclude.Cast<object?>().ToList()),
                    ("delete", sync.Delete));
            }
            return (object?)mapping;
        }).ToList();
        // Emitted only when declared, so configs without networks normalize exactly as before.
        if (Networks.Count > 0)
        {
            result["networks"] = Networks
                .Select(n =>
                {
                    var mapping = Mapping(("name", n.Name), ("internal", n.Internal));
                    // Emitted only when declared, so networks without it normalize exactly as before.
                    if (n.Egress is { } egress)
                    {
                        mapping["egress"] = Mapping(
                            ("subnet", egress.Subnet.ToString()),
                            ("uplink_subnet", egress.UplinkSubnet.ToString()),
                            ("dns", egress.Dns.Select(d => (object?)Ipv4Cidr.FormatAddress(d.Network)).ToList()),
                            ("deny", egress.Deny.Select(d => (object?)d.ToString()).ToList()),
                            ("public_address", Mapping(
                                ("discovery", egress.Discovery.Cast<object?>().ToList()),
                                ("interval", (long)egress.Interval))));
                    }
                    return (object?)mapping;
                })
                .ToList();
        }
        result["sandboxes"] = Sandboxes.Select(s =>
        {
            var mapping = Mapping(("name", s.Name), ("image", s.Image), ("volumes", s.Volumes.Cast<object?>().ToList()));
            // Emitted only when enabled, so configs without a relay normalize exactly as before.
            if (s.ReportRelay) mapping["report_relay"] = true;
            if (s.Network is { } network) mapping["network"] = network;
            if (s.Entrypoint is { } entrypoint) mapping["entrypoint"] = entrypoint;
            if (s.Command is { } command) mapping["command"] = command.Cast<object?>().ToList();
            // Emitted only when declared, and only the keys declared, so sandboxes without
            // limits normalize exactly as before.
            if (s.Resources is { } resources)
            {
                var block = RubyValue.NewMapping();
                if (resources.Cpus is { } cpus) block["cpus"] = cpus;
                if (resources.Memory is { } memory) block["memory"] = memory;
                mapping["resources"] = block;
            }
            if (s.Security is { } security)
            {
                var block = RubyValue.NewMapping();
                if (security.User is { } user) block["user"] = user;
                if (security.CapDrop is { } capDrop) block["cap_drop"] = capDrop.Cast<object?>().ToList();
                mapping["security"] = block;
            }
            return (object?)mapping;
        }).ToList();
        return result;
    }

    /// <summary>
    /// Controls WSLC cannot enforce, rejected by name whatever their value. Accepting
    /// <c>false</c> would add nothing and leave a key that reads as configurable; accepting
    /// anything else would read as a restriction that is not there. Measured on WSLC 3.0.5.
    /// </summary>
    private static readonly Dictionary<string, string> UnsupportedControls = new(StringComparer.Ordinal)
    {
        ["read_only_root"] = "WSLC create has no --read-only, so the root filesystem stays writable",
        ["writable_paths"] = "writable paths restrict nothing while the root filesystem is writable, and WSLC create has no --read-only",
        ["tmpfs"] = "a tmpfs restricts nothing while the root filesystem is writable, and WSLC create has no --read-only",
        ["no_new_privileges"] = "WSLC create has no --security-opt",
        ["seccomp"] = "WSLC create has no --security-opt, so no seccomp profile can be applied",
        ["pids_limit"] = "WSLC create has no --pids-limit, and --ulimit nproc counts processes per user ID across containers and does not bind root",
        ["processes"] = "WSLC create has no --pids-limit, and --ulimit nproc counts processes per user ID across containers and does not bind root",
        ["disk"] = "WSLC create has no --storage-opt",
        ["swap"] = "WSLC cannot limit swap; resources.memory limits RAM only",
        ["egress"] = "egress filtering is declared on a network, not here; put egress: on a networks[] entry with internal: false and reference it with network:, or use an internal network to deny egress entirely",
        ["cap_add"] = "it widens the sandbox's privileges; only security.cap_drop is supported",
    };

    // Linux capabilities as the kernel names them, without the CAP_ prefix.
    private static readonly HashSet<string> Capabilities = new(StringComparer.Ordinal)
    {
        "CHOWN", "DAC_OVERRIDE", "DAC_READ_SEARCH", "FOWNER", "FSETID", "KILL", "SETGID", "SETUID", "SETPCAP",
        "LINUX_IMMUTABLE", "NET_BIND_SERVICE", "NET_BROADCAST", "NET_ADMIN", "NET_RAW", "IPC_LOCK", "IPC_OWNER",
        "SYS_MODULE", "SYS_RAWIO", "SYS_CHROOT", "SYS_PTRACE", "SYS_PACCT", "SYS_ADMIN", "SYS_BOOT", "SYS_NICE",
        "SYS_RESOURCE", "SYS_TIME", "SYS_TTY_CONFIG", "MKNOD", "LEASE", "AUDIT_WRITE", "AUDIT_CONTROL", "SETFCAP",
        "MAC_OVERRIDE", "MAC_ADMIN", "SYSLOG", "WAKE_ALARM", "BLOCK_SUSPEND", "AUDIT_READ", "PERFMON", "BPF",
        "CHECKPOINT_RESTORE",
    };

    /// <param name="named">
    /// A sequence entry identified by its own <c>name</c>. A block such as <c>resources:</c> is
    /// already identified by its path, so a <c>name</c> key inside it must not move the location.
    /// </param>
    private static void RejectUnsupported(object? value, string path, IEnumerable<string> keys, bool named = false)
    {
        if (RubyValue.AsMapping(value) is not { } entry) return;
        var label = named && entry.GetValueOrDefault("name") is string name && ResourceName().IsMatch(name) ? $"{path}.{name}" : path;
        foreach (var key in keys)
        {
            if (entry.ContainsKey(key))
                throw new ConfigException($"{label}.{key} is not supported: {UnsupportedControls[key]}");
        }
    }

    private static readonly Ipv4Cidr[] PrivateRanges =
    [
        Ipv4Cidr.Parse("10.0.0.0/8")!.Value,
        Ipv4Cidr.Parse("172.16.0.0/12")!.Value,
        Ipv4Cidr.Parse("192.168.0.0/16")!.Value,
    ];

    private static EgressDefinition? ReadEgress(OrderedDictionary<string, object?> entry, string name)
    {
        if (!entry.ContainsKey("egress")) return null;
        var path = $"networks.{name}.egress";
        var block = Entry(entry["egress"], path, "subnet", "uplink_subnet", "dns", "deny", "public_address");
        var subnet = ReadSubnet(block, "subnet", path);
        var uplink = ReadSubnet(block, "uplink_subnet", path);
        if (subnet.Overlaps(uplink))
            throw new ConfigException($"{path}.subnet {subnet} overlaps {path}.uplink_subnet {uplink}");

        if (!block.ContainsKey("dns")) throw new ConfigException($"{path}.dns is required: a nonempty sequence of IPv4 resolver addresses");
        var dnsItems = RubyValue.AsSequence(block["dns"]);
        if (dnsItems is null || dnsItems.Count == 0) throw new ConfigException($"{path}.dns must be a nonempty sequence of IPv4 resolver addresses");
        var dns = new List<Ipv4Cidr>();
        foreach (var item in dnsItems)
        {
            if (Ipv4Cidr.Parse(item as string, allowPrefix: false) is not { } address)
                throw new ConfigException($"{path}.dns entries must be IPv4 addresses, as in 1.1.1.1");
            if (dns.Contains(address)) throw new ConfigException($"{path}.dns repeats {item}");
            dns.Add(address);
        }

        var deny = new List<Ipv4Cidr>();
        if (block.ContainsKey("deny"))
        {
            var denyItems = RubyValue.AsSequence(block["deny"]) ?? throw new ConfigException($"{path}.deny must be a sequence of IPv4 addresses or CIDRs");
            foreach (var item in denyItems)
            {
                if (Ipv4Cidr.Parse(item as string) is not { } cidr)
                    throw new ConfigException($"{path}.deny entries must be IPv4 addresses or CIDRs without host bits, as in 203.0.113.0/24");
                // iptables-save prints no -d for a /0 match, so the rule could never be verified
                // against the dump, and every operation would refuse.
                if (cidr.Prefix == 0)
                    throw new ConfigException($"{path}.deny must not contain {item}: a /0 entry would deny every destination, which no gateway can forward through; use an internal network instead");
                foreach (var resolver in dns)
                    if (cidr.Contains(resolver))
                        throw new ConfigException($"{path}.dns resolver {Ipv4Cidr.FormatAddress(resolver.Network)} is covered by deny entry {item}");
                if (deny.Contains(cidr)) throw new ConfigException($"{path}.deny repeats {item}");
                deny.Add(cidr);
            }
        }

        var publicPath = $"{path}.public_address";
        if (!block.ContainsKey("public_address"))
            throw new ConfigException($"{publicPath} is required; declare discovery: [] to disable the hairpin guard explicitly");
        var publicAddress = Entry(block["public_address"], publicPath, "discovery", "interval");
        if (!publicAddress.ContainsKey("discovery"))
            throw new ConfigException($"{publicPath}.discovery is required; declare discovery: [] to disable the hairpin guard explicitly");
        var discoveryItems = RubyValue.AsSequence(publicAddress["discovery"]) ?? throw new ConfigException($"{publicPath}.discovery must be a sequence of https:// URLs");
        var discovery = new List<string>();
        foreach (var item in discoveryItems)
        {
            // Space-separated on the way to the gateway, so whitespace inside one would split it.
            if (item is not string url || url.Any(char.IsWhiteSpace) || url.Any(char.IsControl) ||
                !Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps ||
                !url.StartsWith("https://", StringComparison.Ordinal) || uri.Host.Length == 0)
                throw new ConfigException($"{publicPath}.discovery entries must be absolute https:// URLs without whitespace");
            if (discovery.Contains(url)) throw new ConfigException($"{publicPath}.discovery repeats {url}");
            discovery.Add(url);
        }
        var interval = EgressDefinition.DefaultInterval;
        if (publicAddress.ContainsKey("interval"))
        {
            if (publicAddress["interval"] is not long seconds || seconds < EgressDefinition.MinimumInterval || seconds > int.MaxValue)
                throw new ConfigException($"{publicPath}.interval must be an integer number of seconds, at least {EgressDefinition.MinimumInterval}");
            interval = (int)seconds;
        }
        return new(subnet, uplink, dns.AsReadOnly(), deny.AsReadOnly(), discovery.AsReadOnly(), interval);
    }

    private static Ipv4Cidr ReadSubnet(OrderedDictionary<string, object?> block, string key, string path)
    {
        if (!block.ContainsKey(key)) throw new ConfigException($"{path}.{key} is required");
        // Private only: anything else would route a public range to a local bridge. The prefix
        // bounds keep the network large enough for a gateway and a sandbox and small enough
        // not to swallow a LAN.
        if (Ipv4Cidr.Parse(block[key] as string) is not { } cidr || !block[key]!.ToString()!.Contains('/') ||
            cidr.Prefix is < 16 or > 29 || !PrivateRanges.Any(range => range.Contains(cidr)))
            throw new ConfigException($"{path}.{key} must be an IPv4 CIDR without host bits inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16, with a prefix between /16 and /29");
        return cidr;
    }

    private static void RejectOverlappingSubnets(IReadOnlyList<NetworkDefinition> networks)
    {
        var declared = networks
            .Where(n => n.Egress is not null)
            .SelectMany(n => new (string Path, Ipv4Cidr Cidr)[] { ($"networks.{n.Name}.egress.subnet", n.Egress!.Subnet), ($"networks.{n.Name}.egress.uplink_subnet", n.Egress!.UplinkSubnet) })
            .ToArray();
        for (var i = 0; i < declared.Length; i++)
        {
            for (var j = i + 1; j < declared.Length; j++)
            {
                if (declared[i].Cidr.Overlaps(declared[j].Cidr))
                    throw new ConfigException($"{declared[j].Path} {declared[j].Cidr} overlaps {declared[i].Path} {declared[i].Cidr}");
            }
        }
    }

    /// <summary>
    /// A published port would be a way in that bypasses the gateway. Sandboxes publish no
    /// ports at all, so this only names the reason for a key that is rejected anyway.
    /// </summary>
    private static void RejectPortsOnEgress(object? item, Dictionary<string, NetworkDefinition> networksByName)
    {
        if (RubyValue.AsMapping(item) is not { } entry || !entry.ContainsKey("ports")) return;
        if (entry.GetValueOrDefault("network") is string network && networksByName.TryGetValue(network, out var definition) && definition.Egress is not null)
        {
            var label = entry.GetValueOrDefault("name") is string name && ResourceName().IsMatch(name) ? $"sandboxes.{name}" : "sandboxes";
            throw new ConfigException($"{label}.ports is not supported: port publishing is not available on egress network {network}");
        }
    }

    private static OrderedDictionary<string, object?>? Block(OrderedDictionary<string, object?> entry, string key, string path, params string[] keys)
    {
        if (!entry.ContainsKey(key)) return null;
        RejectUnsupported(entry[key], path, UnsupportedControls.Keys);
        var block = Entry(entry[key], path, keys);
        if (block.Count == 0) throw new ConfigException($"{path} must declare at least one of {string.Join(", ", keys)}");
        return block;
    }

    private static SandboxResources? ReadResources(OrderedDictionary<string, object?> entry, string name)
    {
        var path = $"sandboxes.{name}.resources";
        if (Block(entry, "resources", path, "cpus", "memory") is not { } block) return null;
        string? cpus = null, memory = null;
        long? nanoCpus = null, memoryBytes = null;
        if (block.ContainsKey("cpus"))
        {
            cpus = block["cpus"] as string;
            nanoCpus = cpus is null ? null : NanoCpus(cpus);
            if (nanoCpus is null)
                throw new ConfigException($"{path}.cpus must be a quoted decimal string greater than 0 with at most 9 fractional digits, as in '1.5'");
            // WSLC rejects less at create time; refusing here names the bound before anything runs.
            if (nanoCpus < MinimumNanoCpus)
                throw new ConfigException($"{path}.cpus must be at least 0.01");
            // WSLC converts --cpus through a double and truncates, so some decimals are recorded
            // one nanocpu short (1.005 -> 1004999999). wip compares exactly, so such a value
            // could never be verified; refuse it here rather than at every create.
            if (WslcNanoCpus(cpus!) is var recorded && recorded != nanoCpus)
                throw new ConfigException(
                    $"{path}.cpus '{cpus}' cannot be verified: WSLC would record {recorded} nanocpus instead of {nanoCpus}"
                    + (RoundTrippingNeighbour(cpus!) is { } neighbour ? $"; use a nearby value that it records exactly, such as '{neighbour}'" : ""));
        }
        if (block.ContainsKey("memory"))
        {
            memory = block["memory"] as string;
            memoryBytes = memory is null ? null : MemoryBytes(memory);
            if (memoryBytes is null)
                throw new ConfigException($"{path}.memory must be a positive integer followed by b, k, m or g (binary units), as in 512m");
            if (memoryBytes < MinimumMemoryBytes)
                throw new ConfigException($"{path}.memory must be at least 6m (6291456 bytes)");
        }
        return new(cpus, nanoCpus, memory, memoryBytes);
    }

    // The smallest values WSLC accepts for --cpus and -m.
    private const long MinimumNanoCpus = 10_000_000L;
    private const long MinimumMemoryBytes = 6L * 1024 * 1024;

    /// <summary>
    /// Exact decimal to billionths, without going through a float. Anchored with <c>\z</c>, so a
    /// trailing newline is rejected rather than passed to the backend.
    /// </summary>
    internal static long? NanoCpus(string text)
    {
        var match = Regex.Match(text, @"^([0-9]{1,9})(?:\.([0-9]{1,9}))?\z", RegexOptions.CultureInvariant);
        if (!match.Success) return null;
        var value = long.Parse(match.Groups[1].Value) * 1_000_000_000L + long.Parse(match.Groups[2].Value.PadRight(9, '0'));
        return value > 0 ? value : null;
    }

    /// <summary>What WSLC 3.0.5 records for <c>--cpus</c>: the value as a double, times 1e9, truncated (measured).</summary>
    internal static long WslcNanoCpus(string cpus) =>
        (long)Math.Truncate(double.Parse(cpus, System.Globalization.NumberStyles.AllowDecimalPoint, System.Globalization.CultureInfo.InvariantCulture) * 1e9);

    /// <summary>
    /// The closest value with the same number of decimal places that WSLC records exactly and
    /// that is still at least the minimum, found by moving the last digit; null if none is.
    /// </summary>
    private static string? RoundTrippingNeighbour(string cpus)
    {
        var places = cpus.Contains('.') ? cpus.Length - cpus.IndexOf('.') - 1 : 0;
        var step = (long)Math.Pow(10, 9 - places);
        var exact = NanoCpus(cpus)!.Value;
        for (var k = 1; k <= 9; k++)
        {
            foreach (var candidate in new[] { exact + k * step, exact - k * step })
            {
                if (candidate < MinimumNanoCpus) continue;
                var text = (candidate / 1_000_000_000L).ToString(System.Globalization.CultureInfo.InvariantCulture)
                    + (places > 0 ? "." + (candidate % 1_000_000_000L).ToString("D9", System.Globalization.CultureInfo.InvariantCulture)[..places] : "");
                if (WslcNanoCpus(text) == candidate) return text;
            }
        }
        return null;
    }

    internal static long? MemoryBytes(string text)
    {
        var match = Regex.Match(text, @"^([1-9][0-9]{0,12})([bkmg])\z", RegexOptions.CultureInvariant);
        if (!match.Success) return null;
        var unit = match.Groups[2].Value switch { "b" => 1L, "k" => 1L << 10, "m" => 1L << 20, _ => 1L << 30 };
        try { return checked(long.Parse(match.Groups[1].Value) * unit); }
        catch (OverflowException) { return null; }
    }

    private static SandboxSecurity? ReadSecurity(OrderedDictionary<string, object?> entry, string name)
    {
        var path = $"sandboxes.{name}.security";
        if (Block(entry, "security", path, "user", "cap_drop") is not { } block) return null;
        string? user = null;
        if (block.ContainsKey("user"))
        {
            user = block["user"] as string;
            // Numeric only: a name resolves through the image's /etc/passwd, differently per
            // image, and cannot be compared with what inspect records.
            if (user is null || !NumericUser().IsMatch(user) || user.Split(':').Any(id => !uint.TryParse(id, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var n) || n == uint.MaxValue))
                throw new ConfigException($"{path}.user must be a quoted numeric uid or uid:gid, as in '1000:1000'");
        }
        List<string>? capDrop = null;
        if (block.ContainsKey("cap_drop"))
        {
            var items = RubyValue.AsSequence(block["cap_drop"]);
            if (items is null || items.Count == 0) throw new ConfigException($"{path}.cap_drop must be a nonempty sequence of capability names or [ALL]");
            capDrop = [];
            foreach (var item in items)
            {
                if (item is not string text) throw new ConfigException($"{path}.cap_drop entries must be capability names");
                // Only the input is normalized: WSLC records the names verbatim, so wip passes
                // the canonical spelling and then compares inspect against exactly that.
                var canonical = text.ToUpperInvariant();
                if (canonical.StartsWith("CAP_", StringComparison.Ordinal)) canonical = canonical[4..];
                if (canonical != "ALL" && !Capabilities.Contains(canonical))
                    throw new ConfigException($"{path}.cap_drop contains an unknown capability: {text}");
                if (capDrop.Contains(canonical)) throw new ConfigException($"{path}.cap_drop repeats {canonical}");
                capDrop.Add(canonical);
            }
            if (capDrop.Contains("ALL") && capDrop.Count > 1)
                throw new ConfigException($"{path}.cap_drop must not combine ALL with other names; ALL already drops every capability");
        }
        return new(user, capDrop?.AsReadOnly());
    }

    // WSLC replaces only the executable; arguments belong in command, not a shell line.
    private static string? ReadEntrypoint(OrderedDictionary<string, object?> entry, string name)
    {
        if (!entry.ContainsKey("entrypoint")) return null;
        if (entry["entrypoint"] is not string executable || executable.Length == 0 ||
            executable.StartsWith('-') || executable.Any(char.IsWhiteSpace) || executable.Any(char.IsControl))
            throw new ConfigException($"sandboxes.{name}.entrypoint must be a nonempty executable string without whitespace, control characters or a leading '-'; put arguments in command");
        return executable;
    }

    private static IReadOnlyList<string>? ReadCommand(OrderedDictionary<string, object?> entry, string name)
    {
        if (!entry.ContainsKey("command")) return null;
        var path = $"sandboxes.{name}.command";
        var argv = RubyValue.AsSequence(entry["command"])
            ?? throw new ConfigException($"{path} must be a sequence of arguments");
        if (argv.Count == 0) throw new ConfigException($"{path} must not be empty");
        var command = new List<string>();
        foreach (var argument in argv)
        {
            // The message names quoting because `command: [sleep, 600]` is the natural
            // spelling and 600 loads as a number, which lands here looking like an empty entry.
            if (argument is not string text || text.Length == 0 || text.Any(char.IsControl))
                throw new ConfigException(
                    $"{path} entries must be nonempty strings without control characters; quote numbers and booleans, as in [sleep, '600']");
            // Catches a shell line written as one element -- `[sleep 600]` is valid YAML and
            // becomes argv[0] "sleep 600", which otherwise fails at run time with a message
            // that never mentions the command. A later argument may hold spaces legitimately,
            // as in [nginx, -g, 'daemon off;'].
            if (command.Count == 0 && text.Any(char.IsWhiteSpace))
                throw new ConfigException(
                    $"{path} first argument must not contain whitespace; split a command line into separate entries, and run a program whose own path contains a space through [sh, -c, '...']");
            // Each argument follows the image reference and is passed through ArgumentList,
            // so leading '-' values belong to the container command, not backend options.
            command.Add(text);
        }
        return command.AsReadOnly();
    }

    /// <summary>
    /// Validation only; the mirror itself is <c>wip volume sync</c>'s job. <c>image</c> is
    /// required because the mirror runs in a throwaway container of its own, and the sandbox
    /// images that mount the volume are not guaranteed to carry rsync.
    /// </summary>
    private static VolumeSyncDefinition? ReadSync(object? raw, string name, string target)
    {
        if (raw is null) return null;
        var path = $"volumes.{name}.sync";
        var entry = Entry(raw, path, "source", "mount", "image", "exclude", "delete");
        var source = entry.ContainsKey("source") ? Text(entry, "source", path) : ".";
        if (source.Contains(',')) throw new ConfigException($"{path}.source cannot contain commas");
        var mount = entry.ContainsKey("mount") ? Text(entry, "mount", path) : "/host-src";
        if (mount.Contains(',')) throw new ConfigException($"{path}.mount cannot contain commas");
        if (mount.Contains(':')) throw new ConfigException($"{path}.mount cannot contain colons");
        if (!mount.StartsWith('/') || (mount != "/" && mount[1..].Split('/').Any(part => part is "" or "." or "..")))
            throw new ConfigException($"{path}.mount must be a canonical absolute Linux path");
        // rsync copies the mount's contents into the target, so an overlapping pair would make
        // the source its own destination. Nesting either way counts: /data under /data/host
        // puts the target inside the source, and /data/host under /data the reverse.
        var mirrorSource = mount.TrimEnd('/');
        var mirrorTarget = target.TrimEnd('/');
        if (mirrorSource == mirrorTarget ||
            mirrorSource.StartsWith(mirrorTarget + "/", StringComparison.Ordinal) ||
            mirrorTarget.StartsWith(mirrorSource + "/", StringComparison.Ordinal))
            throw new ConfigException($"{path}.mount must not overlap the volume's own mount");
        var image = Text(entry, "image", path);
        // A leading dash would be read as an option by the backend's run, not as an image.
        if (image.StartsWith('-')) throw new ConfigException($"{path}.image must not start with '-'");
        var exclude = new List<string>();
        foreach (var pattern in Sequence(entry, "exclude"))
        {
            if (pattern is not string text || string.IsNullOrWhiteSpace(text) || text.Any(char.IsControl))
                throw new ConfigException($"{path}.exclude entries must be nonempty strings without control characters");
            if (text.StartsWith('-')) throw new ConfigException($"{path}.exclude entries must not start with '-'");
            exclude.Add(text);
        }
        var delete = true;
        if (entry.ContainsKey("delete"))
        {
            if (entry["delete"] is not bool value)
                throw new ConfigException($"{path}.delete must explicitly be true or false");
            delete = value;
        }
        return new(source, mount, image, exclude.AsReadOnly(), delete);
    }

    private static OrderedDictionary<string, object?> Mapping(params (string Key, object? Value)[] values)
    {
        var result = RubyValue.NewMapping();
        foreach (var (key, value) in values) result[key] = value;
        return result;
    }

    private static List<object?> Sequence(OrderedDictionary<string, object?> raw, string key) =>
        !raw.ContainsKey(key) ? [] : RubyValue.AsSequence(raw[key]) ?? throw new ConfigException($"{key} must be a sequence");

    private static OrderedDictionary<string, object?> Entry(object? value, string path, params string[] keys)
    {
        var entry = RubyValue.AsMapping(value) ?? throw new ConfigException($"{path} entries must be mappings");
        if (entry.Keys.Any(key => !keys.Contains(key))) throw new ConfigException($"{path} entry contains an unsupported key");
        return entry;
    }

    private static string Text(OrderedDictionary<string, object?> entry, string key, string path) =>
        entry.GetValueOrDefault(key) is string text && !string.IsNullOrWhiteSpace(text) && !text.Any(char.IsControl)
            ? text : throw new ConfigException($"{(path.Length == 0 ? key : path + "." + key)} must be a nonempty string without control characters");

    private static string Name(OrderedDictionary<string, object?> entry, string path)
    {
        var name = Text(entry, "name", path);
        if (!ResourceName().IsMatch(name)) throw new ConfigException($"{path}.name must match [a-z][a-z0-9_-]{{0,62}}");
        return name;
    }

    // \z, not $: $ also matches before a final newline, which would let "1000\n" through to -u.
    [GeneratedRegex(@"^(0|[1-9][0-9]{0,9})(:(0|[1-9][0-9]{0,9}))?\z", RegexOptions.CultureInvariant)]
    private static partial Regex NumericUser();

    [GeneratedRegex("^[a-z][a-z0-9_-]{0,62}$", RegexOptions.CultureInvariant)]
    private static partial Regex ResourceName();
}
