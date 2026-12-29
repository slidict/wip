using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Wip.Configuration;
using static Wip.Execution.ResourceJson;

namespace Wip.Execution;

/// <summary>Durable usage observations, keyed by immutable backend generation name.</summary>
public interface IVolumeUsageStore
{
    bool WasUsed(string backendName);
    void MarkUsed(string backendName);
    void Forget(string backendName);
}

public sealed record VolumeStatus(string Name, string? BackendName, bool Persistent, IReadOnlyList<string> References, bool WasUsed);

public interface IVolumeLifecycle
{
    VolumeStatus Status(string name);
    int Create(string name);
    int Destroy(string name);
    int Reconcile(string name);
}

/// <summary>Storage only. Mount integration calls reconciliation after attach and confirmed detach.</summary>
public sealed class VolumeLifecycle(SandboxSettings settings, SandboxBackend backend, IVolumeUsageStore usage, TimeProvider? timeProvider = null) : IVolumeLifecycle
{
    private readonly TimeProvider clock = timeProvider ?? TimeProvider.System;
    public const string OwnerLabel = "io.slidict.wip.owner";
    public const string PolicyLabel = "io.slidict.wip.persistent";
    public const string InstanceLabel = "io.slidict.wip.instance";
    public const string MirrorLabel = "io.slidict.wip.mirror";
    /// <summary>
    /// Host-side state directory (<c>.wip/volume-usage/usage.lock</c>, etc.) anchored to the
    /// sync root so <c>wip volume sync</c> never mirrors its own open lock files while leaving
    /// any nested <c>.wip</c> deeper in the tree alone.
    /// </summary>
    public const string InternalStateExclude = "/.wip";
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan MutationTimeout = TimeSpan.FromMinutes(2);
    /// <summary>
    /// A first mirror copies the whole tree, so this is far longer than a mutation's
    /// deadline: the work is one rsync over however large the declared source is, not a
    /// backend call that either answers or has hung.
    /// </summary>
    private static readonly TimeSpan MirrorTimeout = TimeSpan.FromMinutes(30);

    public static string BackendPrefix(string resourceNamespace, string name) => "wip-v-" +
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes($"{resourceNamespace}:volume:{name}")))[..24].ToLowerInvariant() + "-";

    private VolumeDefinition Definition(string name) => settings.Volumes.SingleOrDefault(v => v.Name == name)
        ?? throw new ConfigException($"Unknown volume: {name}");
    private string Identity(string name) => $"v1:{settings.ResourceNamespace}:volume:{name}";

    // Each generation has a fresh backend name. A later create never reuses a removed
    // generation's name, unlike a name-only backend remove racing with normal recreation.
    private string? Find(string name)
    {
        var definition = Definition(name);
        var prefix = BackendPrefix(settings.ResourceNamespace!, name);
        var rows = Records(Probe(["volume", "list", "--format", "json"]), allowEmpty: true);
        var matches = rows.Select(r => Text(r, "Name") ?? throw Failure(name, "volume list omitted a name"))
            .Where(n => n.StartsWith(prefix, StringComparison.Ordinal)).ToArray();
        if (matches.Length == 0) return null;
        if (matches.Length != 1) throw Failure(name, "multiple generations exist; do not automatically choose or delete one");
        var candidate = matches[0];
        var inspected = Records(Probe(["volume", "inspect", "--format", "json", candidate]));
        if (inspected.Count != 1) throw Failure(name, "ambiguous volume inspection");
        var record = inspected[0];
        if (Text(record, "Name") != candidate || !record.TryGetProperty("Labels", out var labels) || labels.ValueKind != JsonValueKind.Object ||
            Text(labels, OwnerLabel) != Identity(name) || Text(labels, PolicyLabel) != (definition.Persistent ? "true" : "false"))
            throw Failure(name, "ownership/persistence mismatch; refusing to adopt or delete");
        var instance = Text(labels, InstanceLabel);
        if (instance is null || !Guid.TryParseExact(instance, "N", out _) || candidate != prefix + instance)
            throw Failure(name, "invalid generation identity");
        return candidate;
    }

    public VolumeStatus Status(string name)
    {
        var definition = Definition(name);
        var candidate = Find(name);
        if (candidate is null) return new(name, null, definition.Persistent, [], false);
        var (references, ownMirrors) = References(candidate, Identity(name));
        // Write only after the entire scan succeeded. Failed/partial scans never imply detach.
        // The volume's own sync mirror is not a use: marking it would let Reconcile remove what
        // the mirror just populated. It stays in References, so the removal guards still refuse it.
        if (references.Count != ownMirrors) usage.MarkUsed(candidate);
        return new(name, candidate, definition.Persistent, references, usage.WasUsed(candidate));
    }

    public int Create(string name)
    {
        var definition = Definition(name);
        if (Find(name) is not null) return 0;
        var instance = Guid.NewGuid().ToString("N");
        var candidate = BackendPrefix(settings.ResourceNamespace!, name) + instance;
        var result = backend(["volume", "create", "--label", $"{OwnerLabel}={Identity(name)}", "--label",
            $"{PolicyLabel}={(definition.Persistent ? "true" : "false")}", "--label", $"{InstanceLabel}={instance}", candidate], MutationTimeout, SandboxConsoleMode.Stream);
        // Failed create may have left owned storage; preserve it, then recover through status.
        if (result.Code != 0) return result.Code;
        if (Find(name) != candidate) throw Failure(name, "creation outcome changed; retained storage requires investigation");
        return 0;
    }

    public int Destroy(string name)
    {
        var status = Status(name);
        return DestroyGeneration(status);
    }

    private int DestroyGeneration(VolumeStatus status)
    {
        var name = status.Name;
        if (status.BackendName is null) return 0;
        if (status.References.Count != 0) throw Failure(name, "still referenced by containers; remove every referencing container first");
        if (Find(name) != status.BackendName) throw Failure(name, "generation changed before removal; retry status");
        // WSLC also atomically rejects in-use storage. Never force or prune.
        var result = backend(["volume", "remove", status.BackendName], MutationTimeout, SandboxConsoleMode.Stream);
        if (result.Code != 0) return result.Code;
        if (Find(name) is not null) throw Failure(name, "storage still exists after removal; no further deletion attempted");
        usage.Forget(status.BackendName);
        return 0;
    }

    public int Reconcile(string name)
    {
        var status = Status(name);
        if (status.BackendName is null || status.Persistent || status.References.Count != 0 || !status.WasUsed) return 0;
        return DestroyGeneration(status);
    }

    /// <summary>
    /// Mirrors <paramref name="hostSource"/> into the volume from a throwaway container that
    /// mounts the host tree read-only and the volume at its declared destination, the way
    /// <c>sync.mode: run</c> does for the legacy block. The sandboxes that reference the
    /// volume keep running: nothing is attached to or detached from them, and the mirror
    /// never writes to the host side.
    /// </summary>
    /// <remarks>
    /// Storage is not created here. An absent volume is reported instead, because creation
    /// stays the explicit <c>volume create</c> operation.
    /// </remarks>
    public int Sync(string name, string hostSource)
    {
        var definition = Definition(name);
        if (definition.Sync is not { } sync)
            throw new ConfigException($"Volume {name}: no sync is declared; add volumes.{name}.sync to mirror a host directory");
        if (string.IsNullOrWhiteSpace(hostSource) || hostSource.StartsWith('-') || hostSource.Any(char.IsControl))
            throw Failure(name, "the resolved sync source is not a usable host path");
        var status = Status(name);
        if (status.BackendName is null)
            throw Failure(name, "storage does not exist yet; run wip volume create first");
        var arguments = new List<string>
        {
            "run",
            "--rm",
            "--label", $"{MirrorLabel}={Identity(name)}",
            "-v", $"{hostSource}:{sync.Mount}:ro",
            "--mount", $"type=volume,source={status.BackendName},target={definition.Mount}",
            sync.Image,
        };
        arguments.AddRange(SyncSettings.MirrorCommand(
            SyncSettings.DefaultBinary, sync.Mount, definition.Mount, sync.Delete,
            // First, because rsync applies the first matching rule: a configured "+ " pattern
            // must not be able to bring the state directory back. Repeated after every "!",
            // which rsync reads as "discard all rules so far".
            [InternalStateExclude, .. sync.Exclude.SelectMany(pattern =>
                pattern == "!" ? new[] { pattern, InternalStateExclude } : [pattern])]));
        return backend(arguments, MirrorTimeout, SandboxConsoleMode.Stream).Code;
    }

    /// <summary>Every reference, and how many of them are this volume's own sync mirror.</summary>
    private (IReadOnlyList<string> All, int OwnMirrors) References(string backendName, string identity)
    {
        var started = clock.GetTimestamp();
        TimeSpan Remaining()
        {
            var remaining = ProbeTimeout - clock.GetElapsedTime(started);
            if (remaining <= TimeSpan.Zero) throw new WipException("Volume reference scan deadline exceeded; detach is unknown, storage retained");
            return remaining;
        }
        var references = new List<string>();
        var mirrors = new List<string>();
        var ids = new List<string>();
        var rows = Records(Probe(["list", "--all", "--format", "json"], Remaining()), allowEmpty: true);
        foreach (var row in rows)
        {
            Remaining();
            if (ContainerState(row) == "deleted") continue;
            var id = Text(row, "Id") ?? Text(row, "ID");
            if (string.IsNullOrWhiteSpace(id) || id.StartsWith('-') || id.Any(char.IsControl)) throw new WipException("Volume reference scan returned invalid container ID");
            ids.Add(id);
        }
        if (ids.Distinct(StringComparer.Ordinal).Count() != ids.Count) throw new WipException("Volume reference scan returned duplicate IDs");
        var inspectedIds = new HashSet<string>(StringComparer.Ordinal);
        foreach (var batch in ids.Chunk(100))
        {
            var records = Records(Probe(["inspect", "--type", "container", "--format", "json", .. batch], Remaining()));
            if (records.Count != batch.Length) throw new WipException("Volume reference scan returned incomplete inspection; detach is unknown");
            var matched = new HashSet<string>(StringComparer.Ordinal);
            foreach (var container in records)
            {
                Remaining();
                var fullId = Text(container, "Id") ?? Text(container, "ID");
                var matches = batch.Where(id => fullId == id || (id.Length >= 12 && id.All(Uri.IsHexDigit) && fullId is { Length: 64 } &&
                    fullId.All(Uri.IsHexDigit) && fullId.StartsWith(id, StringComparison.Ordinal))).ToArray();
                if (matches.Length != 1 || !matched.Add(matches[0]) || !inspectedIds.Add(fullId!))
                    throw new WipException("Container identity changed or duplicated during volume reference scan");
                if (ContainerState(container) == "deleted") continue;
                var ownMirror = MirrorOf(container) == identity;
                if (!container.TryGetProperty("Mounts", out var mounts) || mounts.ValueKind != JsonValueKind.Array)
                    throw new WipException("Volume reference scan omitted mounts; detach is unknown");
                foreach (var mount in mounts.EnumerateArray())
                {
                    if (mount.ValueKind != JsonValueKind.Object || Text(mount, "Type") is not string type)
                        throw new WipException("Volume reference scan returned malformed mount");
                    if (type != "volume") continue;
                    var volumeName = Text(mount, "Name") ?? throw new WipException("Volume reference scan omitted volume name");
                    if (volumeName != backendName) continue;
                    references.Add(fullId!);
                    if (ownMirror) mirrors.Add(fullId!);
                }
            }
        }
        Remaining();
        return (references.Distinct(StringComparer.Ordinal).ToArray(), mirrors.Distinct(StringComparer.Ordinal).Count());
    }

    // Labels are optional: foreign containers carry none and must still be counted.
    private static string? MirrorOf(JsonElement container)
    {
        if ((container.TryGetProperty("Labels", out var labels) && labels.ValueKind == JsonValueKind.Object) ||
            (container.TryGetProperty("Config", out var config) && config.ValueKind == JsonValueKind.Object &&
             config.TryGetProperty("Labels", out labels) && labels.ValueKind == JsonValueKind.Object))
            return Text(labels, MirrorLabel);
        return null;
    }

    private static string ContainerState(JsonElement record)
    {
        if (!record.TryGetProperty("State", out var state)) throw new WipException("Volume reference scan omitted state; detach is unknown");
        if (state.ValueKind == JsonValueKind.Object && state.TryGetProperty("Status", out var status)) state = status;
        var value = state.ValueKind == JsonValueKind.String ? state.GetString() :
            state.ValueKind == JsonValueKind.Number && state.TryGetInt32(out var number) ? number switch
            { 1 => "created", 2 => "running", 3 => "exited", 4 => "deleted", _ => null } : null;
        if (value is not ("created" or "running" or "exited" or "deleted")) throw new WipException("Unknown container state; volume detach is unknown");
        return value;
    }

    private string Probe(IReadOnlyList<string> arguments, TimeSpan? timeout = null)
    {
        var result = backend(arguments, timeout ?? ProbeTimeout, SandboxConsoleMode.Capture);
        if (result.Code != 0) throw new WipException($"Volume probe failed (exit {result.Code}); state is unknown, storage retained");
        return result.Output;
    }
    private static WipException Failure(string name, string reason) => new($"Volume {name}: {reason}");
}
