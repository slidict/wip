using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Wip.Configuration;
using static Wip.Execution.ResourceJson;

namespace Wip.Execution;

public sealed record NetworkStatus(string Name, string BackendName, bool Exists, bool Internal);

public interface INetworkLifecycle
{
    NetworkStatus Status(string name);
    int Create(string name);
    int Destroy(string name);

    /// <summary>
    /// The backend name of an existing network that has been confirmed owned and internal.
    /// Throws rather than returning anything a caller could treat as "good enough": the
    /// return value is the only thing that attaches a sandbox to a boundary.
    /// </summary>
    string VerifiedBackendName(string name);

    /// <summary>
    /// Stops what keeps the network's boundary running, which only an egress network has: its
    /// gateway. A no-op for every other network.
    /// </summary>
    int Stop(string name) => 0;
}

/// <summary>
/// The outer, container-immutable network boundary a security scan runs behind. WSLC's
/// <c>--internal</c> is the whole mechanism: it denies egress at the network, not inside the
/// container, so nothing the scanned app or the scanner does can widen it.
/// </summary>
/// <remarks>
/// Deliberately not generation-named the way <see cref="VolumeLifecycle"/> is. A network
/// holds no data, so a removed one has nothing a later create could inherit, and a stable
/// name is what lets <see cref="Status"/> be a pure lookup after an abnormal exit.
/// </remarks>
/// <para>
/// An egress network (<c>egress:</c> declared) is the exception to <c>--internal</c>: a bridge
/// that holds no address, an uplink network, and a gateway container between them that
/// forwards only what its rules allow. Status, Create, Destroy and VerifiedBackendName handle
/// all three, so a caller attaches a sandbox to it exactly as to an internal network.
/// </para>
public sealed class NetworkLifecycle(SandboxSettings settings, SandboxBackend backend, EgressOptions? egressOptions = null) : INetworkLifecycle
{
    private const string InhibitIpv4 = "com.docker.network.bridge.inhibit_ipv4";
    private const string EnableMasquerade = "com.docker.network.bridge.enable_ip_masquerade";

    public const string OwnerLabel = "io.slidict.wip.owner";
    internal const string CreateAttemptLabel = "io.slidict.wip.network-create";
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan MutationTimeout = TimeSpan.FromMinutes(2);

    public static string BackendName(string resourceNamespace, string name) =>
        "wip-n-" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"{resourceNamespace}:network:{name}")))[..40].ToLowerInvariant();

    private NetworkDefinition Definition(string name) => settings.Networks.SingleOrDefault(n => n.Name == name)
        ?? throw new ConfigException($"Unknown network: {name}");

    private string Identity(string name) => $"v1:{settings.ResourceNamespace}:network:{name}";

    public NetworkStatus Status(string name)
    {
        Definition(name);
        var backendName = BackendName(settings.ResourceNamespace!, name);
        if (!Exists(name, backendName)) return new(name, backendName, false, false);
        // The listing renders Internal as a string. Use the inspected boolean.
        var inspected = InspectRecord(name, backendName);
        return new(name, backendName, true, inspected is { } record && Flag(record, "Internal", true));
    }

    public int Create(string name)
    {
        var definition = Definition(name);
        if (BeginEgressCreate(name) is { } attempt)
        {
            try { return attempt.Create(); }
            catch (Exception exception)
            {
                if (attempt.Rollback(sandboxAbsent: true) is { } notes)
                    throw new WipException(exception.Message + "; " + notes, exception);
                throw;
            }
        }
        // There is no non-internal path on purpose: a sandbox cannot reference a network that
        // is not internal (SandboxSettings rejects it), so reaching here with one means the
        // caller bypassed the declaration rather than that a looser mode was requested.
        if (!definition.Internal) throw Failure(name, "only internal networks can be created; declare networks." + name + ".internal: true");
        var backendName = BackendName(settings.ResourceNamespace!, name);
        if (Exists(name, backendName))
        {
            // Not removed and recreated: a network someone else owns, or one whose boundary
            // is not what was declared, is a condition to report, never one to repair.
            if (Inspect(name, backendName) is null) throw Failure(name, "an existing network with this name is not owned by wip or not internal; refusing to adopt, recreate or delete it");
            return 0;
        }
        var created = backend(
            ["network", "create", "--internal", "--label", $"{OwnerLabel}={Identity(name)}", backendName],
            MutationTimeout,
            SandboxConsoleMode.Stream);
        // A failed create can still have left a network behind. It is kept for an
        // ownership-checked look, exactly as a failed volume create is.
        if (created.Code != 0) return created.Code;
        if (!Exists(name, backendName) || Inspect(name, backendName) is null)
            throw Failure(name, "creation did not produce an owned internal network; no container was started");
        return 0;
    }

    public int Destroy(string name)
    {
        if (Definition(name).Egress is not null) return DestroyEgress(name);
        var backendName = BackendName(settings.ResourceNamespace!, name);
        if (!Exists(name, backendName)) return 0;
        // Removing a network wip does not own, or one whose boundary does not match the
        // declaration, would be destroying someone else's resource on a name collision.
        if (Inspect(name, backendName) is null) throw Failure(name, "an existing network with this name is not owned by wip or not internal; refusing to delete it");
        // Several sandboxes can share one declared network -- a scanner and its target do --
        // so the first of them being destroyed must leave the boundary standing for the rest.
        // Removal is what the last one does, which is why this is a no-op and not an error.
        if (Attachments(name, backendName) != 0) return 0;
        // WSLC rejects a network that still has attachments. Never force or prune.
        var removed = backend(["network", "remove", backendName], MutationTimeout, SandboxConsoleMode.Stream);
        if (removed.Code != 0) return removed.Code;
        if (Status(name).Exists) throw Failure(name, "network still exists after removal; no further deletion attempted");
        return 0;
    }

    public string VerifiedBackendName(string name)
    {
        var backendName = BackendName(settings.ResourceNamespace!, name);
        if (Definition(name).Egress is not null)
        {
            var uplinkName = EgressGateway.UplinkName(settings.ResourceNamespace!, name);
            if (Inspect(name, backendName) is null || InspectUplink(name) is null)
                throw Failure(name, "the egress networks do not exist, are not owned by wip, or do not match the declaration; egress is unverified so no container was started");
            Gateway(name).Verify(backendName, uplinkName);
            return backendName;
        }
        if (Inspect(name, backendName) is null)
            throw Failure(name, "the declared network does not exist, is not owned by wip, or is not internal; isolation is unverified so no container was started");
        return backendName;
    }

    public int Stop(string name) => Definition(name).Egress is null ? 0 : Gateway(name).Stop();

    private EgressGateway Gateway(string name) =>
        new(backend, settings.ResourceNamespace!, name, Definition(name).Egress!, Options);

    private EgressOptions Options => egressOptions ?? EgressOptions.FromEnvironment(System.Environment.GetEnvironmentVariable);

    internal EgressCreateAttempt? BeginEgressCreate(string name) =>
        Definition(name).Egress is { } egress ? new(this, name, egress) : null;

    /// <summary>Tracks which egress resources one create invocation may roll back.</summary>
    internal sealed class EgressCreateAttempt
    {
        private readonly NetworkLifecycle lifecycle;
        private readonly string name;
        private readonly EgressDefinition egress;
        private readonly List<NetworkCreation> created = [];
        private readonly EgressGateway.GatewayChanges gatewayChanges = new();

        internal EgressCreateAttempt(NetworkLifecycle lifecycle, string name, EgressDefinition egress)
        {
            this.lifecycle = lifecycle;
            this.name = name;
            this.egress = egress;
        }

        public int Create()
        {
            lifecycle.CreateEgress(name, egress, created, gatewayChanges);
            return 0;
        }

        public string VerifiedBackendName()
        {
            try { return lifecycle.VerifiedBackendName(name); }
            catch (Exception)
            {
                gatewayChanges.VerificationFailed = true;
                throw;
            }
        }

        public string? Rollback(bool sandboxAbsent)
        {
            var gatewayNote = lifecycle.Gateway(name).Rollback(gatewayChanges, sandboxAbsent);
            var networkNotes = sandboxAbsent ? lifecycle.RemoveCreated(name, created) : [];
            if (gatewayNote is not null) networkNotes.Insert(0, gatewayNote);
            return networkNotes.Count == 0 ? null : string.Join("; ", networkNotes);
        }
    }

    private sealed record NetworkCreation(string Name, string Owner, string Attempt)
    {
        public string? Id { get; set; }
    }

    /// <summary>Check overlap, verify both networks, then ensure the gateway.</summary>
    private void CreateEgress(
        string name, EgressDefinition egress, List<NetworkCreation> created, EgressGateway.GatewayChanges gatewayChanges)
    {
        // Resolved first, so an invalid override is a configuration error before anything exists.
        EgressGateway.ResolveImage(Options.ImageOverride);
        var backendName = BackendName(settings.ResourceNamespace!, name);
        var uplinkName = EgressGateway.UplinkName(settings.ResourceNamespace!, name);
        var uplinkIdentity = EgressGateway.UplinkIdentity(settings.ResourceNamespace!, name);
        bool sandboxExists;
        bool uplinkExists;
        var sandboxIdentity = Identity(name);
        try
        {
            sandboxExists = Exists(name, backendName);
            uplinkExists = Exists(name, uplinkName);
            if (sandboxExists && Inspect(name, backendName) is null)
                throw Failure(name, "an existing network with this name is not owned by wip or does not match the declared egress network; refusing to adopt, recreate or delete it");
            if (uplinkExists && InspectUplink(name) is null)
                throw Failure(name, "an existing uplink network is not owned by wip or does not match the declared uplink_subnet and its gateway address; refusing to adopt, recreate or delete it");
            EgressOverlap.Check(name, egress, new Dictionary<string, string>
            {
                [backendName] = sandboxIdentity,
                [uplinkName] = uplinkIdentity,
            }, Options.Sources ?? new SystemSubnetSources(backend));
        }
        catch (Exception)
        {
            gatewayChanges.VerificationFailed = true;
            throw;
        }

        // A separate label distinguishes this invocation from another wip call using the same owner.
        var attempt = Guid.NewGuid().ToString("N");
        if (!sandboxExists)
        {
            Mutate(name, created, new(backendName, sandboxIdentity, attempt),
                ["-o", $"{InhibitIpv4}=true", "-o", $"{EnableMasquerade}=false",
                 "--subnet", egress.Subnet.ToString(), "--gateway", egress.GatewayAddress]);
        }
        if (!uplinkExists)
        {
            Mutate(name, created, new(uplinkName, uplinkIdentity, attempt),
                ["--subnet", egress.UplinkSubnet.ToString(), "--gateway", egress.UplinkGatewayAddress]);
        }
        try
        {
            if (Inspect(name, backendName) is null)
                throw Failure(name, "creation did not produce an owned network with the declared subnet, gateway address and options; no container was started");
            if (InspectUplink(name) is null)
                throw Failure(name, "creation did not produce an owned uplink network with the declared uplink_subnet and gateway address; no container was started");
        }
        catch (Exception)
        {
            gatewayChanges.VerificationFailed = true;
            throw;
        }
        Gateway(name).Ensure(backendName, uplinkName, gatewayChanges);
    }

    private void Mutate(string name, List<NetworkCreation> created, NetworkCreation pending, IReadOnlyList<string> options)
    {
        var result = backend(
            ["network", "create", .. options, "--label", $"{OwnerLabel}={pending.Owner}",
             "--label", $"{CreateAttemptLabel}={pending.Attempt}", pending.Name],
            MutationTimeout, SandboxConsoleMode.Stream);
        if (result.Code != 0) throw Failure(name, $"network create exited {result.Code}; creation of {pending.Name} is unconfirmed and no container was started");

        // Record the successful command before any probe, so rollback can retry confirmation.
        created.Add(pending);
        if (Exists(name, pending.Name)) pending.Id = ConfirmCreation(name, pending);
        if (pending.Id is null)
            throw Failure(name, $"creation of network {pending.Name} is unconfirmed; no container was started");
    }

    private string? ConfirmCreation(string name, NetworkCreation pending)
    {
        if (Owned(name, pending.Name, pending.Owner) is not { } record ||
            Text(record.GetProperty("Labels"), CreateAttemptLabel) != pending.Attempt)
            return null;
        var id = Text(record, "Id") ?? Text(record, "ID");
        if (string.IsNullOrWhiteSpace(id) || id.StartsWith('-') || id.Any(char.IsControl) ||
            (pending.Id is not null && id != pending.Id))
            return null;
        return id;
    }

    /// <summary>Removes attributable networks newest first, keeping any with attachments.</summary>
    private List<string> RemoveCreated(string name, List<NetworkCreation> created)
    {
        var notes = new List<string>();
        foreach (var pending in Enumerable.Reverse(created))
        {
            try
            {
                var id = ConfirmCreation(name, pending);
                if (id is null) { notes.Add($"creation of network {pending.Name} is unconfirmed; it was kept"); continue; }
                if (Attachments(name, pending.Name) != 0) { notes.Add($"network {pending.Name} still has attachments and was kept"); continue; }
                var removed = backend(["network", "remove", id], MutationTimeout, SandboxConsoleMode.Stream);
                if (removed.Code != 0) notes.Add($"removing network {pending.Name} failed (exit {removed.Code})");
            }
            catch (Exception exception)
            {
                notes.Add($"network {pending.Name} was kept because rollback could not confirm or remove it ({exception.Message})");
            }
        }
        return notes;
    }

    /// <summary>The sandbox, then the gateway, then both networks, each only when owned.</summary>
    private int DestroyEgress(string name)
    {
        var code = Gateway(name).Remove();
        if (code != 0) return code;
        foreach (var (backendName, identity) in new[]
                 {
                     (BackendName(settings.ResourceNamespace!, name), Identity(name)),
                     (EgressGateway.UplinkName(settings.ResourceNamespace!, name), EgressGateway.UplinkIdentity(settings.ResourceNamespace!, name)),
                 })
        {
            if (!Exists(name, backendName)) continue;
            // Ownership only, not the declared shape: a network wip owns but whose declaration
            // has since changed is still wip's to remove.
            if (Owned(name, backendName, identity) is null)
                throw Failure(name, $"network {backendName} is not owned by wip; refusing to delete it");
            if (Attachments(name, backendName) != 0)
                throw Failure(name, $"network {backendName} still has containers attached; nothing further was deleted");
            var removed = backend(["network", "remove", backendName], MutationTimeout, SandboxConsoleMode.Stream);
            if (removed.Code != 0) return removed.Code;
            if (Exists(name, backendName)) throw Failure(name, $"network {backendName} still exists after removal; no further deletion attempted");
        }
        return 0;
    }

    private bool Exists(string name, string backendName)
    {
        var listed = Records(Probe(["network", "list", "--format", "json"]), allowEmpty: true);
        var matches = listed.Count(r => Text(r, "Name") == backendName);
        if (matches > 1) throw Failure(name, "ambiguous network identity");
        return matches == 1;
    }

    private JsonElement? InspectRecord(string name, string backendName)
    {
        var result = backend(["network", "inspect", "--format", "json", backendName], ProbeTimeout, SandboxConsoleMode.Capture);
        if (result.Code != 0) return null;
        var records = Records(result.Output, allowEmpty: true);
        if (records.Count != 1) return null;
        var record = records[0];
        if (Text(record, "Name") != backendName) throw Failure(name, "network identity changed during inspection; retry status");
        return record;
    }

    /// <summary>The inspected record of a network carrying <paramref name="identity"/>, or null.</summary>
    private JsonElement? Owned(string name, string backendName, string identity)
    {
        if (InspectRecord(name, backendName) is not { } record ||
            !record.TryGetProperty("Labels", out var labels) || labels.ValueKind != JsonValueKind.Object)
            return null;
        return Text(labels, OwnerLabel) == identity ? record : null;
    }

    /// <summary>The owned uplink network with the declared subnet, or null.</summary>
    private JsonElement? InspectUplink(string name)
    {
        var egress = Definition(name).Egress!;
        var record = Owned(name, EgressGateway.UplinkName(settings.ResourceNamespace!, name), EgressGateway.UplinkIdentity(settings.ResourceNamespace!, name));
        if (record is not { } uplink || !Flag(uplink, "Internal", false)) return null;
        return SubnetIs(uplink, egress.UplinkSubnet, egress.UplinkGatewayAddress) ? uplink : null;
    }

    private static bool Flag(JsonElement record, string key, bool expected) =>
        record.TryGetProperty(key, out var value) && value.ValueKind == (expected ? JsonValueKind.True : JsonValueKind.False);

    /// <summary>Whether IPAM holds exactly the one IPv4 subnet declared, and the gateway address when one is given.</summary>
    private static bool SubnetIs(JsonElement record, Ipv4Cidr subnet, string? gateway)
    {
        if (!record.TryGetProperty("IPAM", out var ipam) || ipam.ValueKind != JsonValueKind.Object ||
            !ipam.TryGetProperty("Config", out var config) || config.ValueKind != JsonValueKind.Array)
            return false;
        var entries = config.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.Object && Text(e, "Subnet") is { } text && !text.Contains(':')).ToArray();
        if (entries.Length != 1 || Text(entries[0], "Subnet") != subnet.ToString()) return false;
        return gateway is null || Text(entries[0], "Gateway") == gateway;
    }

    /// <summary>
    /// How many containers the network still has attached, as <c>inspect</c> reports them in
    /// its <c>Containers</c> map. Throws rather than guessing when the map cannot be read: an
    /// unknown attachment count must not become a removal.
    /// </summary>
    private int Attachments(string name, string backendName)
    {
        // Deliberately a scan over containers rather than `network inspect`'s own
        // `Containers` map, the way VolumeLifecycle counts volume references. Measured
        // 2026-10-24: that map lists only *running* containers, and WSLC will remove a
        // network a stopped container is still attached to -- after which that container can
        // never start again. Its attachment is pinned to the removed network's id, so
        // recreating the same name does not restore it (`start` fails with
        // "network <id> not found") and the container's own inspect still names the network,
        // so nothing downstream can tell the difference either.
        var rows = Records(Probe(["list", "--all", "--format", "json"]), allowEmpty: true);
        var ids = new List<string>();
        foreach (var row in rows)
        {
            // Older WSLC keeps deleted tombstones in `list --all`; there is no container left
            // to inspect, and including them would fail the completeness check below.
            if (row.TryGetProperty("State", out _) && IsDeleted(row)) continue;
            var id = Text(row, "Id") ?? Text(row, "ID");
            if (string.IsNullOrWhiteSpace(id) || id.StartsWith('-') || id.Any(char.IsControl))
                throw Failure(name, "the attachment scan returned an invalid container ID; nothing was deleted");
            ids.Add(id);
        }
        if (ids.Count == 0) return 0;
        var attached = 0;
        foreach (var batch in ids.Chunk(100))
        {
            var records = Records(Probe(["inspect", "--type", "container", "--format", "json", .. batch]));
            if (records.Count != batch.Length)
                throw Failure(name, "the attachment scan returned an incomplete inspection; attachments are unknown so nothing was deleted");
            foreach (var container in records)
            {
                // A container whose attachments cannot be read counts as attached. Keeping a
                // network nothing uses leaves an orphan to clean up; removing one something
                // still uses leaves a container that can never start, so the unknown case
                // goes the harmless way.
                if (!container.TryGetProperty("NetworkSettings", out var networkSettings) || networkSettings.ValueKind != JsonValueKind.Object ||
                    !networkSettings.TryGetProperty("Networks", out var networks) || networks.ValueKind != JsonValueKind.Object)
                {
                    attached++;
                    continue;
                }
                if (networks.EnumerateObject().Any(n => n.Name == backendName)) attached++;
            }
        }
        return attached;
    }

    /// <summary>Whether a <c>list</c> row is a tombstone, in either spelling WSLC has used.</summary>
    private static bool IsDeleted(JsonElement record)
    {
        if (!record.TryGetProperty("State", out var state)) return false;
        if (state.ValueKind == JsonValueKind.Object && state.TryGetProperty("Status", out var status)) state = status;
        return state.ValueKind switch
        {
            JsonValueKind.String => state.GetString() == "deleted",
            JsonValueKind.Number => state.TryGetInt32(out var number) && number == 4,
            _ => false,
        };
    }

    /// <summary>
    /// The inspected record of an owned, internal network, or null when any part of that
    /// cannot be confirmed. Null is the fail-closed answer: callers start nothing on it.
    /// </summary>
    private JsonElement? Inspect(string name, string backendName)
    {
        if (Definition(name).Egress is { } egress)
        {
            // Not internal, by design: what keeps it dark is a bridge that holds no address
            // and does not masquerade, so nothing leaves until the gateway claims the next hop.
            if (Owned(name, backendName, Identity(name)) is not { } owned || !Flag(owned, "Internal", false)) return null;
            if (!owned.TryGetProperty("Options", out var options) || options.ValueKind != JsonValueKind.Object ||
                Text(options, InhibitIpv4) != "true" || Text(options, EnableMasquerade) != "false")
                return null;
            return SubnetIs(owned, egress.Subnet, egress.GatewayAddress) ? owned : null;
        }
        var record = Owned(name, backendName, Identity(name));
        return record is { } ownedInternal && Flag(ownedInternal, "Internal", true) ? record : null;
    }

    private string Probe(IReadOnlyList<string> arguments)
    {
        var result = backend(arguments, ProbeTimeout, SandboxConsoleMode.Capture);
        if (result.Code != 0) throw new WipException($"Network probe failed (exit {result.Code}); isolation is unknown, no container was started");
        return result.Output;
    }

    private static WipException Failure(string name, string reason) => new($"Network {name}: {reason}");
}
