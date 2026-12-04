using Wip.Configuration;
using Wip.Execution;
using Wip.Yaml;

namespace Wip.Tests;

/// <summary>
/// Golden tests for the gateway's <c>filter</c> table. The text is compared with
/// <c>iptables-save</c> output verbatim, so a change in option order or spelling is a change in
/// what the gateway is checked against, and must show up here.
/// </summary>
public class EgressRulesTests
{
    private static EgressDefinition Egress(string discovery = "[https://api.ipify.org]", string deny = "[203.0.113.0/24, 198.51.100.7]") =>
        new Config(YamlLoader.LoadText($"""
            version: 1
            resource_namespace: test
            networks:
              - name: web
                internal: false
                egress:
                  subnet: 10.231.0.0/24
                  uplink_subnet: 10.231.1.0/24
                  dns: [1.1.1.1, 1.0.0.1]
                  deny: {deny}
                  public_address:
                    discovery: {discovery}
            """, allowAliases: false)).SandboxResources.Networks.Single().Egress!;

    private const string Head = """
        *filter
        :INPUT DROP [0:0]
        :FORWARD DROP [0:0]
        :OUTPUT ACCEPT [0:0]
        :WIP-PUBLIC - [0:0]
        -A INPUT -i lo -j ACCEPT
        -A INPUT -i wipout -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        -A FORWARD -d 10.231.0.0/24 -i wipout -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
        -A FORWARD -i wipin -j WIP-PUBLIC
        -A FORWARD -d 1.1.1.1/32 -i wipin -p udp -m udp --dport 53 -j ACCEPT
        -A FORWARD -d 1.1.1.1/32 -i wipin -p tcp -m tcp --dport 53 -j ACCEPT
        -A FORWARD -d 1.0.0.1/32 -i wipin -p udp -m udp --dport 53 -j ACCEPT
        -A FORWARD -d 1.0.0.1/32 -i wipin -p tcp -m tcp --dport 53 -j ACCEPT
        -A FORWARD -i wipin -p udp -m udp --dport 53 -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -i wipin -p tcp -m tcp --dport 53 -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 0.0.0.0/8 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 10.0.0.0/8 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 100.64.0.0/10 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 127.0.0.0/8 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 169.254.0.0/16 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 172.16.0.0/12 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 192.0.0.0/24 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 192.0.2.0/24 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 192.168.0.0/16 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 198.18.0.0/15 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 198.51.100.0/24 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 203.0.113.0/24 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 224.0.0.0/4 -i wipin -j REJECT --reject-with icmp-admin-prohibited
        -A FORWARD -d 240.0.0.0/4 -i wipin -j REJECT --reject-with icmp-admin-prohibited

        """;

    private const string Tail = """
        -A FORWARD -s 10.231.0.0/24 -i wipin -o wipout -j ACCEPT

        """;

    private static string Golden(string body) => body.ReplaceLineEndings("\n");

    [Fact]
    public void DiscoveryEnabledStartsWithTheBlanketReject()
    {
        Assert.Equal(Golden(Head + """
            -A FORWARD -d 203.0.113.0/24 -i wipin -j REJECT --reject-with icmp-admin-prohibited
            -A FORWARD -d 198.51.100.7/32 -i wipin -j REJECT --reject-with icmp-admin-prohibited

            """ + Tail + """
            -A WIP-PUBLIC -j REJECT --reject-with icmp-admin-prohibited
            COMMIT

            """), EgressRules.Render(Egress()));
    }

    [Fact]
    public void DiscoveryDisabledLeavesWipPublicEmpty()
    {
        Assert.Equal(Golden(Head + Tail + """
            COMMIT

            """), EgressRules.Render(Egress(discovery: "[]", deny: "[]")));
    }

    [Fact]
    public void DiscoveredAddressesAreRejectedOnePerRuleInOrder()
    {
        Assert.Equal(Golden(Head + Tail + """
            -A WIP-PUBLIC -d 198.51.100.20/32 -j REJECT --reject-with icmp-admin-prohibited
            -A WIP-PUBLIC -d 192.0.2.30/32 -j REJECT --reject-with icmp-admin-prohibited
            COMMIT

            """), EgressRules.Render(Egress(deny: "[]"), ["198.51.100.20", "192.0.2.30"]));
    }

    [Fact]
    public void ReservedRangesAreTheDocumentedList() =>
        Assert.Equal(
            ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24",
             "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4"],
            EgressRules.ReservedRanges);

    [Fact]
    public void NormalizeDropsCommentsBlankLinesAndCounters()
    {
        var dump = "# Generated by iptables-save v1.8.11 on Thu Dec  3 00:00:00 2026\r\n*filter\r\n:INPUT DROP [12:3456]\r\n:WIP-PUBLIC - [0:0]\r\n\r\n-A INPUT -i lo -j ACCEPT\r\nCOMMIT\r\n# Completed on Thu Dec  3 00:00:00 2026\r\n";
        Assert.Equal("*filter\n:INPUT DROP\n:WIP-PUBLIC -\n-A INPUT -i lo -j ACCEPT\nCOMMIT\n", EgressRules.Normalize(dump));
    }

    [Fact]
    public void ARenderAndItsDumpNormalizeEqually()
    {
        var rendered = EgressRules.Render(Egress());
        var dumped = "# Generated\n" + rendered.Replace("[0:0]", "[7:420]") + "# Completed\n";
        Assert.Equal(EgressRules.Normalize(rendered), EgressRules.Normalize(dumped));
    }
}
