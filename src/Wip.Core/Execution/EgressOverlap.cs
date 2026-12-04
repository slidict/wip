using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text.Json;
using Wip.Configuration;
using static Wip.Execution.ResourceJson;

namespace Wip.Execution;

/// <summary>One IPv4 subnet of an existing WSLC network, with the owner label it carries.</summary>
public sealed record BackendSubnet(string Network, string? Owner, Ipv4Cidr Subnet);

/// <summary>One IPv4 subnet of a host interface: its address and prefix length.</summary>
public sealed record HostSubnet(string Interface, Ipv4Cidr Subnet);

/// <summary>
/// Where the subnets an egress network must not overlap come from. Either method throws when
/// its source cannot be read; an unknown answer never reads as "no overlap".
/// </summary>
public interface ISubnetSources
{
    IReadOnlyList<BackendSubnet> BackendSubnets();
    IReadOnlyList<HostSubnet> HostSubnets();
}

/// <summary>The real sources: WSLC's network IPAM and the host's IPv4 interfaces.</summary>
public sealed class SystemSubnetSources(SandboxBackend backend) : ISubnetSources
{
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(10);

    public IReadOnlyList<BackendSubnet> BackendSubnets()
    {
        var listed = Probe(["network", "list", "--format", "json"]);
        var names = new List<string>();
        foreach (var row in Records(listed, allowEmpty: true))
        {
            var name = Text(row, "Name");
            if (string.IsNullOrWhiteSpace(name) || name.StartsWith('-') || name.Any(char.IsControl))
                throw Unreadable("the network list returned an invalid name");
            names.Add(name);
        }
        var result = new List<BackendSubnet>();
        foreach (var batch in names.Chunk(100))
        {
            var records = Records(Probe(["network", "inspect", "--format", "json", .. batch]));
            if (records.Count != batch.Length) throw Unreadable("the network inspection was incomplete");
            foreach (var record in records)
            {
                var name = Text(record, "Name") ?? throw Unreadable("a network has no name");
                string? owner = record.TryGetProperty("Labels", out var labels) && labels.ValueKind == JsonValueKind.Object
                    ? Text(labels, NetworkLifecycle.OwnerLabel) : null;
                foreach (var subnet in Subnets(record, name)) result.Add(new(name, owner, subnet));
            }
        }
        return result;
    }

    /// <summary>The IPv4 subnets in <c>IPAM.Config</c>. IPv6 entries are skipped; anything else unreadable throws.</summary>
    internal static IEnumerable<Ipv4Cidr> Subnets(JsonElement record, string name)
    {
        if (!record.TryGetProperty("IPAM", out var ipam) || ipam.ValueKind != JsonValueKind.Object) throw Unreadable($"network {name} has no IPAM block");
        if (!ipam.TryGetProperty("Config", out var config) || config.ValueKind is JsonValueKind.Null) yield break;
        if (config.ValueKind != JsonValueKind.Array) throw Unreadable($"network {name} has an unreadable IPAM.Config");
        foreach (var entry in config.EnumerateArray())
        {
            var text = entry.ValueKind == JsonValueKind.Object ? Text(entry, "Subnet") : null;
            if (text is null) throw Unreadable($"network {name} has an IPAM entry without a subnet");
            if (text.Contains(':')) continue;
            var slash = text.IndexOf('/');
            if (slash < 0 || Ipv4Cidr.ParseAddress(text[..slash]) is not { } address ||
                !int.TryParse(text[(slash + 1)..], System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var prefix) || prefix > 32)
                throw Unreadable($"network {name} has an unreadable subnet {text}");
            yield return Ipv4Cidr.Containing(address, prefix);
        }
    }

    public IReadOnlyList<HostSubnet> HostSubnets()
    {
        try
        {
            var result = new List<HostSubnet>();
            foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
            {
                foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
                {
                    if (unicast.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    var bytes = unicast.Address.GetAddressBytes();
                    var address = (uint)bytes[0] << 24 | (uint)bytes[1] << 16 | (uint)bytes[2] << 8 | bytes[3];
                    result.Add(new(adapter.Name, Ipv4Cidr.Containing(address, unicast.PrefixLength)));
                }
            }
            return result;
        }
        catch (Exception exception) when (exception is NetworkInformationException or PlatformNotSupportedException or InvalidOperationException)
        {
            throw Unreadable($"the host interfaces could not be read ({exception.Message})");
        }
    }

    private string Probe(IReadOnlyList<string> arguments)
    {
        var result = backend(arguments, ProbeTimeout, SandboxConsoleMode.Capture);
        if (result.Code != 0) throw Unreadable($"the network probe failed (exit {result.Code})");
        return result.Output;
    }

    private static WipException Unreadable(string reason) => new($"Egress subnets cannot be checked for overlap: {reason}; nothing was created");
}

/// <summary>Checks declared egress subnets before creation or reuse.</summary>
public static class EgressOverlap
{
    /// <param name="ownNetworks">Backend names and owner labels of the two WSLC networks to skip.</param>
    public static void Check(string network, EgressDefinition egress, IReadOnlyDictionary<string, string> ownNetworks, ISubnetSources sources)
    {
        IReadOnlyList<BackendSubnet> backendSubnets;
        IReadOnlyList<HostSubnet> hostSubnets;
        try
        {
            backendSubnets = sources.BackendSubnets();
            hostSubnets = sources.HostSubnets();
        }
        catch (WipException exception)
        {
            throw new WipException($"Network {network}: {exception.Message}", exception);
        }
        foreach (var (key, declared) in new[] { ("subnet", egress.Subnet), ("uplink_subnet", egress.UplinkSubnet) })
        {
            foreach (var existing in backendSubnets)
            {
                if (ownNetworks.TryGetValue(existing.Network, out var owner) && existing.Owner == owner) continue;
                if (declared.Overlaps(existing.Subnet))
                    throw new WipException($"Network {network}: egress.{key} {declared} overlaps WSLC network {existing.Network} ({existing.Subnet}); nothing was created");
            }
            foreach (var host in hostSubnets)
            {
                if (declared.Overlaps(host.Subnet))
                    throw new WipException($"Network {network}: egress.{key} {declared} overlaps host interface {host.Interface} ({host.Subnet}); nothing was created");
            }
        }
    }
}
