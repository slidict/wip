using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Wip.Configuration;
using static Wip.Execution.ResourceJson;

namespace Wip.Execution;

/// <summary>How an egress network's gateway is run and waited for; tests shorten the wait.</summary>
/// <param name="Sources">Where overlapping subnets are looked up; null reads WSLC and the host.</param>
/// <param name="ImageOverride">
/// A testing aid, normally <c>WIP_EGRESS_GATEWAY_IMAGE</c>: replaces the pinned image with
/// another digest-pinned one. Null keeps <see cref="EgressGateway.ImageReference"/>.
/// </param>
/// <param name="StartAttempts">How many seconds start waits for the state file.</param>
/// <param name="Sleep">Waits between polls; null sleeps the thread.</param>
/// <param name="Clock">Monotonic clock for startup polling; null uses the system clock.</param>
public sealed record EgressOptions(
    ISubnetSources? Sources = null,
    string? ImageOverride = null,
    int StartAttempts = 60,
    Action<TimeSpan>? Sleep = null,
    TimeProvider? Clock = null)
{
    public const string ImageVariable = "WIP_EGRESS_GATEWAY_IMAGE";

    /// <summary>The options a CLI process uses: the image override comes from its environment.</summary>
    public static EgressOptions FromEnvironment(Func<string, string?> environment) =>
        new(ImageOverride: environment(ImageVariable));
}

/// <summary>
/// The per-sandbox gateway container that is an egress network's only way out. It holds
/// <c>NET_ADMIN</c> and nothing else; the sandbox reaches the internet only by routing through
/// it, and every check here runs against what the gateway actually holds, not what was asked for.
/// </summary>
public sealed partial class EgressGateway
{
    // The verified reference printed by the egress gateway workflow's publish job. To update
    // it, pin a new verified reference from that job.
    internal const string ImageReference = "ghcr.io/slidict/wip-egress-gateway@sha256:77ac86abfcfcbcc4a838cb73182708aed727a3189f1795a78cd51d4138bd7775";

    public const string StatePath = "/run/wip-egress/state";
    private static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan MutationTimeout = TimeSpan.FromMinutes(2);

    private readonly SandboxBackend backend;
    private readonly string resourceNamespace;
    private readonly string network;
    private readonly EgressDefinition egress;
    private readonly EgressOptions options;

    public EgressGateway(SandboxBackend backend, string resourceNamespace, string network, EgressDefinition egress, EgressOptions options)
    {
        this.backend = backend;
        this.resourceNamespace = resourceNamespace;
        this.network = network;
        this.egress = egress;
        this.options = options;
    }

    public static string ContainerName(string resourceNamespace, string name) => "wip-g-" + Hash($"{resourceNamespace}:gateway:{name}");
    public static string UplinkName(string resourceNamespace, string name) => "wip-n-" + Hash($"{resourceNamespace}:uplink:{name}");
    public static string UplinkIdentity(string resourceNamespace, string name) => $"v1:{resourceNamespace}:uplink:{name}";
    private string Identity => $"v1:{resourceNamespace}:gateway:{network}";
    private string BackendName => ContainerName(resourceNamespace, network);

    private static string Hash(string text) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)))[..40].ToLowerInvariant();

    /// <summary>
    /// The image reference in use: the pinned one, or a digest-pinned override. Anything else
    /// is refused, so the override cannot become a way to run an unpinned gateway.
    /// </summary>
    public static string ResolveImage(string? overrideReference)
    {
        if (overrideReference is null) return ImageReference;
        if (!PinnedReference().IsMatch(overrideReference))
            throw new ConfigException($"{EgressOptions.ImageVariable} must be <name>@sha256:<64 hex> or sha256:<64 hex>");
        return overrideReference;
    }

    private string Image => ResolveImage(options.ImageOverride);

    internal const string CreateAttemptLabel = "io.slidict.wip.gateway-create";

    private sealed record Found(string Id, string State, JsonElement Record, string? CreateAttempt);

    /// <summary>The gateway container, or null when there is none. Throws on one wip does not own.</summary>
    private Found? Find(Func<TimeSpan>? probeBudget = null)
    {
        var listed = Probe(["list", "--all", "--filter", $"name={BackendName}", "--format", "json"], probeBudget?.Invoke());
        var matches = Records(listed, allowEmpty: true).Where(r => Names(r).Contains(BackendName, StringComparer.Ordinal)).ToArray();
        if (matches.Length == 0) return null;
        if (matches.Length != 1) throw Failure("ambiguous gateway identity");
        var id = Text(matches[0], "Id") ?? Text(matches[0], "ID");
        if (string.IsNullOrWhiteSpace(id) || id.StartsWith('-') || id.Any(char.IsControl)) throw Failure("the backend returned an invalid gateway ID");
        if (State(matches[0]) == "deleted") return null;
        var inspected = Records(Probe(["inspect", "--type", "container", "--format", "json", id], probeBudget?.Invoke()));
        if (inspected.Count != 1) throw Failure("ambiguous gateway inspection");
        var record = inspected[0];
        if (!Names(record).Contains(BackendName, StringComparer.Ordinal)) throw Failure("gateway identity changed during inspection; retry");
        JsonElement labels;
        if ((!record.TryGetProperty("Labels", out labels) || labels.ValueKind != JsonValueKind.Object) &&
            !(record.TryGetProperty("Config", out var config) && config.ValueKind == JsonValueKind.Object && config.TryGetProperty("Labels", out labels)))
            throw Failure("the gateway container has no ownership metadata; refusing to adopt, start or delete it");
        if (labels.ValueKind != JsonValueKind.Object || Text(labels, NetworkLifecycle.OwnerLabel) != Identity)
            throw Failure("the gateway container is not owned by wip; refusing to adopt, start or delete it");
        var state = State(record);
        return state == "deleted" ? null : new(id, state, record, Text(labels, CreateAttemptLabel));
    }

    public sealed class GatewayChanges
    {
        internal string? Id { get; set; }
        internal string? CreateAttempt { get; set; }
        public bool Created { get; internal set; }
        public bool Started { get; internal set; }
        public bool VerificationFailed { get; internal set; }
    }

    /// <summary>Leaves the gateway running and verified, creating or starting it as needed.</summary>
    /// <returns>Whether the gateway was freshly created.</returns>
    public bool Ensure(string sandboxNetwork, string uplinkNetwork, GatewayChanges? changes = null)
    {
        var ownsRollback = changes is null;
        changes ??= new();
        try
        {
            changes.VerificationFailed = true;
            var found = Find();
            changes.Id = found?.Id;
            changes.VerificationFailed = false;
            if (found is null)
            {
                var image = Image;
                var attempt = Guid.NewGuid().ToString("N");
                var arguments = new List<string>
                {
                    "create", "--name", BackendName, "--label", $"{NetworkLifecycle.OwnerLabel}={Identity}",
                    "--label", $"{CreateAttemptLabel}={attempt}",
                    "--network", uplinkNetwork, "--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--restart", "no",
                };
                foreach (var resolver in egress.Dns) arguments.AddRange(["--dns", Ipv4Cidr.FormatAddress(resolver.Network)]);
                foreach (var (key, value) in Environment()) arguments.AddRange(["-e", $"{key}={value}"]);
                arguments.Add(image);
                changes.CreateAttempt = attempt;
                var result = backend(arguments, MutationTimeout, SandboxConsoleMode.Stream);
                if (result.Code != 0) throw Failure($"creating the gateway failed (exit {result.Code})");
                found = Find() ?? throw Failure("the gateway does not exist after creation");
                if (found.CreateAttempt != attempt)
                    throw Failure("the gateway create attempt is unconfirmed");
                changes.Created = true;
                changes.Id = found.Id;
                if (found.State != "created") throw Failure($"the new gateway is in state {found.State}, not created");
                var connected = backend(["network", "connect", sandboxNetwork, found.Id], MutationTimeout, SandboxConsoleMode.Stream);
                if (connected.Code != 0) throw Failure($"connecting the gateway to the sandbox network failed (exit {connected.Code})");
                found = Find() ?? throw Failure("the gateway disappeared after connecting it");
            }
            if (found.State != "running")
            {
                if (found.State is not ("created" or "exited"))
                    throw Failure($"cannot start the gateway in state {found.State}; run sandbox destroy, confirm absence, then sandbox create");
                // Checked before it runs: a gateway with the wrong image or privileges is never started.
                VerifyContainer(found.Record, sandboxNetwork, uplinkNetwork);
                changes.Started = true;
                var result = backend(["start", found.Id], MutationTimeout, SandboxConsoleMode.Stream);
                if (result.Code != 0) throw Failure($"starting the gateway failed (exit {result.Code})");
                WaitForState(found.Id);
            }
            changes.VerificationFailed = true;
            Verify(sandboxNetwork, uplinkNetwork);
            changes.VerificationFailed = false;
            return changes.Created;
        }
        catch (Exception exception) when (changes.CreateAttempt is not null || changes.Started || changes.VerificationFailed)
        {
            var note = ownsRollback ? Rollback(changes, removeCreated: true) : null;
            if (note is not null) throw new WipException(exception.Message + "; " + note, exception);
            if (exception is WipException) throw;
            throw new WipException(exception.Message, exception);
        }
    }

    /// <summary>Rolls back only this call's gateway changes or an unverified boundary.</summary>
    public string? Rollback(GatewayChanges changes, bool removeCreated)
    {
        if (!(changes.CreateAttempt is not null || changes.Started || changes.VerificationFailed)) return null;
        try
        {
            // Even a failed or timed-out create may have left a container with this token.
            var found = Find();
            if (found is null) return null;
            if (changes.CreateAttempt is { } attempt && found.CreateAttempt != attempt)
                return "the gateway create attempt is unconfirmed; inspect status before recovery";
            if (changes.Id is { } id && found.Id != id) return "the gateway was replaced during rollback; inspect status before recovery";
            if (removeCreated && changes.CreateAttempt is not null)
            {
                var removed = backend(["remove", "-f", found.Id], MutationTimeout, SandboxConsoleMode.Stream);
                if (removed.Code != 0) return $"removing the new gateway failed (exit {removed.Code}); inspect status before recovery";
                return Find() is null ? null : "a gateway still exists after removal; inspect status before recovery";
            }
            if (found.State is "created" or "exited") return null;
            var stopped = backend(["stop", found.Id], MutationTimeout, SandboxConsoleMode.Stream);
            if (stopped.Code != 0) return $"stopping the gateway failed (exit {stopped.Code}); inspect status before recovery";
            return Find() is null or { State: "created" or "exited" }
                ? null
                : "the gateway is not confirmed stopped; inspect status before recovery";
        }
        catch (Exception exception)
        {
            return $"gateway rollback was not confirmed ({exception.Message}); inspect status before recovery";
        }
    }

    private IEnumerable<(string Key, string Value)> Environment()
    {
        yield return ("WIP_EGRESS_SUBNET", egress.Subnet.ToString());
        yield return ("WIP_EGRESS_ADDRESS", egress.GatewayAddress);
        yield return ("WIP_EGRESS_UPLINK_SUBNET", egress.UplinkSubnet.ToString());
        yield return ("WIP_EGRESS_UPLINK_GATEWAY", egress.UplinkGatewayAddress);
        yield return ("WIP_EGRESS_RULES", Convert.ToBase64String(Encoding.UTF8.GetBytes(EgressRules.Render(egress))));
        yield return ("WIP_EGRESS_DISCOVERY", string.Join(' ', egress.Discovery));
        yield return ("WIP_EGRESS_INTERVAL", egress.Interval.ToString(System.Globalization.CultureInfo.InvariantCulture));
    }

    /// <summary>
    /// Polls for the state file. With discovery enabled, a gateway still <c>blocked</c> when
    /// the wait ends is refused: it forwards nothing, and a start that reported success would
    /// leave a sandbox that cannot reach anything with no message saying why.
    /// </summary>
    /// <remarks>
    /// The file lives in the container's writable layer, so a restarted gateway still holds the
    /// previous run's until the new process replaces it. Anything written before this start is
    /// treated as missing.
    /// </remarks>
    private void WaitForState(string id)
    {
        var clock = options.Clock ?? TimeProvider.System;
        var start = clock.GetTimestamp();
        var duration = TimeSpan.FromSeconds(options.StartAttempts);
        var cadence = TimeSpan.FromSeconds(1);
        long? startedAt = null;
        GatewayState? last = null;
        TimeSpan Remaining() => duration - clock.GetElapsedTime(start);

        TimeSpan Budget()
        {
            var remaining = Remaining();
            if (remaining <= TimeSpan.Zero) throw new TimeoutException();
            return remaining < ProbeTimeout ? remaining : ProbeTimeout;
        }

        var first = true;
        while (true)
        {
            var remaining = Remaining();
            if (remaining <= TimeSpan.Zero) break;
            if (!first) (options.Sleep ?? Thread.Sleep)(remaining < cadence ? remaining : cadence);
            first = false;
            try
            {
                var current = Find(Budget) ?? throw Failure("the gateway disappeared after starting it");
                if (current.Id != id) throw Failure("the gateway was replaced while starting");
                if (current.State == "exited") throw GatewayExited(current, Remaining());
                if (current.State != "running") continue;
                startedAt ??= StartedAt(current.Record);
                var result = backend(["exec", BackendName, "cat", StatePath], Budget(), SandboxConsoleMode.Capture);
                if (Remaining() <= TimeSpan.Zero) break;
                if (result.Code != 0 || ParseState(result.Output) is not { } state || state.UpdatedAt < startedAt) continue;
                last = state;
                if (egress.Discovery.Count == 0 || state.Status == "active") return;
            }
            catch (TimeoutException)
            {
                // A bounded probe may time out before the overall deadline.
            }
        }
        if (last is null) throw Failure($"the gateway did not write {StatePath} within {options.StartAttempts} seconds");
        throw Failure($"public address discovery has not succeeded (status=blocked) after {options.StartAttempts} seconds; egress stays blocked, so the start was refused");
    }

    private WipException GatewayExited(Found gateway, TimeSpan remaining)
    {
        var code = gateway.Record.TryGetProperty("State", out var state) && state.ValueKind == JsonValueKind.Object &&
            state.TryGetProperty("ExitCode", out var exitCode) ? exitCode.ToString() : "unknown";
        var reason = $"the gateway exited during start (exit {code})";
        if (remaining <= TimeSpan.Zero) return Failure(reason);
        try
        {
            var timeout = TimeSpan.FromSeconds(1);
            var logs = backend(["logs", gateway.Id], remaining < timeout ? remaining : timeout, SandboxConsoleMode.Capture);
            if (logs.Code == 0 && !string.IsNullOrWhiteSpace(logs.Output))
                reason += ": " + string.Join(" | ", logs.Output.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).TakeLast(4));
        }
        catch (WipException) { /* Logs are best effort. */ }
        catch (TimeoutException) { /* Logs are best effort. */ }
        return Failure(reason);
    }

    public int Stop()
    {
        var found = Find();
        if (found is null || found.State is "created" or "exited") return 0;
        var stopped = backend(["stop", found.Id], MutationTimeout, SandboxConsoleMode.Stream);
        if (stopped.Code != 0) return stopped.Code;
        if (Find() is not { State: "exited" or "created" })
            throw Failure("stop did not leave the gateway stopped; inspect status before recovery");
        return 0;
    }

    public int Remove()
    {
        var found = Find();
        if (found is null) return 0;
        var removed = backend(["remove", "-f", found.Id], MutationTimeout, SandboxConsoleMode.Stream);
        if (removed.Code != 0) return removed.Code;
        if (Find() is not null) throw Failure("the gateway still exists after removal; no further deletion attempted");
        return 0;
    }

    /// <summary>
    /// Everything create, start, exec, attach and the relay rely on, read from the running
    /// gateway. Throws naming the first thing that differs.
    /// </summary>
    public void Verify(string sandboxNetwork, string uplinkNetwork)
    {
        var found = Find() ?? throw Failure("the gateway is missing; egress is unverified, run sandbox create");
        if (found.State != "running") throw Failure($"the gateway is not running (state {found.State}); egress is unverified, run sandbox create");
        VerifyContainer(found.Record, sandboxNetwork, uplinkNetwork);

        var (state, table) = ReadConsistentTable(StartedAt(found.Record));
        if (egress.Discovery.Count == 0 && (state.Status != "active" || state.Public.Count != 0))
            throw Failure("the state file reports discovery although none is declared");
        if (egress.Discovery.Count != 0 && state.Status == "active" && state.Public.Count == 0)
            throw Failure("the state file reports active discovery without an address");
        var expected = EgressRules.Render(egress, state.Status == "blocked" ? null : state.Public);
        if (FirstDifference(EgressRules.Normalize(expected), EgressRules.Normalize(table)) is { } difference)
            throw Failure($"the gateway's filter table differs from the rendered rules ({difference})");

        var ip6 = EgressRules.Normalize(Exec("ip6tables-save"));
        foreach (var chain in new[] { "INPUT", "FORWARD", "OUTPUT" })
        {
            if (!ip6.Split('\n').Contains($":{chain} DROP"))
                throw Failure($"the gateway's ip6tables {chain} policy is not DROP");
        }
        var masquerade = $"-A POSTROUTING -s {egress.Subnet} -o {EgressRules.OutboundInterface} -j MASQUERADE";
        if (!Exec("iptables", "-t", "nat", "-S", "POSTROUTING").Replace("\r", "").Split('\n').Select(l => l.Trim()).Contains(masquerade))
            throw Failure("the gateway's nat table has no MASQUERADE rule for the subnet");
        var address = $"inet {egress.GatewayAddress}/{egress.Subnet.Prefix} ";
        if (!(Exec("ip", "-o", "addr", "show", EgressRules.InboundInterface) + " ").Contains(address, StringComparison.Ordinal))
            throw Failure($"the gateway does not hold the next-hop address {egress.GatewayAddress} on {EgressRules.InboundInterface}");
        var route = $"default via {egress.UplinkGatewayAddress} dev {EgressRules.OutboundInterface}";
        var routes = Exec("ip", "-4", "route", "show", "default").Replace("\r", "").Split('\n', StringSplitOptions.RemoveEmptyEntries)
            .Select(line => line.Trim()).ToArray();
        if (routes is not [var only] || only != route)
            throw Failure($"the gateway's default route is not exactly '{route}' (found '{string.Join("; ", routes)}')");
        var link = Exec("ip", "-o", "link", "show", EgressRules.InboundInterface);
        var mac = MacAddress().Match(link);
        if (!mac.Success) throw Failure($"the MAC address of {EgressRules.InboundInterface} cannot be read");
        foreach (var docker in DockerMacs(found.Record, sandboxNetwork))
        {
            if (string.Equals(mac.Groups[1].Value, docker, StringComparison.OrdinalIgnoreCase))
                throw Failure($"{EgressRules.InboundInterface} still has Docker's MAC address {docker}, so the next hop was not replaced");
        }
    }

    /// <summary>
    /// The static half of the check, from <c>inspect</c> alone: image, privileges, attachments,
    /// restart policy and egress settings.
    /// </summary>
    private void VerifyContainer(JsonElement record, string sandboxNetwork, string uplinkNetwork)
    {
        var image = Image;
        var configImage = record.TryGetProperty("Config", out var config) && config.ValueKind == JsonValueKind.Object ? Text(config, "Image") : null;
        if (configImage != image && Text(record, "Image") != image)
            throw Failure($"the gateway runs {configImage ?? Text(record, "Image") ?? "an unreadable image"}, not {image}; run sandbox destroy, confirm absence, then sandbox create");
        var host = record.TryGetProperty("HostConfig", out var h) && h.ValueKind == JsonValueKind.Object ? h : default;
        var capAdd = Strings(host, "CapAdd");
        var capDrop = Strings(host, "CapDrop");
        if (capAdd is not ["NET_ADMIN"] || capDrop is not ["ALL"])
            throw Failure($"the gateway's capabilities are not exactly CapAdd=[NET_ADMIN] CapDrop=[ALL] (inspected CapAdd=[{string.Join(", ", capAdd ?? [])}] CapDrop=[{string.Join(", ", capDrop ?? [])}])");
        var attached = record.TryGetProperty("NetworkSettings", out var settings) && settings.ValueKind == JsonValueKind.Object &&
            settings.TryGetProperty("Networks", out var networks) && networks.ValueKind == JsonValueKind.Object
            ? networks.EnumerateObject().Select(n => n.Name).ToArray() : [];
        if (attached.Length != 2 || !attached.Contains(sandboxNetwork) || !attached.Contains(uplinkNetwork))
            throw Failure($"the gateway is not attached to exactly its two networks (inspected [{string.Join(", ", attached)}])");
        if (RestartPolicy(record) is not ("no" or ""))
            throw Failure($"the gateway's restart policy is {RestartPolicy(record) ?? "unreadable"}, not no");
        var env = Strings(config, "Env") ?? Strings(record, "Env");
        if (env is null || Environment().Any(pair =>
                env.Count(value => value.StartsWith(pair.Key + "=", StringComparison.Ordinal)) != 1 ||
                !env.Contains($"{pair.Key}={pair.Value}", StringComparer.Ordinal)))
            throw Failure("the egress declaration changed or could not be confirmed; run sandbox destroy, then sandbox create");
    }

    /// <summary>
    /// Docker records an unset restart policy as <c>no</c>, and some versions as an empty name;
    /// both mean the gateway is never restarted behind wip's back.
    /// </summary>
    private static string? RestartPolicy(JsonElement record)
    {
        JsonElement policy = default;
        var found = (record.TryGetProperty("HostConfig", out var host) && host.ValueKind == JsonValueKind.Object && host.TryGetProperty("RestartPolicy", out policy)) ||
            record.TryGetProperty("RestartPolicy", out policy);
        if (!found) return null;
        if (policy.ValueKind == JsonValueKind.String) return policy.GetString();
        return policy.ValueKind == JsonValueKind.Object ? Text(policy, "Name") : null;
    }

    private static string[]? Strings(JsonElement parent, string key)
    {
        if (parent.ValueKind != JsonValueKind.Object || !parent.TryGetProperty(key, out var value)) return null;
        if (value.ValueKind == JsonValueKind.Null) return [];
        return value.ValueKind == JsonValueKind.Array && value.EnumerateArray().All(e => e.ValueKind == JsonValueKind.String)
            ? value.EnumerateArray().Select(e => e.GetString()!).ToArray() : null;
    }

    /// <summary>
    /// The MAC addresses Docker gave the gateway on the sandbox network: the one it records,
    /// and the legacy default derived from the IPAM address. The gateway must hold neither.
    /// </summary>
    private IEnumerable<string> DockerMacs(JsonElement record, string sandboxNetwork)
    {
        if (!record.TryGetProperty("NetworkSettings", out var settings) || !settings.TryGetProperty("Networks", out var networks) ||
            networks.ValueKind != JsonValueKind.Object || !networks.TryGetProperty(sandboxNetwork, out var attachment) || attachment.ValueKind != JsonValueKind.Object ||
            Ipv4Cidr.ParseAddress(Text(attachment, "IPAddress") ?? "") is not { } address)
            throw Failure("the gateway's address on the sandbox network cannot be read, so its MAC address cannot be checked");
        yield return "02:42:" + string.Join(':', new[] { address >> 24, (address >> 16) & 255, (address >> 8) & 255, address & 255 }.Select(o => o.ToString("x2", System.Globalization.CultureInfo.InvariantCulture)));
        if (Text(attachment, "MacAddress") is { Length: > 0 } recorded) yield return recorded;
    }

    /// <summary>
    /// The state, the table, and the state again; retried once when the two reads differ, so a
    /// rediscovery between them is not mistaken for a mismatch.
    /// </summary>
    private (GatewayState State, string Table) ReadConsistentTable(long startedAt)
    {
        for (var attempt = 0; ; attempt++)
        {
            var before = ReadState(startedAt);
            var table = Exec("iptables-save", "-t", "filter");
            var after = ReadState(startedAt);
            if (before == after) return (before, table);
            if (attempt == 1) throw Failure("the gateway's state changed during both reads; retry");
        }
    }

    private GatewayState ReadState(long startedAt)
    {
        var state = ParseState(Exec("cat", StatePath)) ?? throw Failure($"the gateway's {StatePath} is missing or malformed");
        if (state.UpdatedAt < startedAt)
            throw Failure($"the gateway's {StatePath} predates its current start (updated={state.Updated}), so it is treated as missing");
        return state;
    }

    /// <summary>
    /// <c>State.StartedAt</c> from inspect, in epoch seconds with the fraction truncated. Throws
    /// when it cannot be read: without it a stale state file cannot be told from a fresh one.
    /// </summary>
    private long StartedAt(JsonElement record)
    {
        var text = record.TryGetProperty("State", out var state) && state.ValueKind == JsonValueKind.Object ? Text(state, "StartedAt") : null;
        var match = text is null ? null : Timestamp().Match(text);
        if (match is not { Success: true } ||
            !DateTimeOffset.TryParse(match.Groups[1].Value + match.Groups[2].Value, System.Globalization.CultureInfo.InvariantCulture,
                System.Globalization.DateTimeStyles.None, out var started))
            throw Failure($"the gateway's State.StartedAt cannot be read ({text ?? "absent"}), so its state file cannot be dated");
        return started.ToUnixTimeSeconds();
    }

    public sealed record GatewayState(string Status, IReadOnlyList<string> Public, string Updated)
    {
        /// <summary><c>updated</c> as epoch seconds.</summary>
        public long UpdatedAt => long.Parse(Updated, NumberStyles.None, CultureInfo.InvariantCulture);

        public bool Equals(GatewayState? other) =>
            other is not null && Status == other.Status && Updated == other.Updated && Public.SequenceEqual(other.Public);

        public override int GetHashCode() => HashCode.Combine(Status, Updated, Public.Count);
    }

    /// <summary>Parses <c>key=value</c> lines; null for anything missing or not as the contract says.</summary>
    public static GatewayState? ParseState(string text)
    {
        var values = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var raw in text.Replace("\r\n", "\n").Split('\n'))
        {
            if (raw.Length == 0) continue;
            var separator = raw.IndexOf('=');
            if (separator <= 0 || !values.TryAdd(raw[..separator], raw[(separator + 1)..])) return null;
        }
        if (!values.TryGetValue("status", out var status) || status is not ("active" or "blocked")) return null;
        if (!values.TryGetValue("updated", out var updated) || !updated.All(char.IsAsciiDigit) ||
            !long.TryParse(updated, NumberStyles.None, CultureInfo.InvariantCulture, out _)) return null;
        if (!values.TryGetValue("public", out var list)) return null;
        var addresses = list.Split([' ', ','], StringSplitOptions.RemoveEmptyEntries);
        if (addresses.Any(a => Ipv4Cidr.ParseAddress(a) is null)) return null;
        return new(status, addresses, updated);
    }

    private static string? FirstDifference(string expected, string actual)
    {
        if (expected == actual) return null;
        var want = expected.Split('\n');
        var have = actual.Split('\n');
        for (var i = 0; i < Math.Max(want.Length, have.Length); i++)
        {
            var w = i < want.Length ? want[i] : "(nothing)";
            var h = i < have.Length ? have[i] : "(nothing)";
            if (w != h) return $"line {i + 1}: expected '{w}', found '{h}'";
        }
        return "the tables differ";
    }

    private string Exec(params string[] argv)
    {
        var result = backend(["exec", BackendName, .. argv], ProbeTimeout, SandboxConsoleMode.Capture);
        if (result.Code != 0) throw Failure($"'{string.Join(' ', argv)}' in the gateway failed (exit {result.Code}); egress is unverified");
        return result.Output;
    }

    private string Probe(IReadOnlyList<string> arguments, TimeSpan? timeout = null)
    {
        var result = backend(arguments, timeout ?? ProbeTimeout, SandboxConsoleMode.Capture);
        if (timeout.HasValue && result.TimedOut) throw new TimeoutException();
        if (result.Code != 0) throw Failure($"gateway probe failed (exit {result.Code}); its state is unknown");
        return result.Output;
    }

    private static IEnumerable<string> Names(JsonElement record)
    {
        if (Text(record, "Name") is string name) return [name.TrimStart('/')];
        if (!record.TryGetProperty("Names", out var names)) return [];
        if (names.ValueKind == JsonValueKind.String) return names.GetString()!.Split(',').Select(n => n.Trim().TrimStart('/'));
        if (names.ValueKind == JsonValueKind.Array && names.EnumerateArray().All(n => n.ValueKind == JsonValueKind.String))
            return names.EnumerateArray().Select(n => n.GetString()!.TrimStart('/')).ToArray();
        return [];
    }

    private static string State(JsonElement record)
    {
        if (!record.TryGetProperty("State", out var state)) return "unknown";
        if (state.ValueKind == JsonValueKind.Object && state.TryGetProperty("Status", out var status)) state = status;
        if (state.ValueKind == JsonValueKind.String) return state.GetString()!.ToLowerInvariant();
        if (state.ValueKind == JsonValueKind.Number && state.TryGetInt32(out var number))
            return number switch { 1 => "created", 2 => "running", 3 => "exited", 4 => "deleted", _ => "unknown" };
        return "unknown";
    }

    private WipException Failure(string reason) => new($"Network {network}: {reason}");

    [GeneratedRegex(@"^(?:[a-z0-9][a-z0-9._/:-]*@)?sha256:[0-9a-f]{64}\z", RegexOptions.CultureInvariant)]
    private static partial Regex PinnedReference();

    // Whole seconds and the offset; a fraction of any length is dropped, which truncates.
    [GeneratedRegex(@"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.\d+)?(Z|[+-]\d\d:\d\d)\z", RegexOptions.CultureInvariant)]
    private static partial Regex Timestamp();

    [GeneratedRegex(@"link/ether ([0-9a-fA-F]{2}(?::[0-9a-fA-F]{2}){5})", RegexOptions.CultureInvariant)]
    private static partial Regex MacAddress();
}
