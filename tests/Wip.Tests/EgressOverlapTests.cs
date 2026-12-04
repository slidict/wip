using System.Text.Json;
using Wip.Configuration;
using Wip.Execution;

namespace Wip.Tests;

/// <summary>
/// The overlap check that runs before an egress network is created. A hit and an unreadable
/// source both refuse; only a confirmed miss lets creation go ahead.
/// </summary>
public class EgressOverlapTests
{
    private static readonly EgressDefinition Egress = new(
        Ipv4Cidr.Parse("10.231.0.0/24")!.Value, Ipv4Cidr.Parse("10.231.1.0/24")!.Value,
        [Ipv4Cidr.Parse("1.1.1.1")!.Value], [], [], 300);

    private static readonly Dictionary<string, string> Own = new()
    {
        ["wip-n-web"] = "v1:test:network:web",
        ["wip-n-uplink"] = "v1:test:uplink:web",
    };

    internal sealed class Sources : ISubnetSources
    {
        public List<BackendSubnet> Backend = [];
        public List<HostSubnet> Host = [];
        public bool BackendUnreadable;
        public bool HostUnreadable;

        public IReadOnlyList<BackendSubnet> BackendSubnets() =>
            BackendUnreadable ? throw new WipException("Egress subnets cannot be checked for overlap: the network probe failed (exit 1); nothing was created") : Backend;

        public IReadOnlyList<HostSubnet> HostSubnets() =>
            HostUnreadable ? throw new WipException("Egress subnets cannot be checked for overlap: the host interfaces could not be read; nothing was created") : Host;
    }

    private static Ipv4Cidr Cidr(string text) => Ipv4Cidr.Parse(text)!.Value;

    [Fact]
    public void NoOverlapPasses()
    {
        var sources = new Sources
        {
            Backend = [new("bridge", null, Cidr("172.17.0.0/16")), new("wip-n-other", "v1:test:network:other", Cidr("10.232.0.0/24"))],
            Host = [new("eth0", Cidr("172.27.64.0/20")), new("lo", Cidr("127.0.0.0/8"))],
        };
        EgressOverlap.Check("web", Egress, Own, sources);
    }

    [Fact]
    public void AWslcNetworkOverlapRefusesNamingIt()
    {
        var sources = new Sources { Backend = [new("someone-else", null, Cidr("10.231.0.128/25"))] };
        var error = Assert.Throws<WipException>(() => EgressOverlap.Check("web", Egress, Own, sources));
        Assert.Contains("egress.subnet 10.231.0.0/24 overlaps WSLC network someone-else (10.231.0.128/25)", error.Message);
    }

    [Fact]
    public void AHostInterfaceOverlapRefusesNamingIt()
    {
        var sources = new Sources { Host = [new("vEthernet (WSL)", Cidr("10.231.0.0/16"))] };
        var error = Assert.Throws<WipException>(() => EgressOverlap.Check("web", Egress, Own, sources));
        Assert.Contains("egress.subnet 10.231.0.0/24 overlaps host interface vEthernet (WSL) (10.231.0.0/16)", error.Message);
    }

    [Fact]
    public void TheUplinkIsCheckedToo()
    {
        var sources = new Sources { Host = [new("eth1", Cidr("10.231.1.0/28"))] };
        var error = Assert.Throws<WipException>(() => EgressOverlap.Check("web", Egress, Own, sources));
        Assert.Contains("egress.uplink_subnet 10.231.1.0/24 overlaps host interface eth1", error.Message);
    }

    [Fact]
    public void ThisNetworksOwnTwoNetworksAreSkipped()
    {
        var sources = new Sources
        {
            Backend = [new("wip-n-web", Own["wip-n-web"], Cidr("10.231.0.0/24")), new("wip-n-uplink", Own["wip-n-uplink"], Cidr("10.231.1.0/24"))],
        };
        EgressOverlap.Check("web", Egress, Own, sources);
    }

    [Theory]
    [InlineData("wip-n-web", "v1:other:network:web")]
    [InlineData("another-network", "v1:test:network:web")]
    public void ExcludingANetworkRequiresItsNameAndOwner(string name, string owner)
    {
        var sources = new Sources { Backend = [new(name, owner, Cidr("10.231.0.0/24"))] };
        Assert.Throws<WipException>(() => EgressOverlap.Check("web", Egress, Own, sources));
    }

    [Theory]
    [InlineData(true, false)]
    [InlineData(false, true)]
    public void AnUnreadableSourceRefuses(bool backend, bool host)
    {
        var sources = new Sources { BackendUnreadable = backend, HostUnreadable = host };
        var error = Assert.Throws<WipException>(() => EgressOverlap.Check("web", Egress, Own, sources));
        Assert.Contains("Network web: Egress subnets cannot be checked for overlap", error.Message);
    }

    [Fact]
    public void BackendSubnetsAreReadFromIpam()
    {
        var calls = new List<string[]>();
        SandboxBackend backend = (argv, _, _) =>
        {
            calls.Add(argv.ToArray());
            return argv switch
            {
                ["network", "list", ..] => new(0, "{\"Name\":\"bridge\"}\n{\"Name\":\"wip-n-web\"}"),
                ["network", "inspect", ..] => new(0, JsonSerializer.Serialize(new object[]
                {
                    new { Name = "bridge", IPAM = new { Config = new object[] { new { Subnet = "172.17.0.0/16", Gateway = "172.17.0.1" }, new { Subnet = "fd00::/64" } } } },
                    new { Name = "wip-n-web", Labels = new Dictionary<string, string> { [NetworkLifecycle.OwnerLabel] = Own["wip-n-web"] }, IPAM = new { Config = new[] { new { Subnet = "10.231.0.0/24" } } } },
                })),
                _ => new(1, ""),
            };
        };
        var subnets = new SystemSubnetSources(backend).BackendSubnets();
        Assert.Equal(
            [new BackendSubnet("bridge", null, Cidr("172.17.0.0/16")), new BackendSubnet("wip-n-web", Own["wip-n-web"], Cidr("10.231.0.0/24"))],
            subnets);
        Assert.Equal(["network", "inspect", "--format", "json", "bridge", "wip-n-web"], calls[1]);
    }

    [Theory]
    [InlineData("{\"Name\":\"bridge\"}")]
    [InlineData("{\"Name\":\"bridge\",\"IPAM\":{\"Config\":[{\"Gateway\":\"172.17.0.1\"}]}}")]
    [InlineData("{\"Name\":\"bridge\",\"IPAM\":{\"Config\":[{\"Subnet\":\"172.17.0.0\"}]}}")]
    public void AnUnreadableIpamRefuses(string record)
    {
        SandboxBackend backend = (argv, _, _) => argv switch
        {
            ["network", "list", ..] => new(0, "[{\"Name\":\"bridge\"}]"),
            ["network", "inspect", ..] => new(0, "[" + record + "]"),
            _ => new(1, ""),
        };
        Assert.Throws<WipException>(() => new SystemSubnetSources(backend).BackendSubnets());
    }

    [Fact]
    public void AFailedProbeRefuses()
    {
        SandboxBackend backend = (_, _, _) => new(1, "");
        var error = Assert.Throws<WipException>(() => new SystemSubnetSources(backend).BackendSubnets());
        Assert.Contains("cannot be checked for overlap", error.Message);
    }

    [Fact]
    public void HostSubnetsAreReadable() =>
        Assert.All(new SystemSubnetSources((_, _, _) => new(1, "")).HostSubnets(), subnet => Assert.InRange(subnet.Subnet.Prefix, 0, 32));
}
