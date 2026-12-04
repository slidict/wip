using Wip.Configuration;
using Wip.Yaml;

namespace Wip.Tests;

/// <summary>
/// The <c>egress:</c> block of <c>networks[]</c>, asserted at load. Every rule here refuses
/// before a backend exists, so a declaration that cannot be enforced never reaches one.
/// </summary>
public class EgressConfigurationTests
{
    private const string Valid = """
        version: 1
        resource_namespace: test
        networks:
          - name: web
            internal: false
            egress:
              subnet: 10.231.0.0/24
              uplink_subnet: 10.231.1.0/24
              dns: [1.1.1.1, 1.0.0.1]
              deny: [203.0.113.0/24]
              public_address:
                discovery: [https://api.ipify.org]
                interval: 300
        sandboxes:
          - name: agent
            image: fixture:latest
            network: web
        """;

    private static Config Load(string yaml) => new(YamlLoader.LoadText(yaml, allowAliases: false));

    private static string Egress(string block, string sandboxes = "\nsandboxes:\n  - name: agent\n    image: fixture:latest\n    network: web") => $$"""
        version: 1
        resource_namespace: test
        networks:
          - name: web
            internal: false
            egress:
        {{block}}
        """ + sandboxes;

    private static string Block(
        string subnet = "10.231.0.0/24", string uplink = "10.231.1.0/24", string? dns = "[1.1.1.1]", string? deny = null,
        string? publicAddress = "\n          discovery: []") =>
        $"      subnet: {subnet}\n      uplink_subnet: {uplink}" +
        (dns is null ? "" : $"\n      dns: {dns}") +
        (deny is null ? "" : $"\n      deny: {deny}") +
        (publicAddress is null ? "" : $"\n      public_address:{publicAddress}");

    private static ConfigException Rejected(string yaml) => Assert.Throws<ConfigException>(() => Load(yaml));

    [Fact]
    public void AValidDeclarationLoads()
    {
        var network = Load(Valid).SandboxResources.Networks.Single();
        var egress = Assert.IsType<EgressDefinition>(network.Egress);
        Assert.False(network.Internal);
        Assert.Equal("10.231.0.0/24", egress.Subnet.ToString());
        Assert.Equal("10.231.1.0/24", egress.UplinkSubnet.ToString());
        Assert.Equal("10.231.0.1", egress.GatewayAddress);
        Assert.Equal(["1.1.1.1/32", "1.0.0.1/32"], egress.Dns.Select(d => d.ToString()));
        Assert.Equal(["203.0.113.0/24"], egress.Deny.Select(d => d.ToString()));
        Assert.Equal(["https://api.ipify.org"], egress.Discovery);
        Assert.Equal(300, egress.Interval);
        Assert.Equal("web", Load(Valid).SandboxResources.Sandboxes.Single().Network);
    }

    [Fact]
    public void IntervalDefaultsTo300AndDenyToEmpty()
    {
        var egress = Load(Egress(Block(publicAddress: "\n          discovery: [https://a.example]"))).SandboxResources.Networks.Single().Egress!;
        Assert.Equal(300, egress.Interval);
        Assert.Empty(egress.Deny);
    }

    [Fact]
    public void DiscoveryMayBeDisabledExplicitly() =>
        Assert.Empty(Load(Egress(Block())).SandboxResources.Networks.Single().Egress!.Discovery);

    [Fact]
    public void EgressOnAnInternalNetworkIsRejected()
    {
        var error = Rejected(Valid.Replace("internal: false", "internal: true"));
        Assert.Contains("networks.web.egress is not supported on an internal network", error.Message);
    }

    [Fact]
    public void ANonInternalNetworkWithoutEgressIsStillUnreferenceable()
    {
        var error = Rejected("""
            version: 1
            resource_namespace: test
            networks:
              - name: web
                internal: false
            sandboxes:
              - name: agent
                image: fixture:latest
                network: web
            """);
        Assert.Contains("sandboxes.agent references network web, which is not internal", error.Message);
    }

    [Theory]
    [InlineData("10.231.0.0", "subnet")]                // not a CIDR
    [InlineData("10.231.0.1/24", "subnet")]             // host bits
    [InlineData("10.0.0.0/15", "subnet")]               // prefix too short
    [InlineData("10.231.0.0/30", "subnet")]             // prefix too long
    [InlineData("100.64.0.0/24", "subnet")]             // not RFC 1918
    [InlineData("8.8.8.0/24", "subnet")]
    [InlineData("172.32.0.0/24", "subnet")]
    [InlineData("10.231.0.0/24 ", "subnet")]
    [InlineData("010.231.0.0/24", "subnet")]
    public void SubnetsMustBeCanonicalPrivateCidrsBetween16And29(string value, string key)
    {
        var error = Rejected(Egress(Block(subnet: $"'{value}'")));
        Assert.Contains($"networks.web.egress.{key} must be an IPv4 CIDR", error.Message);
        var uplink = Rejected(Egress(Block(uplink: $"'{value}'")));
        Assert.Contains("networks.web.egress.uplink_subnet must be an IPv4 CIDR", uplink.Message);
    }

    [Theory]
    [InlineData("10.0.0.0/16")]
    [InlineData("172.16.5.0/29")]
    [InlineData("192.168.200.0/24")]
    public void PrivateSubnetsWithinBoundsAreAccepted(string value) =>
        Assert.Equal(value, Load(Egress(Block(subnet: value, uplink: "172.31.255.0/24"))).SandboxResources.Networks.Single().Egress!.Subnet.ToString());

    [Fact]
    public void SubnetAndUplinkMustNotOverlap()
    {
        var error = Rejected(Egress(Block(subnet: "10.231.0.0/16", uplink: "10.231.1.0/24")));
        Assert.Contains("networks.web.egress.subnet 10.231.0.0/16 overlaps networks.web.egress.uplink_subnet 10.231.1.0/24", error.Message);
    }

    [Fact]
    public void SubnetsMustNotOverlapAnotherDeclaredNetwork()
    {
        var error = Rejected($$"""
            version: 1
            resource_namespace: test
            networks:
              - name: web
                internal: false
                egress:
            {{Block()}}
              - name: other
                internal: false
                egress:
            {{Block(subnet: "10.231.1.0/28", uplink: "10.232.0.0/24")}}
            """);
        Assert.Contains("networks.other.egress.subnet 10.231.1.0/28 overlaps networks.web.egress.uplink_subnet 10.231.1.0/24", error.Message);
    }

    [Theory]
    [InlineData(null, "dns is required")]
    [InlineData("[]", "dns must be a nonempty sequence")]
    [InlineData("1.1.1.1", "dns must be a nonempty sequence")]
    [InlineData("[1.1.1.0/24]", "dns entries must be IPv4 addresses")]
    [InlineData("[one.one.one.one]", "dns entries must be IPv4 addresses")]
    [InlineData("['::1']", "dns entries must be IPv4 addresses")]
    [InlineData("[1.1.1.1, 1.1.1.1]", "dns repeats")]
    public void DnsMustHoldIpv4Addresses(string? dns, string message) =>
        Assert.Contains($"networks.web.egress.{message}", Rejected(Egress(Block(dns: dns))).Message);

    [Theory]
    [InlineData("203.0.113.0/24", "deny must be a sequence")]
    [InlineData("[203.0.113.1/24]", "deny entries must be IPv4 addresses or CIDRs")]
    [InlineData("[example.com]", "deny entries must be IPv4 addresses or CIDRs")]
    [InlineData("[198.51.100.7, 198.51.100.7]", "deny repeats")]
    public void DenyMustHoldIpv4AddressesOrCidrs(string deny, string message) =>
        Assert.Contains($"networks.web.egress.{message}", Rejected(Egress(Block(deny: deny))).Message);

    [Theory]
    [InlineData("[0.0.0.0/0]")]
    [InlineData("[203.0.113.0/24, 0.0.0.0/0]")]
    public void ADenyEntryOfSlash0IsRejected(string deny)
    {
        var error = Rejected(Egress(Block(deny: deny)));
        Assert.Contains("networks.web.egress.deny must not contain 0.0.0.0/0", error.Message);
    }

    [Fact]
    public void ADenyAddressReadsAsASlash32() =>
        Assert.Equal(["198.51.100.7/32"], Load(Egress(Block(deny: "[198.51.100.7]"))).SandboxResources.Networks.Single().Egress!.Deny.Select(d => d.ToString()));

    [Theory]
    [InlineData("1.1.1.1")]
    [InlineData("1.1.1.0/24")]
    public void DenyCannotCoverAResolver(string entry)
    {
        var error = Rejected(Egress(Block(deny: $"[{entry}]")));
        Assert.Contains($"dns resolver 1.1.1.1 is covered by deny entry {entry}", error.Message);
    }

    [Theory]
    [InlineData(null, "public_address is required")]
    [InlineData(" []", "public_address entries must be mappings")]
    [InlineData("\n          interval: 300", "public_address.discovery is required")]
    [InlineData("\n          discovery: https://a.example", "public_address.discovery must be a sequence")]
    [InlineData("\n          discovery: [http://a.example]", "public_address.discovery entries must be absolute https:// URLs")]
    [InlineData("\n          discovery: ['https://a.example/x y']", "public_address.discovery entries must be absolute https:// URLs")]
    [InlineData("\n          discovery: [a.example]", "public_address.discovery entries must be absolute https:// URLs")]
    [InlineData("\n          discovery: [HTTPS://a.example]", "public_address.discovery entries must be absolute https:// URLs")]
    [InlineData("\n          discovery: [https://a.example, https://a.example]", "public_address.discovery repeats")]
    [InlineData("\n          discovery: []\n          interval: 29", "public_address.interval must be an integer")]
    [InlineData("\n          discovery: []\n          interval: '300'", "public_address.interval must be an integer")]
    [InlineData("\n          discovery: []\n          extra: 1", "public_address entry contains an unsupported key")]
    public void PublicAddressIsRequiredAndChecked(string? publicAddress, string message) =>
        Assert.Contains($"networks.web.egress.{message}", Rejected(Egress(Block(publicAddress: publicAddress))).Message);

    [Fact]
    public void UnknownEgressKeysAreRejected() =>
        Assert.Contains("networks.web.egress entry contains an unsupported key", Rejected(Egress(Block() + "\n      allow: [example.com]")).Message);

    [Theory]
    [InlineData("subnet")]
    [InlineData("uplink_subnet")]
    public void BothSubnetsAreRequired(string key)
    {
        var block = string.Join('\n', Block().Split('\n').Where(line => !line.TrimStart().StartsWith(key + ":", StringComparison.Ordinal)));
        Assert.Contains($"networks.web.egress.{key} is required", Rejected(Egress(block)).Message);
    }

    [Fact]
    public void AnEgressNetworkServesOneSandboxOnly()
    {
        var error = Rejected(Valid + """

              - name: second
                image: fixture:latest
                network: web
            """);
        Assert.Contains("sandboxes.second references egress network web, which sandboxes.agent already uses", error.Message);
    }

    [Fact]
    public void PortsOnAnEgressSandboxAreRejectedByReason()
    {
        var error = Rejected(Valid + "\n    ports: ['8080:80']");
        Assert.Contains("sandboxes.agent.ports is not supported: port publishing is not available on egress network web", error.Message);
    }

    [Theory]
    [InlineData("security:\n      ", "sandboxes.agent.security")]
    [InlineData("resources:\n      ", "sandboxes.agent.resources")]
    [InlineData("", "sandboxes.agent")]
    public void EgressStaysUnsupportedOutsideNetworks(string block, string path)
    {
        var error = Rejected(Valid + $"\n    {block}egress: true");
        Assert.Contains($"{path}.egress is not supported", error.Message);
        Assert.Contains("egress filtering", error.Message);
        // Points at where egress is declared, rather than saying it does not exist.
        Assert.Contains("put egress: on a networks[] entry with internal: false", error.Message);
    }

    [Fact]
    public void TheDeclarationRoundTripsThroughNormalization()
    {
        var mapping = Load(Valid).ToMapping();
        var network = Assert.IsType<OrderedDictionary<string, object?>>(Assert.IsType<List<object?>>(mapping["networks"]).Single());
        var egress = Assert.IsType<OrderedDictionary<string, object?>>(network["egress"]);
        Assert.Equal(["subnet", "uplink_subnet", "dns", "deny", "public_address"], egress.Keys);
        Assert.Equal(new List<object?> { "1.1.1.1", "1.0.0.1" }, egress["dns"]);

        var projected = RubyValue.NewMapping();
        foreach (var key in new[] { "version", "resource_namespace", "networks", "sandboxes" }) projected[key] = mapping[key];
        var restored = Load(YamlWriter.Dump(projected)).SandboxResources.Networks.Single().Egress!;
        var original = Load(Valid).SandboxResources.Networks.Single().Egress!;
        Assert.Equal(original.Subnet, restored.Subnet);
        Assert.Equal(original.UplinkSubnet, restored.UplinkSubnet);
        Assert.Equal(original.Dns, restored.Dns);
        Assert.Equal(original.Deny, restored.Deny);
        Assert.Equal(original.Discovery, restored.Discovery);
        Assert.Equal(original.Interval, restored.Interval);
    }

    /// <summary>
    /// The normalized output of a configuration without <c>egress</c>, byte for byte as it was
    /// before the block existed.
    /// </summary>
    [Fact]
    public void ConfigurationsWithoutEgressNormalizeByteForByte()
    {
        var mapping = Load("""
            version: 1
            resource_namespace: test
            networks:
              - name: scan
                internal: true
              - name: spare
                internal: false
            sandboxes:
              - name: scanner
                image: fixture:latest
                network: scan
            """).ToMapping();
        var projected = RubyValue.NewMapping();
        foreach (var key in new[] { "resource_namespace", "volumes", "networks", "sandboxes" }) projected[key] = mapping[key];
        Assert.Equal("""
            ---
            resource_namespace: test
            volumes: []
            networks:
            - name: scan
              internal: true
            - name: spare
              internal: false
            sandboxes:
            - name: scanner
              image: fixture:latest
              volumes: []
              network: scan

            """.ReplaceLineEndings("\n"), YamlWriter.Dump(projected).ReplaceLineEndings("\n"));
    }
}
