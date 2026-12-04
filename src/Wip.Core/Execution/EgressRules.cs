using System.Text;
using Wip.Configuration;

namespace Wip.Execution;

/// <summary>
/// The gateway's <c>filter</c> table, rendered in <c>iptables-save</c> canonical form so the
/// table the gateway holds can be compared with it as text. Pure: the same declaration and
/// public addresses always give the same bytes.
/// </summary>
/// <remarks>
/// Canonical form puts options in the order <c>-s -d -i -o -p -m … -j</c>, and prints every
/// address with its prefix length. Rejections use <c>icmp-admin-prohibited</c>.
/// </remarks>
public static class EgressRules
{
    public const string InboundInterface = "wipin";
    public const string OutboundInterface = "wipout";
    public const string PublicChain = "WIP-PUBLIC";
    private const string Reject = "-j REJECT --reject-with icmp-admin-prohibited";

    /// <summary>
    /// Private, link-local, shared, loopback, documentation, benchmark, multicast and reserved
    /// ranges, in the order they are rejected.
    /// </summary>
    public static readonly IReadOnlyList<string> ReservedRanges =
    [
        "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
        "192.0.0.0/24", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
        "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
    ];

    /// <summary>
    /// The table with <c>WIP-PUBLIC</c> as the gateway starts it: one blanket reject while
    /// discovery is enabled and has not succeeded, empty when discovery is disabled.
    /// </summary>
    public static string Render(EgressDefinition egress) =>
        Render(egress, egress.Discovery.Count == 0 ? [] : null);

    /// <param name="publicAddresses">
    /// The discovered addresses to reject, in order, or null for the blanket reject.
    /// </param>
    public static string Render(EgressDefinition egress, IReadOnlyList<string>? publicAddresses)
    {
        var subnet = egress.Subnet.ToString();
        var text = new StringBuilder();
        void Line(string line) => text.Append(line).Append('\n');

        Line("*filter");
        Line(":INPUT DROP [0:0]");
        Line(":FORWARD DROP [0:0]");
        Line(":OUTPUT ACCEPT [0:0]");
        Line($":{PublicChain} - [0:0]");
        Line("-A INPUT -i lo -j ACCEPT");
        Line($"-A INPUT -i {OutboundInterface} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT");
        Line($"-A FORWARD -d {subnet} -i {OutboundInterface} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT");
        Line($"-A FORWARD -i {InboundInterface} -j {PublicChain}");
        foreach (var resolver in egress.Dns)
        {
            Line($"-A FORWARD -d {resolver} -i {InboundInterface} -p udp -m udp --dport 53 -j ACCEPT");
            Line($"-A FORWARD -d {resolver} -i {InboundInterface} -p tcp -m tcp --dport 53 -j ACCEPT");
        }
        Line($"-A FORWARD -i {InboundInterface} -p udp -m udp --dport 53 {Reject}");
        Line($"-A FORWARD -i {InboundInterface} -p tcp -m tcp --dport 53 {Reject}");
        foreach (var range in ReservedRanges) Line($"-A FORWARD -d {range} -i {InboundInterface} {Reject}");
        foreach (var range in egress.Deny) Line($"-A FORWARD -d {range} -i {InboundInterface} {Reject}");
        Line($"-A FORWARD -s {subnet} -i {InboundInterface} -o {OutboundInterface} -j ACCEPT");
        if (publicAddresses is null) Line($"-A {PublicChain} {Reject}");
        else foreach (var address in publicAddresses) Line($"-A {PublicChain} -d {address}/32 {Reject}");
        Line("COMMIT");
        return text.ToString();
    }

    /// <summary>
    /// A dump reduced to what is compared: no <c>#</c> comment lines, no blank lines, and no
    /// packet and byte counters on chain lines.
    /// </summary>
    public static string Normalize(string dump)
    {
        var text = new StringBuilder();
        foreach (var raw in dump.Replace("\r\n", "\n").Split('\n'))
        {
            var line = raw.TrimEnd();
            if (line.Length == 0 || line.StartsWith('#')) continue;
            if (line.StartsWith(':') && line.EndsWith(']') && line.LastIndexOf(" [", StringComparison.Ordinal) is var counters and > 0)
                line = line[..counters];
            text.Append(line).Append('\n');
        }
        return text.ToString();
    }
}
