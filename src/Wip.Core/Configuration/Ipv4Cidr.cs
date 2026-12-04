using System.Globalization;
using System.Text.RegularExpressions;

namespace Wip.Configuration;

/// <summary>
/// An IPv4 network in canonical form: the address has no host bits set. A bare address reads
/// as a /32. Written the way <c>iptables-save</c> prints a source or destination, so a
/// rendered rule and a dumped one compare as text.
/// </summary>
public readonly partial record struct Ipv4Cidr(uint Network, int Prefix)
{
    public uint Mask => Prefix == 0 ? 0u : uint.MaxValue << (32 - Prefix);
    public uint Last => Network | ~Mask;

    /// <summary>The first usable host address, which an egress network gives its gateway.</summary>
    public uint FirstHost => Network + 1;

    public bool Contains(uint address) => (address & Mask) == Network;
    public bool Contains(Ipv4Cidr other) => other.Prefix >= Prefix && Contains(other.Network);
    public bool Overlaps(Ipv4Cidr other) => Contains(other.Network) || other.Contains(Network);

    public override string ToString() => $"{FormatAddress(Network)}/{Prefix.ToString(CultureInfo.InvariantCulture)}";

    /// <summary>
    /// Parses <c>a.b.c.d</c> or <c>a.b.c.d/n</c>. Null for anything else, including a network
    /// with host bits set: <c>iptables</c> would silently mask it, and the declared value would
    /// then no longer be what is enforced.
    /// </summary>
    public static Ipv4Cidr? Parse(string? text, bool allowPrefix = true)
    {
        if (text is null) return null;
        var match = Pattern().Match(text);
        if (!match.Success) return null;
        if (ParseAddress(match.Groups[1].Value) is not { } address) return null;
        var prefix = 32;
        if (match.Groups[2].Success)
        {
            if (!allowPrefix) return null;
            prefix = int.Parse(match.Groups[2].Value, CultureInfo.InvariantCulture);
            if (prefix > 32) return null;
        }
        var cidr = new Ipv4Cidr(address, prefix);
        return (address & cidr.Mask) == address ? cidr : null;
    }

    /// <summary>Dotted quad without leading zeros, which some parsers read as octal.</summary>
    public static uint? ParseAddress(string text)
    {
        var parts = text.Split('.');
        if (parts.Length != 4) return null;
        uint value = 0;
        foreach (var part in parts)
        {
            if (part.Length is 0 or > 3 || !part.All(char.IsAsciiDigit) || (part.Length > 1 && part[0] == '0')) return null;
            var octet = uint.Parse(part, CultureInfo.InvariantCulture);
            if (octet > 255) return null;
            value = (value << 8) | octet;
        }
        return value;
    }

    public static string FormatAddress(uint address) =>
        string.Join('.', new[] { address >> 24, (address >> 16) & 255, (address >> 8) & 255, address & 255 }
            .Select(o => o.ToString(CultureInfo.InvariantCulture)));

    /// <summary>The network an address and prefix length belong to, host bits cleared.</summary>
    public static Ipv4Cidr Containing(uint address, int prefix)
    {
        var mask = prefix == 0 ? 0u : uint.MaxValue << (32 - prefix);
        return new(address & mask, prefix);
    }

    [GeneratedRegex(@"^([0-9.]{7,15})(?:/([0-9]{1,2}))?\z", RegexOptions.CultureInvariant)]
    private static partial Regex Pattern();
}
