using System.Text;
using System.Text.Json;
using Wip.Configuration;
using Wip.Execution;
using Wip.Yaml;

namespace Wip.Tests;

/// <summary>
/// The egress gateway lifecycle against a fake WSLC. The point is not that the happy path
/// emits the right argv, though it is asserted in full, but that every way the gateway can
/// differ from what was declared refuses -- at create, at start, and on every way into the
/// sandbox -- and that a refused fresh create leaves nothing behind or running.
/// </summary>
public class EgressGatewayTests
{
    private const string Namespace = "test";
    private const string PinnedOverride = "ghcr.io/example/gateway@sha256:1111111111111111111111111111111111111111111111111111111111111111";
    private static readonly string SandboxNet = NetworkLifecycle.BackendName(Namespace, "web");
    private static readonly string UplinkNet = EgressGateway.UplinkName(Namespace, "web");
    private static readonly string Gateway = EgressGateway.ContainerName(Namespace, "web");
    private static readonly string Sandbox = SandboxLifecycle.BackendName(Namespace, "agent");

    private static SandboxSettings Settings(string discovery = "[]", string security = "") => new Config(YamlLoader.LoadText($"""
        version: 1
        resource_namespace: test
        networks:
          - name: web
            internal: false
            egress:
              subnet: 10.231.0.0/24
              uplink_subnet: 10.231.1.0/24
              dns: [1.1.1.1, 1.0.0.1]
              public_address:
                discovery: {discovery}
        sandboxes:
          - name: agent
            image: fixture:latest
            network: web{security}
        """, allowAliases: false)).SandboxResources;

    private sealed class Network
    {
        public required string Owner;
        public bool Internal;
        public Dictionary<string, string> Options = [];
        public string? Subnet;
        public string? GatewayAddress;
    }

    private sealed class Container
    {
        public required string Id;
        public required string Name;
        public required string Owner;
        public required string Image;
        public string State = "created";
        public List<string> CapAdd = [];
        public List<string> CapDrop = [];
        public List<string> Networks = [];
    }

    /// <summary>
    /// A WSLC that keeps networks and containers, and answers the gateway's probes the way a
    /// working gateway would. Each public field breaks one thing.
    /// </summary>
    private sealed class Fake
    {
        public readonly List<string[]> Calls = [];
        public readonly Dictionary<string, Network> Networks = [];
        public readonly Dictionary<string, Container> Containers = [];
        public readonly EgressDefinition Egress;

        public Fake(SandboxSettings settings) => Egress = settings.Networks.Single().Egress!;

        public string? RecordedGatewayImage;
        public List<string>? RecordedGatewayCapAdd;
        public string? ExtraGatewayNetwork;
        public bool SandboxDropsNothing;
        public string Status = "active";
        public List<string> Public = [];
        public Func<string, string>? FilterTable;
        public bool AddressMissing;
        public bool DockerMac;
        public int StateAfterPolls;
        public bool Ip6Accepts;
        public bool NoMasquerade;
        public string RestartPolicy = "no";
        public string? DefaultRoute;
        public long Updated = 1764806400;
        public string? StartedAt = "2025-12-04T00:00:00.987654321Z";
        private int polls;

        public SandboxCommandResult Run(IReadOnlyList<string> argv, TimeSpan timeout, SandboxConsoleMode console)
        {
            Calls.Add(argv.ToArray());
            switch (argv.ToArray())
            {
                case ["network", "list", ..]:
                    return new(0, JsonSerializer.Serialize(Networks.Select(n => new { Name = n.Key, Internal = n.Value.Internal ? "true" : "false" })));
                case ["network", "inspect", "--format", "json", var name]:
                    if (!Networks.TryGetValue(name, out var network)) return new(1, "");
                    return new(0, JsonSerializer.Serialize(new[]
                    {
                        new
                        {
                            Name = name,
                            Internal = network.Internal,
                            Options = network.Options,
                            Labels = new Dictionary<string, string> { [NetworkLifecycle.OwnerLabel] = network.Owner },
                            IPAM = new { Config = new[] { new { Subnet = network.Subnet, Gateway = network.GatewayAddress ?? "" } } },
                        },
                    }));
                case ["network", "create", ..]:
                {
                    var created = new Network { Owner = Value(argv, "--label")!.Split('=', 2)[1], Internal = argv.Contains("--internal") };
                    for (var i = 0; i < argv.Count - 1; i++)
                        if (argv[i] == "-o") created.Options[argv[i + 1].Split('=')[0]] = argv[i + 1].Split('=')[1];
                    created.Subnet = Value(argv, "--subnet");
                    created.GatewayAddress = Value(argv, "--gateway");
                    Networks[argv[^1]] = created;
                    return new(0, "");
                }
                case ["network", "connect", var net, var id]:
                    Containers.Values.Single(c => c.Id == id).Networks.Add(net);
                    return new(0, "");
                case ["network", "remove", var removed]:
                    Networks.Remove(removed);
                    return new(0, "");
                case ["list", "--all", "--filter", var filter, ..]:
                {
                    var name = filter["name=".Length..];
                    return new(0, JsonSerializer.Serialize(Containers.Values.Where(c => c.Name == name).Select(c => new { c.Id, c.Name, c.State })));
                }
                case ["list", ..]:
                    return new(0, JsonSerializer.Serialize(Containers.Values.Select(c => new { c.Id, c.Name, c.State })));
                case ["inspect", "--type", "container", "--format", "json", .. var ids]:
                    return new(0, JsonSerializer.Serialize(ids.Select(Inspect).ToArray()));
                case ["create", ..]:
                {
                    var name = Value(argv, "--name")!;
                    var isGateway = name == Gateway;
                    var imageIndex = ImageIndex(argv);
                    var container = new Container
                    {
                        Id = isGateway ? "gateway-id" : "sandbox-id",
                        Name = name,
                        Owner = Value(argv, "--label")!.Split('=', 2)[1],
                        Image = argv[imageIndex],
                        CapAdd = Values(argv, "--cap-add"),
                        CapDrop = SandboxDropsNothing && !isGateway ? [] : Values(argv, "--cap-drop"),
                        Networks = Values(argv, "--network"),
                    };
                    Containers[container.Id] = container;
                    return new(0, "");
                }
                case ["start", var id]:
                    Containers[id].State = "running";
                    if (id == "gateway-id") polls = 0;
                    return new(0, "");
                case ["stop", var id]:
                    Containers[id].State = "exited";
                    return new(0, "");
                case ["remove", "-f", var id]:
                    Containers.Remove(id);
                    return new(0, "");
                case ["exec", var target, .. var command] when target == Gateway:
                    return GatewayExec(command);
                case ["exec", ..]:
                    return new(0, "");
                case ["attach", ..]:
                    return new(0, "");
            }
            throw new InvalidOperationException("unexpected argv: " + string.Join(' ', argv));
        }

        private SandboxCommandResult GatewayExec(string[] command)
        {
            if (Containers.Values.SingleOrDefault(c => c.Name == Gateway) is not { State: "running" }) return new(1, "");
            switch (command)
            {
                case ["cat", EgressGateway.StatePath]:
                    if (polls++ < StateAfterPolls) return new(1, "cat: can't open");
                    return new(0, $"status={Status}\npublic={string.Join(' ', Public)}\nupdated={Updated}\n");
                case ["iptables-save", "-t", "filter"]:
                {
                    var rendered = EgressRules.Render(Egress, Status == "blocked" ? null : Public);
                    var dump = "# Generated by iptables-save v1.8.11\n" + rendered.Replace("[0:0]", "[3:180]") + "# Completed\n";
                    return new(0, FilterTable?.Invoke(dump) ?? dump);
                }
                case ["ip6tables-save"]:
                    return new(0, $"*filter\n:INPUT {(Ip6Accepts ? "ACCEPT" : "DROP")} [0:0]\n:FORWARD DROP [0:0]\n:OUTPUT DROP [0:0]\nCOMMIT\n");
                case ["iptables", "-t", "nat", "-S", "POSTROUTING"]:
                    return new(0, "-P POSTROUTING ACCEPT\n" + (NoMasquerade ? "" : "-A POSTROUTING -s 10.231.0.0/24 -o wipout -j MASQUERADE\n"));
                case ["ip", "-o", "addr", "show", "wipin"]:
                    return new(0, "7: wipin    inet 10.231.0.2/24 brd 10.231.0.255 scope global wipin\\       valid_lft forever preferred_lft forever\n" +
                        (AddressMissing ? "" : "7: wipin    inet 10.231.0.1/24 scope global secondary wipin\\       valid_lft forever preferred_lft forever\n"));
                case ["ip", "-4", "route", "show", "default"]:
                    return new(0, (DefaultRoute ?? "default via 10.231.1.1 dev wipout ") + "\n");
                case ["ip", "-o", "link", "show", "wipin"]:
                    return new(0, $"7: wipin: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT group default qlen 1000\\    link/ether {(DockerMac ? "02:42:0a:e7:00:02" : "4e:1b:2c:3d:4e:5f")} brd ff:ff:ff:ff:ff:ff\n");
            }
            throw new InvalidOperationException("unexpected gateway exec: " + string.Join(' ', command));
        }

        private object Inspect(string id)
        {
            var c = Containers[id];
            var isGateway = c.Id == "gateway-id";
            var networks = c.Networks.Concat(isGateway && ExtraGatewayNetwork is { } extra ? [extra] : []).ToDictionary(
                n => n,
                n => n == SandboxNet
                    ? new { IPAddress = isGateway ? "10.231.0.2" : "10.231.0.3", MacAddress = isGateway ? "4e:00:00:00:00:01" : "4e:00:00:00:00:02" }
                    : new { IPAddress = "10.231.1.2", MacAddress = "4e:00:00:00:00:03" });
            return new
            {
                Id = c.Id,
                Name = c.Name,
                State = isGateway ? (object)new { Status = c.State, StartedAt } : c.State,
                Image = "sha256:" + new string('c', 64),
                Labels = new Dictionary<string, string> { [SandboxLifecycle.OwnerLabel] = c.Owner },
                Config = new { Image = isGateway ? RecordedGatewayImage ?? c.Image : c.Image, Cmd = Array.Empty<string>() },
                HostConfig = new
                {
                    CapAdd = isGateway ? RecordedGatewayCapAdd ?? c.CapAdd : c.CapAdd,
                    CapDrop = c.CapDrop,
                    RestartPolicy = new { Name = RestartPolicy },
                },
                Mounts = Array.Empty<object>(),
                NetworkSettings = new { Networks = networks },
            };
        }

        private static readonly string[] ValueOptions = ["--name", "--restart", "--label", "--network", "--cap-drop", "--cap-add", "--dns", "--dns-search", "-e", "--cpus", "-m", "-u", "--mount", "--entrypoint"];

        private static int ImageIndex(IReadOnlyList<string> argv)
        {
            var i = 1;
            while (ValueOptions.Contains(argv[i])) i += 2;
            return i;
        }

        private static string? Value(IReadOnlyList<string> argv, string option)
        {
            var index = argv.ToList().IndexOf(option);
            return index < 0 ? null : argv[index + 1];
        }

        private static List<string> Values(IReadOnlyList<string> argv, string option) =>
            Enumerable.Range(0, argv.Count - 1).Where(i => argv[i] == option).Select(i => argv[i + 1]).ToList();

        public IEnumerable<string[]> Mutations => Calls.Where(c =>
            c[0] is "create" or "start" or "stop" or "remove" || c is ["network", "create" or "connect" or "remove", ..]);
    }

    private static (SandboxLifecycle Sandboxes, NetworkLifecycle Networks) Lifecycle(Fake fake, SandboxSettings settings, EgressOverlapTests.Sources? sources = null, string? image = PinnedOverride)
    {
        var options = new EgressOptions(sources ?? new EgressOverlapTests.Sources(), image, StartAttempts: 5, Sleep: _ => { });
        var networks = new NetworkLifecycle(settings, fake.Run, options);
        return (new SandboxLifecycle(settings, fake.Run, null, networks), networks);
    }

    private static (Fake Fake, SandboxLifecycle Sandboxes) Created(string discovery = "[]", Action<Fake>? arrange = null)
    {
        var settings = Settings(discovery);
        var fake = new Fake(settings);
        arrange?.Invoke(fake);
        var (sandboxes, _) = Lifecycle(fake, settings);
        Assert.Equal(0, sandboxes.Create("agent"));
        return (fake, sandboxes);
    }

    private static string Base64Rules(EgressDefinition egress) => Convert.ToBase64String(Encoding.UTF8.GetBytes(EgressRules.Render(egress)));

    // --- create: the full argv, in order -----------------------------------------------

    [Fact]
    public void CreateRunsEveryStepInOrderWithTheFullArgv()
    {
        var (fake, _) = Created();
        var mutations = fake.Mutations.ToArray();
        Assert.Equal(
        [
            ["network", "create", "-o", "com.docker.network.bridge.inhibit_ipv4=true", "-o", "com.docker.network.bridge.enable_ip_masquerade=false",
             "--subnet", "10.231.0.0/24", "--gateway", "10.231.0.1", "--label", "io.slidict.wip.owner=v1:test:network:web", SandboxNet],
            ["network", "create", "--subnet", "10.231.1.0/24", "--gateway", "10.231.1.1", "--label", "io.slidict.wip.owner=v1:test:uplink:web", UplinkNet],
            ["create", "--name", Gateway, "--label", "io.slidict.wip.owner=v1:test:gateway:web", "--network", UplinkNet,
             "--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--restart", "no", "--dns", "1.1.1.1", "--dns", "1.0.0.1",
             "-e", "WIP_EGRESS_SUBNET=10.231.0.0/24", "-e", "WIP_EGRESS_ADDRESS=10.231.0.1", "-e", "WIP_EGRESS_UPLINK_SUBNET=10.231.1.0/24",
             "-e", "WIP_EGRESS_UPLINK_GATEWAY=10.231.1.1",
             "-e", "WIP_EGRESS_RULES=" + Base64Rules(fake.Egress), "-e", "WIP_EGRESS_DISCOVERY=", "-e", "WIP_EGRESS_INTERVAL=300", PinnedOverride],
            ["network", "connect", SandboxNet, "gateway-id"],
            ["start", "gateway-id"],
            ["create", "--name", Sandbox, "--label", "io.slidict.wip.owner=v1:test:sandbox:agent", "--network", SandboxNet,
             "--dns", "1.1.1.1", "--dns", "1.0.0.1", "--dns-search", ".", "--cap-drop", "NET_ADMIN", "--cap-drop", "NET_RAW", "fixture:latest"],
            ["start", "sandbox-id"],
        ], mutations);
        Assert.Equal("running", fake.Containers["gateway-id"].State);
        Assert.Equal("running", fake.Containers["sandbox-id"].State);
    }

    [Fact]
    public void TheGatewayIsVerifiedBeforeTheSandboxExists()
    {
        var (fake, _) = Created();
        var filterDump = fake.Calls.FindIndex(c => c is ["exec", _, "iptables-save", "-t", "filter"]);
        var sandboxCreate = fake.Calls.FindIndex(c => c is ["create", "--name", var n, ..] && n == Sandbox);
        Assert.InRange(filterDump, 0, sandboxCreate);
        // The state is read on both sides of the dump.
        Assert.Equal(["exec", Gateway, "cat", EgressGateway.StatePath], fake.Calls[filterDump - 1]);
        Assert.Equal(["exec", Gateway, "cat", EgressGateway.StatePath], fake.Calls[filterDump + 1]);
    }

    [Fact]
    public void DiscoveryUrlsAndInterval()
    {
        var (fake, _) = Created("[https://a.example, https://b.example]", f => f.Public = ["198.51.100.20"]);
        var create = fake.Calls.Single(c => c is ["create", "--name", var n, ..] && n == Gateway);
        Assert.Contains("WIP_EGRESS_DISCOVERY=https://a.example https://b.example", create);
        Assert.Contains("WIP_EGRESS_RULES=" + Base64Rules(fake.Egress), create);
    }

    [Theory]
    [InlineData("\n    security:\n      cap_drop: [ALL]", new[] { "ALL" })]
    [InlineData("\n    security:\n      cap_drop: [NET_RAW, CHOWN]", new[] { "NET_RAW", "CHOWN", "NET_ADMIN" })]
    [InlineData("\n    security:\n      cap_drop: [NET_ADMIN, NET_RAW]", new[] { "NET_ADMIN", "NET_RAW" })]
    public void DeclaredCapDropIsKeptAndCompleted(string security, string[] expected)
    {
        var settings = Settings(security: security);
        var fake = new Fake(settings);
        Assert.Equal(0, Lifecycle(fake, settings).Sandboxes.Create("agent"));
        var create = fake.Calls.Single(c => c is ["create", "--name", var n, ..] && n == Sandbox);
        Assert.Equal(expected, Enumerable.Range(0, create.Length - 1).Where(i => create[i] == "--cap-drop").Select(i => create[i + 1]));
    }

    [Fact]
    public void ARepeatedCreateAdoptsTheVerifiedResources()
    {
        var (fake, sandboxes) = Created();
        var before = fake.Mutations.Count();
        Assert.Equal(0, sandboxes.Create("agent"));
        Assert.Equal(before, fake.Mutations.Count());
    }

    [Fact]
    public void StartAfterStopStartsTheGatewayFirst()
    {
        var (fake, sandboxes) = Created();
        Assert.Equal(0, sandboxes.Stop("agent"));
        fake.Calls.Clear();
        Assert.Equal(0, sandboxes.Create("agent"));
        Assert.Equal([["start", "gateway-id"], ["start", "sandbox-id"]], fake.Mutations);
    }

    [Fact]
    public void AStateFileWrittenInTheStartSecondCounts()
    {
        // StartedAt is 00:00:00.98; the file's whole-second stamp is 00:00:00, which is not
        // earlier once the start is truncated.
        var (fake, _) = Created(arrange: f => f.Updated = 1764806400);
        Assert.Equal("running", fake.Containers["sandbox-id"].State);
    }

    [Fact]
    public void AStaleStateFileIsWaitedPastUntilTheNewOneIsWritten()
    {
        var settings = Settings();
        var fake = new Fake(settings) { Updated = 1764806000 };
        var polls = 0;
        // The previous run's file is read first; the new process replaces it on the third poll.
        var backend = fake.Run;
        SandboxBackend counting = (argv, timeout, console) =>
        {
            if (argv is ["exec", _, "cat", _] && ++polls == 3) fake.Updated = 1764806401;
            return backend(argv, timeout, console);
        };
        var networks = new NetworkLifecycle(settings, counting, new EgressOptions(new EgressOverlapTests.Sources(), PinnedOverride, StartAttempts: 5, Sleep: _ => { }));
        Assert.Equal(0, new SandboxLifecycle(settings, counting, null, networks).Create("agent"));
        Assert.True(polls >= 3);
    }

    [Fact]
    public void StartWaitsForTheStateFile()
    {
        var (fake, _) = Created(arrange: f => f.StateAfterPolls = 3);
        Assert.True(fake.Calls.Count(c => c is ["exec", _, "cat", _]) >= 4);
    }

    // --- create refuses, removing what it created ----------------------------------------

    private static void AssertNothingLeft(Fake fake)
    {
        Assert.Empty(fake.Containers);
        Assert.Empty(fake.Networks);
    }

    private static readonly Dictionary<string, (Action<Fake> Fault, string Message)> GatewayFaultRows = new()
    {
        ["wrong image"] = (f => f.RecordedGatewayImage = "ghcr.io/example/other@sha256:" + new string('2', 64), "the gateway runs ghcr.io/example/other"),
        ["wrong capabilities"] = (f => f.RecordedGatewayCapAdd = ["NET_ADMIN", "NET_RAW"], "capabilities are not exactly CapAdd=[NET_ADMIN] CapDrop=[ALL]"),
        ["extra network"] = (f => f.ExtraGatewayNetwork = "bridge", "not attached to exactly its two networks"),
        ["rule mismatch"] = (f => f.FilterTable = d => d.Replace("-A FORWARD -d 10.0.0.0/8 -i wipin -j REJECT --reject-with icmp-admin-prohibited\n", ""), "filter table differs from the rendered rules (line "),
        ["missing address"] = (f => f.AddressMissing = true, "does not hold the next-hop address 10.231.0.1 on wipin"),
        ["default MAC"] = (f => f.DockerMac = true, "still has Docker's MAC address 02:42:0a:e7:00:02"),
        ["ip6tables open"] = (f => f.Ip6Accepts = true, "ip6tables INPUT policy is not DROP"),
        ["no masquerade"] = (f => f.NoMasquerade = true, "no MASQUERADE rule"),
        ["restart policy"] = (f => f.RestartPolicy = "always", "restart policy is always"),
        ["state file missing"] = (f => f.StateAfterPolls = 100, "did not write /run/wip-egress/state within 5 seconds"),
        ["state file from before the start"] = (f => f.Updated = 1764806399, "did not write /run/wip-egress/state within 5 seconds"),
        ["StartedAt unreadable"] = (f => f.StartedAt = null, "State.StartedAt cannot be read"),
        ["default route elsewhere"] = (f => f.DefaultRoute = "default via 10.231.1.254 dev wipout", "default route is not exactly 'default via 10.231.1.1 dev wipout'"),
        ["default route on another interface"] = (f => f.DefaultRoute = "default via 10.231.1.1 dev eth0", "default route is not exactly"),
        ["two default routes"] = (f => f.DefaultRoute = "default via 10.231.1.1 dev wipout\ndefault via 10.231.0.9 dev wipin", "default route is not exactly"),
    };

    public static TheoryData<string> GatewayFaults => new(GatewayFaultRows.Keys);

    [Theory]
    [MemberData(nameof(GatewayFaults))]
    public void AFreshCreateRefusesEachGatewayFaultAndRemovesWhatItCreated(string row)
    {
        var (fault, message) = GatewayFaultRows[row];
        var settings = Settings();
        var fake = new Fake(settings);
        fault(fake);
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Contains(message, error.Message);
        Assert.DoesNotContain(fake.Calls, c => c is ["create", "--name", var n, ..] && n == Sandbox);
        AssertNothingLeft(fake);
    }

    [Fact]
    public void BlockedAtTheStartTimeoutRefusesWhenDiscoveryIsEnabled()
    {
        var settings = Settings("[https://a.example]");
        var fake = new Fake(settings) { Status = "blocked" };
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Contains("public address discovery has not succeeded (status=blocked)", error.Message);
        AssertNothingLeft(fake);
    }

    [Fact]
    public void DiscoveredAddressesAreComparedAsTheStateFileSays()
    {
        var (fake, _) = Created("[https://a.example]", f => f.Public = ["198.51.100.20", "192.0.2.30"]);
        Assert.Equal("running", fake.Containers["sandbox-id"].State);
    }

    [Fact]
    public void ARuleAddedOutsideTheRenderIsAMismatch()
    {
        var settings = Settings();
        var fake = new Fake(settings) { FilterTable = d => d.Replace("COMMIT", "-A FORWARD -j ACCEPT\nCOMMIT") };
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Contains("filter table differs", error.Message);
    }

    [Fact]
    public void SandboxCapabilitiesNotRecordedRefusesRemovesTheSandboxAndStopsTheGateway()
    {
        var settings = Settings();
        var fake = new Fake(settings) { SandboxDropsNothing = true };
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Contains("security.cap_drop (declared [NET_ADMIN, NET_RAW], inspected [])", error.Message);
        Assert.False(fake.Containers.ContainsKey("sandbox-id"));
        Assert.Equal("exited", fake.Containers["gateway-id"].State);
        Assert.DoesNotContain(fake.Calls, c => c is ["start", "sandbox-id"]);
    }

    [Fact]
    public void AnOverlapRefusesBeforeAnythingIsCreated()
    {
        var settings = Settings();
        var fake = new Fake(settings);
        var sources = new EgressOverlapTests.Sources { Host = [new("eth0", Ipv4Cidr.Parse("10.231.0.0/16")!.Value)] };
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings, sources).Sandboxes.Create("agent"));
        Assert.Contains("overlaps host interface eth0", error.Message);
        Assert.Empty(fake.Mutations);
    }

    [Fact]
    public void AnUnreadableSourceRefusesBeforeAnythingIsCreated()
    {
        var settings = Settings();
        var fake = new Fake(settings);
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings, new EgressOverlapTests.Sources { HostUnreadable = true }).Sandboxes.Create("agent"));
        Assert.Contains("cannot be checked for overlap", error.Message);
        Assert.Empty(fake.Mutations);
    }

    [Fact]
    public void AnExistingNetworkOwnedBySomeoneElseIsRefused()
    {
        var settings = Settings();
        var fake = new Fake(settings);
        fake.Networks[SandboxNet] = new Network { Owner = "v1:other:network:web", Options = { ["com.docker.network.bridge.inhibit_ipv4"] = "true" } };
        var error = Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Contains("not owned by wip or does not match the declared egress network", error.Message);
        Assert.Empty(fake.Mutations);
    }

    [Fact]
    public void ANetworkWithoutTheInhibitOptionIsRefused()
    {
        var settings = Settings();
        var fake = new Fake(settings);
        fake.Networks[SandboxNet] = new Network { Owner = "v1:test:network:web", Subnet = "10.231.0.0/24", GatewayAddress = "10.231.0.1" };
        Assert.Throws<WipException>(() => Lifecycle(fake, settings).Sandboxes.Create("agent"));
        Assert.Empty(fake.Mutations);
    }

    [Theory]
    [InlineData("ghcr.io/slidict/wip-egress-gateway:latest")]
    [InlineData("ghcr.io/slidict/wip-egress-gateway@sha256:abc")]
    [InlineData("-x@sha256:1111111111111111111111111111111111111111111111111111111111111111")]
    [InlineData("sha256:" + "G111111111111111111111111111111111111111111111111111111111111111")]
    [InlineData("")]
    public void AnUnpinnedOverrideIsAConfigurationError(string image)
    {
        var settings = Settings();
        var fake = new Fake(settings);
        var error = Assert.Throws<ConfigException>(() => Lifecycle(fake, settings, image: image).Sandboxes.Create("agent"));
        Assert.Contains(EgressOptions.ImageVariable, error.Message);
        Assert.Empty(fake.Calls);
    }

    [Theory]
    [InlineData("sha256:1111111111111111111111111111111111111111111111111111111111111111")]
    [InlineData("localhost:5000/gw@sha256:1111111111111111111111111111111111111111111111111111111111111111")]
    public void APinnedOverrideIsUsed(string image)
    {
        var settings = Settings();
        var fake = new Fake(settings);
        Assert.Equal(0, Lifecycle(fake, settings, image: image).Sandboxes.Create("agent"));
        Assert.Equal(image, fake.Containers["gateway-id"].Image);
    }

    [Fact]
    public void WithoutAnOverrideThePinnedImageIsUsed()
    {
        Assert.Equal(EgressGateway.ImageReference, EgressGateway.ResolveImage(null));
        Assert.Matches("^ghcr.io/slidict/wip-egress-gateway@sha256:[0-9a-f]{64}$", EgressGateway.ImageReference);
    }

    // --- exec, attach and the relay repeat the verification ------------------------------

    private static readonly Dictionary<string, (Action<Fake> Fault, string Message)> RunningFaults = new()
    {
        ["gateway missing"] = (f => f.Containers.Remove("gateway-id"), "the gateway is missing"),
        ["gateway stopped"] = (f => f.Containers["gateway-id"].State = "exited", "the gateway is not running (state exited)"),
        ["wrong image"] = (f => f.RecordedGatewayImage = "ghcr.io/example/other@sha256:" + new string('2', 64), "the gateway runs ghcr.io/example/other"),
        ["wrong capabilities"] = (f => f.RecordedGatewayCapAdd = [], "capabilities are not exactly"),
        ["extra network"] = (f => f.ExtraGatewayNetwork = "bridge", "not attached to exactly its two networks"),
        ["rule mismatch"] = (f => f.FilterTable = d => d.Replace("-A FORWARD -d 169.254.0.0/16 -i wipin", "-A FORWARD -d 169.254.0.0/24 -i wipin"), "filter table differs"),
        ["missing address"] = (f => f.AddressMissing = true, "next-hop address"),
        ["stale state file"] = (f => f.Updated = 1764806399, "predates its current start"),
        ["default route elsewhere"] = (f => f.DefaultRoute = "default via 10.231.1.254 dev wipout", "default route is not exactly"),
        ["default MAC"] = (f => f.DockerMac = true, "Docker's MAC address"),
        ["network removed"] = (f => f.Networks.Remove(UplinkNet), "the egress networks do not exist"),
        ["sandbox capabilities"] = (f => f.Containers["sandbox-id"].CapDrop = ["NET_ADMIN"], "security.cap_drop"),
        ["sandbox on another network"] = (f => f.Containers["sandbox-id"].Networks.Add("bridge"), "is not attached to exactly its declared network"),
    };

    private static readonly Dictionary<string, Func<SandboxLifecycle, object>> Entries = new()
    {
        ["exec"] = s => s.Exec("agent", ["true"], TimeSpan.FromSeconds(5)),
        ["exec -i"] = s => s.ExecInteractive("agent", ["sh"], tty: false),
        ["attach"] = s => s.Attach("agent"),
        ["relay"] = s => s.ExecArguments("agent", ReportRelay.ReadFifoCommand),
    };

    public static TheoryData<string, string> EntriesAndFaults()
    {
        var data = new TheoryData<string, string>();
        foreach (var entry in Entries.Keys)
            foreach (var row in RunningFaults.Keys)
                data.Add(entry, row);
        return data;
    }

    [Theory]
    [MemberData(nameof(EntriesAndFaults))]
    public void EveryWayInRefusesEveryFault(string entry, string row)
    {
        var (fault, message) = RunningFaults[row];
        var (fake, sandboxes) = Created();
        fault(fake);
        fake.Calls.Clear();
        var error = Assert.Throws<WipException>(() => Entries[entry](sandboxes));
        Assert.Contains(message, error.Message);
        Assert.DoesNotContain(fake.Calls, c => c[0] is "exec" or "attach" && c[1] == "sandbox-id");
    }

    [Theory]
    [InlineData("exec")]
    [InlineData("exec -i")]
    [InlineData("attach")]
    [InlineData("relay")]
    public void EveryWayInPassesAVerifiedGateway(string entry)
    {
        var (_, sandboxes) = Created();
        Entries[entry](sandboxes);
    }

    [Fact]
    public void AStateChangeBetweenReadsIsRetriedOnce()
    {
        var (fake, sandboxes) = Created("[https://a.example]", f => f.Public = ["198.51.100.20"]);
        var reads = 0;
        // The first pair of state reads straddles a rediscovery: the table matches the new
        // state, so only the retry can pass.
        fake.FilterTable = dump =>
        {
            if (reads++ == 0) fake.Public = ["198.51.100.21"];
            return EgressRules.Render(fake.Egress, fake.Public);
        };
        Assert.Equal(0, sandboxes.Exec("agent", ["true"], TimeSpan.FromSeconds(5)));
        Assert.Equal(2, reads);
    }

    // --- stop and destroy ---------------------------------------------------------------

    [Fact]
    public void StopStopsTheSandboxThenTheGateway()
    {
        var (fake, sandboxes) = Created();
        fake.Calls.Clear();
        Assert.Equal(0, sandboxes.Stop("agent"));
        Assert.Equal([["stop", "sandbox-id"], ["stop", "gateway-id"]], fake.Mutations);
    }

    [Fact]
    public void StopOfAStoppedSandboxStillStopsTheGateway()
    {
        var (fake, sandboxes) = Created();
        fake.Containers["sandbox-id"].State = "exited";
        fake.Calls.Clear();
        Assert.Equal(0, sandboxes.Stop("agent"));
        Assert.Equal([["stop", "gateway-id"]], fake.Mutations);
    }

    [Fact]
    public void DestroyRemovesTheSandboxTheGatewayThenBothNetworks()
    {
        var (fake, sandboxes) = Created();
        fake.Calls.Clear();
        Assert.Equal(0, sandboxes.Destroy("agent"));
        Assert.Equal(
            [["remove", "-f", "sandbox-id"], ["remove", "-f", "gateway-id"], ["network", "remove", SandboxNet], ["network", "remove", UplinkNet]],
            fake.Mutations);
        AssertNothingLeft(fake);
    }

    [Fact]
    public void DestroyRefusesAGatewayItDoesNotOwn()
    {
        var (fake, sandboxes) = Created();
        fake.Containers["gateway-id"].Owner = "v1:other:gateway:web";
        var error = Assert.Throws<WipException>(() => sandboxes.Destroy("agent"));
        Assert.Contains("not owned by wip", error.Message);
        Assert.True(fake.Containers.ContainsKey("gateway-id"));
        Assert.Equal(2, fake.Networks.Count);
    }

    [Fact]
    public void DestroyRefusesANetworkItDoesNotOwn()
    {
        var (fake, sandboxes) = Created();
        fake.Networks[UplinkNet].Owner = "v1:other:uplink:web";
        var error = Assert.Throws<WipException>(() => sandboxes.Destroy("agent"));
        Assert.Contains($"network {UplinkNet} is not owned by wip", error.Message);
        Assert.True(fake.Networks.ContainsKey(UplinkNet));
    }

    [Fact]
    public void ScansRefuseAnEgressNetwork()
    {
        var settings = Settings();
        var error = Assert.Throws<ConfigException>(() => new Wip.Security.ScanEngine(settings, new SandboxLifecycle(settings, (_, _, _) => new(1, "")),
            new NetworkLifecycle(settings, (_, _, _) => new(1, "")), (_, _, _) => new(1, "")).Prepare(Wip.Security.ScanEngine.Select("nuclei"), "agent", new Wip.Security.ScanTarget("http://example.test")));
        Assert.Contains("network web declares egress; a scan requires an internal network", error.Message);
    }

    // --- state file ---------------------------------------------------------------------

    [Theory]
    [InlineData("status=active\npublic=\nupdated=1\n", "active", new string[0])]
    [InlineData("status=blocked\npublic=\nupdated=1764806400", "blocked", new string[0])]
    [InlineData("status=active\npublic=198.51.100.20 192.0.2.30\nupdated=1\n", "active", new[] { "198.51.100.20", "192.0.2.30" })]
    public void TheStateFileParses(string text, string status, string[] addresses)
    {
        var state = Assert.IsType<EgressGateway.GatewayState>(EgressGateway.ParseState(text));
        Assert.Equal(status, state.Status);
        Assert.Equal(addresses, state.Public);
    }

    [Theory]
    [InlineData("")]
    [InlineData("status=open\npublic=\nupdated=1")]
    [InlineData("status=active\nupdated=1")]
    [InlineData("status=active\npublic=\n")]
    [InlineData("status=active\npublic=example.com\nupdated=1")]
    [InlineData("status=active\nstatus=blocked\npublic=\nupdated=1")]
    [InlineData("garbage\nstatus=active\npublic=\nupdated=1")]
    public void AMalformedStateFileIsRejected(string text) => Assert.Null(EgressGateway.ParseState(text));
}
